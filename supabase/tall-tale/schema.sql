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
