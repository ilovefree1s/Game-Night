-- Station Zero: adds team games (2 v 2), all-against-the-virus games and (in those) sealed rooms to an already-installed copy.
-- Safe to run more than once. Not needed after a fresh install.sql.

alter table szero.rooms add column if not exists mode text not null default 'ffa';
alter table szero.players add column if not exists trapped_in text;
alter table szero.players add column if not exists trapped_turns int not null default 0;

create or replace function szero.allies(p_mode text, slot_a int, slot_b int) returns boolean language sql immutable as $$
  select case p_mode when 'coop' then true when 'teams' then slot_a % 2 = slot_b % 2 else false end
$$;

create or replace function szero.advance(rid uuid) returns void language plpgsql as $$
declare
  rm szero.rooms; cur szero.players; nx szero.players; prev uuid;
  here text; t record; guard int := 0;
begin
  select * into rm from szero.rooms where id = rid;
  if rm.phase <> 'play' then return; end if;
  select * into cur from szero.players where id = rm.turn_id;
  prev := cur.id;
  -- a rescue
  here := case when rm.turn_piece = 'probe' then cur.probe_pos else cur.pos end;
  for t in select p.* from szero.players p
            where p.room_id = rid and p.playing and p.trapped_in is not null and p.trapped_in = p.pos and p.pos = here
              and ((p.id = cur.id and rm.turn_piece = 'probe') or (p.id <> cur.id and szero.allies(rm.mode, cur.slot, p.slot))) loop
    update szero.players set trapped_in = null, trapped_turns = 0 where id = t.id;
    perform szero.say(rid, 'station', 'rescued', jsonb_build_object('color', szero.color(t.slot), 'by', szero.color(cur.slot), 'piece', rm.turn_piece));
  end loop;
  if rm.turn_piece = 'commando' and cur.has_probe and not cur.has_left then
    update szero.rooms set turn_piece = 'probe', turn_from = cur.probe_pos, turn_at = now(), pending = null where id = rid;
    return;
  end if;
  loop
    guard := guard + 1;
    select * into nx from szero.players
     where room_id = rid and playing and not has_left and id <> cur.id
     order by (slot < cur.slot), slot limit 1;
    if nx.id is null then select * into nx from szero.players where id = cur.id; end if;
    if nx.trapped_in is not null and nx.trapped_in = nx.pos and guard <= 8 then
      if nx.trapped_turns >= 2 then
        update szero.players set trapped_in = null, trapped_turns = 0 where id = nx.id;
        perform szero.say(rid, 'station', 'escaped', jsonb_build_object('color', szero.color(nx.slot)));
      else
        update szero.players set trapped_turns = trapped_turns + 1 where id = nx.id;
        perform szero.say(rid, 'station', 'still_trapped', jsonb_build_object('color', szero.color(nx.slot)));
        if nx.has_probe then      -- its probe can still go
          update szero.rooms set turn_id = nx.id, turn_piece = 'probe', turn_from = nx.probe_pos, turn_at = now(), pending = null where id = rid;
          return;
        end if;
        cur := nx;
        continue;
      end if;
    end if;
    exit;
  end loop;
  update szero.rooms set turn_id = nx.id, turn_piece = 'commando', turn_from = nx.pos, turn_at = now(), pending = null where id = rid;
  if nx.id is distinct from prev then
    perform szero.say(rid, 'station', 'turn', jsonb_build_object('color', szero.color(nx.slot)));
  end if;
end $$;

create or replace function szero.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm szero.rooms; me szero.players;
begin
  select * into rm from szero.rooms where id = rid;
  select * into me from szero.players where id = pid;
  return jsonb_build_object(
    'now', szero.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'skill', rm.skill, 'mode', rm.mode,
      'turn_id', rm.turn_id, 'turn_piece', rm.turn_piece, 'turn_from', rm.turn_from, 'closed', to_jsonb(rm.closed),
      'pending', case when rm.pending is null then null else jsonb_build_object(
          'type', rm.pending ->> 'type', 'pid', rm.pending ->> 'pid', 'n', (rm.pending ->> 'n')::int,
          'attacker', rm.pending ->> 'attacker', 'expires', szero.ms((rm.pending ->> 'expires')::timestamptz)) end,
      'events', rm.events, 'event_seq', rm.event_seq,
      'outcome', rm.outcome, 'winner_id', rm.winner_id,
      'virus_node', case when rm.phase = 'over' then rm.virus_node end),
    'my', jsonb_build_object('secret', me.secret, 'log', me.log, 'knows', me.knows),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'color', szero.color(p.slot), 'playing', p.playing,
        'pos', p.pos, 'has_probe', p.has_probe, 'probe_pos', p.probe_pos, 'trapped', (p.trapped_in is not null and p.trapped_in = p.pos),
        'cards', to_jsonb(p.cards), 'avds', to_jsonb(p.avds),
        'connected', szero.connected(p.last_seen)
      ) order by p.slot), '[]'::jsonb)
      from szero.players p where p.room_id = rid and (not p.has_left or p.playing)));
end $$;

create or replace function public.szero_set_mode(p_code text, p_token uuid, p_mode text) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare a record; rm szero.rooms;
begin
  a := szero.auth(p_code, p_token);
  select * into rm from szero.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change the mode.'; end if;
  if rm.phase = 'play' then raise exception 'Not during a mission.'; end if;
  if p_mode not in ('ffa', 'teams', 'coop') then raise exception 'Unknown mode.'; end if;
  update szero.rooms set mode = p_mode where id = a.rid;
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

create or replace function public.szero_explore(p_code text, p_token uuid, p_room_code text) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare
  a record;
  rm szero.rooms; me szero.players; here szero.nodes;
  probe boolean;
  it szero.items;
  spoken text;
  mark text := '0';
  bay text;
  again boolean;
begin
  a := szero.auth(p_code, p_token);
  rm := szero.my_turn(a.rid, a.pid);
  select * into me from szero.players where id = a.pid;
  probe := rm.turn_piece = 'probe';
  select * into here from szero.nodes where id = case when probe then me.probe_pos else me.pos end;
  if here.kind <> 'room' then raise exception 'There is nothing to explore here. Move into a room first.'; end if;
  if p_room_code is distinct from here.code then
    perform szero.say(a.rid, 'station', 'wrong_code');
    perform szero.bump(a.rid);
    raise exception 'Wrong! That is not this room''s code.';
  end if;

  -- the final battle: a commando with all three devices, in the virus's room
  if not probe and here.id = rm.virus_node and cardinality(me.avds) >= 3 then
    update szero.players set knows = true, log = log || jsonb_build_object(here.id, 'V') where id = a.pid;
    update szero.rooms set pending = jsonb_build_object('type', 'battle', 'pid', a.pid, 'n', 1,
      'expires', now() + interval '15 seconds') where id = a.rid;
    perform szero.say(a.rid, 'virus', 'battle');
    perform szero.bump(a.rid);
    return szero.state(a.rid, a.pid);
  end if;

  again := here.id is not distinct from (case when probe then me.last_p else me.last_c end);
  if probe then update szero.players set last_p = here.id where id = a.pid;
  else update szero.players set last_c = here.id where id = a.pid; end if;

  select * into it from szero.items where room_id = a.rid and player_id = a.pid and node = here.id limit 1;
  if again then
    perform szero.say(a.rid, 'station', 'nothing');
    mark := null;
  elsif it.item is not null then
    delete from szero.items where room_id = a.rid and player_id = a.pid and item = it.item;
    mark := '+';
    if it.item = 'probe' then
      update szero.players set has_probe = true, probe_pos = here.id, last_p = here.id where id = a.pid;
      perform szero.say(a.rid, 'station', 'found_probe');
    elsif it.item like 'card:%' then
      update szero.players set cards = cards || split_part(it.item, ':', 2) where id = a.pid;
      perform szero.say(a.rid, 'station', 'found_card', jsonb_build_object('card', split_part(it.item, ':', 2)));
    else
      update szero.players set avds = avds || it.item where id = a.pid;
      perform szero.say(a.rid, 'station', 'found_avd', jsonb_build_object('avd', it.item));
    end if;
  elsif here.id <> rm.virus_node and random() < (case when here.id = any (rm.hazards) then 0.65 else 0.10 end) then
    mark := '-';
    if not probe and rm.mode = 'coop' and random() < 0.3 and exists (select 1 from szero.players o
          where o.room_id = a.rid and o.playing and not o.has_left and o.id <> a.pid) then
      -- sealed in: only when everyone is against the virus, and there is someone who could come and get you
      update szero.players set trapped_in = here.id, trapped_turns = 0 where id = a.pid;
      perform szero.say(a.rid, 'virus', 'trapped', jsonb_build_object('color', szero.color(me.slot)));
    elsif random() < 0.5 then
      bay := szero.open_bay(a.rid, a.pid, true);
      perform szero.teleport(a.rid, a.pid, rm.turn_piece, bay);
      perform szero.say(a.rid, 'virus', 'teleport_trap', jsonb_build_object('bay', split_part(bay, '.', 1)));
    else
      update szero.rooms set pending = jsonb_build_object('type', 'breach', 'pid', a.pid, 'piece', rm.turn_piece,
        'n', 1 + floor(random() * 3)::int, 'btn', floor(random() * 4)::int, 'expires', now() + interval '12 seconds') where id = a.rid;
    end if;
  else
    perform szero.say(a.rid, 'station', 'nothing');
  end if;

  -- then a code is read out. If it is the searcher's own secret code, the virus is in this room.
  if here.id = rm.virus_node then
    spoken := me.secret; mark := 'V';
    if not me.knows then
      update szero.players set knows = true where id = a.pid;
    end if;
  else
    loop spoken := szero.rand_code(); exit when spoken <> me.secret; end loop;
  end if;
  -- the log keeps the news about a room: an empty search doesn't rub out a find or a trap
  if mark is not null and not (mark = '0' and me.log ? here.id) then
    update szero.players set log = log || jsonb_build_object(here.id, mark) where id = a.pid;
  end if;
  perform szero.say(a.rid, 'station', 'code', jsonb_build_object('code', spoken));
  if here.id = rm.virus_node and not me.knows then
    perform szero.say(a.rid, 'virus', 'taunt_knows', jsonb_build_object('color', szero.color(me.slot)));
  end if;

  if (select pending from szero.rooms where id = a.rid) is not null then
    perform szero.say(a.rid, 'virus', 'breach', jsonb_build_object('n', (select (pending ->> 'n')::int from szero.rooms where id = a.rid)));
  else
    perform szero.advance(a.rid);
  end if;
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

create or replace function public.szero_attack(p_code text, p_token uuid, p_target text, p_button int) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare
  a record;
  rm szero.rooms; me szero.players; tg szero.players;
  idx int; tpiece text; tpos text; mypos text;
  here szero.nodes;
begin
  a := szero.auth(p_code, p_token);
  rm := szero.my_turn(a.rid, a.pid);
  select * into me from szero.players where id = a.pid;
  idx := array_position(array['100', '101', '102', '110', '111', '112', '120', '121'], p_target);
  if idx is null then raise exception 'Wrong! That is not a command code.'; end if;
  if p_button is null or p_button < 0 or p_button > 3 then raise exception 'Press 0, 1, 2 or R to attack.'; end if;
  tpiece := case when idx <= 4 then 'commando' else 'probe' end;
  select * into tg from szero.players where room_id = a.rid and playing and not has_left and slot = (idx - 1) % 4;
  if tg.id is null or tg.id = a.pid then raise exception 'That piece is not in this mission.'; end if;
  if szero.allies(rm.mode, me.slot, tg.slot) then
    raise exception '%', case when rm.mode = 'coop' then 'No attacks in this mode. You are all on the same side.' else 'That is your teammate.' end;
  end if;
  if tpiece = 'probe' and not tg.has_probe then raise exception 'They have no probe to attack.'; end if;
  mypos := case when rm.turn_piece = 'probe' then me.probe_pos else me.pos end;
  tpos := case when tpiece = 'probe' then tg.probe_pos else tg.pos end;
  if tpos is distinct from mypos then raise exception 'You have to be on the same space to attack.'; end if;
  select * into here from szero.nodes where id = mypos;
  if here.kind = 'bay' then raise exception 'No attacks in a docking bay.'; end if;
  if here.kind = 'pad' and (rm.turn_piece = 'probe' or tpiece = 'probe') then
    raise exception 'Probes only fight inside rooms.';
  end if;
  update szero.rooms set pending = jsonb_build_object('type', 'pvp', 'pid', tg.id, 'attacker', a.pid, 'target_piece', tpiece,
    'n', 1 + floor(random() * 3)::int, 'btn', p_button, 'expires', now() + interval '15 seconds') where id = a.rid;
  perform szero.say(a.rid, 'station', 'attack', jsonb_build_object('attacker', szero.color(me.slot), 'color', szero.color(tg.slot), 'piece', tpiece,
    'n', (select (pending ->> 'n')::int from szero.rooms where id = a.rid)));
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

create or replace function public.szero_give(p_code text, p_token uuid, p_item text, p_to uuid) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare
  a record;
  rm szero.rooms; me szero.players; tg szero.players;
  is_card boolean := p_item like 'card:%';
  thing text := split_part(p_item, ':', 2);
begin
  a := szero.auth(p_code, p_token);
  rm := szero.my_turn(a.rid, a.pid);
  if rm.turn_piece <> 'commando' then raise exception 'Only your commando can hand things over.'; end if;
  select * into me from szero.players where id = a.pid;
  select * into tg from szero.players where id = p_to and room_id = a.rid and playing and not has_left;
  if tg.id is null or tg.id = a.pid then raise exception 'They are not in this mission.'; end if;
  if not szero.allies(rm.mode, me.slot, tg.slot) then raise exception 'You can only give to someone on your side.'; end if;
  if tg.pos is distinct from me.pos then raise exception 'You have to be on the same space to hand it over.'; end if;
  if is_card then
    if thing = 'green' or not (thing = any (me.cards)) then raise exception 'You don''t have that to give.'; end if;
    if thing = any (tg.cards) then raise exception 'They already have one.'; end if;
    update szero.players set cards = array_remove(cards, thing) where id = a.pid;
    update szero.players set cards = cards || thing where id = tg.id;
  else
    if not (p_item = any (me.avds)) then raise exception 'You don''t have that to give.'; end if;
    if p_item = any (tg.avds) then raise exception 'They already have one.'; end if;
    update szero.players set avds = array_remove(avds, p_item) where id = a.pid;
    update szero.players set avds = avds || p_item where id = tg.id;
  end if;
  delete from szero.items where room_id = a.rid and player_id = tg.id and item = p_item;   -- they needn't find their own now
  perform szero.hide(a.rid, a.pid, p_item);                                                  -- and mine is out there again
  perform szero.say(a.rid, 'station', 'gave', jsonb_build_object('from', szero.color(me.slot), 'to', szero.color(tg.slot), 'item', p_item));
  perform szero.advance(a.rid);
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema szero from anon, authenticated;
    grant select on public.szero_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'szero\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
