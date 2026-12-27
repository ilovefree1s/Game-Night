-- Dial It In: a clue-giving party game for 3 to 12 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- One player sees a hidden spot on a scale between two opposites and gives a clue. Everyone else dials in where they
-- think it is on their own phone: 4, 3 or 2 points by how close. The clue giver gets 1 for each person who scored.

drop schema if exists dial cascade;
create schema dial;

create table dial.scales (
  id  int primary key,
  ask text not null default '', -- "Name an accident": the clue is an answer to this
  l   text not null,
  r   text not null
);

create table dial.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',  -- lobby | clue | dial | reveal | over
  turns         int not null default 1,         -- clues each player gives
  timed         boolean not null default true,  -- 60 seconds for a clue, 45 to dial
  round_no      int not null default 0,
  queue         uuid[] not null default '{}',   -- who gives the clue, round by round
  giver_id      uuid,
  scale_id      int,
  swapped       boolean not null default false, -- the giver has used their one different scale
  target        int,                            -- 0 to 100, hidden from everyone but the giver until the reveal
  clue          text,
  used          int[] not null default '{}',
  revealed_at   timestamptz,
  phase_ends_at timestamptz,
  result        jsonb,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table dial.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references dial.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  score     int not null default 0,
  spot      numeric,                            -- where they pointed this round, 0 to 100
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on dial.players (room_id);

drop table if exists public.dial_pings;
create table public.dial_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.dial_pings enable row level security;
create policy "anyone can read pings" on public.dial_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.dial_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function dial.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function dial.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function dial.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update dial.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.dial_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function dial.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from dial.rooms where code = c);
  end loop;
  return c;
end $$;

create function dial.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from dial.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function dial.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from dial.players
   where room_id = rid and not has_left and dial.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update dial.rooms set host_id = nh where id = rid; end if;
end $$;

-- ---------------------------------------------------------------- game flow

create function dial.new_scale(rid uuid) returns void language plpgsql as $$
declare rm dial.rooms; sid int;
begin
  select * into rm from dial.rooms where id = rid;
  select id into sid from dial.scales where id <> all (rm.used) order by random() limit 1;
  if sid is null then                                  -- been through them all: start again
    rm.used := '{}';
    select id into sid from dial.scales where id is distinct from rm.scale_id order by random() limit 1;
  end if;
  if sid is null then raise exception 'No scales are loaded. Run the scales SQL.'; end if;
  update dial.rooms set scale_id = sid, used = rm.used || sid, target = 4 + floor(random() * 93)::int where id = rid;
end $$;

create function dial.next_round(rid uuid) returns void language plpgsql as $$
declare rm dial.rooms; q uuid[]; who uuid; pos int;
begin
  select * into rm from dial.rooms where id = rid;
  q := rm.queue; pos := rm.round_no + 1;
  -- anyone who joined along the way is in from here on, and gets their turns at the end
  for who in select id from dial.players where room_id = rid and not in_game and not has_left and dial.connected(last_seen) order by joined_at loop
    update dial.players set in_game = true where id = who;
    q := q || array_fill(who, array[rm.turns]);
  end loop;
  update dial.players set spot = null where room_id = rid;
  -- skip the turn of anyone who has gone
  while pos <= coalesce(array_length(q, 1), 0)
    and not exists (select 1 from dial.players where id = q[pos] and not has_left and dial.connected(last_seen)) loop
    q := q[1:pos - 1] || q[pos + 1:];
  end loop;
  if pos > coalesce(array_length(q, 1), 0) then
    update dial.rooms set phase = 'over', queue = q, giver_id = null, phase_ends_at = null, result = null where id = rid;
    return;
  end if;
  update dial.rooms set phase = 'clue', round_no = pos, queue = q, giver_id = q[pos], swapped = false, clue = null,
    result = null, revealed_at = null, phase_ends_at = case when timed then now() + interval '60 seconds' end where id = rid;
  perform dial.new_scale(rid);
end $$;

-- Open the dial: 4 points within 3.5 of the middle of the spot, 3 within 9, 2 within 15. Same zones the phones draw.
create function dial.resolve(rid uuid) returns void language plpgsql as $$
declare rm dial.rooms; rows jsonb; n int; hits int; g int;
begin
  select * into rm from dial.rooms where id = rid;
  if rm.clue is null then                              -- no clue came: nobody scores
    update dial.rooms set phase = 'reveal', revealed_at = now(), phase_ends_at = now() + interval '5 seconds',
      result = jsonb_build_object('skipped', true, 'rows', '[]'::jsonb, 'giver', 0) where id = rid;
    return;
  end if;
  with p as (
    select id, spot, joined_at, abs(spot - rm.target) as off,
      case when abs(spot - rm.target) <= 3.5 then 4 when abs(spot - rm.target) <= 9 then 3
           when abs(spot - rm.target) <= 15 then 2 else 0 end as pts
      from dial.players where room_id = rid and in_game and spot is not null and id is distinct from rm.giver_id
  ), up as (
    update dial.players d set score = d.score + p.pts from p where d.id = p.id returning d.id
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'spot', spot, 'pts', pts) order by off, joined_at), '[]'::jsonb),
         count(*), count(*) filter (where pts > 0) into rows, n, hits from p;
  g := hits;
  update dial.players set score = score + g where id = rm.giver_id;
  update dial.rooms set phase = 'reveal', revealed_at = now(),
    phase_ends_at = case when timed then now() + make_interval(secs => 11 + 0.5 * n) end,
    result = jsonb_build_object('skipped', false, 'rows', rows, 'giver', g) where id = rid;
end $$;

-- Timers and housekeeping, run on the server clock whenever any phone checks in.
create function dial.tick(rid uuid) returns void language plpgsql as $$
declare rm dial.rooms; changed boolean := false;
begin
  select * into rm from dial.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from dial.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform dial.pick_host(rid);
    if (select host_id from dial.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'clue' then
    -- a second and a half of slack lets a last-moment clue arrive. If the giver has gone, move on.
    if now() > rm.phase_ends_at + interval '1.5 seconds' or not exists (
         select 1 from dial.players where id = rm.giver_id and not has_left and last_seen > now() - interval '25 seconds') then
      perform dial.resolve(rid); changed := true;
    end if;
  elsif rm.phase = 'dial' then
    if now() > rm.phase_ends_at + interval '1.5 seconds' or not exists (
         select 1 from dial.players where room_id = rid and in_game and not has_left and spot is null
            and id is distinct from rm.giver_id and dial.connected(last_seen)) then
      perform dial.resolve(rid); changed := true;
    end if;
  elsif rm.phase = 'reveal' and now() >= rm.phase_ends_at then
    perform dial.next_round(rid); changed := true;
  end if;
  if changed then perform dial.bump(rid); end if;
end $$;

create function dial.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm dial.rooms; sc dial.scales; live boolean;
begin
  select * into rm from dial.rooms where id = rid;
  select * into sc from dial.scales where id = rm.scale_id;
  live := rm.phase in ('clue', 'dial', 'reveal');
  return jsonb_build_object(
    'now', dial.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'turns', rm.turns, 'timed', rm.timed, 'round_no', rm.round_no, 'rounds', coalesce(array_length(rm.queue, 1), 0),
      'giver_id', rm.giver_id, 'swapped', rm.swapped,
      'ask', case when live then sc.ask end, 'l', case when live then sc.l end, 'r', case when live then sc.r end,
      'clue', case when live then rm.clue end,
      'target', case when rm.phase = 'reveal' or (live and rm.giver_id = pid) then rm.target end,
      'phase_ends_at', dial.ms(rm.phase_ends_at), 'revealed_at', dial.ms(rm.revealed_at),
      'result', case when rm.phase = 'reveal' then rm.result end),
    'my_spot', (select spot from dial.players where id = pid),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game, 'score', p.score,
        'locked', p.spot is not null, 'connected', dial.connected(p.last_seen)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from dial.players p where p.room_id = rid and (not p.has_left or (p.in_game and p.score > 0 and rm.phase <> 'lobby'))));
end $$;

create function dial.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from dial.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from dial.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from dial.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from dial.rooms where id = rid for update skip locked;
  if found then update dial.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.dial_current_lobby() returns jsonb
language sql stable security definer set search_path = dial, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from dial.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from dial.players where room_id = r.id and not has_left))
  from dial.rooms r
  where exists (select 1 from dial.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.dial_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dial, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.dial_pings where room_id in
    (select id from dial.rooms where updated_at < now() - interval '12 hours');
  delete from dial.rooms where updated_at < now() - interval '12 hours';
  insert into dial.rooms (code) values (dial.gen_code()) returning id into rid;
  insert into dial.players (room_id, token, nickname, slot)
    values (rid, p_token, dial.clean_nick(rid, p_nickname), 0) returning id into pid;
  update dial.rooms set host_id = pid where id = rid;
  perform dial.bump(rid);
  return dial.state(rid, pid);
end $$;

create or replace function public.dial_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dial, public, pg_temp as $$
declare
  rm dial.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from dial.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from dial.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update dial.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from dial.players where room_id = rm.id and not has_left;
    if n >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g
     where g not in (select slot from dial.players where room_id = rm.id and (not has_left or in_game));
    insert into dial.players (room_id, token, nickname, slot)
      values (rm.id, p_token, dial.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform dial.bump(rm.id);
  return dial.state(rm.id, pid);
end $$;

create or replace function public.dial_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dial, public, pg_temp as $$
declare a record;
begin
  a := dial.auth(p_code, p_token);
  perform dial.tick(a.rid);
  return dial.state(a.rid, a.pid);
end $$;

-- Host options. Any argument left null keeps its current value.
create or replace function public.dial_set_options(p_code text, p_token uuid, p_turns int default null, p_timed boolean default null) returns jsonb
language plpgsql security definer set search_path = dial, public, pg_temp as $$
declare a record; rm dial.rooms;
begin
  a := dial.auth(p_code, p_token);
  select * into rm from dial.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update dial.rooms set turns = case when p_turns in (1, 2, 3) then p_turns else turns end,
    timed = coalesce(p_timed, timed) where id = a.rid;
  perform dial.bump(a.rid);
  return dial.state(a.rid, a.pid);
end $$;

create or replace function public.dial_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dial, public, pg_temp as $$
declare a record; rm dial.rooms; n int; q uuid[]; one uuid[];
begin
  a := dial.auth(p_code, p_token);
  select * into rm from dial.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return dial.state(a.rid, a.pid); end if;
  select count(*), array_agg(id order by random()) into n, one from dial.players
   where room_id = a.rid and not has_left and dial.connected(last_seen);
  if n < 3 then raise exception 'You need at least 3 players to start.'; end if;
  q := one;
  for i in 2 .. rm.turns loop q := q || one; end loop;
  update dial.players set in_game = (id = any (one)), score = 0, spot = null where room_id = a.rid;
  update dial.rooms set round_no = 0, queue = q where id = a.rid;
  perform dial.next_round(a.rid);
  perform dial.bump(a.rid);
  return dial.state(a.rid, a.pid);
end $$;

-- The clue giver can trade their scale for a different one, once a turn.
create or replace function public.dial_swap(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dial, public, pg_temp as $$
declare a record; rm dial.rooms;
begin
  a := dial.auth(p_code, p_token);
  select * into rm from dial.rooms where id = a.rid for update;
  if rm.phase = 'clue' and rm.giver_id = a.pid and not rm.swapped then
    perform dial.new_scale(a.rid);
    update dial.rooms set swapped = true where id = a.rid;
    perform dial.bump(a.rid);
  end if;
  return dial.state(a.rid, a.pid);
end $$;

create or replace function public.dial_clue(p_code text, p_token uuid, p_clue text, p_round int) returns jsonb
language plpgsql security definer set search_path = dial, public, pg_temp as $$
declare a record; rm dial.rooms; c text := left(btrim(regexp_replace(coalesce(p_clue, ''), '\s+', ' ', 'g')), 40);
begin
  a := dial.auth(p_code, p_token);
  select * into rm from dial.rooms where id = a.rid for update;
  if rm.phase <> 'clue' or rm.round_no <> p_round then return dial.state(a.rid, a.pid); end if;
  if rm.giver_id is distinct from a.pid then raise exception 'It''s not your turn to give the clue.'; end if;
  if c = '' then raise exception 'Type a clue first.'; end if;
  update dial.rooms set phase = 'dial', clue = c, phase_ends_at = case when timed then now() + interval '45 seconds' end where id = a.rid;
  perform dial.bump(a.rid);
  return dial.state(a.rid, a.pid);
end $$;

create or replace function public.dial_lock(p_code text, p_token uuid, p_spot numeric, p_round int) returns jsonb
language plpgsql security definer set search_path = dial, public, pg_temp as $$
declare a record; rm dial.rooms; me dial.players;
begin
  a := dial.auth(p_code, p_token);
  select * into rm from dial.rooms where id = a.rid for update;
  select * into me from dial.players where id = a.pid;
  if rm.phase = 'dial' and rm.round_no = p_round and me.in_game and me.spot is null and a.pid is distinct from rm.giver_id and p_spot is not null then
    update dial.players set spot = round(least(100, greatest(0, p_spot)), 1) where id = a.pid;
    perform dial.bump(a.rid);
    perform dial.tick(a.rid);
  end if;
  return dial.state(a.rid, a.pid);
end $$;

-- Host moves things along: skip a clue that isn't coming, open the dial without the stragglers, or start the next round.
create or replace function public.dial_next(p_code text, p_token uuid, p_round int, p_phase text) returns jsonb
language plpgsql security definer set search_path = dial, public, pg_temp as $$
declare a record; rm dial.rooms;
begin
  a := dial.auth(p_code, p_token);
  select * into rm from dial.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  if rm.round_no = p_round and rm.phase = p_phase then
    if rm.phase in ('clue', 'dial') then perform dial.resolve(a.rid); perform dial.bump(a.rid);
    elsif rm.phase = 'reveal' then perform dial.next_round(a.rid); perform dial.bump(a.rid); end if;
  end if;
  return dial.state(a.rid, a.pid);
end $$;

create or replace function public.dial_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dial, public, pg_temp as $$
declare a record; rm dial.rooms;
begin
  a := dial.auth(p_code, p_token);
  select * into rm from dial.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase = 'over' then
    update dial.players set in_game = false, score = 0, spot = null where room_id = a.rid;
    update dial.rooms set phase = 'lobby', round_no = 0, queue = '{}', giver_id = null, scale_id = null, target = null,
      clue = null, result = null, phase_ends_at = null where id = a.rid;
    perform dial.bump(a.rid);
  end if;
  return dial.state(a.rid, a.pid);
end $$;

create or replace function public.dial_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = dial, public, pg_temp as $$
declare a record; rm dial.rooms;
begin
  a := dial.auth(p_code, p_token);
  select * into rm from dial.rooms where id = a.rid for update;
  update dial.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform dial.pick_host(a.rid); end if;
  perform dial.bump(a.rid);
  perform dial.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema dial from anon, authenticated;
    grant select on public.dial_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'dial\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

-- Dial It In cards: a question to answer, and what the two ends of the dial are.
insert into dial.scales (id, ask, l, r) values
(1,'Name an accident','Paper cut','8-car pile-up'),
(2,'Name something that hurts','Stubbed toe','Giving birth to twins'),
(3,'Name an injury','Hangnail','Chainsaw to the leg'),
(4,'Name a reason to call 911','Cat in a tree','Bank robbery'),
(5,'Name a crime','Jaywalking','Stealing a helicopter'),
(6,'Name something you''d go to jail for','Parking ticket','Robbing Fort Knox'),
(7,'Name a disaster','Burnt toast','Asteroid'),
(8,'Name a bad day at work','Out of coffee','Building burned down'),
(9,'Name a way to get fired','Five minutes late','Punched the boss'),
(10,'Name a lie','"I love your haircut"','"I''m single"'),
(11,'Name something you''d apologize for','Bumped your elbow','Ran over your dog'),
(12,'Name a reason to break up','Chews too loud','Has a secret family'),
(13,'Name a red flag','Late to dinner','Shows up with an axe'),
(14,'Name something in someone''s trunk','Spare tire','A body'),
(15,'Name something in the fridge','Old ketchup','A human head'),
(16,'Name something you''d find in your bed','Cookie crumbs','A bear'),
(17,'Name something you''d find in your soup','Extra noodle','Somebody''s tooth'),
(18,'Name something you''d step on','Bubble wrap','Land mine'),
(19,'Name a noise at 3 a.m.','Fridge humming','Chainsaw'),
(20,'Name something loud','Mouse sneezing','Rocket launch'),
(21,'Name a smell','Fresh cookies','Dead skunk'),
(22,'Name something sticky','Post-it note','Superglue'),
(23,'Name something gross','Lint','Gas station toilet'),
(24,'Name something you''d never touch','Doorknob','Used diaper'),
(25,'Name something slippery','Wet grass','Greased pig'),
(26,'Name something hot','Warm bath','The sun'),
(27,'Name something cold','Cool side of the pillow','Naked in Antarctica'),
(28,'Name something heavy','Potato chip','Cruise ship'),
(29,'Name something big','Grain of rice','Mount Everest'),
(30,'Name something fast','Snail','Lightning bolt'),
(31,'Name something old','Yesterday''s newspaper','Dinosaur bones'),
(32,'Name something expensive','Pack of gum','Private island'),
(33,'Name something you''d buy','Penny candy','A football team'),
(34,'Name something breakable','Bowling ball','Egg in a hurricane'),
(35,'Name something sharp','Butter knife','Samurai sword'),
(36,'Name something dangerous','Pillow fight','Juggling dynamite'),
(37,'Name something you''d do on a dare','Eat a pickle','Kiss a cobra'),
(38,'Name something scary','A ladybug','A clown in your closet'),
(39,'Name an animal you''d fight','Hamster','Grizzly bear'),
(40,'Name an animal','Bunny','T. rex'),
(41,'Name a pet','Goldfish','Tiger'),
(42,'Name something that bites','Puppy','Great white shark'),
(43,'Name something that could kill you','Marshmallow','Shark with a gun'),
(44,'Name a bug','Butterfly','Tarantula on your face'),
(45,'Name a weapon','Pool noodle','Nuclear bomb'),
(46,'Name something in a bar fight','Mean look','Chair over the head'),
(47,'Name someone you''d fight','A toddler','A gorilla'),
(48,'Name a villain','Kid who won''t share','Guy who blows up planets'),
(49,'Name someone you''d let babysit','Mary Poppins','Escaped convict'),
(50,'Name someone you''d want as a neighbor','Baker with extra pies','Drummer with no job'),
(51,'Name a roommate','Bakes you cookies','Eats your toothpaste'),
(52,'Name a job','Mattress tester','Shark dentist'),
(53,'Name a job for a kid','Walking dogs','Brain surgeon'),
(54,'Name a job that pays','Paper route','Movie star'),
(55,'Name a stressful job','Petting puppies','Bomb squad'),
(56,'Name something to do on a Saturday','Watching paint dry','Skydiving naked'),
(57,'Name a party','Tea with Grandma','Vegas bachelor party'),
(58,'Name a night out','In bed by 8','Woke up in Mexico'),
(59,'Name a hangover','One light beer','Woke up with a tattoo'),
(60,'Name a drink','Juice box','Moonshine'),
(61,'Name a spicy food','Plain oatmeal','Swallowed a volcano'),
(62,'Name something you''d eat','Birthday cake','Roadkill'),
(63,'Name a meal','One cracker','Whole Thanksgiving turkey'),
(64,'Name a snack','Carrot stick','Deep-fried butter'),
(65,'Name a pizza topping','Pepperoni','Toenails'),
(66,'Name an ice cream flavor','Chocolate','Tuna'),
(67,'Name something at a buffet','Fresh lobster','Day-old egg salad'),
(68,'Name something for dinner','Cereal','Steak and lobster'),
(69,'Name something a kid won''t eat','Chicken nuggets','Liver and onions'),
(70,'Name something in a gas station','Gum','Sushi'),
(71,'Name a gift','Used sock','New car'),
(72,'Name a gift for your mother-in-law','Diamond necklace','Bathroom scale'),
(73,'Name a Valentine''s gift','Dozen roses','Vacuum cleaner'),
(74,'Name a thing to say on a first date','"You look nice"','"I named our kids"'),
(75,'Name a place for a first date','Fancy restaurant','Cousin''s funeral'),
(76,'Name a pickup line','"Hi"','"Get in the van"'),
(77,'Name something romantic','Sharing a burp','Paris at sunset'),
(78,'Name a wedding disaster','Crooked cake','Groom ran off'),
(79,'Name something to say at a funeral','"Sorry for your loss"','"Who gets the TV?"'),
(80,'Name something you''d wear to a wedding','Black suit','Just a towel'),
(81,'Name an outfit','Pajamas','Suit of armor'),
(82,'Name something itchy','Silk sheets','Poison ivy underwear'),
(83,'Name something embarrassing','Spinach in your teeth','Pants fell off at church'),
(84,'Name something you''d do in public','Yawn','Clip your toenails'),
(85,'Name something you''d do in church','Pray','Crowd-surf'),
(86,'Name something you''d do on a plane','Take a nap','Open the door'),
(87,'Name something you''d do in an elevator','Push a button','Cook fish'),
(88,'Name something to yell in public','"Hi, Bob!"','"He''s got a gun!"'),
(89,'Name something the pilot could say','"Smooth flying today"','"Can anybody fly this?"'),
(90,'Name something your doctor could say','"You''re perfect"','"Oh no. Oh no."'),
(91,'Name something your dentist could say','"No cavities"','"Hand me the hammer"'),
(92,'Name something your boss could say','"Take the week off"','"Pack your desk"'),
(93,'Name something your kid could say','"I love you"','"The baby''s on the roof"'),
(94,'Name something your mechanic could say','"Just a loose wire"','"What engine?"'),
(95,'Name something a cop could say','"Have a nice night"','"Hands where I can see ''em"'),
(96,'Name something to hear from a surgeon','"All done"','"Has anyone seen my watch?"'),
(97,'Name a text from your ex','"Happy birthday"','"I''m outside"'),
(98,'Name a text from your mom','"Call me when you can"','"I saw your search history"'),
(99,'Name an excuse for being late','Traffic','Kidnapped by pirates'),
(100,'Name an excuse for no homework','Forgot it','Ghost ate it'),
(101,'Name a reason to call in sick','Runny nose','Got eaten'),
(102,'Name a thing to panic about','Lost a sock','Lost the baby'),
(103,'Name something to lose','A pen','Your wedding ring'),
(104,'Name something to forget','Milk','Your kid at the airport'),
(105,'Name something you''d save in a fire','Junk mail','Grandma'),
(106,'Name something for a desert island','Hair dryer','Boat'),
(107,'Name something for a zombie attack','Feather duster','Tank'),
(108,'Name something in Grandma''s purse','Tissues','Handgun'),
(109,'Name something in a kid''s pocket','Rock','Live frog'),
(110,'Name something under a teenager''s bed','Dirty sock','New life form'),
(111,'Name something in the attic','Christmas lights','Family of raccoons'),
(112,'Name something at a garage sale','Chipped mug','Lost Picasso'),
(113,'Name something you''d pull over for','Yard sale','UFO landing'),
(114,'Name something on the side of the road','Lemonade stand','Alligator'),
(115,'Name a bad driver','Forgot the blinker','Drove through a house'),
(116,'Name a car','Shopping cart','Gold Lamborghini'),
(117,'Name a way to travel','Tricycle','Spaceship'),
(118,'Name a vacation','Tent in the backyard','A month in Hawaii'),
(119,'Name a vacation gone wrong','Forgot sunscreen','Shipwreck'),
(120,'Name a hotel problem','No extra towels','Someone already in the bed'),
(121,'Name a place to sleep','Cloud-soft bed','Bed of nails'),
(122,'Name a place to hide','Behind a pencil','The moon'),
(123,'Name a place you''d get stuck','Hammock','Porta-potty'),
(124,'Name a place to propose','Drive-thru','Top of the Eiffel Tower'),
(125,'Name a workout','Lifting the remote','Running up Everest'),
(126,'Name a sport','Checkers','Bull riding'),
(127,'Name something hard to do','Blink','Lick your own elbow'),
(128,'Name something hard to learn','Tying your shoes','Rocket science'),
(129,'Name something that takes forever','Microwave popcorn','Building a pyramid'),
(130,'Name a line you''d wait in','One person at the bank','DMV on a Monday'),
(131,'Name something annoying','Slow walker','Car alarm all night'),
(132,'Name something a neighbor does','Waves hello','Mows at 5 a.m. naked'),
(133,'Name a bad habit','Biting nails','Eating couches'),
(134,'Name something addictive','Celery','Slot machines'),
(135,'Name a home repair','Changing a light bulb','House fell in a hole'),
(136,'Name a mess','Spilled salt','Toddler with paint'),
(137,'Name something to clean','Clean window','Crime scene'),
(138,'Name a haircut','Quick trim','Lawn mower accident'),
(139,'Name a tattoo','Tiny heart on your ankle','Your boss''s face on your face'),
(140,'Name a baby name','Emma','Garbage Can'),
(141,'Name a dog name','Buddy','Mr. Business Taxes'),
(142,'Name a stripper name','Barbara','Diamond Thunder'),
(143,'Name a superhero power','Warm hands','Stops time'),
(144,'Name a movie','Baby''s first cartoon','Chainsaw clown massacre'),
(145,'Name a movie that makes you cry','Talking dog comedy','The dog dies'),
(146,'Name a song','Lullaby','Death metal at midnight'),
(147,'Name a song for a wedding','First-dance love song','Song about cheating'),
(148,'Name something at a talent show','Kid with a recorder','Man on fire juggling knives'),
(149,'Name something kids fight over','Last cookie','Who gets the throne'),
(150,'Name something couples fight about','Toilet seat','Who drove into the lake'),
(151,'Name a family secret','Store-bought pie','Grandpa was a hitman'),
(152,'Name something an uncle does at dinner','Naps in the chair','Starts a fistfight'),
(153,'Name something you''d confess','Ate the last slice','Buried it in the woods'),
(154,'Name revenge','Unfriend them','Glitter in the air vents'),
(155,'Name a prank','Whoopee cushion','Sold your house'),
(156,'Name something rude','Forgot to say thanks','Spit in your soup'),
(157,'Name something to steal','Hotel shampoo','The Mona Lisa'),
(158,'Name something you''d post online','Picture of lunch','Your bank password'),
(159,'Name a conspiracy','Socks vanish in the dryer','Birds are robots'),
(160,'Name something weird','Eating pizza with a fork','Married a lamp'),
(161,'Name something lucky','Found a dime','Won the lottery twice'),
(162,'Name something unlucky','Red light','Struck by lightning twice'),
(163,'Name a goal in life','Find the other sock','Walk on Mars')
on conflict (id) do update set ask = excluded.ask, l = excluded.l, r = excluded.r;
delete from dial.scales where id > 163;

notify pgrst, 'reload schema';
