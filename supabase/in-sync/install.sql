-- In Sync: a silent co-op card game. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).

drop schema if exists insync cascade;
create schema insync;

create table insync.rooms (
  id             uuid primary key default gen_random_uuid(),
  code           text unique not null,
  host_id        uuid,
  phase          text not null default 'lobby',   -- lobby | ready | countdown | play | level_done | won | lost
  levels_setting int not null default 0,          -- 0 = pick automatically from the player count
  level          int not null default 0,
  max_level      int not null default 0,
  lives          int not null default 0,
  pings          int not null default 0,
  pile           jsonb not null default '[]',     -- cards played this level, oldest first
  event          jsonb,                           -- the last thing that happened (for animations)
  event_seq      int not null default 0,
  vote           jsonb,                           -- an open "use a ping?" vote
  reward         text,
  phase_ends_at  timestamptz,
  version        bigint not null default 0,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

create table insync.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references insync.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  hand      int[] not null default '{}',          -- always sorted, lowest first
  ready     boolean not null default false,
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on insync.players (room_id);

drop table if exists public.insync_pings;
create table public.insync_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.insync_pings enable row level security;
create policy "anyone can read pings" on public.insync_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.insync_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function insync.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function insync.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function insync.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update insync.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.insync_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function insync.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from insync.rooms where code = c);
  end loop;
  return c;
end $$;

create function insync.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from insync.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function insync.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from insync.players
   where room_id = rid and not has_left and insync.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update insync.rooms set host_id = nh where id = rid; end if;
end $$;

create function insync.say(rid uuid, ev jsonb) returns void language sql as $$
  update insync.rooms set event = ev, event_seq = event_seq + 1 where id = rid
$$;

-- ---------------------------------------------------------------- game flow

-- Deals `level` cards from a shuffled 1-100 deck to everyone who is here.
create function insync.deal(rid uuid) returns void language plpgsql as $$
declare
  r insync.rooms;
  deck int[];
  p record;
  i int := 0;
begin
  select * into r from insync.rooms where id = rid;
  deck := array(select g from generate_series(1, 100) g order by random());
  update insync.players set hand = '{}', ready = false where room_id = rid;
  for p in
    select id from insync.players
     where room_id = rid and not has_left and insync.connected(last_seen)
     order by joined_at, id limit 8
  loop
    update insync.players
       set hand = array(select c from unnest(deck[i * r.level + 1 : (i + 1) * r.level]) c order by c)
     where id = p.id;
    i := i + 1;
  end loop;
  update insync.rooms set pile = '[]', vote = null, reward = null, phase = 'ready', phase_ends_at = null where id = rid;
end $$;

-- Called whenever cards leave hands: did we clear the level, or run out of lives?
create function insync.check_end(rid uuid) returns void language plpgsql as $$
declare
  r insync.rooms;
  rw text;
begin
  select * into r from insync.rooms where id = rid;
  if r.phase <> 'play' then return; end if;
  if r.lives <= 0 then
    update insync.rooms set phase = 'lost', phase_ends_at = null, vote = null where id = rid;
    return;
  end if;
  if exists (select 1 from insync.players where room_id = rid and not has_left and cardinality(hand) > 0) then
    return;
  end if;
  if r.level >= r.max_level then
    update insync.rooms set phase = 'won', phase_ends_at = null, vote = null where id = rid;
    return;
  end if;
  if r.level in (2, 5, 8) and r.pings < 3 then rw := 'ping';
  elsif r.level in (3, 6, 9) and r.lives < 5 then rw := 'life';
  end if;
  update insync.rooms set
    phase = 'level_done', vote = null, reward = rw,
    pings = pings + (case when rw = 'ping' then 1 else 0 end),
    lives = lives + (case when rw = 'life' then 1 else 0 end),
    phase_ends_at = now() + interval '6 seconds'
  where id = rid;
end $$;

-- Everyone who still holds cards gives up their lowest one.
create function insync.resolve_ping(rid uuid) returns void language plpgsql as $$
declare cards jsonb;
begin
  select coalesce(jsonb_agg(jsonb_build_object('player_id', id, 'card', hand[1]) order by hand[1]), '[]'::jsonb)
    into cards from insync.players where room_id = rid and not has_left and cardinality(hand) > 0;
  update insync.players set hand = hand[2:] where room_id = rid and not has_left and cardinality(hand) > 0;
  update insync.rooms set pings = greatest(pings - 1, 0), vote = null where id = rid;
  perform insync.say(rid, jsonb_build_object('type', 'ping', 'cards', cards));
  perform insync.check_end(rid);
end $$;

-- Timers and housekeeping, run on the server clock whenever any phone checks in.
create function insync.tick(rid uuid) returns void language plpgsql as $$
declare
  r insync.rooms;
  changed boolean := false;
  dropped jsonb;
begin
  select * into r from insync.rooms where id = rid for update;
  if not found then return; end if;

  if not exists (select 1 from insync.players
                  where id = r.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform insync.pick_host(rid);
    if (select host_id from insync.rooms where id = rid) is distinct from r.host_id then changed := true; end if;
  end if;

  if r.phase = 'ready' then
    if exists (select 1 from insync.players where room_id = rid and not has_left and cardinality(hand) > 0 and insync.connected(last_seen))
       and not exists (select 1 from insync.players where room_id = rid and not has_left and cardinality(hand) > 0
                        and insync.connected(last_seen) and not ready) then
      update insync.rooms set phase = 'countdown', phase_ends_at = now() + interval '3 seconds' where id = rid;
      changed := true;
    end if;
  elsif r.phase = 'countdown' and now() >= r.phase_ends_at then
    update insync.rooms set phase = 'play', phase_ends_at = null where id = rid;
    changed := true;
  elsif r.phase = 'level_done' and now() >= r.phase_ends_at then
    update insync.rooms set level = level + 1 where id = rid;
    perform insync.deal(rid);
    changed := true;
  elsif r.phase = 'play' then
    if r.vote is not null and now() >= to_timestamp((r.vote->>'ends_at')::bigint / 1000.0) then
      update insync.rooms set vote = null where id = rid;
      changed := true;
    end if;
    -- Someone who has been gone for 30 seconds can't hold the table hostage: their cards are set aside.
    select jsonb_agg(jsonb_build_object('player_id', id, 'cards', to_jsonb(hand))) into dropped
      from insync.players
     where room_id = rid and cardinality(hand) > 0 and (has_left or last_seen < now() - interval '30 seconds');
    if dropped is not null then
      update insync.players set hand = '{}'
       where room_id = rid and cardinality(hand) > 0 and (has_left or last_seen < now() - interval '30 seconds');
      update insync.rooms set vote = null where id = rid;
      perform insync.say(rid, jsonb_build_object('type', 'dropped', 'players', dropped));
      perform insync.check_end(rid);
      changed := true;
    end if;
  end if;

  if changed then perform insync.bump(rid); end if;
end $$;

-- What one player may see: their own hand, but only card counts for everyone else.
create function insync.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare
  r insync.rooms;
  n int;
begin
  select * into r from insync.rooms where id = rid;
  select jsonb_array_length(r.pile) into n;
  return jsonb_build_object(
    'now', insync.ms(clock_timestamp()),
    'me', pid,
    'hand', (select to_jsonb(hand) from insync.players where id = pid),
    'room', jsonb_build_object(
      'id', r.id, 'code', r.code, 'phase', r.phase, 'version', r.version,
      'level', r.level, 'max_level', r.max_level, 'levels_setting', r.levels_setting,
      'lives', r.lives, 'pings', r.pings, 'host_id', r.host_id, 'reward', r.reward,
      'phase_ends_at', case when r.phase_ends_at is null then null else insync.ms(r.phase_ends_at) end),
    'pile_count', n,
    'pile', (select coalesce(jsonb_agg(e order by o), '[]'::jsonb)
               from jsonb_array_elements(r.pile) with ordinality as t(e, o) where o > n - 6),
    'event', r.event, 'event_seq', r.event_seq,
    'vote', r.vote,
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'cards', cardinality(p.hand),
        'ready', p.ready, 'connected', insync.connected(p.last_seen)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from insync.players p where p.room_id = rid and not p.has_left));
end $$;

create function insync.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from insync.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from insync.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from insync.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from insync.rooms where id = rid for update skip locked;
  if found then update insync.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.insync_current_lobby() returns jsonb
language sql stable security definer set search_path = insync, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from insync.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from insync.players where room_id = r.id and not has_left))
  from insync.rooms r
  where exists (select 1 from insync.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.insync_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = insync, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.insync_pings where room_id in
    (select id from insync.rooms where updated_at < now() - interval '12 hours');
  delete from insync.rooms where updated_at < now() - interval '12 hours';
  insert into insync.rooms (code) values (insync.gen_code()) returning id into rid;
  insert into insync.players (room_id, token, nickname, slot)
    values (rid, p_token, insync.clean_nick(rid, p_nickname), 0) returning id into pid;
  update insync.rooms set host_id = pid where id = rid;
  perform insync.bump(rid);
  return insync.state(rid, pid);
end $$;

create or replace function public.insync_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = insync, public, pg_temp as $$
declare
  r insync.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into r from insync.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from insync.players where room_id = r.id and token = p_token;
  if pid is not null then
    update insync.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from insync.players where room_id = r.id and not has_left;
    if n >= 8 then raise exception 'That lobby is full (8 players).'; end if;
    select min(g) into s from generate_series(0, 7) g
     where g not in (select slot from insync.players where room_id = r.id and not has_left);
    insert into insync.players (room_id, token, nickname, slot)
      values (r.id, p_token, insync.clean_nick(r.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform insync.bump(r.id);
  return insync.state(r.id, pid);
end $$;

create or replace function public.insync_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = insync, public, pg_temp as $$
declare a record;
begin
  a := insync.auth(p_code, p_token);
  perform insync.tick(a.rid);
  return insync.state(a.rid, a.pid);
end $$;

create or replace function public.insync_set_levels(p_code text, p_token uuid, p_levels int) returns jsonb
language plpgsql security definer set search_path = insync, public, pg_temp as $$
declare a record; r insync.rooms;
begin
  a := insync.auth(p_code, p_token);
  select * into r from insync.rooms where id = a.rid for update;
  if r.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if r.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  if p_levels in (0, 4, 6, 8, 10, 12) then
    update insync.rooms set levels_setting = p_levels where id = a.rid;
    perform insync.bump(a.rid);
  end if;
  return insync.state(a.rid, a.pid);
end $$;

create or replace function public.insync_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = insync, public, pg_temp as $$
declare a record; r insync.rooms; n int; lv int;
begin
  a := insync.auth(p_code, p_token);
  select * into r from insync.rooms where id = a.rid for update;
  if r.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if r.phase <> 'lobby' then return insync.state(a.rid, a.pid); end if;
  select count(*) into n from insync.players where room_id = a.rid and not has_left and insync.connected(last_seen);
  if n < 2 then raise exception 'You need at least 2 players to start.'; end if;
  n := least(n, 8);
  lv := case when r.levels_setting > 0 then r.levels_setting
             else (array[12, 12, 10, 8, 7, 6, 5, 5])[n] end;
  lv := least(lv, 100 / n);
  update insync.rooms set level = 1, max_level = lv, lives = least(greatest(n, 2), 5), pings = 1,
    event = null, reward = null where id = a.rid;
  perform insync.deal(a.rid);
  perform insync.bump(a.rid);
  return insync.state(a.rid, a.pid);
end $$;

create or replace function public.insync_ready(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = insync, public, pg_temp as $$
declare a record;
begin
  a := insync.auth(p_code, p_token);
  update insync.players set ready = true where id = a.pid;
  perform insync.bump(a.rid);
  perform insync.tick(a.rid);
  return insync.state(a.rid, a.pid);
end $$;

-- Play a card. It must be the player's lowest. If anyone was holding something lower, the team loses a life.
create or replace function public.insync_play_card(p_code text, p_token uuid, p_card int) returns jsonb
language plpgsql security definer set search_path = insync, public, pg_temp as $$
declare
  a record;
  r insync.rooms;
  h int[];
  burned jsonb;
begin
  a := insync.auth(p_code, p_token);
  perform insync.tick(a.rid);
  select * into r from insync.rooms where id = a.rid for update;
  select hand into h from insync.players where id = a.pid;
  if p_card is null or not (p_card = any (h)) then return insync.state(a.rid, a.pid); end if;   -- double tap: already played
  if r.phase <> 'play' then raise exception 'Wait for the round to start.'; end if;
  if h[1] <> p_card then raise exception 'Play your lowest card first.'; end if;

  update insync.players set hand = h[2:] where id = a.pid;
  select jsonb_agg(jsonb_build_object('player_id', p.id, 'card', c) order by c) into burned
    from insync.players p, unnest(p.hand) c
   where p.room_id = a.rid and not p.has_left and c < p_card;

  if burned is not null then
    update insync.players set hand = array(select c from unnest(hand) c where c > p_card order by c)
     where room_id = a.rid;
    update insync.rooms set lives = lives - 1 where id = a.rid;
  end if;
  update insync.rooms set vote = null,
    pile = pile || jsonb_build_object('card', p_card, 'player_id', a.pid, 'ok', burned is null)
  where id = a.rid;
  perform insync.say(a.rid, jsonb_build_object(
    'type', case when burned is null then 'play' else 'miss' end,
    'card', p_card, 'player_id', a.pid, 'burned', coalesce(burned, '[]'::jsonb)));
  perform insync.check_end(a.rid);
  perform insync.bump(a.rid);
  return insync.state(a.rid, a.pid);
end $$;

-- Ask the table to spend a ping (everyone drops their lowest card). Everyone holding cards must agree.
create or replace function public.insync_ping(p_code text, p_token uuid, p_agree boolean default true) returns jsonb
language plpgsql security definer set search_path = insync, public, pg_temp as $$
declare
  a record;
  r insync.rooms;
  yes jsonb;
begin
  a := insync.auth(p_code, p_token);
  perform insync.tick(a.rid);
  select * into r from insync.rooms where id = a.rid for update;
  if r.phase <> 'play' then return insync.state(a.rid, a.pid); end if;

  if r.vote is null then
    if not coalesce(p_agree, true) then return insync.state(a.rid, a.pid); end if;
    if r.pings <= 0 then raise exception 'No pings left.'; end if;
    yes := jsonb_build_array(a.pid);
    update insync.rooms set vote = jsonb_build_object('by', a.pid, 'yes', yes,
      'ends_at', insync.ms(now() + interval '12 seconds')) where id = a.rid;
  elsif not coalesce(p_agree, true) then
    update insync.rooms set vote = null where id = a.rid;
    perform insync.say(a.rid, jsonb_build_object('type', 'ping_declined', 'player_id', a.pid));
    perform insync.bump(a.rid);
    return insync.state(a.rid, a.pid);
  else
    yes := r.vote->'yes';
    if not yes @> jsonb_build_array(a.pid) then yes := yes || jsonb_build_array(a.pid); end if;
    update insync.rooms set vote = jsonb_set(r.vote, '{yes}', yes) where id = a.rid;
  end if;

  if not exists (select 1 from insync.players p
                  where p.room_id = a.rid and not p.has_left and cardinality(p.hand) > 0
                    and insync.connected(p.last_seen) and not yes @> jsonb_build_array(p.id)) then
    perform insync.resolve_ping(a.rid);
  end if;
  perform insync.bump(a.rid);
  return insync.state(a.rid, a.pid);
end $$;

-- Host skips the pause between levels.
create or replace function public.insync_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = insync, public, pg_temp as $$
declare a record; r insync.rooms;
begin
  a := insync.auth(p_code, p_token);
  select * into r from insync.rooms where id = a.rid for update;
  if r.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if r.phase = 'level_done' then
    update insync.rooms set level = level + 1 where id = a.rid;
    perform insync.deal(a.rid);
    perform insync.bump(a.rid);
  end if;
  return insync.state(a.rid, a.pid);
end $$;

create or replace function public.insync_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = insync, public, pg_temp as $$
declare a record; r insync.rooms;
begin
  a := insync.auth(p_code, p_token);
  select * into r from insync.rooms where id = a.rid for update;
  if r.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if r.phase <> 'lobby' then
    update insync.players set hand = '{}', ready = false where room_id = a.rid;
    update insync.rooms set phase = 'lobby', phase_ends_at = null, level = 0, pile = '[]', vote = null,
      event = null, reward = null where id = a.rid;
    perform insync.bump(a.rid);
  end if;
  return insync.state(a.rid, a.pid);
end $$;

create or replace function public.insync_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = insync, public, pg_temp as $$
declare a record; r insync.rooms;
begin
  a := insync.auth(p_code, p_token);
  select * into r from insync.rooms where id = a.rid for update;
  update insync.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if r.host_id = a.pid then perform insync.pick_host(a.rid); end if;
  perform insync.bump(a.rid);
  perform insync.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema insync from anon, authenticated;
    grant select on public.insync_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'insync\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
