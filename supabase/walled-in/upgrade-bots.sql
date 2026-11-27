-- Walled In: adds computer players ("bots"). Run once on a database that already has Walled In installed.
-- Bots are ordinary rows in walls.players. Their moves are chosen on a player's phone and sent through
-- walls_bot_act, and the server checks them exactly like a human's move.
alter table walls.players add column if not exists is_bot boolean not null default false;
alter table walls.players add column if not exists bot_level text;

-- A bot can never be the host.
create or replace function walls.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from walls.players
   where room_id = rid and not has_left and not is_bot and walls.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update walls.rooms set host_id = nh where id = rid; end if;
end $$;

create or replace function walls.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm walls.rooms;
begin
  select * into rm from walls.rooms where id = rid;
  return jsonb_build_object(
    'now', walls.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version,
      'host_id', rm.host_id, 'turn_id', rm.turn_id, 'winner_id', rm.winner_id, 'turn_timer', rm.turn_timer,
      'turn_ends_at', case when rm.turn_ends_at is null then null else walls.ms(rm.turn_ends_at) end),
    'hwalls', to_jsonb(rm.hwalls), 'vwalls', to_jsonb(rm.vwalls),
    'event', rm.event, 'event_seq', rm.event_seq,
    'moves', case when rm.phase = 'play' and rm.turn_id = pid then to_jsonb(walls.moves(rid, pid)) else '[]'::jsonb end,
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'playing', p.playing, 'side', p.side, 'goal', p.goal,
        'r', p.r, 'c', p.c, 'walls_left', p.walls_left, 'turn_order', p.turn_order,
        'is_bot', p.is_bot, 'bot_level', p.bot_level,
        'connected', walls.connected(p.last_seen)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from walls.players p where p.room_id = rid and (not p.has_left or p.playing)));
end $$;

-- A lobby only counts as open while a real person is in it.
create or replace function public.walls_current_lobby() returns jsonb
language sql stable security definer set search_path = walls, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from walls.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from walls.players where room_id = r.id and not has_left))
  from walls.rooms r
  where exists (select 1 from walls.players p
                 where p.room_id = r.id and not p.has_left and not p.is_bot and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

-- Host adds a bot to the lobby. p_level: easy | medium | hard.
create or replace function public.walls_add_bot(p_code text, p_token uuid, p_level text) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare a record; rm walls.rooms; n int; s int; nm text;
begin
  a := walls.auth(p_code, p_token);
  select * into rm from walls.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can add bots.'; end if;
  if rm.phase = 'play' then raise exception 'Bots can only be added between games.'; end if;
  if p_level is null or p_level not in ('easy', 'medium', 'hard') then raise exception 'Pick easy, medium or hard.'; end if;
  select count(*) into n from walls.players where room_id = a.rid and not has_left;
  if n >= 4 then raise exception 'The lobby is full (4 players).'; end if;
  select min(g) into s from generate_series(0, 3) g
   where g not in (select slot from walls.players where room_id = a.rid and (not has_left or playing));
  select x into nm from unnest(array['Bot Ada', 'Bot Max', 'Bot Zoe', 'Bot Rex']) with ordinality as t(x, o)
   where not exists (select 1 from walls.players where room_id = a.rid and not has_left and nickname = x)
   order by o limit 1;
  -- last_seen = infinity: a bot is always "connected" and never timed out for being away.
  insert into walls.players (room_id, token, nickname, slot, is_bot, bot_level, last_seen)
    values (a.rid, gen_random_uuid(), coalesce(nm, 'Bot'), coalesce(s, 0), true, p_level, 'infinity');
  perform walls.bump(a.rid);
  return walls.state(a.rid, a.pid);
end $$;

create or replace function public.walls_remove_bot(p_code text, p_token uuid, p_bot uuid) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare a record; rm walls.rooms;
begin
  a := walls.auth(p_code, p_token);
  select * into rm from walls.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can remove bots.'; end if;
  if rm.phase = 'play' then raise exception 'Bots can only be removed between games.'; end if;
  delete from walls.players where id = p_bot and room_id = a.rid and is_bot;
  perform walls.bump(a.rid);
  return walls.state(a.rid, a.pid);
end $$;

-- Plays a bot's turn. p_kind: 'move' (to cell p_r, p_c) or 'wall' (corner p_r, p_c, direction p_o).
-- It goes through the same checks as a person's move, so a bot can't cheat either.
create or replace function public.walls_bot_act(p_code text, p_token uuid, p_bot uuid, p_kind text,
                                                p_r int, p_c int, p_o text default null) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare a record; bot walls.players;
begin
  a := walls.auth(p_code, p_token);
  select * into bot from walls.players where id = p_bot and room_id = a.rid and is_bot and not has_left;
  if bot.id is null then raise exception 'That is not a bot in this game.'; end if;
  if p_kind = 'wall' then
    perform public.walls_place_wall(p_code, bot.token, p_r, p_c, p_o);
  else
    perform public.walls_move(p_code, bot.token, p_r, p_c);
  end if;
  update walls.players set last_seen = 'infinity' where id = bot.id;
  return walls.state(a.rid, a.pid);
end $$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'walls\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
