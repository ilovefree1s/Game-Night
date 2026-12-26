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
