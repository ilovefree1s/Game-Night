-- ---------------------------------------------------------------- game flow

-- Whose turn: whoever has drawn the fewest times. Free for all: the next one. Teams: one from each side, the same word for both.
create or replace function draw.next_turn(rid uuid) returns void language plpgsql as $$
declare rm draw.rooms; d1 uuid; d2 uuid; o int[] := '{}'; lv int; w int;
begin
  select * into rm from draw.rooms where id = rid;
  -- anyone who joined during the last drawing is in from here on, as if they'd been taking turns all along
  update draw.players p set in_game = true, draws = coalesce((select min(draws) from draw.players q where q.room_id = rid and q.in_game and not q.has_left), 0),
      score = case when rm.mode = 'teams' then rm.wins[p.team + 1] else 0 end
   where room_id = rid and not in_game and not has_left and not skipped and draw.around(last_seen);
  update draw.players set got_ms = null, gain = 0 where room_id = rid;
  if rm.mode = 'teams' then
    if greatest(rm.wins[1], rm.wins[2]) >= rm.target then update draw.rooms set phase = 'over', phase_ends_at = null where id = rid; return; end if;
    select id into d1 from draw.players where room_id = rid and in_game and not has_left and not skipped and team = 0 order by draws, joined_at, id limit 1;
    select id into d2 from draw.players where room_id = rid and in_game and not has_left and not skipped and team = 1 order by draws, joined_at, id limit 1;
    if d1 is null or d2 is null then update draw.rooms set phase = 'over', phase_ends_at = null where id = rid; return; end if;      -- a whole team has gone
    lv := case when random() < 0.45 then 1 when random() < 0.7 then 2 else 3 end;
  else
    select id into d1 from draw.players where room_id = rid and in_game and not has_left and not skipped and draws < rm.rounds order by draws, joined_at, id limit 1;
    if d1 is null or (select count(*) from draw.players where room_id = rid and in_game and not has_left) < 2 then update draw.rooms set phase = 'over', phase_ends_at = null where id = rid; return; end if;
  end if;
  for lv in select g from generate_series(case when rm.mode = 'teams' then lv else 1 end, case when rm.mode = 'teams' then lv else 3 end) g loop
    select id into w from draw.words where level = lv and id <> all (rm.used) order by random() limit 1;
    if w is null then                                    -- been through them all: start that pile again
      rm.used := array(select u from unnest(rm.used) u join draw.words x on x.id = u where x.level <> lv);
      select id into w from draw.words where level = lv order by random() limit 1;
    end if;
    if w is null then raise exception 'No words are loaded. Run the words SQL.'; end if;
    o := o || w;
  end loop;
  update draw.players set draws = draws + 1 where id in (d1, d2);
  delete from draw.art where room_id = rid;
  update draw.rooms set turn_no = turn_no + 1, drawer_id = d1, drawer2_id = d2, used = rm.used || o, guesses = '[]', result = null,
    phase = case when rm.mode = 'teams' then 'draw' else 'pick' end, options = case when rm.mode = 'teams' then '{}' else o end,
    word_id = case when rm.mode = 'teams' then o[1] end,
    starts_at = case when rm.mode = 'teams' then now() + interval '5 seconds' end,
    ends_at = case when rm.mode = 'teams' then now() + make_interval(secs => 5 + rm.secs) end,
    phase_ends_at = case when rm.mode = 'teams' then null else now() + interval '20 seconds' end
  where id = rid;
end $$;

create or replace function draw.begin_drawing(rid uuid, wid int) returns void language sql as $$
  update draw.rooms set phase = 'draw', word_id = wid, starts_at = now() + interval '1 second', ends_at = now() + make_interval(secs => 1 + secs), phase_ends_at = null where id = rid
$$;

-- The drawing is over: hand out the points.
-- First to get it 100, then 80, 60, 50, 40 and 30 for everyone after. The drawer gets 25 for each person who got it, up to 100.
-- Medium words are worth one and a half times that, hard words double.
create or replace function draw.finish(rid uuid) returns void language plpgsql as $$
declare rm draw.rooms; wd draw.words; k numeric; n int; f draw.players; rows jsonb; nw int[];
begin
  select * into rm from draw.rooms where id = rid;
  select * into wd from draw.words where id = rm.word_id;
  if rm.mode = 'teams' then
    select * into f from draw.players where room_id = rid and got_ms is not null order by got_ms, joined_at limit 1;
    if f.id is not null then
      nw := rm.wins; nw[f.team + 1] := nw[f.team + 1] + 1;
      update draw.rooms set wins = nw where id = rid;
      update draw.players set score = nw[team + 1] where room_id = rid and in_game;
    end if;
    rows := '[]';
  else
    k := (array[1, 1.5, 2])[wd.level];
    update draw.players p set gain = round((array[100, 80, 60, 50, 40, 30])[least(q.pl, 6)] * k)
      from (select id, row_number() over (order by got_ms, joined_at)::int pl from draw.players where room_id = rid and in_game and got_ms is not null) q where p.id = q.id;
    select count(*) into n from draw.players where room_id = rid and in_game and got_ms is not null;
    update draw.players set gain = round(least(100, 25 * n) * k) where id = rm.drawer_id;
    update draw.players set score = score + gain where room_id = rid and in_game;
    select coalesce(jsonb_agg(jsonb_build_object('id', id, 'ms', got_ms, 'gain', gain, 'drew', id = rm.drawer_id) order by got_ms nulls last, gain desc, joined_at), '[]'::jsonb) into rows
      from draw.players where room_id = rid and in_game and (not has_left or gain > 0);
  end if;
  update draw.rooms set phase = 'reveal', phase_ends_at = now() + interval '14 seconds',
    result = jsonb_build_object('word', split_part(wd.w, '|', 1), 'level', wd.level, 'rows', rows, 'team', f.team, 'by', f.id, 'ms', f.got_ms) where id = rid;
end $$;

-- Timers and housekeeping, run on the server clock whenever any phone checks in.
create or replace function draw.tick(rid uuid) returns void language plpgsql as $$
declare rm draw.rooms; changed boolean := false; first_ms int;
begin
  select * into rm from draw.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from draw.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform draw.pick_host(rid);
    if (select host_id from draw.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'pick' then
    if exists (select 1 from draw.players where id = rm.drawer_id and (has_left or skipped)) then perform draw.next_turn(rid); changed := true;
    elsif now() >= rm.phase_ends_at then perform draw.begin_drawing(rid, rm.options[1]); changed := true; end if;      -- too slow: you get the easy one
  elsif rm.phase = 'draw' and now() > rm.starts_at then
    -- a second and a half of slack lets a last-moment guess arrive
    if now() > rm.ends_at + interval '1.5 seconds' or exists (select 1 from draw.players where id = rm.drawer_id and has_left) and rm.mode = 'ffa'
       or (rm.mode = 'ffa' and not exists (select 1 from draw.players where room_id = rid and in_game and not has_left and not skipped and id <> rm.drawer_id and got_ms is null)) then
      perform draw.finish(rid); changed := true;
    end if;
  elsif rm.phase = 'reveal' and now() >= rm.phase_ends_at then perform draw.next_turn(rid); changed := true;
  end if;
  if changed then perform draw.bump(rid); end if;
end $$;

create or replace function draw.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm draw.rooms; me draw.players; knows boolean; wd text;
begin
  select * into rm from draw.rooms where id = rid;
  select * into me from draw.players where id = pid;
  knows := pid in (rm.drawer_id, rm.drawer2_id) or me.got_ms is not null or rm.phase = 'reveal';
  if rm.phase in ('draw', 'reveal') then select split_part(w, '|', 1) into wd from draw.words where id = rm.word_id; end if;
  return jsonb_build_object(
    'now', draw.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'mode', rm.mode, 'rounds', rm.rounds, 'target', rm.target, 'secs', rm.secs, 'turn_no', rm.turn_no, 'wins', to_jsonb(rm.wins),
      'turns', rm.turn_no + (select coalesce(sum(greatest(0, rm.rounds - draws)), 0) from draw.players where room_id = rid and in_game and not has_left and not skipped),
      'drawer_id', rm.drawer_id, 'drawer2_id', rm.drawer2_id,
      'options', case when rm.phase = 'pick' and pid = rm.drawer_id then (select jsonb_agg(jsonb_build_object('id', w.id, 'w', split_part(w.w, '|', 1), 'level', w.level) order by w.level) from draw.words w where w.id = any (rm.options)) end,
      'word', case when knows then wd end,
      'level', case when rm.phase in ('draw', 'reveal') then (select level from draw.words where id = rm.word_id) end,
      'mask', case when rm.phase = 'draw' and not coalesce(knows, false) then draw.mask(rm) end,
      'guesses', case when rm.phase = 'draw' then (select coalesce(jsonb_agg(g - 'team'), '[]'::jsonb) from (
          select g from jsonb_array_elements(rm.guesses) with ordinality x(g, o) where rm.mode = 'ffa' or (g ->> 'team')::int = me.team order by o desc limit 14) y) end,
      'starts_at', draw.ms(rm.starts_at), 'ends_at', draw.ms(rm.ends_at), 'phase_ends_at', draw.ms(rm.phase_ends_at),
      'result', case when rm.phase = 'reveal' then rm.result end),
    'players', (select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'team', p.team, 'in_game', p.in_game, 'score', p.score,
        'got', p.got_ms is not null and (rm.mode = 'ffa' or p.team = me.team), 'ms', case when p.id = pid or rm.phase = 'reveal' then p.got_ms end,
        'gone', p.has_left, 'skipped', p.skipped, 'connected', draw.connected(p.last_seen)) order by p.joined_at, p.id), '[]'::jsonb)
      from draw.players p where p.room_id = rid and (not p.has_left or (p.in_game and p.score > 0 and rm.phase <> 'lobby'))));
end $$;

create or replace function draw.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from draw.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from draw.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones deadlock with the scoring)
  if exists (select 1 from draw.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from draw.rooms where id = rid for update skip locked;
  if found then update draw.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;
