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

-- Who Said It questions.
insert into said.questions (id, q) values
(1,'What''s the worst thing you''ve ever spent money on?'),
(2,'What''s the dumbest way you''ve ever hurt yourself?'),
(3,'What food do you secretly eat when nobody''s around?'),
(4,'What would you do first if you won a million dollars?'),
(5,'What''s a smell you like that most people hate?'),
(6,'What''s the most overrated food?'),
(7,'What did you get in trouble for the most as a kid?'),
(8,'What''s the weirdest thing in your house right now?'),
(9,'What''s a movie everyone loves that you can''t stand?'),
(10,'What would your warning label say?'),
(11,'What''s the longest you''ve ever gone without a shower, and why?'),
(12,'What''s the worst haircut you''ve ever had?'),
(13,'What''s one thing you''d grab if your house was on fire (people and pets are safe)?'),
(14,'What''s the worst gift you''ve ever gotten?'),
(15,'What''s a gift you pretended to like?'),
(16,'What''s something you still don''t know how to do?'),
(17,'What did you believe as a kid that was totally wrong?'),
(18,'What''s your most useless talent?'),
(19,'What would you be arrested for, if you ever got arrested?'),
(20,'What song do you know every word to but won''t admit?'),
(21,'What''s the pettiest thing you''ve ever done?'),
(22,'What''s the last lie you told?'),
(23,'What''s something you''ve broken and never told anyone about?'),
(24,'What''s a chore you will do anything to get out of?'),
(25,'What''s your worst habit?'),
(26,'What animal are you most like, and why?'),
(27,'What would you name a boat?'),
(28,'What''s the grossest thing you''ve ever eaten?'),
(29,'What''s a fear you have that makes no sense?'),
(30,'What do you do in the car when you''re alone?'),
(31,'What would be the title of the book about your life?'),
(32,'What''s the worst job you''ve ever had?'),
(33,'What''s something you do that drives everyone here crazy?'),
(34,'What''s the first thing you''d do if you were invisible for a day?'),
(35,'What''s the last thing you looked up on your phone?'),
(36,'What''s a rule you break all the time?'),
(37,'What''s the most trouble you''ve been in at school?'),
(38,'What would you eat for your last meal?'),
(39,'What''s something you''d never do, even for a thousand dollars?'),
(40,'What would you do for a thousand dollars that most people wouldn''t?'),
(41,'What''s the best excuse you''ve ever used to get out of something?'),
(42,'What''s a word you can''t stand?'),
(43,'What''s the most embarrassing thing you''ve worn?'),
(44,'Who was your first celebrity crush?'),
(45,'What''s something everyone else likes that you think is boring?'),
(46,'What do you always forget?'),
(47,'What''s a weird food combination you love?'),
(48,'What''s the worst date you''ve ever been on?'),
(49,'What would your wrestling name be?'),
(50,'What''s the strangest dream you can remember?'),
(51,'What''s the first thing you notice about a person?'),
(52,'What''s something you were way too old for when you stopped doing it?'),
(53,'What''s the worst advice you''ve ever gotten?'),
(54,'What''s the best advice you''ve ever gotten?'),
(55,'What''s one thing you''d change about this house?'),
(56,'What''s something you''re way too competitive about?'),
(57,'What would you bring to a deserted island?'),
(58,'What do you think happens in the first hour of a zombie attack, for you?'),
(59,'What''s your go-to karaoke song?'),
(60,'What''s the most childish thing you still do?'),
(61,'What''s something you bought and never used?'),
(62,'What would you put on a billboard for everyone to see?'),
(63,'What''s a small thing that makes you way too happy?'),
(64,'What''s a small thing that makes you way too mad?'),
(65,'What''s the best thing you''ve ever found?'),
(66,'What''s the best meal you''ve ever had?'),
(67,'What''s the worst meal you''ve ever had?'),
(68,'What''s a TV show you''d be embarrassed to say you watch?'),
(69,'What''s something you wish you''d never quit?'),
(70,'What''s something you''re glad you quit?'),
(71,'What would your superpower be, and what would you really use it for?'),
(72,'What''s the weirdest thing you''ve ever done for money?'),
(73,'What''s your worst travel story, in one line?'),
(74,'What''s a place you never want to go back to?'),
(75,'What''s the longest you''ve ever slept?'),
(76,'What do you do when you can''t sleep?'),
(77,'What''s something you''d ban if you were president for a day?'),
(78,'What''s something you''d make free if you ran the world?'),
(79,'What''s the worst thing you''ve ever cooked?'),
(80,'What''s the one thing you can cook really well?'),
(81,'What''s something that''s always in your fridge?'),
(82,'What''s the oldest thing you own?'),
(83,'What''s the most expensive thing you''ve ever broken?'),
(84,'What did you want to be when you grew up?'),
(85,'What job would you be terrible at?'),
(86,'What job would you do for free?'),
(87,'What''s a compliment you''ll never forget?'),
(88,'What''s an insult you''ll never forget?'),
(89,'What''s the most scared you''ve ever been?'),
(90,'What''s something you''ve pretended to know about?'),
(91,'What''s a book or movie you lied about finishing?'),
(92,'What''s something you''ve stolen, even something tiny?'),
(93,'What''s the meanest prank you''ve ever pulled?'),
(94,'What''s the best prank anyone''s pulled on you?'),
(95,'What nickname did you have, or wish you had?'),
(96,'What would you get tattooed if you had to pick right now?'),
(97,'What''s a trend you''re glad is over?'),
(98,'What''s a trend you still miss?'),
(99,'What''s the first thing you do when you wake up?'),
(100,'What''s the last thing you do before bed?'),
(101,'What''s something you''d never let anyone borrow?'),
(102,'What''s something you borrowed and never gave back?'),
(103,'What would you do with an extra hour every day?'),
(104,'What''s the most useless thing you learned in school?'),
(105,'What subject were you worst at?'),
(106,'What''s your favorite thing about the person on your left?'),
(107,'What would the person on your right be famous for?'),
(108,'Who here would last the shortest time in the wild, and why?'),
(109,'Who here would you trust to plan your birthday, and why?'),
(110,'What''s the best thing about getting older?'),
(111,'What''s the worst thing about getting older?'),
(112,'What''s something you say way too much?'),
(113,'What''s a sound that drives you crazy?'),
(114,'What''s your favorite sound?'),
(115,'What''s something you''d do if nobody could judge you?'),
(116,'What''s the most stubborn thing you''ve ever done?'),
(117,'What''s the most lost you''ve ever been?'),
(118,'What''s something you''ve never told your parents?'),
(119,'What''s something your parents said that you now say too?'),
(120,'What''s a holiday tradition you could do without?'),
(121,'What''s your favorite family story?'),
(122,'What''s the worst thing about your phone?'),
(123,'What app do you waste the most time on?'),
(124,'What''s the oddest thing on your phone right now?'),
(125,'What''s something you''d put in a time capsule?'),
(126,'What would you do if you found a wallet with $500 in it?'),
(127,'What would you say to yourself at age 15?'),
(128,'What''s a question you hate being asked?'),
(129,'What''s your best party trick?'),
(130,'What''s the first thing you''d buy if money didn''t matter?'),
(131,'What''s a hill you''ll die on?'),
(132,'What''s the silliest argument you''ve ever had?'),
(133,'What''s something you can''t throw away?'),
(134,'What''s in your junk drawer?'),
(135,'What''s something you do differently from everyone else?'),
(136,'What''s the bravest thing you''ve ever done?'),
(137,'What''s the laziest thing you''ve ever done?'),
(138,'What do you do when you''re supposed to be working?'),
(139,'What''s a snack you refuse to share?'),
(140,'What''s the worst thing to run out of?'),
(141,'What would you do on a perfect day off?'),
(142,'What''s a sport you''d be great at if you ever tried?'),
(143,'What would your talk show be called?'),
(144,'What''s the strangest compliment you''ve ever gotten?'),
(145,'What''s one thing on your bucket list?'),
(146,'What''s one thing that''s NOT on your bucket list?'),
(147,'What''s something you''d bring back from when you were a kid?'),
(148,'What''s the most fun you''ve had for free?'),
(149,'What''s your excuse for being late?'),
(150,'What would you be the world champion of?'),
(151,'What''s something you''ve done that nobody here would believe?'),
(152,'What''s the first thing you''d teach a parrot to say?')
on conflict (id) do update set q = excluded.q;

notify pgrst, 'reload schema';
