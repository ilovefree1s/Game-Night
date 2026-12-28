-- Walled In: a pawn-and-walls race for 2 to 4 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
--
-- Board: 9x9 cells, row 0 at the top. A cell is numbered r * 9 + c.
-- Walls sit on the 8x8 grid of inner corners; a corner is numbered r * 8 + c.
--   hwalls: a wall under row r, covering columns c and c+1 (blocks moving up/down).
--   vwalls: a wall right of column c, covering rows r and r+1 (blocks moving left/right).

drop schema if exists walls cascade;
create schema walls;

create table walls.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',   -- lobby | play | done
  turn_timer    int not null default 0,          -- seconds per turn, 0 = no limit
  turn_id       uuid,
  turn_ends_at  timestamptz,
  winner_id     uuid,
  hwalls        int[] not null default '{}',
  vwalls        int[] not null default '{}',
  event         jsonb,
  event_seq     int not null default 0,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table walls.players (
  id         uuid primary key default gen_random_uuid(),
  room_id    uuid not null references walls.rooms(id) on delete cascade,
  token      uuid not null,
  nickname   text not null,
  slot       int not null,                       -- color
  playing    boolean not null default false,
  turn_order int not null default 0,
  side       text,                               -- bottom | left | top | right (where the pawn starts)
  goal       text,                               -- r0 | r8 | c0 | c8 (the line it must reach)
  r          int not null default 0,
  c          int not null default 0,
  walls_left int not null default 0,
  has_left   boolean not null default false,
  last_seen  timestamptz not null default now(),
  joined_at  timestamptz not null default now(),
  unique (room_id, token)
);
create index on walls.players (room_id);

drop table if exists public.walls_pings;
create table public.walls_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.walls_pings enable row level security;
create policy "anyone can read pings" on public.walls_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.walls_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function walls.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function walls.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function walls.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update walls.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.walls_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function walls.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from walls.rooms where code = c);
  end loop;
  return c;
end $$;

create function walls.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from walls.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function walls.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from walls.players
   where room_id = rid and not has_left and walls.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update walls.rooms set host_id = nh where id = rid; end if;
end $$;

create function walls.say(rid uuid, ev jsonb) returns void language sql as $$
  update walls.rooms set event = ev, event_seq = event_seq + 1 where id = rid
$$;

-- ---------------------------------------------------------------- board rules

-- Can a pawn step between two neighbouring cells? (On the board, and no wall in between.)
create function walls.open(h int[], v int[], r1 int, c1 int, r2 int, c2 int) returns boolean
language sql immutable as $$
  select case
    when r2 < 0 or r2 > 8 or c2 < 0 or c2 > 8 then false
    when c1 = c2 and abs(r1 - r2) = 1 then
      not ((c1 <= 7 and (least(r1, r2) * 8 + c1) = any (h)) or (c1 >= 1 and (least(r1, r2) * 8 + c1 - 1) = any (h)))
    when r1 = r2 and abs(c1 - c2) = 1 then
      not ((r1 <= 7 and (r1 * 8 + least(c1, c2)) = any (v)) or (r1 >= 1 and ((r1 - 1) * 8 + least(c1, c2)) = any (v)))
    else false
  end
$$;

-- Is there still some route from this cell to the goal line? (Other pawns don't count as blocking.)
create function walls.has_path(h int[], v int[], r0 int, c0 int, goal text) returns boolean
language plpgsql immutable as $$
declare
  seen boolean[] := array_fill(false, array[81]);
  queue int[] := array[r0 * 9 + c0];
  head int := 1;
  cur int; r int; c int; nr int; nc int; d int;
  dr constant int[] := array[-1, 1, 0, 0];
  dc constant int[] := array[0, 0, -1, 1];
begin
  seen[r0 * 9 + c0 + 1] := true;
  while head <= array_length(queue, 1) loop
    cur := queue[head]; head := head + 1;
    r := cur / 9; c := cur % 9;
    if (goal = 'r0' and r = 0) or (goal = 'r8' and r = 8) or (goal = 'c0' and c = 0) or (goal = 'c8' and c = 8) then
      return true;
    end if;
    for d in 1..4 loop
      nr := r + dr[d]; nc := c + dc[d];
      if walls.open(h, v, r, c, nr, nc) and not seen[nr * 9 + nc + 1] then
        seen[nr * 9 + nc + 1] := true;
        queue := queue || (nr * 9 + nc);
      end if;
    end loop;
  end loop;
  return false;
end $$;

-- Every cell this player's pawn may move to right now, including jumps over a neighbouring pawn.
create function walls.moves(rid uuid, pid uuid) returns int[] language plpgsql stable as $$
declare
  rm walls.rooms;
  me walls.players;
  occ int[];
  res int[] := '{}';
  d int; p int; nr int; nc int; jr int; jc int; sr int; sc int;
  dr constant int[] := array[-1, 1, 0, 0];
  dc constant int[] := array[0, 0, -1, 1];
begin
  select * into rm from walls.rooms where id = rid;
  select * into me from walls.players where id = pid;
  if me.id is null or not me.playing then return res; end if;
  select coalesce(array_agg(x.r * 9 + x.c), '{}') into occ
    from walls.players x where x.room_id = rid and x.playing and x.id <> pid;
  for d in 1..4 loop
    nr := me.r + dr[d]; nc := me.c + dc[d];
    if not walls.open(rm.hwalls, rm.vwalls, me.r, me.c, nr, nc) then continue; end if;
    if not ((nr * 9 + nc) = any (occ)) then
      res := res || (nr * 9 + nc);
      continue;
    end if;
    -- A pawn is in the way: hop straight over it if possible...
    jr := nr + dr[d]; jc := nc + dc[d];
    if walls.open(rm.hwalls, rm.vwalls, nr, nc, jr, jc) and not ((jr * 9 + jc) = any (occ)) then
      res := res || (jr * 9 + jc);
    else
      -- ...otherwise step diagonally to either side of it.
      for p in 1..4 loop
        if (dr[p] = 0) = (dr[d] = 0) then continue; end if;
        sr := nr + dr[p]; sc := nc + dc[p];
        if walls.open(rm.hwalls, rm.vwalls, nr, nc, sr, sc) and not ((sr * 9 + sc) = any (occ))
           and not ((sr * 9 + sc) = any (res)) then
          res := res || (sr * 9 + sc);
        end if;
      end loop;
    end if;
  end loop;
  return res;
end $$;

-- Passes the turn to the next player still in the game (or ends it if only one is left).
create function walls.next_turn(rid uuid) returns void language plpgsql as $$
declare
  rm walls.rooms;
  cur int;
  nxt uuid;
  n int;
begin
  select * into rm from walls.rooms where id = rid;
  if rm.phase <> 'play' then return; end if;
  select count(*) into n from walls.players where room_id = rid and playing;
  if n <= 1 then
    select id into nxt from walls.players where room_id = rid and playing limit 1;
    update walls.rooms set phase = 'done', winner_id = nxt, turn_id = null, turn_ends_at = null where id = rid;
    return;
  end if;
  select turn_order into cur from walls.players where id = rm.turn_id;
  select id into nxt from walls.players
   where room_id = rid and playing and turn_order > coalesce(cur, -1) order by turn_order limit 1;
  if nxt is null then
    select id into nxt from walls.players where room_id = rid and playing order by turn_order limit 1;
  end if;
  update walls.rooms set turn_id = nxt,
    turn_ends_at = case when rm.turn_timer > 0 then now() + make_interval(secs => rm.turn_timer) end
  where id = rid;
end $$;

-- Timers and housekeeping, run on the server clock whenever any phone checks in.
create function walls.tick(rid uuid) returns void language plpgsql as $$
declare
  rm walls.rooms;
  tp walls.players;
  changed boolean := false;
  gone record;
begin
  select * into rm from walls.rooms where id = rid for update;
  if not found then return; end if;

  if not exists (select 1 from walls.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform walls.pick_host(rid);
    if (select host_id from walls.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;

  if rm.phase = 'play' then
    -- Players who left the game give up their pawn.
    for gone in select id from walls.players where room_id = rid and playing and has_left loop
      update walls.players set playing = false where id = gone.id;
      perform walls.say(rid, jsonb_build_object('type', 'left', 'player_id', gone.id));
      changed := true;
    end loop;
    select * into tp from walls.players where id = rm.turn_id;
    if changed and (tp.id is null or not tp.playing or (select count(*) from walls.players where room_id = rid and playing) <= 1) then
      perform walls.next_turn(rid);
    elsif tp.id is not null and tp.playing and (
            (rm.turn_ends_at is not null and now() >= rm.turn_ends_at)
            or tp.last_seen < now() - interval '30 seconds'
            or (tp.walls_left = 0 and cardinality(walls.moves(rid, tp.id)) = 0)) then
      -- Out of time, disconnected, or completely stuck: the turn is skipped.
      perform walls.say(rid, jsonb_build_object('type', 'skip', 'player_id', tp.id));
      perform walls.next_turn(rid);
      changed := true;
    end if;
  end if;

  if changed then perform walls.bump(rid); end if;
end $$;

create function walls.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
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
        'connected', walls.connected(p.last_seen)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from walls.players p where p.room_id = rid and (not p.has_left or p.playing)));
end $$;

create function walls.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from walls.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from walls.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from walls.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from walls.rooms where id = rid for update skip locked;
  if found then update walls.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.walls_current_lobby() returns jsonb
language sql stable security definer set search_path = walls, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from walls.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from walls.players where room_id = r.id and not has_left))
  from walls.rooms r
  where exists (select 1 from walls.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.walls_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.walls_pings where room_id in
    (select id from walls.rooms where updated_at < now() - interval '12 hours');
  delete from walls.rooms where updated_at < now() - interval '12 hours';
  insert into walls.rooms (code) values (walls.gen_code()) returning id into rid;
  insert into walls.players (room_id, token, nickname, slot)
    values (rid, p_token, walls.clean_nick(rid, p_nickname), 0) returning id into pid;
  update walls.rooms set host_id = pid where id = rid;
  perform walls.bump(rid);
  return walls.state(rid, pid);
end $$;

create or replace function public.walls_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare
  rm walls.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from walls.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from walls.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update walls.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from walls.players where room_id = rm.id and not has_left;
    if n >= 4 then raise exception 'That lobby is full (4 players).'; end if;
    select min(g) into s from generate_series(0, 3) g
     where g not in (select slot from walls.players where room_id = rm.id and (not has_left or playing));
    insert into walls.players (room_id, token, nickname, slot)
      values (rm.id, p_token, walls.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform walls.bump(rm.id);
  return walls.state(rm.id, pid);
end $$;

create or replace function public.walls_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare a record;
begin
  a := walls.auth(p_code, p_token);
  perform walls.tick(a.rid);
  return walls.state(a.rid, a.pid);
end $$;

create or replace function public.walls_set_timer(p_code text, p_token uuid, p_seconds int) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare a record; rm walls.rooms;
begin
  a := walls.auth(p_code, p_token);
  select * into rm from walls.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase = 'play' then raise exception 'Settings can only be changed between games.'; end if;
  if p_seconds in (0, 30, 60, 120) then
    update walls.rooms set turn_timer = p_seconds where id = a.rid;
    perform walls.bump(a.rid);
  end if;
  return walls.state(a.rid, a.pid);
end $$;

create or replace function public.walls_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare
  a record;
  rm walls.rooms;
  n int;
  sides text[];
  p record;
  i int := 0;
  sd text;
begin
  a := walls.auth(p_code, p_token);
  select * into rm from walls.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase = 'play' then return walls.state(a.rid, a.pid); end if;
  select count(*) into n from walls.players where room_id = a.rid and not has_left and walls.connected(last_seen);
  if n < 2 then raise exception 'You need at least 2 players to start.'; end if;
  n := least(n, 4);
  sides := case n when 2 then array['bottom', 'top'] when 3 then array['bottom', 'left', 'top']
                  else array['bottom', 'left', 'top', 'right'] end;

  update walls.players set playing = false where room_id = a.rid;
  for p in
    select id from walls.players
     where room_id = a.rid and not has_left and walls.connected(last_seen)
     order by joined_at, id limit 4
  loop
    i := i + 1; sd := sides[i];
    update walls.players set
      playing = true, turn_order = i, side = sd,
      goal = case sd when 'bottom' then 'r0' when 'top' then 'r8' when 'left' then 'c8' else 'c0' end,
      r = case sd when 'bottom' then 8 when 'top' then 0 else 4 end,
      c = case sd when 'left' then 0 when 'right' then 8 else 4 end,
      walls_left = case n when 2 then 10 when 3 then 7 else 5 end
    where id = p.id;
  end loop;

  update walls.rooms set phase = 'play', hwalls = '{}', vwalls = '{}', winner_id = null, event = null,
    turn_id = (select id from walls.players where room_id = a.rid and playing order by random() limit 1),
    turn_ends_at = case when rm.turn_timer > 0 then now() + make_interval(secs => rm.turn_timer) end
  where id = a.rid;
  perform walls.bump(a.rid);
  return walls.state(a.rid, a.pid);
end $$;

create or replace function public.walls_move(p_code text, p_token uuid, p_r int, p_c int) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare a record; rm walls.rooms; me walls.players;
begin
  a := walls.auth(p_code, p_token);
  perform walls.tick(a.rid);
  select * into rm from walls.rooms where id = a.rid for update;
  if rm.phase <> 'play' then raise exception 'The game is not running.'; end if;
  if rm.turn_id is distinct from a.pid then raise exception 'It is not your turn.'; end if;
  if p_r is null or p_c is null or p_r < 0 or p_r > 8 or p_c < 0 or p_c > 8
     or not ((p_r * 9 + p_c) = any (walls.moves(a.rid, a.pid))) then
    raise exception 'You can''t move there.';
  end if;
  select * into me from walls.players where id = a.pid;
  update walls.players set r = p_r, c = p_c where id = a.pid;
  perform walls.say(a.rid, jsonb_build_object('type', 'move', 'player_id', a.pid,
    'from', me.r * 9 + me.c, 'to', p_r * 9 + p_c));
  if (me.goal = 'r0' and p_r = 0) or (me.goal = 'r8' and p_r = 8)
     or (me.goal = 'c0' and p_c = 0) or (me.goal = 'c8' and p_c = 8) then
    update walls.rooms set phase = 'done', winner_id = a.pid, turn_id = null, turn_ends_at = null where id = a.rid;
  else
    perform walls.next_turn(a.rid);
  end if;
  perform walls.bump(a.rid);
  return walls.state(a.rid, a.pid);
end $$;

-- p_o is 'h' or 'v'; (p_r, p_c) is the inner corner (0..7) at the middle of the wall.
create or replace function public.walls_place_wall(p_code text, p_token uuid, p_r int, p_c int, p_o text) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare
  a record;
  rm walls.rooms;
  me walls.players;
  k int;
  h int[];
  v int[];
  p record;
begin
  a := walls.auth(p_code, p_token);
  perform walls.tick(a.rid);
  select * into rm from walls.rooms where id = a.rid for update;
  select * into me from walls.players where id = a.pid;
  if rm.phase <> 'play' then raise exception 'The game is not running.'; end if;
  if rm.turn_id is distinct from a.pid then raise exception 'It is not your turn.'; end if;
  if me.walls_left <= 0 then raise exception 'You have no walls left.'; end if;
  if p_r is null or p_c is null or p_r < 0 or p_r > 7 or p_c < 0 or p_c > 7 or p_o is null or p_o not in ('h', 'v') then
    raise exception 'That is not a valid wall spot.';
  end if;
  k := p_r * 8 + p_c;
  h := rm.hwalls; v := rm.vwalls;
  if k = any (h) or k = any (v)
     or (p_o = 'h' and ((p_c > 0 and (k - 1) = any (h)) or (p_c < 7 and (k + 1) = any (h))))
     or (p_o = 'v' and ((p_r > 0 and (k - 8) = any (v)) or (p_r < 7 and (k + 8) = any (v)))) then
    raise exception 'That wall overlaps another wall.';
  end if;
  if p_o = 'h' then h := h || k; else v := v || k; end if;
  for p in select x.r, x.c, x.goal from walls.players x where x.room_id = a.rid and x.playing loop
    if not walls.has_path(h, v, p.r, p.c, p.goal) then
      raise exception 'That wall would completely block a player. There must always be a way through.';
    end if;
  end loop;
  update walls.rooms set hwalls = h, vwalls = v where id = a.rid;
  update walls.players set walls_left = walls_left - 1 where id = a.pid;
  perform walls.say(a.rid, jsonb_build_object('type', 'wall', 'player_id', a.pid, 'k', k, 'o', p_o));
  perform walls.next_turn(a.rid);
  perform walls.bump(a.rid);
  return walls.state(a.rid, a.pid);
end $$;

-- Back to the lobby with everyone still in the room.
create or replace function public.walls_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare a record; rm walls.rooms;
begin
  a := walls.auth(p_code, p_token);
  select * into rm from walls.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update walls.players set playing = false where room_id = a.rid;
    update walls.rooms set phase = 'lobby', turn_id = null, turn_ends_at = null, winner_id = null,
      hwalls = '{}', vwalls = '{}', event = null where id = a.rid;
    perform walls.bump(a.rid);
  end if;
  return walls.state(a.rid, a.pid);
end $$;

create or replace function public.walls_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare a record; rm walls.rooms;
begin
  a := walls.auth(p_code, p_token);
  select * into rm from walls.rooms where id = a.rid for update;
  update walls.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform walls.pick_host(a.rid); end if;
  perform walls.bump(a.rid);
  perform walls.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- bots
-- (This section is also available on its own as upgrade-bots.sql.)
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

-- Give up: only when everyone else still playing is a computer. The one closest to its line wins.
create or replace function public.walls_give_up(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = walls, public, pg_temp as $$
declare a record; rm walls.rooms; w uuid;
begin
  a := walls.auth(p_code, p_token);
  select * into rm from walls.rooms where id = a.rid for update;
  if rm.phase <> 'play' or not exists (select 1 from walls.players where id = a.pid and playing) then return walls.state(a.rid, a.pid); end if;
  if exists (select 1 from walls.players where room_id = a.rid and playing and not has_left and not is_bot and id <> a.pid) then raise exception 'You can only give up against computer players.'; end if;
  select id into w from walls.players where room_id = a.rid and playing and is_bot
   order by case goal when 'r0' then r when 'r8' then 8 - r when 'c0' then c else 8 - c end, turn_order limit 1;
  perform walls.say(a.rid, jsonb_build_object('type', 'quit', 'player_id', a.pid));
  update walls.rooms set phase = 'done', winner_id = w, turn_id = null, turn_ends_at = null where id = a.rid;
  perform walls.bump(a.rid);
  return walls.state(a.rid, a.pid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema walls from anon, authenticated;
    grant select on public.walls_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'walls\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
