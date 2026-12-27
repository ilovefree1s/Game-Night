-- Snap Answer: a speed-answer party game for 2 to 12 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Everyone gets the same question, types up to 4 characters and slaps. Fastest right answer gets the point.
-- Number questions: if nobody is exact, the closest gets it. Each phone times its own player; the server checks it.

drop schema if exists snap cascade;
create schema snap;

create table snap.questions (
  id        int primary key,
  kind      text not null,                      -- n = number, l = letters
  personal  boolean not null default false,     -- about one player, whose own answer is the right one
  q         text not null,
  a         text                                -- null for personal questions
);

create table snap.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',  -- lobby | play | reveal | over
  target        int not null default 10,
  personal      boolean not null default true,
  round_no      int not null default 0,
  question_id   int,
  about_id      uuid,                           -- who a personal question is about
  last_about    uuid,
  used          int[] not null default '{}',
  starts_at     timestamptz,                    -- when the question shows on every phone
  ends_at       timestamptz,
  revealed_at   timestamptz,
  phase_ends_at timestamptz,
  result        jsonb,
  winner_id     uuid,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table snap.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references snap.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  score     int not null default 0,
  answer    text,
  took_ms   int,
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on snap.players (room_id);

drop table if exists public.snap_pings;
create table public.snap_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.snap_pings enable row level security;
create policy "anyone can read pings" on public.snap_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.snap_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function snap.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function snap.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function snap.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update snap.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.snap_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function snap.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from snap.rooms where code = c);
  end loop;
  return c;
end $$;

create function snap.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from snap.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function snap.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from snap.players
   where room_id = rid and not has_left and snap.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update snap.rooms set host_id = nh where id = rid; end if;
end $$;

-- ---------------------------------------------------------------- game flow

-- Deal the next question. About 1 in 5 is personal (when the host allows it and at least 3 are playing).
create function snap.next_round(rid uuid) returns void language plpgsql as $$
declare
  rm snap.rooms;
  n int;
  pers boolean;
  qid int;
  who uuid;
begin
  select * into rm from snap.rooms where id = rid;
  -- anyone who joined during the last question is in from here on
  update snap.players set in_game = true where room_id = rid and not in_game and not has_left and snap.connected(last_seen);
  update snap.players set answer = null, took_ms = null where room_id = rid;
  select count(*) into n from snap.players where room_id = rid and in_game and not has_left and snap.connected(last_seen);
  pers := rm.personal and n >= 3 and random() < 0.2;
  if pers then
    select id into who from snap.players
     where room_id = rid and in_game and not has_left and snap.connected(last_seen) and id is distinct from rm.last_about
     order by random() limit 1;
  end if;
  select id into qid from snap.questions where personal = pers and id <> all (rm.used) order by random() limit 1;
  if qid is null then                                  -- been through them all: start that pile again
    rm.used := array(select u from unnest(rm.used) u join snap.questions q on q.id = u where q.personal <> pers);
    select id into qid from snap.questions where personal = pers order by random() limit 1;
  end if;
  if qid is null then raise exception 'No questions are loaded. Run the questions SQL.'; end if;
  update snap.rooms set phase = 'play', round_no = round_no + 1, question_id = qid, used = rm.used || qid,
    about_id = who, last_about = coalesce(who, rm.last_about), result = null, revealed_at = null, phase_ends_at = null,
    starts_at = now() + interval '3 seconds',
    ends_at = now() + interval '3 seconds' + case when pers then interval '20 seconds' else interval '15 seconds' end
  where id = rid;
end $$;

-- Time's up, or everyone has slapped: work out who gets the point.
create function snap.resolve(rid uuid) returns void language plpgsql as $$
declare
  rm snap.rooms;
  qu snap.questions;
  ans text;
  rights text[];
  win uuid;
  is_exact boolean := false;
  rows jsonb;
  n int;
begin
  select * into rm from snap.rooms where id = rid;
  select * into qu from snap.questions where id = rm.question_id;
  if qu.personal then select answer into ans from snap.players where id = rm.about_id; else ans := qu.a; end if;
  rights := string_to_array(ans, '|');

  if ans is not null then
    select id into win from snap.players
     where room_id = rid and in_game and answer = any (rights) and id is distinct from rm.about_id
     order by took_ms, joined_at limit 1;
    is_exact := win is not null;
    if win is null and qu.kind = 'n' then
      select id into win from snap.players
       where room_id = rid and in_game and answer is not null and id is distinct from rm.about_id
       order by abs(answer::int - rights[1]::int), took_ms, joined_at limit 1;
    end if;
  end if;
  if win is not null then update snap.players set score = score + 1 where id = win; end if;

  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'answer', answer, 'ms', took_ms,
           'right', coalesce(answer = any (rights), false),
           'off', case when qu.kind = 'n' and ans is not null then abs(answer::int - rights[1]::int) end)
           order by took_ms, joined_at), '[]'::jsonb), count(*)
    into rows, n
    from snap.players where room_id = rid and in_game and answer is not null and id is distinct from rm.about_id;

  update snap.rooms set phase = 'reveal', revealed_at = now(),
    phase_ends_at = now() + make_interval(secs => 5.5 + 0.7 * n),
    result = jsonb_build_object('answer', rights[1], 'exact', is_exact, 'winner_id', win, 'rows', rows)
  where id = rid;
end $$;

create function snap.after_reveal(rid uuid) returns void language plpgsql as $$
declare rm snap.rooms; w uuid;
begin
  select * into rm from snap.rooms where id = rid;
  select id into w from snap.players where room_id = rid and in_game and score >= rm.target order by score desc limit 1;
  if w is not null then
    update snap.rooms set phase = 'over', winner_id = w, phase_ends_at = null where id = rid;
  else
    perform snap.next_round(rid);
  end if;
end $$;

-- Timers and housekeeping, run on the server clock whenever any phone checks in.
create function snap.tick(rid uuid) returns void language plpgsql as $$
declare rm snap.rooms; changed boolean := false;
begin
  select * into rm from snap.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from snap.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform snap.pick_host(rid);
    if (select host_id from snap.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' and now() > rm.starts_at then
    -- a second and a half of slack lets a last-moment slap arrive
    if now() > rm.ends_at + interval '1.5 seconds' or not exists (
         select 1 from snap.players where room_id = rid and in_game and not has_left and answer is null and snap.connected(last_seen)) then
      perform snap.resolve(rid); changed := true;
    end if;
  elsif rm.phase = 'reveal' and now() >= rm.phase_ends_at then
    perform snap.after_reveal(rid); changed := true;
  end if;
  if changed then perform snap.bump(rid); end if;
end $$;

create function snap.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm snap.rooms; qu snap.questions;
begin
  select * into rm from snap.rooms where id = rid;
  select * into qu from snap.questions where id = rm.question_id;
  return jsonb_build_object(
    'now', snap.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'target', rm.target, 'personal', rm.personal, 'round_no', rm.round_no, 'about_id', rm.about_id,
      'q', case when rm.phase in ('play', 'reveal') then qu.q end,
      'kind', case when rm.phase in ('play', 'reveal') then qu.kind end,
      'starts_at', snap.ms(rm.starts_at), 'ends_at', snap.ms(rm.ends_at), 'revealed_at', snap.ms(rm.revealed_at),
      'result', case when rm.phase = 'reveal' then rm.result end, 'winner_id', rm.winner_id),
    'my_answer', (select answer from snap.players where id = pid),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game, 'score', p.score,
        'ms', p.took_ms, 'connected', snap.connected(p.last_seen)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from snap.players p where p.room_id = rid and (not p.has_left or (p.in_game and p.score > 0 and rm.phase <> 'lobby'))));
end $$;

create function snap.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from snap.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from snap.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from snap.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from snap.rooms where id = rid for update skip locked;
  if found then update snap.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.snap_current_lobby() returns jsonb
language sql stable security definer set search_path = snap, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from snap.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from snap.players where room_id = r.id and not has_left))
  from snap.rooms r
  where exists (select 1 from snap.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.snap_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.snap_pings where room_id in
    (select id from snap.rooms where updated_at < now() - interval '12 hours');
  delete from snap.rooms where updated_at < now() - interval '12 hours';
  insert into snap.rooms (code) values (snap.gen_code()) returning id into rid;
  insert into snap.players (room_id, token, nickname, slot)
    values (rid, p_token, snap.clean_nick(rid, p_nickname), 0) returning id into pid;
  update snap.rooms set host_id = pid where id = rid;
  perform snap.bump(rid);
  return snap.state(rid, pid);
end $$;

create or replace function public.snap_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare
  rm snap.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from snap.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from snap.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update snap.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from snap.players where room_id = rm.id and not has_left;
    if n >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g
     where g not in (select slot from snap.players where room_id = rm.id and (not has_left or in_game));
    insert into snap.players (room_id, token, nickname, slot)
      values (rm.id, p_token, snap.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform snap.bump(rm.id);
  return snap.state(rm.id, pid);
end $$;

create or replace function public.snap_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record;
begin
  a := snap.auth(p_code, p_token);
  perform snap.tick(a.rid);
  return snap.state(a.rid, a.pid);
end $$;

-- Host options. Any argument left null keeps its current value.
create or replace function public.snap_set_options(p_code text, p_token uuid, p_target int default null, p_personal boolean default null) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record; rm snap.rooms;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update snap.rooms set target = case when p_target in (5, 10, 15) then p_target else target end,
    personal = coalesce(p_personal, personal) where id = a.rid;
  perform snap.bump(a.rid);
  return snap.state(a.rid, a.pid);
end $$;

create or replace function public.snap_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record; rm snap.rooms; n int;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return snap.state(a.rid, a.pid); end if;
  select count(*) into n from snap.players where room_id = a.rid and not has_left and snap.connected(last_seen);
  if n < 2 then raise exception 'You need at least 2 players to start.'; end if;
  update snap.players set in_game = false, score = 0 where room_id = a.rid;
  update snap.rooms set round_no = 0, winner_id = null, last_about = null where id = a.rid;
  perform snap.next_round(a.rid);
  perform snap.bump(a.rid);
  return snap.state(a.rid, a.pid);
end $$;

-- Slap! p_ms is how long this phone has been showing the question. It can't be longer than the question has been
-- out, or more than 4 seconds shorter (that covers slow wifi without letting a phone claim it was instant).
create or replace function public.snap_answer(p_code text, p_token uuid, p_answer text, p_ms int, p_round int) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare
  a record;
  rm snap.rooms;
  me snap.players;
  k text;
  pers boolean;
  x text := upper(btrim(coalesce(p_answer, '')));
  gone int;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  select * into me from snap.players where id = a.pid;
  if rm.phase <> 'play' or rm.round_no <> p_round or not me.in_game or me.answer is not null
     or now() > rm.ends_at + interval '1.5 seconds' then
    return snap.state(a.rid, a.pid);            -- too late, or already in: nothing to do
  end if;
  if now() < rm.starts_at - interval '0.5 seconds' then raise exception 'Wait for the question!'; end if;
  select kind, personal into k, pers from snap.questions where id = rm.question_id;
  if k = 'n' and x !~ '^[0-9]{1,4}$' then raise exception 'Type a number first.'; end if;
  if k = 'l' and x !~ '^[A-Z]{1,4}$' then raise exception 'Type your answer first.'; end if;
  if k = 'n' then x := (x::int)::text; end if;
  -- About-you questions all want one letter ("Y or N", "first letter of..."): YES counts as Y, BLUE as B.
  if k = 'l' and pers then x := case when rm.question_id = 381 and x in ('NONE', 'NO', 'NA') then 'X' else left(x, 1) end; end if;
  gone := greatest(0, (extract(epoch from (now() - rm.starts_at)) * 1000)::int);
  update snap.players set answer = x, took_ms = least(gone, greatest(coalesce(p_ms, gone), gone - 4000, 200)) where id = a.pid;
  perform snap.bump(a.rid);
  perform snap.tick(a.rid);
  return snap.state(a.rid, a.pid);
end $$;

-- Host skips the rest of the reveal.
create or replace function public.snap_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record; rm snap.rooms;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if rm.phase = 'reveal' then
    perform snap.after_reveal(a.rid);
    perform snap.bump(a.rid);
  end if;
  return snap.state(a.rid, a.pid);
end $$;

create or replace function public.snap_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record; rm snap.rooms;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update snap.players set in_game = false, score = 0, answer = null, took_ms = null where room_id = a.rid;
    update snap.rooms set phase = 'lobby', round_no = 0, question_id = null, about_id = null, result = null,
      winner_id = null, phase_ends_at = null where id = a.rid;
    perform snap.bump(a.rid);
  end if;
  return snap.state(a.rid, a.pid);
end $$;

create or replace function public.snap_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record; rm snap.rooms;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  update snap.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform snap.pick_host(a.rid); end if;
  perform snap.bump(a.rid);
  perform snap.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema snap from anon, authenticated;
    grant select on public.snap_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'snap\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
