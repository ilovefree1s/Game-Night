-- Tall Tale: a bluffing game for 3 to 12 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Everyone sees a strange but true fact with a piece missing and makes up a lie to fill it in. The truth is mixed in
-- with the lies and everyone picks at the same time. Only when every pick is in are the lies revealed, then the truth:
-- 2 points for finding the truth, and 1 for each person who fell for your lie.

drop schema if exists tale cascade;
create schema tale;

create table tale.facts (
  id     int primary key,
  q      text not null,          -- with ____ where the missing piece goes
  answer text not null,
  near   text not null default '',  -- other ways to say the answer, split by ;  "a+b" means any answer with both words
  note   text not null default ''
);

create table tale.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',  -- lobby | write | pick | reveal | over
  facts         int not null default 5,
  timed         boolean not null default true,  -- 60 seconds to write, 45 to pick
  round_no      int not null default 0,         -- which fact we're on
  fact_id       int,
  choices       jsonb not null default '[]',    -- every lie and the truth, in the order shown. Who wrote them is never sent to phones early.
  a_no          int not null default 0,         -- which reveal we're on
  used          int[] not null default '{}',
  revealed_at   timestamptz,
  phase_ends_at timestamptz,
  result        jsonb,                          -- every reveal for this fact, worked out when the picking ends
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table tale.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references tale.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  score     int not null default 0,
  answer    text,
  pick      int,                                -- the choice they think is true
  locked    boolean not null default false,
  gain      int not null default 0,             -- points from this fact, added to the score when the truth comes out
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on tale.players (room_id);

drop table if exists public.tale_pings;
create table public.tale_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.tale_pings enable row level security;
create policy "anyone can read pings" on public.tale_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.tale_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function tale.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function tale.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function tale.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update tale.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.tale_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function tale.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from tale.rooms where code = c);
  end loop;
  return c;
end $$;

create function tale.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from tale.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function tale.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from tale.players
   where room_id = rid and not has_left and tale.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update tale.rooms set host_id = nh where id = rid; end if;
end $$;

-- "The Wild Camels!" and "wild camel" are the same lie.
create function tale.norm(t text) returns text language sql immutable as $$
  select coalesce(string_agg(case when length(w) > 3 and w like '%s' and w not like '%ss' then left(w, -1) else w end, ' ' order by i), '')
    from regexp_split_to_table(btrim(regexp_replace(regexp_replace(lower(coalesce(t, '')), '[''’‘`]', '', 'g'), '[^[:alnum:]]+', ' ', 'g')), ' ')
         with ordinality x(w, i)
   where w not in ('', 'a', 'an', 'the', 'some', 'their', 'his', 'her', 'its')
$$;

-- How many letters apart two words are (stops counting past 2).
create function tale.apart(a text, b text) returns int language plpgsql immutable as $$
declare prev int[]; cur int[]; n int := length(b);
begin
  if abs(length(a) - n) > 2 then return 3; end if;
  prev := array(select generate_series(0, n));
  for i in 1 .. length(a) loop
    cur := array[i];
    for j in 1 .. n loop
      cur := cur || least(prev[j + 1] + 1, cur[j] + 1, prev[j] + case when substr(a, i, 1) = substr(b, j, 1) then 0 else 1 end);
    end loop;
    prev := cur;
  end loop;
  return prev[n + 1];
end $$;

-- Is this lie really the truth? (Spelled a bit wrong, said another way, or with extra words around it.)
create function tale.is_truth(p_text text, p_fact int) returns boolean language plpgsql stable as $$
declare f tale.facts; x text := tale.norm(p_text); y text; item text; words text[];
begin
  select * into f from tale.facts where id = p_fact;
  y := tale.norm(f.answer); words := string_to_array(x, ' ');
  if x = '' then return false; end if;
  if x = y or string_to_array(y, ' ') <@ words then return true; end if;
  if x !~ '[0-9]' and length(y) >= 5 and tale.apart(x, y) <= (case when length(y) >= 9 then 2 else 1 end) then return true; end if;
  foreach item in array string_to_array(f.near, ';') loop
    if item like '%+%' then
      if (select bool_and(tale.norm(w) = any (words)) from unnest(string_to_array(item, '+')) w where w <> '') then return true; end if;
    elsif item <> '' and tale.norm(item) = x then return true; end if;
  end loop;
  return false;
end $$;

-- Tidy a lie so nothing about how it's typed gives it away.
create function tale.tidy(p_text text, p_fact int) returns text language plpgsql stable as $$
declare x text := translate(coalesce(p_text, ''), '’‘“”"', ''''); before text;
begin
  x := btrim(regexp_replace(x, '\s+', ' ', 'g'));
  x := regexp_replace(x, '[\s.,!;:]+$', '');
  select lower(split_part(q, '____', 1)) into before from tale.facts where id = p_fact;
  if before ~ '\m(a|an|the)\s*$' then x := regexp_replace(x, '^(a|an|the)\s+', '', 'i'); end if;   -- the fact already says "a"
  return btrim(left(x, 40));
end $$;

-- ---------------------------------------------------------------- game flow

create function tale.next_fact(rid uuid) returns void language plpgsql as $$
declare rm tale.rooms; fid int;
begin
  select * into rm from tale.rooms where id = rid;
  if rm.round_no >= rm.facts then
    update tale.rooms set phase = 'over', phase_ends_at = null, result = null where id = rid;
    return;
  end if;
  -- anyone who joined along the way is in from here on
  update tale.players set in_game = true where room_id = rid and not in_game and not has_left and tale.connected(last_seen);
  update tale.players set answer = null, pick = null, locked = false, gain = 0 where room_id = rid;
  select id into fid from tale.facts where id <> all (rm.used) order by random() limit 1;
  if fid is null then                                  -- been through them all: start again
    rm.used := '{}';
    select id into fid from tale.facts where id is distinct from rm.fact_id order by random() limit 1;
  end if;
  if fid is null then raise exception 'No facts are loaded. Run the facts SQL.'; end if;
  update tale.rooms set phase = 'write', round_no = round_no + 1, fact_id = fid, used = rm.used || fid, choices = '[]', a_no = 0,
    result = null, revealed_at = null, phase_ends_at = case when timed then now() + interval '60 seconds' end where id = rid;
end $$;

-- Pens down: mix the truth in with the lies. The same lie from two people shows once and scores for both.
create function tale.collect(rid uuid) returns void language plpgsql as $$
declare rm tale.rooms; mix jsonb;
begin
  select * into rm from tale.rooms where id = rid;
  select jsonb_agg(c order by random()) into mix from (
    select jsonb_build_object('t', (array_agg(answer order by joined_at))[1], 'by', jsonb_agg(id order by joined_at), 'true', false) as c
      from tale.players where room_id = rid and in_game and answer is not null group by coalesce(nullif(tale.norm(answer), ''), answer)
    union all
    select jsonb_build_object('t', answer, 'by', '[]'::jsonb, 'true', true) from tale.facts where id = rm.fact_id) t;
  update tale.rooms set choices = mix, a_no = 0 where id = rid;
  if jsonb_array_length(mix) = 1 then                  -- nobody wrote a lie: just tell them the truth
    perform tale.resolve(rid);
  else
    update tale.rooms set phase = 'pick', phase_ends_at = case when timed then now() + interval '45 seconds' end where id = rid;
  end if;
end $$;

-- Every pick is in: work out all the reveals. Lies that fooled someone go first, smallest catch to biggest, then the truth.
create function tale.resolve(rid uuid) returns void language plpgsql as $$
declare rm tale.rooms; c jsonb; who jsonb; n int; lies jsonb := '[]'::jsonb; truth jsonb;
begin
  select * into rm from tale.rooms where id = rid;
  update tale.players set gain = 0 where room_id = rid;
  for i in 1 .. jsonb_array_length(rm.choices) loop
    c := rm.choices->(i - 1);
    select coalesce(jsonb_agg(id order by joined_at), '[]'::jsonb), count(*) into who, n
      from tale.players where room_id = rid and in_game and pick = i;
    if (c->>'true')::boolean then
      truth := jsonb_build_object('t', c->>'t', 'true', true, 'who', who, 'by', '[]'::jsonb,
        'note', (select note from tale.facts where id = rm.fact_id), 'lies', jsonb_array_length(rm.choices) - 1);
      update tale.players set gain = gain + 2 where room_id = rid and in_game and pick = i;
    elsif n > 0 then
      lies := lies || jsonb_build_object('t', c->>'t', 'true', false, 'who', who, 'by', c->'by');
      update tale.players set gain = gain + n where room_id = rid and (c->'by') @> to_jsonb(id::text);
    end if;
  end loop;
  select coalesce(jsonb_agg(l order by jsonb_array_length(l->'who'), random()), '[]'::jsonb) into lies from jsonb_array_elements(lies) l;
  update tale.rooms set result = lies || truth, a_no = 0 where id = rid;
  perform tale.next_reveal(rid);
end $$;

create function tale.next_reveal(rid uuid) returns void language plpgsql as $$
declare rm tale.rooms; last boolean;
begin
  select * into rm from tale.rooms where id = rid;
  if rm.a_no >= jsonb_array_length(rm.result) then perform tale.next_fact(rid); return; end if;
  last := rm.a_no = jsonb_array_length(rm.result) - 1;
  if last then update tale.players set score = score + gain where room_id = rid; end if;
  update tale.rooms set phase = 'reveal', a_no = a_no + 1, revealed_at = now(),
    phase_ends_at = case when timed then now() + make_interval(secs => case when last then 14 else 8 end) end where id = rid;
end $$;

-- Timers and housekeeping, run on the server clock whenever any phone checks in.
create function tale.tick(rid uuid) returns void language plpgsql as $$
declare rm tale.rooms; changed boolean := false;
begin
  select * into rm from tale.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from tale.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform tale.pick_host(rid);
    if (select host_id from tale.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'write' then
    -- a second and a half of slack lets a last-moment lie arrive
    if now() > rm.phase_ends_at + interval '1.5 seconds' or not exists (
         select 1 from tale.players where room_id = rid and in_game and not has_left and answer is null and tale.connected(last_seen)) then
      perform tale.collect(rid); changed := true;
    end if;
  elsif rm.phase = 'pick' then
    if now() > rm.phase_ends_at + interval '1.5 seconds' or not exists (
         select 1 from tale.players where room_id = rid and in_game and not has_left and not locked and tale.connected(last_seen)) then
      perform tale.resolve(rid); changed := true;
    end if;
  elsif rm.phase = 'reveal' and now() >= rm.phase_ends_at then
    perform tale.next_reveal(rid); changed := true;
  end if;
  if changed then perform tale.bump(rid); end if;
end $$;

-- What one phone gets to see. While picking, it gets the choices and which one is its own, never which is true or whose the rest are.
create function tale.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm tale.rooms; last boolean;
begin
  select * into rm from tale.rooms where id = rid;
  last := rm.phase = 'reveal' and rm.a_no = jsonb_array_length(rm.result);
  return jsonb_build_object(
    'now', tale.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'facts', rm.facts, 'timed', rm.timed, 'round_no', rm.round_no, 'a_no', rm.a_no,
      'q', case when rm.phase in ('write', 'pick', 'reveal') then (select q from tale.facts where id = rm.fact_id) end,
      'choices', case when rm.phase = 'pick' then (
        select jsonb_agg(c->>'t' order by i) from jsonb_array_elements(rm.choices) with ordinality x(c, i)) end,
      'mine', case when rm.phase = 'pick' then (
        select i from jsonb_array_elements(rm.choices) with ordinality x(c, i) where c->'by' @> to_jsonb(pid::text)) end,
      'phase_ends_at', tale.ms(rm.phase_ends_at), 'revealed_at', tale.ms(rm.revealed_at),
      'result', case when rm.phase = 'reveal' then rm.result->(rm.a_no - 1) end),
    'my_answer', (select answer from tale.players where id = pid),
    'my_pick', (select pick from tale.players where id = pid),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game, 'score', p.score,
        'wrote', p.answer is not null, 'locked', p.locked, 'gain', case when last then p.gain end,
        'connected', tale.connected(p.last_seen), 'left', p.has_left
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from tale.players p where p.room_id = rid and (not p.has_left or (p.in_game and rm.phase <> 'lobby' and (p.score > 0 or p.answer is not null)))));
end $$;

create function tale.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from tale.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from tale.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from tale.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from tale.rooms where id = rid for update skip locked;
  if found then update tale.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.tale_current_lobby() returns jsonb
language sql stable security definer set search_path = tale, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from tale.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from tale.players where room_id = r.id and not has_left))
  from tale.rooms r
  where exists (select 1 from tale.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.tale_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = tale, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.tale_pings where room_id in
    (select id from tale.rooms where updated_at < now() - interval '12 hours');
  delete from tale.rooms where updated_at < now() - interval '12 hours';
  insert into tale.rooms (code) values (tale.gen_code()) returning id into rid;
  insert into tale.players (room_id, token, nickname, slot)
    values (rid, p_token, tale.clean_nick(rid, p_nickname), 0) returning id into pid;
  update tale.rooms set host_id = pid where id = rid;
  perform tale.bump(rid);
  return tale.state(rid, pid);
end $$;

create or replace function public.tale_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = tale, public, pg_temp as $$
declare
  rm tale.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from tale.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from tale.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update tale.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from tale.players where room_id = rm.id and not has_left;
    if n >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g
     where g not in (select slot from tale.players where room_id = rm.id and (not has_left or in_game));
    insert into tale.players (room_id, token, nickname, slot)
      values (rm.id, p_token, tale.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform tale.bump(rm.id);
  return tale.state(rm.id, pid);
end $$;

create or replace function public.tale_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = tale, public, pg_temp as $$
declare a record;
begin
  a := tale.auth(p_code, p_token);
  perform tale.tick(a.rid);
  return tale.state(a.rid, a.pid);
end $$;

-- Host options. Any argument left null keeps its current value.
create or replace function public.tale_set_options(p_code text, p_token uuid, p_facts int default null, p_timed boolean default null) returns jsonb
language plpgsql security definer set search_path = tale, public, pg_temp as $$
declare a record; rm tale.rooms;
begin
  a := tale.auth(p_code, p_token);
  select * into rm from tale.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update tale.rooms set facts = case when p_facts in (3, 5, 8) then p_facts else facts end,
    timed = coalesce(p_timed, timed) where id = a.rid;
  perform tale.bump(a.rid);
  return tale.state(a.rid, a.pid);
end $$;

create or replace function public.tale_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = tale, public, pg_temp as $$
declare a record; rm tale.rooms; n int;
begin
  a := tale.auth(p_code, p_token);
  select * into rm from tale.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return tale.state(a.rid, a.pid); end if;
  select count(*) into n from tale.players where room_id = a.rid and not has_left and tale.connected(last_seen);
  if n < 3 then raise exception 'You need at least 3 players to start.'; end if;
  update tale.players set in_game = false, score = 0 where room_id = a.rid;
  update tale.rooms set round_no = 0 where id = a.rid;
  perform tale.next_fact(a.rid);
  perform tale.bump(a.rid);
  return tale.state(a.rid, a.pid);
end $$;

create or replace function public.tale_answer(p_code text, p_token uuid, p_answer text, p_round int) returns jsonb
language plpgsql security definer set search_path = tale, public, pg_temp as $$
declare a record; rm tale.rooms; x text;
begin
  a := tale.auth(p_code, p_token);
  select * into rm from tale.rooms where id = a.rid for update;
  if rm.phase <> 'write' or rm.round_no <> p_round then return tale.state(a.rid, a.pid); end if;
  x := tale.tidy(p_answer, rm.fact_id);
  if x = '' then raise exception 'Make something up first.'; end if;
  if tale.is_truth(x, rm.fact_id) then raise exception 'Too close to the truth! Make up something else.'; end if;
  update tale.players set answer = x where id = a.pid and in_game and answer is null;
  perform tale.bump(a.rid);
  perform tale.tick(a.rid);
  return tale.state(a.rid, a.pid);
end $$;

-- Lock in the one you think is true. Your own lie doesn't count.
create or replace function public.tale_pick(p_code text, p_token uuid, p_choice int, p_round int) returns jsonb
language plpgsql security definer set search_path = tale, public, pg_temp as $$
declare a record; rm tale.rooms;
begin
  a := tale.auth(p_code, p_token);
  select * into rm from tale.rooms where id = a.rid for update;
  if rm.phase = 'pick' and rm.round_no = p_round and p_choice between 1 and jsonb_array_length(rm.choices)
     and exists (select 1 from tale.players where id = a.pid and in_game and not locked) then
    if rm.choices->(p_choice - 1)->'by' @> to_jsonb(a.pid::text) then raise exception 'You can''t pick your own lie.'; end if;
    update tale.players set pick = p_choice, locked = true where id = a.pid;
    perform tale.bump(a.rid);
    perform tale.tick(a.rid);
  end if;
  return tale.state(a.rid, a.pid);
end $$;

-- Host moves things along: pens down, reveal without the stragglers, next reveal, next fact.
create or replace function public.tale_next(p_code text, p_token uuid, p_round int, p_a int, p_phase text) returns jsonb
language plpgsql security definer set search_path = tale, public, pg_temp as $$
declare a record; rm tale.rooms;
begin
  a := tale.auth(p_code, p_token);
  select * into rm from tale.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  if rm.round_no = p_round and rm.a_no = p_a and rm.phase = p_phase and rm.phase in ('write', 'pick', 'reveal') then
    if rm.phase = 'write' then perform tale.collect(a.rid);
    elsif rm.phase = 'pick' then perform tale.resolve(a.rid);
    else perform tale.next_reveal(a.rid); end if;
    perform tale.bump(a.rid);
  end if;
  return tale.state(a.rid, a.pid);
end $$;

create or replace function public.tale_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = tale, public, pg_temp as $$
declare a record; rm tale.rooms;
begin
  a := tale.auth(p_code, p_token);
  select * into rm from tale.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase = 'over' then
    update tale.players set in_game = false, score = 0, answer = null, pick = null, locked = false, gain = 0 where room_id = a.rid;
    update tale.rooms set phase = 'lobby', round_no = 0, fact_id = null, choices = '[]', a_no = 0, result = null, phase_ends_at = null where id = a.rid;
    perform tale.bump(a.rid);
  end if;
  return tale.state(a.rid, a.pid);
end $$;

create or replace function public.tale_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = tale, public, pg_temp as $$
declare a record; rm tale.rooms;
begin
  a := tale.auth(p_code, p_token);
  select * into rm from tale.rooms where id = a.rid for update;
  update tale.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform tale.pick_host(a.rid); end if;
  perform tale.bump(a.rid);
  perform tale.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema tale from anon, authenticated;
    grant select on public.tale_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'tale\_%'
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
    alter table tale.rooms add column if not exists main_host uuid;
    create trigger gn_remember_host before insert or update of host_id on tale.rooms for each row execute function gnhost.remember();
    create trigger gn_give_host_back after update of last_seen on tale.players for each row
      when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
end $$;

-- Tall Tale facts: every one looked up (mostly Wikipedia, December 2026).
insert into tale.facts (id, q, answer, near, note) values
(1,'In 1932, Australian soldiers with machine guns were sent to fight ____.','emus','emu;birds;bird','They called it the Emu War. The emus mostly won.'),
(2,'The national animal of Scotland is the ____.','unicorn','','It has been on Scottish royal symbols for centuries.'),
(3,'A group of flamingos is called a ____.','flamboyance','flamboyant',''),
(4,'Before rubber erasers, people rubbed out pencil marks with ____.','bread','breadcrumbs;bread crumbs;toast','They used it with the crust cut off.'),
(5,'In 1386, a French town put a ____ on trial and hanged it.','pig','hog;sow;piglet;swine',''),
(6,'In 1474, a rooster in Switzerland was put on trial for ____.','laying an egg','lay+egg;laid+egg;laying+egg;egg','People were afraid a monster would hatch from it.'),
(7,'In 1926, President Coolidge was sent a live raccoon to ____.','eat for Thanksgiving','eat;cook;eat+dinner;eat+holiday;thanksgiving+;cook+dinner','He kept it as a pet and named it Rebecca.'),
(8,'Some of the ashes of the man who invented the Pringles can are buried in a ____.','Pringles can','pringle+;chip can;potato chip can',''),
(9,'In 1925, a con man sold the ____ for scrap metal.','Eiffel Tower','eiffel+',''),
(10,'Bubble wrap was first invented to be ____.','wallpaper','wall paper;wall covering',''),
(11,'Play-Doh was first made to ____.','clean wallpaper','clean+wallpaper;cleaning+wallpaper;clean+wall;wallpaper cleaner','It pulled soot off the walls.'),
(12,'Listerine was once sold as a ____ cleaner.','floor','floors',''),
(13,'Before video games, Nintendo made ____.','playing cards','cards;deck of cards;card games;trading cards','The company started in 1889.'),
(14,'Before sports cars, Lamborghini made ____.','tractors','tractor;farm equipment',''),
(15,'Gum tycoon William Wrigley started out selling ____.','soap','','He gave gum away as a free extra. People wanted the gum more.'),
(16,'Nokia started in 1865 as a ____.','wood pulp mill','paper mill;paper company;paper factory;pulp+mill;paper+mill',''),
(17,'The cotton candy machine was co-invented by a ____.','dentist','',''),
(18,'Hawaiian pizza was invented in ____.','Canada','ontario;toronto',''),
(19,'German chocolate cake is named after ____.','a man named Sam German','german+sam;german+samuel;german+named;german+man;man+german','It has nothing to do with Germany.'),
(20,'Caesar salad was invented in ____.','Mexico','tijuana','A restaurant owner named Caesar made it in Tijuana.'),
(21,'Casu marzu is an Italian cheese served with live ____.','maggots','worms;larvae;fly larvae;insect larvae;bugs',''),
(22,'One of the most expensive coffees in the world is made from beans found in ____.','animal poop','poop;droppings;dung;feces;poo;cat poop;poop+;poo+;feces+;dung+','A cat-sized animal called a civet eats them first.'),
(23,'The Popsicle was invented by accident by ____.','an 11-year-old boy','kid;boy;child;little boy;little kid;young boy;11+;eleven+','He left his drink outside on a cold night.'),
(24,'For 20 years, the honorary mayor of Talkeetna, Alaska, was a ____.','cat','kitten;kitty','His name was Stubbs.'),
(25,'In 2008, Norway gave a knighthood to a ____.','penguin','','Sir Nils Olav lives at a zoo in Scotland.'),
(26,'In World War II, the Polish army enlisted a ____ as a soldier.','bear','','His name was Wojtek, and he helped carry ammunition.'),
(27,'In 2007, a train station in Japan hired a ____ as its station master.','cat','kitten;kitty','Her name was Tama.'),
(28,'In the 1960s, the CIA tried to turn ____ into spies.','cats','cat;kittens','They put a microphone and radio inside one.'),
(29,'In World War II, the U.S. planned to drop ____ carrying tiny bombs on Japan.','bats','bat',''),
(30,'In World War II, a scientist trained ____ to steer bombs.','pigeons','birds;bird','They pecked at a picture of the target.'),
(31,'At a festival in Spain, men dressed as the devil jump over ____.','babies','baby;baby+;infants;newborns;children;kids','The babies lie on mattresses in the street.'),
(32,'Every year in Gloucestershire, England, people chase a ____ down a steep hill.','wheel of cheese','cheese+',''),
(33,'Finland hosts the world championships of ____ carrying.','wife','wives;spouse',''),
(34,'In the English sport of ferret legging, you put live ferrets in your ____.','pants','trousers;underwear;underpants;shorts;pant leg','The last person to let them out wins.'),
(35,'Wales hosts a world championship for swimming through a ____.','bog','swamp;marsh','You wear a snorkel.'),
(36,'There''s a yearly world championship in England for getting ____ to come out of the ground.','worms','worm;earthworms',''),
(37,'In one extreme sport, people climb mountains to ____.','iron clothes','iron+;ironing+','It''s called extreme ironing. They bring the board, too.'),
(38,'Until 1948, you could win an Olympic medal for ____.','painting','art;music;sculpture;architecture;literature;writing;poetry;drawing;singing;paint','Music, sculpture, writing and architecture counted, too.'),
(39,'In the 1904 Olympic marathon, the first man to finish was thrown out because he ____.','rode in a car','car+;got a ride;drove+;automobile+;took+ride',''),
(40,'In the 1904 Olympic marathon, one runner stopped to take a nap after eating ____.','rotten apples','apple+',''),
(41,'Every year, a town in Thailand puts out a huge buffet for its ____.','monkeys','monkey;macaques','About 3,000 of them live there.'),
(42,'In 1950, a town in New Mexico renamed itself after a ____.','radio game show','radio+show;game show;tv show;quiz show;television show;tv game show','It''s still called Truth or Consequences.'),
(43,'Boring, Oregon, is paired with a village in Scotland called ____.','Dull','','A place in Australia called Bland joined them later.'),
(44,'There''s a village in Norway where it gets well below zero, and it''s named ____.','Hell','',''),
(45,'In Coober Pedy, Australia, many people live ____.','underground','under ground;in caves;caves;below ground;underground+;in+cave','It gets over 100 degrees up top.'),
(46,'In Supai, Arizona, the mail is delivered by ____.','mule','mules;mule+','The village is at the bottom of the Grand Canyon.'),
(47,'The mayor of Monowi, Nebraska, is also the town''s ____.','only resident','only+person;only+citizen;only+resident;sole+resident;whole population;only+one','She once gave herself a liquor license.'),
(48,'When Einstein died, the doctor secretly kept his ____.','brain','','He stored it in jars inside a cider box.'),
(49,'Mexican general Santa Anna held a military funeral for his own ____.','leg','',''),
(50,'Astronomer Tycho Brahe wore a fake one after losing his ____ in a sword fight.','nose','',''),
(51,'Astronomer Tycho Brahe had a pet elk that died after it ____.','got drunk and fell down the stairs','drunk+;beer+;drank+;fell+stair',''),
(52,'King Charles VI of France believed he was made of ____.','glass','','He had iron sewn into his clothes so he wouldn''t break.'),
(53,'Benjamin Franklin is in the Hall of Fame for ____.','swimming','swimmer;swim;swimmers',''),
(54,'In 897, a pope was put on trial even though he was ____.','dead','deceased;a corpse;corpse;already dead','They dug him up and sat him in a chair.'),
(55,'In 1962, a school in Africa had to close because the students couldn''t stop ____.','laughing','laugh;giggling;laughter',''),
(56,'In 1518, hundreds of people in France couldn''t stop ____.','dancing','dance','It went on for weeks.'),
(57,'Before alarm clocks, a London woman woke people up by shooting ____ at their windows.','dried peas','pea+',''),
(58,'Ancient Romans whitened their teeth with ____.','urine','pee;piss;human urine;their own pee;their own urine;pee+;urine+',''),
(59,'The ashes of the man who perfected the Frisbee were made into ____.','Frisbees','frisbee+;discs;disc;disks;flying discs',''),
(60,'The inventor of Vaseline said he did this with it every day: ____.','ate a spoonful','ate+;eat+;ate it;swallowed+;eating+',''),
(61,'WD-40 got its name because it took 40 ____.','tries','attempts;attempt;try;tests;formulas',''),
(62,'Bluetooth is named after a ____.','Viking king','king+;viking+','Harald Bluetooth brought the Danish tribes together.'),
(63,'Google''s first nickname was ____.','BackRub','back rub',''),
(64,'The Canary Islands are most likely named after ____.','dogs','dog;seals;monk seals',''),
(65,'Pac-Man was first called ____.','Puck Man','puckman;puck+','They worried people would scratch the P into an F.'),
(66,'James Bond was named after a real man who studied ____.','birds','bird;bird+;ornithology',''),
(67,'The movie Psycho shocked people in 1960 by showing a ____.','toilet flushing','toilet+;toilet',''),
(68,'In 1965, an astronaut smuggled a ____ into space.','corned beef sandwich','sandwich;sandwich+;corned+beef','Congress held a hearing about it.'),
(69,'Astronauts said moon dust smells like ____.','gunpowder','gun powder;gun smoke;gunsmoke;gun+',''),
(70,'When flamingos eat, their heads are ____.','upside down','upsidedown',''),
(71,'Some lizards defend themselves by shooting ____ out of their eyes.','blood','','It can go 5 feet.'),
(72,'A turkey vulture''s main defense is to ____.','throw up','vomit;puke;barf;vomit+;throwing up;puke+;threw+up',''),
(73,'Turkey vultures cool off by ____ on their own legs.','pooping','poop+;peeing;pee;pee+;peeing+;pooping+;defecating;crapping;shitting;going to the bathroom',''),
(74,'Under its white fur, a polar bear''s skin is ____.','black','',''),
(75,'Sea cucumbers breathe through their ____.','butt','anus;butts;rear;bottom;rear end;ass;butthole;butt+',''),
(76,'A tittle is the ____.','dot over the letter i','dot;dot+i;dot over an i',''),
(77,'The word "muscle" comes from the Latin for ____.','little mouse','mouse+;mice','People thought a flexed arm looked like one.'),
(78,'The word "gym" comes from the Greek word for ____.','naked','nude;nudity;naked+',''),
(79,'The word "dandelion" comes from the French for ____.','lion''s tooth','tooth;teeth;lion+teeth;lion+tooth',''),
(80,'There''s an orchestra in Vienna that plays instruments made of ____.','vegetables','vegetable+;veggies;carrots;produce;food','The leftovers get made into soup for the crowd.'),
(81,'A boat race in Alice Springs, Australia, was once canceled because there was ____.','water in the river','water+;rain;flooding;too much rain','They run through the sand carrying the boats.'),
(82,'A New York court once ruled that a house was legally ____.','haunted','haunted+',''),
(83,'In 2010, an octopus in Germany became famous for ____.','predicting soccer games','predict+;predicting+;picking+soccer;guessing+soccer;picking+game;guessing+game;picking+winner;predicts+;soccer+','He picked by choosing which box to eat from.'),
(84,'A chicken named Mike lived for 18 months without a ____.','head','','They fed him with an eyedropper.'),
(85,'Before they were orange, most carrots were ____.','purple or yellow','purple;yellow;purple+;yellow+',''),
(86,'The first chainsaw was invented for ____.','surgery','surgeon+;doctors;operations;amputations;childbirth;cutting bone;cutting+bone;surgery+;amputation+',''),
(87,'In Switzerland, it''s against the law to own just one ____.','guinea pig','guinea pigs','They get lonely.'),
(88,'In 1984, a man came down after 439 days of living on ____.','a flagpole','flag pole;pole+;flagpole+','He was protesting the price of gas.'),
(89,'In 1859, a San Francisco man declared himself ____.','Emperor of the United States','emperor+','His name was Joshua Norton.'),
(90,'In 1973, a Michigan man held a funeral for nearly 30,000 ____.','frozen pizzas','pizza+','He''d had to recall them.'),
(91,'Most years, a giant straw goat in Sweden gets ____.','burned down','burned+;burnt+;set on fire;fire+;burn+;torched',''),
(92,'In 1970, Oregon officials got rid of a dead whale by ____.','blowing it up','blowing+up;blew+up;blow+up;dynamite+;exploding+;explosive+;explosion+',''),
(93,'In 1859, the U.S. and Britain almost went to war over a dead ____.','pig','hog;sow;piglet;swine',''),
(94,'The shortest war in history lasted about ____.','38 minutes','38','Britain against Zanzibar, in 1896.'),
(95,'In 1739, Britain went to war with Spain partly over a sea captain''s ____.','ear','','It''s called the War of Jenkins'' Ear.'),
(96,'In World War I, an American ____ named Stubby became famous as a sergeant.','dog','puppy;dog+',''),
(97,'In 1967, the Olympic runner Shizo Kanakuri finished the marathon he started ____ earlier.','54 years','54',''),
(98,'Decades ago, crowds in Washington State came to watch people wrestle ____.','octopuses','octopus+;octopi',''),
(99,'There''s a full-length novel called Gadsby that never uses ____.','the letter E','letter+e;e;an e',''),
(100,'The British Navy once told sailors to save money on cannon shells by ____.','shouting bang','bang+',''),
(101,'In 1997, a scientist used magnets to make a ____ float in the air.','frog','frogs','He later won a real Nobel Prize for something else.'),
(102,'A 2009 prize-winning study found that cows give more milk if they have ____.','names','name;name+',''),
(103,'Scientists won a prize for painting stripes on cows to keep away ____.','flies','fly;bugs;insects;fly+',''),
(104,'In 1974, a baseball game ended in a riot because of ____.','ten-cent beer','beer+',''),
(105,'In 1919, Boston was hit by a deadly flood of ____.','molasses','syrup','The wave was about 25 feet high.'),
(106,'In 1814, London was hit by a deadly flood of ____.','beer','ale',''),
(107,'A park ranger named Roy Sullivan survived being ____ seven times.','struck by lightning','lightning+',''),
(108,'In Colma, California, there are about 1,000 times more ____ than living residents.','dead people','dead+;graves;corpses;bodies;grave+','It''s full of cemeteries.'),
(109,'Centralia, Pennsylvania, has been ____ since 1962.','on fire','burning;burning+;fire+','The coal under the town is burning.'),
(110,'Nearly everyone in Whittier, Alaska, lives in ____.','the same building','building+;apartment building',''),
(111,'Wombat poop is shaped like ____.','cubes','cube+;block;square+;dice;box',''),
(112,'From 1900 to 1920, ____ was an Olympic event.','tug of war','tug+war;tugging',''),
(113,'When Samsung started in 1938, it sold ____.','dried fish and noodles','fish+;noodle+;grocery;groceries;food',''),
(114,'The Slinky was invented after an engineer knocked a ____ off a shelf.','spring','spring+;coil',''),
(115,'The Super Soaker was invented by a ____.','NASA engineer','nasa+;rocket scientist;engineer+','He was an Air Force engineer, too.'),
(116,'The microwave oven was invented after a ____ melted in a man''s pocket.','candy bar','candy+;chocolate+;chocolate bar;snickers','He''d been standing near a radar machine.'),
(117,'The man who created Wonder Woman also helped invent the ____.','lie detector','polygraph+;lie+detector',''),
(118,'In 1923, a lost dog named Bobbie walked 2,500 miles to ____.','get home','home+;his family;his house','He went from Indiana to Oregon.'),
(119,'In 1963, France sent a ____ into space.','cat','kitten;kitty','Her name was Félicette.'),
(120,'In the 1800s, a baboon in South Africa had a job at a ____.','railroad','train+;railway+;railroad+','He worked the signals. Part of his pay was beer.'),
(121,'In 1982, a man flew 16,000 feet up in a ____.','lawn chair','chair+;lounge chair','He tied 42 weather balloons to it.'),
(122,'In 1986, Cleveland let go of almost 1.5 million ____ at once.','balloons','balloon+',''),
(123,'In 1992, a ship spilled 28,800 ____ into the Pacific Ocean.','bath toys','toy+;rubber duck;rubber+duck;ducks','Ducks, beavers, turtles and frogs.'),
(124,'In 1184, dozens of German nobles died when the floor broke and they fell into ____.','a pit of poop','poop+;sewage;sewer;toilet+;cesspit;shit+;latrine;human waste;septic tank;feces+;outhouse;cesspool',''),
(125,'In 1876, chunks of ____ fell from the sky in Kentucky.','meat','meat+;beef;flesh',''),
(126,'The word "defenestration" means throwing someone ____.','out a window','window+',''),
(127,'Starting in 1698, men in Russia had to pay a tax on their ____.','beards','beard+;facial hair',''),
(128,'England once taxed windows, so people started ____.','bricking them up','brick+;bricking+;bricked+;covering+;blocking+;boarding+;covering them;removing+;filling+',''),
(129,'When Canada and Denmark fought over a tiny island, their soldiers left each other ____.','bottles of liquor','liquor+;whiskey+;whisky+;alcohol+;booze+;schnapps;bottles;drinks','They left flags, too.'),
(130,'A museum in York, England, displays a Viking''s ____.','poop','poop+;feces+;turd;shit;poo;dung;crap','It''s more than 1,000 years old.'),
(131,'Every year, thousands of people in a town in Spain throw ____ at each other.','tomatoes','tomato+',''),
(132,'Every December 23, people in Oaxaca, Mexico, hold a contest for carving ____.','radishes','radish+;vegetables','It''s called the Night of the Radishes.'),
(133,'Every August, Finland hosts the world championships of ____.','air guitar','air+guitar',''),
(134,'In 2000, Finland held the first contest for throwing ____.','cell phones','phone+;cellphones;mobile phones',''),
(135,'In Finland, there''s a sport where people jump and race on ____.','stick horses','hobby+horse;horse+stick;toy horses;toy+horse;fake+horse;fake horses;broomstick+;wooden+horse','It''s called hobby horsing.'),
(136,'A man started his own tiny country called Sealand on ____.','an old sea fort','fort+;platform+;military+platform;sea fort','It was built in World War II, off the coast of England.'),
(137,'The croissant comes from a pastry that was first made in ____.','Austria','vienna;austria+',''),
(138,'Before tomatoes, ketchup was often made from ____.','mushrooms','mushroom+',''),
(139,'Bird''s nest soup is made from real nests that are mostly bird ____.','spit','saliva;spit+;drool;saliva+',''),
(140,'A bar in Canada serves a drink with a ____ in it.','human toe','toe+','Your lips have to touch the toe.'),
(141,'Sea otters keep a favorite rock in ____.','a pouch under their arm','pouch+;armpit+;under+arm;pocket+',''),
(142,'Butterflies can taste with their ____.','feet','foot;legs;toes;feet+',''),
(143,'An octopus has three ____.','hearts','heart+','Its blood is blue, too.'),
(144,'A giraffe''s tongue is ____.','black','',''),
(145,'When a hagfish is attacked, it lets out a cloud of ____.','slime','slime+;goo;mucus;mucus+;snot',''),
(146,'The lyrebird, from Australia, can copy the sound of a ____.','chainsaw','chain saw;saw;car alarm;car+alarm;camera;baby crying;crying baby;crying+baby;dog barking;fire alarm;gun;gunshot;phone;ringtone;human;human voice;car engine;person;saw+','It can do car alarms and camera clicks, too.'),
(147,'Snow leopards can''t ____.','roar','roaring;roar+','They can purr and meow.'),
(148,'Violet Jessop survived the sinking of the Titanic, and then survived ____.','the sinking of its sister ship','sister+ship;britannic+;another+sinking;another+shipwreck;another+ship;second+sinking;sinking+ship;second+shipwreck','The Britannic went down in 1916.'),
(149,'A rich man named Timothy Dexter once faked his own ____.','death','funeral;dying;own death;death+;funeral+','He held a funeral to see who would cry.'),
(150,'A Japanese soldier kept fighting World War II until ____.','1974','1970s;the 70s;the 1970s;1973;1975','He thought the news that it was over was a trick.'),
(151,'A French performer became famous for eating ____.','metal','metal+;bike+;bicycle+;glass+;airplane;airplanes;shopping carts;tvs;tv','Bikes, shopping carts and TVs, too.'),
(152,'In 2010, officials went to visit Tokyo''s oldest man and found out he had been ____.','dead for 30 years','dead+;died+;a corpse;mummified+',''),
(153,'A man named Charles Osborne ____ for 68 years.','had the hiccups','hiccup+;hiccuped+;hiccupped+','They stopped in 1990.'),
(154,'There''s a sea creature that eats a fish''s tongue and then ____.','becomes its new tongue','become+tongue;replace+;replaces+;becomes+tongue;act+tongue;acts+tongue;be+tongue;takes its place;live+mouth;lives+mouth',''),
(155,'When a certain kind of goat gets scared, it ____.','falls over','faint+;faints+;fall+;falls+;freeze+;freezes+;stiffen+;stiffens+;passes out;pass+out;plays dead','Its muscles lock up. They''re called fainting goats.'),
(156,'In 1893, the Supreme Court ruled that a ____ is a vegetable.','tomato','tomatoe',''),
(157,'Under an old law, Americans can claim an island for the U.S. if it''s covered in ____.','bird poop','poop+;guano;guano+;droppings;bird droppings;shit;bird shit;dung;feces;manure;fertilizer','It was used to help crops grow.'),
(158,'A small island in Europe switches countries every ____.','six months','6 months;6+month;half year;six+month','Pheasant Island goes back and forth between France and Spain.'),
(159,'In 1913, Mexico had a president who lasted only ____.','45 minutes','45;less than an hour;an hour;one hour;hour',''),
(160,'Some red food coloring is made from crushed ____.','bugs','bug+;insect+;beetle+;insects','It''s called carmine.');
