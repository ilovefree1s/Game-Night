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
  cat  text,                                       -- the category the guesser is shown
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
  elsif rm.phase = 'check' and (
       select count(*) = 0 or count(*) filter (where g.ready) * 2 > count(*)       -- more than half is enough
         from crew.givers(rid) g where not g.has_left and crew.connected(g.last_seen)) then
    update crew.rooms set phase = 'guess' where id = rid; changed := true;
  end if;
  if changed then perform crew.bump(rid); end if;
end $$;

-- What one player may see. The guesser never gets the word, and only gets the clues that survived once it's time to guess.
create function crew.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm crew.rooms; me crew.players; w text; ct text; guesser boolean; open_all boolean;
begin
  select * into rm from crew.rooms where id = rid;
  select * into me from crew.players where id = pid;
  select word, cat into w, ct from crew.words where id = rm.word_id;
  guesser := me.id = rm.guesser_id;
  open_all := rm.phase in ('result', 'done') or (me.in_game and not guesser and rm.phase in ('check', 'guess'));
  return jsonb_build_object(
    'now', crew.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'pop', rm.pop, 'rounds_each', rm.rounds_each, 'turn', rm.turn, 'turns', rm.turns, 'guesser_id', rm.guesser_id,
      'per_giver', crew.per_giver(rid), 'result', rm.result,
      'word', case when rm.phase in ('result', 'done') or (me.in_game and not guesser and rm.phase in ('clue', 'check', 'guess')) then w end,
      'cat', case when rm.phase in ('guess', 'result', 'done') or (me.in_game and not guesser and rm.phase in ('clue', 'check')) then ct end),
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
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from crew.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from crew.rooms where id = rid for update skip locked;
  if found then update crew.players set last_seen = now() where players.id = pid; end if;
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

-- Done checking. Once more than half of the clue-givers are ready, the guesser sees the clues.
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
-- A small slip still counts: one wrong, missing, extra or swapped letter from 6 letters up, two from 10 up. Never if it's another real word in the game.
create or replace function crew.typo(g text, w text) returns boolean language plpgsql stable as $$
declare a text := regexp_replace(lower(g), '[^a-z0-9]', '', 'g'); b text := regexp_replace(lower(w), '[^a-z0-9]', '', 'g'); la int := length(a); lb int := length(b); mx int; d int[]; i int; j int; c int; v int;
begin
  mx := case when lb >= 10 then 2 when lb >= 6 then 1 else 0 end;
  if mx = 0 or abs(la - lb) > mx or left(a, 1) <> left(b, 1) or b ~ '[0-9]' then return false; end if;
  if exists (select 1 from crew.words x where regexp_replace(lower(x.word), '[^a-z0-9]', '', 'g') = a) then return false; end if;
  d := array_fill(0, array[la + 1, lb + 1]);
  for i in 0..la loop d[i + 1][1] := i; end loop;
  for j in 0..lb loop d[1][j + 1] := j; end loop;
  for i in 1..la loop
    for j in 1..lb loop
      c := case when substr(a, i, 1) = substr(b, j, 1) then 0 else 1 end;
      v := least(d[i][j + 1] + 1, d[i + 1][j] + 1, d[i][j] + c);
      if i > 1 and j > 1 and substr(a, i, 1) = substr(b, j - 1, 1) and substr(a, i - 1, 1) = substr(b, j, 1) then v := least(v, d[i - 1][j - 1] + 1); end if;
      d[i + 1][j + 1] := v;
    end loop;
  end loop;
  return d[la + 1][lb + 1] <= mx;
end $$;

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
    ok := crew.stem(g) = crew.stem(w) or crew.stem(replace(g, ' ', '')) = crew.stem(replace(w, ' ', '')) or crew.typo(g, w);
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
