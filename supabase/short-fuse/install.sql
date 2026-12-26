-- Short Fuse: a pass-the-bomb game for 2 to 12 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- The moment the bomb goes off is decided here and never sent to any phone.

drop schema if exists bomb cascade;
create schema bomb;

create table bomb.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',   -- lobby | countdown | play | boom | over
  mode          text not null default 'last',    -- last = last one standing, rounds = fixed rounds, fewest blow-ups wins
  rounds_total  int not null default 5,
  fuse          text not null default 'medium',  -- short | medium | long
  round_no      int not null default 0,
  holder_id     uuid,
  prev_holder_id uuid,
  passes        int not null default 0,
  explode_at    timestamptz,                     -- secret
  phase_ends_at timestamptz,
  loser_id      uuid,                            -- who the bomb just went off on
  winner_ids    uuid[] not null default '{}',
  tiebreak      boolean not null default false,  -- set rounds ended level: the tied players play on, blow up and you're out
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table bomb.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references bomb.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  alive     boolean not null default false,
  strikes   int not null default 0,              -- times the bomb has gone off on this player
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on bomb.players (room_id);

drop table if exists public.bomb_pings;
create table public.bomb_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.bomb_pings enable row level security;
create policy "anyone can read pings" on public.bomb_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.bomb_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function bomb.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function bomb.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function bomb.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update bomb.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.bomb_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function bomb.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from bomb.rooms where code = c);
  end loop;
  return c;
end $$;

create function bomb.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from bomb.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function bomb.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from bomb.players
   where room_id = rid and not has_left and bomb.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update bomb.rooms set host_id = nh where id = rid; end if;
end $$;

-- ---------------------------------------------------------------- game flow

-- Lights a new bomb: a random player gets it, with a secret fuse length.
create function bomb.light(rid uuid) returns void language plpgsql as $$
declare
  rm bomb.rooms;
  lo int; hi int;
  h uuid;
begin
  select * into rm from bomb.rooms where id = rid;
  if rm.fuse = 'short' then lo := 10; hi := 25;
  elsif rm.fuse = 'long' then lo := 35; hi := 70;
  else lo := 20; hi := 45; end if;
  select id into h from bomb.players
   where room_id = rid and in_game and alive and not has_left
   order by bomb.connected(last_seen) desc, random() limit 1;
  update bomb.rooms set phase = 'play', holder_id = h, prev_holder_id = null, passes = 0, loser_id = null,
    explode_at = now() + make_interval(secs => lo + random() * (hi - lo)), phase_ends_at = null
  where id = rid;
end $$;

-- The bomb goes off on whoever is holding it.
create function bomb.explode(rid uuid) returns void language plpgsql as $$
declare rm bomb.rooms;
begin
  select * into rm from bomb.rooms where id = rid;
  update bomb.players set strikes = strikes + (case when rm.tiebreak then 0 else 1 end),
    alive = (rm.mode <> 'last' and not rm.tiebreak) where id = rm.holder_id;
  update bomb.rooms set phase = 'boom', loser_id = rm.holder_id, explode_at = null,
    phase_ends_at = now() + interval '6 seconds' where id = rid;
end $$;

-- After the smoke clears: another round, or the game is over.
create function bomb.after_boom(rid uuid) returns void language plpgsql as $$
declare
  rm bomb.rooms;
  n int;
  w uuid[];
begin
  select * into rm from bomb.rooms where id = rid;
  select count(*) into n from bomb.players where room_id = rid and in_game and alive and not has_left;
  if (rm.mode = 'last' or rm.tiebreak) and n <= 1 then
    select coalesce(array_agg(id), '{}') into w from bomb.players where room_id = rid and in_game and alive and not has_left;
    update bomb.rooms set phase = 'over', winner_ids = w, phase_ends_at = null, holder_id = null where id = rid;
  elsif rm.mode = 'rounds' and not rm.tiebreak and (rm.round_no >= rm.rounds_total or n <= 1) then
    select coalesce(array_agg(id), '{}') into w from bomb.players
     where room_id = rid and in_game and not has_left
       and strikes = (select min(strikes) from bomb.players where room_id = rid and in_game and not has_left);
    if cardinality(w) > 1 then
      update bomb.players set alive = (id = any (w)) where room_id = rid;
      update bomb.rooms set phase = 'countdown', tiebreak = true, round_no = round_no + 1, holder_id = null, prev_holder_id = null,
        phase_ends_at = now() + interval '6 seconds' where id = rid;
    else
      update bomb.rooms set phase = 'over', winner_ids = w, phase_ends_at = null, holder_id = null where id = rid;
    end if;
  else
    update bomb.rooms set phase = 'countdown', round_no = round_no + 1, holder_id = null, prev_holder_id = null,
      phase_ends_at = now() + interval '3 seconds' where id = rid;
  end if;
end $$;

-- Timers and housekeeping, run on the server clock whenever any phone checks in.
create function bomb.tick(rid uuid) returns void language plpgsql as $$
declare
  rm bomb.rooms;
  h bomb.players;
  nxt uuid;
  changed boolean := false;
begin
  select * into rm from bomb.rooms where id = rid for update;
  if not found then return; end if;

  if not exists (select 1 from bomb.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform bomb.pick_host(rid);
    if (select host_id from bomb.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;

  if rm.phase = 'countdown' and now() >= rm.phase_ends_at then
    perform bomb.light(rid); changed := true;
  elsif rm.phase = 'boom' and now() >= rm.phase_ends_at then
    perform bomb.after_boom(rid); changed := true;
  elsif rm.phase = 'play' then
    select * into h from bomb.players where id = rm.holder_id;
    if now() >= rm.explode_at or h.id is null or h.has_left then
      perform bomb.explode(rid); changed := true;             -- time's up (walking out with the bomb counts too)
    elsif h.last_seen < now() - interval '8 seconds' then
      -- The holder's phone has gone quiet: the bomb rolls to someone who is still here.
      select id into nxt from bomb.players
       where room_id = rid and in_game and alive and not has_left and id <> h.id and bomb.connected(last_seen)
       order by random() limit 1;
      if nxt is not null then
        update bomb.rooms set holder_id = nxt, prev_holder_id = h.id, passes = passes + 1 where id = rid;
        changed := true;
      end if;
    end if;
  end if;

  if changed then perform bomb.bump(rid); end if;
end $$;

create function bomb.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm bomb.rooms;
begin
  select * into rm from bomb.rooms where id = rid;
  return jsonb_build_object(
    'now', bomb.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'mode', rm.mode, 'rounds_total', rm.rounds_total, 'fuse', rm.fuse, 'round_no', rm.round_no,
      'holder_id', rm.holder_id, 'prev_holder_id', rm.prev_holder_id, 'passes', rm.passes,
      'loser_id', rm.loser_id, 'winner_ids', to_jsonb(rm.winner_ids), 'tiebreak', rm.tiebreak,
      'phase_ends_at', case when rm.phase_ends_at is null then null else bomb.ms(rm.phase_ends_at) end),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game, 'alive', p.alive,
        'strikes', p.strikes, 'connected', bomb.connected(p.last_seen)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from bomb.players p where p.room_id = rid and (not p.has_left or p.in_game)));
end $$;

create function bomb.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from bomb.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from bomb.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  update bomb.players set last_seen = now() where id = pid;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.bomb_current_lobby() returns jsonb
language sql stable security definer set search_path = bomb, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from bomb.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from bomb.players where room_id = r.id and not has_left))
  from bomb.rooms r
  where exists (select 1 from bomb.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.bomb_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = bomb, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.bomb_pings where room_id in
    (select id from bomb.rooms where updated_at < now() - interval '12 hours');
  delete from bomb.rooms where updated_at < now() - interval '12 hours';
  insert into bomb.rooms (code) values (bomb.gen_code()) returning id into rid;
  insert into bomb.players (room_id, token, nickname, slot)
    values (rid, p_token, bomb.clean_nick(rid, p_nickname), 0) returning id into pid;
  update bomb.rooms set host_id = pid where id = rid;
  perform bomb.bump(rid);
  return bomb.state(rid, pid);
end $$;

create or replace function public.bomb_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = bomb, public, pg_temp as $$
declare
  rm bomb.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from bomb.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from bomb.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update bomb.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from bomb.players where room_id = rm.id and not has_left;
    if n >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g
     where g not in (select slot from bomb.players where room_id = rm.id and (not has_left or in_game));
    insert into bomb.players (room_id, token, nickname, slot)
      values (rm.id, p_token, bomb.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform bomb.bump(rm.id);
  return bomb.state(rm.id, pid);
end $$;

create or replace function public.bomb_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = bomb, public, pg_temp as $$
declare a record;
begin
  a := bomb.auth(p_code, p_token);
  perform bomb.tick(a.rid);
  return bomb.state(a.rid, a.pid);
end $$;

-- Host options. Any argument left null keeps its current value.
create or replace function public.bomb_set_options(p_code text, p_token uuid, p_mode text default null,
                                                   p_fuse text default null, p_rounds int default null) returns jsonb
language plpgsql security definer set search_path = bomb, public, pg_temp as $$
declare a record; rm bomb.rooms;
begin
  a := bomb.auth(p_code, p_token);
  select * into rm from bomb.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update bomb.rooms set
    mode = case when p_mode in ('last', 'rounds') then p_mode else mode end,
    fuse = case when p_fuse in ('short', 'medium', 'long') then p_fuse else fuse end,
    rounds_total = case when p_rounds in (3, 5, 7, 10) then p_rounds else rounds_total end
  where id = a.rid;
  perform bomb.bump(a.rid);
  return bomb.state(a.rid, a.pid);
end $$;

create or replace function public.bomb_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = bomb, public, pg_temp as $$
declare a record; rm bomb.rooms; n int;
begin
  a := bomb.auth(p_code, p_token);
  select * into rm from bomb.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return bomb.state(a.rid, a.pid); end if;
  select count(*) into n from bomb.players where room_id = a.rid and not has_left and bomb.connected(last_seen);
  if n < 2 then raise exception 'You need at least 2 players to start.'; end if;
  update bomb.players set in_game = false, alive = false, strikes = 0 where room_id = a.rid;
  update bomb.players set in_game = true, alive = true where id in (
    select id from bomb.players
     where room_id = a.rid and not has_left and bomb.connected(last_seen) order by joined_at, id limit 12);
  update bomb.rooms set phase = 'countdown', round_no = 1, holder_id = null, prev_holder_id = null, loser_id = null,
    winner_ids = '{}', tiebreak = false, passes = 0, phase_ends_at = now() + interval '3 seconds' where id = a.rid;
  perform bomb.bump(a.rid);
  return bomb.state(a.rid, a.pid);
end $$;

-- Get rid of the bomb. It lands on a random player who is still in, never straight back on
-- the player who just gave it to you (unless only two of you are left). p_target is ignored.
create or replace function public.bomb_pass(p_code text, p_token uuid, p_target uuid default null) returns jsonb
language plpgsql security definer set search_path = bomb, public, pg_temp as $$
declare
  a record;
  rm bomb.rooms;
  t bomb.players;
  n int;
begin
  a := bomb.auth(p_code, p_token);
  perform bomb.tick(a.rid);
  select * into rm from bomb.rooms where id = a.rid for update;
  if rm.phase <> 'play' or rm.holder_id is distinct from a.pid then
    return bomb.state(a.rid, a.pid);            -- too late: it already went off, or it is not yours any more
  end if;
  select count(*) into n from bomb.players where room_id = a.rid and in_game and alive and not has_left;
  select * into t from bomb.players
   where room_id = a.rid and in_game and alive and not has_left and id <> a.pid
     and (n <= 2 or id is distinct from rm.prev_holder_id)
   order by bomb.connected(last_seen) desc, random() limit 1;
  if t.id is null then return bomb.state(a.rid, a.pid); end if;
  update bomb.rooms set holder_id = t.id, prev_holder_id = a.pid, passes = passes + 1 where id = a.rid;
  perform bomb.bump(a.rid);
  return bomb.state(a.rid, a.pid);
end $$;

-- Host skips the pause after an explosion.
create or replace function public.bomb_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = bomb, public, pg_temp as $$
declare a record; rm bomb.rooms;
begin
  a := bomb.auth(p_code, p_token);
  select * into rm from bomb.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if rm.phase = 'boom' then
    perform bomb.after_boom(a.rid);
    perform bomb.bump(a.rid);
  end if;
  return bomb.state(a.rid, a.pid);
end $$;

create or replace function public.bomb_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = bomb, public, pg_temp as $$
declare a record; rm bomb.rooms;
begin
  a := bomb.auth(p_code, p_token);
  select * into rm from bomb.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update bomb.players set in_game = false, alive = false, strikes = 0 where room_id = a.rid;
    update bomb.rooms set phase = 'lobby', round_no = 0, holder_id = null, prev_holder_id = null, loser_id = null,
      winner_ids = '{}', tiebreak = false, explode_at = null, phase_ends_at = null where id = a.rid;
    perform bomb.bump(a.rid);
  end if;
  return bomb.state(a.rid, a.pid);
end $$;

create or replace function public.bomb_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = bomb, public, pg_temp as $$
declare a record; rm bomb.rooms;
begin
  a := bomb.auth(p_code, p_token);
  select * into rm from bomb.rooms where id = a.rid for update;
  update bomb.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform bomb.pick_host(a.rid); end if;
  perform bomb.bump(a.rid);
  perform bomb.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema bomb from anon, authenticated;
    grant select on public.bomb_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'bomb\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
