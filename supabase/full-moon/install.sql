-- Full Moon: a werewolf-style hidden-role game for 5 to 16 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Roles are secret: the server only tells a phone what that player is allowed to know.

drop schema if exists wolf cascade;
create schema wolf;

create table wolf.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',  -- lobby | roles | night | dawn | day | vote | verdict | over
  day_no        int not null default 0,
  settings      jsonb not null,
  phase_ends_at timestamptz,
  last_night    jsonb,                           -- { victim_id } shown at dawn
  last_vote     jsonb,                           -- { votes, eliminated_id, tie } shown at the verdict
  winner        text,                            -- village | wolves
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table wolf.players (
  id             uuid primary key default gen_random_uuid(),
  room_id        uuid not null references wolf.rooms(id) on delete cascade,
  token          uuid not null,
  nickname       text not null,
  slot           int not null,
  in_game        boolean not null default false,
  role           text,                           -- wolf | seer | doctor | villager
  alive          boolean not null default false,
  ready          boolean not null default false, -- has looked at their role card
  night_target   uuid,
  vote_cast      boolean not null default false,
  vote_target    uuid,                           -- null with vote_cast = true means "skip"
  last_protected uuid,
  seer_log       jsonb not null default '[]',
  died_day       int,
  died_how       text,                           -- wolves | vote | left
  has_left       boolean not null default false,
  last_seen      timestamptz not null default now(),
  joined_at      timestamptz not null default now(),
  unique (room_id, token)
);
create index on wolf.players (room_id);

drop table if exists public.wolf_pings;
create table public.wolf_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.wolf_pings enable row level security;
create policy "anyone can read pings" on public.wolf_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.wolf_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function wolf.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function wolf.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function wolf.default_settings() returns jsonb language sql immutable as $$
  select jsonb_build_object('wolves', 0, 'seer', true, 'doctor', true, 'reveal', true, 'discuss_timer', 0)
$$;

create function wolf.clean_settings(cur jsonb, new jsonb) returns jsonb language plpgsql immutable as $$
declare s jsonb := cur; n int;
begin
  if jsonb_typeof(new) is distinct from 'object' then return cur; end if;
  if jsonb_typeof(new->'wolves') = 'number' then
    n := (new->>'wolves')::numeric::int;
    if n between 0 and 4 then s := s || jsonb_build_object('wolves', n); end if;
  end if;
  if jsonb_typeof(new->'discuss_timer') = 'number' then
    n := (new->>'discuss_timer')::numeric::int;
    if n in (0, 120, 180, 300) then s := s || jsonb_build_object('discuss_timer', n); end if;
  end if;
  if jsonb_typeof(new->'seer') = 'boolean' then s := s || jsonb_build_object('seer', new->'seer'); end if;
  if jsonb_typeof(new->'doctor') = 'boolean' then s := s || jsonb_build_object('doctor', new->'doctor'); end if;
  if jsonb_typeof(new->'reveal') = 'boolean' then s := s || jsonb_build_object('reveal', new->'reveal'); end if;
  return s;
end $$;

create function wolf.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update wolf.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.wolf_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function wolf.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from wolf.rooms where code = c);
  end loop;
  return c;
end $$;

create function wolf.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from wolf.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function wolf.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from wolf.players
   where room_id = rid and not has_left and wolf.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update wolf.rooms set host_id = nh where id = rid; end if;
end $$;

-- How many werewolves a game of n players gets when the host leaves it on Auto.
create function wolf.auto_wolves(n int) returns int language sql immutable as $$
  select case when n <= 6 then 1 when n <= 11 then 2 when n <= 15 then 3 else 4 end
$$;

-- ---------------------------------------------------------------- game flow

create function wolf.winner(rid uuid) returns text language plpgsql stable as $$
declare w int; o int;
begin
  select count(*) filter (where role = 'wolf'), count(*) filter (where role <> 'wolf')
    into w, o from wolf.players where room_id = rid and in_game and alive;
  if w = 0 then return 'village'; end if;
  if w >= o then return 'wolves'; end if;
  return null;
end $$;

create function wolf.start_night(rid uuid) returns void language plpgsql as $$
begin
  update wolf.players set night_target = null, vote_cast = false, vote_target = null where room_id = rid;
  update wolf.rooms set phase = 'night', day_no = day_no + 1, phase_ends_at = now() + interval '90 seconds' where id = rid;
end $$;

create function wolf.finish(rid uuid, who text) returns void language sql as $$
  update wolf.rooms set phase = 'over', winner = who, phase_ends_at = null where id = rid
$$;

-- The pack's victim is whoever most wolves chose (ties broken at random). The doctor can save them.
create function wolf.resolve_night(rid uuid) returns void language plpgsql as $$
declare
  rm wolf.rooms;
  victim uuid;
  saved uuid;
  sr record;
begin
  select * into rm from wolf.rooms where id = rid;

  select t.night_target into victim
    from wolf.players t
   where t.room_id = rid and t.in_game and t.alive and t.role = 'wolf' and t.night_target is not null
   group by t.night_target order by count(*) desc, random() limit 1;

  select night_target into saved from wolf.players
   where room_id = rid and in_game and alive and role = 'doctor' and night_target is not null limit 1;
  update wolf.players set last_protected = night_target
   where room_id = rid and in_game and alive and role = 'doctor';

  for sr in select id, night_target from wolf.players
             where room_id = rid and in_game and alive and role = 'seer' and night_target is not null loop
    update wolf.players set seer_log = seer_log || jsonb_build_object(
      'night', rm.day_no, 'target_id', sr.night_target,
      'is_wolf', (select role = 'wolf' from wolf.players where id = sr.night_target))
    where id = sr.id;
  end loop;

  if victim is not null and victim is distinct from saved then
    update wolf.players set alive = false, died_day = rm.day_no, died_how = 'wolves' where id = victim;
  else
    victim := null;
  end if;

  update wolf.players set night_target = null where room_id = rid;
  update wolf.rooms set phase = 'dawn', last_night = jsonb_build_object('victim_id', victim),
    phase_ends_at = now() + interval '15 seconds' where id = rid;
end $$;

-- Most votes is eliminated. A tie, or "skip" winning, means nobody goes.
create function wolf.resolve_vote(rid uuid) returns void language plpgsql as $$
declare
  rm wolf.rooms;
  votes jsonb;
  top uuid;
  top_n int;
  second_n int;
  skip_n int;
  out_id uuid;
begin
  select * into rm from wolf.rooms where id = rid;
  select coalesce(jsonb_agg(jsonb_build_object('voter_id', id, 'target_id', vote_target) order by joined_at), '[]'::jsonb)
    into votes from wolf.players where room_id = rid and in_game and alive and vote_cast;
  select count(*) into skip_n from wolf.players where room_id = rid and in_game and alive and vote_cast and vote_target is null;

  select vote_target, count(*) into top, top_n from wolf.players
   where room_id = rid and in_game and alive and vote_cast and vote_target is not null
   group by vote_target order by count(*) desc limit 1;
  select count(*) into second_n from (
    select vote_target from wolf.players
     where room_id = rid and in_game and alive and vote_cast and vote_target is not null
     group by vote_target having count(*) = top_n) t;

  if top is not null and second_n = 1 and top_n > skip_n then
    out_id := top;
    update wolf.players set alive = false, died_day = rm.day_no, died_how = 'vote' where id = out_id;
  end if;

  update wolf.players set vote_cast = false, vote_target = null where room_id = rid;
  update wolf.rooms set phase = 'verdict',
    last_vote = jsonb_build_object('votes', votes, 'eliminated_id', out_id, 'tie', top is not null and out_id is null),
    phase_ends_at = now() + interval '15 seconds' where id = rid;
end $$;

-- Moves on from a "something just happened" screen.
create function wolf.advance(rid uuid) returns void language plpgsql as $$
declare rm wolf.rooms; w text;
begin
  select * into rm from wolf.rooms where id = rid;
  if rm.phase = 'roles' then
    perform wolf.start_night(rid);
  elsif rm.phase = 'dawn' then
    w := wolf.winner(rid);
    if w is not null then perform wolf.finish(rid, w);
    else
      update wolf.rooms set phase = 'day',
        phase_ends_at = case when (rm.settings->>'discuss_timer')::int > 0
                             then now() + make_interval(secs => (rm.settings->>'discuss_timer')::int) end
      where id = rid;
    end if;
  elsif rm.phase = 'day' then
    update wolf.players set vote_cast = false, vote_target = null where room_id = rid;
    update wolf.rooms set phase = 'vote', phase_ends_at = now() + interval '90 seconds' where id = rid;
  elsif rm.phase = 'verdict' then
    w := wolf.winner(rid);
    if w is not null then perform wolf.finish(rid, w); else perform wolf.start_night(rid); end if;
  end if;
end $$;

-- Timers and housekeeping, run on the server clock whenever any phone checks in.
create function wolf.tick(rid uuid) returns void language plpgsql as $$
declare
  rm wolf.rooms;
  changed boolean := false;
  w text;
  timed_out boolean;
begin
  select * into rm from wolf.rooms where id = rid for update;
  if not found then return; end if;

  if not exists (select 1 from wolf.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform wolf.pick_host(rid);
    if (select host_id from wolf.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;

  if rm.phase in ('roles', 'night', 'dawn', 'day', 'vote', 'verdict') then
    -- A player who walks out mid-game is out of the game.
    update wolf.players set alive = false, died_day = rm.day_no, died_how = 'left'
     where room_id = rid and in_game and alive and has_left;
    if found then
      changed := true;
      w := wolf.winner(rid);
      if w is not null and rm.phase in ('night', 'day', 'vote') then
        perform wolf.finish(rid, w);
        perform wolf.bump(rid);
        return;
      end if;
    end if;

    timed_out := rm.phase_ends_at is not null and now() >= rm.phase_ends_at;
    if rm.phase = 'roles' then
      if not exists (select 1 from wolf.players where room_id = rid and in_game and not ready and wolf.connected(last_seen))
         or now() >= rm.phase_ends_at then
        perform wolf.advance(rid); changed := true;
      end if;
    elsif rm.phase = 'night' then
      if timed_out or not exists (select 1 from wolf.players
                                   where room_id = rid and in_game and alive and night_target is null and wolf.connected(last_seen)) then
        perform wolf.resolve_night(rid); changed := true;
      end if;
    elsif rm.phase = 'vote' then
      if timed_out or not exists (select 1 from wolf.players
                                   where room_id = rid and in_game and alive and not vote_cast and wolf.connected(last_seen)) then
        perform wolf.resolve_vote(rid); changed := true;
      end if;
    elsif timed_out then
      perform wolf.advance(rid); changed := true;
    end if;
  end if;

  if changed then perform wolf.bump(rid); end if;
end $$;

-- What one player may see. Roles stay hidden unless you are entitled to them:
-- your own, your fellow wolves, the dead (if the host allows), everything once you are dead or the game is over.
create function wolf.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare
  rm wolf.rooms;
  me wolf.players;
  see_all boolean;
  reveal boolean;
  res jsonb;
begin
  select * into rm from wolf.rooms where id = rid;
  select * into me from wolf.players where id = pid;
  see_all := rm.phase = 'over' or (me.in_game and not me.alive and rm.phase <> 'lobby');
  reveal := coalesce((rm.settings->>'reveal')::boolean, true);

  res := jsonb_build_object(
    'now', wolf.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'day_no', rm.day_no,
      'host_id', rm.host_id, 'settings', rm.settings, 'winner', rm.winner,
      'phase_ends_at', case when rm.phase_ends_at is null then null else wolf.ms(rm.phase_ends_at) end,
      'last_night', case when rm.phase in ('dawn', 'day', 'vote') then rm.last_night end,
      'last_vote', case when rm.phase = 'verdict' then rm.last_vote end),
    'my', jsonb_build_object(
      'role', me.role, 'alive', me.alive, 'in_game', me.in_game, 'ready', me.ready,
      'night_target', me.night_target, 'vote_cast', me.vote_cast, 'vote_target', me.vote_target,
      'last_protected', me.last_protected, 'seer_log', me.seer_log),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game, 'alive', p.alive,
        'connected', wolf.connected(p.last_seen), 'ready', p.ready,
        'acted', case rm.phase when 'night' then p.night_target is not null when 'vote' then p.vote_cast else false end,
        'died_day', p.died_day, 'died_how', p.died_how,
        'role', case when p.id = pid or see_all
                       or (me.role = 'wolf' and me.in_game and p.role = 'wolf' and p.in_game)
                       or (p.in_game and not p.alive and reveal and rm.phase <> 'lobby')
                     then p.role end
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from wolf.players p where p.room_id = rid and (not p.has_left or p.in_game)));

  -- The pack can see each other's choices so they can agree without a word.
  if rm.phase = 'night' and me.in_game and me.role = 'wolf' then
    res := res || jsonb_build_object('pack', (
      select coalesce(jsonb_agg(jsonb_build_object('wolf_id', id, 'target_id', night_target)), '[]'::jsonb)
        from wolf.players where room_id = rid and in_game and alive and role = 'wolf' and night_target is not null));
  end if;
  return res;
end $$;

create function wolf.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from wolf.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from wolf.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from wolf.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from wolf.rooms where id = rid for update skip locked;
  if found then update wolf.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.wolf_current_lobby() returns jsonb
language sql stable security definer set search_path = wolf, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from wolf.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from wolf.players where room_id = r.id and not has_left))
  from wolf.rooms r
  where exists (select 1 from wolf.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.wolf_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wolf, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.wolf_pings where room_id in
    (select id from wolf.rooms where updated_at < now() - interval '12 hours');
  delete from wolf.rooms where updated_at < now() - interval '12 hours';
  insert into wolf.rooms (code, settings) values (wolf.gen_code(), wolf.default_settings()) returning id into rid;
  insert into wolf.players (room_id, token, nickname, slot)
    values (rid, p_token, wolf.clean_nick(rid, p_nickname), 0) returning id into pid;
  update wolf.rooms set host_id = pid where id = rid;
  perform wolf.bump(rid);
  return wolf.state(rid, pid);
end $$;

create or replace function public.wolf_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wolf, public, pg_temp as $$
declare
  rm wolf.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from wolf.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from wolf.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update wolf.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from wolf.players where room_id = rm.id and not has_left;
    if n >= 16 then raise exception 'That lobby is full (16 players).'; end if;
    select min(g) into s from generate_series(0, 15) g
     where g not in (select slot from wolf.players where room_id = rm.id and (not has_left or in_game));
    insert into wolf.players (room_id, token, nickname, slot)
      values (rm.id, p_token, wolf.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform wolf.bump(rm.id);
  return wolf.state(rm.id, pid);
end $$;

create or replace function public.wolf_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wolf, public, pg_temp as $$
declare a record;
begin
  a := wolf.auth(p_code, p_token);
  perform wolf.tick(a.rid);
  return wolf.state(a.rid, a.pid);
end $$;

create or replace function public.wolf_update_settings(p_code text, p_token uuid, p_settings jsonb) returns jsonb
language plpgsql security definer set search_path = wolf, public, pg_temp as $$
declare a record; rm wolf.rooms;
begin
  a := wolf.auth(p_code, p_token);
  select * into rm from wolf.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update wolf.rooms set settings = wolf.clean_settings(rm.settings, p_settings) where id = a.rid;
  perform wolf.bump(a.rid);
  return wolf.state(a.rid, a.pid);
end $$;

-- Deals the secret roles.
create or replace function public.wolf_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wolf, public, pg_temp as $$
declare
  a record;
  rm wolf.rooms;
  n int;
  nw int;
  roles text[] := '{}';
  p record;
  i int := 0;
begin
  a := wolf.auth(p_code, p_token);
  select * into rm from wolf.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return wolf.state(a.rid, a.pid); end if;
  select count(*) into n from wolf.players where room_id = a.rid and not has_left and wolf.connected(last_seen);
  if n < 5 then raise exception 'You need at least 5 players to start.'; end if;
  n := least(n, 16);

  nw := (rm.settings->>'wolves')::int;
  if nw = 0 then nw := wolf.auto_wolves(n); end if;
  nw := greatest(1, least(nw, (n - 1) / 2));           -- the pack must start outnumbered
  roles := array_fill('wolf'::text, array[nw]);
  if (rm.settings->>'seer')::boolean then roles := roles || 'seer'::text; end if;
  if (rm.settings->>'doctor')::boolean and array_length(roles, 1) < n - 1 then roles := roles || 'doctor'::text; end if;
  roles := roles || array_fill('villager'::text, array[greatest(n - array_length(roles, 1), 0)]);

  update wolf.players set in_game = false, role = null, alive = false, ready = false, night_target = null,
    vote_cast = false, vote_target = null, last_protected = null, seer_log = '[]', died_day = null, died_how = null
  where room_id = a.rid;
  for p in
    select id from wolf.players
     where room_id = a.rid and not has_left and wolf.connected(last_seen)
     order by random() limit 16
  loop
    i := i + 1;
    update wolf.players set in_game = true, alive = true, role = roles[i] where id = p.id;
  end loop;

  update wolf.rooms set phase = 'roles', day_no = 0, winner = null, last_night = null, last_vote = null,
    phase_ends_at = now() + interval '60 seconds' where id = a.rid;
  perform wolf.bump(a.rid);
  return wolf.state(a.rid, a.pid);
end $$;

-- "I've seen my role."
create or replace function public.wolf_ready(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wolf, public, pg_temp as $$
declare a record;
begin
  a := wolf.auth(p_code, p_token);
  update wolf.players set ready = true where id = a.pid;
  perform wolf.bump(a.rid);
  perform wolf.tick(a.rid);
  return wolf.state(a.rid, a.pid);
end $$;

-- Everyone picks someone at night, so nobody can tell who has a real job.
-- Wolves pick a victim, the seer a suspect to check, the doctor someone to protect; a villager's pick does nothing.
create or replace function public.wolf_night_pick(p_code text, p_token uuid, p_target uuid) returns jsonb
language plpgsql security definer set search_path = wolf, public, pg_temp as $$
declare a record; rm wolf.rooms; me wolf.players; t wolf.players;
begin
  a := wolf.auth(p_code, p_token);
  perform wolf.tick(a.rid);
  select * into rm from wolf.rooms where id = a.rid for update;
  select * into me from wolf.players where id = a.pid;
  if rm.phase <> 'night' then raise exception 'Night is over.'; end if;
  if not me.in_game or not me.alive then raise exception 'Only living players act at night.'; end if;
  select * into t from wolf.players where id = p_target and room_id = a.rid;
  if t.id is null or not t.in_game or not t.alive then raise exception 'Pick a living player.'; end if;
  if me.role = 'wolf' and t.role = 'wolf' then raise exception 'You can''t attack one of your own pack.'; end if;
  if me.role = 'doctor' and t.id = me.last_protected then raise exception 'You can''t protect the same player two nights in a row.'; end if;
  if me.role <> 'doctor' and t.id = me.id then raise exception 'Pick someone other than yourself.'; end if;
  update wolf.players set night_target = p_target where id = a.pid;
  perform wolf.bump(a.rid);
  perform wolf.tick(a.rid);
  return wolf.state(a.rid, a.pid);
end $$;

-- p_target null = "skip" (vote to eliminate nobody).
create or replace function public.wolf_vote(p_code text, p_token uuid, p_target uuid default null) returns jsonb
language plpgsql security definer set search_path = wolf, public, pg_temp as $$
declare a record; rm wolf.rooms; me wolf.players; t wolf.players;
begin
  a := wolf.auth(p_code, p_token);
  perform wolf.tick(a.rid);
  select * into rm from wolf.rooms where id = a.rid for update;
  select * into me from wolf.players where id = a.pid;
  if rm.phase <> 'vote' then raise exception 'Voting has closed.'; end if;
  if not me.in_game or not me.alive then raise exception 'Only living players vote.'; end if;
  if p_target is not null then
    select * into t from wolf.players where id = p_target and room_id = a.rid;
    if t.id is null or not t.in_game or not t.alive then raise exception 'Pick a living player.'; end if;
    if t.id = me.id then raise exception 'You can''t vote for yourself.'; end if;
  end if;
  update wolf.players set vote_cast = true, vote_target = p_target where id = a.pid;
  perform wolf.bump(a.rid);
  perform wolf.tick(a.rid);
  return wolf.state(a.rid, a.pid);
end $$;

-- Host moves things along: past the role cards, from dawn to day, from discussion to the vote, past the verdict.
create or replace function public.wolf_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wolf, public, pg_temp as $$
declare a record; rm wolf.rooms;
begin
  a := wolf.auth(p_code, p_token);
  select * into rm from wolf.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if rm.phase in ('roles', 'dawn', 'day', 'verdict') then
    perform wolf.advance(a.rid);
    perform wolf.bump(a.rid);
  end if;
  return wolf.state(a.rid, a.pid);
end $$;

create or replace function public.wolf_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wolf, public, pg_temp as $$
declare a record; rm wolf.rooms;
begin
  a := wolf.auth(p_code, p_token);
  select * into rm from wolf.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update wolf.players set in_game = false, role = null, alive = false, ready = false, night_target = null,
      vote_cast = false, vote_target = null, last_protected = null, seer_log = '[]', died_day = null, died_how = null
    where room_id = a.rid;
    update wolf.rooms set phase = 'lobby', day_no = 0, winner = null, last_night = null, last_vote = null,
      phase_ends_at = null where id = a.rid;
    perform wolf.bump(a.rid);
  end if;
  return wolf.state(a.rid, a.pid);
end $$;

create or replace function public.wolf_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = wolf, public, pg_temp as $$
declare a record; rm wolf.rooms;
begin
  a := wolf.auth(p_code, p_token);
  select * into rm from wolf.rooms where id = a.rid for update;
  update wolf.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform wolf.pick_host(a.rid); end if;
  perform wolf.bump(a.rid);
  perform wolf.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema wolf from anon, authenticated;
    grant select on public.wolf_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'wolf\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
