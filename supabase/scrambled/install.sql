-- Scrambled: everybody unscrambles the same letters or numbers at the same time, for 1 to 12 players (1 is practice).
-- Server-side rules for Supabase (Postgres). Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Five kinds: people, numbers, places and things, first letter given, and no clue at all. Halfway through, everyone gets the first letter.
-- First to get it scores 5, then 3, 2, and 1 for everyone after. Once somebody has it, the rest have 12 seconds left.
-- Each phone times its own player and the server checks it. The answer stays on the server until you've got it or the puzzle's over.

drop schema if exists scram cascade;
create schema scram;

create table scram.puzzles (
  id   int primary key,
  cat  text not null,                          -- people | numbers | places | first | none
  clue text not null default '',
  a    text not null                           -- the answer, then other words those letters make, split by |
);

create table scram.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby', -- lobby | play | show | over
  puzzles       int not null default 15,
  one_guess     boolean not null default false,
  round_no      int not null default 0,
  puzzle_id     int,
  letters       text,                          -- mixed up
  cats          text[] not null default '{}',  -- the kinds used so far
  used          int[] not null default '{}',
  starts_at     timestamptz,
  hint_at       timestamptz,
  ends_at       timestamptz,
  phase_ends_at timestamptz,
  result        jsonb,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table scram.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references scram.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  score     int not null default 0,
  gain      int not null default 0,
  got_ms    int,
  is_out    boolean not null default false,    -- used up their one guess
  thaw_at   timestamptz,                       -- a wrong guess freezes you for a moment
  has_left  boolean not null default false,
  skipped   boolean not null default false,    -- away, and the host went on without them
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on scram.players (room_id);

drop table if exists public.scram_pings;
create table public.scram_pings (room_id uuid primary key, version bigint not null);
alter table public.scram_pings enable row level security;
create policy "anyone can read pings" on public.scram_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.scram_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create or replace function scram.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function scram.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function scram.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function scram.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update scram.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.scram_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function scram.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from scram.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function scram.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from scram.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function scram.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from scram.players where room_id = rid and not has_left and scram.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update scram.rooms set host_id = nh where id = rid; end if;
end $$;

create or replace function scram.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from scram.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from scram.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones deadlock with the scoring)
  if exists (select 1 from scram.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from scram.rooms where id = rid for update skip locked;
  if found then update scram.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;

-- just the letters and numbers
create or replace function scram.bare(t text) returns text language sql immutable as $$ select regexp_replace(upper(coalesce(t, '')), '[^A-Z0-9]', '', 'g') $$;

-- Mix it up so that at least half of it has moved. With a given first letter, that one stays put.
create or replace function scram.mix(t text, keep_first boolean) returns text language plpgsql as $$
declare b text := scram.bare(t); f text := case when keep_first then left(b, 1) else '' end; r text; best text := b; most int := -1; n int;
begin
  for i in 1..25 loop
    select f || coalesce(string_agg(c, '' order by random()), '') into r from regexp_split_to_table(substr(b, length(f) + 1), '') c;
    select count(*) into n from generate_series(1, length(b)) g where substr(b, g, 1) <> substr(r, g, 1);
    if n > most then best := r; most := n; end if;
    exit when n * 2 >= length(b) and i > 2;
  end loop;
  return best;
end $$;

-- ---------------------------------------------------------------- game flow
create or replace function scram.next_puzzle(rid uuid) returns void language plpgsql as $$
declare rm scram.rooms; k text; p scram.puzzles;
begin
  select * into rm from scram.rooms where id = rid;
  update scram.players set in_game = true where room_id = rid and not in_game and not has_left and not skipped and scram.around(last_seen);
  update scram.players set got_ms = null, gain = 0, is_out = false, thaw_at = null where room_id = rid;
  if rm.round_no >= rm.puzzles then update scram.rooms set phase = 'over', phase_ends_at = null where id = rid; return; end if;
  -- the kind that's come up least so far, so each run of five has one of each
  select c into k from unnest(array['people', 'numbers', 'places', 'first', 'none']) c order by (select count(*) from unnest(rm.cats) u where u = c), random() limit 1;
  select * into p from scram.puzzles where cat = k and id <> all (rm.used) order by random() limit 1;
  if p.id is null then
    rm.used := array(select u from unnest(rm.used) u join scram.puzzles z on z.id = u where z.cat <> k);
    select * into p from scram.puzzles where cat = k order by random() limit 1;
  end if;
  if p.id is null then raise exception 'No puzzles are loaded. Run the last SQL block.'; end if;
  update scram.rooms set phase = 'play', round_no = round_no + 1, puzzle_id = p.id, letters = scram.mix(split_part(p.a, '|', 1), k = 'first'), cats = rm.cats || k, used = rm.used || p.id, result = null, phase_ends_at = null,
    starts_at = now() + interval '3 seconds', hint_at = now() + interval '33 seconds', ends_at = now() + interval '63 seconds' where id = rid;
end $$;

create or replace function scram.finish(rid uuid) returns void language plpgsql as $$
declare rm scram.rooms; p scram.puzzles; rows jsonb;
begin
  select * into rm from scram.rooms where id = rid;
  select * into p from scram.puzzles where id = rm.puzzle_id;
  update scram.players x set gain = (array[5, 3, 2, 1])[least(q.pl, 4)], score = x.score + (array[5, 3, 2, 1])[least(q.pl, 4)]
    from (select id, row_number() over (order by got_ms, joined_at)::int pl from scram.players where room_id = rid and in_game and got_ms is not null) q where x.id = q.id;
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'ms', got_ms, 'gain', gain) order by got_ms nulls last, score desc, joined_at), '[]'::jsonb) into rows
    from scram.players where room_id = rid and in_game and (not has_left or got_ms is not null);
  update scram.rooms set phase = 'show', phase_ends_at = now() + interval '12 seconds', result = jsonb_build_object('answer', split_part(p.a, '|', 1), 'cat', p.cat, 'clue', p.clue, 'rows', rows) where id = rid;
end $$;

-- Moves things along on the server clock whenever any phone checks in.
create or replace function scram.tick(rid uuid) returns void language plpgsql as $$
declare rm scram.rooms; changed boolean := false;
begin
  select * into rm from scram.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from scram.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform scram.pick_host(rid);
    if (select host_id from scram.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' and now() > rm.starts_at then
    -- a second and a half of slack lets a last-moment answer arrive
    if now() > rm.ends_at + interval '1.5 seconds' or not exists (select 1 from scram.players where room_id = rid and in_game and not has_left and not skipped and got_ms is null and not is_out) then
      perform scram.finish(rid); changed := true;
    end if;
  elsif rm.phase = 'show' and now() >= rm.phase_ends_at then perform scram.next_puzzle(rid); changed := true;
  end if;
  if changed then perform scram.bump(rid); end if;
end $$;

create or replace function scram.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm scram.rooms; me scram.players; p scram.puzzles; up boolean; b text;
begin
  select * into rm from scram.rooms where id = rid;
  select * into me from scram.players where id = pid;
  select * into p from scram.puzzles where id = rm.puzzle_id;
  up := rm.phase = 'play' and now() >= rm.starts_at; b := split_part(p.a, '|', 1);
  return jsonb_build_object(
    'now', scram.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'puzzles', rm.puzzles, 'one_guess', rm.one_guess, 'round_no', rm.round_no, 'starts_at', scram.ms(rm.starts_at), 'hint_at', scram.ms(rm.hint_at), 'ends_at', scram.ms(rm.ends_at), 'phase_ends_at', scram.ms(rm.phase_ends_at),
      'cat', case when rm.phase = 'play' then p.cat end, 'clue', case when up then p.clue end, 'letters', case when up then rm.letters end,
      'shape', case when up then (select jsonb_agg(length(scram.bare(w))) from unnest(string_to_array(b, ' ')) w) end,
      'first', case when up and (p.cat = 'first' or now() >= rm.hint_at) then left(scram.bare(b), 1) end,
      'answer', case when rm.phase = 'play' and me.got_ms is not null then b end,
      'result', case when rm.phase = 'show' then rm.result end),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'nickname', x.nickname, 'slot', x.slot, 'in_game', x.in_game, 'score', x.score,
        'got', x.got_ms is not null, 'out', x.is_out, 'ms', case when x.id = pid or rm.phase = 'show' then x.got_ms end, 'thaw', case when x.id = pid then scram.ms(x.thaw_at) end,
        'gone', x.has_left, 'skipped', x.skipped, 'connected', scram.connected(x.last_seen)) order by x.joined_at, x.id), '[]'::jsonb)
      from scram.players x where x.room_id = rid and (not x.has_left or (x.in_game and x.score > 0 and rm.phase <> 'lobby'))));
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.scram_current_lobby() returns jsonb
language sql stable security definer set search_path = scram, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from scram.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from scram.players where room_id = r.id and not has_left))
  from scram.rooms r
  where exists (select 1 from scram.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.scram_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = scram, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.scram_pings where room_id in (select id from scram.rooms where updated_at < now() - interval '12 hours');
  delete from scram.rooms where updated_at < now() - interval '12 hours';
  insert into scram.rooms (code) values (scram.gen_code()) returning id into rid;
  insert into scram.players (room_id, token, nickname, slot) values (rid, p_token, scram.clean_nick(rid, p_nickname), 0) returning id into pid;
  update scram.rooms set host_id = pid where id = rid;
  perform scram.bump(rid);
  return scram.state(rid, pid);
end $$;

create or replace function public.scram_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = scram, public, pg_temp as $$
declare rm scram.rooms; pid uuid; s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from scram.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from scram.players where room_id = rm.id and token = p_token;
  if pid is not null then update scram.players set has_left = false, skipped = false, last_seen = now() where id = pid;
  else
    if (select count(*) from scram.players where room_id = rm.id and not has_left) >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g where g not in (select slot from scram.players where room_id = rm.id and (not has_left or in_game));
    -- walking in while a puzzle's up: you can answer it right away
    insert into scram.players (room_id, token, nickname, slot, in_game) values (rm.id, p_token, scram.clean_nick(rm.id, p_nickname), coalesce(s, 0), rm.phase = 'play') returning id into pid;
  end if;
  perform scram.bump(rm.id);
  return scram.state(rm.id, pid);
end $$;

create or replace function public.scram_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = scram, public, pg_temp as $$
declare a record;
begin
  a := scram.auth(p_code, p_token);
  perform scram.tick(a.rid);
  return scram.state(a.rid, a.pid);
end $$;

create or replace function public.scram_set_options(p_code text, p_token uuid, p_puzzles int default null, p_one boolean default null) returns jsonb
language plpgsql security definer set search_path = scram, public, pg_temp as $$
declare a record; rm scram.rooms;
begin
  a := scram.auth(p_code, p_token);
  select * into rm from scram.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update scram.rooms set puzzles = case when p_puzzles in (10, 15, 20) then p_puzzles else puzzles end, one_guess = coalesce(p_one, one_guess) where id = a.rid;
  perform scram.bump(a.rid);
  return scram.state(a.rid, a.pid);
end $$;

create or replace function public.scram_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = scram, public, pg_temp as $$
declare a record; rm scram.rooms;
begin
  a := scram.auth(p_code, p_token);
  select * into rm from scram.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return scram.state(a.rid, a.pid); end if;
  update scram.players set in_game = (not has_left and not skipped and scram.around(last_seen)), score = 0 where room_id = a.rid;
  update scram.rooms set round_no = 0, cats = '{}' where id = a.rid;
  perform scram.next_puzzle(a.rid);
  perform scram.bump(a.rid);
  return scram.state(a.rid, a.pid);
end $$;

-- An answer. p_ms is how long this phone has been showing the letters: never longer than they've been up, nor more than 4 seconds shorter.
create or replace function public.scram_guess(p_code text, p_token uuid, p_round int, p_text text, p_ms int) returns jsonb
language plpgsql security definer set search_path = scram, public, pg_temp as $$
declare a record; rm scram.rooms; me scram.players; ok boolean; gone int;
begin
  a := scram.auth(p_code, p_token);
  select * into rm from scram.rooms where id = a.rid for update;
  select * into me from scram.players where id = a.pid;
  if rm.phase <> 'play' or rm.round_no <> p_round or not me.in_game or me.got_ms is not null or me.is_out or now() < rm.starts_at or now() > rm.ends_at + interval '1.5 seconds'
     or (me.thaw_at is not null and now() < me.thaw_at - interval '0.5 seconds') then return scram.state(a.rid, a.pid); end if;
  ok := exists (select 1 from scram.puzzles z, unnest(string_to_array(z.a, '|')) w where z.id = rm.puzzle_id and scram.bare(w) = scram.bare(p_text));
  if ok then
    gone := greatest(0, (extract(epoch from (now() - rm.starts_at)) * 1000)::int);
    update scram.players set got_ms = least(gone, greatest(coalesce(p_ms, gone), gone - 4000, 300)) where id = a.pid;
    -- the first one in starts a 12-second clock for everybody else
    update scram.rooms set ends_at = least(ends_at, now() + interval '12 seconds') where id = a.rid;
  elsif rm.one_guess then update scram.players set is_out = true where id = a.pid;
  else update scram.players set thaw_at = now() + interval '4 seconds' where id = a.pid; end if;
  perform scram.bump(a.rid);
  perform scram.tick(a.rid);
  return scram.state(a.rid, a.pid) || jsonb_build_object('judge', case when ok then 'right' else 'wrong' end);
end $$;

create or replace function public.scram_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = scram, public, pg_temp as $$
declare a record; rm scram.rooms;
begin
  a := scram.auth(p_code, p_token);
  select * into rm from scram.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if rm.phase = 'show' then perform scram.next_puzzle(a.rid); perform scram.bump(a.rid); end if;
  return scram.state(a.rid, a.pid);
end $$;

create or replace function public.scram_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = scram, public, pg_temp as $$
declare a record; rm scram.rooms;
begin
  a := scram.auth(p_code, p_token);
  select * into rm from scram.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update scram.players set in_game = false, score = 0, gain = 0, got_ms = null, is_out = false where room_id = a.rid;
    update scram.rooms set phase = 'lobby', round_no = 0, puzzle_id = null, letters = null, result = null, phase_ends_at = null where id = a.rid;
    perform scram.bump(a.rid);
  end if;
  return scram.state(a.rid, a.pid);
end $$;

create or replace function public.scram_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = scram, public, pg_temp as $$
declare a record; rm scram.rooms;
begin
  a := scram.auth(p_code, p_token);
  select * into rm from scram.rooms where id = a.rid for update;
  update scram.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform scram.pick_host(a.rid); end if;
  perform scram.bump(a.rid);
  perform scram.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- joining in with the rest of Game Night
-- Chat and emotes, the host's Skip button, keeping the real host, and the Trophy Room. Each part only if it's there.
do $go$
declare f record; d text;
begin
  for f in select p.oid, n.nspname || '.' || p.proname nm from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where (n.nspname = 'public' and p.proname = 'gnaway_skip') or (n.nspname = 'gnsay' and p.proname = 'me') loop
    d := pg_get_functiondef(f.oid);
    if position('''scram''' in d) = 0 then execute regexp_replace(d, '(''tale''(,''[a-z]+'')*)\]', '\1,''scram'']'); end if;
  end loop;
  if to_regprocedure('gnhost.remember()') is not null then
    alter table scram.rooms add column if not exists main_host uuid;
    drop trigger if exists gn_remember_host on scram.rooms;
    create trigger gn_remember_host before insert or update of host_id on scram.rooms for each row execute function gnhost.remember();
    drop trigger if exists gn_give_host_back on scram.players;
    create trigger gn_give_host_back after update of last_seen on scram.players for each row when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
  if to_regprocedure('gnstat.ended()') is not null then
    drop trigger if exists gn_ended on scram.rooms;
    create constraint trigger gn_ended after update of phase on scram.rooms deferrable initially deferred for each row
      when (old.phase is distinct from new.phase and new.phase = 'over') execute function gnstat.ended();
  end if;
end $go$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema scram from anon, authenticated;
    grant select on public.scram_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'scram\_%' loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

-- ---------------------------------------------------------------- the puzzles
-- Each kind is a list of "clue: answer,answer;clue: answer". After a | come other words made from the same letters.
insert into scram.puzzles (id, cat, clue, a)
select l.k * 1000 + row_number() over (partition by l.k order by g.n, w.n), l.cat, btrim(split_part(g.t, ': ', 1), E' \r\n'), btrim(w.t, E' \r\n')
from (values
(1, 'people', 'U.S. president: LINCOLN,WASHINGTON,JEFFERSON,ROOSEVELT,KENNEDY,REAGAN,EISENHOWER,TRUMAN,JACKSON,MADISON,HOOVER,NIXON,CARTER,COOLIDGE,CLEVELAND;
Basketball star: JORDAN,BRYANT,BARKLEY,IVERSON,PIPPEN,DUNCAN,CURRY,GARNETT,EWING,RODMAN;Quarterback: MONTANA,BRADY,MANNING,MARINO,FAVRE,ELWAY,RODGERS,MAHOMES,NAMATH,AIKMAN;
Baseball legend: GEHRIG,MANTLE,DIMAGGIO,ROBINSON,CLEMENTE,JETER,RIPKEN,GRIFFEY;
Singer: PRESLEY,SINATRA,MADONNA,BEYONCE,SWIFT,PARTON,HOUSTON,BOWIE,TURNER,FRANKLIN,JOPLIN,SPRINGSTEEN,JOEL,DION;Scientist: EINSTEIN,NEWTON,DARWIN,GALILEO,HAWKING,CURIE,PASTEUR;
Inventor: EDISON,FRANKLIN,TESLA,BELL;Artist: PICASSO,REMBRANDT,WARHOL,MICHELANGELO,MONET,VAN GOGH;
Actor: HANKS,EASTWOOD,STALLONE,PACINO,NEWMAN,BRANDO,COSTNER,TRAVOLTA,DICAPRIO,FREEMAN;Actress: MONROE,HEPBURN,STREEP,ROBERTS,ANISTON,BULLOCK,WINFREY;
Writer: SHAKESPEARE,HEMINGWAY,TWAIN,DICKENS,TOLKIEN,ROWLING,ORWELL;Comedian: SEINFELD,CARLIN,CHAPPELLE,PRYOR,MURPHY,CHAPLIN,SANDLER;
Boxer: TYSON,FOREMAN,FRAZIER,MAYWEATHER,HOLYFIELD;Astronaut: ARMSTRONG,ALDRIN,GLENN;Explorer: COLUMBUS,MAGELLAN;
Girl''s first name: JENNIFER,STEPHANIE,ELIZABETH,SAMANTHA,VERONICA,MICHELLE,KIMBERLY,REBECCA;
Boy''s first name: CHRISTOPHER,NICHOLAS,BENJAMIN,ALEXANDER,TIMOTHY,MATTHEW,ANTHONY,ZACHARY'),
(2, 'numbers', 'Days in a year: 365;Feet in a mile: 5280;Hours in a week: 168;Minutes in a day: 1440;Seconds in an hour: 3600;Seconds in a day: 86400;
Minutes in a year (not a leap year): 525600;Days in a leap year: 366;Yards in a mile: 1760;Ounces in a gallon: 128;Square inches in a square foot: 144;Degrees in a circle: 360;
Pounds in a ton: 2000;Water boils at this (Fahrenheit): 212;Columbus sailed the ocean blue: 1492;America declares independence: 1776;First man on the moon: 1969;
The Titanic sinks: 1912;Pearl Harbor is attacked: 1941;World War II ends: 1945;World War I starts: 1914;World War I ends: 1918;The Civil War starts: 1861;
The Civil War ends: 1865;The Berlin Wall comes down: 1989;The stock market crashes: 1929;Hawaii becomes a state: 1959;The Pilgrims land at Plymouth: 1620;
The Declaration of Independence turns 200: 1976;First Super Bowl is played: 1967;Woodstock: 1969;The first iPhone comes out: 2007;Emergency phone number: 911;
Phone number for directory help: 411;White House street number: 1600;Pi, first six digits, no dot: 314159;Pi, first four digits, no dot: 3141;
Beverly Hills zip code from TV: 90210;A perfect bowling score: 300;Total dots on two dice: 42;Bones in an adult''s body: 206;A dozen dozen: 144;Count down from six: 654321;
Miles in a marathon, no dot (26.2): 262;Cards in two decks, no jokers: 104;Quarters in a hundred dollars: 400;Nickels in ten dollars: 200;Inches in ten feet: 120'),
(3, 'places', 'Country: CANADA,MEXICO,BRAZIL,FRANCE,GERMANY,IRELAND,AUSTRALIA,EGYPT,JAMAICA,PORTUGAL,THAILAND,NORWAY,ARGENTINA,ICELAND,SCOTLAND;
U.S. state: FLORIDA,TEXAS,GEORGIA,ARIZONA,MONTANA,NEVADA,KENTUCKY,VIRGINIA,MICHIGAN,TENNESSEE,COLORADO,OKLAHOMA,DELAWARE,LOUISIANA,NEW YORK;
City: CHICAGO,BOSTON,LONDON,DENVER,SEATTLE,ORLANDO,DETROIT,NASHVILLE,BARCELONA,LAS VEGAS,HONOLULU;
Food: PIZZA,BURRITO,SPAGHETTI,PANCAKE,SANDWICH,LASAGNA,MEATBALL,OMELET,HOT DOG,POPCORN,CHEESECAKE,NACHOS,ICE CREAM;
Animal: GIRAFFE,ELEPHANT,PENGUIN,OCTOPUS,KANGAROO,ALLIGATOR,RACCOON,HAMSTER,GORILLA,LEOPARD,DOLPHIN,BUFFALO;
Fruit or vegetable: BROCCOLI,BLUEBERRY,CUCUMBER,PINEAPPLE,AVOCADO,ZUCCHINI,SPINACH,CABBAGE;In the kitchen: TOASTER,BLENDER,SPATULA,MICROWAVE,DISHWASHER,FREEZER;
Sport: BASEBALL,HOCKEY,BOWLING,WRESTLING,VOLLEYBALL,GYMNASTICS,LACROSSE,BADMINTON;Job: PLUMBER,TEACHER,DENTIST,LAWYER,ELECTRICIAN,FIREFIGHTER,MECHANIC,CARPENTER;
Holiday: CHRISTMAS,HALLOWEEN,THANKSGIVING,EASTER;Instrument: TRUMPET,SAXOPHONE,GUITAR,HARMONICA,ACCORDION,VIOLIN,CLARINET;
Something you wear: SWEATER,SANDALS,NECKTIE,OVERALLS,MITTENS,RAINCOAT'),
(4, 'first', ': BIRTHDAY,UMBRELLA|UMBELLAR,BACKYARD,SUNSHINE,TELEPHONE,MOUNTAIN,BLANKET,CHOCOLATE,AIRPLANE,HOSPITAL,HOMEWORK,ELEVATOR,PASSWORD,SKELETON,CAMPFIRE,FIREWORKS,VACATION,
MAGAZINE,SIDEWALK,TREASURE,LIPSTICK|LICKSPIT,ENVELOPE,WATERFALL,FURNITURE,HEADACHE,SNOWBALL,NOTEBOOK,CALENDAR,DIAMOND,PASSPORT,HAIRCUT,PARACHUTE,SCISSORS,PUMPKIN,
KEYBOARD,DINOSAUR,MAILBOX,BATHROOM,SUITCASE|SAUCIEST,NIGHTMARE,BACKPACK,EARRINGS,TOOTHPASTE,FLASHLIGHT,BASEMENT,CARNIVAL,LUGGAGE,POPSICLE,SUNBURN,TELESCOPE,LIGHTNING,
GRANDMOTHER,NEIGHBOR,BREAKFAST,HONEYMOON,SECRETARY,MICROPHONE,ESCALATOR,BUTTERFLY'),
(5, 'none', ': CANDLE|LANCED,PILLOW,JACKET,GARDEN|DANGER|GANDER|GRANDE|RANGED,ROCKET,MONKEY,BOTTLE,WINDOW,DRAGON,PENCIL,BANANA,CASTLE|CLEATS|ECLATS|LACETS|SCLATE,BUTTON,CIRCUS,
COOKIE,DOCTOR,ENGINE,FINGER|FRINGE,HAMMER,ISLAND,JUNGLE,KITCHEN|CHETNIK|THICKEN,LADDER|LARDED|RADDLE,MAGNET,NAPKIN,ORANGE|ONAGER,PARROT|RAPTOR,RABBIT,
SADDLE|ADDLES|DALEDS,TURTLE,WALLET,ZIPPER,BUBBLE,CAMERA,DONKEY,TICKET,TUNNEL,WHISTLE,PIRATE|PRATIE|PTERIA,MUFFIN,PUZZLE|PUZZEL,BASKET,BRIDGE|BEGIRD,CACTUS,CHIMNEY,
COFFEE,CURTAIN|TURACIN,DESERT|DETERS|RESTED,GOBLIN|GLOBIN|LOBING,HELMET,KETCHUP,LOBSTER|BOLSTER|BOLTERS,MUSTARD|DURMAST,NOODLE,PICKLE,PRETZEL,SHADOW,SHOVEL|HOVELS,
SPONGE|PENGOS,SQUIRREL,STICKER|RICKETS|TICKERS,THUNDER,TOILET,TROPHY,TORNADO|DONATOR|ODORANT|TANDOOR,VAMPIRE|VAMPIER,VOLCANO,ZOMBIE,PICTURE|CUPRITE,AIRPORT|PARITOR,
BALLOON,CABINET,CUPCAKE')) l(k, cat, list), unnest(string_to_array(l.list, ';')) with ordinality g(t, n), unnest(string_to_array(split_part(g.t, ': ', 2), ',')) with ordinality w(t, n)
on conflict (id) do update set cat = excluded.cat, clue = excluded.clue, a = excluded.a;

notify pgrst, 'reload schema';
