-- 17-0 Auction: a fantasy football auction draft for 2-4 players, each on their own phone. Server rules for Supabase.
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
--
-- Every team gets $25 for each player in the draft ($50 each with 2, $100 each with 4) and bids on legends one at
-- a time. Every bid restarts a 6-second clock; when it runs out the high bidder gets him. You must keep $1 for
-- every empty spot. A team is 9 spots: QB, RB, WR, TE, three FLEX (RB, WR or TE), K and DEF. Once every team is
-- full, the most fantasy points wins.

drop schema if exists fb cascade;
create schema fb;

create table fb.legends (
  id     int primary key,
  name   text not null,
  season int not null,
  pos    text not null,                            -- QB, RB, WR, TE, K or DEF
  g      int not null,                             -- games played that season
  fp     numeric not null,                         -- fantasy points per game x 17 (what counts)
  raw    numeric not null,                         -- the season's actual fantasy points
  st     jsonb not null                            -- the stat line, by position
);

create table fb.rooms (
  id         uuid primary key default gen_random_uuid(),
  code       text unique not null,
  host_id    uuid,
  phase      text not null default 'lobby',     -- lobby | auction | done | closed
  era        text not null default 'all',      -- all: every decade | new: 2000 and later
  fifty      boolean not null default false,   -- Board: the draft only uses 15 random legends per player
  board      int[],                            -- those legends (null when the option is off)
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
  res        jsonb,                             -- the final scores and the champ
  version    bigint not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table fb.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references fb.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  seat      int,                                -- 0 red, 1 blue, 2 green, 3 yellow, while drafting
  money     int not null default 50,
  ros       jsonb not null default '[]',        -- [{id, price}]
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on fb.players (room_id);

drop table if exists public.fb_pings;
create table public.fb_pings (room_id uuid primary key, version bigint not null);
alter table public.fb_pings enable row level security;
create policy "anyone can read pings" on public.fb_pings for select using (true);
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.fb_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function fb.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;
create function fb.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function fb.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update fb.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.fb_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function fb.gen_code() returns text language plpgsql as $$
declare alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ'; c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from fb.rooms where code = c);
  end loop;
  return c;
end $$;

create function fb.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from fb.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function fb.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from fb.players where room_id = rid and not has_left and fb.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update fb.rooms set host_id = nh where id = rid; end if;
end $$;

-- Which legends a draft uses. 'new' keeps seasons from 2000 on.
create function fb.in_era(p_season int, p_era text) returns boolean language sql immutable as $$
  select p_era <> 'new' or p_season >= 2000
$$;

-- Roster spots: QB, RB, WR, TE, FLEX x3 (RB, WR or TE), K, DEF.
create function fb.slots() returns int language sql immutable as $$ select 9 $$;

-- Empty spots, and the most a player can bid: keep $1 for every other empty spot.
create function fb.open_slots(p fb.players) returns int language sql immutable as $$
  select fb.slots() - jsonb_array_length(p.ros)
$$;
create function fb.max_bid(p fb.players) returns int language sql immutable as $$
  select case when fb.open_slots(p) <= 0 then 0 else p.money - (fb.open_slots(p) - 1) end
$$;
create function fb.can_top(p fb.players, cur int) returns boolean language sql immutable as $$
  select fb.open_slots(p) > 0 and fb.max_bid(p) > cur
$$;

create function fb.seat(rid uuid, s int) returns fb.players language sql stable as $$
  select * from fb.players where room_id = rid and seat = s limit 1
$$;

-- How many of a position a team has.
create function fb.n_pos(p fb.players, ps text) returns int language sql stable as $$
  select count(*)::int from jsonb_array_elements(p.ros) r join fb.legends l on l.id = (r ->> 'id')::int where l.pos = ps
$$;

-- Does this team still have a spot for a player at that position? QB, K and DEF: one each.
-- RB, WR and TE: their own spot, then any of the three FLEX spots.
create function fb.fits(p fb.players, ps text) returns boolean language sql stable as $$
  select fb.open_slots(p) > 0 and case
    when ps in ('QB', 'K', 'DEF') then fb.n_pos(p, ps) = 0
    else fb.n_pos(p, ps) = 0
      or greatest(fb.n_pos(p, 'RB') - 1, 0) + greatest(fb.n_pos(p, 'WR') - 1, 0) + greatest(fb.n_pos(p, 'TE') - 1, 0) < 3
  end
$$;

-- Legends at a position still up for grabs in this draft (the mode, and the board when it's on).
create function fb.avail(rid uuid, ps text) returns int language sql stable as $$
  select count(*)::int from fb.legends l, fb.rooms rm
   where rm.id = rid and l.pos = ps and fb.in_era(l.season, rm.era) and (rm.board is null or l.id = any (rm.board))
     and not exists (select 1 from fb.players pl, jsonb_array_elements(pl.ros) r where pl.room_id = rid and (r ->> 'id')::int = l.id)
$$;

-- Teams in the draft with no player at that position yet.
create function fb.lacking(rid uuid, ps text) returns int language sql stable as $$
  select count(*)::int from fb.players p where p.room_id = rid and p.seat is not null and fb.n_pos(p, ps) = 0
$$;

-- fits, plus: an extra RB, WR or TE (for a FLEX spot) only while enough are left for every team that has none yet.
create function fb.room_fits(rid uuid, p fb.players, ps text) returns boolean language sql stable as $$
  select fb.fits(p, ps) and (ps not in ('RB', 'WR', 'TE') or fb.n_pos(p, ps) = 0 or fb.avail(rid, ps) - 1 >= fb.lacking(rid, ps))
$$;

-- Seats that still have an empty spot.
create function fb.drafting(rid uuid) returns int[] language sql stable as $$
  select coalesce(array_agg(seat order by seat), '{}') from fb.players where room_id = rid and seat is not null and jsonb_array_length(ros) < fb.slots()
$$;

-- Board: 15 random legends per player from the mode, with enough of every position for every team to fill up:
-- one QB, RB, WR, TE, K and DEF each, plus three more RB/WR/TE for the FLEX spots.
create function fb.make_board(p_era text, p_n int) returns int[] language plpgsql as $$
declare b int[] := '{}'; ps text;
begin
  foreach ps in array array['QB', 'RB', 'WR', 'TE', 'K', 'DEF'] loop
    b := b || array(select id from fb.legends where pos = ps and fb.in_era(season, p_era) order by random() limit p_n);
  end loop;
  b := b || array(select id from fb.legends where pos in ('RB', 'WR', 'TE') and fb.in_era(season, p_era) and not (id = any (b)) order by random() limit 3 * p_n);
  b := b || array(select id from fb.legends where fb.in_era(season, p_era) and not (id = any (b)) order by random() limit 15 * p_n - cardinality(b));
  return array(select x from unnest(b) x order by random());
end $$;

-- Seats that can still take legend lid: a spot that fits his position.
create function fb.eligible(rid uuid, lid int) returns int[] language sql stable as $$
  select coalesce(array_agg(p.seat order by p.seat), '{}') from fb.players p
   where p.room_id = rid and p.seat is not null and fb.room_fits(rid, p, (select pos from fb.legends where id = lid))
$$;

-- The high bidder gets him.
create function fb.sell(rid uuid) returns void language plpgsql as $$
declare rm fb.rooms; lid int;
begin
  select * into rm from fb.rooms where id = rid;
  lid := rm.pool[rm.pos + 1];
  update fb.players set money = money - rm.bid, ros = ros || jsonb_build_array(jsonb_build_object('id', lid, 'price', rm.bid))
   where room_id = rid and seat = rm.lead;
  update fb.rooms set sold = jsonb_build_object('who', rm.lead, 'id', lid, 'price', rm.bid), sold_at = now(), ends_at = null where id = rid;
end $$;

-- Final score: every team's fantasy points added up. Most points is champ (a dead tie is a coin flip).
create function fb.finish(rid uuid) returns void language plpgsql as $$
declare n int; sc numeric[]; seeds int[]; t numeric; s int;
begin
  select nseats into n from fb.rooms where id = rid;
  sc := array_fill(0::numeric, array[n]);
  for s in 0..n - 1 loop
    select coalesce(sum(l.fp), 0) into t
      from fb.players pl, jsonb_array_elements(pl.ros) r, fb.legends l
     where pl.room_id = rid and pl.seat = s and l.id = (r ->> 'id')::int;
    sc[s + 1] := t;
  end loop;
  select array_agg(k order by sc[k + 1] desc, random()) into seeds from generate_series(0, n - 1) k;
  update fb.rooms set phase = 'done', res = jsonb_build_object(
    'sc', to_jsonb(array(select round(v, 1) from unnest(sc) with ordinality u(v, o) order by o)),
    'seeds', to_jsonb(seeds), 'champ', seeds[1]) where id = rid;
end $$;

-- Next legend up. Positions nobody still has room for never come up. Once every roster is full, add up the points.
create function fb.advance(rid uuid) returns void language plpgsql as $$
declare rm fb.rooms; taken int[]; d int[]; guard int := 0;
begin
  update fb.rooms set sold = null, sold_at = null, pos = pos + 1, bid = 0, lead = -1, ends_at = null, skips = '{}', sellnow = '{}' where id = rid returning * into rm;
  d := fb.drafting(rid);
  if cardinality(d) = 0 then
    perform fb.finish(rid); return;
  end if;
  loop
    if rm.pos >= cardinality(rm.pool) then
      select array_agg((r ->> 'id')::int) into taken from fb.players pl, jsonb_array_elements(pl.ros) r where pl.room_id = rid;
      update fb.rooms set pool = pool || array(select id from fb.legends where not (id = any (coalesce(taken, '{}'))) and fb.in_era(season, rm.era)
                                                   and (rm.board is null or id = any (rm.board)) order by random())
       where id = rid returning * into rm;
    end if;
    exit when cardinality(fb.eligible(rid, rm.pool[rm.pos + 1])) > 0 or guard > 400;
    update fb.rooms set pos = pos + 1 where id = rid returning * into rm;
    guard := guard + 1;
  end loop;
  -- Drafting alone and your one skip is used: he's yours for $1. (Board on: you pick from the board instead.)
  if rm.board is null and rm.solo_skips >= 1 and cardinality(d) = 1 then
    update fb.rooms set bid = 1, lead = d[1] where id = rid;
    perform fb.sell(rid);
  end if;
end $$;

-- The clock: sells when it runs out, and moves on after the "Sold!" moment. Runs whenever a phone checks in.
create function fb.tick(rid uuid) returns void language plpgsql as $$
declare rm fb.rooms; changed boolean := false;
begin
  select * into rm from fb.rooms where id = rid for update;
  if not found then return; end if;
  -- After a game, the host leaving (or their phone going quiet for 10 seconds) closes it.
  if rm.phase = 'done' and (now() >= rm.closes_at
      or (rm.closes_at is null and not exists (select 1 from fb.players where id = rm.host_id and not has_left and last_seen > now() - interval '10 seconds'))) then
    update fb.rooms set phase = 'closed', closes_at = null where id = rid;
    perform fb.bump(rid);
    return;
  end if;
  if rm.closes_at is null and not exists (select 1 from fb.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform fb.pick_host(rid);
    if (select host_id from fb.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'auction' then
    if rm.sold is null and rm.lead >= 0 and rm.ends_at is not null and now() >= rm.ends_at then
      perform fb.sell(rid); changed := true;
    elsif rm.sold is not null and now() >= rm.sold_at + interval '1.6 seconds' then
      perform fb.advance(rid); changed := true;
    end if;
  end if;
  if changed then perform fb.bump(rid); end if;
end $$;

create function fb.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm fb.rooms;
begin
  select * into rm from fb.rooms where id = rid;
  return jsonb_build_object(
    'now', fb.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'era', rm.era, 'fifty', rm.fifty, 'board', to_jsonb(rm.board),
      'up', case when rm.phase = 'auction' then rm.pool[rm.pos + 1] end, 'pick', rm.pos,
      'nseats', rm.nseats, 'bid', rm.bid, 'lead', rm.lead, 'skips', to_jsonb(rm.skips), 'sellnow', to_jsonb(rm.sellnow), 'solo_skips', rm.solo_skips, 'ends_at', fb.ms(rm.ends_at), 'sold', rm.sold, 'sold_at', fb.ms(rm.sold_at), 'res', rm.res, 'closes_at', fb.ms(rm.closes_at)),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'seat', p.seat, 'money', p.money,
        'ros', p.ros, 'open', fb.open_slots(p), 'max', fb.max_bid(p), 'connected', fb.connected(p.last_seen)) order by p.seat nulls last, p.joined_at), '[]'::jsonb)
      from fb.players p where p.room_id = rid and (not p.has_left or (p.seat is not null and rm.phase <> 'lobby'))));
end $$;

create function fb.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from fb.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  if exists (select 1 from fb.rooms where id = rid and phase = 'closed') then raise exception 'The host left, so that game closed.' using errcode = 'P0002'; end if;
  select id into pid from fb.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from fb.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from fb.rooms where id = rid for update skip locked;
  if found then update fb.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.fb_legends() returns jsonb
language sql stable security definer set search_path = fb, public, pg_temp as $$
  select jsonb_agg(jsonb_build_array(name, season, pos, g, fp, raw, st) order by id) from fb.legends
$$;

create or replace function public.fb_current_lobby() returns jsonb
language sql stable security definer set search_path = fb, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from fb.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from fb.players where room_id = r.id and not has_left))
  from fb.rooms r
  where exists (select 1 from fb.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
    and r.phase <> 'closed'
    and not (r.phase = 'done' and (r.closes_at is not null
             or not exists (select 1 from fb.players h where h.id = r.host_id and not h.has_left and h.last_seen > now() - interval '10 seconds')))
  order by r.created_at desc limit 1
$$;

create or replace function public.fb_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.fb_pings where room_id in (select id from fb.rooms where updated_at < now() - interval '12 hours');
  delete from fb.rooms where updated_at < now() - interval '12 hours';
  insert into fb.rooms (code) values (fb.gen_code()) returning id into rid;
  insert into fb.players (room_id, token, nickname) values (rid, p_token, fb.clean_nick(rid, p_nickname)) returning id into pid;
  update fb.rooms set host_id = pid where id = rid;
  perform fb.bump(rid);
  return fb.state(rid, pid);
end $$;

create or replace function public.fb_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare rm fb.rooms; pid uuid; n int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from fb.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found or rm.phase = 'closed' then raise exception 'That lobby has closed.'; end if;
  select id into pid from fb.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update fb.players set has_left = false, last_seen = now() where id = pid;
    if pid = rm.host_id then update fb.rooms set closes_at = null where id = rm.id; end if;   -- the host came back in time
  else
    select count(*) into n from fb.players where room_id = rm.id and not has_left;
    if n >= 4 then raise exception 'That draft is full (4 players).'; end if;
    if rm.phase = 'auction' then raise exception 'A draft is already under way. Join the next one.'; end if;
    insert into fb.players (room_id, token, nickname) values (rm.id, p_token, fb.clean_nick(rm.id, p_nickname)) returning id into pid;
  end if;
  perform fb.bump(rm.id);
  return fb.state(rm.id, pid);
end $$;

create or replace function public.fb_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare a record;
begin
  a := fb.auth(p_code, p_token);
  perform fb.tick(a.rid);
  return fb.state(a.rid, a.pid);
end $$;

-- Host starts the draft with everyone here, up to 4 (after a game, anyone can start the rematch): the host is red, then blue, green, yellow in
-- the order they joined. $25 a team for every player in the draft, and empty rosters.
create or replace function public.fb_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare a record; rm fb.rooms; n int;
begin
  a := fb.auth(p_code, p_token);
  select * into rm from fb.rooms where id = a.rid for update;
  if rm.phase = 'auction' then return fb.state(a.rid, a.pid); end if;
  if rm.phase = 'done' then
    -- Rematch: anyone can start it. If the host is gone, whoever tapped it takes over.
    if not exists (select 1 from fb.players where id = rm.host_id and not has_left and fb.connected(last_seen)) then
      update fb.rooms set host_id = a.pid where id = a.rid returning * into rm;
    end if;
  elsif rm.host_id is distinct from a.pid then raise exception 'Only the host can start the draft.';
  end if;
  select least(count(*), 4) into n from fb.players where room_id = a.rid and not has_left and fb.connected(last_seen);
  if n < 2 then raise exception 'You need 2 players to start.'; end if;
  update fb.players set seat = null where room_id = a.rid;
  update fb.players p set seat = q.s, money = 25 * n, ros = '[]'
    from (select id, (row_number() over (order by (id = rm.host_id) desc, joined_at, id) - 1)::int s from fb.players
           where room_id = a.rid and not has_left and fb.connected(last_seen) order by (id = rm.host_id) desc, joined_at, id limit n) q
   where p.id = q.id;
  update fb.rooms set board = case when rm.fifty then fb.make_board(rm.era, n) end where id = a.rid returning * into rm;
  update fb.rooms set phase = 'auction', nseats = n, pool = coalesce(rm.board, array(select id from fb.legends where fb.in_era(season, rm.era) order by random())), pos = 0, bid = 0, lead = -1,
    skips = '{}', sellnow = '{}', solo_skips = 0, closes_at = null, ends_at = null, sold = null, sold_at = null, res = null where id = a.rid;
  perform fb.bump(a.rid);
  return fb.state(a.rid, a.pid);
end $$;

-- Host picks the mode: 'all' (All-Time, every decade) or 'new' (New School, 2000 and later).
create or replace function public.fb_set_era(p_code text, p_token uuid, p_era text) returns jsonb
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare a record; rm fb.rooms;
begin
  a := fb.auth(p_code, p_token);
  select * into rm from fb.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick the mode.'; end if;
  if rm.phase = 'auction' then raise exception 'Not during a draft.'; end if;
  if p_era not in ('all', 'new') then raise exception 'Unknown mode.'; end if;
  update fb.rooms set era = p_era where id = a.rid;
  perform fb.bump(a.rid);
  return fb.state(a.rid, a.pid);
end $$;

-- Host turns the Board (15 legends per player) on or off.
create or replace function public.fb_set_fifty(p_code text, p_token uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare a record; rm fb.rooms;
begin
  a := fb.auth(p_code, p_token);
  select * into rm from fb.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick the mode.'; end if;
  if rm.phase = 'auction' then raise exception 'Not during a draft.'; end if;
  update fb.rooms set fifty = coalesce(p_on, false) where id = a.rid;
  perform fb.bump(a.rid);
  return fb.state(a.rid, a.pid);
end $$;

-- Board, once every other team is full: pick anyone left on the board for $1.
create or replace function public.fb_pick(p_code text, p_token uuid, p_legend int) returns jsonb
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare a record; rm fb.rooms; me fb.players; lp text;
begin
  a := fb.auth(p_code, p_token);
  perform fb.tick(a.rid);
  select * into rm from fb.rooms where id = a.rid for update;
  select * into me from fb.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null or rm.board is null then raise exception 'There is no board to pick from.'; end if;
  if rm.sold is not null then raise exception 'One moment…'; end if;
  if fb.drafting(a.rid) <> array[me.seat] then raise exception 'You can pick from the board once everyone else is full.'; end if;
  if not (p_legend = any (rm.board)) then raise exception 'He isn''t on the board.'; end if;
  if exists (select 1 from fb.players pl, jsonb_array_elements(pl.ros) r where pl.room_id = a.rid and (r ->> 'id')::int = p_legend) then
    raise exception 'He''s already taken.';
  end if;
  select pos into lp from fb.legends where id = p_legend;
  if not fb.fits(me, lp) then raise exception 'You have no spot left for a %.', lp; end if;
  if not fb.room_fits(a.rid, me, lp) then raise exception 'You''d take the last % someone else still needs.', lp; end if;
  rm.pool[rm.pos + 1] := p_legend;
  update fb.rooms set pool = rm.pool, bid = 1, lead = me.seat, skips = '{}', sellnow = '{}' where id = a.rid;
  perform fb.sell(a.rid);
  perform fb.bump(a.rid);
  return fb.state(a.rid, a.pid);
end $$;

-- Bid. p_amount is the total you're bidding; it has to beat the current bid and fit under your max.
-- If everyone else skipped him (or nobody else has a spot for his position), he's yours for $1.
create or replace function public.fb_bid(p_code text, p_token uuid, p_amount int) returns jsonb
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare a record; rm fb.rooms; me fb.players; amt int; el int[]; others int[]; lastone boolean; lp text;
begin
  a := fb.auth(p_code, p_token);
  perform fb.tick(a.rid);
  select * into rm from fb.rooms where id = a.rid for update;
  select * into me from fb.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null then raise exception 'There is no draft running.'; end if;
  if rm.sold is not null then raise exception 'Too late, he''s gone.'; end if;
  if rm.lead = me.seat then raise exception 'You already have the high bid.'; end if;
  if rm.board is not null and fb.drafting(a.rid) = array[me.seat] then raise exception 'Everyone else is full: pick from the board.'; end if;
  el := fb.eligible(a.rid, rm.pool[rm.pos + 1]);
  if not (me.seat = any (el)) and fb.open_slots(me) > 0 then
    select pos into lp from fb.legends where id = rm.pool[rm.pos + 1];
    if fb.fits(me, lp) then raise exception 'You''d take the last % someone else still needs.', lp; end if;
    raise exception 'You have no spot left for a %.', lp;
  end if;
  if not fb.can_top(me, rm.bid) then raise exception 'You can''t go any higher.'; end if;
  if p_amount is null or p_amount <= rm.bid then raise exception 'Someone just bid $%. Try again.', rm.bid; end if;
  others := array(select x from unnest(el) x where x <> me.seat);
  lastone := rm.bid = 0 and ((cardinality(others) > 0 and others <@ rm.skips)
             or (cardinality(others) = 0 and cardinality(fb.drafting(a.rid)) > 1));
  amt := case when lastone then 1 else least(p_amount, fb.max_bid(me)) end;
  update fb.rooms set bid = amt, lead = me.seat, ends_at = now() + interval '6 seconds', skips = '{}', sellnow = '{}' where id = a.rid;
  if lastone or not exists (select 1 from fb.players p where p.room_id = a.rid and p.seat = any (others) and fb.can_top(p, amt)) then
    perform fb.sell(a.rid);                                                     -- nobody can beat it: sold straight away
  end if;
  perform fb.bump(a.rid);
  return fb.state(a.rid, a.pid);
end $$;

-- Pass on a legend nobody has bid on. He only goes by when everyone who has room for him passes;
-- once all but one have passed, the last one can take him for $1. Drafting alone (every
-- other team is full), you get one skip for the rest of the draft.
create or replace function public.fb_skip(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare a record; rm fb.rooms; me fb.players; d int[]; lp text;
begin
  a := fb.auth(p_code, p_token);
  select * into rm from fb.rooms where id = a.rid for update;
  select * into me from fb.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null then raise exception 'There is no draft running.'; end if;
  if rm.bid > 0 or rm.sold is not null then raise exception 'Someone has already bid on him.'; end if;
  if fb.open_slots(me) <= 0 then raise exception 'Your team is already full.'; end if;
  if rm.board is not null and fb.drafting(a.rid) = array[me.seat] then raise exception 'Everyone else is full: pick from the board.'; end if;
  d := fb.eligible(a.rid, rm.pool[rm.pos + 1]);
  if not (me.seat = any (d)) then
    select pos into lp from fb.legends where id = rm.pool[rm.pos + 1];
    if fb.fits(me, lp) then raise exception 'You''d take the last % someone else still needs.', lp; end if;
    raise exception 'You have no spot left for a %.', lp;
  end if;
  if cardinality(fb.drafting(a.rid)) = 1 then
    -- Drafting alone: one skip for the rest of the draft.
    if rm.solo_skips >= 1 then raise exception 'You''ve used your one skip.'; end if;
    update fb.rooms set solo_skips = solo_skips + 1, sold = jsonb_build_object('who', -1, 'id', rm.pool[rm.pos + 1], 'price', 0), sold_at = now() where id = a.rid;
  else
    if not (me.seat = any (rm.skips)) then
      update fb.rooms set skips = skips || me.seat where id = a.rid returning * into rm;
    end if;
    if d <@ rm.skips then
      update fb.rooms set sold = jsonb_build_object('who', -1, 'id', rm.pool[rm.pos + 1], 'price', 0), sold_at = now() where id = a.rid;
    end if;
  end if;
  perform fb.bump(a.rid);
  return fb.state(a.rid, a.pid);
end $$;

-- "Sold now": once every player who could still top the bid has tapped it, he goes without waiting out the clock.
create or replace function public.fb_sell_now(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare a record; rm fb.rooms; me fb.players; need int[];
begin
  a := fb.auth(p_code, p_token);
  select * into rm from fb.rooms where id = a.rid for update;
  select * into me from fb.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null or rm.lead < 0 or rm.sold is not null then return fb.state(a.rid, a.pid); end if;
  if rm.lead = me.seat then raise exception 'Only the players who''ve been outbid can let him go early.'; end if;
  if not (me.seat = any (rm.sellnow)) then
    update fb.rooms set sellnow = sellnow || me.seat where id = a.rid returning * into rm;
  end if;
  need := array(select p.seat from fb.players p where p.room_id = a.rid and p.seat = any (fb.eligible(a.rid, rm.pool[rm.pos + 1])) and p.seat <> rm.lead and fb.can_top(p, rm.bid));
  if need <@ rm.sellnow then perform fb.sell(a.rid); end if;
  perform fb.bump(a.rid);
  return fb.state(a.rid, a.pid);
end $$;

create or replace function public.fb_back_to_lobby(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare a record; rm fb.rooms;
begin
  a := fb.auth(p_code, p_token);
  select * into rm from fb.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  update fb.players set seat = null where room_id = a.rid;
  update fb.rooms set phase = 'lobby', sold = null, ends_at = null where id = a.rid;
  perform fb.bump(a.rid);
  return fb.state(a.rid, a.pid);
end $$;

create or replace function public.fb_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = fb, public, pg_temp as $$
declare a record; rm fb.rooms; seated boolean;
begin
  a := fb.auth(p_code, p_token);
  select * into rm from fb.rooms where id = a.rid for update;
  select seat is not null into seated from fb.players where id = a.pid;
  update fb.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.phase = 'done' and rm.host_id = a.pid then
    update fb.rooms set closes_at = now() + interval '10 seconds' where id = a.rid;   -- closes unless someone taps Rematch
  elsif rm.host_id = a.pid then perform fb.pick_host(a.rid);
  end if;
  if rm.phase = 'auction' and seated then              -- a team walked out: back to the lobby
    update fb.players set seat = null where room_id = a.rid;
    update fb.rooms set phase = 'lobby', sold = null, ends_at = null where id = a.rid;
  end if;
  perform fb.bump(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema fb from anon, authenticated;
    grant select on public.fb_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname = 'public' and p.proname like 'fb\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
-- 17-0 Auction: the 125 legends (86 of them from 2000 on), each at his best fantasy season (PPR) from Pro-Football-Reference.
-- fp = fantasy points per game x 17, so 14- and 16-game seasons count the same as today's 17. raw = the season's actual total.
-- Kickers: 3 per field goal under 40 yards, 4 from 40-49, 5 from 50+, 1 per extra point.
-- Defenses: 1 per sack, 2 per interception or fumble recovery, 6 per defensive touchdown, 2 per safety, plus a points-allowed
-- bonus from the season average (10 for a shutout down to -4 for 38+ a game).
insert into fb.legends (id, name, season, pos, g, fp, raw, st) values
(0, 'Lamar Jackson', 2019, 'QB', 15, 471.1, 415.7, '{"py":3127,"ptd":36,"int":6,"ry":1206,"rtd":7}'),
(1, 'Aaron Rodgers', 2011, 'QB', 15, 450.4, 397.4, '{"py":4643,"ptd":45,"int":6,"ry":257,"rtd":3}'),
(2, 'Patrick Mahomes', 2018, 'QB', 16, 443.2, 417.1, '{"py":5097,"ptd":50,"int":12,"ry":272,"rtd":2}'),
(3, 'Michael Vick', 2010, 'QB', 12, 439.6, 310.3, '{"py":3018,"ptd":21,"int":6,"ry":676,"rtd":9}'),
(4, 'Peyton Manning', 2013, 'QB', 16, 435.6, 410.0, '{"py":5477,"ptd":55,"int":10,"ry":-31,"rtd":1}'),
(5, 'Jalen Hurts', 2022, 'QB', 15, 428.4, 378.0, '{"py":3701,"ptd":22,"int":6,"ry":760,"rtd":13}'),
(6, 'Josh Allen', 2020, 'QB', 16, 420.9, 396.1, '{"py":4544,"ptd":37,"int":10,"ry":421,"rtd":8}'),
(7, 'Drew Brees', 2011, 'QB', 16, 418.2, 393.6, '{"py":5476,"ptd":46,"int":14,"ry":86,"rtd":1}'),
(8, 'Tom Brady', 2007, 'QB', 16, 414.4, 390.0, '{"py":4806,"ptd":50,"int":8,"ry":98,"rtd":2}'),
(9, 'Cam Newton', 2015, 'QB', 16, 413.4, 389.1, '{"py":3837,"ptd":35,"int":10,"ry":636,"rtd":10}'),
(10, 'Steve Young', 1998, 'QB', 15, 412.8, 364.2, '{"py":4170,"ptd":36,"int":12,"ry":454,"rtd":6}'),
(11, 'Daunte Culpepper', 2004, 'QB', 16, 394.5, 371.3, '{"py":4717,"ptd":39,"int":11,"ry":406,"rtd":2}'),
(12, 'Russell Wilson', 2020, 'QB', 16, 382.3, 359.8, '{"py":4212,"ptd":40,"int":13,"ry":513,"rtd":2}'),
(13, 'Dan Marino', 1984, 'QB', 16, 376.9, 354.7, '{"py":5084,"ptd":48,"int":17,"ry":-7,"rtd":0}'),
(14, 'Andrew Luck', 2014, 'QB', 16, 373.7, 351.7, '{"py":4761,"ptd":40,"int":16,"ry":273,"rtd":3}'),
(15, 'Joe Burrow', 2024, 'QB', 17, 372.8, 372.8, '{"py":4918,"ptd":43,"int":9,"ry":201,"rtd":2}'),
(16, 'Randall Cunningham', 1990, 'QB', 16, 369.5, 347.8, '{"py":3466,"ptd":30,"int":13,"ry":942,"rtd":5}'),
(17, 'Brett Favre', 1995, 'QB', 16, 351.3, 330.6, '{"py":4413,"ptd":38,"int":13,"ry":181,"rtd":3}'),
(18, 'Joe Montana', 1989, 'QB', 13, 340.7, 260.5, '{"py":3521,"ptd":26,"int":8,"ry":227,"rtd":3}'),
(19, 'Kurt Warner', 1999, 'QB', 16, 339.3, 319.3, '{"py":4353,"ptd":41,"int":13,"ry":92,"rtd":1}'),
(20, 'Marshall Faulk', 2000, 'RB', 14, 558.5, 459.9, '{"ry":1359,"rtd":18,"rec":81,"rcy":830,"rctd":8}'),
(21, 'Priest Holmes', 2002, 'RB', 14, 535.1, 440.7, '{"ry":1615,"rtd":21,"rec":70,"rcy":672,"rctd":3}'),
(22, 'LaDainian Tomlinson', 2006, 'RB', 16, 511.2, 481.1, '{"ry":1815,"rtd":28,"rec":56,"rcy":508,"rctd":3}'),
(23, 'Christian McCaffrey', 2019, 'RB', 16, 500.6, 471.2, '{"ry":1387,"rtd":15,"rec":116,"rcy":1005,"rctd":4}'),
(24, 'O.J. Simpson', 1975, 'RB', 14, 465.4, 383.3, '{"ry":1817,"rtd":16,"rec":28,"rcy":426,"rctd":7}'),
(25, 'Todd Gurley', 2018, 'RB', 14, 451.8, 372.1, '{"ry":1251,"rtd":17,"rec":59,"rcy":580,"rctd":4}'),
(26, 'Le''Veon Bell', 2016, 'RB', 12, 449.6, 317.4, '{"ry":1268,"rtd":7,"rec":75,"rcy":616,"rctd":2}'),
(27, 'Chuck Foreman', 1975, 'RB', 14, 448.2, 369.1, '{"ry":1070,"rtd":13,"rec":73,"rcy":691,"rctd":9}'),
(28, 'Steven Jackson', 2006, 'RB', 16, 441.4, 415.4, '{"ry":1528,"rtd":13,"rec":90,"rcy":806,"rctd":3}'),
(29, 'Emmitt Smith', 1995, 'RB', 16, 440.7, 414.8, '{"ry":1773,"rtd":25,"rec":62,"rcy":375,"rctd":0}'),
(30, 'David Johnson', 2016, 'RB', 16, 433.3, 407.8, '{"ry":1239,"rtd":16,"rec":80,"rcy":879,"rctd":4}'),
(31, 'Jamaal Charles', 2013, 'RB', 15, 428.4, 378.0, '{"ry":1287,"rtd":12,"rec":70,"rcy":693,"rctd":7}'),
(32, 'Alvin Kamara', 2020, 'RB', 15, 428.2, 377.8, '{"ry":932,"rtd":16,"rec":83,"rcy":756,"rctd":5}'),
(33, 'Edgerrin James', 2000, 'RB', 16, 420.0, 395.3, '{"ry":1709,"rtd":13,"rec":63,"rcy":594,"rctd":5}'),
(34, 'Brian Westbrook', 2007, 'RB', 15, 417.5, 368.4, '{"ry":1333,"rtd":7,"rec":90,"rcy":771,"rctd":5}'),
(35, 'Chris Johnson', 2009, 'RB', 16, 417.5, 392.9, '{"ry":2006,"rtd":14,"rec":50,"rcy":503,"rctd":2}'),
(36, 'Arian Foster', 2010, 'RB', 16, 416.5, 392.0, '{"ry":1616,"rtd":16,"rec":66,"rcy":604,"rctd":2}'),
(37, 'Saquon Barkley', 2018, 'RB', 16, 409.9, 385.8, '{"ry":1307,"rtd":11,"rec":91,"rcy":721,"rctd":4}'),
(38, 'Ahman Green', 2003, 'RB', 16, 409.1, 385.0, '{"ry":1883,"rtd":15,"rec":50,"rcy":367,"rctd":5}'),
(39, 'Roger Craig', 1985, 'RB', 16, 407.6, 383.6, '{"ry":1050,"rtd":9,"rec":92,"rcy":1016,"rctd":6}'),
(40, 'Terrell Davis', 1998, 'RB', 16, 405.3, 381.5, '{"ry":2008,"rtd":21,"rec":25,"rcy":217,"rctd":2}'),
(41, 'Marcus Allen', 1985, 'RB', 16, 403.8, 380.0, '{"ry":1759,"rtd":11,"rec":67,"rcy":555,"rctd":3}'),
(42, 'Eric Dickerson', 1983, 'RB', 16, 402.9, 379.2, '{"ry":1808,"rtd":18,"rec":51,"rcy":404,"rctd":2}'),
(43, 'Shaun Alexander', 2005, 'RB', 16, 400.4, 376.8, '{"ry":1880,"rtd":27,"rec":15,"rcy":78,"rctd":1}'),
(44, 'Ray Rice', 2011, 'RB', 16, 396.1, 372.8, '{"ry":1364,"rtd":12,"rec":76,"rcy":704,"rctd":3}'),
(45, 'Larry Johnson', 2006, 'RB', 16, 394.1, 370.9, '{"ry":1789,"rtd":17,"rec":41,"rcy":410,"rctd":2}'),
(46, 'Walter Payton', 1977, 'RB', 14, 393.6, 324.1, '{"ry":1852,"rtd":14,"rec":27,"rcy":269,"rctd":2}'),
(47, 'Tiki Barber', 2005, 'RB', 16, 381.4, 359.0, '{"ry":1860,"rtd":9,"rec":54,"rcy":530,"rctd":2}'),
(48, 'Thurman Thomas', 1991, 'RB', 15, 377.2, 332.8, '{"ry":1407,"rtd":7,"rec":62,"rcy":631,"rctd":5}'),
(49, 'Jonathan Taylor', 2021, 'RB', 17, 373.1, 373.1, '{"ry":1811,"rtd":18,"rec":40,"rcy":360,"rctd":2}'),
(50, 'Bijan Robinson', 2025, 'RB', 17, 370.8, 370.8, '{"ry":1478,"rtd":7,"rec":79,"rcy":820,"rctd":4}'),
(51, 'Barry Sanders', 1997, 'RB', 16, 370.6, 348.8, '{"ry":2053,"rtd":11,"rec":33,"rcy":305,"rctd":3}'),
(52, 'Adrian Peterson', 2012, 'RB', 16, 369.1, 347.4, '{"ry":2097,"rtd":12,"rec":40,"rcy":217,"rctd":1}'),
(53, 'Jahmyr Gibbs', 2025, 'RB', 17, 366.9, 366.9, '{"ry":1223,"rtd":13,"rec":77,"rcy":616,"rctd":5}'),
(54, 'Derrick Henry', 2020, 'RB', 16, 353.9, 333.1, '{"ry":2027,"rtd":17,"rec":19,"rcy":114,"rctd":0}'),
(55, 'Earl Campbell', 1980, 'RB', 15, 328.0, 289.4, '{"ry":1934,"rtd":13,"rec":11,"rcy":47,"rctd":0}'),
(56, 'Jerry Rice', 1987, 'WR', 12, 444.7, 313.9, '{"rec":65,"rcy":1078,"rctd":22,"ry":51,"rtd":1}'),
(57, 'Cooper Kupp', 2021, 'WR', 17, 439.5, 439.5, '{"rec":145,"rcy":1947,"rctd":16,"ry":18,"rtd":0}'),
(58, 'Davante Adams', 2020, 'WR', 14, 435.2, 358.4, '{"rec":115,"rcy":1374,"rctd":18,"ry":0,"rtd":0}'),
(59, 'Antonio Brown', 2015, 'WR', 16, 412.5, 388.2, '{"rec":136,"rcy":1834,"rctd":10,"ry":28,"rtd":0}'),
(60, 'Randy Moss', 2007, 'WR', 16, 409.4, 385.3, '{"rec":98,"rcy":1493,"rctd":23,"ry":0,"rtd":0}'),
(61, 'Marvin Harrison', 2002, 'WR', 16, 408.2, 384.2, '{"rec":143,"rcy":1722,"rctd":11,"ry":10,"rtd":0}'),
(62, 'CeeDee Lamb', 2023, 'WR', 17, 403.2, 403.2, '{"rec":135,"rcy":1749,"rctd":12,"ry":113,"rtd":2}'),
(63, 'Ja''Marr Chase', 2024, 'WR', 17, 403.0, 403.0, '{"rec":127,"rcy":1708,"rctd":17,"ry":32,"rtd":0}'),
(64, 'Isaac Bruce', 1995, 'WR', 16, 400.4, 376.8, '{"rec":119,"rcy":1781,"rctd":13,"ry":17,"rtd":0}'),
(65, 'Tyreek Hill', 2023, 'WR', 16, 399.9, 376.4, '{"rec":119,"rcy":1799,"rctd":13,"ry":15,"rtd":0}'),
(66, 'Julio Jones', 2015, 'WR', 16, 398.5, 375.1, '{"rec":136,"rcy":1871,"rctd":8,"ry":0,"rtd":0}'),
(67, 'Puka Nacua', 2025, 'WR', 16, 398.4, 375.0, '{"rec":129,"rcy":1715,"rctd":10,"ry":105,"rtd":1}'),
(68, 'Michael Thomas', 2019, 'WR', 16, 398.0, 374.6, '{"rec":149,"rcy":1725,"rctd":9,"ry":-9,"rtd":0}'),
(69, 'Herman Moore', 1995, 'WR', 16, 394.8, 371.6, '{"rec":123,"rcy":1686,"rctd":14,"ry":0,"rtd":0}'),
(70, 'Terrell Owens', 2002, 'WR', 14, 390.9, 321.9, '{"rec":100,"rcy":1300,"rctd":13,"ry":79,"rtd":1}'),
(71, 'Cris Carter', 1995, 'WR', 16, 383.7, 361.1, '{"rec":122,"rcy":1371,"rctd":17,"ry":0,"rtd":0}'),
(72, 'Calvin Johnson', 2011, 'WR', 16, 381.6, 359.2, '{"rec":96,"rcy":1681,"rctd":16,"ry":11,"rtd":0}'),
(73, 'Torry Holt', 2003, 'WR', 16, 381.5, 359.1, '{"rec":117,"rcy":1696,"rctd":12,"ry":5,"rtd":0}'),
(74, 'Justin Jefferson', 2022, 'WR', 17, 368.7, 368.7, '{"rec":128,"rcy":1809,"rctd":8,"ry":24,"rtd":1}'),
(75, 'Demaryius Thomas', 2014, 'WR', 16, 362.2, 340.9, '{"rec":111,"rcy":1619,"rctd":11,"ry":0,"rtd":0}'),
(76, 'Mark Clayton', 1984, 'WR', 15, 362.0, 319.4, '{"rec":73,"rcy":1389,"rctd":18,"ry":35,"rtd":0}'),
(77, 'Odell Beckham Jr.', 2015, 'WR', 15, 361.9, 319.3, '{"rec":96,"rcy":1450,"rctd":13,"ry":3,"rtd":0}'),
(78, 'Brandon Marshall', 2015, 'WR', 16, 360.4, 339.2, '{"rec":109,"rcy":1502,"rctd":14,"ry":0,"rtd":0}'),
(79, 'Jaxon Smith-Njigba', 2025, 'WR', 17, 359.9, 359.9, '{"rec":119,"rcy":1793,"rctd":10,"ry":36,"rtd":0}'),
(80, 'Steve Smith Sr.', 2005, 'WR', 16, 358.9, 337.8, '{"rec":103,"rcy":1563,"rctd":12,"ry":25,"rtd":1}'),
(81, 'Hines Ward', 2002, 'WR', 16, 358.2, 337.1, '{"rec":112,"rcy":1329,"rctd":12,"ry":142,"rtd":0}'),
(82, 'Wes Welker', 2011, 'WR', 16, 356.9, 335.9, '{"rec":122,"rcy":1569,"rctd":9,"ry":30,"rtd":0}'),
(83, 'DeAndre Hopkins', 2018, 'WR', 16, 354.3, 333.5, '{"rec":115,"rcy":1572,"rctd":11,"ry":-7,"rtd":0}'),
(84, 'Amon-Ra St. Brown', 2023, 'WR', 16, 351.6, 330.9, '{"rec":119,"rcy":1515,"rctd":10,"ry":24,"rtd":0}'),
(85, 'Sterling Sharpe', 1992, 'WR', 16, 351.6, 330.9, '{"rec":108,"rcy":1461,"rctd":13,"ry":8,"rtd":0}'),
(86, 'Michael Irvin', 1995, 'WR', 16, 349.9, 329.3, '{"rec":111,"rcy":1603,"rctd":10,"ry":0,"rtd":0}'),
(87, 'Jimmy Smith', 1999, 'WR', 16, 335.3, 315.6, '{"rec":116,"rcy":1636,"rctd":6,"ry":0,"rtd":0}'),
(88, 'Larry Fitzgerald', 2008, 'WR', 16, 330.5, 311.1, '{"rec":96,"rcy":1431,"rctd":12,"ry":0,"rtd":0}'),
(89, 'Tim Brown', 1995, 'WR', 16, 300.9, 283.2, '{"rec":89,"rcy":1342,"rctd":10,"ry":0,"rtd":0}'),
(90, 'Andre Reed', 1994, 'WR', 16, 291.4, 274.3, '{"rec":90,"rcy":1303,"rctd":8,"ry":87,"rtd":0}'),
(91, 'Steve Largent', 1984, 'WR', 16, 278.8, 262.4, '{"rec":74,"rcy":1164,"rctd":12,"ry":10,"rtd":0}'),
(92, 'Travis Kelce', 2020, 'TE', 15, 354.5, 312.8, '{"rec":105,"rcy":1416,"rctd":11,"ry":0,"rtd":0}'),
(93, 'Rob Gronkowski', 2011, 'TE', 16, 351.6, 330.9, '{"rec":90,"rcy":1327,"rctd":17,"ry":2,"rtd":1}'),
(94, 'Jimmy Graham', 2013, 'TE', 16, 322.5, 303.5, '{"rec":86,"rcy":1215,"rctd":16,"ry":0,"rtd":0}'),
(95, 'Trey McBride', 2025, 'TE', 17, 315.9, 315.9, '{"rec":126,"rcy":1239,"rctd":11,"ry":0,"rtd":0}'),
(96, 'Todd Christensen', 1983, 'TE', 16, 305.7, 287.7, '{"rec":92,"rcy":1247,"rctd":12,"ry":0,"rtd":0}'),
(97, 'Mark Andrews', 2021, 'TE', 17, 301.1, 301.1, '{"rec":107,"rcy":1361,"rctd":9,"ry":0,"rtd":0}'),
(98, 'Zach Ertz', 2018, 'TE', 16, 297.8, 280.3, '{"rec":116,"rcy":1163,"rctd":8,"ry":0,"rtd":0}'),
(99, 'Antonio Gates', 2005, 'TE', 15, 293.6, 259.1, '{"rec":89,"rcy":1101,"rctd":10,"ry":0,"rtd":0}'),
(100, 'Tony Gonzalez', 2004, 'TE', 16, 287.2, 270.3, '{"rec":102,"rcy":1258,"rctd":7,"ry":5,"rtd":0}'),
(101, 'Kellen Winslow', 1980, 'TE', 16, 286.9, 270.0, '{"rec":89,"rcy":1290,"rctd":9,"ry":0,"rtd":0}'),
(102, 'Shannon Sharpe', 1996, 'TE', 15, 276.8, 244.2, '{"rec":80,"rcy":1062,"rctd":10,"ry":0,"rtd":0}'),
(103, 'George Kittle', 2018, 'TE', 16, 274.9, 258.7, '{"rec":88,"rcy":1377,"rctd":5,"ry":10,"rtd":0}'),
(104, 'Ben Coates', 1994, 'TE', 16, 269.2, 253.4, '{"rec":96,"rcy":1174,"rctd":7,"ry":0,"rtd":0}'),
(105, 'Ozzie Newsome', 1983, 'TE', 16, 235.9, 222.0, '{"rec":89,"rcy":970,"rctd":6,"ry":0,"rtd":0}'),
(106, 'Ka''imi Fairbairn', 2025, 'K', 15, 219.9, 194.0, '{"fg":44,"f40":16,"f50":9,"xp":28}'),
(107, 'Jason Myers', 2025, 'K', 17, 202.0, 202.0, '{"fg":41,"f40":13,"f50":9,"xp":48}'),
(108, 'David Akers', 2011, 'K', 16, 197.6, 186.0, '{"fg":44,"f40":6,"f50":7,"xp":34}'),
(109, 'Brandon Aubrey', 2024, 'K', 17, 192.0, 192.0, '{"fg":40,"f40":14,"f50":14,"xp":30}'),
(110, 'Gary Anderson', 1998, 'K', 16, 191.2, 180.0, '{"fg":35,"f40":12,"f50":2,"xp":59}'),
(111, 'Chris Boswell', 2024, 'K', 17, 191.0, 191.0, '{"fg":41,"f40":7,"f50":13,"xp":35}'),
(112, 'Justin Tucker', 2016, 'K', 16, 185.9, 175.0, '{"fg":38,"f40":14,"f50":10,"xp":27}'),
(113, 'Mark Moseley', 1983, 'K', 16, 180.6, 170.0, '{"fg":33,"f40":7,"f50":1,"xp":62}'),
(114, 'Kevin Butler', 1985, 'K', 16, 156.2, 147.0, '{"fg":31,"f40":3,"f50":0,"xp":51}'),
(115, 'Chicago Bears', 1985, 'DEF', 16, 271.7, 255.7, '{"sk":64,"int":34,"fl":20,"td":5,"sf":3,"pa":12.4}'),
(116, 'Baltimore Ravens', 2000, 'DEF', 16, 215.5, 202.9, '{"sk":35,"int":23,"fl":26,"td":1,"sf":1,"pa":10.3}'),
(117, 'Philadelphia Eagles', 1991, 'DEF', 16, 214.6, 202.0, '{"sk":54,"int":26,"fl":22,"td":4,"sf":0,"pa":15.2}'),
(118, 'Tampa Bay Buccaneers', 2002, 'DEF', 16, 212.0, 199.6, '{"sk":43,"int":31,"fl":7,"td":5,"sf":1,"pa":12.2}'),
(119, 'New England Patriots', 2019, 'DEF', 16, 195.7, 184.1, '{"sk":46,"int":25,"fl":11,"td":5,"sf":0,"pa":14.1}'),
(120, 'New York Giants', 1986, 'DEF', 16, 193.8, 182.4, '{"sk":59,"int":24,"fl":19,"td":1,"sf":0,"pa":14.8}'),
(121, 'Seattle Seahawks', 2013, 'DEF', 16, 191.9, 180.6, '{"sk":43,"int":28,"fl":11,"td":4,"sf":1,"pa":14.4}'),
(122, 'Pittsburgh Steelers', 2008, 'DEF', 16, 176.4, 166.0, '{"sk":51,"int":20,"fl":9,"td":3,"sf":1,"pa":13.9}'),
(123, 'Denver Broncos', 2015, 'DEF', 16, 160.0, 150.6, '{"sk":52,"int":14,"fl":13,"td":5,"sf":1,"pa":18.5}'),
(124, 'Baltimore Ravens', 2023, 'DEF', 17, 146.9, 146.9, '{"sk":58,"int":18,"fl":13,"td":1,"sf":0,"pa":16.5}')
on conflict (id) do update set name = excluded.name, season = excluded.season, pos = excluded.pos, g = excluded.g, fp = excluded.fp, raw = excluded.raw, st = excluded.st;
