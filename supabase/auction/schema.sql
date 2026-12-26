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
