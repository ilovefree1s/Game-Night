-- Wrong Question: everyone answers a question, but one player was secretly asked a different one.
-- Server-side rules for Supabase (Postgres). For 3 to 12 players.
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Who got the different question is never sent to any phone until the round is over,
-- not even to the odd one out: they only ever see their own question.

drop schema if exists wrongq cascade;
create schema wrongq;

-- A pair of similar questions. Each round one of them (picked at random) is the real one.
create table wrongq.questions (
  id      int primary key,
  style   text not null,        -- number | person | rate | pick
  a       text not null,
  b       text not null,
  options jsonb                 -- the shared choices, for style = pick
);

create table wrongq.rooms (
  id          uuid primary key default gen_random_uuid(),
  code        text unique not null,
  host_id     uuid,
  phase       text not null default 'lobby',   -- lobby | answer | reveal | result
  style       text not null default 'mix',     -- what the host picked: mix | number | person | rate | pick
  cur_style   text,                            -- the style of the round being played
  round_no    int not null default 0,
  question_id int references wrongq.questions(id),
  flip        boolean not null default false,  -- false: a is the real question; true: b is
  odd_id      uuid,                            -- secret until the result
  used        int[] not null default '{}',
  result      jsonb,
  version     bigint not null default 0,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table wrongq.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references wrongq.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  answer    text,
  vote      uuid,
  score     int not null default 0,
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on wrongq.players (room_id);

drop table if exists public.wrongq_pings;
create table public.wrongq_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.wrongq_pings enable row level security;
create policy "anyone can read pings" on public.wrongq_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.wrongq_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function wrongq.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function wrongq.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function wrongq.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update wrongq.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.wrongq_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function wrongq.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from wrongq.rooms where code = c);
  end loop;
  return c;
end $$;

create function wrongq.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from wrongq.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function wrongq.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from wrongq.players
   where room_id = rid and not has_left and wrongq.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update wrongq.rooms set host_id = nh where id = rid; end if;
end $$;

-- The question a player was shown: the real one, or the other one for the odd player.
create function wrongq.question_for(rm wrongq.rooms, is_odd boolean) returns text language sql stable as $$
  select case when rm.flip <> is_odd then q.b else q.a end from wrongq.questions q where q.id = rm.question_id
$$;

-- ---------------------------------------------------------------- game flow

-- Voting is over: work out who was accused and hand out points.
-- The odd one is caught only if they got more votes than anyone else (a tie lets them off).
create function wrongq.resolve(rid uuid) returns void language plpgsql as $$
declare
  rm wrongq.rooms;
  odd_votes int;
  best_other int;
  caught boolean;
begin
  select * into rm from wrongq.rooms where id = rid;
  select count(*) into odd_votes from wrongq.players where room_id = rid and in_game and vote = rm.odd_id;
  select coalesce(max(c), 0) into best_other from (
    select count(*) as c from wrongq.players
     where room_id = rid and in_game and vote is not null and vote <> rm.odd_id group by vote) t;
  caught := odd_votes > best_other;

  update wrongq.players set score = score + 1 where room_id = rid and in_game and vote = rm.odd_id;
  if not caught then update wrongq.players set score = score + 2 where id = rm.odd_id; end if;

  update wrongq.rooms set phase = 'result', result = jsonb_build_object(
    'odd_id', rm.odd_id,
    'odd_question', wrongq.question_for(rm, true),
    'caught', caught,
    'votes', (select coalesce(jsonb_agg(jsonb_build_object('voter_id', p.id, 'target_id', p.vote) order by p.joined_at), '[]'::jsonb)
                from wrongq.players p where p.room_id = rid and p.in_game and p.vote is not null),
    'tally', (select coalesce(jsonb_agg(jsonb_build_object('player_id', p.id, 'votes',
                 (select count(*) from wrongq.players v where v.room_id = rid and v.in_game and v.vote = p.id))), '[]'::jsonb)
                from wrongq.players p where p.room_id = rid and p.in_game)
  ) where id = rid;
end $$;

-- Moves the round along once everyone who is still here has answered / voted.
create function wrongq.check_done(rid uuid) returns boolean language plpgsql as $$
declare rm wrongq.rooms;
begin
  select * into rm from wrongq.rooms where id = rid;
  if rm.phase = 'answer' then
    if (select count(*) from wrongq.players where room_id = rid and in_game and answer is not null) >= 2
       and not exists (select 1 from wrongq.players where room_id = rid and in_game and not has_left
                        and wrongq.connected(last_seen) and answer is null) then
      update wrongq.rooms set phase = 'reveal' where id = rid;
      return true;
    end if;
  elsif rm.phase = 'reveal' then
    if exists (select 1 from wrongq.players where room_id = rid and in_game and vote is not null)
       and not exists (select 1 from wrongq.players where room_id = rid and in_game and not has_left
                        and wrongq.connected(last_seen) and vote is null) then
      perform wrongq.resolve(rid);
      return true;
    end if;
  end if;
  return false;
end $$;

create function wrongq.tick(rid uuid) returns void language plpgsql as $$
declare
  rm wrongq.rooms;
  changed boolean := false;
begin
  select * into rm from wrongq.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from wrongq.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform wrongq.pick_host(rid);
    if (select host_id from wrongq.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if wrongq.check_done(rid) then changed := true; end if;
  if changed then perform wrongq.bump(rid); end if;
end $$;

create function wrongq.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare
  rm wrongq.rooms;
  me wrongq.players;
  shown boolean;
begin
  select * into rm from wrongq.rooms where id = rid;
  select * into me from wrongq.players where id = pid;
  shown := rm.phase in ('reveal', 'result');       -- answers and the real question are public from here on
  return jsonb_build_object(
    'now', wrongq.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'style', rm.style, 'cur_style', rm.cur_style, 'round_no', rm.round_no,
      'options', case when rm.phase <> 'lobby' and rm.cur_style = 'pick'
                      then (select options from wrongq.questions where id = rm.question_id) end,
      'question', case when shown then wrongq.question_for(rm, false) end,
      'result', case when rm.phase = 'result' then rm.result end),
    'my', jsonb_build_object(
      'in_game', me.in_game, 'answer', me.answer, 'vote', me.vote, 'score', me.score,
      'question', case when rm.phase <> 'lobby' and me.in_game then wrongq.question_for(rm, me.id = rm.odd_id) end),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game, 'score', p.score,
        'connected', wrongq.connected(p.last_seen),
        'answered', p.answer is not null, 'voted', p.vote is not null,
        'answer', case when shown and p.in_game then p.answer end
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from wrongq.players p where p.room_id = rid and (not p.has_left or p.in_game)));
end $$;

create function wrongq.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from wrongq.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from wrongq.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from wrongq.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from wrongq.rooms where id = rid for update skip locked;
  if found then update wrongq.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.wrongq_current_lobby() returns jsonb
language sql stable security definer set search_path = wrongq, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from wrongq.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from wrongq.players where room_id = r.id and not has_left))
  from wrongq.rooms r
  where exists (select 1 from wrongq.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.wrongq_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wrongq, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.wrongq_pings where room_id in
    (select id from wrongq.rooms where updated_at < now() - interval '12 hours');
  delete from wrongq.rooms where updated_at < now() - interval '12 hours';
  insert into wrongq.rooms (code) values (wrongq.gen_code()) returning id into rid;
  insert into wrongq.players (room_id, token, nickname, slot)
    values (rid, p_token, wrongq.clean_nick(rid, p_nickname), 0) returning id into pid;
  update wrongq.rooms set host_id = pid where id = rid;
  perform wrongq.bump(rid);
  return wrongq.state(rid, pid);
end $$;

create or replace function public.wrongq_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wrongq, public, pg_temp as $$
declare
  rm wrongq.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from wrongq.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from wrongq.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update wrongq.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from wrongq.players where room_id = rm.id and not has_left;
    if n >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g
     where g not in (select slot from wrongq.players where room_id = rm.id and (not has_left or in_game));
    insert into wrongq.players (room_id, token, nickname, slot)
      values (rm.id, p_token, wrongq.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform wrongq.bump(rm.id);
  return wrongq.state(rm.id, pid);
end $$;

create or replace function public.wrongq_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wrongq, public, pg_temp as $$
declare a record;
begin
  a := wrongq.auth(p_code, p_token);
  perform wrongq.tick(a.rid);
  return wrongq.state(a.rid, a.pid);
end $$;

-- Host picks the kind of question: one style, or a mix of all four.
create or replace function public.wrongq_set_style(p_code text, p_token uuid, p_style text) returns jsonb
language plpgsql security definer set search_path = wrongq, public, pg_temp as $$
declare a record; rm wrongq.rooms;
begin
  a := wrongq.auth(p_code, p_token);
  select * into rm from wrongq.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change the style.'; end if;
  if p_style not in ('mix', 'number', 'person', 'rate', 'pick') then raise exception 'Unknown style.'; end if;
  update wrongq.rooms set style = p_style where id = a.rid;
  perform wrongq.bump(a.rid);
  return wrongq.state(a.rid, a.pid);
end $$;

-- Starts a round (from the lobby, or straight from the last result).
create or replace function public.wrongq_start_round(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wrongq, public, pg_temp as $$
declare
  a record;
  rm wrongq.rooms;
  n int;
  st text;
  qid int;
  odd uuid;
begin
  a := wrongq.auth(p_code, p_token);
  select * into rm from wrongq.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a round.'; end if;
  if rm.phase not in ('lobby', 'result') then return wrongq.state(a.rid, a.pid); end if;
  select count(*) into n from wrongq.players where room_id = a.rid and not has_left and wrongq.connected(last_seen);
  if n < 3 then raise exception 'You need at least 3 players.'; end if;

  st := rm.style;
  if st = 'mix' then st := (array['number', 'person', 'rate', 'pick'])[1 + floor(random() * 4)::int]; end if;
  select id into qid from wrongq.questions where style = st and id <> all (rm.used) order by random() limit 1;
  if qid is null then   -- every question of this style has been asked: start that pile over
    update wrongq.rooms set used = array(select u from unnest(used) u
                                          where u not in (select id from wrongq.questions where style = st))
     where id = a.rid;
    select id into qid from wrongq.questions where style = st order by random() limit 1;
  end if;
  if qid is null then raise exception 'The question list is empty. Run the install script again.'; end if;

  update wrongq.players set in_game = false, answer = null, vote = null where room_id = a.rid;
  update wrongq.players set in_game = true where id in (
    select id from wrongq.players
     where room_id = a.rid and not has_left and wrongq.connected(last_seen) order by joined_at, id limit 12);
  select id into odd from wrongq.players where room_id = a.rid and in_game order by random() limit 1;
  update wrongq.rooms set phase = 'answer', cur_style = st, round_no = round_no + 1, question_id = qid,
    flip = random() < 0.5, odd_id = odd, used = array_append(used, qid), result = null where id = a.rid;
  perform wrongq.bump(a.rid);
  return wrongq.state(a.rid, a.pid);
end $$;

-- My answer to my question. Can be changed until everyone's answers are shown.
create or replace function public.wrongq_answer(p_code text, p_token uuid, p_answer text) returns jsonb
language plpgsql security definer set search_path = wrongq, public, pg_temp as $$
declare
  a record;
  rm wrongq.rooms;
  me wrongq.players;
  v text := btrim(coalesce(p_answer, ''));
begin
  a := wrongq.auth(p_code, p_token);
  select * into rm from wrongq.rooms where id = a.rid for update;
  select * into me from wrongq.players where id = a.pid;
  if rm.phase <> 'answer' then raise exception 'Answers are closed.'; end if;
  if not me.in_game then raise exception 'You are watching this round.'; end if;
  if rm.cur_style = 'number' then
    if v !~ '^[0-9]{1,6}$' then raise exception 'Type a whole number.'; end if;
    v := (v::int)::text;
  elsif rm.cur_style = 'rate' then
    if v !~ '^([1-9]|10)$' then raise exception 'Pick a number from 1 to 10.'; end if;
  elsif rm.cur_style = 'pick' then
    if not exists (select 1 from wrongq.questions q, jsonb_array_elements_text(q.options) o
                    where q.id = rm.question_id and o = v) then raise exception 'Pick one of the choices.'; end if;
  else
    if not exists (select 1 from wrongq.players where room_id = a.rid and in_game and id::text = v) then
      raise exception 'Pick someone who is playing this round.';
    end if;
  end if;
  update wrongq.players set answer = v where id = a.pid;
  perform wrongq.check_done(a.rid);
  perform wrongq.bump(a.rid);
  return wrongq.state(a.rid, a.pid);
end $$;

-- My vote for who got the different question. Can be changed until everyone has voted.
create or replace function public.wrongq_vote(p_code text, p_token uuid, p_target uuid) returns jsonb
language plpgsql security definer set search_path = wrongq, public, pg_temp as $$
declare
  a record;
  rm wrongq.rooms;
  me wrongq.players;
begin
  a := wrongq.auth(p_code, p_token);
  select * into rm from wrongq.rooms where id = a.rid for update;
  select * into me from wrongq.players where id = a.pid;
  if rm.phase <> 'reveal' then raise exception 'Voting is closed.'; end if;
  if not me.in_game then raise exception 'You are watching this round.'; end if;
  if p_target = a.pid then raise exception 'You can''t vote for yourself.'; end if;
  if not exists (select 1 from wrongq.players where id = p_target and room_id = a.rid and in_game) then
    raise exception 'Pick someone who is playing this round.';
  end if;
  update wrongq.players set vote = p_target where id = a.pid;
  perform wrongq.check_done(a.rid);
  perform wrongq.bump(a.rid);
  return wrongq.state(a.rid, a.pid);
end $$;

-- Host stops waiting: show the answers we have, or count the votes we have.
create or replace function public.wrongq_advance(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wrongq, public, pg_temp as $$
declare a record; rm wrongq.rooms;
begin
  a := wrongq.auth(p_code, p_token);
  select * into rm from wrongq.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can move things along.'; end if;
  if rm.phase = 'answer' then
    if (select count(*) from wrongq.players where room_id = a.rid and in_game and answer is not null) < 2 then
      raise exception 'Wait for at least 2 answers.';
    end if;
    update wrongq.rooms set phase = 'reveal' where id = a.rid;
    perform wrongq.bump(a.rid);
  elsif rm.phase = 'reveal' then
    perform wrongq.resolve(a.rid);
    perform wrongq.bump(a.rid);
  end if;
  return wrongq.state(a.rid, a.pid);
end $$;

-- Back to the lobby: scores start over.
create or replace function public.wrongq_back_to_lobby(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = wrongq, public, pg_temp as $$
declare a record; rm wrongq.rooms;
begin
  a := wrongq.auth(p_code, p_token);
  select * into rm from wrongq.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  update wrongq.players set in_game = false, answer = null, vote = null, score = 0 where room_id = a.rid;
  update wrongq.rooms set phase = 'lobby', round_no = 0, question_id = null, odd_id = null, result = null where id = a.rid;
  perform wrongq.bump(a.rid);
  return wrongq.state(a.rid, a.pid);
end $$;

create or replace function public.wrongq_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = wrongq, public, pg_temp as $$
declare a record; rm wrongq.rooms;
begin
  a := wrongq.auth(p_code, p_token);
  select * into rm from wrongq.rooms where id = a.rid for update;
  update wrongq.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform wrongq.pick_host(a.rid); end if;
  perform wrongq.bump(a.rid);
  perform wrongq.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema wrongq from anon, authenticated;
    grant select on public.wrongq_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'wrongq\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

-- Wrong Question: the question pairs. 100s = type a number, 200s = point at someone, 300s = rate 1 to 10, 400s = pick one.
-- To add your own, add rows with new ids and run this file again.
insert into wrongq.questions (id, style, a, b, options) values
(101, 'number', 'How many hours of sleep do you need to feel good?', 'How many slices of pizza could you eat in one sitting?', null),
(102, 'number', 'How many cups of coffee is too many for one day?', 'How many times do you hit snooze on a bad morning?', null),
(103, 'number', 'How many pairs of shoes do you own?', 'How many pairs of shoes does a person really need?', null),
(104, 'number', 'How many texts do you send on a normal day?', 'How many times a day do you check your phone?', null),
(105, 'number', 'How old were you when you got your first phone?', 'How old should a kid be before they get a phone?', null),
(106, 'number', 'How many minutes does it take you to get ready in the morning?', 'How many minutes long is the perfect shower?', null),
(107, 'number', 'How many days could you go without your phone?', 'How many days could you go without a shower?', null),
(108, 'number', 'How many countries have you been to?', 'How many states have you been to?', null),
(109, 'number', 'How many hours of TV do you watch in a week?', 'How many hours are you on your phone in a day?', null),
(110, 'number', 'How many kids is the perfect number to have?', 'How many pets is too many?', null),
(111, 'number', 'How many dollars would you pay for a really great burger?', 'How many dollars is too much for a movie ticket?', null),
(112, 'number', 'How many people would you invite to your dream birthday party?', 'How many close friends does a person need?', null),
(113, 'number', 'How many push-ups can you do in a row?', 'How many seconds can you hold your breath?', null),
(114, 'number', 'How many times have you moved homes?', 'How many different schools did you go to?', null),
(115, 'number', 'How many hours could you drive without stopping?', 'How many hours is too long for a flight?', null),
(116, 'number', 'How many alarms do you set to wake up?', 'How many times do you eat in a day?', null),
(117, 'number', 'At what age are you officially "old"?', 'What is the best age to be?', null),
(118, 'number', 'How many chicken nuggets make a proper meal?', 'How many cookies could you eat in a row?', null),
(119, 'number', 'How many minutes early do you like to arrive?', 'How many minutes late still counts as on time?', null),
(120, 'number', 'How many hours could you last alone in a haunted house?', 'How many hours could you sit in total silence?', null),
(121, 'number', 'How many dollars would it take for you to eat a bug?', 'How many dollars would it take for you to shave your head?', null),
(122, 'number', 'How many times have you watched your favorite movie?', 'How many times have you been on a plane?', null),
(123, 'number', 'How many glasses of water do you drink in a day?', 'How many snacks do you have in a day?', null),
(124, 'number', 'How many hours a week should a kid have to do chores?', 'How many hours of homework a week is too many?', null),
(125, 'number', 'How many photos did you take in the last week?', 'How many apps did you open today?', null),
(201, 'person', 'Who here would survive the longest in a zombie movie?', 'Who here would be the first to go in a zombie movie?', null),
(202, 'person', 'Who here is most likely to become famous?', 'Who here is most likely to end up on the news for something weird?', null),
(203, 'person', 'Who here would you want on your team for trivia night?', 'Who here would you want on your team in a food fight?', null),
(204, 'person', 'Who here is the best cook?', 'Who here is the pickiest eater?', null),
(205, 'person', 'Who here takes the longest to get ready?', 'Who here is always running late?', null),
(206, 'person', 'Who here would win a dance-off?', 'Who here has the most embarrassing dance moves?', null),
(207, 'person', 'Who here is most likely to laugh at the wrong moment?', 'Who here is most likely to cry at a movie?', null),
(208, 'person', 'Who here would you trust with a big secret?', 'Who here is the worst at keeping secrets?', null),
(209, 'person', 'Who here spends the most time on their phone?', 'Who here would last the longest without their phone?', null),
(210, 'person', 'Who here would you want driving on a long road trip?', 'Who here should never be in charge of the directions?', null),
(211, 'person', 'Who here is the loudest?', 'Who here talks the most?', null),
(212, 'person', 'Who here would make the best teacher?', 'Who here would be the strictest boss?', null),
(213, 'person', 'Who here would win the lottery and lose the ticket?', 'Who here would forget their own birthday?', null),
(214, 'person', 'Who here is the best at keeping a straight face?', 'Who here is the worst liar?', null),
(215, 'person', 'Who here is the most competitive?', 'Who here is the sorest loser?', null),
(216, 'person', 'Who here would you call if your car broke down?', 'Who here would you call for life advice?', null),
(217, 'person', 'Who here is the biggest neat freak?', 'Who here is the messiest?', null),
(218, 'person', 'Who here is most likely to stay up all night?', 'Who here is the first to fall asleep at a party?', null),
(219, 'person', 'Who here would make the best superhero?', 'Who here would make the best movie villain?', null),
(220, 'person', 'Who here tells the best stories?', 'Who here exaggerates the most?', null),
(221, 'person', 'Who here is the most stubborn?', 'Who here always thinks they''re right?', null),
(222, 'person', 'Who here would spend a million dollars the fastest?', 'Who here is the best with money?', null),
(223, 'person', 'Who here is the funniest?', 'Who here laughs at their own jokes the most?', null),
(224, 'person', 'Who here would win at hide and seek?', 'Who here would get lost in their own neighborhood?', null),
(225, 'person', 'Who here gives the best gifts?', 'Who here is the hardest to buy a gift for?', null),
(301, 'rate', 'How much do you like mornings?', 'How much do you like Mondays?', null),
(302, 'rate', 'How good a cook are you?', 'How good a singer are you?', null),
(303, 'rate', 'How spicy do you like your food?', 'How sweet do you like your drinks?', null),
(304, 'rate', 'How scared are you of spiders?', 'How scared are you of heights?', null),
(305, 'rate', 'How much do you like surprises?', 'How much do you like being the center of attention?', null),
(306, 'rate', 'How good are you at keeping secrets?', 'How good are you at telling a lie?', null),
(307, 'rate', 'How tidy is your bedroom right now?', 'How tidy is your car or backpack right now?', null),
(308, 'rate', 'How much do you like camping?', 'How much do you like long road trips?', null),
(309, 'rate', 'How good a dancer are you?', 'How good are you at karaoke?', null),
(310, 'rate', 'How hungry are you right now?', 'How tired are you right now?', null),
(311, 'rate', 'How much do you like scary movies?', 'How much do you like roller coasters?', null),
(312, 'rate', 'How patient are you?', 'How competitive are you?', null),
(313, 'rate', 'How much do you like pineapple on pizza?', 'How much do you like olives?', null),
(314, 'rate', 'How good is your memory?', 'How good is your sense of direction?', null),
(315, 'rate', 'How much do you like winter?', 'How much do you like rainy days?', null),
(316, 'rate', 'How funny do you think you are?', 'How smart do you think you are?', null),
(317, 'rate', 'How likely are you to cry at a movie?', 'How likely are you to laugh when someone trips?', null),
(318, 'rate', 'How much do you like your own handwriting?', 'How much do you like the sound of your own voice on a recording?', null),
(319, 'rate', 'How good are you at waking up on time?', 'How good are you at going to bed on time?', null),
(320, 'rate', 'How much do you enjoy shopping?', 'How much do you enjoy cleaning?', null),
(321, 'rate', 'How good are you at math in your head?', 'How good are you at spelling?', null),
(322, 'rate', 'How much do you like dogs?', 'How much do you like cats?', null),
(323, 'rate', 'How adventurous an eater are you?', 'How picky an eater are you?', null),
(324, 'rate', 'How much do you like talking on the phone?', 'How much do you like texting?', null),
(325, 'rate', 'How much do you like board games?', 'How much do you like video games?', null),
(401, 'pick', 'What''s the best pizza topping?', 'What''s the worst pizza topping?', '["Pepperoni", "Mushrooms", "Pineapple", "Olives", "Sausage", "Anchovies"]'::jsonb),
(402, 'pick', 'What''s the best season?', 'What''s the worst season?', '["Spring", "Summer", "Fall", "Winter"]'::jsonb),
(403, 'pick', 'Which chore do you mind the least?', 'Which chore do you hate the most?', '["Dishes", "Laundry", "Vacuuming", "Taking out the trash", "Cleaning the bathroom", "Cooking"]'::jsonb),
(404, 'pick', 'Which superpower would you pick?', 'Which superpower is the most overrated?', '["Flying", "Invisibility", "Mind reading", "Super strength", "Time travel", "Teleporting"]'::jsonb),
(405, 'pick', 'Which pet would you most want?', 'Which pet would you never want?', '["Dog", "Cat", "Fish", "Bird", "Hamster", "Snake"]'::jsonb),
(406, 'pick', 'What''s the best meal of the day?', 'Which meal could you skip?', '["Breakfast", "Lunch", "Dinner", "Dessert", "Midnight snack"]'::jsonb),
(407, 'pick', 'What''s the best holiday?', 'What''s the most overrated holiday?', '["Christmas", "Halloween", "Thanksgiving", "4th of July", "Valentine''s Day", "New Year''s Eve"]'::jsonb),
(408, 'pick', 'Which would you most want to be famous for?', 'Which would you be the worst at?', '["Singing", "Acting", "Sports", "Cooking", "Comedy", "Inventing"]'::jsonb),
(409, 'pick', 'What''s the best ice cream flavor?', 'What''s the most boring ice cream flavor?', '["Vanilla", "Chocolate", "Strawberry", "Mint chip", "Cookie dough", "Coffee"]'::jsonb),
(410, 'pick', 'Where would you most want to live?', 'Where would you least want to live?', '["Beach", "Mountains", "Big city", "Small town", "Farm", "Desert"]'::jsonb),
(411, 'pick', 'Which candy do you grab first?', 'Which candy gets left in the bowl?', '["Chocolate bar", "Gummy bears", "Lollipop", "Candy corn", "Sour candy", "Licorice"]'::jsonb),
(412, 'pick', 'What''s the best way to spend a Saturday?', 'What''s the worst way to spend a Saturday?', '["Sleeping in", "Hiking", "Shopping", "Video games", "Cleaning", "Watching sports"]'::jsonb),
(413, 'pick', 'Which sense would you want super-powered?', 'Which sense could you live without?', '["Sight", "Hearing", "Smell", "Taste", "Touch"]'::jsonb),
(414, 'pick', 'What''s the best breakfast?', 'Which breakfast would you never order?', '["Pancakes", "Eggs and bacon", "Cereal", "Oatmeal", "Bagel", "Smoothie"]'::jsonb),
(415, 'pick', 'Which animal would you want to be?', 'Which animal scares you the most?', '["Shark", "Eagle", "Bear", "Snake", "Wolf", "Spider"]'::jsonb),
(416, 'pick', 'What''s the best movie snack?', 'What''s the worst movie snack?', '["Popcorn", "Nachos", "Candy", "Hot dog", "Pretzel", "Slushie"]'::jsonb),
(417, 'pick', 'Which school subject was your favorite?', 'Which school subject was your worst?', '["Math", "English", "Science", "History", "Gym", "Art"]'::jsonb),
(418, 'pick', 'What''s the best drink with dinner?', 'Which drink would you never order?', '["Water", "Soda", "Milk", "Juice", "Iced tea", "Lemonade"]'::jsonb),
(419, 'pick', 'Which vacation would you pick?', 'Which vacation sounds exhausting?', '["Beach resort", "Theme park", "Camping", "Cruise", "Big city", "Ski trip"]'::jsonb),
(420, 'pick', 'What''s your favorite room in the house?', 'Which room do you spend the least time in?', '["Kitchen", "Living room", "Bedroom", "Bathroom", "Garage", "Backyard"]'::jsonb),
(421, 'pick', 'What''s the best fast food?', 'What''s the most overrated fast food?', '["Burgers", "Tacos", "Fried chicken", "Pizza", "Subs", "Chinese"]'::jsonb),
(422, 'pick', 'Which would you most like to be great at?', 'Which are you already the worst at?', '["Singing", "Dancing", "Drawing", "Cooking", "Sports", "Telling jokes"]'::jsonb),
(423, 'pick', 'What''s the best way to travel?', 'What''s the worst way to travel?', '["Plane", "Train", "Car", "Boat", "Bus", "Bike"]'::jsonb),
(424, 'pick', 'Which sandwich do you order?', 'Which sandwich would you send back?', '["Turkey", "Ham and cheese", "PB&J", "Tuna", "BLT", "Grilled cheese"]'::jsonb),
(425, 'pick', 'Which game would you pick for game night?', 'Which game always ends in a fight?', '["Monopoly", "Uno", "Charades", "Trivia", "Poker", "Scrabble"]'::jsonb)
on conflict (id) do update set style = excluded.style, a = excluded.a, b = excluded.b, options = excluded.options;
