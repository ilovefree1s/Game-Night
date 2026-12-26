-- Dragon's Path: a path-laying game for 2 to 8 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
--
-- The board is 6 x 6. Every tile has 8 ports, two on each side, numbered clockwise:
--   0,1 = top (left, right)   2,3 = right (upper, lower)   4,5 = bottom (right, left)   6,7 = left (lower, upper)
-- and 4 paths joining them in pairs. A dragon sits on a port of the empty square it is facing.
-- On your turn you lay a tile on that square; every dragon facing it follows its path as far as it goes.
-- Run off the board, or meet another dragon head-on, and you are out. Hands are private to each phone.

drop schema if exists dpath cascade;
create schema dpath;

-- conn[p + 1] = the port that port p is joined to, before the tile is turned.
create table dpath.tiles (
  id   int primary key,
  conn int[] not null
);

create table dpath.rooms (
  id         uuid primary key default gen_random_uuid(),
  code       text unique not null,
  host_id    uuid,
  phase      text not null default 'lobby',     -- lobby | play | over
  turn_id    uuid,
  turn_at    timestamptz,
  board      jsonb not null default '{}',       -- "square number (row * 6 + col)" -> { id, rot, conn (as laid) }
  deck       int[] not null default '{}',
  winner_ids uuid[] not null default '{}',
  out_count  int not null default 0,
  event      jsonb,                             -- the last tile laid and where every dragon went, for the animation
  event_seq  int not null default 0,
  version    bigint not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table dpath.players (
  id         uuid primary key default gen_random_uuid(),
  room_id    uuid not null references dpath.rooms(id) on delete cascade,
  token      uuid not null,
  nickname   text not null,
  slot       int not null,
  playing    boolean not null default false,
  alive      boolean not null default false,
  r          int, c int, p int,                 -- the square this dragon faces, and the port it sits on
  hand       int[] not null default '{}',
  turn_order int,
  out_order  int,                               -- 1 = first one out
  has_left   boolean not null default false,
  last_seen  timestamptz not null default now(),
  joined_at  timestamptz not null default now(),
  unique (room_id, token)
);
create index on dpath.players (room_id);

drop table if exists public.dpath_pings;
create table public.dpath_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.dpath_pings enable row level security;
create policy "anyone can read pings" on public.dpath_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.dpath_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function dpath.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function dpath.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function dpath.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update dpath.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.dpath_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function dpath.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from dpath.rooms where code = c);
  end loop;
  return c;
end $$;

create function dpath.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from dpath.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function dpath.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from dpath.players
   where room_id = rid and not has_left and dpath.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update dpath.rooms set host_id = nh where id = rid; end if;
end $$;

-- A tile's connections after k quarter-turns clockwise, as a json array indexed by port.
create function dpath.turned(conn int[], k int) returns jsonb language sql immutable as $$
  select jsonb_agg((conn[((np - 2 * k) % 8 + 8) % 8 + 1] + 2 * k) % 8 order by np) from generate_series(0, 7) np
$$;

-- ---------------------------------------------------------------- game flow

-- Tops every living player's hand back up to 3 while tiles last, one tile each in turn order from `first`.
create function dpath.deal(rid uuid, first int) returns void language plpgsql as $$
declare
  pl record;
  dk int[];
  gave boolean;
begin
  select deck into dk from dpath.rooms where id = rid;
  loop
    gave := false;
    for pl in select id from dpath.players where room_id = rid and playing and alive
               order by (turn_order < first), turn_order loop
      exit when coalesce(cardinality(dk), 0) = 0;
      if (select cardinality(hand) from dpath.players where id = pl.id) < 3 then
        update dpath.players set hand = array_append(hand, dk[1]) where id = pl.id;
        dk := dk[2:];
        gave := true;
      end if;
    end loop;
    exit when not gave or coalesce(cardinality(dk), 0) = 0;
  end loop;
  update dpath.rooms set deck = coalesce(dk, '{}') where id = rid;
end $$;

-- Lays a tile for the player whose turn it is, moves the dragons, and works out what happens next.
create function dpath.lay(rid uuid, pid uuid, p_tile int, p_rot int) returns void language plpgsql as $$
declare
  rm dpath.rooms;
  me dpath.players;
  opp constant int[] := array[5, 4, 7, 6, 1, 0, 3, 2];   -- the same point, seen from the square next door
  conn jsonb;
  sq int;
  m record;
  cr int; cc int; cp int; q int; guard int;
  t jsonb;
  path jsonb;
  moves jsonb := '[]'::jsonb;
  dead boolean; crash boolean;
  out_now uuid[] := '{}';
  crashers uuid[];
  n_alive int;
  nxt uuid;
  x uuid;
begin
  select * into rm from dpath.rooms where id = rid;
  select * into me from dpath.players where id = pid;
  select dpath.turned(tl.conn, p_rot) into conn from dpath.tiles tl where tl.id = p_tile;
  sq := me.r * 6 + me.c;
  rm.board := rm.board || jsonb_build_object(sq::text, jsonb_build_object('id', p_tile, 'rot', p_rot, 'conn', conn));
  update dpath.players set hand = array_remove(hand, p_tile) where id = pid;

  -- Two dragons sitting at the two ends of one new path meet head-on: both are out.
  select coalesce(array_agg(x1.id), '{}') into crashers
    from dpath.players x1 join dpath.players x2 on x2.room_id = x1.room_id and x2.id <> x1.id
   where x1.room_id = rid and x1.playing and x1.alive and x2.playing and x2.alive
     and x1.r = me.r and x1.c = me.c and x2.r = me.r and x2.c = me.c and x2.p = (conn ->> x1.p)::int;

  for m in select * from dpath.players where room_id = rid and playing and alive and r = me.r and c = me.c
            order by turn_order loop
    cr := m.r; cc := m.c; cp := m.p; path := '[]'::jsonb; dead := false; guard := 0;
    crash := m.id = any (crashers);
    loop
      t := rm.board -> (cr * 6 + cc)::text;
      exit when t is null or guard > 80;
      guard := guard + 1;
      q := (t -> 'conn' ->> cp)::int;
      path := path || jsonb_build_array(jsonb_build_array(cr, cc, cp, q));
      if crash then dead := true; cp := q; exit; end if;
      if (q / 2 = 0 and cr = 0) or (q / 2 = 1 and cc = 5) or (q / 2 = 2 and cr = 5) or (q / 2 = 3 and cc = 0) then
        dead := true; cp := q; exit;                    -- ran off the edge of the board
      end if;
      if q / 2 = 0 then cr := cr - 1; elsif q / 2 = 1 then cc := cc + 1; elsif q / 2 = 2 then cr := cr + 1; else cc := cc - 1; end if;
      cp := opp[q + 1];
    end loop;
    update dpath.players set r = cr, c = cc, p = cp, alive = not dead where id = m.id;
    if dead then out_now := array_append(out_now, m.id); end if;
    moves := moves || jsonb_build_array(jsonb_build_object('player_id', m.id, 'path', path, 'out', dead, 'crash', crash));
  end loop;

  -- Everyone knocked out by this tile leaves together; their tiles go back under the deck.
  if cardinality(out_now) > 0 then
    rm.out_count := rm.out_count + 1;
    select coalesce(rm.deck, '{}') || coalesce(array_agg(h order by random()), '{}') into rm.deck
      from dpath.players pl, unnest(pl.hand) h where pl.id = any (out_now);
    update dpath.players set hand = '{}', out_order = rm.out_count where id = any (out_now);
  end if;

  update dpath.rooms set board = rm.board, deck = rm.deck, out_count = rm.out_count,
    event = jsonb_build_object('type', 'lay', 'player_id', pid, 'sq', sq, 'moves', moves),
    event_seq = event_seq + 1 where id = rid;
  perform dpath.deal(rid, me.turn_order);

  select count(*) into n_alive from dpath.players where room_id = rid and playing and alive;
  -- Whose turn next: the next living player (in turn order) who still has a tile to lay.
  select id into nxt from dpath.players
   where room_id = rid and playing and alive and cardinality(hand) > 0 and id <> pid
   order by (turn_order < me.turn_order), turn_order limit 1;
  if nxt is null and n_alive >= 2 then
    select id into nxt from dpath.players where id = pid and alive and cardinality(hand) > 0;
  end if;

  if n_alive <= 1 or nxt is null then
    if n_alive = 0 then
      update dpath.rooms set phase = 'over', turn_id = null, winner_ids = out_now where id = rid;   -- they went out together
    else
      update dpath.rooms set phase = 'over', turn_id = null, winner_ids = array(
        select id from dpath.players where room_id = rid and playing and alive order by turn_order) where id = rid;
    end if;
  else
    update dpath.rooms set turn_id = nxt, turn_at = now() where id = rid;
  end if;
end $$;

create function dpath.tick(rid uuid) returns void language plpgsql as $$
declare
  rm dpath.rooms;
  tp dpath.players;
  changed boolean := false;
begin
  select * into rm from dpath.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from dpath.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform dpath.pick_host(rid);
    if (select host_id from dpath.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' then
    select * into tp from dpath.players where id = rm.turn_id;
    -- Whoever's turn it is has walked away: a tile from their hand is laid for them so the game keeps moving.
    if tp.id is not null and (tp.has_left or tp.last_seen < now() - interval '25 seconds') then
      perform dpath.lay(rid, tp.id, tp.hand[1 + floor(random() * cardinality(tp.hand))::int], floor(random() * 4)::int);
      changed := true;
    end if;
  end if;
  if changed then perform dpath.bump(rid); end if;
end $$;

create function dpath.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm dpath.rooms; me dpath.players;
begin
  select * into rm from dpath.rooms where id = rid;
  select * into me from dpath.players where id = pid;
  return jsonb_build_object(
    'now', dpath.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'turn_id', rm.turn_id, 'winner_ids', to_jsonb(rm.winner_ids), 'deck_count', coalesce(cardinality(rm.deck), 0)),
    'board', rm.board,
    'event', rm.event, 'event_seq', rm.event_seq,
    'hand', (select coalesce(jsonb_agg(jsonb_build_object('id', tl.id, 'conn', to_jsonb(tl.conn)) order by h.ord), '[]'::jsonb)
               from unnest(me.hand) with ordinality h(id, ord) join dpath.tiles tl on tl.id = h.id),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'playing', p.playing, 'alive', p.alive,
        'r', p.r, 'c', p.c, 'p', p.p, 'tiles', cardinality(p.hand), 'turn_order', p.turn_order, 'out_order', p.out_order,
        'connected', dpath.connected(p.last_seen)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from dpath.players p where p.room_id = rid and (not p.has_left or p.playing)));
end $$;

create function dpath.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from dpath.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from dpath.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from dpath.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from dpath.rooms where id = rid for update skip locked;
  if found then update dpath.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.dpath_current_lobby() returns jsonb
language sql stable security definer set search_path = dpath, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from dpath.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from dpath.players where room_id = r.id and not has_left))
  from dpath.rooms r
  where exists (select 1 from dpath.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.dpath_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dpath, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.dpath_pings where room_id in
    (select id from dpath.rooms where updated_at < now() - interval '12 hours');
  delete from dpath.rooms where updated_at < now() - interval '12 hours';
  insert into dpath.rooms (code) values (dpath.gen_code()) returning id into rid;
  insert into dpath.players (room_id, token, nickname, slot)
    values (rid, p_token, dpath.clean_nick(rid, p_nickname), 0) returning id into pid;
  update dpath.rooms set host_id = pid where id = rid;
  perform dpath.bump(rid);
  return dpath.state(rid, pid);
end $$;

create or replace function public.dpath_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dpath, public, pg_temp as $$
declare
  rm dpath.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from dpath.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from dpath.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update dpath.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from dpath.players where room_id = rm.id and not has_left;
    if n >= 8 then raise exception 'That lobby is full (8 players).'; end if;
    select min(g) into s from generate_series(0, 7) g
     where g not in (select slot from dpath.players where room_id = rm.id and (not has_left or playing));
    insert into dpath.players (room_id, token, nickname, slot)
      values (rm.id, p_token, dpath.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform dpath.bump(rm.id);
  return dpath.state(rm.id, pid);
end $$;

create or replace function public.dpath_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dpath, public, pg_temp as $$
declare a record;
begin
  a := dpath.auth(p_code, p_token);
  perform dpath.tick(a.rid);
  return dpath.state(a.rid, a.pid);
end $$;

-- Shuffles the tiles, spreads the dragons around the edge of the board, deals 3 tiles each.
create or replace function public.dpath_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dpath, public, pg_temp as $$
declare
  a record;
  rm dpath.rooms;
  n int;
  pl record;
  j int := 0;
  off int := floor(random() * 48)::int;
  e int; side int; k int;
begin
  a := dpath.auth(p_code, p_token);
  select * into rm from dpath.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase = 'play' then return dpath.state(a.rid, a.pid); end if;
  select count(*) into n from dpath.players where room_id = a.rid and not has_left and dpath.connected(last_seen);
  if n < 2 then raise exception 'You need at least 2 players.'; end if;
  n := least(n, 8);

  update dpath.players set playing = false, alive = false, hand = '{}', r = null, c = null, p = null,
    turn_order = null, out_order = null where room_id = a.rid;
  for pl in select id from dpath.players
             where room_id = a.rid and not has_left and dpath.connected(last_seen) order by random() limit 8 loop
    -- 48 notches run clockwise round the edge; players are spaced evenly with a little wobble.
    e := (off + (j * 48) / n + floor(random() * greatest(1, 48 / n - 2))::int) % 48;
    side := e / 12; k := e % 12;
    update dpath.players set playing = true, alive = true, turn_order = j,
      r = case side when 0 then 0 when 1 then k / 2 when 2 then 5 else 5 - k / 2 end,
      c = case side when 0 then k / 2 when 1 then 5 when 2 then 5 - k / 2 else 0 end,
      p = side * 2 + k % 2
    where id = pl.id;
    j := j + 1;
  end loop;

  update dpath.rooms set phase = 'play', board = '{}', winner_ids = '{}', out_count = 0, event = null,
    event_seq = event_seq + 1, deck = array(select id from dpath.tiles order by random()), turn_at = now(),
    turn_id = (select id from dpath.players where room_id = a.rid and playing and turn_order = 0)
  where id = a.rid;
  perform dpath.deal(a.rid, 0);
  perform dpath.bump(a.rid);
  return dpath.state(a.rid, a.pid);
end $$;

-- Lay one of my tiles, turned p_rot quarter-turns clockwise, on the square my dragon is facing.
create or replace function public.dpath_play(p_code text, p_token uuid, p_tile int, p_rot int) returns jsonb
language plpgsql security definer set search_path = dpath, public, pg_temp as $$
declare a record; rm dpath.rooms; me dpath.players;
begin
  a := dpath.auth(p_code, p_token);
  select * into rm from dpath.rooms where id = a.rid for update;
  select * into me from dpath.players where id = a.pid;
  if rm.phase <> 'play' then raise exception 'There is no game on.'; end if;
  if rm.turn_id is distinct from a.pid then raise exception 'It is not your turn.'; end if;
  if p_tile is null or not (p_tile = any (me.hand)) then raise exception 'That tile is not in your hand.'; end if;
  if p_rot is null or p_rot < 0 or p_rot > 3 then raise exception 'Bad rotation.'; end if;
  perform dpath.lay(a.rid, a.pid, p_tile, p_rot);
  perform dpath.bump(a.rid);
  return dpath.state(a.rid, a.pid);
end $$;

create or replace function public.dpath_back_to_lobby(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dpath, public, pg_temp as $$
declare a record; rm dpath.rooms;
begin
  a := dpath.auth(p_code, p_token);
  select * into rm from dpath.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  update dpath.players set playing = false, alive = false, hand = '{}' where room_id = a.rid;
  update dpath.rooms set phase = 'lobby', turn_id = null, board = '{}', event = null, winner_ids = '{}' where id = a.rid;
  perform dpath.bump(a.rid);
  return dpath.state(a.rid, a.pid);
end $$;

create or replace function public.dpath_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = dpath, public, pg_temp as $$
declare a record; rm dpath.rooms;
begin
  a := dpath.auth(p_code, p_token);
  select * into rm from dpath.rooms where id = a.rid for update;
  update dpath.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform dpath.pick_host(a.rid); end if;
  perform dpath.bump(a.rid);
  perform dpath.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema dpath from anon, authenticated;
    grant select on public.dpath_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'dpath\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
-- Dragon's Path: the 35 tiles (every different way of joining 8 ports in pairs, not counting turns).
insert into dpath.tiles (id, conn) values
(1, '{1,0,3,2,5,4,7,6}'),
(2, '{1,0,3,2,6,7,4,5}'),
(3, '{1,0,3,2,7,6,5,4}'),
(4, '{1,0,4,6,2,7,3,5}'),
(5, '{1,0,4,7,2,6,5,3}'),
(6, '{1,0,5,6,7,2,3,4}'),
(7, '{1,0,5,7,6,2,4,3}'),
(8, '{1,0,6,4,3,7,2,5}'),
(9, '{1,0,6,5,7,3,2,4}'),
(10, '{1,0,6,7,5,4,2,3}'),
(11, '{1,0,7,4,3,6,5,2}'),
(12, '{1,0,7,5,6,3,4,2}'),
(13, '{1,0,7,6,5,4,3,2}'),
(14, '{2,3,0,1,6,7,4,5}'),
(15, '{2,3,0,1,7,6,5,4}'),
(16, '{2,4,0,6,1,7,3,5}'),
(17, '{2,4,0,7,1,6,5,3}'),
(18, '{2,5,0,6,7,1,3,4}'),
(19, '{2,5,0,7,6,1,4,3}'),
(20, '{2,6,0,4,3,7,1,5}'),
(21, '{2,6,0,5,7,3,1,4}'),
(22, '{2,7,0,4,3,6,5,1}'),
(23, '{2,7,0,5,6,3,4,1}'),
(24, '{3,2,1,0,7,6,5,4}'),
(25, '{3,4,6,0,1,7,2,5}'),
(26, '{3,4,7,0,1,6,5,2}'),
(27, '{3,5,6,0,7,1,2,4}'),
(28, '{3,6,5,0,7,2,1,4}'),
(29, '{4,2,1,6,0,7,3,5}'),
(30, '{4,2,1,7,0,6,5,3}'),
(31, '{4,3,6,1,0,7,2,5}'),
(32, '{4,5,6,7,0,1,2,3}'),
(33, '{4,5,7,6,0,1,3,2}'),
(34, '{5,4,7,6,1,0,3,2}'),
(35, '{7,2,1,4,3,6,5,0}')
on conflict (id) do update set conn = excluded.conn;
-- Dragon's Path: computer players. Safe to run more than once, and on top of a game in progress.
-- A bot's move is worked out here in the database, a moment after its turn starts, whenever any phone checks in.

alter table dpath.players add column if not exists is_bot boolean not null default false;
alter table dpath.players add column if not exists bot_level text;

-- Bots never host.
create or replace function dpath.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from dpath.players
   where room_id = rid and not has_left and not is_bot and dpath.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update dpath.rooms set host_id = nh where id = rid; end if;
end $$;

-- Where a dragon ends up from (r0, c0, port p0) on a board, and whether that takes it off the edge.
create or replace function dpath.walk(board jsonb, r0 int, c0 int, p0 int,
                                      out r int, out c int, out p int, out dead boolean) language plpgsql immutable as $$
declare
  opp constant int[] := array[5, 4, 7, 6, 1, 0, 3, 2];
  t jsonb; q int; guard int := 0;
begin
  r := r0; c := c0; p := p0; dead := false;
  loop
    t := board -> (r * 6 + c)::text;
    exit when t is null or guard > 80;
    guard := guard + 1;
    q := (t -> 'conn' ->> p)::int;
    if (q / 2 = 0 and r = 0) or (q / 2 = 1 and c = 5) or (q / 2 = 2 and r = 5) or (q / 2 = 3 and c = 0) then
      dead := true; p := q; return;
    end if;
    if q / 2 = 0 then r := r - 1; elsif q / 2 = 1 then c := c + 1; elsif q / 2 = 2 then r := r + 1; else c := c - 1; end if;
    p := opp[q + 1];
  end loop;
end $$;

-- Picks a tile and a turn for a bot.
--   easy:   avoids going out when it can, otherwise plays anything (and one move in five it doesn't even look)
--   medium: also likes knocking others out and staying away from the edge
--   hard:   also checks how many safe moves each choice would leave it next turn
create or replace function dpath.bot_choose(rid uuid, bid uuid, out o_tile int, out o_rot int) language plpgsql as $$
declare
  rm dpath.rooms;
  me dpath.players;
  lvl text;
  h int; k int; h2 int; k2 int;
  conn jsonb; conn2 jsonb;
  b2 jsonb; b3 jsonb;
  w record; w2 record; o record;
  dead boolean;
  kills int; future int;
  s numeric; best numeric := null;
begin
  select * into rm from dpath.rooms where id = rid;
  select * into me from dpath.players where id = bid;
  lvl := coalesce(me.bot_level, 'medium');
  if lvl = 'easy' and random() < 0.2 then
    o_tile := me.hand[1 + floor(random() * cardinality(me.hand))::int]; o_rot := floor(random() * 4)::int;
    return;
  end if;
  foreach h in array me.hand loop
    for k in 0..3 loop
      select dpath.turned(tl.conn, k) into conn from dpath.tiles tl where tl.id = h;
      b2 := rm.board || jsonb_build_object((me.r * 6 + me.c)::text, jsonb_build_object('conn', conn));
      dead := exists (select 1 from dpath.players x where x.room_id = rid and x.playing and x.alive and x.id <> bid
                       and x.r = me.r and x.c = me.c and x.p = (conn ->> me.p)::int);
      if not dead then
        select * into w from dpath.walk(b2, me.r, me.c, me.p);
        dead := w.dead;
      end if;
      if dead then
        s := -1000 + random();
      elsif lvl = 'easy' then
        s := random();
      else
        kills := 0;
        for o in select x.r, x.c, x.p from dpath.players x where x.room_id = rid and x.playing and x.alive and x.id <> bid
                  and x.r = me.r and x.c = me.c loop
          select * into w2 from dpath.walk(b2, o.r, o.c, o.p);
          if w2.dead then kills := kills + 1; end if;
        end loop;
        s := kills * 4 + least(w.r, w.c, 5 - w.r, 5 - w.c) + random() * 0.5;
        if lvl = 'hard' then
          future := 0;
          if cardinality(me.hand) > 1 then
            foreach h2 in array me.hand loop
              continue when h2 = h;
              for k2 in 0..3 loop
                select dpath.turned(tl.conn, k2) into conn2 from dpath.tiles tl where tl.id = h2;
                b3 := b2 || jsonb_build_object((w.r * 6 + w.c)::text, jsonb_build_object('conn', conn2));
                select * into w2 from dpath.walk(b3, w.r, w.c, w.p);
                if not w2.dead then future := future + 1; end if;
              end loop;
            end loop;
          else
            future := 4;
          end if;
          s := s + 1.5 * future - (case when future = 0 then 50 else 0 end);
        end if;
      end if;
      if best is null or s > best then best := s; o_tile := h; o_rot := k; end if;
    end loop;
  end loop;
end $$;

create or replace function dpath.tick(rid uuid) returns void language plpgsql as $$
declare
  rm dpath.rooms;
  tp dpath.players;
  pick record;
  changed boolean := false;
begin
  select * into rm from dpath.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from dpath.players
                  where id = rm.host_id and not has_left and not is_bot and last_seen > now() - interval '20 seconds') then
    perform dpath.pick_host(rid);
    if (select host_id from dpath.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' then
    select * into tp from dpath.players where id = rm.turn_id;
    if tp.id is not null and tp.is_bot then
      if rm.turn_at < now() - interval '1.2 seconds' then          -- a short pause so you can see it "think"
        select * into pick from dpath.bot_choose(rid, tp.id);
        perform dpath.lay(rid, tp.id, pick.o_tile, pick.o_rot);
        changed := true;
      end if;
    elsif tp.id is not null and (tp.has_left or tp.last_seen < now() - interval '25 seconds') then
      perform dpath.lay(rid, tp.id, tp.hand[1 + floor(random() * cardinality(tp.hand))::int], floor(random() * 4)::int);
      changed := true;
    end if;
  end if;
  if changed then perform dpath.bump(rid); end if;
end $$;

create or replace function dpath.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm dpath.rooms; me dpath.players;
begin
  select * into rm from dpath.rooms where id = rid;
  select * into me from dpath.players where id = pid;
  return jsonb_build_object(
    'now', dpath.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'turn_id', rm.turn_id, 'winner_ids', to_jsonb(rm.winner_ids), 'deck_count', coalesce(cardinality(rm.deck), 0)),
    'board', rm.board,
    'event', rm.event, 'event_seq', rm.event_seq,
    'hand', (select coalesce(jsonb_agg(jsonb_build_object('id', tl.id, 'conn', to_jsonb(tl.conn)) order by h.ord), '[]'::jsonb)
               from unnest(me.hand) with ordinality h(id, ord) join dpath.tiles tl on tl.id = h.id),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'playing', p.playing, 'alive', p.alive,
        'r', p.r, 'c', p.c, 'p', p.p, 'tiles', cardinality(p.hand), 'turn_order', p.turn_order, 'out_order', p.out_order,
        'is_bot', p.is_bot, 'bot_level', p.bot_level,
        'connected', dpath.connected(p.last_seen)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from dpath.players p where p.room_id = rid and (not p.has_left or p.playing)));
end $$;

-- A lobby only counts as open while a person is in it.
create or replace function public.dpath_current_lobby() returns jsonb
language sql stable security definer set search_path = dpath, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from dpath.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from dpath.players where room_id = r.id and not has_left))
  from dpath.rooms r
  where exists (select 1 from dpath.players p
                 where p.room_id = r.id and not p.has_left and not p.is_bot and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.dpath_add_bot(p_code text, p_token uuid, p_level text) returns jsonb
language plpgsql security definer set search_path = dpath, public, pg_temp as $$
declare
  a record; rm dpath.rooms; n int; s int;
  names constant text[] := array['Ember', 'Fang', 'Smoke', 'Scales', 'Cinder', 'Talon', 'Blaze', 'Ash'];
begin
  a := dpath.auth(p_code, p_token);
  select * into rm from dpath.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can add bots.'; end if;
  if rm.phase = 'play' then raise exception 'Wait for this game to finish.'; end if;
  if p_level not in ('easy', 'medium', 'hard') then raise exception 'Unknown bot level.'; end if;
  select count(*) into n from dpath.players where room_id = a.rid and not has_left;
  if n >= 8 then raise exception 'The table is full (8 players).'; end if;
  select min(g) into s from generate_series(0, 7) g
   where g not in (select slot from dpath.players where room_id = a.rid and (not has_left or playing));
  insert into dpath.players (room_id, token, nickname, slot, is_bot, bot_level, last_seen)
    values (a.rid, gen_random_uuid(), dpath.clean_nick(a.rid, names[1 + floor(random() * 8)::int]), coalesce(s, 0),
            true, p_level, 'infinity');
  perform dpath.bump(a.rid);
  return dpath.state(a.rid, a.pid);
end $$;

create or replace function public.dpath_remove_bot(p_code text, p_token uuid, p_bot uuid) returns jsonb
language plpgsql security definer set search_path = dpath, public, pg_temp as $$
declare a record; rm dpath.rooms;
begin
  a := dpath.auth(p_code, p_token);
  select * into rm from dpath.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can remove bots.'; end if;
  if rm.phase = 'play' then raise exception 'Wait for this game to finish.'; end if;
  delete from dpath.players where id = p_bot and room_id = a.rid and is_bot;
  perform dpath.bump(a.rid);
  return dpath.state(a.rid, a.pid);
end $$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'dpath\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
