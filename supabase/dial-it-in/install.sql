-- Dial It In: a clue-giving party game for 3 to 12 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- One player sees a hidden spot on a scale between two opposites and gives a clue. Everyone else dials in where they
-- think it is on their own phone: 4, 3 or 2 points by how close. The clue giver gets 1 for each person who scored.

drop schema if exists dial cascade;
create schema dial;

create table dial.scales (
  id int primary key,
  l  text not null,
  r  text not null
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
      'l', case when live then sc.l end, 'r', case when live then sc.r end,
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

-- Dial It In scales: the two ends of each dial.
insert into dial.scales (id, l, r) values
(1,'Bad pizza topping','Great pizza topping'),
(2,'Quiet hobby','Loud hobby'),
(3,'Easy to spell','Hard to spell'),
(4,'Bad thing to lose','Fine thing to lose'),
(5,'Boring vacation','Dream vacation'),
(6,'Worst chore','Best chore'),
(7,'Cheap date','Fancy date'),
(8,'Bad first date','Great first date'),
(9,'Terrible gift','Perfect gift'),
(10,'Smells awful','Smells amazing'),
(11,'Harmless','Deadly'),
(12,'Safe to touch','Never touch it'),
(13,'Only kids like it','Only grown-ups like it'),
(14,'Needs luck','Needs skill'),
(15,'Snack','Full meal'),
(16,'Eat it with your hands','Needs a fork and knife'),
(17,'Mild','Super spicy'),
(18,'Better cold','Better hot'),
(19,'Breakfast food','Dinner food'),
(20,'Messy to eat','Neat to eat'),
(21,'Junk food','Health food'),
(22,'Overcooked is fine','Has to be cooked just right'),
(23,'Bad road trip snack','Great road trip snack'),
(24,'Bad sandwich filling','Great sandwich filling'),
(25,'Gross drink','Delicious drink'),
(26,'Bad ice cream flavor','Great ice cream flavor'),
(27,'Weak smell','Strong smell'),
(28,'Fits in a pocket','Won''t fit in a house'),
(29,'Light as a feather','Too heavy to lift'),
(30,'Soft','Hard'),
(31,'Smooth','Rough'),
(32,'Slow','Fast'),
(33,'Breaks easily','Lasts forever'),
(34,'Cheap to replace','Costs a fortune to replace'),
(35,'Useless invention','Best invention ever'),
(36,'Old-fashioned','Futuristic'),
(37,'Found in every house','Found in almost no houses'),
(38,'Easy to clean','Impossible to clean'),
(39,'You could make it at home','Only a factory could make it'),
(40,'Useless on a deserted island','A must on a deserted island'),
(41,'Bad pet','Great pet'),
(42,'Ugly animal','Beautiful animal'),
(43,'Dumb animal','Smart animal'),
(44,'Cuddly animal','Scary animal'),
(45,'Lazy animal','Hardworking animal'),
(46,'Animal you could outrun','Animal that would catch you'),
(47,'Tiny animal','Giant animal'),
(48,'Bad zoo exhibit','Best zoo exhibit'),
(49,'Animal I''d let in the house','Animal I''d never let in the house'),
(50,'Quiet animal','Noisy animal'),
(51,'Easy job','Hard job'),
(52,'Boring job','Exciting job'),
(53,'Low-paid job','High-paid job'),
(54,'Safe job','Dangerous job'),
(55,'Job nobody wants','Job everybody wants'),
(56,'Job a robot could do','Job only a person can do'),
(57,'Bad superpower','Great superpower'),
(58,'Bad sidekick','Great sidekick'),
(59,'Easy to forgive','Impossible to forgive'),
(60,'Tiny problem','Huge problem'),
(61,'Small talk','Deep talk'),
(62,'Fine to say at work','Never say it at work'),
(63,'Polite','Rude'),
(64,'Lame excuse','Great excuse'),
(65,'White lie','Big fat lie'),
(66,'Okay to steal','Never steal it'),
(67,'Barely illegal','Very illegal'),
(68,'Forget it in a day','Remember it forever'),
(69,'Not embarrassing','So embarrassing'),
(70,'Good habit','Bad habit'),
(71,'Easy habit to quit','Hard habit to quit'),
(72,'Relaxing','Stressful'),
(73,'Boring party','Wild party'),
(74,'Bad party theme','Great party theme'),
(75,'Bad place for a nap','Great place for a nap'),
(76,'Bad place to propose','Great place to propose'),
(77,'Bad place to hide','Great place to hide'),
(78,'Bad place to get stuck','Great place to get stuck'),
(79,'Boring city','Fun city'),
(80,'Too cold to live there','Too hot to live there'),
(81,'Cheap trip','Expensive trip'),
(82,'Bad weather for a cookout','Perfect weather for a cookout'),
(83,'Tourist trap','Hidden gem'),
(84,'Bad thing to do alone','Best thing to do alone'),
(85,'Takes a second','Takes a lifetime'),
(86,'Once in a lifetime','Every single day'),
(87,'Morning thing','Late night thing'),
(88,'Summer thing','Winter thing'),
(89,'Indoor thing','Outdoor thing'),
(90,'Weekday thing','Weekend thing'),
(91,'Easy sport','Hard sport'),
(92,'Boring to watch','Exciting to watch'),
(93,'Not really a sport','Definitely a sport'),
(94,'Sport you can play at 80','Sport for the young'),
(95,'Bad mascot','Great mascot'),
(96,'Bad team name','Great team name'),
(97,'Movie for one watch','Movie to watch over and over'),
(98,'Movie for kids','Movie for adults'),
(99,'Happy movie','Sad movie'),
(100,'Funny movie','Scary movie'),
(101,'Bad movie','Great movie'),
(102,'Overplayed song','Not played enough'),
(103,'Sad song','Happy song'),
(104,'Bad karaoke song','Great karaoke song'),
(105,'Song to sleep to','Song to dance to'),
(106,'Quiet instrument','Loud instrument'),
(107,'Easy instrument','Hard instrument'),
(108,'Show to skip','Show to binge'),
(109,'Terrible actor','Amazing actor'),
(110,'Famous a little','Famous everywhere'),
(111,'Villain','Hero'),
(112,'Weak cartoon character','Strong cartoon character'),
(113,'I''d lose that fight','I''d win that fight'),
(114,'Bad roommate','Great roommate'),
(115,'Bad boss','Great boss'),
(116,'Bad neighbor','Great neighbor'),
(117,'Bad teacher','Great teacher'),
(118,'Bad babysitter','Great babysitter'),
(119,'Terrible driver','Perfect driver'),
(120,'Not my type','Totally my type'),
(121,'Turn-off','Turn-on'),
(122,'Small red flag','Giant red flag'),
(123,'Easy to love','Hard to love'),
(124,'Dad thing','Mom thing'),
(125,'Kid thing','Grandparent thing'),
(126,'Casual','Fancy'),
(127,'Bad outfit for a wedding','Great outfit for a wedding'),
(128,'Comfortable to wear','Painful to wear'),
(129,'Out of style','In style'),
(130,'Bad tattoo idea','Great tattoo idea'),
(131,'Bad baby name','Great baby name'),
(132,'Bad dog name','Great dog name'),
(133,'Bad name for a boat','Great name for a boat'),
(134,'Bad thing to say on TV','Great thing to say on TV'),
(135,'Waste of money','Worth every penny'),
(136,'Buy it used','Only buy it new'),
(137,'Cheap hobby','Expensive hobby'),
(138,'Not worth waiting in line for','Worth waiting all day for'),
(139,'Overrated','Underrated'),
(140,'Mostly true','Mostly made up'),
(141,'Natural','Man-made'),
(142,'Simple','Complicated'),
(143,'Common knowledge','Only experts know'),
(144,'Easy to explain','Impossible to explain'),
(145,'Bad thing to find in your car','Great thing to find in your car'),
(146,'Bad thing to find in the attic','Great thing to find in the attic'),
(147,'Bad thing to hear from a doctor','Great thing to hear from a doctor'),
(148,'Bad thing to hear on a plane','Great thing to hear on a plane'),
(149,'Bad thing to text your boss','Great thing to text your boss'),
(150,'Fine without the internet','Useless without the internet'),
(151,'Kids can do it alone','Kids should never do it'),
(152,'Learn it in a minute','Takes years to learn'),
(153,'Ordinary','Weird'),
(154,'Bad last meal','Perfect last meal')
on conflict (id) do update set l = excluded.l, r = excluded.r;

notify pgrst, 'reload schema';
