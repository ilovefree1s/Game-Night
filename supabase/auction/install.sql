-- 82-0 Auction: a basketball auction draft for 2-4 players, each on their own phone. Server rules for Supabase.
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
--
-- Every team gets $10 for each player in the draft ($20 each with 2, $40 each with 4) and bids on legends one at
-- a time. Every bid restarts a 6-second clock; when it runs out the high bidder gets him. You must keep $1 for
-- every empty spot. Once every team has five, each plays an 82-game season, and the best record is champ.

drop schema if exists auc cascade;
create schema auc;

create table auc.legends (
  id     int primary key,
  name   text not null,
  season text not null,
  pts    numeric not null,
  reb    numeric not null,
  ast    numeric not null,
  stl    numeric,
  blk    numeric,
  pos    text,                                     -- PG, SG, SF, PF or C, from Basketball-Reference for that season
  est    boolean not null default false,       -- steals and blocks are estimates (seasons before 1973-74)
  ht     text                                      -- height from Basketball-Reference, e.g. 6-6
);

create table auc.rooms (
  id         uuid primary key default gen_random_uuid(),
  code       text unique not null,
  host_id    uuid,
  phase      text not null default 'lobby',     -- lobby | auction | done | closed
  era        text not null default 'all',
  five       boolean not null default false,   -- Starting Five: one PG, SG, SF, PF and C per team
  blind      boolean not null default false,   -- Super Blind: each legend shows one clue, everything else is classified
  clues      int[],                            -- Super Blind: the clue for each legend id (0 pts, 1 reb, 2 ast, 3 stl, 4 blk, 5 height)
  fifty      boolean not null default false,   -- Board: the draft only uses 15 random legends per player
  board      int[],                            -- those 50 (null when the option is off)       -- all: every decade | new: the 2000-01 season and later
  pool       int[] not null default '{}',       -- the order legends come up in
  pos        int not null default 0,            -- which one is up now
  bid        int not null default 0,
  lead       int not null default -1,           -- seat of the high bidder, -1 for none
  ends_at    timestamptz,                       -- when the clock runs out
  sold       jsonb,                             -- {who, id, price}: shown for a moment before the next legend (who -1 = skipped)
  sold_at    timestamptz,
  nseats     int not null default 2,             -- teams in this draft (2-4)
  skips      int[] not null default '{}',       -- seats that passed on the legend up now
  sellnow    int[] not null default '{}',       -- outbid seats that tapped "Sold now"
  closes_at  timestamptz,                       -- the host left after the game: it closes then unless someone taps Rematch
  solo_skips int not null default 0,            -- skips used while every other team was already full (only 1 allowed)
  res        jsonb,                             -- the season: ratings, records, final standings, champ
  version    bigint not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table auc.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references auc.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  seat      int,                                -- 0 red, 1 blue, 2 green, 3 yellow, while drafting
  money     int not null default 20,
  ros       jsonb not null default '[]',        -- [{id, price}]
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on auc.players (room_id);

drop table if exists public.auc_pings;
create table public.auc_pings (room_id uuid primary key, version bigint not null);
alter table public.auc_pings enable row level security;
create policy "anyone can read pings" on public.auc_pings for select using (true);
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.auc_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function auc.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;
create function auc.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function auc.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update auc.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.auc_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function auc.gen_code() returns text language plpgsql as $$
declare alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ'; c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from auc.rooms where code = c);
  end loop;
  return c;
end $$;

create function auc.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from auc.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function auc.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from auc.players where room_id = rid and not has_left and auc.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update auc.rooms set host_id = nh where id = rid; end if;
end $$;

-- Which legends a draft uses. 'new' keeps seasons from 2000-01 on (the last 26 years).
create function auc.in_era(p_season text, p_era text) returns boolean language sql immutable as $$
  select p_era <> 'new' or p_season >= '2000'
$$;

-- How good a legend is: points + rebounds x1.2 + assists x1.5 + steals and blocks x3.
create function auc.val(l auc.legends) returns numeric language sql immutable as $$
  select l.pts + 1.2 * l.reb + 1.5 * l.ast + 3 * coalesce(l.stl, 0) + 3 * coalesce(l.blk, 0)
$$;

-- Empty spots, and the most a player can bid: keep $1 for every other empty spot.
create function auc.open_slots(p auc.players) returns int language sql immutable as $$
  select 5 - jsonb_array_length(p.ros)
$$;
create function auc.max_bid(p auc.players) returns int language sql immutable as $$
  select case when auc.open_slots(p) <= 0 then 0 else p.money - (auc.open_slots(p) - 1) end
$$;
create function auc.can_top(p auc.players, cur int) returns boolean language sql immutable as $$
  select auc.open_slots(p) > 0 and auc.max_bid(p) > cur
$$;

create function auc.seat(rid uuid, s int) returns auc.players language sql stable as $$
  select * from auc.players where room_id = rid and seat = s limit 1
$$;

-- Seats that still have an empty spot.
create function auc.drafting(rid uuid) returns int[] language sql stable as $$
  select coalesce(array_agg(seat order by seat), '{}') from auc.players where room_id = rid and seat is not null and jsonb_array_length(ros) < 5
$$;

-- Board: 15 random legends per player from the mode. With Starting Five, at least one of each position for every team.
create function auc.make_board(p_era text, p_five boolean, p_n int) returns int[] language plpgsql as $$
declare b int[] := '{}'; ps text;
begin
  if p_five then
    foreach ps in array array['PG', 'SG', 'SF', 'PF', 'C'] loop
      b := b || array(select id from auc.legends where pos = ps and auc.in_era(season, p_era) order by random() limit p_n);
    end loop;
  end if;
  b := b || array(select id from auc.legends where auc.in_era(season, p_era) and not (id = any (b)) order by random() limit 15 * p_n - cardinality(b));
  return array(select x from unnest(b) x order by random());
end $$;

-- Does this team already have a legend at that position?
create function auc.has_pos(p auc.players, pos text) returns boolean language sql stable as $$
  select exists (select 1 from jsonb_array_elements(p.ros) r join auc.legends l on l.id = (r ->> 'id')::int where l.pos = has_pos.pos)
$$;

-- Seats that can still take legend lid: an empty spot, and in Starting Five, nobody at his position yet.
create function auc.eligible(rid uuid, lid int) returns int[] language sql stable as $$
  select coalesce(array_agg(p.seat order by p.seat), '{}') from auc.players p, auc.rooms rm
   where rm.id = rid and p.room_id = rid and p.seat is not null and jsonb_array_length(p.ros) < 5
     and (not rm.five or not auc.has_pos(p, (select pos from auc.legends where id = lid)))
$$;

-- The high bidder gets him.
create function auc.sell(rid uuid) returns void language plpgsql as $$
declare rm auc.rooms; lid int;
begin
  select * into rm from auc.rooms where id = rid;
  lid := rm.pool[rm.pos + 1];
  update auc.players set money = money - rm.bid, ros = ros || jsonb_build_array(jsonb_build_object('id', lid, 'price', rm.bid))
   where room_id = rid and seat = rm.lead;
  update auc.rooms set sold = jsonb_build_object('who', rm.lead, 'id', lid, 'price', rm.bid), sold_at = now(), ends_at = null where id = rid;
end $$;

-- The 82-game seasons. Best record is champ; team rating breaks a tie.
create function auc.simulate(rid uuid) returns void language plpgsql as $$
declare n int; sc numeric[]; rec int[]; seeds int[]; p numeric; t numeric; s int; g int;
begin
  select nseats into n from auc.rooms where id = rid;
  sc := array_fill(0::numeric, array[n]); rec := array_fill(0, array[n]);
  for s in 0..n - 1 loop
    select coalesce(sum(auc.val(l)), 0) into t
      from auc.players pl, jsonb_array_elements(pl.ros) r, auc.legends l
     where pl.room_id = rid and pl.seat = s and l.id = (r ->> 'id')::int;
    sc[s + 1] := t;
    p := 1 / (1 + exp(-(t - 215) / 18));
    for g in 1..82 loop if random() < p then rec[s + 1] := rec[s + 1] + 1; end if; end loop;
  end loop;
  select array_agg(k order by rec[k + 1] desc, sc[k + 1] desc, random()) into seeds from generate_series(0, n - 1) k;
  update auc.rooms set phase = 'done', res = jsonb_build_object(
    'sc', to_jsonb(array(select round(v, 1) from unnest(sc) with ordinality u(v, o) order by o)), 'rec', to_jsonb(rec),
    'seeds', to_jsonb(seeds), 'champ', seeds[1]) where id = rid;
end $$;

-- Next legend up. Once every roster is full, play the season.
create function auc.advance(rid uuid) returns void language plpgsql as $$
declare rm auc.rooms; taken int[]; d int[]; guard int := 0;
begin
  update auc.rooms set sold = null, sold_at = null, pos = pos + 1, bid = 0, lead = -1, ends_at = null, skips = '{}', sellnow = '{}' where id = rid returning * into rm;
  d := auc.drafting(rid);
  if cardinality(d) = 0 then
    perform auc.simulate(rid); return;
  end if;
  loop
    if rm.pos >= cardinality(rm.pool) then
      select array_agg((r ->> 'id')::int) into taken from auc.players pl, jsonb_array_elements(pl.ros) r where pl.room_id = rid;
      update auc.rooms set pool = pool || array(select id from auc.legends where not (id = any (coalesce(taken, '{}'))) and auc.in_era(season, rm.era)
                                                   and (rm.board is null or id = any (rm.board)) order by random())
       where id = rid returning * into rm;
    end if;
    -- Starting Five: positions nobody still needs never come up.
    exit when not rm.five or cardinality(auc.eligible(rid, rm.pool[rm.pos + 1])) > 0 or guard > 400;
    update auc.rooms set pos = pos + 1 where id = rid returning * into rm;
    guard := guard + 1;
  end loop;
  -- Drafting alone and your one skip is used: he's yours for $1. (Board on: you pick from the board instead.)
  if rm.board is null and rm.solo_skips >= 1 and cardinality(d) = 1 then
    update auc.rooms set bid = 1, lead = d[1] where id = rid;
    perform auc.sell(rid);
  end if;
end $$;

-- The clock: sells when it runs out, and moves on after the "Sold!" moment. Runs whenever a phone checks in.
create function auc.tick(rid uuid) returns void language plpgsql as $$
declare rm auc.rooms; changed boolean := false;
begin
  select * into rm from auc.rooms where id = rid for update;
  if not found then return; end if;
  -- After a game, the host leaving (or their phone going quiet for 10 seconds) closes it.
  if rm.phase = 'done' and (now() >= rm.closes_at
      or (rm.closes_at is null and not exists (select 1 from auc.players where id = rm.host_id and not has_left and last_seen > now() - interval '10 seconds'))) then
    update auc.rooms set phase = 'closed', closes_at = null where id = rid;
    perform auc.bump(rid);
    return;
  end if;
  if rm.closes_at is null and not exists (select 1 from auc.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform auc.pick_host(rid);
    if (select host_id from auc.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'auction' then
    if rm.sold is null and rm.lead >= 0 and rm.ends_at is not null and now() >= rm.ends_at then
      perform auc.sell(rid); changed := true;
    elsif rm.sold is not null and now() >= rm.sold_at + interval '1.6 seconds' then
      perform auc.advance(rid); changed := true;
    end if;
  end if;
  if changed then perform auc.bump(rid); end if;
end $$;

create function auc.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm auc.rooms;
begin
  select * into rm from auc.rooms where id = rid;
  return jsonb_build_object(
    'now', auc.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'era', rm.era, 'five', rm.five, 'blind', rm.blind, 'clues', to_jsonb(rm.clues), 'fifty', rm.fifty, 'board', to_jsonb(rm.board),
      'up', case when rm.phase = 'auction' then rm.pool[rm.pos + 1] end, 'pick', rm.pos,
      'nseats', rm.nseats, 'bid', rm.bid, 'lead', rm.lead, 'skips', to_jsonb(rm.skips), 'sellnow', to_jsonb(rm.sellnow), 'solo_skips', rm.solo_skips, 'ends_at', auc.ms(rm.ends_at), 'sold', rm.sold, 'sold_at', auc.ms(rm.sold_at), 'res', rm.res, 'closes_at', auc.ms(rm.closes_at)),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'seat', p.seat, 'money', p.money,
        'ros', p.ros, 'open', auc.open_slots(p), 'max', auc.max_bid(p), 'connected', auc.connected(p.last_seen)) order by p.seat nulls last, p.joined_at), '[]'::jsonb)
      from auc.players p where p.room_id = rid and (not p.has_left or (p.seat is not null and rm.phase <> 'lobby'))));
end $$;

create function auc.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from auc.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  if exists (select 1 from auc.rooms where id = rid and phase = 'closed') then raise exception 'The host left, so that game closed.' using errcode = 'P0002'; end if;
  select id into pid from auc.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from auc.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from auc.rooms where id = rid for update skip locked;
  if found then update auc.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.auc_legends() returns jsonb
language sql stable security definer set search_path = auc, public, pg_temp as $$
  select jsonb_agg(jsonb_build_array(name, season, pts, reb, ast, stl, blk, pos, est, ht) order by id) from auc.legends
$$;

create or replace function public.auc_current_lobby() returns jsonb
language sql stable security definer set search_path = auc, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from auc.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from auc.players where room_id = r.id and not has_left))
  from auc.rooms r
  where exists (select 1 from auc.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
    and r.phase <> 'closed'
    and not (r.phase = 'done' and (r.closes_at is not null
             or not exists (select 1 from auc.players h where h.id = r.host_id and not h.has_left and h.last_seen > now() - interval '10 seconds')))
  order by r.created_at desc limit 1
$$;

create or replace function public.auc_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.auc_pings where room_id in (select id from auc.rooms where updated_at < now() - interval '12 hours');
  delete from auc.rooms where updated_at < now() - interval '12 hours';
  insert into auc.rooms (code) values (auc.gen_code()) returning id into rid;
  insert into auc.players (room_id, token, nickname) values (rid, p_token, auc.clean_nick(rid, p_nickname)) returning id into pid;
  update auc.rooms set host_id = pid where id = rid;
  perform auc.bump(rid);
  return auc.state(rid, pid);
end $$;

create or replace function public.auc_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare rm auc.rooms; pid uuid; n int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from auc.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found or rm.phase = 'closed' then raise exception 'That lobby has closed.'; end if;
  select id into pid from auc.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update auc.players set has_left = false, last_seen = now() where id = pid;
    if pid = rm.host_id then update auc.rooms set closes_at = null where id = rm.id; end if;   -- the host came back in time
  else
    select count(*) into n from auc.players where room_id = rm.id and not has_left;
    if n >= 4 then raise exception 'That draft is full (4 players).'; end if;
    if rm.phase = 'auction' then raise exception 'A draft is already under way. Join the next one.'; end if;
    insert into auc.players (room_id, token, nickname) values (rm.id, p_token, auc.clean_nick(rm.id, p_nickname)) returning id into pid;
  end if;
  perform auc.bump(rm.id);
  return auc.state(rm.id, pid);
end $$;

create or replace function public.auc_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record;
begin
  a := auc.auth(p_code, p_token);
  perform auc.tick(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- Host starts the draft with everyone here, up to 4 (after a game, anyone can start the rematch): the host is red, then blue, green, yellow in
-- the order they joined. $10 a team for every player in the draft, and empty rosters.
create or replace function public.auc_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; n int;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.phase = 'auction' then return auc.state(a.rid, a.pid); end if;
  if rm.phase = 'done' then
    -- Rematch: anyone can start it. If the host is gone, whoever tapped it takes over.
    if not exists (select 1 from auc.players where id = rm.host_id and not has_left and auc.connected(last_seen)) then
      update auc.rooms set host_id = a.pid where id = a.rid returning * into rm;
    end if;
  elsif rm.host_id is distinct from a.pid then raise exception 'Only the host can start the draft.';
  end if;
  select least(count(*), 4) into n from auc.players where room_id = a.rid and not has_left and auc.connected(last_seen);
  if n < 2 then raise exception 'You need 2 players to start.'; end if;
  update auc.players set seat = null where room_id = a.rid;
  update auc.players p set seat = q.s, money = 10 * n, ros = '[]'
    from (select id, (row_number() over (order by (id = rm.host_id) desc, joined_at, id) - 1)::int s from auc.players
           where room_id = a.rid and not has_left and auc.connected(last_seen) order by (id = rm.host_id) desc, joined_at, id limit n) q
   where p.id = q.id;
  update auc.rooms set board = case when rm.fifty then auc.make_board(rm.era, rm.five, n) end where id = a.rid returning * into rm;
  -- Super Blind: one random clue per legend for this game, the same on every phone.
  update auc.rooms set clues = case when rm.blind then array(select floor(random() * 6)::int from generate_series(0, (select max(id) from auc.legends))) end where id = a.rid;
  update auc.rooms set phase = 'auction', nseats = n, pool = coalesce(rm.board, array(select id from auc.legends where auc.in_era(season, rm.era) order by random())), pos = 0, bid = 0, lead = -1,
    skips = '{}', sellnow = '{}', solo_skips = 0, closes_at = null, ends_at = null, sold = null, sold_at = null, res = null where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- Host picks the mode: 'all' (All-Time, every decade) or 'new' (New School, 2000-01 and later).
create or replace function public.auc_set_era(p_code text, p_token uuid, p_era text) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick the mode.'; end if;
  if rm.phase = 'auction' then raise exception 'Not during a draft.'; end if;
  if p_era not in ('all', 'new') then raise exception 'Unknown mode.'; end if;
  update auc.rooms set era = p_era where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- Host turns Starting Five (one player per position) on or off.
create or replace function public.auc_set_five(p_code text, p_token uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick the mode.'; end if;
  if rm.phase = 'auction' then raise exception 'Not during a draft.'; end if;
  update auc.rooms set five = coalesce(p_on, false) where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- Host turns Super Blind on or off.
create or replace function public.auc_set_blind(p_code text, p_token uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick the mode.'; end if;
  if rm.phase = 'auction' then raise exception 'Not during a draft.'; end if;
  update auc.rooms set blind = coalesce(p_on, false) where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- Host turns the Board (15 legends per player) on or off.
create or replace function public.auc_set_fifty(p_code text, p_token uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick the mode.'; end if;
  if rm.phase = 'auction' then raise exception 'Not during a draft.'; end if;
  update auc.rooms set fifty = coalesce(p_on, false) where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- Board, once every other team is full: pick anyone left on the board for $1.
create or replace function public.auc_pick(p_code text, p_token uuid, p_legend int) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players;
begin
  a := auc.auth(p_code, p_token);
  perform auc.tick(a.rid);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null or rm.board is null then raise exception 'There is no board to pick from.'; end if;
  if rm.sold is not null then raise exception 'One moment…'; end if;
  if auc.drafting(a.rid) <> array[me.seat] then raise exception 'You can pick from the board once everyone else is full.'; end if;
  if not (p_legend = any (rm.board)) then raise exception 'He isn''t on the board.'; end if;
  if exists (select 1 from auc.players pl, jsonb_array_elements(pl.ros) r where pl.room_id = a.rid and (r ->> 'id')::int = p_legend) then
    raise exception 'He''s already taken.';
  end if;
  if rm.five and auc.has_pos(me, (select pos from auc.legends where id = p_legend)) then
    raise exception 'You already have a %.', (select pos from auc.legends where id = p_legend);
  end if;
  rm.pool[rm.pos + 1] := p_legend;
  update auc.rooms set pool = rm.pool, bid = 1, lead = me.seat, skips = '{}', sellnow = '{}' where id = a.rid;
  perform auc.sell(a.rid);
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- Bid. p_amount is the total you're bidding; it has to beat the current bid and fit under your max.
-- If everyone else skipped him (or in Starting Five nobody else needs his position), he's yours for $1.
create or replace function public.auc_bid(p_code text, p_token uuid, p_amount int) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players; amt int; el int[]; others int[]; lastone boolean; lp text;
begin
  a := auc.auth(p_code, p_token);
  perform auc.tick(a.rid);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null then raise exception 'There is no draft running.'; end if;
  if rm.sold is not null then raise exception 'Too late, he''s gone.'; end if;
  if rm.lead = me.seat then raise exception 'You already have the high bid.'; end if;
  if rm.board is not null and auc.drafting(a.rid) = array[me.seat] then raise exception 'Everyone else is full: pick from the board.'; end if;
  el := auc.eligible(a.rid, rm.pool[rm.pos + 1]);
  if not (me.seat = any (el)) and auc.open_slots(me) > 0 then
    select pos into lp from auc.legends where id = rm.pool[rm.pos + 1];
    raise exception 'You already have a %.', lp;
  end if;
  if not auc.can_top(me, rm.bid) then raise exception 'You can''t go any higher.'; end if;
  if p_amount is null or p_amount <= rm.bid then raise exception 'Someone just bid $%. Try again.', rm.bid; end if;
  others := array(select x from unnest(el) x where x <> me.seat);
  -- Everyone else who could take him skipped (or, in Starting Five, nobody else needs his position): he's yours for $1.
  lastone := rm.bid = 0 and ((cardinality(others) > 0 and others <@ rm.skips)
             or (rm.five and cardinality(others) = 0 and cardinality(auc.drafting(a.rid)) > 1));
  amt := case when lastone then 1 else least(p_amount, auc.max_bid(me)) end;
  update auc.rooms set bid = amt, lead = me.seat, ends_at = now() + interval '6 seconds', skips = '{}', sellnow = '{}' where id = a.rid;
  if lastone or not exists (select 1 from auc.players p where p.room_id = a.rid and p.seat = any (others) and auc.can_top(p, amt)) then
    perform auc.sell(a.rid);                                                     -- nobody can beat it: sold straight away
  end if;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- Pass on a legend nobody has bid on. He only goes by when everyone still drafting passes;
-- once all but one have passed, the last one can take him for $1. Drafting alone (every
-- other team is full), you get one skip for the rest of the draft.
create or replace function public.auc_skip(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players; d int[]; lp text;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null then raise exception 'There is no draft running.'; end if;
  if rm.bid > 0 or rm.sold is not null then raise exception 'Someone has already bid on him.'; end if;
  if auc.open_slots(me) <= 0 then raise exception 'Your team is already full.'; end if;
  if rm.board is not null and auc.drafting(a.rid) = array[me.seat] then raise exception 'Everyone else is full: pick from the board.'; end if;
  d := auc.eligible(a.rid, rm.pool[rm.pos + 1]);
  if not (me.seat = any (d)) then
    select pos into lp from auc.legends where id = rm.pool[rm.pos + 1];
    raise exception 'You already have a %.', lp;
  end if;
  if cardinality(auc.drafting(a.rid)) = 1 then
    -- Drafting alone: one skip for the rest of the draft.
    if rm.solo_skips >= 1 then raise exception 'You''ve used your one skip.'; end if;
    update auc.rooms set solo_skips = solo_skips + 1, sold = jsonb_build_object('who', -1, 'id', rm.pool[rm.pos + 1], 'price', 0), sold_at = now() where id = a.rid;
  else
    if not (me.seat = any (rm.skips)) then
      update auc.rooms set skips = skips || me.seat where id = a.rid returning * into rm;
    end if;
    if d <@ rm.skips then
      update auc.rooms set sold = jsonb_build_object('who', -1, 'id', rm.pool[rm.pos + 1], 'price', 0), sold_at = now() where id = a.rid;
    end if;
  end if;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- "Sold now": once every player who could still top the bid has tapped it, he goes without waiting out the clock.
create or replace function public.auc_sell_now(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players; need int[];
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null or rm.lead < 0 or rm.sold is not null then return auc.state(a.rid, a.pid); end if;
  if rm.lead = me.seat then raise exception 'Only the players who''ve been outbid can let him go early.'; end if;
  if not (me.seat = any (rm.sellnow)) then
    update auc.rooms set sellnow = sellnow || me.seat where id = a.rid returning * into rm;
  end if;
  need := array(select p.seat from auc.players p where p.room_id = a.rid and p.seat = any (auc.eligible(a.rid, rm.pool[rm.pos + 1])) and p.seat <> rm.lead and auc.can_top(p, rm.bid));
  if need <@ rm.sellnow then perform auc.sell(a.rid); end if;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_back_to_lobby(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  update auc.players set seat = null where room_id = a.rid;
  update auc.rooms set phase = 'lobby', sold = null, ends_at = null where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; seated boolean;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  select seat is not null into seated from auc.players where id = a.pid;
  update auc.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.phase = 'done' and rm.host_id = a.pid then
    update auc.rooms set closes_at = now() + interval '10 seconds' where id = a.rid;   -- closes unless someone taps Rematch
  elsif rm.host_id = a.pid then perform auc.pick_host(a.rid);
  end if;
  if rm.phase = 'auction' and seated then              -- a team walked out: back to the lobby
    update auc.players set seat = null where room_id = a.rid;
    update auc.rooms set phase = 'lobby', sold = null, ends_at = null where id = a.rid;
  end if;
  perform auc.bump(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema auc from anon, authenticated;
    grant select on public.auc_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname = 'public' and p.proname like 'auc\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
-- 82-0 Auction: the 145 legends (100 of them from 2000-01 on), each at his standout season (approximate). Steals and blocks weren't
-- officially tracked before 1973-74; for the nine legends from before then they are estimates (est = true), see the note at the end.
insert into auc.legends (id, name, season, pts, reb, ast, stl, blk) values
  (0, 'Wilt Chamberlain', '1961-62', 50.4, 25.7, 2.4, 1.1, 5.4),
  (1, 'Michael Jordan', '1987-88', 35.0, 5.5, 5.9, 3.2, 1.6),
  (2, 'LeBron James', '2009-10', 29.7, 7.3, 8.6, 1.6, 1.0),
  (3, 'Kareem Abdul-Jabbar', '1971-72', 34.8, 16.6, 4.6, 1.4, 3.5),
  (4, 'Magic Johnson', '1986-87', 23.9, 6.3, 12.2, 1.7, 0.5),
  (5, 'Larry Bird', '1987-88', 29.9, 9.3, 6.1, 1.6, 0.8),
  (6, 'Shaquille O''Neal', '1999-00', 29.7, 13.6, 3.8, 0.5, 3.0),
  (7, 'Kobe Bryant', '2005-06', 35.4, 5.3, 4.5, 1.8, 0.4),
  (8, 'Stephen Curry', '2015-16', 30.1, 5.4, 6.7, 2.1, 0.2),
  (9, 'Kevin Durant', '2013-14', 32.0, 7.4, 5.5, 1.3, 0.7),
  (10, 'Tim Duncan', '2001-02', 25.5, 12.7, 3.7, 0.7, 2.5),
  (11, 'Hakeem Olajuwon', '1993-94', 27.3, 11.9, 3.6, 1.6, 3.7),
  (12, 'Oscar Robertson', '1961-62', 30.8, 12.5, 11.4, 1.1, 0.1),
  (13, 'Bill Russell', '1963-64', 15.0, 24.7, 4.7, 1.2, 5.5),
  (14, 'Nikola Jokic', '2023-24', 26.4, 12.4, 9.0, 1.4, 0.9),
  (15, 'Giannis Antetokounmpo', '2019-20', 29.5, 13.6, 5.6, 1.0, 1.0),
  (16, 'Russell Westbrook', '2016-17', 31.6, 10.7, 10.4, 1.6, 0.4),
  (17, 'James Harden', '2018-19', 36.1, 6.6, 7.5, 2.0, 0.7),
  (18, 'Allen Iverson', '2005-06', 33.0, 3.2, 7.4, 1.9, 0.1),
  (19, 'Dwyane Wade', '2008-09', 30.2, 5.0, 7.5, 2.2, 1.3),
  (20, 'Dirk Nowitzki', '2006-07', 24.6, 8.9, 3.4, 0.7, 0.8),
  (21, 'Kevin Garnett', '2003-04', 24.2, 13.9, 5.0, 1.5, 2.2),
  (22, 'Karl Malone', '1989-90', 31.0, 11.1, 2.8, 1.5, 0.6),
  (23, 'Charles Barkley', '1992-93', 25.6, 12.2, 5.1, 1.6, 1.0),
  (24, 'David Robinson', '1993-94', 29.8, 10.7, 4.8, 1.7, 3.3),
  (25, 'Moses Malone', '1981-82', 31.1, 14.7, 1.8, 0.9, 1.5),
  (26, 'Elgin Baylor', '1961-62', 38.3, 18.6, 4.6, 1.6, 0.8),
  (27, 'Jerry West', '1965-66', 31.3, 7.1, 6.1, 2.6, 0.7),
  (28, 'John Stockton', '1989-90', 17.2, 2.6, 14.5, 2.7, 0.2),
  (29, 'Steve Nash', '2005-06', 18.8, 4.2, 10.5, 0.8, 0.2),
  (30, 'Chris Paul', '2008-09', 22.8, 5.5, 11.0, 2.8, 0.1),
  (31, 'Luka Doncic', '2023-24', 33.9, 9.2, 9.8, 1.4, 0.5),
  (32, 'Joel Embiid', '2022-23', 33.1, 10.2, 4.2, 1.0, 1.7),
  (33, 'Dennis Rodman', '1991-92', 9.8, 18.7, 2.3, 0.8, 0.9),
  (34, 'Scottie Pippen', '1993-94', 22.0, 8.7, 5.6, 2.9, 0.8),
  (35, 'Kawhi Leonard', '2016-17', 25.5, 5.8, 3.5, 1.8, 0.7),
  (36, 'Anthony Davis', '2017-18', 28.1, 11.1, 2.3, 1.5, 2.6),
  (37, 'Patrick Ewing', '1989-90', 28.6, 10.9, 2.2, 1.0, 4.0),
  (38, 'Isiah Thomas', '1984-85', 21.2, 4.5, 13.9, 2.3, 0.3),
  (39, 'Dwight Howard', '2010-11', 22.9, 14.1, 1.4, 1.4, 2.4),
  (40, 'Bob Pettit', '1961-62', 31.1, 18.7, 3.7, 1.0, 1.0),
  (41, 'Shai Gilgeous-Alexander', '2024-25', 32.7, 5.0, 6.4, 1.7, 1.0),
  (42, 'Jayson Tatum', '2022-23', 30.1, 8.8, 4.6, 1.1, 0.7),
  (43, 'Ben Wallace', '2002-03', 6.9, 15.4, 1.6, 1.4, 3.2),
  (44, 'Draymond Green', '2015-16', 14.0, 9.5, 7.4, 1.5, 1.4),
  (45, 'Rajon Rondo', '2011-12', 11.9, 4.8, 11.7, 1.8, 0.1),
  (46, 'Dikembe Mutombo', '1995-96', 11.0, 11.8, 1.5, 0.4, 4.5),
  (47, 'Gary Payton', '1999-00', 24.2, 6.5, 8.9, 1.9, 0.2),
  (48, 'Reggie Miller', '1989-90', 24.6, 3.6, 3.8, 1.3, 0.2),
  (49, 'Tony Allen', '2012-13', 8.9, 4.6, 1.4, 1.6, 0.4),
  (50, 'Tracy McGrady', '2002-03', 32.1, 6.5, 5.5, 1.7, 0.8),
  (51, 'Vince Carter', '2000-01', 27.6, 5.5, 3.9, 1.5, 1.1),
  (52, 'Paul Pierce', '2005-06', 26.8, 6.7, 4.7, 1.4, 0.4),
  (53, 'Ray Allen', '2006-07', 26.4, 4.5, 4.1, 1.5, 0.2),
  (54, 'Carmelo Anthony', '2012-13', 28.7, 6.9, 2.6, 0.8, 0.5),
  (55, 'Chris Webber', '2000-01', 27.1, 11.1, 4.2, 1.3, 1.7),
  (56, 'Pau Gasol', '2008-09', 18.9, 9.6, 3.5, 0.6, 1.0),
  (57, 'Tony Parker', '2012-13', 20.3, 3.0, 7.6, 0.8, 0.1),
  (58, 'Manu Ginobili', '2007-08', 19.5, 4.8, 4.5, 1.5, 0.4),
  (59, 'Jason Kidd', '2002-03', 18.7, 6.3, 8.9, 2.2, 0.3),
  (60, 'Kevin McHale', '1986-87', 26.1, 9.9, 2.6, 0.5, 2.2),
  (61, 'Dominique Wilkins', '1985-86', 30.3, 7.9, 2.6, 1.8, 0.6),
  (62, 'George Gervin', '1979-80', 33.1, 5.2, 2.6, 1.4, 1.0),
  (63, 'Julius Erving', '1980-81', 24.6, 8.0, 4.4, 2.1, 1.8),
  (64, 'Rick Barry', '1974-75', 30.6, 5.7, 6.2, 2.9, 0.4),
  (65, 'Bob McAdoo', '1974-75', 34.5, 14.1, 2.2, 1.1, 2.1),
  (66, 'Bill Walton', '1976-77', 18.6, 14.4, 3.8, 1.0, 3.2),
  (67, 'Pete Maravich', '1976-77', 31.1, 5.1, 5.4, 1.2, 0.3),
  (68, 'Clyde Drexler', '1991-92', 25.0, 6.6, 6.7, 1.8, 0.9),
  (69, 'James Worthy', '1990-91', 21.4, 4.6, 3.5, 1.3, 0.4),
  (70, 'Alonzo Mourning', '1999-00', 21.7, 9.5, 1.6, 0.5, 3.7),
  (71, 'Grant Hill', '1996-97', 21.4, 9.0, 7.3, 1.8, 0.6),
  (72, 'Penny Hardaway', '1995-96', 21.7, 4.3, 7.1, 2.0, 0.5),
  (73, 'Kevin Love', '2013-14', 26.1, 12.5, 4.4, 0.8, 0.5),
  (74, 'Blake Griffin', '2013-14', 24.1, 9.5, 3.9, 1.2, 0.6),
  (75, 'Damian Lillard', '2019-20', 30.0, 4.3, 8.0, 1.1, 0.3),
  (76, 'Jimmy Butler', '2016-17', 23.9, 6.2, 5.5, 1.9, 0.4),
  (77, 'Paul George', '2018-19', 28.0, 8.2, 4.1, 2.2, 0.4),
  (78, 'Kyrie Irving', '2016-17', 25.2, 3.2, 5.8, 1.2, 0.3),
  (79, 'Devin Booker', '2022-23', 27.8, 4.5, 5.5, 1.0, 0.3),
  (80, 'Anthony Edwards', '2024-25', 27.6, 5.7, 4.5, 1.2, 0.6),
  (81, 'Victor Wembanyama', '2024-25', 24.3, 11.0, 3.7, 1.1, 3.8),
  (82, 'Jalen Brunson', '2023-24', 28.7, 3.6, 6.7, 0.9, 0.2),
  (83, 'Donovan Mitchell', '2022-23', 28.3, 4.3, 4.4, 1.5, 0.4),
  (84, 'Ja Morant', '2021-22', 27.4, 5.7, 6.7, 1.2, 0.4),
  (85, 'Trae Young', '2021-22', 28.4, 3.7, 9.7, 0.9, 0.1),
  (86, 'Derrick Rose', '2010-11', 25.0, 4.1, 7.7, 1.0, 0.6),
  (87, 'Yao Ming', '2006-07', 25.0, 9.4, 2.0, 0.4, 2.0),
  (88, 'Amar''e Stoudemire', '2007-08', 25.2, 9.1, 1.5, 0.8, 2.1),
  (89, 'Chris Bosh', '2009-10', 24.0, 10.8, 2.4, 0.6, 1.0),
  (90, 'Rudy Gobert', '2016-17', 14.0, 12.8, 1.2, 0.6, 2.6),
  (91, 'Klay Thompson', '2018-19', 21.5, 3.8, 2.4, 1.1, 0.6),
  (92, 'Kevin Johnson', '1990-91', 22.2, 3.5, 10.1, 2.1, 0.1),
  (93, 'Tim Hardaway', '1991-92', 23.4, 3.8, 10.0, 2.0, 0.2),
  (94, 'Bernard King', '1984-85', 32.9, 5.8, 3.7, 1.3, 0.3),
  (95, 'Adrian Dantley', '1983-84', 30.6, 5.7, 3.9, 0.8, 0.1),
  (96, 'Dave Cowens', '1975-76', 19.0, 16.0, 4.2, 1.2, 0.9),
  (97, 'Robert Parish', '1981-82', 19.9, 10.8, 1.8, 0.9, 2.4),
  (98, 'Walt Frazier', '1971-72', 23.2, 6.7, 5.8, 2.0, 0.2),
  (99, 'Tiny Archibald', '1972-73', 34.0, 2.8, 11.4, 1.6, 0.2),
  (100, 'Gilbert Arenas', '2006-07', 28.4, 4.6, 6.0, 1.9, 0.2),
  (101, 'Steve Francis', '2000-01', 19.9, 6.9, 6.5, 1.8, 0.4),
  (102, 'Baron Davis', '2003-04', 22.9, 4.3, 7.5, 2.4, 0.4),
  (103, 'Chauncey Billups', '2005-06', 18.5, 3.1, 8.6, 0.9, 0.1),
  (104, 'Rasheed Wallace', '2001-02', 19.3, 8.2, 1.9, 1.3, 1.3),
  (105, 'Jermaine O''Neal', '2003-04', 20.1, 10.0, 2.1, 0.8, 2.6),
  (106, 'Elton Brand', '2005-06', 24.7, 10.0, 2.6, 1.0, 2.5),
  (107, 'Shawn Marion', '2005-06', 21.8, 11.8, 1.8, 2.0, 1.7),
  (108, 'Joe Johnson', '2006-07', 25.0, 4.2, 4.4, 1.1, 0.2),
  (109, 'Deron Williams', '2008-09', 19.4, 2.9, 10.7, 1.1, 0.3),
  (110, 'Brandon Roy', '2008-09', 22.6, 4.7, 5.1, 1.1, 0.3),
  (111, 'Andrei Kirilenko', '2003-04', 16.5, 8.1, 3.1, 1.9, 2.8),
  (112, 'Peja Stojakovic', '2003-04', 24.2, 6.3, 2.1, 1.3, 0.2),
  (113, 'Michael Redd', '2006-07', 26.7, 3.7, 2.3, 1.2, 0.2),
  (114, 'Kyle Lowry', '2015-16', 21.2, 4.7, 6.4, 2.1, 0.4),
  (115, 'DeMar DeRozan', '2016-17', 27.3, 5.2, 3.9, 1.1, 0.2),
  (116, 'Kemba Walker', '2018-19', 25.6, 4.4, 5.9, 1.2, 0.4),
  (117, 'John Wall', '2016-17', 23.1, 4.2, 10.7, 2.0, 0.6),
  (118, 'Bradley Beal', '2019-20', 30.5, 4.2, 6.1, 1.2, 0.4),
  (119, 'Karl-Anthony Towns', '2017-18', 21.3, 12.3, 2.4, 0.8, 1.4),
  (120, 'Zion Williamson', '2020-21', 27.0, 7.2, 3.7, 0.9, 0.6),
  (121, 'Jaylen Brown', '2023-24', 23.0, 5.5, 3.6, 1.2, 0.5),
  (122, 'Bam Adebayo', '2022-23', 20.4, 9.2, 3.2, 1.2, 0.8),
  (123, 'Domantas Sabonis', '2023-24', 19.4, 13.7, 8.2, 0.9, 0.6),
  (124, 'Tyrese Haliburton', '2023-24', 20.1, 3.9, 10.9, 1.2, 0.7),
  (125, 'De''Aaron Fox', '2022-23', 25.0, 4.2, 6.1, 1.1, 0.3),
  (126, 'Pascal Siakam', '2019-20', 22.9, 7.3, 3.5, 1.0, 0.9),
  (127, 'LaMarcus Aldridge', '2014-15', 23.4, 10.2, 1.7, 0.7, 1.0),
  (128, 'DeMarcus Cousins', '2016-17', 27.0, 11.0, 4.6, 1.4, 1.3),
  (129, 'Marc Gasol', '2014-15', 17.4, 7.8, 3.8, 0.9, 1.6),
  (130, 'Tyson Chandler', '2011-12', 11.3, 9.9, 0.9, 0.9, 1.4),
  (131, 'Andre Drummond', '2015-16', 16.2, 14.8, 0.8, 1.5, 1.4),
  (132, 'Paolo Banchero', '2024-25', 25.9, 7.5, 4.8, 0.8, 0.6),
  (133, 'Cade Cunningham', '2024-25', 26.1, 6.1, 9.1, 1.0, 0.8),
  (134, 'Jamal Murray', '2023-24', 21.2, 4.1, 6.5, 1.0, 0.7),
  (135, 'Jrue Holiday', '2020-21', 17.7, 4.5, 6.1, 1.6, 0.6),
  (136, 'Isaiah Thomas', '2016-17', 28.9, 2.7, 5.9, 0.9, 0.2),
  (137, 'Richard Hamilton', '2005-06', 20.1, 3.2, 3.4, 0.7, 0.2),
  (138, 'Stephon Marbury', '2000-01', 23.9, 3.1, 7.6, 1.2, 0.1),
  (139, 'Antoine Walker', '2001-02', 22.1, 8.8, 5.0, 1.5, 0.5),
  (140, 'Lauri Markkanen', '2022-23', 25.6, 8.6, 1.9, 0.6, 0.6),
  (141, 'Alperen Sengun', '2023-24', 21.1, 9.3, 5.0, 1.2, 0.7),
  (142, 'Andre Iguodala', '2007-08', 19.9, 5.4, 4.8, 2.1, 0.6),
  (143, 'Zach LaVine', '2018-19', 23.7, 4.7, 4.5, 1.0, 0.4),
  (144, 'Al Horford', '2010-11', 15.3, 9.3, 3.5, 0.8, 1.0)
on conflict (id) do update set name = excluded.name, season = excluded.season, pts = excluded.pts, reb = excluded.reb,
  ast = excluded.ast, stl = excluded.stl, blk = excluded.blk;

-- Each legend's position that season, as Basketball-Reference's per-game table lists it.
update auc.legends l set pos = v.pos from (values
  (0, 'C'),
  (1, 'SG'),
  (2, 'SF'),
  (3, 'C'),
  (4, 'PG'),
  (5, 'SF'),
  (6, 'C'),
  (7, 'SG'),
  (8, 'PG'),
  (9, 'SF'),
  (10, 'PF'),
  (11, 'C'),
  (12, 'PG'),
  (13, 'C'),
  (14, 'C'),
  (15, 'PF'),
  (16, 'PG'),
  (17, 'PG'),
  (18, 'PG'),
  (19, 'SG'),
  (20, 'PF'),
  (21, 'PF'),
  (22, 'PF'),
  (23, 'PF'),
  (24, 'C'),
  (25, 'C'),
  (26, 'SF'),
  (27, 'SG'),
  (28, 'PG'),
  (29, 'PG'),
  (30, 'PG'),
  (31, 'PG'),
  (32, 'C'),
  (33, 'PF'),
  (34, 'SF'),
  (35, 'SF'),
  (36, 'PF'),
  (37, 'C'),
  (38, 'PG'),
  (39, 'C'),
  (40, 'PF'),
  (41, 'PG'),
  (42, 'SF'),
  (43, 'C'),
  (44, 'PF'),
  (45, 'PG'),
  (46, 'C'),
  (47, 'PG'),
  (48, 'SG'),
  (49, 'SG'),
  (50, 'SG'),
  (51, 'SF'),
  (52, 'SF'),
  (53, 'SG'),
  (54, 'PF'),
  (55, 'PF'),
  (56, 'C'),
  (57, 'PG'),
  (58, 'SG'),
  (59, 'PG'),
  (60, 'PF'),
  (61, 'SF'),
  (62, 'SG'),
  (63, 'SF'),
  (64, 'SF'),
  (65, 'C'),
  (66, 'C'),
  (67, 'SG'),
  (68, 'SG'),
  (69, 'SF'),
  (70, 'C'),
  (71, 'SF'),
  (72, 'PG'),
  (73, 'PF'),
  (74, 'PF'),
  (75, 'PG'),
  (76, 'SF'),
  (77, 'SF'),
  (78, 'PG'),
  (79, 'SG'),
  (80, 'SG'),
  (81, 'C'),
  (82, 'PG'),
  (83, 'SG'),
  (84, 'PG'),
  (85, 'PG'),
  (86, 'PG'),
  (87, 'C'),
  (88, 'C'),
  (89, 'C'),
  (90, 'C'),
  (91, 'SG'),
  (92, 'PG'),
  (93, 'PG'),
  (94, 'SF'),
  (95, 'SF'),
  (96, 'C'),
  (97, 'C'),
  (98, 'PG'),
  (99, 'PG'),
  (100, 'PG'),
  (101, 'PG'),
  (102, 'PG'),
  (103, 'PG'),
  (104, 'PF'),
  (105, 'PF'),
  (106, 'PF'),
  (107, 'PF'),
  (108, 'SG'),
  (109, 'PG'),
  (110, 'SG'),
  (111, 'PF'),
  (112, 'SF'),
  (113, 'SF'),
  (114, 'PG'),
  (115, 'SG'),
  (116, 'PG'),
  (117, 'PG'),
  (118, 'SG'),
  (119, 'C'),
  (120, 'PF'),
  (121, 'SF'),
  (122, 'C'),
  (123, 'C'),
  (124, 'PG'),
  (125, 'PG'),
  (126, 'PF'),
  (127, 'PF'),
  (128, 'C'),
  (129, 'C'),
  (130, 'C'),
  (131, 'C'),
  (132, 'PF'),
  (133, 'PG'),
  (134, 'PG'),
  (135, 'PG'),
  (136, 'PG'),
  (137, 'SG'),
  (138, 'PG'),
  (139, 'PF'),
  (140, 'PF'),
  (141, 'C'),
  (142, 'SF'),
  (143, 'SG'),
  (144, 'C')
) v(id, pos) where l.id = v.id;

-- Estimated steals and blocks for the nine legends from before 1973-74, when they started being tracked:
--   Wilt: 5.4 blocks, his full 1972-73 count (Basketball-Reference); Russell: 5.5 blocks, his average in the 13 games
--   where his and Wilt's blocks were both reported (Basketball-Reference's newspaper research).
--   Kareem, Oscar, West, Frazier, Tiny Archibald: their 1973-74 official numbers.
--   Anything still missing comes from the closest tracked legend at the same position by points, rebounds and assists:
--   Wilt's steals from McAdoo, Russell's from Cowens, Baylor's from Bird, Pettit's from Giannis.
update auc.legends set est = true where id in (0, 3, 12, 13, 26, 27, 40, 98, 99);

-- Heights, as listed on each player's Basketball-Reference page (feet-inches).
update auc.legends l set ht = v.ht from (values
  (0, '7-1'),
  (1, '6-6'),
  (2, '6-9'),
  (3, '7-2'),
  (4, '6-9'),
  (5, '6-9'),
  (6, '7-1'),
  (7, '6-6'),
  (8, '6-2'),
  (9, '6-11'),
  (10, '6-11'),
  (11, '7-0'),
  (12, '6-5'),
  (13, '6-10'),
  (14, '6-11'),
  (15, '6-11'),
  (16, '6-4'),
  (17, '6-5'),
  (18, '6-0'),
  (19, '6-4'),
  (20, '7-0'),
  (21, '6-11'),
  (22, '6-9'),
  (23, '6-6'),
  (24, '7-1'),
  (25, '6-10'),
  (26, '6-5'),
  (27, '6-3'),
  (28, '6-1'),
  (29, '6-3'),
  (30, '6-0'),
  (31, '6-8'),
  (32, '7-0'),
  (33, '6-7'),
  (34, '6-8'),
  (35, '6-6'),
  (36, '6-10'),
  (37, '7-0'),
  (38, '6-1'),
  (39, '6-10'),
  (40, '6-9'),
  (41, '6-6'),
  (42, '6-8'),
  (43, '6-9'),
  (44, '6-6'),
  (45, '6-1'),
  (46, '7-2'),
  (47, '6-4'),
  (48, '6-7'),
  (49, '6-4'),
  (50, '6-8'),
  (51, '6-6'),
  (52, '6-7'),
  (53, '6-5'),
  (54, '6-7'),
  (55, '6-10'),
  (56, '7-0'),
  (57, '6-2'),
  (58, '6-6'),
  (59, '6-4'),
  (60, '6-10'),
  (61, '6-8'),
  (62, '6-7'),
  (63, '6-7'),
  (64, '6-7'),
  (65, '6-9'),
  (66, '6-11'),
  (67, '6-5'),
  (68, '6-7'),
  (69, '6-9'),
  (70, '6-10'),
  (71, '6-8'),
  (72, '6-7'),
  (73, '6-10'),
  (74, '6-9'),
  (75, '6-2'),
  (76, '6-6'),
  (77, '6-8'),
  (78, '6-2'),
  (79, '6-5'),
  (80, '6-4'),
  (81, '7-4'),
  (82, '6-2'),
  (83, '6-2'),
  (84, '6-2'),
  (85, '6-2'),
  (86, '6-3'),
  (87, '7-6'),
  (88, '6-10'),
  (89, '6-11'),
  (90, '7-1'),
  (91, '6-5'),
  (92, '6-1'),
  (93, '6-0'),
  (94, '6-7'),
  (95, '6-5'),
  (96, '6-9'),
  (97, '7-1'),
  (98, '6-4'),
  (99, '6-1'),
  (100, '6-4'),
  (101, '6-3'),
  (102, '6-3'),
  (103, '6-3'),
  (104, '6-11'),
  (105, '6-11'),
  (106, '6-9'),
  (107, '6-7'),
  (108, '6-7'),
  (109, '6-3'),
  (110, '6-6'),
  (111, '6-9'),
  (112, '6-10'),
  (113, '6-6'),
  (114, '6-0'),
  (115, '6-6'),
  (116, '6-0'),
  (117, '6-3'),
  (118, '6-4'),
  (119, '7-0'),
  (120, '6-6'),
  (121, '6-6'),
  (122, '6-9'),
  (123, '6-10'),
  (124, '6-5'),
  (125, '6-3'),
  (126, '6-8'),
  (127, '6-11'),
  (128, '6-10'),
  (129, '6-11'),
  (130, '7-0'),
  (131, '6-11'),
  (132, '6-10'),
  (133, '6-6'),
  (134, '6-4'),
  (135, '6-4'),
  (136, '5-9'),
  (137, '6-7'),
  (138, '6-2'),
  (139, '6-9'),
  (140, '7-1'),
  (141, '6-11'),
  (142, '6-6'),
  (143, '6-5'),
  (144, '6-8')
) v(id, ht) where l.id = v.id;
