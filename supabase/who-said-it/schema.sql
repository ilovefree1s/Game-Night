-- Who Said It: a party game for 3 to 12 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Everyone answers the same question in secret. Then all the answers show up with no names and everyone matches a
-- face to each one. Only when every guess is in are the writers revealed, one at a time: 2 points for each right
-- match, and the writer gets 1 for each person they fooled.

drop schema if exists said cascade;
drop function if exists public.said_pick(text, uuid, uuid, int, int);
create schema said;

create table said.questions (
  id int primary key,
  q  text not null
);

create table said.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',  -- lobby | write | match | reveal | tally | over
  questions     int not null default 5,
  timed         boolean not null default true,  -- 60 seconds to answer, 90 to match
  round_no      int not null default 0,         -- which question we're on
  question_id   int,
  authors       uuid[] not null default '{}',   -- whose answers get shown for this question, in order. Never sent to phones.
  a_no          int not null default 0,         -- which of those is being revealed
  used          int[] not null default '{}',
  revealed_at   timestamptz,
  phase_ends_at timestamptz,
  result        jsonb,                          -- every reveal for this question, worked out when the guessing ends
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table said.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references said.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  score     int not null default 0,
  answer    text,
  picks     jsonb not null default '{}',        -- answer number -> who they think wrote it
  locked    boolean not null default false,
  gain      int not null default 0,             -- points from this question, added to the score after the last reveal
  shown     int not null default 0,             -- how many of their answers have been used, so everyone gets a turn
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on said.players (room_id);

drop table if exists public.said_pings;
create table public.said_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.said_pings enable row level security;
create policy "anyone can read pings" on public.said_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.said_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function said.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function said.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function said.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update said.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.said_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function said.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from said.rooms where code = c);
  end loop;
  return c;
end $$;

create function said.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from said.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function said.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from said.players
   where room_id = rid and not has_left and said.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update said.rooms set host_id = nh where id = rid; end if;
end $$;

create function said.same(a text, b text) returns boolean language sql immutable as $$
  select regexp_replace(lower(coalesce(a, '')), '[^a-z0-9]+', '', 'g') = regexp_replace(lower(coalesce(b, '')), '[^a-z0-9]+', '', 'g')
$$;

-- ---------------------------------------------------------------- game flow

create function said.next_question(rid uuid) returns void language plpgsql as $$
declare rm said.rooms; qid int;
begin
  select * into rm from said.rooms where id = rid;
  if rm.round_no >= rm.questions then
    update said.rooms set phase = 'over', phase_ends_at = null, result = null where id = rid;
    return;
  end if;
  -- anyone who joined along the way is in from here on
  update said.players set in_game = true where room_id = rid and not in_game and not has_left and said.connected(last_seen);
  update said.players set answer = null, picks = '{}', locked = false, gain = 0 where room_id = rid;
  select id into qid from said.questions where id <> all (rm.used) order by random() limit 1;
  if qid is null then                                  -- been through them all: start again
    rm.used := '{}';
    select id into qid from said.questions where id is distinct from rm.question_id order by random() limit 1;
  end if;
  if qid is null then raise exception 'No questions are loaded. Run the questions SQL.'; end if;
  update said.rooms set phase = 'write', round_no = round_no + 1, question_id = qid, used = rm.used || qid, authors = '{}', a_no = 0,
    result = null, revealed_at = null, phase_ends_at = case when timed then now() + interval '60 seconds' end where id = rid;
end $$;

-- Pens down: put the answers up. Up to 6 a question, from whoever has had the fewest shown.
create function said.collect(rid uuid) returns void language plpgsql as $$
declare ids uuid[];
begin
  select array_agg(id order by random()) into ids from (
    select id from said.players where room_id = rid and in_game and answer is not null order by shown, random() limit 6) t;
  if ids is null then                                  -- nobody wrote anything
    update said.rooms set phase = 'reveal', revealed_at = now(), phase_ends_at = now() + interval '4 seconds', authors = '{}', a_no = 0,
      result = '[]'::jsonb where id = rid;
    return;
  end if;
  update said.players set shown = shown + 1 where id = any (ids);
  -- the only answer up is theirs: nothing for them to match
  if array_length(ids, 1) = 1 then update said.players set locked = true where id = ids[1]; end if;
  update said.rooms set phase = 'match', authors = ids, a_no = 0,
    phase_ends_at = case when timed then now() + interval '90 seconds' end where id = rid;
end $$;

-- Every guess is in: work out the whole question, then start revealing.
create function said.resolve(rid uuid) returns void language plpgsql as $$
declare rm said.rooms; all_of jsonb := '[]'::jsonb; who uuid; txt text; rows jsonb; fooled int;
begin
  select * into rm from said.rooms where id = rid;
  update said.players set gain = 0 where room_id = rid;
  for i in 1 .. coalesce(array_length(rm.authors, 1), 0) loop
    who := rm.authors[i];
    select answer into txt from said.players where id = who;
    -- two people wrote the very same thing? Picking either one is right.
    select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'pick', p.pick, 'ok', p.ok) order by p.ok desc, (p.pick is null), p.joined_at), '[]'::jsonb),
           count(*) filter (where p.pick is not null and not p.ok)
      into rows, fooled
      from (select x.id, w.id as pick, x.joined_at, coalesce(w.id = who or said.same(w.answer, txt), false) as ok
              from said.players x left join said.players w on w.room_id = rid and w.id::text = x.picks->>(i::text)
             where x.room_id = rid and x.in_game and x.id <> who and (not x.has_left or x.locked)) p;
    update said.players set gain = gain + 2 where id in (select (e->>'id')::uuid from jsonb_array_elements(rows) e where (e->>'ok')::boolean);
    update said.players set gain = gain + fooled where id = who;
    all_of := all_of || jsonb_build_object('author', who, 'fooled', fooled, 'rows', rows);
  end loop;
  update said.rooms set result = all_of, a_no = 0 where id = rid;
  perform said.next_reveal(rid);
end $$;

create function said.next_reveal(rid uuid) returns void language plpgsql as $$
declare rm said.rooms; len int;
begin
  select * into rm from said.rooms where id = rid;
  len := coalesce(array_length(rm.authors, 1), 0);
  if len = 0 then perform said.next_question(rid); return; end if;
  if rm.a_no < len then
    update said.rooms set phase = 'reveal', a_no = a_no + 1, revealed_at = now(),
      phase_ends_at = case when timed then now() + make_interval(secs => 7.5 + 0.3 * jsonb_array_length(rm.result->rm.a_no->'rows')) end where id = rid;
  else
    update said.players set score = score + gain where room_id = rid;
    update said.rooms set phase = 'tally', revealed_at = now(), phase_ends_at = case when timed then now() + interval '10 seconds' end where id = rid;
  end if;
end $$;

-- Timers and housekeeping, run on the server clock whenever any phone checks in.
create function said.tick(rid uuid) returns void language plpgsql as $$
declare rm said.rooms; changed boolean := false;
begin
  select * into rm from said.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from said.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform said.pick_host(rid);
    if (select host_id from said.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'write' then
    -- a second and a half of slack lets a last-moment answer arrive
    if now() > rm.phase_ends_at + interval '1.5 seconds' or not exists (
         select 1 from said.players where room_id = rid and in_game and not has_left and answer is null and said.connected(last_seen)) then
      perform said.collect(rid); changed := true;
    end if;
  elsif rm.phase = 'match' then
    if now() > rm.phase_ends_at + interval '1.5 seconds' or not exists (
         select 1 from said.players where room_id = rid and in_game and not has_left and not locked and said.connected(last_seen)) then
      perform said.resolve(rid); changed := true;
    end if;
  elsif rm.phase = 'reveal' and now() >= rm.phase_ends_at then
    perform said.next_reveal(rid); changed := true;
  elsif rm.phase = 'tally' and now() >= rm.phase_ends_at then
    perform said.next_question(rid); changed := true;
  end if;
  if changed then perform said.bump(rid); end if;
end $$;

-- What one phone gets to see. While matching, it gets the answers and which one is its own, never whose the rest are.
create function said.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm said.rooms; n int;
begin
  select * into rm from said.rooms where id = rid;
  n := coalesce(array_length(rm.authors, 1), 0);
  return jsonb_build_object(
    'now', said.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'questions', rm.questions, 'timed', rm.timed, 'round_no', rm.round_no,
      'q', case when rm.phase in ('write', 'match', 'reveal', 'tally') then (select q from said.questions where id = rm.question_id) end,
      'a_no', rm.a_no, 'answers', n,
      'texts', case when rm.phase in ('match', 'reveal') then (
        select coalesce(jsonb_agg(p.answer order by a.i), '[]'::jsonb) from unnest(rm.authors) with ordinality a(id, i) join said.players p on p.id = a.id) end,
      'mine', case when rm.phase = 'match' then array_position(rm.authors, pid) end,
      'phase_ends_at', said.ms(rm.phase_ends_at), 'revealed_at', said.ms(rm.revealed_at),
      'result', case when rm.phase = 'reveal' and rm.a_no > 0 then rm.result->(rm.a_no - 1) end),
    'my_answer', (select answer from said.players where id = pid),
    'my_picks', (select picks from said.players where id = pid),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game, 'score', p.score,
        'wrote', p.answer is not null, 'locked', p.locked, 'gain', case when rm.phase = 'tally' then p.gain end,
        'connected', said.connected(p.last_seen), 'left', p.has_left
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from said.players p where p.room_id = rid and (not p.has_left or (p.in_game and rm.phase <> 'lobby' and (p.score > 0 or p.answer is not null)))));
end $$;

create function said.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from said.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from said.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from said.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from said.rooms where id = rid for update skip locked;
  if found then update said.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.said_current_lobby() returns jsonb
language sql stable security definer set search_path = said, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from said.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from said.players where room_id = r.id and not has_left))
  from said.rooms r
  where exists (select 1 from said.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.said_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = said, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.said_pings where room_id in
    (select id from said.rooms where updated_at < now() - interval '12 hours');
  delete from said.rooms where updated_at < now() - interval '12 hours';
  insert into said.rooms (code) values (said.gen_code()) returning id into rid;
  insert into said.players (room_id, token, nickname, slot)
    values (rid, p_token, said.clean_nick(rid, p_nickname), 0) returning id into pid;
  update said.rooms set host_id = pid where id = rid;
  perform said.bump(rid);
  return said.state(rid, pid);
end $$;

create or replace function public.said_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = said, public, pg_temp as $$
declare
  rm said.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from said.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from said.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update said.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from said.players where room_id = rm.id and not has_left;
    if n >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g
     where g not in (select slot from said.players where room_id = rm.id and (not has_left or in_game));
    insert into said.players (room_id, token, nickname, slot)
      values (rm.id, p_token, said.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform said.bump(rm.id);
  return said.state(rm.id, pid);
end $$;

create or replace function public.said_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = said, public, pg_temp as $$
declare a record;
begin
  a := said.auth(p_code, p_token);
  perform said.tick(a.rid);
  return said.state(a.rid, a.pid);
end $$;

-- Host options. Any argument left null keeps its current value.
create or replace function public.said_set_options(p_code text, p_token uuid, p_questions int default null, p_timed boolean default null) returns jsonb
language plpgsql security definer set search_path = said, public, pg_temp as $$
declare a record; rm said.rooms;
begin
  a := said.auth(p_code, p_token);
  select * into rm from said.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update said.rooms set questions = case when p_questions in (3, 5, 8) then p_questions else questions end,
    timed = coalesce(p_timed, timed) where id = a.rid;
  perform said.bump(a.rid);
  return said.state(a.rid, a.pid);
end $$;

create or replace function public.said_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = said, public, pg_temp as $$
declare a record; rm said.rooms; n int;
begin
  a := said.auth(p_code, p_token);
  select * into rm from said.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return said.state(a.rid, a.pid); end if;
  select count(*) into n from said.players where room_id = a.rid and not has_left and said.connected(last_seen);
  if n < 3 then raise exception 'You need at least 3 players to start.'; end if;
  update said.players set in_game = false, score = 0, shown = 0 where room_id = a.rid;
  update said.rooms set round_no = 0 where id = a.rid;
  perform said.next_question(a.rid);
  perform said.bump(a.rid);
  return said.state(a.rid, a.pid);
end $$;

create or replace function public.said_answer(p_code text, p_token uuid, p_answer text, p_round int) returns jsonb
language plpgsql security definer set search_path = said, public, pg_temp as $$
declare a record; rm said.rooms; x text := left(btrim(regexp_replace(coalesce(p_answer, ''), '\s+', ' ', 'g')), 100);
begin
  a := said.auth(p_code, p_token);
  select * into rm from said.rooms where id = a.rid for update;
  if rm.phase <> 'write' or rm.round_no <> p_round then return said.state(a.rid, a.pid); end if;
  if x = '' then raise exception 'Type an answer first.'; end if;
  update said.players set answer = x where id = a.pid and in_game and answer is null;
  perform said.bump(a.rid);
  perform said.tick(a.rid);
  return said.state(a.rid, a.pid);
end $$;

-- Lock in all your matches at once: {"1": who, "3": who, ...}. Your own answer, strangers and repeats are dropped.
create or replace function public.said_match(p_code text, p_token uuid, p_picks jsonb, p_round int) returns jsonb
language plpgsql security definer set search_path = said, public, pg_temp as $$
declare a record; rm said.rooms; good jsonb := '{}'::jsonb; seen uuid[] := '{}'; w uuid;
begin
  a := said.auth(p_code, p_token);
  select * into rm from said.rooms where id = a.rid for update;
  if rm.phase = 'match' and rm.round_no = p_round and exists (select 1 from said.players where id = a.pid and in_game and not locked) then
    for i in 1 .. array_length(rm.authors, 1) loop
      select id into w from said.players where room_id = a.rid and in_game and answer is not null and id::text = p_picks->>(i::text);
      if w is not null and w <> a.pid and rm.authors[i] <> a.pid and w <> all (seen) then
        good := good || jsonb_build_object(i::text, w); seen := seen || w;
      end if;
    end loop;
    update said.players set picks = good, locked = true where id = a.pid;
    perform said.bump(a.rid);
    perform said.tick(a.rid);
  end if;
  return said.state(a.rid, a.pid);
end $$;

-- Host moves things along: pens down, reveal without the stragglers, next reveal, next question.
create or replace function public.said_next(p_code text, p_token uuid, p_round int, p_a int, p_phase text) returns jsonb
language plpgsql security definer set search_path = said, public, pg_temp as $$
declare a record; rm said.rooms;
begin
  a := said.auth(p_code, p_token);
  select * into rm from said.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  if rm.round_no = p_round and rm.a_no = p_a and rm.phase = p_phase and rm.phase in ('write', 'match', 'reveal', 'tally') then
    if rm.phase = 'write' then perform said.collect(a.rid);
    elsif rm.phase = 'match' then perform said.resolve(a.rid);
    elsif rm.phase = 'reveal' then perform said.next_reveal(a.rid);
    else perform said.next_question(a.rid); end if;
    perform said.bump(a.rid);
  end if;
  return said.state(a.rid, a.pid);
end $$;

create or replace function public.said_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = said, public, pg_temp as $$
declare a record; rm said.rooms;
begin
  a := said.auth(p_code, p_token);
  select * into rm from said.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase = 'over' then
    update said.players set in_game = false, score = 0, answer = null, picks = '{}', locked = false, gain = 0, shown = 0 where room_id = a.rid;
    update said.rooms set phase = 'lobby', round_no = 0, question_id = null, authors = '{}', a_no = 0, result = null, phase_ends_at = null where id = a.rid;
    perform said.bump(a.rid);
  end if;
  return said.state(a.rid, a.pid);
end $$;

create or replace function public.said_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = said, public, pg_temp as $$
declare a record; rm said.rooms;
begin
  a := said.auth(p_code, p_token);
  select * into rm from said.rooms where id = a.rid for update;
  update said.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform said.pick_host(a.rid); end if;
  perform said.bump(a.rid);
  perform said.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema said from anon, authenticated;
    grant select on public.said_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'said\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

-- ---------------------------------------------------------------- the host gets the job back after minimizing
-- (uses supabase/zz-keep-host, if that has been run)
do $$
begin
  if to_regprocedure('gnhost.remember()') is not null and to_regprocedure('gnhost.give_back()') is not null then
    alter table said.rooms add column if not exists main_host uuid;
    create trigger gn_remember_host before insert or update of host_id on said.rooms for each row execute function gnhost.remember();
    create trigger gn_give_host_back after update of last_seen on said.players for each row
      when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
end $$;
