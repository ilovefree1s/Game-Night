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
  queue       uuid[] not null default '{}',      -- who guesses on each turn, in order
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
  skipped   boolean not null default false,      -- the host skipped them while they were away (supabase/zz-no-skip)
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
-- Anyone who walked in during the game is in from here on. They start with the lowest score at the table and
-- get as many turns to guess as the player with the most turns left, one at the end of each time around.
create or replace function crew.begin_turn(rid uuid) returns void language plpgsql as $$
declare rm crew.rooms; n int; wid int; late record; low int; k int; done uuid[]; rest uuid[];
begin
  select * into rm from crew.rooms where id = rid;
  if rm.turn = 0 or cardinality(rm.queue) = 0 then
    select count(*) into n from crew.players where room_id = rid and in_game;
    select array_agg(p.id order by t) into rm.queue from generate_series(0, rm.turns - 1) t join crew.players p on p.room_id = rid and p.in_game and p.ord = t % n;
  end if;
  if rm.turn > 0 then
    done := rm.queue[1:rm.turn]; rest := rm.queue[rm.turn + 1:];
    for late in select id from crew.players where room_id = rid and not in_game and not has_left and not skipped and last_seen > now() - interval '10 minutes' order by joined_at, id loop
      select coalesce(min(score), 0) into low from crew.players where room_id = rid and in_game and not has_left;
      select coalesce(max(c), 1) into k from (select count(*) c from unnest(rest) x join crew.players p on p.id = x and not p.has_left group by x) q;
      update crew.players set in_game = true, score = low, ready = false,
        ord = (select coalesce(max(ord), -1) + 1 from crew.players where room_id = rid and in_game) where id = late.id;
      select array_agg(x order by pass, o) into rest from (
        select x, o, row_number() over (partition by x order by o) pass from unnest(rest) with ordinality u(x, o)
        union all select late.id, 100000, g from generate_series(1, k) g) q;
    end loop;
    rm.queue := done || rest; rm.turns := cardinality(rm.queue);
  end if;
  select id into wid from crew.words where (rm.pop or not pop) and id <> all (rm.used_words) order by random() limit 1;
  if wid is null then
    rm.used_words := '{}';
    select id into wid from crew.words where (rm.pop or not pop) order by random() limit 1;
  end if;
  if wid is null then raise exception 'No words are loaded. Run the words SQL.'; end if;
  -- Skip the turns of anyone who has left the game. If nobody's left to guess, that's the game.
  while rm.turn < rm.turns and exists (select 1 from crew.players where id = rm.queue[rm.turn + 1] and has_left) loop
    rm.turn := rm.turn + 1;
  end loop;
  if rm.turn >= rm.turns then update crew.rooms set phase = 'done', turn = rm.turns, turns = rm.turns where id = rid; return; end if;
  delete from crew.clues where room_id = rid;
  update crew.players set ready = false where room_id = rid;
  update crew.rooms set phase = 'clue', turn = rm.turn, turns = rm.turns, queue = rm.queue, word_id = wid, used_words = rm.used_words || wid, result = null,
    guesser_id = rm.queue[rm.turn + 1]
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
-- Clue Crew words: 571 everyday words, plus 150 pop culture & sports ones (only when the host turns them on).
insert into crew.words (id, word, pop, cat) values
(0, 'Apple', false, 'Fruit or veggie'),
(1, 'Banana', false, 'Fruit or veggie'),
(2, 'Orange', false, 'Fruit or veggie'),
(3, 'Grape', false, 'Fruit or veggie'),
(4, 'Lemon', false, 'Fruit or veggie'),
(5, 'Cherry', false, 'Fruit or veggie'),
(6, 'Strawberry', false, 'Fruit or veggie'),
(7, 'Watermelon', false, 'Fruit or veggie'),
(8, 'Pineapple', false, 'Fruit or veggie'),
(9, 'Peach', false, 'Fruit or veggie'),
(10, 'Pear', false, 'Fruit or veggie'),
(11, 'Coconut', false, 'Fruit or veggie'),
(12, 'Avocado', false, 'Fruit or veggie'),
(13, 'Carrot', false, 'Fruit or veggie'),
(14, 'Potato', false, 'Fruit or veggie'),
(15, 'Tomato', false, 'Fruit or veggie'),
(16, 'Onion', false, 'Fruit or veggie'),
(17, 'Corn', false, 'Fruit or veggie'),
(18, 'Pumpkin', false, 'Fruit or veggie'),
(19, 'Broccoli', false, 'Fruit or veggie'),
(20, 'Pizza', false, 'Food'),
(21, 'Burger', false, 'Food'),
(22, 'Taco', false, 'Food'),
(23, 'Sandwich', false, 'Food'),
(24, 'Spaghetti', false, 'Food'),
(25, 'Pancake', false, 'Food'),
(26, 'Waffle', false, 'Food'),
(27, 'Donut', false, 'Food'),
(28, 'Cookie', false, 'Food'),
(29, 'Cake', false, 'Food'),
(30, 'Pie', false, 'Food'),
(31, 'Cupcake', false, 'Food'),
(32, 'Popcorn', false, 'Food'),
(33, 'Pretzel', false, 'Food'),
(34, 'Sushi', false, 'Food'),
(35, 'Cheese', false, 'Food'),
(36, 'Butter', false, 'Food'),
(37, 'Bread', false, 'Food'),
(38, 'Toast', false, 'Food'),
(39, 'Cereal', false, 'Food'),
(40, 'Bacon', false, 'Food'),
(41, 'Egg', false, 'Food'),
(42, 'Chicken', false, 'Food'),
(43, 'Turkey', false, 'Food'),
(44, 'Steak', false, 'Food'),
(45, 'Soup', false, 'Food'),
(46, 'Salad', false, 'Food'),
(47, 'Honey', false, 'Food'),
(48, 'Chocolate', false, 'Food'),
(49, 'Candy', false, 'Food'),
(50, 'Lollipop', false, 'Food'),
(51, 'Marshmallow', false, 'Food'),
(52, 'Ice cream', false, 'Food'),
(53, 'Milkshake', false, 'Drink'),
(54, 'Coffee', false, 'Drink'),
(55, 'Tea', false, 'Drink'),
(56, 'Juice', false, 'Drink'),
(57, 'Lemonade', false, 'Drink'),
(58, 'Soda', false, 'Drink'),
(59, 'Milk', false, 'Drink'),
(60, 'Dog', false, 'Animal'),
(61, 'Cat', false, 'Animal'),
(62, 'Horse', false, 'Animal'),
(63, 'Cow', false, 'Animal'),
(64, 'Pig', false, 'Animal'),
(65, 'Sheep', false, 'Animal'),
(66, 'Goat', false, 'Animal'),
(67, 'Duck', false, 'Animal'),
(68, 'Goose', false, 'Animal'),
(69, 'Rabbit', false, 'Animal'),
(70, 'Mouse', false, 'Animal'),
(71, 'Hamster', false, 'Animal'),
(72, 'Squirrel', false, 'Animal'),
(73, 'Deer', false, 'Animal'),
(74, 'Bear', false, 'Animal'),
(75, 'Wolf', false, 'Animal'),
(76, 'Fox', false, 'Animal'),
(77, 'Lion', false, 'Animal'),
(78, 'Tiger', false, 'Animal'),
(79, 'Elephant', false, 'Animal'),
(80, 'Giraffe', false, 'Animal'),
(81, 'Zebra', false, 'Animal'),
(82, 'Monkey', false, 'Animal'),
(83, 'Gorilla', false, 'Animal'),
(84, 'Kangaroo', false, 'Animal'),
(85, 'Koala', false, 'Animal'),
(86, 'Panda', false, 'Animal'),
(87, 'Penguin', false, 'Animal'),
(88, 'Owl', false, 'Animal'),
(89, 'Eagle', false, 'Animal'),
(90, 'Parrot', false, 'Animal'),
(91, 'Flamingo', false, 'Animal'),
(92, 'Peacock', false, 'Animal'),
(93, 'Swan', false, 'Animal'),
(94, 'Shark', false, 'Animal'),
(95, 'Whale', false, 'Animal'),
(96, 'Dolphin', false, 'Animal'),
(97, 'Octopus', false, 'Animal'),
(98, 'Crab', false, 'Animal'),
(99, 'Lobster', false, 'Animal'),
(100, 'Jellyfish', false, 'Animal'),
(101, 'Turtle', false, 'Animal'),
(102, 'Frog', false, 'Animal'),
(103, 'Snake', false, 'Animal'),
(104, 'Lizard', false, 'Animal'),
(105, 'Crocodile', false, 'Animal'),
(106, 'Dinosaur', false, 'Animal'),
(107, 'Dragon', false, 'Make-believe'),
(108, 'Unicorn', false, 'Make-believe'),
(109, 'Bee', false, 'Animal'),
(110, 'Butterfly', false, 'Animal'),
(111, 'Spider', false, 'Animal'),
(112, 'Ant', false, 'Animal'),
(113, 'Ladybug', false, 'Animal'),
(114, 'Mosquito', false, 'Animal'),
(115, 'Snail', false, 'Animal'),
(116, 'Worm', false, 'Animal'),
(117, 'Bat', false, 'Animal'),
(118, 'Camel', false, 'Animal'),
(119, 'Hippo', false, 'Animal'),
(120, 'Rhino', false, 'Animal'),
(121, 'Skunk', false, 'Animal'),
(122, 'Raccoon', false, 'Animal'),
(123, 'Beaver', false, 'Animal'),
(124, 'Moose', false, 'Animal'),
(125, 'House', false, 'Building or place'),
(126, 'Castle', false, 'Building or place'),
(127, 'Barn', false, 'Building or place'),
(128, 'Igloo', false, 'Building or place'),
(129, 'Tent', false, 'Building or place'),
(130, 'Cabin', false, 'Building or place'),
(131, 'Lighthouse', false, 'Building or place'),
(132, 'Skyscraper', false, 'Building or place'),
(133, 'Bridge', false, 'Building or place'),
(134, 'Tunnel', false, 'Building or place'),
(135, 'Tower', false, 'Building or place'),
(136, 'Pyramid', false, 'Building or place'),
(137, 'Palace', false, 'Building or place'),
(138, 'Church', false, 'Building or place'),
(139, 'School', false, 'Building or place'),
(140, 'Library', false, 'Building or place'),
(141, 'Hospital', false, 'Building or place'),
(142, 'Museum', false, 'Building or place'),
(143, 'Zoo', false, 'Building or place'),
(144, 'Farm', false, 'Building or place'),
(145, 'Airport', false, 'Building or place'),
(146, 'Station', false, 'Building or place'),
(147, 'Garage', false, 'Building or place'),
(148, 'Kitchen', false, 'Building or place'),
(149, 'Bathroom', false, 'Building or place'),
(150, 'Bedroom', false, 'Building or place'),
(151, 'Attic', false, 'Building or place'),
(152, 'Basement', false, 'Building or place'),
(153, 'Closet', false, 'Building or place'),
(154, 'Garden', false, 'Building or place'),
(155, 'Backyard', false, 'Building or place'),
(156, 'Playground', false, 'Building or place'),
(157, 'Park', false, 'Building or place'),
(158, 'Beach', false, 'Nature'),
(159, 'Desert', false, 'Nature'),
(160, 'Jungle', false, 'Nature'),
(161, 'Forest', false, 'Nature'),
(162, 'Mountain', false, 'Nature'),
(163, 'Volcano', false, 'Nature'),
(164, 'Island', false, 'Nature'),
(165, 'River', false, 'Nature'),
(166, 'Lake', false, 'Nature'),
(167, 'Ocean', false, 'Nature'),
(168, 'Waterfall', false, 'Nature'),
(169, 'Cave', false, 'Nature'),
(170, 'Canyon', false, 'Nature'),
(171, 'Swamp', false, 'Nature'),
(172, 'Glacier', false, 'Nature'),
(173, 'Iceberg', false, 'Nature'),
(174, 'Moon', false, 'Outer space'),
(175, 'Sun', false, 'Outer space'),
(176, 'Star', false, 'Outer space'),
(177, 'Planet', false, 'Outer space'),
(178, 'Comet', false, 'Outer space'),
(179, 'Rocket', false, 'Outer space'),
(180, 'Astronaut', false, 'Outer space'),
(181, 'Alien', false, 'Outer space'),
(182, 'Galaxy', false, 'Outer space'),
(183, 'Rainbow', false, 'Weather or season'),
(184, 'Cloud', false, 'Weather or season'),
(185, 'Thunder', false, 'Weather or season'),
(186, 'Lightning', false, 'Weather or season'),
(187, 'Tornado', false, 'Weather or season'),
(188, 'Hurricane', false, 'Weather or season'),
(189, 'Snow', false, 'Weather or season'),
(190, 'Rain', false, 'Weather or season'),
(191, 'Fog', false, 'Weather or season'),
(192, 'Wind', false, 'Weather or season'),
(193, 'Sunrise', false, 'Weather or season'),
(194, 'Sunset', false, 'Weather or season'),
(195, 'Winter', false, 'Weather or season'),
(196, 'Summer', false, 'Weather or season'),
(197, 'Spring', false, 'Weather or season'),
(198, 'Autumn', false, 'Weather or season'),
(199, 'Car', false, 'Way to get around'),
(200, 'Bus', false, 'Way to get around'),
(201, 'Truck', false, 'Way to get around'),
(202, 'Train', false, 'Way to get around'),
(203, 'Plane', false, 'Way to get around'),
(204, 'Helicopter', false, 'Way to get around'),
(205, 'Boat', false, 'Way to get around'),
(206, 'Ship', false, 'Way to get around'),
(207, 'Submarine', false, 'Way to get around'),
(208, 'Bicycle', false, 'Way to get around'),
(209, 'Motorcycle', false, 'Way to get around'),
(210, 'Scooter', false, 'Way to get around'),
(211, 'Skateboard', false, 'Way to get around'),
(212, 'Tractor', false, 'Way to get around'),
(213, 'Ambulance', false, 'Way to get around'),
(214, 'Taxi', false, 'Way to get around'),
(215, 'Limo', false, 'Way to get around'),
(216, 'Canoe', false, 'Way to get around'),
(217, 'Sailboat', false, 'Way to get around'),
(218, 'Balloon', false, 'Something fun'),
(219, 'Kite', false, 'Something fun'),
(220, 'Parachute', false, 'Something fun'),
(221, 'Rollercoaster', false, 'Something fun'),
(222, 'Ferris wheel', false, 'Something fun'),
(223, 'Carousel', false, 'Something fun'),
(224, 'Trampoline', false, 'Something fun'),
(225, 'Swing', false, 'Something fun'),
(226, 'Slide', false, 'Something fun'),
(227, 'Sandbox', false, 'Something fun'),
(228, 'Chair', false, 'Around the house'),
(229, 'Table', false, 'Around the house'),
(230, 'Couch', false, 'Around the house'),
(231, 'Bed', false, 'Around the house'),
(232, 'Pillow', false, 'Around the house'),
(233, 'Blanket', false, 'Around the house'),
(234, 'Lamp', false, 'Around the house'),
(235, 'Mirror', false, 'Around the house'),
(236, 'Clock', false, 'Around the house'),
(237, 'Window', false, 'Around the house'),
(238, 'Door', false, 'Around the house'),
(239, 'Stairs', false, 'Around the house'),
(240, 'Elevator', false, 'Building or place'),
(241, 'Fireplace', false, 'Around the house'),
(242, 'Candle', false, 'Around the house'),
(243, 'Umbrella', false, 'Something you carry'),
(244, 'Suitcase', false, 'Something you carry'),
(245, 'Backpack', false, 'Something you carry'),
(246, 'Wallet', false, 'Something you carry'),
(247, 'Purse', false, 'Something you carry'),
(248, 'Key', false, 'Something you carry'),
(249, 'Lock', false, 'Around the house'),
(250, 'Phone', false, 'Electronics'),
(251, 'Computer', false, 'Electronics'),
(252, 'Keyboard', false, 'Electronics'),
(253, 'Television', false, 'Electronics'),
(254, 'Radio', false, 'Electronics'),
(255, 'Camera', false, 'Electronics'),
(256, 'Headphones', false, 'Electronics'),
(257, 'Microphone', false, 'Electronics'),
(258, 'Guitar', false, 'Musical instrument'),
(259, 'Piano', false, 'Musical instrument'),
(260, 'Drum', false, 'Musical instrument'),
(261, 'Violin', false, 'Musical instrument'),
(262, 'Trumpet', false, 'Musical instrument'),
(263, 'Saxophone', false, 'Musical instrument'),
(264, 'Harmonica', false, 'Musical instrument'),
(265, 'Book', false, 'School or office'),
(266, 'Newspaper', false, 'School or office'),
(267, 'Magazine', false, 'School or office'),
(268, 'Letter', false, 'School or office'),
(269, 'Envelope', false, 'School or office'),
(270, 'Stamp', false, 'School or office'),
(271, 'Pencil', false, 'School or office'),
(272, 'Pen', false, 'School or office'),
(273, 'Crayon', false, 'School or office'),
(274, 'Paint', false, 'School or office'),
(275, 'Brush', false, 'School or office'),
(276, 'Scissors', false, 'School or office'),
(277, 'Glue', false, 'School or office'),
(278, 'Tape', false, 'School or office'),
(279, 'Ruler', false, 'School or office'),
(280, 'Eraser', false, 'School or office'),
(281, 'Notebook', false, 'School or office'),
(282, 'Calendar', false, 'School or office'),
(283, 'Map', false, 'School or office'),
(284, 'Globe', false, 'School or office'),
(285, 'Hammer', false, 'Hardware'),
(286, 'Saw', false, 'Hardware'),
(287, 'Drill', false, 'Hardware'),
(288, 'Ladder', false, 'Hardware'),
(289, 'Shovel', false, 'Hardware'),
(290, 'Rake', false, 'Hardware'),
(291, 'Bucket', false, 'Hardware'),
(292, 'Hose', false, 'Hardware'),
(293, 'Wrench', false, 'Hardware'),
(294, 'Screwdriver', false, 'Hardware'),
(295, 'Nail', false, 'Hardware'),
(296, 'Rope', false, 'Hardware'),
(297, 'Chain', false, 'Hardware'),
(298, 'Magnet', false, 'Hardware'),
(299, 'Battery', false, 'Hardware'),
(300, 'Lightbulb', false, 'Hardware'),
(301, 'Flashlight', false, 'Hardware'),
(302, 'Toolbox', false, 'Hardware'),
(303, 'Shirt', false, 'Something you wear'),
(304, 'Pants', false, 'Something you wear'),
(305, 'Dress', false, 'Something you wear'),
(306, 'Skirt', false, 'Something you wear'),
(307, 'Jacket', false, 'Something you wear'),
(308, 'Coat', false, 'Something you wear'),
(309, 'Sweater', false, 'Something you wear'),
(310, 'Hoodie', false, 'Something you wear'),
(311, 'Pajamas', false, 'Something you wear'),
(312, 'Sock', false, 'Something you wear'),
(313, 'Shoe', false, 'Something you wear'),
(314, 'Boot', false, 'Something you wear'),
(315, 'Sandal', false, 'Something you wear'),
(316, 'Slipper', false, 'Something you wear'),
(317, 'Hat', false, 'Something you wear'),
(318, 'Cap', false, 'Something you wear'),
(319, 'Helmet', false, 'Something you wear'),
(320, 'Crown', false, 'Something you wear'),
(321, 'Glasses', false, 'Something you wear'),
(322, 'Sunglasses', false, 'Something you wear'),
(323, 'Scarf', false, 'Something you wear'),
(324, 'Glove', false, 'Something you wear'),
(325, 'Mitten', false, 'Something you wear'),
(326, 'Belt', false, 'Something you wear'),
(327, 'Tie', false, 'Something you wear'),
(328, 'Necklace', false, 'Something you wear'),
(329, 'Ring', false, 'Something you wear'),
(330, 'Bracelet', false, 'Something you wear'),
(331, 'Earring', false, 'Something you wear'),
(332, 'Watch', false, 'Something you wear'),
(333, 'Zipper', false, 'Something you wear'),
(334, 'Button', false, 'Something you wear'),
(335, 'Pocket', false, 'Something you wear'),
(336, 'Toothbrush', false, 'In the bathroom'),
(337, 'Toothpaste', false, 'In the bathroom'),
(338, 'Soap', false, 'In the bathroom'),
(339, 'Shampoo', false, 'In the bathroom'),
(340, 'Towel', false, 'In the bathroom'),
(341, 'Bathtub', false, 'In the bathroom'),
(342, 'Shower', false, 'In the bathroom'),
(343, 'Sink', false, 'In the bathroom'),
(344, 'Toilet', false, 'In the bathroom'),
(345, 'Comb', false, 'In the bathroom'),
(346, 'Hairdryer', false, 'In the bathroom'),
(347, 'Razor', false, 'In the bathroom'),
(348, 'Perfume', false, 'In the bathroom'),
(349, 'Fork', false, 'In the kitchen'),
(350, 'Spoon', false, 'In the kitchen'),
(351, 'Knife', false, 'In the kitchen'),
(352, 'Plate', false, 'In the kitchen'),
(353, 'Bowl', false, 'In the kitchen'),
(354, 'Cup', false, 'In the kitchen'),
(355, 'Mug', false, 'In the kitchen'),
(356, 'Glass', false, 'In the kitchen'),
(357, 'Bottle', false, 'In the kitchen'),
(358, 'Jar', false, 'In the kitchen'),
(359, 'Pan', false, 'In the kitchen'),
(360, 'Pot', false, 'In the kitchen'),
(361, 'Oven', false, 'In the kitchen'),
(362, 'Microwave', false, 'In the kitchen'),
(363, 'Fridge', false, 'In the kitchen'),
(364, 'Freezer', false, 'In the kitchen'),
(365, 'Toaster', false, 'In the kitchen'),
(366, 'Blender', false, 'In the kitchen'),
(367, 'Kettle', false, 'In the kitchen'),
(368, 'Napkin', false, 'In the kitchen'),
(369, 'Football', false, 'Sport or outdoor activity'),
(370, 'Basketball', false, 'Sport or outdoor activity'),
(371, 'Baseball', false, 'Sport or outdoor activity'),
(372, 'Soccer', false, 'Sport or outdoor activity'),
(373, 'Tennis', false, 'Sport or outdoor activity'),
(374, 'Golf', false, 'Sport or outdoor activity'),
(375, 'Hockey', false, 'Sport or outdoor activity'),
(376, 'Bowling', false, 'Sport or outdoor activity'),
(377, 'Boxing', false, 'Sport or outdoor activity'),
(378, 'Wrestling', false, 'Sport or outdoor activity'),
(379, 'Swimming', false, 'Sport or outdoor activity'),
(380, 'Surfing', false, 'Sport or outdoor activity'),
(381, 'Skiing', false, 'Sport or outdoor activity'),
(382, 'Snowboarding', false, 'Sport or outdoor activity'),
(383, 'Skating', false, 'Sport or outdoor activity'),
(384, 'Fishing', false, 'Sport or outdoor activity'),
(385, 'Hunting', false, 'Sport or outdoor activity'),
(386, 'Camping', false, 'Sport or outdoor activity'),
(387, 'Hiking', false, 'Sport or outdoor activity'),
(388, 'Climbing', false, 'Sport or outdoor activity'),
(389, 'Running', false, 'Sport or outdoor activity'),
(390, 'Jumping', false, 'Something you do'),
(391, 'Dancing', false, 'Something you do'),
(392, 'Singing', false, 'Something you do'),
(393, 'Painting', false, 'Something you do'),
(394, 'Cooking', false, 'Something you do'),
(395, 'Baking', false, 'Something you do'),
(396, 'Reading', false, 'Something you do'),
(397, 'Sleeping', false, 'Something you do'),
(398, 'Dreaming', false, 'Something you do'),
(399, 'Laughing', false, 'Something you do'),
(400, 'Crying', false, 'Something you do'),
(401, 'Sneeze', false, 'Something you do'),
(402, 'Hiccup', false, 'Something you do'),
(403, 'Yawn', false, 'Something you do'),
(404, 'Whistle', false, 'Something you do'),
(405, 'Clap', false, 'Something you do'),
(406, 'Hug', false, 'Something you do'),
(407, 'Kiss', false, 'Something you do'),
(408, 'Wink', false, 'Something you do'),
(409, 'Smile', false, 'Something you do'),
(410, 'Tickle', false, 'Something you do'),
(411, 'Doctor', false, 'Kind of person'),
(412, 'Nurse', false, 'Kind of person'),
(413, 'Dentist', false, 'Kind of person'),
(414, 'Teacher', false, 'Kind of person'),
(415, 'Farmer', false, 'Kind of person'),
(416, 'Chef', false, 'Kind of person'),
(417, 'Pilot', false, 'Kind of person'),
(418, 'Firefighter', false, 'Kind of person'),
(419, 'Police', false, 'Kind of person'),
(420, 'Soldier', false, 'Kind of person'),
(421, 'King', false, 'Kind of person'),
(422, 'Queen', false, 'Kind of person'),
(423, 'Prince', false, 'Kind of person'),
(424, 'Princess', false, 'Kind of person'),
(425, 'Knight', false, 'Kind of person'),
(426, 'Wizard', false, 'Make-believe'),
(427, 'Witch', false, 'Make-believe'),
(428, 'Pirate', false, 'Kind of person'),
(429, 'Ninja', false, 'Kind of person'),
(430, 'Cowboy', false, 'Kind of person'),
(431, 'Clown', false, 'Kind of person'),
(432, 'Magician', false, 'Kind of person'),
(433, 'Detective', false, 'Kind of person'),
(434, 'Spy', false, 'Kind of person'),
(435, 'Robot', false, 'Electronics'),
(436, 'Ghost', false, 'Make-believe'),
(437, 'Vampire', false, 'Make-believe'),
(438, 'Zombie', false, 'Make-believe'),
(439, 'Mummy', false, 'Make-believe'),
(440, 'Mermaid', false, 'Make-believe'),
(441, 'Superhero', false, 'Make-believe'),
(442, 'Monster', false, 'Make-believe'),
(443, 'Giant', false, 'Make-believe'),
(444, 'Elf', false, 'Make-believe'),
(445, 'Fairy', false, 'Make-believe'),
(446, 'Angel', false, 'Make-believe'),
(447, 'Birthday', false, 'Event or celebration'),
(448, 'Wedding', false, 'Event or celebration'),
(449, 'Party', false, 'Event or celebration'),
(450, 'Holiday', false, 'Event or celebration'),
(451, 'Vacation', false, 'Event or celebration'),
(452, 'Picnic', false, 'Event or celebration'),
(453, 'Parade', false, 'Event or celebration'),
(454, 'Circus', false, 'Event or celebration'),
(455, 'Concert', false, 'Event or celebration'),
(456, 'Movie', false, 'Event or celebration'),
(457, 'Theater', false, 'Event or celebration'),
(458, 'Carnival', false, 'Event or celebration'),
(459, 'Fair', false, 'Event or celebration'),
(460, 'Christmas', false, 'Holidays'),
(461, 'Halloween', false, 'Holidays'),
(462, 'Thanksgiving', false, 'Holidays'),
(463, 'Easter', false, 'Holidays'),
(464, 'Valentine', false, 'Holidays'),
(465, 'Fireworks', false, 'Holidays'),
(466, 'Present', false, 'Holidays'),
(467, 'Gift', false, 'Holidays'),
(468, 'Wrapping', false, 'Holidays'),
(469, 'Card', false, 'Holidays'),
(470, 'Snowman', false, 'Holidays'),
(471, 'Reindeer', false, 'Holidays'),
(472, 'Sleigh', false, 'Holidays'),
(473, 'Stocking', false, 'Holidays'),
(474, 'Money', false, 'Something valuable'),
(475, 'Coin', false, 'Something valuable'),
(476, 'Dollar', false, 'Something valuable'),
(477, 'Bank', false, 'Something valuable'),
(478, 'Treasure', false, 'Something valuable'),
(479, 'Diamond', false, 'Something valuable'),
(480, 'Gold', false, 'Something valuable'),
(481, 'Silver', false, 'Something valuable'),
(482, 'Pearl', false, 'Something valuable'),
(483, 'Ruby', false, 'Something valuable'),
(484, 'Heart', false, 'Body part'),
(485, 'Brain', false, 'Body part'),
(486, 'Bone', false, 'Body part'),
(487, 'Skeleton', false, 'Body part'),
(488, 'Tooth', false, 'Body part'),
(489, 'Hair', false, 'Body part'),
(490, 'Beard', false, 'Body part'),
(491, 'Mustache', false, 'Body part'),
(492, 'Eyebrow', false, 'Body part'),
(493, 'Nose', false, 'Body part'),
(494, 'Ear', false, 'Body part'),
(495, 'Mouth', false, 'Body part'),
(496, 'Tongue', false, 'Body part'),
(497, 'Hand', false, 'Body part'),
(498, 'Finger', false, 'Body part'),
(499, 'Thumb', false, 'Body part'),
(500, 'Elbow', false, 'Body part'),
(501, 'Knee', false, 'Body part'),
(502, 'Foot', false, 'Body part'),
(503, 'Toe', false, 'Body part'),
(504, 'Baby', false, 'Kind of person'),
(505, 'Grandma', false, 'Kind of person'),
(506, 'Grandpa', false, 'Kind of person'),
(507, 'Family', false, 'Kind of person'),
(508, 'Friend', false, 'Kind of person'),
(509, 'Neighbor', false, 'Kind of person'),
(510, 'Boss', false, 'Kind of person'),
(511, 'Twin', false, 'Kind of person'),
(512, 'Fire', false, 'Nature'),
(513, 'Ice', false, 'Nature'),
(514, 'Water', false, 'Nature'),
(515, 'Smoke', false, 'Nature'),
(516, 'Steam', false, 'Nature'),
(517, 'Sand', false, 'Nature'),
(518, 'Mud', false, 'Nature'),
(519, 'Rock', false, 'Nature'),
(520, 'Dirt', false, 'Nature'),
(521, 'Grass', false, 'Nature'),
(522, 'Leaf', false, 'Nature'),
(523, 'Tree', false, 'Nature'),
(524, 'Flower', false, 'Nature'),
(525, 'Rose', false, 'Nature'),
(526, 'Sunflower', false, 'Nature'),
(527, 'Cactus', false, 'Nature'),
(528, 'Mushroom', false, 'Nature'),
(529, 'Seed', false, 'Nature'),
(530, 'Acorn', false, 'Nature'),
(531, 'Pinecone', false, 'Nature'),
(532, 'Music', false, 'Entertainment'),
(533, 'Song', false, 'Entertainment'),
(534, 'Dance', false, 'Entertainment'),
(535, 'Joke', false, 'Entertainment'),
(536, 'Riddle', false, 'Entertainment'),
(537, 'Puzzle', false, 'Something fun'),
(538, 'Game', false, 'Something fun'),
(539, 'Toy', false, 'Something fun'),
(540, 'Doll', false, 'Toy or game'),
(541, 'Teddy', false, 'Toy or game'),
(542, 'Lego', false, 'Toy or game'),
(543, 'Marble', false, 'Toy or game'),
(544, 'Yoyo', false, 'Toy or game'),
(545, 'Dice', false, 'Toy or game'),
(546, 'Cards', false, 'Toy or game'),
(547, 'Chess', false, 'Toy or game'),
(548, 'Checkers', false, 'Toy or game'),
(549, 'Mailbox', false, 'Around the neighborhood'),
(550, 'Fence', false, 'Around the neighborhood'),
(551, 'Chimney', false, 'Around the neighborhood'),
(552, 'Roof', false, 'Around the neighborhood'),
(553, 'Porch', false, 'Around the neighborhood'),
(554, 'Driveway', false, 'Around the neighborhood'),
(555, 'Sidewalk', false, 'Around the neighborhood'),
(556, 'Street', false, 'Around the neighborhood'),
(557, 'Highway', false, 'Around the neighborhood'),
(558, 'Traffic', false, 'Around the neighborhood'),
(559, 'Stoplight', false, 'Around the neighborhood'),
(560, 'Vacuum', false, 'Chores'),
(561, 'Laundry', false, 'Chores'),
(562, 'Dishwasher', false, 'Chores'),
(563, 'Broom', false, 'Chores'),
(564, 'Mop', false, 'Chores'),
(565, 'Trash', false, 'Chores'),
(566, 'Recycling', false, 'Chores'),
(567, 'Sleepover', false, 'Event or celebration'),
(568, 'Homework', false, 'School or office'),
(569, 'Recess', false, 'School or office'),
(570, 'Lunchbox', false, 'School or office'),
(571, 'Star Wars', true, 'Movie or TV show'),
(572, 'Harry Potter', true, 'Movie or TV show'),
(573, 'Mickey Mouse', true, 'Movie or TV character'),
(574, 'Batman', true, 'Superhero'),
(575, 'Superman', true, 'Superhero'),
(576, 'Spider-Man', true, 'Superhero'),
(577, 'Iron Man', true, 'Superhero'),
(578, 'Hulk', true, 'Superhero'),
(579, 'Wonder Woman', true, 'Superhero'),
(580, 'Captain America', true, 'Superhero'),
(581, 'Shrek', true, 'Movie or TV show'),
(582, 'Toy Story', true, 'Movie or TV show'),
(583, 'Frozen', true, 'Movie or TV show'),
(584, 'The Lion King', true, 'Movie or TV show'),
(585, 'Finding Nemo', true, 'Movie or TV show'),
(586, 'Jurassic Park', true, 'Movie or TV show'),
(587, 'Titanic', true, 'Movie or TV show'),
(588, 'Rocky', true, 'Movie or TV show'),
(589, 'Ghostbusters', true, 'Movie or TV show'),
(590, 'Back to the Future', true, 'Movie or TV show'),
(591, 'The Wizard of Oz', true, 'Movie or TV show'),
(592, 'Star Trek', true, 'Movie or TV show'),
(593, 'James Bond', true, 'Movie or TV show'),
(594, 'Indiana Jones', true, 'Movie or TV show'),
(595, 'Pirates of the Caribbean', true, 'Movie or TV show'),
(596, 'The Simpsons', true, 'Movie or TV show'),
(597, 'SpongeBob', true, 'Movie or TV show'),
(598, 'Scooby-Doo', true, 'Movie or TV show'),
(599, 'Sesame Street', true, 'Movie or TV show'),
(600, 'Barbie', true, 'Toy or game'),
(601, 'Mario', true, 'Video game'),
(602, 'Pac-Man', true, 'Video game'),
(603, 'Tetris', true, 'Video game'),
(604, 'Pokemon', true, 'Video game'),
(605, 'Minecraft', true, 'Video game'),
(606, 'Fortnite', true, 'Video game'),
(607, 'Sonic', true, 'Video game'),
(608, 'Zelda', true, 'Video game'),
(609, 'Monopoly', true, 'Toy or game'),
(610, 'Scrabble', true, 'Toy or game'),
(611, 'Elvis', true, 'Singer or band'),
(612, 'The Beatles', true, 'Singer or band'),
(613, 'Michael Jackson', true, 'Singer or band'),
(614, 'Taylor Swift', true, 'Singer or band'),
(615, 'Beyonce', true, 'Singer or band'),
(616, 'Madonna', true, 'Singer or band'),
(617, 'Dolly Parton', true, 'Singer or band'),
(618, 'Johnny Cash', true, 'Singer or band'),
(619, 'Elton John', true, 'Singer or band'),
(620, 'Queen', true, 'Singer or band'),
(621, 'Disney World', true, 'Famous place'),
(622, 'Hollywood', true, 'Famous place'),
(623, 'Las Vegas', true, 'Famous place'),
(624, 'New York', true, 'Famous place'),
(625, 'Paris', true, 'Famous place'),
(626, 'London', true, 'Famous place'),
(627, 'Hawaii', true, 'Famous place'),
(628, 'Alaska', true, 'Famous place'),
(629, 'Texas', true, 'Famous place'),
(630, 'Florida', true, 'Famous place'),
(631, 'Eiffel Tower', true, 'Famous place'),
(632, 'Statue of Liberty', true, 'Famous place'),
(633, 'Grand Canyon', true, 'Famous place'),
(634, 'Mount Rushmore', true, 'Famous place'),
(635, 'Niagara Falls', true, 'Famous place'),
(636, 'Great Wall', true, 'Famous place'),
(637, 'White House', true, 'Famous place'),
(638, 'Times Square', true, 'Famous place'),
(639, 'Golden Gate Bridge', true, 'Famous place'),
(640, 'Stonehenge', true, 'Famous place'),
(641, 'McDonalds', true, 'Brand'),
(642, 'Starbucks', true, 'Brand'),
(643, 'Coca-Cola', true, 'Brand'),
(644, 'Pepsi', true, 'Brand'),
(645, 'Netflix', true, 'Brand'),
(646, 'YouTube', true, 'Brand'),
(647, 'Google', true, 'Brand'),
(648, 'Amazon', true, 'Brand'),
(649, 'iPhone', true, 'Brand'),
(650, 'Lego', true, 'Brand'),
(651, 'Super Bowl', true, 'Sports event'),
(652, 'World Series', true, 'Sports event'),
(653, 'Olympics', true, 'Sports event'),
(654, 'World Cup', true, 'Sports event'),
(655, 'March Madness', true, 'Sports event'),
(656, 'Kentucky Derby', true, 'Sports event'),
(657, 'Daytona 500', true, 'Sports event'),
(658, 'Wimbledon', true, 'Sports event'),
(659, 'Stanley Cup', true, 'Sports event'),
(660, 'Masters', true, 'Sports event'),
(661, 'Michael Jordan', true, 'Athlete'),
(662, 'LeBron James', true, 'Athlete'),
(663, 'Kobe Bryant', true, 'Athlete'),
(664, 'Shaquille O''Neal', true, 'Athlete'),
(665, 'Tom Brady', true, 'Athlete'),
(666, 'Peyton Manning', true, 'Athlete'),
(667, 'Babe Ruth', true, 'Athlete'),
(668, 'Muhammad Ali', true, 'Athlete'),
(669, 'Tiger Woods', true, 'Athlete'),
(670, 'Serena Williams', true, 'Athlete'),
(671, 'Wayne Gretzky', true, 'Athlete'),
(672, 'Usain Bolt', true, 'Athlete'),
(673, 'Michael Phelps', true, 'Athlete'),
(674, 'Pele', true, 'Athlete'),
(675, 'Messi', true, 'Athlete'),
(676, 'Dale Earnhardt', true, 'Athlete'),
(677, 'Jerry Rice', true, 'Athlete'),
(678, 'Derek Jeter', true, 'Athlete'),
(679, 'Simone Biles', true, 'Athlete'),
(680, 'Tony Hawk', true, 'Athlete'),
(681, 'Dallas Cowboys', true, 'Sports team'),
(682, 'New York Yankees', true, 'Sports team'),
(683, 'Boston Red Sox', true, 'Sports team'),
(684, 'Chicago Bulls', true, 'Sports team'),
(685, 'Los Angeles Lakers', true, 'Sports team'),
(686, 'Green Bay Packers', true, 'Sports team'),
(687, 'Golden State Warriors', true, 'Sports team'),
(688, 'Pittsburgh Steelers', true, 'Sports team'),
(689, 'Harlem Globetrotters', true, 'Sports team'),
(690, 'Monday Night Football', true, 'Movie or TV show'),
(691, 'Santa Claus', true, 'Holidays'),
(692, 'Easter Bunny', true, 'Holidays'),
(693, 'Tooth Fairy', true, 'Holidays'),
(694, 'Abraham Lincoln', true, 'Person from history'),
(695, 'George Washington', true, 'Person from history'),
(696, 'Albert Einstein', true, 'Person from history'),
(697, 'Thomas Edison', true, 'Person from history'),
(698, 'Neil Armstrong', true, 'Person from history'),
(699, 'Martin Luther King', true, 'Person from history'),
(700, 'Cleopatra', true, 'Person from history'),
(701, 'Sherlock Holmes', true, 'Story character'),
(702, 'Dracula', true, 'Story character'),
(703, 'Frankenstein', true, 'Story character'),
(704, 'Robin Hood', true, 'Story character'),
(705, 'King Arthur', true, 'Story character'),
(706, 'Peter Pan', true, 'Story character'),
(707, 'Cinderella', true, 'Story character'),
(708, 'Snow White', true, 'Story character'),
(709, 'Tarzan', true, 'Story character'),
(710, 'Godzilla', true, 'Movie or TV character'),
(711, 'Kermit the Frog', true, 'Movie or TV character'),
(712, 'Big Bird', true, 'Movie or TV character'),
(713, 'Winnie the Pooh', true, 'Movie or TV character'),
(714, 'Garfield', true, 'Movie or TV character'),
(715, 'Snoopy', true, 'Movie or TV character'),
(716, 'Bugs Bunny', true, 'Movie or TV character'),
(717, 'Darth Vader', true, 'Movie or TV character'),
(718, 'Yoda', true, 'Movie or TV character'),
(719, 'Gandalf', true, 'Movie or TV character'),
(720, 'E.T.', true, 'Movie or TV character')
on conflict (id) do update set word = excluded.word, pop = excluded.pop, cat = excluded.cat;
