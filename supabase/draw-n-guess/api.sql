-- ---------------------------------------------------------------- public API

create or replace function public.draw_current_lobby() returns jsonb
language sql stable security definer set search_path = draw, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from draw.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from draw.players where room_id = r.id and not has_left))
  from draw.rooms r
  where exists (select 1 from draw.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.draw_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.draw_pings where room_id in (select id from draw.rooms where updated_at < now() - interval '12 hours');
  delete from draw.rooms where updated_at < now() - interval '12 hours';
  insert into draw.rooms (code) values (draw.gen_code()) returning id into rid;
  insert into draw.players (room_id, token, nickname, slot) values (rid, p_token, draw.clean_nick(rid, p_nickname), 0) returning id into pid;
  update draw.rooms set host_id = pid where id = rid;
  perform draw.bump(rid);
  return draw.state(rid, pid);
end $$;

create or replace function public.draw_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare rm draw.rooms; pid uuid; s int; t int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from draw.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from draw.players where room_id = rm.id and token = p_token;
  if pid is not null then update draw.players set has_left = false, skipped = false, last_seen = now() where id = pid;
  else
    if (select count(*) from draw.players where room_id = rm.id and not has_left) >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g where g not in (select slot from draw.players where room_id = rm.id and (not has_left or in_game));
    select case when count(*) filter (where team = 0) > count(*) filter (where team = 1) then 1 else 0 end into t from draw.players where room_id = rm.id and not has_left;
    insert into draw.players (room_id, token, nickname, slot, team) values (rm.id, p_token, draw.clean_nick(rm.id, p_nickname), coalesce(s, 0), t) returning id into pid;
  end if;
  -- walking in while someone's drawing: you're in right away, as if you'd been taking turns all along
  if rm.phase in ('pick', 'draw') then
    update draw.players p set in_game = true, got_ms = null, gain = 0, score = case when rm.mode = 'teams' then rm.wins[p.team + 1] else 0 end,
        draws = coalesce((select min(draws) from draw.players q where q.room_id = rm.id and q.in_game and not q.has_left), 0)
     where id = pid and not in_game;
  end if;
  perform draw.bump(rm.id);
  return draw.state(rm.id, pid);
end $$;

create or replace function public.draw_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record;
begin
  a := draw.auth(p_code, p_token);
  perform draw.tick(a.rid);
  return draw.state(a.rid, a.pid);
end $$;

-- Host options. Any argument left null keeps its current value.
create or replace function public.draw_set_options(p_code text, p_token uuid, p_mode text default null, p_rounds int default null, p_target int default null, p_secs int default null) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update draw.rooms set mode = case when p_mode in ('ffa', 'teams') then p_mode else mode end, rounds = case when p_rounds between 1 and 4 then p_rounds else rounds end,
    target = case when p_target in (3, 5, 7) then p_target else target end, secs = case when p_secs in (60, 80, 120) then p_secs else secs end where id = a.rid;
  perform draw.bump(a.rid);
  return draw.state(a.rid, a.pid);
end $$;

-- Switch to the other team, or (host) deal everyone out again.
create or replace function public.draw_set_team(p_code text, p_token uuid, p_shuffle boolean default false) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.phase <> 'lobby' then return draw.state(a.rid, a.pid); end if;
  if p_shuffle then
    if rm.host_id is distinct from a.pid then raise exception 'Only the host can shuffle the teams.'; end if;
    update draw.players p set team = q.n % 2 from (select id, row_number() over (order by random()) n from draw.players where room_id = a.rid and not has_left) q where p.id = q.id;
  else update draw.players set team = 1 - team where id = a.pid; end if;
  perform draw.bump(a.rid);
  return draw.state(a.rid, a.pid);
end $$;

create or replace function public.draw_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms; n int; r int;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return draw.state(a.rid, a.pid); end if;
  select count(*), count(*) filter (where team = 0) into n, r from draw.players where room_id = a.rid and not has_left and not skipped and draw.around(last_seen);
  if n < 2 then raise exception 'You need at least 2 players to start.'; end if;
  if rm.mode = 'teams' and (r < 2 or n - r < 2) then raise exception 'Each team needs at least 2 players.'; end if;
  update draw.players set in_game = (not has_left and not skipped and draw.around(last_seen)), score = 0, gain = 0, draws = 0, got_ms = null where room_id = a.rid;
  update draw.rooms set turn_no = 0, wins = '{0,0}' where id = a.rid;
  perform draw.next_turn(a.rid);
  perform draw.bump(a.rid);
  return draw.state(a.rid, a.pid);
end $$;

create or replace function public.draw_pick(p_code text, p_token uuid, p_word int) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.phase = 'pick' and rm.drawer_id = a.pid and p_word = any (rm.options) then perform draw.begin_drawing(a.rid, p_word); perform draw.bump(a.rid); end if;
  return draw.state(a.rid, a.pid);
end $$;

-- A guess. p_ms is how long this phone has been showing the drawing: never longer than it has been up, nor more than 4 seconds shorter
-- (that covers slow wifi without letting a phone claim it was instant). Returns the state plus 'judge': right, close or no.
create or replace function public.draw_guess(p_code text, p_token uuid, p_guess text, p_ms int, p_turn int) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms; me draw.players; j int; gone int; txt text := left(btrim(regexp_replace(coalesce(p_guess, ''), '\s+', ' ', 'g')), 32);
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  select * into me from draw.players where id = a.pid;
  if rm.phase <> 'draw' or rm.turn_no <> p_turn or not me.in_game or me.got_ms is not null or txt = '' or a.pid in (rm.drawer_id, coalesce(rm.drawer2_id, rm.drawer_id))
     or now() < rm.starts_at or now() > rm.ends_at + interval '1.5 seconds' then return draw.state(a.rid, a.pid); end if;
  j := draw.judge(txt, rm.word_id);
  if j = 2 then
    gone := greatest(0, (extract(epoch from (now() - rm.starts_at)) * 1000)::int);
    update draw.players set got_ms = least(gone, greatest(coalesce(p_ms, gone), gone - 4000, 300)) where id = a.pid;
    -- teams: the other side gets a second and a half, in case someone there was quicker and their wifi was slower
    if rm.mode = 'teams' then update draw.rooms set ends_at = least(ends_at, now()) where id = a.rid; end if;
  end if;
  update draw.rooms set guess_no = guess_no + 1, guesses = (select coalesce(jsonb_agg(g order by o), '[]'::jsonb) from (
      select g, o from jsonb_array_elements(guesses || jsonb_build_array(jsonb_build_object('n', guess_no + 1, 'who', a.pid, 'team', me.team, 'ok', j = 2, 't', case when j < 2 then txt end))) with ordinality x(g, o) order by o desc limit 40) y) where id = a.rid;
  perform draw.bump(a.rid);
  perform draw.tick(a.rid);
  return draw.state(a.rid, a.pid) || jsonb_build_object('judge', (array['no', 'close', 'right'])[j + 1]);
end $$;

-- The drawer saves the picture so far.
create or replace function public.draw_ink(p_code text, p_token uuid, p_turn int, p_strokes jsonb) returns void
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms; s int;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid;
  s := case a.pid when rm.drawer_id then 0 when rm.drawer2_id then 1 end;
  if s is null or rm.turn_no <> p_turn or rm.phase not in ('draw', 'reveal') or jsonb_typeof(p_strokes) is distinct from 'array' or octet_length(p_strokes::text) > 250000 then return; end if;
  insert into draw.art (room_id, side, turn_no, strokes) values (a.rid, s, p_turn, p_strokes) on conflict (room_id, side) do update set strokes = excluded.strokes, turn_no = excluded.turn_no;
end $$;

-- The picture so far: your own side's while it's being drawn, both once it's over.
create or replace function public.draw_art(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms; t int;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid;
  select team into t from draw.players where id = a.pid;
  return jsonb_build_object('turn', rm.turn_no, 'art', (select coalesce(jsonb_object_agg(side, strokes), '{}'::jsonb) from draw.art
    where room_id = a.rid and turn_no = rm.turn_no and (rm.phase = 'reveal' or rm.mode = 'ffa' or side = t)));
end $$;

-- Host skips the rest of the results.
create or replace function public.draw_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if rm.phase = 'reveal' then perform draw.next_turn(a.rid); perform draw.bump(a.rid); end if;
  return draw.state(a.rid, a.pid);
end $$;

create or replace function public.draw_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update draw.players set in_game = false, score = 0, gain = 0, draws = 0, got_ms = null where room_id = a.rid;
    update draw.rooms set phase = 'lobby', turn_no = 0, drawer_id = null, drawer2_id = null, word_id = null, result = null, wins = '{0,0}', guesses = '[]', phase_ends_at = null where id = a.rid;
    perform draw.bump(a.rid);
  end if;
  return draw.state(a.rid, a.pid);
end $$;

create or replace function public.draw_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  update draw.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform draw.pick_host(a.rid); end if;
  perform draw.bump(a.rid);
  perform draw.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- joining in with the rest of Game Night
-- Chat and emotes, the host's Skip button, keeping the real host, and the Trophy Room. Each part only if it's there.
do $go$
declare f record; d text;
begin
  for f in select p.oid, n.nspname || '.' || p.proname nm from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where (n.nspname = 'public' and p.proname = 'gnaway_skip') or (n.nspname = 'gnsay' and p.proname = 'me') loop
    d := pg_get_functiondef(f.oid);
    if position('''draw''' in d) = 0 then execute replace(d, '''tale'']', '''tale'',''draw'']'); end if;
  end loop;
  if to_regprocedure('gnhost.remember()') is not null then
    alter table draw.rooms add column if not exists main_host uuid;
    drop trigger if exists gn_remember_host on draw.rooms;
    create trigger gn_remember_host before insert or update of host_id on draw.rooms for each row execute function gnhost.remember();
    drop trigger if exists gn_give_host_back on draw.players;
    create trigger gn_give_host_back after update of last_seen on draw.players for each row when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
  if to_regprocedure('gnstat.ended()') is not null then
    drop trigger if exists gn_ended on draw.rooms;
    create constraint trigger gn_ended after update of phase on draw.rooms deferrable initially deferred for each row
      when (old.phase is distinct from new.phase and new.phase = 'over') execute function gnstat.ended();
  end if;
end $go$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema draw from anon, authenticated;
    grant select on public.draw_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'draw\_%' loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

notify pgrst, 'reload schema';
