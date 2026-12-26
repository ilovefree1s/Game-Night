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
