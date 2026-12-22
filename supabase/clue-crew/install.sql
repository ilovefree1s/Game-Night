-- Clue Crew: a co-op word-guessing game for 3 to 10 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
--
-- Each turn one player guesses. Everyone else sees the secret word and writes a one-word clue.
-- Matching clues cancel each other out (the phone catches exact matches, plurals and -ing/-ed forms,
-- and the crew can cancel near-matches by hand) before the guesser sees what's left.
-- A right guess scores 1 for the guesser and 1 for every clue-giver whose clue survived.
-- The guesser's phone is never sent the word or any clue before it's time to guess.

drop schema if exists crew cascade;
create schema crew;

create table crew.words (
  id   int primary key,
  word text not null,
  pop  boolean not null default false              -- pop culture & sports (only when the host turns it on)
);

create table crew.rooms (
  id          uuid primary key default gen_random_uuid(),
  code        text unique not null,
  host_id     uuid,
  phase       text not null default 'lobby',     -- lobby | clue | check | guess | result | done
  pop         boolean not null default false,    -- include pop culture & sports words
  rounds_each int not null default 2,            -- how many times each player guesses
  turn        int not null default 0,            -- 0-based turn number
  turns       int not null default 0,            -- total turns this game
  guesser_id  uuid,
  word_id     int,
  used_words  int[] not null default '{}',
  result      jsonb,                             -- {guess, ok, passed, counted_by}
  version     bigint not null default 0,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table crew.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references crew.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  ord       int,                                 -- turn order in this game
  score     int not null default 0,
  ready     boolean not null default false,      -- checked the clues and is ready for the guesser to see them
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on crew.players (room_id);

create table crew.clues (
  id        bigint generated always as identity primary key,
  room_id   uuid not null references crew.rooms(id) on delete cascade,
  player_id uuid not null,
  k         int not null default 0,              -- 0, or 1 for the second clue in a 3-player game
  txt       text not null,
  stem      text not null,
  auto      boolean not null default false,      -- cancelled by the phone (a match, or too close to the word)
  cancelled boolean not null default false,      -- cancelled by a clue-giver
  cancel_by uuid,
  unique (room_id, player_id, k)
);

drop table if exists public.crew_pings;
create table public.crew_pings (room_id uuid primary key, version bigint not null);
alter table public.crew_pings enable row level security;
create policy "anyone can read pings" on public.crew_pings for select using (true);
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.crew_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function crew.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;
create function crew.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function crew.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update crew.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.crew_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function crew.gen_code() returns text language plpgsql as $$
declare alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ'; c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from crew.rooms where code = c);
  end loop;
  return c;
end $$;

create function crew.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from crew.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function crew.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from crew.players where room_id = rid and not has_left and crew.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update crew.rooms set host_id = nh where id = rid; end if;
end $$;

-- The "root" of a word, so Dog/Dogs/DOG and Run/Running/Runs count as the same:
-- lower case, letters and digits only, then common endings trimmed.
create function crew.stem(t text) returns text language plpgsql immutable as $$
declare s text := regexp_replace(lower(translate(coalesce(t, ''), 'áàâäãåéèêëíìîïóòôöõúùûüñç', 'aaaaaaeeeeiiiiooooouuuunc')), '[^a-z0-9]', '', 'g');
begin
  -- plurals first
  if length(s) > 4 and s like '%ies' then s := left(s, length(s) - 3) || 'i';
  elsif length(s) > 4 and (s like '%ches' or s like '%shes' or s like '%xes' or s like '%sses') then s := left(s, length(s) - 2);
  elsif length(s) > 3 and s like '%s' and s not like '%ss' then s := left(s, length(s) - 1);
  end if;
  -- then -ing / -ed
  if length(s) > 5 and s like '%ing' then s := left(s, length(s) - 3);
  elsif length(s) > 4 and s like '%ed' then s := left(s, length(s) - 2);
  end if;
  if length(s) > 3 and s ~ '([b-df-hj-np-tv-z])\1$' then s := left(s, length(s) - 1); end if;   -- running -> runn -> run
  if length(s) > 3 and s like '%e' then s := left(s, length(s) - 1); end if;                       -- dance / danced / dancing
  if length(s) > 2 and s like '%y' then s := left(s, length(s) - 1) || 'i'; end if;                -- party / parties
  if length(s) > 3 and s like '%ii' then s := left(s, length(s) - 1); end if;                      -- movie -> movi, movies -> movii
  return s;
end $$;

-- Players in this game who give clues this turn (everyone in the game but the guesser).
create function crew.givers(rid uuid) returns setof crew.players language sql stable as $$
  select p.* from crew.players p, crew.rooms r
   where r.id = rid and p.room_id = rid and p.in_game and p.id is distinct from r.guesser_id
$$;

-- How many clues each clue-giver writes: 2 with 3 players (so the guesser still gets up to 4), otherwise 1.
create function crew.per_giver(rid uuid) returns int language sql stable as $$
  select case when (select count(*) from crew.players where room_id = rid and in_game) = 3 then 2 else 1 end
$$;

-- ---------------------------------------------------------------- game flow

-- Deal the next turn: the next guesser in order and a fresh word.
create function crew.begin_turn(rid uuid) returns void language plpgsql as $$
declare rm crew.rooms; n int; wid int;
begin
  select * into rm from crew.rooms where id = rid;
  select count(*) into n from crew.players where room_id = rid and in_game;
  select id into wid from crew.words where (rm.pop or not pop) and id <> all (rm.used_words) order by random() limit 1;
  if wid is null then
    rm.used_words := '{}';
    select id into wid from crew.words where (rm.pop or not pop) order by random() limit 1;
  end if;
  if wid is null then raise exception 'No words are loaded. Run the words SQL.'; end if;
  -- Skip the turns of anyone who has left the game.
  while rm.turn + 1 < rm.turns and exists (select 1 from crew.players where room_id = rid and in_game and ord = rm.turn % n and has_left) loop
    rm.turn := rm.turn + 1;
  end loop;
  delete from crew.clues where room_id = rid;
  update crew.players set ready = false where room_id = rid;
  update crew.rooms set phase = 'clue', turn = rm.turn, word_id = wid, used_words = rm.used_words || wid, result = null,
    guesser_id = (select id from crew.players where room_id = rid and in_game and ord = rm.turn % n)
   where id = rid;
end $$;

-- Every clue is in: cancel matches (same root) and anything that is the secret word or starts the same way, then let the crew check.
create function crew.to_check(rid uuid) returns void language plpgsql as $$
declare w text;
begin
  select crew.stem(word) into w from crew.words where id = (select word_id from crew.rooms where id = rid);
  update crew.clues c set auto = true where c.room_id = rid and (
       exists (select 1 from crew.clues d where d.room_id = rid and d.id <> c.id and d.stem = c.stem)
    or c.stem = w or c.stem = ''
    or (length(w) >= 4 and left(c.stem, length(w)) = w)          -- Snowman for Snow
    or (length(c.stem) >= 4 and left(w, length(c.stem)) = c.stem)); -- Snow for Snowman (the crew can cancel anything else by hand)
  update crew.rooms set phase = 'check' where id = rid;
end $$;

create function crew.score(rid uuid) returns void language plpgsql as $$
begin
  update crew.players set score = score + 1 where id = (select guesser_id from crew.rooms where id = rid);
  update crew.players p set score = score + 1 where p.room_id = rid and p.in_game
     and exists (select 1 from crew.clues c where c.room_id = rid and c.player_id = p.id and not c.auto and not c.cancelled);
end $$;

-- Moves the turn along when the people it's waiting on have gone quiet, and keeps a host.
create function crew.tick(rid uuid) returns void language plpgsql as $$
declare rm crew.rooms; changed boolean := false; need int;
begin
  select * into rm from crew.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from crew.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform crew.pick_host(rid);
    if (select host_id from crew.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  need := crew.per_giver(rid);
  if rm.phase = 'clue' and exists (select 1 from crew.clues where room_id = rid) and not exists (
       select 1 from crew.givers(rid) g where not g.has_left and crew.connected(g.last_seen)
          and (select count(*) from crew.clues c where c.room_id = rid and c.player_id = g.id) < need) then
    perform crew.to_check(rid); changed := true;
  elsif rm.phase = 'check' and not exists (
       select 1 from crew.givers(rid) g where not g.has_left and crew.connected(g.last_seen) and not g.ready) then
    update crew.rooms set phase = 'guess' where id = rid; changed := true;
  end if;
  if changed then perform crew.bump(rid); end if;
end $$;

-- What one player may see. The guesser never gets the word, and only gets the clues that survived once it's time to guess.
create function crew.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm crew.rooms; me crew.players; w text; guesser boolean; open_all boolean;
begin
  select * into rm from crew.rooms where id = rid;
  select * into me from crew.players where id = pid;
  select word into w from crew.words where id = rm.word_id;
  guesser := me.id = rm.guesser_id;
  open_all := rm.phase in ('result', 'done') or (me.in_game and not guesser and rm.phase in ('check', 'guess'));
  return jsonb_build_object(
    'now', crew.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'pop', rm.pop, 'rounds_each', rm.rounds_each, 'turn', rm.turn, 'turns', rm.turns, 'guesser_id', rm.guesser_id,
      'per_giver', crew.per_giver(rid), 'result', rm.result,
      'word', case when rm.phase in ('result', 'done') or (me.in_game and not guesser and rm.phase in ('clue', 'check', 'guess')) then w end),
    'clues', case
      when open_all then (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'player_id', c.player_id, 'txt', c.txt, 'auto', c.auto,
                            'cancelled', c.cancelled, 'cancel_by', c.cancel_by) order by c.id), '[]'::jsonb) from crew.clues c where c.room_id = rid)
      when rm.phase = 'guess' and guesser then (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'txt', c.txt) order by random()), '[]'::jsonb)
                            from crew.clues c where c.room_id = rid and not c.auto and not c.cancelled)
      else '[]'::jsonb end,
    'clue_count', (select count(*) from crew.clues where room_id = rid),
    'mine', (select coalesce(jsonb_agg(txt order by k), '[]'::jsonb) from crew.clues where room_id = rid and player_id = pid),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game,
        'ord', p.ord, 'score', p.score, 'ready', p.ready, 'connected', crew.connected(p.last_seen),
        'clues_in', (select count(*) from crew.clues c where c.room_id = rid and c.player_id = p.id)) order by p.joined_at, p.id), '[]'::jsonb)
      from crew.players p where p.room_id = rid and (not p.has_left or p.in_game)));
end $$;

create function crew.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from crew.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from crew.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  update crew.players set last_seen = now() where id = pid;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.crew_current_lobby() returns jsonb
language sql stable security definer set search_path = crew, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from crew.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from crew.players where room_id = r.id and not has_left))
  from crew.rooms r
  where exists (select 1 from crew.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.crew_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.crew_pings where room_id in (select id from crew.rooms where updated_at < now() - interval '12 hours');
  delete from crew.rooms where updated_at < now() - interval '12 hours';
  insert into crew.rooms (code) values (crew.gen_code()) returning id into rid;
  insert into crew.players (room_id, token, nickname, slot) values (rid, p_token, crew.clean_nick(rid, p_nickname), 0) returning id into pid;
  update crew.rooms set host_id = pid where id = rid;
  perform crew.bump(rid);
  return crew.state(rid, pid);
end $$;

create or replace function public.crew_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare rm crew.rooms; pid uuid; n int; s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from crew.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from crew.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update crew.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from crew.players where room_id = rm.id and not has_left;
    if n >= 10 then raise exception 'That lobby is full (10 players).'; end if;
    select min(g) into s from generate_series(0, 11) g
     where g not in (select slot from crew.players where room_id = rm.id and (not has_left or in_game));
    insert into crew.players (room_id, token, nickname, slot) values (rm.id, p_token, crew.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform crew.bump(rm.id);
  return crew.state(rm.id, pid);
end $$;

create or replace function public.crew_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare a record;
begin
  a := crew.auth(p_code, p_token);
  perform crew.tick(a.rid);
  return crew.state(a.rid, a.pid);
end $$;

-- Host settings, between games: pop culture & sports words on or off, and how many times each player guesses (1-3).
create or replace function public.crew_settings(p_code text, p_token uuid, p_pop boolean, p_rounds int) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare a record; rm crew.rooms;
begin
  a := crew.auth(p_code, p_token);
  select * into rm from crew.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase not in ('lobby', 'done') then raise exception 'Settings can only be changed between games.'; end if;
  update crew.rooms set pop = coalesce(p_pop, rm.pop), rounds_each = greatest(1, least(3, coalesce(p_rounds, rm.rounds_each))) where id = a.rid;
  perform crew.bump(a.rid);
  return crew.state(a.rid, a.pid);
end $$;

-- New game with everyone here (3 to 10): scores reset, turn order is the order people joined.
create or replace function public.crew_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare a record; rm crew.rooms; n int;
begin
  a := crew.auth(p_code, p_token);
  select * into rm from crew.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase not in ('lobby', 'done') then return crew.state(a.rid, a.pid); end if;
  select least(count(*), 10) into n from crew.players where room_id = a.rid and not has_left and crew.connected(last_seen);
  if n < 3 then raise exception 'You need at least 3 players to start.'; end if;
  update crew.players set in_game = false, ord = null, score = 0, ready = false where room_id = a.rid;
  update crew.players p set in_game = true, ord = q.o
    from (select id, (row_number() over (order by joined_at, id) - 1)::int o from crew.players
           where room_id = a.rid and not has_left and crew.connected(last_seen) order by joined_at, id limit 10) q
   where p.id = q.id;
  update crew.rooms set turn = 0, turns = n * rm.rounds_each where id = a.rid;
  perform crew.begin_turn(a.rid);
  perform crew.bump(a.rid);
  return crew.state(a.rid, a.pid);
end $$;

-- Submit (or change) your clue(s): a JSON array with one word, or two in a 3-player game.
create or replace function public.crew_clue(p_code text, p_token uuid, p_clues jsonb) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare a record; rm crew.rooms; me crew.players; need int; t text; i int := 0;
begin
  a := crew.auth(p_code, p_token);
  select * into rm from crew.rooms where id = a.rid for update;
  select * into me from crew.players where id = a.pid;
  if rm.phase <> 'clue' then raise exception 'Clues are closed for this word.'; end if;
  if not me.in_game or me.id = rm.guesser_id then raise exception 'You''re not giving clues this turn.'; end if;
  need := crew.per_giver(a.rid);
  if jsonb_typeof(p_clues) is distinct from 'array' or jsonb_array_length(p_clues) <> need then
    raise exception 'Write % clue%.', need, case when need = 1 then '' else 's' end;
  end if;
  delete from crew.clues where room_id = a.rid and player_id = a.pid;
  for t in select btrim(x) from jsonb_array_elements_text(p_clues) x loop
    if t = '' then raise exception 'Type a clue first.'; end if;
    if t ~ '\s' then raise exception 'One word only: "%" has a space.', t; end if;
    if length(t) > 24 then raise exception 'That clue is too long.'; end if;
    insert into crew.clues (room_id, player_id, k, txt, stem) values (a.rid, a.pid, i, t, crew.stem(t));
    i := i + 1;
  end loop;
  perform crew.bump(a.rid);
  perform crew.tick(a.rid);
  return crew.state(a.rid, a.pid);
end $$;

-- While checking: cancel a clue that's too close to another one (or un-cancel it). Clues the phone cancelled stay cancelled.
create or replace function public.crew_toggle(p_code text, p_token uuid, p_clue bigint) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare a record; rm crew.rooms; me crew.players; c crew.clues;
begin
  a := crew.auth(p_code, p_token);
  select * into rm from crew.rooms where id = a.rid for update;
  select * into me from crew.players where id = a.pid;
  if rm.phase <> 'check' then raise exception 'Too late, the guesser has the clues.'; end if;
  if not me.in_game or me.id = rm.guesser_id then raise exception 'Only clue-givers can do that.'; end if;
  select * into c from crew.clues where id = p_clue and room_id = a.rid;
  if not found then raise exception 'That clue is gone.'; end if;
  if c.auto then raise exception 'The phone already cancelled that one.'; end if;
  update crew.clues set cancelled = not cancelled, cancel_by = case when cancelled then null else a.pid end where id = c.id;
  update crew.players set ready = false where room_id = a.rid and in_game;      -- everyone re-confirms after a change
  perform crew.bump(a.rid);
  return crew.state(a.rid, a.pid);
end $$;

-- Done checking. Once every clue-giver is ready, the guesser sees the clues.
create or replace function public.crew_ready(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare a record; rm crew.rooms; me crew.players;
begin
  a := crew.auth(p_code, p_token);
  select * into rm from crew.rooms where id = a.rid for update;
  select * into me from crew.players where id = a.pid;
  if rm.phase <> 'check' then return crew.state(a.rid, a.pid); end if;
  if not me.in_game or me.id = rm.guesser_id then raise exception 'Only clue-givers can do that.'; end if;
  update crew.players set ready = true where id = a.pid;
  perform crew.bump(a.rid);
  perform crew.tick(a.rid);
  return crew.state(a.rid, a.pid);
end $$;

-- The guesser's one guess (or a pass). Right: the guesser and every clue-giver whose clue survived score 1.
create or replace function public.crew_guess(p_code text, p_token uuid, p_guess text, p_pass boolean) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare a record; rm crew.rooms; w text; g text := btrim(coalesce(p_guess, '')); ok boolean;
begin
  a := crew.auth(p_code, p_token);
  select * into rm from crew.rooms where id = a.rid for update;
  if rm.phase <> 'guess' then raise exception 'It''s not time to guess yet.'; end if;
  if rm.guesser_id is distinct from a.pid then raise exception 'Only the guesser can guess.'; end if;
  select word into w from crew.words where id = rm.word_id;
  if coalesce(p_pass, false) then
    update crew.rooms set phase = 'result', result = jsonb_build_object('guess', null, 'ok', false, 'passed', true) where id = a.rid;
  else
    if g = '' then raise exception 'Type your guess first.'; end if;
    ok := crew.stem(g) = crew.stem(w) or crew.stem(replace(g, ' ', '')) = crew.stem(replace(w, ' ', ''));
    update crew.rooms set phase = 'result', result = jsonb_build_object('guess', left(g, 40), 'ok', ok, 'passed', false) where id = a.rid;
    if ok then perform crew.score(a.rid); end if;
  end if;
  perform crew.bump(a.rid);
  return crew.state(a.rid, a.pid);
end $$;

-- "Count it": a clue-giver says the guess was basically right (a typo, or just the last name).
create or replace function public.crew_count_it(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare a record; rm crew.rooms; me crew.players;
begin
  a := crew.auth(p_code, p_token);
  select * into rm from crew.rooms where id = a.rid for update;
  select * into me from crew.players where id = a.pid;
  if rm.phase <> 'result' or (rm.result ->> 'ok')::boolean or (rm.result ->> 'passed')::boolean then return crew.state(a.rid, a.pid); end if;
  if not me.in_game or me.id = rm.guesser_id then raise exception 'A clue-giver has to say it counts.'; end if;
  update crew.rooms set result = result || jsonb_build_object('ok', true, 'counted_by', a.pid) where id = a.rid;
  perform crew.score(a.rid);
  perform crew.bump(a.rid);
  return crew.state(a.rid, a.pid);
end $$;

-- Next word (anyone in the game can tap it). After the last turn, the game is over.
-- If the guesser has disappeared mid-guess, this passes for them.
create or replace function public.crew_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare a record; rm crew.rooms; me crew.players;
begin
  a := crew.auth(p_code, p_token);
  select * into rm from crew.rooms where id = a.rid for update;
  select * into me from crew.players where id = a.pid;
  if not me.in_game then raise exception 'Only players in this game can do that.'; end if;
  if rm.phase = 'guess' then
    if exists (select 1 from crew.players where id = rm.guesser_id and not has_left and crew.connected(last_seen)) then
      raise exception 'The guesser is still here.';
    end if;
  elsif rm.phase <> 'result' then return crew.state(a.rid, a.pid);
  end if;
  if rm.turn + 1 >= rm.turns then
    update crew.rooms set phase = 'done', turn = rm.turn + 1 where id = a.rid;
  else
    update crew.rooms set turn = rm.turn + 1 where id = a.rid;
    perform crew.begin_turn(a.rid);
  end if;
  perform crew.bump(a.rid);
  return crew.state(a.rid, a.pid);
end $$;

create or replace function public.crew_back_to_lobby(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare a record; rm crew.rooms;
begin
  a := crew.auth(p_code, p_token);
  select * into rm from crew.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  delete from crew.clues where room_id = a.rid;
  update crew.players set in_game = false, ord = null, ready = false where room_id = a.rid;
  update crew.rooms set phase = 'lobby', guesser_id = null, word_id = null, result = null where id = a.rid;
  perform crew.bump(a.rid);
  return crew.state(a.rid, a.pid);
end $$;

-- Leaving mid-game: the game carries on without you (your turn to guess is skipped).
create or replace function public.crew_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = crew, public, pg_temp as $$
declare a record; rm crew.rooms;
begin
  a := crew.auth(p_code, p_token);
  select * into rm from crew.rooms where id = a.rid for update;
  update crew.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform crew.pick_host(a.rid); end if;
  perform crew.bump(a.rid);
  perform crew.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema crew from anon, authenticated;
    grant select on public.crew_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname = 'public' and p.proname like 'crew\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
-- Clue Crew words: 571 everyday words, plus 150 pop culture & sports ones (only when the host turns them on).
insert into crew.words (id, word, pop) values
(0, 'Apple', false),
(1, 'Banana', false),
(2, 'Orange', false),
(3, 'Grape', false),
(4, 'Lemon', false),
(5, 'Cherry', false),
(6, 'Strawberry', false),
(7, 'Watermelon', false),
(8, 'Pineapple', false),
(9, 'Peach', false),
(10, 'Pear', false),
(11, 'Coconut', false),
(12, 'Avocado', false),
(13, 'Carrot', false),
(14, 'Potato', false),
(15, 'Tomato', false),
(16, 'Onion', false),
(17, 'Corn', false),
(18, 'Pumpkin', false),
(19, 'Broccoli', false),
(20, 'Pizza', false),
(21, 'Burger', false),
(22, 'Taco', false),
(23, 'Sandwich', false),
(24, 'Spaghetti', false),
(25, 'Pancake', false),
(26, 'Waffle', false),
(27, 'Donut', false),
(28, 'Cookie', false),
(29, 'Cake', false),
(30, 'Pie', false),
(31, 'Cupcake', false),
(32, 'Popcorn', false),
(33, 'Pretzel', false),
(34, 'Sushi', false),
(35, 'Cheese', false),
(36, 'Butter', false),
(37, 'Bread', false),
(38, 'Toast', false),
(39, 'Cereal', false),
(40, 'Bacon', false),
(41, 'Egg', false),
(42, 'Chicken', false),
(43, 'Turkey', false),
(44, 'Steak', false),
(45, 'Soup', false),
(46, 'Salad', false),
(47, 'Honey', false),
(48, 'Chocolate', false),
(49, 'Candy', false),
(50, 'Lollipop', false),
(51, 'Marshmallow', false),
(52, 'Ice cream', false),
(53, 'Milkshake', false),
(54, 'Coffee', false),
(55, 'Tea', false),
(56, 'Juice', false),
(57, 'Lemonade', false),
(58, 'Soda', false),
(59, 'Milk', false),
(60, 'Dog', false),
(61, 'Cat', false),
(62, 'Horse', false),
(63, 'Cow', false),
(64, 'Pig', false),
(65, 'Sheep', false),
(66, 'Goat', false),
(67, 'Duck', false),
(68, 'Goose', false),
(69, 'Rabbit', false),
(70, 'Mouse', false),
(71, 'Hamster', false),
(72, 'Squirrel', false),
(73, 'Deer', false),
(74, 'Bear', false),
(75, 'Wolf', false),
(76, 'Fox', false),
(77, 'Lion', false),
(78, 'Tiger', false),
(79, 'Elephant', false),
(80, 'Giraffe', false),
(81, 'Zebra', false),
(82, 'Monkey', false),
(83, 'Gorilla', false),
(84, 'Kangaroo', false),
(85, 'Koala', false),
(86, 'Panda', false),
(87, 'Penguin', false),
(88, 'Owl', false),
(89, 'Eagle', false),
(90, 'Parrot', false),
(91, 'Flamingo', false),
(92, 'Peacock', false),
(93, 'Swan', false),
(94, 'Shark', false),
(95, 'Whale', false),
(96, 'Dolphin', false),
(97, 'Octopus', false),
(98, 'Crab', false),
(99, 'Lobster', false),
(100, 'Jellyfish', false),
(101, 'Turtle', false),
(102, 'Frog', false),
(103, 'Snake', false),
(104, 'Lizard', false),
(105, 'Crocodile', false),
(106, 'Dinosaur', false),
(107, 'Dragon', false),
(108, 'Unicorn', false),
(109, 'Bee', false),
(110, 'Butterfly', false),
(111, 'Spider', false),
(112, 'Ant', false),
(113, 'Ladybug', false),
(114, 'Mosquito', false),
(115, 'Snail', false),
(116, 'Worm', false),
(117, 'Bat', false),
(118, 'Camel', false),
(119, 'Hippo', false),
(120, 'Rhino', false),
(121, 'Skunk', false),
(122, 'Raccoon', false),
(123, 'Beaver', false),
(124, 'Moose', false),
(125, 'House', false),
(126, 'Castle', false),
(127, 'Barn', false),
(128, 'Igloo', false),
(129, 'Tent', false),
(130, 'Cabin', false),
(131, 'Lighthouse', false),
(132, 'Skyscraper', false),
(133, 'Bridge', false),
(134, 'Tunnel', false),
(135, 'Tower', false),
(136, 'Pyramid', false),
(137, 'Palace', false),
(138, 'Church', false),
(139, 'School', false),
(140, 'Library', false),
(141, 'Hospital', false),
(142, 'Museum', false),
(143, 'Zoo', false),
(144, 'Farm', false),
(145, 'Airport', false),
(146, 'Station', false),
(147, 'Garage', false),
(148, 'Kitchen', false),
(149, 'Bathroom', false),
(150, 'Bedroom', false),
(151, 'Attic', false),
(152, 'Basement', false),
(153, 'Closet', false),
(154, 'Garden', false),
(155, 'Backyard', false),
(156, 'Playground', false),
(157, 'Park', false),
(158, 'Beach', false),
(159, 'Desert', false),
(160, 'Jungle', false),
(161, 'Forest', false),
(162, 'Mountain', false),
(163, 'Volcano', false),
(164, 'Island', false),
(165, 'River', false),
(166, 'Lake', false),
(167, 'Ocean', false),
(168, 'Waterfall', false),
(169, 'Cave', false),
(170, 'Canyon', false),
(171, 'Swamp', false),
(172, 'Glacier', false),
(173, 'Iceberg', false),
(174, 'Moon', false),
(175, 'Sun', false),
(176, 'Star', false),
(177, 'Planet', false),
(178, 'Comet', false),
(179, 'Rocket', false),
(180, 'Astronaut', false),
(181, 'Alien', false),
(182, 'Galaxy', false),
(183, 'Rainbow', false),
(184, 'Cloud', false),
(185, 'Thunder', false),
(186, 'Lightning', false),
(187, 'Tornado', false),
(188, 'Hurricane', false),
(189, 'Snow', false),
(190, 'Rain', false),
(191, 'Fog', false),
(192, 'Wind', false),
(193, 'Sunrise', false),
(194, 'Sunset', false),
(195, 'Winter', false),
(196, 'Summer', false),
(197, 'Spring', false),
(198, 'Autumn', false),
(199, 'Car', false),
(200, 'Bus', false),
(201, 'Truck', false),
(202, 'Train', false),
(203, 'Plane', false),
(204, 'Helicopter', false),
(205, 'Boat', false),
(206, 'Ship', false),
(207, 'Submarine', false),
(208, 'Bicycle', false),
(209, 'Motorcycle', false),
(210, 'Scooter', false),
(211, 'Skateboard', false),
(212, 'Tractor', false),
(213, 'Ambulance', false),
(214, 'Taxi', false),
(215, 'Limo', false),
(216, 'Canoe', false),
(217, 'Sailboat', false),
(218, 'Balloon', false),
(219, 'Kite', false),
(220, 'Parachute', false),
(221, 'Rollercoaster', false),
(222, 'Ferris wheel', false),
(223, 'Carousel', false),
(224, 'Trampoline', false),
(225, 'Swing', false),
(226, 'Slide', false),
(227, 'Sandbox', false),
(228, 'Chair', false),
(229, 'Table', false),
(230, 'Couch', false),
(231, 'Bed', false),
(232, 'Pillow', false),
(233, 'Blanket', false),
(234, 'Lamp', false),
(235, 'Mirror', false),
(236, 'Clock', false),
(237, 'Window', false),
(238, 'Door', false),
(239, 'Stairs', false),
(240, 'Elevator', false),
(241, 'Fireplace', false),
(242, 'Candle', false),
(243, 'Umbrella', false),
(244, 'Suitcase', false),
(245, 'Backpack', false),
(246, 'Wallet', false),
(247, 'Purse', false),
(248, 'Key', false),
(249, 'Lock', false),
(250, 'Phone', false),
(251, 'Computer', false),
(252, 'Keyboard', false),
(253, 'Television', false),
(254, 'Radio', false),
(255, 'Camera', false),
(256, 'Headphones', false),
(257, 'Microphone', false),
(258, 'Guitar', false),
(259, 'Piano', false),
(260, 'Drum', false),
(261, 'Violin', false),
(262, 'Trumpet', false),
(263, 'Saxophone', false),
(264, 'Harmonica', false),
(265, 'Book', false),
(266, 'Newspaper', false),
(267, 'Magazine', false),
(268, 'Letter', false),
(269, 'Envelope', false),
(270, 'Stamp', false),
(271, 'Pencil', false),
(272, 'Pen', false),
(273, 'Crayon', false),
(274, 'Paint', false),
(275, 'Brush', false),
(276, 'Scissors', false),
(277, 'Glue', false),
(278, 'Tape', false),
(279, 'Ruler', false),
(280, 'Eraser', false),
(281, 'Notebook', false),
(282, 'Calendar', false),
(283, 'Map', false),
(284, 'Globe', false),
(285, 'Hammer', false),
(286, 'Saw', false),
(287, 'Drill', false),
(288, 'Ladder', false),
(289, 'Shovel', false),
(290, 'Rake', false),
(291, 'Bucket', false),
(292, 'Hose', false),
(293, 'Wrench', false),
(294, 'Screwdriver', false),
(295, 'Nail', false),
(296, 'Rope', false),
(297, 'Chain', false),
(298, 'Magnet', false),
(299, 'Battery', false),
(300, 'Lightbulb', false),
(301, 'Flashlight', false),
(302, 'Toolbox', false),
(303, 'Shirt', false),
(304, 'Pants', false),
(305, 'Dress', false),
(306, 'Skirt', false),
(307, 'Jacket', false),
(308, 'Coat', false),
(309, 'Sweater', false),
(310, 'Hoodie', false),
(311, 'Pajamas', false),
(312, 'Sock', false),
(313, 'Shoe', false),
(314, 'Boot', false),
(315, 'Sandal', false),
(316, 'Slipper', false),
(317, 'Hat', false),
(318, 'Cap', false),
(319, 'Helmet', false),
(320, 'Crown', false),
(321, 'Glasses', false),
(322, 'Sunglasses', false),
(323, 'Scarf', false),
(324, 'Glove', false),
(325, 'Mitten', false),
(326, 'Belt', false),
(327, 'Tie', false),
(328, 'Necklace', false),
(329, 'Ring', false),
(330, 'Bracelet', false),
(331, 'Earring', false),
(332, 'Watch', false),
(333, 'Zipper', false),
(334, 'Button', false),
(335, 'Pocket', false),
(336, 'Toothbrush', false),
(337, 'Toothpaste', false),
(338, 'Soap', false),
(339, 'Shampoo', false),
(340, 'Towel', false),
(341, 'Bathtub', false),
(342, 'Shower', false),
(343, 'Sink', false),
(344, 'Toilet', false),
(345, 'Comb', false),
(346, 'Hairdryer', false),
(347, 'Razor', false),
(348, 'Perfume', false),
(349, 'Fork', false),
(350, 'Spoon', false),
(351, 'Knife', false),
(352, 'Plate', false),
(353, 'Bowl', false),
(354, 'Cup', false),
(355, 'Mug', false),
(356, 'Glass', false),
(357, 'Bottle', false),
(358, 'Jar', false),
(359, 'Pan', false),
(360, 'Pot', false),
(361, 'Oven', false),
(362, 'Microwave', false),
(363, 'Fridge', false),
(364, 'Freezer', false),
(365, 'Toaster', false),
(366, 'Blender', false),
(367, 'Kettle', false),
(368, 'Napkin', false),
(369, 'Football', false),
(370, 'Basketball', false),
(371, 'Baseball', false),
(372, 'Soccer', false),
(373, 'Tennis', false),
(374, 'Golf', false),
(375, 'Hockey', false),
(376, 'Bowling', false),
(377, 'Boxing', false),
(378, 'Wrestling', false),
(379, 'Swimming', false),
(380, 'Surfing', false),
(381, 'Skiing', false),
(382, 'Snowboarding', false),
(383, 'Skating', false),
(384, 'Fishing', false),
(385, 'Hunting', false),
(386, 'Camping', false),
(387, 'Hiking', false),
(388, 'Climbing', false),
(389, 'Running', false),
(390, 'Jumping', false),
(391, 'Dancing', false),
(392, 'Singing', false),
(393, 'Painting', false),
(394, 'Cooking', false),
(395, 'Baking', false),
(396, 'Reading', false),
(397, 'Sleeping', false),
(398, 'Dreaming', false),
(399, 'Laughing', false),
(400, 'Crying', false),
(401, 'Sneeze', false),
(402, 'Hiccup', false),
(403, 'Yawn', false),
(404, 'Whistle', false),
(405, 'Clap', false),
(406, 'Hug', false),
(407, 'Kiss', false),
(408, 'Wink', false),
(409, 'Smile', false),
(410, 'Tickle', false),
(411, 'Doctor', false),
(412, 'Nurse', false),
(413, 'Dentist', false),
(414, 'Teacher', false),
(415, 'Farmer', false),
(416, 'Chef', false),
(417, 'Pilot', false),
(418, 'Firefighter', false),
(419, 'Police', false),
(420, 'Soldier', false),
(421, 'King', false),
(422, 'Queen', false),
(423, 'Prince', false),
(424, 'Princess', false),
(425, 'Knight', false),
(426, 'Wizard', false),
(427, 'Witch', false),
(428, 'Pirate', false),
(429, 'Ninja', false),
(430, 'Cowboy', false),
(431, 'Clown', false),
(432, 'Magician', false),
(433, 'Detective', false),
(434, 'Spy', false),
(435, 'Robot', false),
(436, 'Ghost', false),
(437, 'Vampire', false),
(438, 'Zombie', false),
(439, 'Mummy', false),
(440, 'Mermaid', false),
(441, 'Superhero', false),
(442, 'Monster', false),
(443, 'Giant', false),
(444, 'Elf', false),
(445, 'Fairy', false),
(446, 'Angel', false),
(447, 'Birthday', false),
(448, 'Wedding', false),
(449, 'Party', false),
(450, 'Holiday', false),
(451, 'Vacation', false),
(452, 'Picnic', false),
(453, 'Parade', false),
(454, 'Circus', false),
(455, 'Concert', false),
(456, 'Movie', false),
(457, 'Theater', false),
(458, 'Carnival', false),
(459, 'Fair', false),
(460, 'Christmas', false),
(461, 'Halloween', false),
(462, 'Thanksgiving', false),
(463, 'Easter', false),
(464, 'Valentine', false),
(465, 'Fireworks', false),
(466, 'Present', false),
(467, 'Gift', false),
(468, 'Wrapping', false),
(469, 'Card', false),
(470, 'Snowman', false),
(471, 'Reindeer', false),
(472, 'Sleigh', false),
(473, 'Stocking', false),
(474, 'Money', false),
(475, 'Coin', false),
(476, 'Dollar', false),
(477, 'Bank', false),
(478, 'Treasure', false),
(479, 'Diamond', false),
(480, 'Gold', false),
(481, 'Silver', false),
(482, 'Pearl', false),
(483, 'Ruby', false),
(484, 'Heart', false),
(485, 'Brain', false),
(486, 'Bone', false),
(487, 'Skeleton', false),
(488, 'Tooth', false),
(489, 'Hair', false),
(490, 'Beard', false),
(491, 'Mustache', false),
(492, 'Eyebrow', false),
(493, 'Nose', false),
(494, 'Ear', false),
(495, 'Mouth', false),
(496, 'Tongue', false),
(497, 'Hand', false),
(498, 'Finger', false),
(499, 'Thumb', false),
(500, 'Elbow', false),
(501, 'Knee', false),
(502, 'Foot', false),
(503, 'Toe', false),
(504, 'Baby', false),
(505, 'Grandma', false),
(506, 'Grandpa', false),
(507, 'Family', false),
(508, 'Friend', false),
(509, 'Neighbor', false),
(510, 'Boss', false),
(511, 'Twin', false),
(512, 'Fire', false),
(513, 'Ice', false),
(514, 'Water', false),
(515, 'Smoke', false),
(516, 'Steam', false),
(517, 'Sand', false),
(518, 'Mud', false),
(519, 'Rock', false),
(520, 'Dirt', false),
(521, 'Grass', false),
(522, 'Leaf', false),
(523, 'Tree', false),
(524, 'Flower', false),
(525, 'Rose', false),
(526, 'Sunflower', false),
(527, 'Cactus', false),
(528, 'Mushroom', false),
(529, 'Seed', false),
(530, 'Acorn', false),
(531, 'Pinecone', false),
(532, 'Music', false),
(533, 'Song', false),
(534, 'Dance', false),
(535, 'Joke', false),
(536, 'Riddle', false),
(537, 'Puzzle', false),
(538, 'Game', false),
(539, 'Toy', false),
(540, 'Doll', false),
(541, 'Teddy', false),
(542, 'Lego', false),
(543, 'Marble', false),
(544, 'Yoyo', false),
(545, 'Dice', false),
(546, 'Cards', false),
(547, 'Chess', false),
(548, 'Checkers', false),
(549, 'Mailbox', false),
(550, 'Fence', false),
(551, 'Chimney', false),
(552, 'Roof', false),
(553, 'Porch', false),
(554, 'Driveway', false),
(555, 'Sidewalk', false),
(556, 'Street', false),
(557, 'Highway', false),
(558, 'Traffic', false),
(559, 'Stoplight', false),
(560, 'Vacuum', false),
(561, 'Laundry', false),
(562, 'Dishwasher', false),
(563, 'Broom', false),
(564, 'Mop', false),
(565, 'Trash', false),
(566, 'Recycling', false),
(567, 'Sleepover', false),
(568, 'Homework', false),
(569, 'Recess', false),
(570, 'Lunchbox', false),
(571, 'Star Wars', true),
(572, 'Harry Potter', true),
(573, 'Mickey Mouse', true),
(574, 'Batman', true),
(575, 'Superman', true),
(576, 'Spider-Man', true),
(577, 'Iron Man', true),
(578, 'Hulk', true),
(579, 'Wonder Woman', true),
(580, 'Captain America', true),
(581, 'Shrek', true),
(582, 'Toy Story', true),
(583, 'Frozen', true),
(584, 'The Lion King', true),
(585, 'Finding Nemo', true),
(586, 'Jurassic Park', true),
(587, 'Titanic', true),
(588, 'Rocky', true),
(589, 'Ghostbusters', true),
(590, 'Back to the Future', true),
(591, 'The Wizard of Oz', true),
(592, 'Star Trek', true),
(593, 'James Bond', true),
(594, 'Indiana Jones', true),
(595, 'Pirates of the Caribbean', true),
(596, 'The Simpsons', true),
(597, 'SpongeBob', true),
(598, 'Scooby-Doo', true),
(599, 'Sesame Street', true),
(600, 'Barbie', true),
(601, 'Mario', true),
(602, 'Pac-Man', true),
(603, 'Tetris', true),
(604, 'Pokemon', true),
(605, 'Minecraft', true),
(606, 'Fortnite', true),
(607, 'Sonic', true),
(608, 'Zelda', true),
(609, 'Monopoly', true),
(610, 'Scrabble', true),
(611, 'Elvis', true),
(612, 'The Beatles', true),
(613, 'Michael Jackson', true),
(614, 'Taylor Swift', true),
(615, 'Beyonce', true),
(616, 'Madonna', true),
(617, 'Dolly Parton', true),
(618, 'Johnny Cash', true),
(619, 'Elton John', true),
(620, 'Queen', true),
(621, 'Disney World', true),
(622, 'Hollywood', true),
(623, 'Las Vegas', true),
(624, 'New York', true),
(625, 'Paris', true),
(626, 'London', true),
(627, 'Hawaii', true),
(628, 'Alaska', true),
(629, 'Texas', true),
(630, 'Florida', true),
(631, 'Eiffel Tower', true),
(632, 'Statue of Liberty', true),
(633, 'Grand Canyon', true),
(634, 'Mount Rushmore', true),
(635, 'Niagara Falls', true),
(636, 'Great Wall', true),
(637, 'White House', true),
(638, 'Times Square', true),
(639, 'Golden Gate Bridge', true),
(640, 'Stonehenge', true),
(641, 'McDonalds', true),
(642, 'Starbucks', true),
(643, 'Coca-Cola', true),
(644, 'Pepsi', true),
(645, 'Netflix', true),
(646, 'YouTube', true),
(647, 'Google', true),
(648, 'Amazon', true),
(649, 'iPhone', true),
(650, 'Lego', true),
(651, 'Super Bowl', true),
(652, 'World Series', true),
(653, 'Olympics', true),
(654, 'World Cup', true),
(655, 'March Madness', true),
(656, 'Kentucky Derby', true),
(657, 'Daytona 500', true),
(658, 'Wimbledon', true),
(659, 'Stanley Cup', true),
(660, 'Masters', true),
(661, 'Michael Jordan', true),
(662, 'LeBron James', true),
(663, 'Kobe Bryant', true),
(664, 'Shaquille O''Neal', true),
(665, 'Tom Brady', true),
(666, 'Peyton Manning', true),
(667, 'Babe Ruth', true),
(668, 'Muhammad Ali', true),
(669, 'Tiger Woods', true),
(670, 'Serena Williams', true),
(671, 'Wayne Gretzky', true),
(672, 'Usain Bolt', true),
(673, 'Michael Phelps', true),
(674, 'Pele', true),
(675, 'Messi', true),
(676, 'Dale Earnhardt', true),
(677, 'Jerry Rice', true),
(678, 'Derek Jeter', true),
(679, 'Simone Biles', true),
(680, 'Tony Hawk', true),
(681, 'Dallas Cowboys', true),
(682, 'New York Yankees', true),
(683, 'Boston Red Sox', true),
(684, 'Chicago Bulls', true),
(685, 'Los Angeles Lakers', true),
(686, 'Green Bay Packers', true),
(687, 'Golden State Warriors', true),
(688, 'Pittsburgh Steelers', true),
(689, 'Harlem Globetrotters', true),
(690, 'Monday Night Football', true),
(691, 'Santa Claus', true),
(692, 'Easter Bunny', true),
(693, 'Tooth Fairy', true),
(694, 'Abraham Lincoln', true),
(695, 'George Washington', true),
(696, 'Albert Einstein', true),
(697, 'Thomas Edison', true),
(698, 'Neil Armstrong', true),
(699, 'Martin Luther King', true),
(700, 'Cleopatra', true),
(701, 'Sherlock Holmes', true),
(702, 'Dracula', true),
(703, 'Frankenstein', true),
(704, 'Robin Hood', true),
(705, 'King Arthur', true),
(706, 'Peter Pan', true),
(707, 'Cinderella', true),
(708, 'Snow White', true),
(709, 'Tarzan', true),
(710, 'Godzilla', true),
(711, 'Kermit the Frog', true),
(712, 'Big Bird', true),
(713, 'Winnie the Pooh', true),
(714, 'Garfield', true),
(715, 'Snoopy', true),
(716, 'Bugs Bunny', true),
(717, 'Darth Vader', true),
(718, 'Yoda', true),
(719, 'Gandalf', true),
(720, 'E.T.', true)
on conflict (id) do update set word = excluded.word, pop = excluded.pop;
