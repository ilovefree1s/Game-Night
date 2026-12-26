-- Inkception: draw it, guess it, draw the guess. For 2 to 6 players, everyone on their own phone.
-- Server-side rules for Supabase (Postgres). Rebuilt to follow the Inkception game in Secret Ink.
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
--
-- One secret word, one chain, once round the table. The first player draws the word. The next sees only
-- that drawing and writes what they think it is. The next draws that guess. And so on, one player at a time,
-- each on their own phone. Then the whole chain is shown next to the word it started as.

drop schema if exists inkc cascade;
create schema inkc;

create table inkc.prompts (
  id   int primary key,
  text text not null
);

create table inkc.rooms (
  id         uuid primary key default gen_random_uuid(),
  code       text unique not null,
  host_id    uuid,
  phase      text not null default 'lobby',     -- lobby | play | reveal
  round_no   int not null default 0,
  prompt     text,                              -- the secret word; only the first player is sent it until the reveal
  turn_order uuid[] not null default '{}',      -- who goes when, shuffled
  step       int not null default 0,            -- even steps draw, odd steps guess
  turn_at    timestamptz,
  used       int[] not null default '{}',
  version    bigint not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table inkc.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references inkc.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on inkc.players (room_id);

-- One link of the chain: a drawing (a list of strokes) or a guess.
create table inkc.entries (
  room_id   uuid not null references inkc.rooms(id) on delete cascade,
  round_no  int not null,
  step      int not null,
  player_id uuid,
  drawing   jsonb,
  guess     text,
  primary key (room_id, round_no, step)
);

drop table if exists public.inkc_pings;
create table public.inkc_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.inkc_pings enable row level security;
create policy "anyone can read pings" on public.inkc_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.inkc_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function inkc.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function inkc.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function inkc.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update inkc.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.inkc_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function inkc.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from inkc.rooms where code = c);
  end loop;
  return c;
end $$;

create function inkc.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from inkc.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function inkc.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from inkc.players
   where room_id = rid and not has_left and inkc.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update inkc.rooms set host_id = nh where id = rid; end if;
end $$;

-- ---------------------------------------------------------------- game flow

-- The player whose turn it is.
create function inkc.turn_of(rm inkc.rooms) returns uuid language sql immutable as $$
  select case when rm.phase = 'play' then rm.turn_order[rm.step + 1] end
$$;

-- After a turn (or a skipped player): on to the next player, or the reveal when everyone has had a go.
create function inkc.settle(rid uuid) returns void language plpgsql as $$
declare rm inkc.rooms;
begin
  select * into rm from inkc.rooms where id = rid;
  if rm.step >= cardinality(rm.turn_order) then
    update inkc.rooms set phase = 'reveal', turn_at = null where id = rid;
  else
    update inkc.rooms set turn_at = now() where id = rid;
  end if;
end $$;

-- Takes a player out of the chain; whoever is next does that step instead.
create function inkc.drop_player(rid uuid, pid uuid) returns void language plpgsql as $$
begin
  update inkc.rooms set turn_order = array_remove(turn_order, pid) where id = rid;
  update inkc.players set in_game = false where id = pid;
  perform inkc.settle(rid);
end $$;

create function inkc.tick(rid uuid) returns void language plpgsql as $$
declare
  rm inkc.rooms;
  tp inkc.players;
  changed boolean := false;
begin
  select * into rm from inkc.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from inkc.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform inkc.pick_host(rid);
    if (select host_id from inkc.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' then
    select * into tp from inkc.players where id = inkc.turn_of(rm);
    -- Whoever's turn it is has walked away: the chain carries on without them.
    if tp.id is null or tp.has_left or tp.last_seen < now() - interval '45 seconds' then
      perform inkc.drop_player(rid, rm.turn_order[rm.step + 1]);
      changed := true;
    end if;
  end if;
  if changed then perform inkc.bump(rid); end if;
end $$;

create function inkc.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm inkc.rooms;
begin
  select * into rm from inkc.rooms where id = rid;
  return jsonb_build_object(
    'now', inkc.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'round_no', rm.round_no, 'step', rm.step, 'steps_total', cardinality(rm.turn_order),
      'turn_id', inkc.turn_of(rm), 'order', to_jsonb(rm.turn_order),
      'prompt', case when rm.phase = 'reveal' then rm.prompt end),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game,
        'connected', inkc.connected(p.last_seen)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from inkc.players p where p.room_id = rid and (not p.has_left or p.in_game)));
end $$;

create function inkc.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from inkc.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from inkc.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from inkc.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from inkc.rooms where id = rid for update skip locked;
  if found then update inkc.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.inkc_current_lobby() returns jsonb
language sql stable security definer set search_path = inkc, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from inkc.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from inkc.players where room_id = r.id and not has_left))
  from inkc.rooms r
  where exists (select 1 from inkc.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.inkc_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.inkc_pings where room_id in
    (select id from inkc.rooms where updated_at < now() - interval '12 hours');
  delete from inkc.rooms where updated_at < now() - interval '12 hours';
  insert into inkc.rooms (code) values (inkc.gen_code()) returning id into rid;
  insert into inkc.players (room_id, token, nickname, slot)
    values (rid, p_token, inkc.clean_nick(rid, p_nickname), 0) returning id into pid;
  update inkc.rooms set host_id = pid where id = rid;
  perform inkc.bump(rid);
  return inkc.state(rid, pid);
end $$;

create or replace function public.inkc_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare
  rm inkc.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from inkc.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from inkc.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update inkc.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from inkc.players where room_id = rm.id and not has_left;
    if n >= 10 then raise exception 'That lobby is full.'; end if;
    select min(g) into s from generate_series(0, 9) g
     where g not in (select slot from inkc.players where room_id = rm.id and (not has_left or in_game));
    insert into inkc.players (room_id, token, nickname, slot)
      values (rm.id, p_token, inkc.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform inkc.bump(rm.id);
  return inkc.state(rm.id, pid);
end $$;

create or replace function public.inkc_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record;
begin
  a := inkc.auth(p_code, p_token);
  perform inkc.tick(a.rid);
  return inkc.state(a.rid, a.pid);
end $$;

create or replace function public.inkc_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid for update;
  update inkc.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform inkc.pick_host(a.rid); end if;
  perform inkc.bump(a.rid);
  perform inkc.tick(a.rid);
end $$;

-- Shuffles the order, picks one secret word, and hands it to the first player.
create or replace function public.inkc_start_round(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare
  a record;
  rm inkc.rooms;
  cnt int;
  wid int;
  ord uuid[];
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start.'; end if;
  if rm.phase = 'play' then return inkc.state(a.rid, a.pid); end if;
  select count(*) into cnt from inkc.players where room_id = a.rid and not has_left and inkc.connected(last_seen);
  if cnt < 2 then raise exception 'You need at least 2 players.'; end if;

  -- up to 6 in a chain, like the original; anyone past that watches this one
  select array_agg(id order by random()) into ord from (
    select id from inkc.players
     where room_id = a.rid and not has_left and inkc.connected(last_seen) order by joined_at, id limit 6) x;
  update inkc.players set in_game = (id = any (ord)) where room_id = a.rid;

  select id into wid from inkc.prompts where id <> all (rm.used) order by random() limit 1;
  if wid is null then
    rm.used := '{}';
    select id into wid from inkc.prompts order by random() limit 1;
  end if;
  if wid is null then raise exception 'The word list is empty. Run the install script again.'; end if;

  delete from inkc.entries where room_id = a.rid;
  update inkc.rooms set phase = 'play', round_no = round_no + 1, step = 0, turn_order = ord, turn_at = now(),
    prompt = (select text from inkc.prompts where id = wid), used = rm.used || wid where id = a.rid;
  perform inkc.bump(a.rid);
  return inkc.state(a.rid, a.pid);
end $$;

-- What I have to work from on my turn: the secret word, the last guess to draw, or the last drawing to guess.
-- Nobody else is sent anything until the reveal.
create or replace function public.inkc_get_task(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare
  a record;
  rm inkc.rooms;
  prev inkc.entries;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid;
  if rm.phase <> 'play' or inkc.turn_of(rm) is distinct from a.pid then return null; end if;
  if rm.step > 0 then
    select * into prev from inkc.entries where room_id = a.rid and round_no = rm.round_no and step = rm.step - 1;
  end if;
  return jsonb_build_object(
    'round_no', rm.round_no, 'step', rm.step,
    'kind', case when rm.step % 2 = 0 then 'draw' else 'guess' end,
    'word', case when rm.step = 0 then rm.prompt when rm.step % 2 = 0 then prev.guess end,
    'drawing', case when rm.step % 2 = 1 then prev.drawing end,
    'from', (select nickname from inkc.players where id = prev.player_id),
    'last', rm.step = cardinality(rm.turn_order) - 1);
end $$;

-- Hand in my drawing or my guess, and pass the chain on.
create or replace function public.inkc_submit(p_code text, p_token uuid, p_step int,
                                              p_drawing jsonb default null, p_guess text default null) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare
  a record;
  rm inkc.rooms;
  g text;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid for update;
  if rm.phase <> 'play' or p_step is distinct from rm.step then return inkc.state(a.rid, a.pid); end if;
  if inkc.turn_of(rm) is distinct from a.pid then raise exception 'It is not your turn.'; end if;
  if rm.step % 2 = 0 then
    if p_drawing is null or jsonb_typeof(p_drawing) <> 'array' or jsonb_array_length(p_drawing) = 0 then
      raise exception 'Draw something first.';
    end if;
    if octet_length(p_drawing::text) > 150000 then raise exception 'That drawing is too big. Undo a few strokes.'; end if;
    insert into inkc.entries (room_id, round_no, step, player_id, drawing) values (a.rid, rm.round_no, rm.step, a.pid, p_drawing);
  else
    g := left(btrim(regexp_replace(coalesce(p_guess, ''), '\s+', ' ', 'g')), 40);
    if g = '' then raise exception 'Type your best guess first.'; end if;
    insert into inkc.entries (room_id, round_no, step, player_id, guess) values (a.rid, rm.round_no, rm.step, a.pid, g);
  end if;
  update inkc.rooms set step = step + 1 where id = a.rid;
  perform inkc.settle(a.rid);
  perform inkc.bump(a.rid);
  return inkc.state(a.rid, a.pid);
end $$;

-- Host skips whoever's turn it is (they've wandered off). The next player does that step instead.
create or replace function public.inkc_skip(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can skip a player.'; end if;
  if rm.phase = 'play' then
    perform inkc.drop_player(a.rid, rm.turn_order[rm.step + 1]);
    perform inkc.bump(a.rid);
  end if;
  return inkc.state(a.rid, a.pid);
end $$;

-- The whole chain, once it is finished.
create or replace function public.inkc_get_chain(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid;
  if rm.phase <> 'reveal' then return null; end if;
  return jsonb_build_object(
    'round_no', rm.round_no, 'prompt', rm.prompt,
    'entries', (select coalesce(jsonb_agg(jsonb_build_object(
                  'step', e.step, 'player_id', e.player_id, 'drawing', e.drawing, 'guess', e.guess) order by e.step), '[]'::jsonb)
                  from inkc.entries e where e.room_id = a.rid and e.round_no = rm.round_no));
end $$;

create or replace function public.inkc_back_to_lobby(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  update inkc.players set in_game = false where room_id = a.rid;
  update inkc.rooms set phase = 'lobby', turn_order = '{}', step = 0, turn_at = null where id = a.rid;
  perform inkc.bump(a.rid);
  return inkc.state(a.rid, a.pid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema inkc from anon, authenticated;
    grant select on public.inkc_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'inkc\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
-- Inkception: the secret words, the same 60 as in Secret Ink. To add your own, add rows with new ids and run this again.
insert into inkc.prompts (id, text) values
(1, 'Cactus'),
(2, 'A cat on a skateboard'),
(3, 'Pirate ship'),
(4, 'Melting snowman'),
(5, 'Giraffe in a car'),
(6, 'Birthday cake'),
(7, 'Robot walking a dog'),
(8, 'Volcano'),
(9, 'Hot air balloon'),
(10, 'Octopus playing drums'),
(11, 'Haunted house'),
(12, 'Astronaut eating pizza'),
(13, 'Lighthouse'),
(14, 'Dragon'),
(15, 'Penguin on a surfboard'),
(16, 'Treasure map'),
(17, 'Unicorn'),
(18, 'Flying toaster'),
(19, 'Wizard'),
(20, 'Dinosaur riding a bike'),
(21, 'Campfire'),
(22, 'Submarine'),
(23, 'Elephant in a bathtub'),
(24, 'Roller coaster'),
(25, 'Frog king'),
(26, 'Rocket'),
(27, 'Mermaid'),
(28, 'Snake wearing a hat'),
(29, 'Windmill'),
(30, 'Shark with sunglasses'),
(31, 'Tractor'),
(32, 'Ghost'),
(33, 'Monkey juggling'),
(34, 'Ice cream truck'),
(35, 'Owl reading a book'),
(36, 'Sandcastle'),
(37, 'Helicopter'),
(38, 'Cow on the moon'),
(39, 'Tent'),
(40, 'Bear on a tightrope'),
(41, 'Skeleton dancing'),
(42, 'Scarecrow'),
(43, 'Turtle race'),
(44, 'Waterfall'),
(45, 'Chef with a flaming pan'),
(46, 'Ninja'),
(47, 'Cactus in a cowboy hat'),
(48, 'Piano'),
(49, 'Duck detective'),
(50, 'Volcano birthday party'),
(51, 'Spaceship'),
(52, 'Snail delivering mail'),
(53, 'Castle'),
(54, 'Bee in a raincoat'),
(55, 'Lion at the dentist'),
(56, 'Sunflower'),
(57, 'Rabbit magician'),
(58, 'Train'),
(59, 'Crab playing guitar'),
(60, 'Zombie gardener')
on conflict (id) do update set text = excluded.text;
-- Inkception: everyone watches the drawing as it is made. Safe to run more than once.
-- The drawer's phone saves its picture-so-far here every second or so; other phones read it back.
-- (When realtime is available the strokes also travel phone to phone directly, which is smoother.
-- This copy is what a phone falls back on, and what it shows if it joins part-way through.)

alter table inkc.rooms add column if not exists live jsonb;
alter table inkc.rooms add column if not exists live_round int;
alter table inkc.rooms add column if not exists live_step int;

-- The drawer saves the picture so far. Only the player whose turn it is can, and only on a drawing step.
create or replace function public.inkc_live(p_code text, p_token uuid, p_step int, p_drawing jsonb) returns void
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid;
  if rm.phase <> 'play' or p_step is distinct from rm.step or rm.step % 2 <> 0
     or inkc.turn_of(rm) is distinct from a.pid then return; end if;
  if p_drawing is null or jsonb_typeof(p_drawing) <> 'array' or octet_length(p_drawing::text) > 150000 then return; end if;
  update inkc.rooms set live = p_drawing, live_round = rm.round_no, live_step = rm.step where id = a.rid;
end $$;

-- The latest drawing of this chain: the one being made now, or the one being guessed.
create or replace function public.inkc_get_live(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid;
  if rm.phase <> 'play' or rm.live_round is distinct from rm.round_no then return null; end if;
  return jsonb_build_object('round_no', rm.round_no, 'step', rm.live_step, 'drawing', rm.live);
end $$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'inkc\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
