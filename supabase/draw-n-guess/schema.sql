-- Draw N Guess: draw a word while everyone types guesses, for 2 to 12 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Free for all: one person draws, everyone else races to type it. The earlier you get it, the more points.
-- Teams: one person on each team draws the SAME word at the same time. First team to type it wins the round.
-- Each phone times its own player; the server checks it. The word never leaves the server for anyone still guessing.

drop schema if exists draw cascade;
create schema draw;

create table draw.words (
  id    int primary key,
  level int not null,                          -- 1 easy, 2 medium (points x1.5), 3 hard (points x2)
  w     text not null                          -- the word, then other answers that count, split by |
);

create table draw.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby', -- lobby | pick | draw | reveal | over
  mode          text not null default 'ffa',   -- ffa | teams
  rounds        int not null default 2,        -- free for all: how many times each person draws
  target        int not null default 5,        -- teams: first to this many rounds
  secs          int not null default 80,       -- seconds for each drawing
  turn_no       int not null default 0,
  drawer_id     uuid,                          -- free for all: who draws. Teams: who draws for red
  drawer2_id    uuid,                          -- teams: who draws for blue
  options       int[] not null default '{}',   -- the three words to pick from
  word_id       int,
  used          int[] not null default '{}',
  wins          int[] not null default '{0,0}',
  guesses       jsonb not null default '[]',   -- the latest guesses, oldest first
  guess_no      int not null default 0,
  starts_at     timestamptz,
  ends_at       timestamptz,
  phase_ends_at timestamptz,
  result        jsonb,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table draw.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references draw.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  team      int not null default 0,            -- 0 red, 1 blue
  in_game   boolean not null default false,
  score     int not null default 0,            -- teams: the rounds their team has won
  gain      int not null default 0,
  draws     int not null default 0,            -- times they've drawn this game
  got_ms    int,                               -- how long it took them to get this word
  has_left  boolean not null default false,
  skipped   boolean not null default false,    -- away, and the host went on without them
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on draw.players (room_id);

-- The picture so far: one row for each side. (Lines also go phone to phone directly; this is the copy phones fall back on.)
create table draw.art (
  room_id uuid not null references draw.rooms(id) on delete cascade,
  side    int not null,
  turn_no int not null,
  strokes jsonb not null default '[]',
  primary key (room_id, side)
);

drop table if exists public.draw_pings;
create table public.draw_pings (room_id uuid primary key, version bigint not null);
alter table public.draw_pings enable row level security;
create policy "anyone can read pings" on public.draw_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.draw_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create or replace function draw.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function draw.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function draw.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function draw.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update draw.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.draw_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function draw.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from draw.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function draw.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from draw.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function draw.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from draw.players where room_id = rid and not has_left and draw.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update draw.rooms set host_id = nh where id = rid; end if;
end $$;

-- "The Snow-Man!" and "snowman" are the same answer
create or replace function draw.norm(t text) returns text language sql immutable as $$
  select regexp_replace(regexp_replace(regexp_replace(translate(lower(btrim(coalesce(t, ''))), 'áàâäãéèêëíìîïóòôöõúùûüñç', 'aaaaaeeeeiiiiooooouuuunc'),
    '^(a|an|the)\s+', ''), '&', 'and', 'g'), '[^a-z0-9]', '', 'g')
$$;

-- how many letters you'd have to change, add, drop or swap
create or replace function draw.dist(a text, b text) returns int language plpgsql immutable as $$
declare p2 int[]; p1 int[]; c int[]; i int; j int; cost int; la int := length(a); lb int := length(b);
begin
  if abs(la - lb) > 3 then return 9; end if;
  p1 := array(select g from generate_series(0, lb) g);
  for i in 1..la loop
    c := array[i];
    for j in 1..lb loop
      cost := case when substr(a, i, 1) = substr(b, j, 1) then 0 else 1 end;
      c[j + 1] := least(p1[j + 1] + 1, c[j] + 1, p1[j] + cost);
      if i > 1 and j > 1 and substr(a, i, 1) = substr(b, j - 1, 1) and substr(a, i - 1, 1) = substr(b, j, 1) then c[j + 1] := least(c[j + 1], p2[j - 1] + 1); end if;
    end loop;
    p2 := p1; p1 := c;
  end loop;
  return p1[lb + 1];
end $$;

-- 2 = right, 1 = close, 0 = no. Small typos count in longer words, unless the "typo" is a different word from the list (clown is not crown).
create or replace function draw.judge(guess text, wid int) returns int language plpgsql stable as $$
declare g text := draw.norm(guess); a text; d int; best int := 0; known boolean;
begin
  if g = '' then return 0; end if;
  for a in select draw.norm(x) from draw.words, unnest(string_to_array(w, '|')) x where id = wid loop
    if g = a or g = a || 's' or g || 's' = a or g = a || 'es' then return 2; end if;
    d := draw.dist(g, a);
    if (length(a) >= 6 and d <= 1) or (length(a) >= 9 and d <= 2) then
      if known is null then known := exists (select 1 from draw.words, unnest(string_to_array(w, '|')) x where id <> wid and draw.norm(x) in (g, g || 's')); end if;
      if not known then return 2; end if;
    end if;
    if (length(a) >= 4 and d <= 1) or (length(a) >= 6 and d <= 2) or (length(a) >= 4 and length(g) > length(a) and position(a in g) > 0) then best := 1; end if;
  end loop;
  return best;
end $$;

-- s _ _ _ m a _: one letter at half time, another with a quarter of the time left
create or replace function draw.mask(rm draw.rooms) returns text language plpgsql stable as $$
declare t text; n int := 0; spots int[]; i int; o text := ''; ch text; gone numeric;
begin
  select split_part(w, '|', 1) into t from draw.words where id = rm.word_id;
  if t is null then return null; end if;
  spots := array(select g from generate_series(1, length(t)) g where substr(t, g, 1) ~ '[a-zA-Z0-9]' order by md5(rm.id::text || rm.turn_no || ':' || g));
  gone := extract(epoch from (now() - rm.starts_at)) / rm.secs;
  if gone >= 0.5 and cardinality(spots) >= 4 then n := 1; end if;
  if gone >= 0.75 and cardinality(spots) >= 6 then n := 2; end if;
  for i in 1..length(t) loop
    ch := substr(t, i, 1);
    o := o || case when ch !~ '[a-zA-Z0-9]' then ch when i = any (spots[1:n]) then ch else '_' end;
  end loop;
  return o;
end $$;
