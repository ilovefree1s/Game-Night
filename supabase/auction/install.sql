-- 82-0 Auction: a head-to-head basketball auction draft, each player on their own phone. Server rules for Supabase.
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
--
-- Two players start with $20 each and bid on legends one at a time. Every bid restarts a 6-second clock;
-- when it runs out the high bidder gets him. You must keep $1 for every empty spot. Once both have five,
-- each team plays an 82-game season and the two meet in a best-of-seven Finals.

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
  blk    numeric
);

create table auc.rooms (
  id         uuid primary key default gen_random_uuid(),
  code       text unique not null,
  host_id    uuid,
  phase      text not null default 'lobby',     -- lobby | auction | done
  pool       int[] not null default '{}',       -- the order legends come up in
  pos        int not null default 0,            -- which one is up now
  bid        int not null default 0,
  lead       int not null default -1,           -- seat of the high bidder, -1 for none
  ends_at    timestamptz,                       -- when the clock runs out
  sold       jsonb,                             -- {who, id, price}: shown for a moment before the next legend (who -1 = skipped)
  sold_at    timestamptz,
  res        jsonb,                             -- the season and the Finals
  version    bigint not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table auc.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references auc.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  seat      int,                                -- 0 red, 1 blue, while drafting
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

-- The 82-game seasons and the Finals.
create function auc.simulate(rid uuid) returns void language plpgsql as $$
declare
  sc numeric[] := array[0, 0]; rec int[] := array[0, 0]; w int[] := array[0, 0];
  p numeric; pa numeric; t numeric; s int; g int; a int; hi int; games jsonb := '[]';
begin
  for s in 0..1 loop
    select coalesce(sum(auc.val(l)), 0) into t
      from auc.players pl, jsonb_array_elements(pl.ros) r, auc.legends l
     where pl.room_id = rid and pl.seat = s and l.id = (r ->> 'id')::int;
    sc[s + 1] := t;
    p := 1 / (1 + exp(-(sc[s + 1] - 215) / 18));
    for g in 1..82 loop if random() < p then rec[s + 1] := rec[s + 1] + 1; end if; end loop;
  end loop;
  pa := 1 / (1 + exp(-(sc[1] - sc[2]) / 25));
  while w[1] < 4 and w[2] < 4 loop
    a := case when random() < pa then 0 else 1 end;
    w[a + 1] := w[a + 1] + 1;
    hi := 98 + floor(random() * 28)::int;
    games := games || jsonb_build_array(jsonb_build_object('win', a, 'hi', hi, 'lo', hi - 1 - floor(random() * 16)::int));
  end loop;
  update auc.rooms set phase = 'done', res = jsonb_build_object('sc', to_jsonb(array[round(sc[1], 1), round(sc[2], 1)]), 'rec', to_jsonb(rec),
    'pA', round(pa, 4), 'games', games, 'w', to_jsonb(w), 'champ', case when w[1] = 4 then 0 else 1 end) where id = rid;
end $$;

-- Next legend up. Once both rosters are full, play the season.
create function auc.advance(rid uuid) returns void language plpgsql as $$
declare rm auc.rooms; taken int[];
begin
  update auc.rooms set sold = null, sold_at = null, pos = pos + 1, bid = 0, lead = -1, ends_at = null where id = rid returning * into rm;
  if auc.open_slots(auc.seat(rid, 0)) <= 0 and auc.open_slots(auc.seat(rid, 1)) <= 0 then
    perform auc.simulate(rid); return;
  end if;
  if rm.pos >= cardinality(rm.pool) then      -- everyone was skipped: bring back the ones nobody owns
    select array_agg((r ->> 'id')::int) into taken from auc.players pl, jsonb_array_elements(pl.ros) r where pl.room_id = rid;
    update auc.rooms set pool = pool || array(select id from auc.legends where not (id = any (coalesce(taken, '{}'))) order by random()) where id = rid;
  end if;
end $$;

-- The clock: sells when it runs out, and moves on after the "Sold!" moment. Runs whenever a phone checks in.
create function auc.tick(rid uuid) returns void language plpgsql as $$
declare rm auc.rooms; changed boolean := false;
begin
  select * into rm from auc.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from auc.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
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
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'up', case when rm.phase = 'auction' then rm.pool[rm.pos + 1] end, 'pick', rm.pos,
      'bid', rm.bid, 'lead', rm.lead, 'ends_at', auc.ms(rm.ends_at), 'sold', rm.sold, 'sold_at', auc.ms(rm.sold_at), 'res', rm.res),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'seat', p.seat, 'money', p.money,
        'ros', p.ros, 'open', auc.open_slots(p), 'max', auc.max_bid(p), 'connected', auc.connected(p.last_seen)) order by p.seat nulls last, p.joined_at), '[]'::jsonb)
      from auc.players p where p.room_id = rid and (not p.has_left or (p.seat is not null and rm.phase <> 'lobby'))));
end $$;

create function auc.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from auc.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from auc.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  update auc.players set last_seen = now() where id = pid;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.auc_legends() returns jsonb
language sql stable security definer set search_path = auc, public, pg_temp as $$
  select jsonb_agg(jsonb_build_array(name, season, pts, reb, ast, stl, blk) order by id) from auc.legends
$$;

create or replace function public.auc_current_lobby() returns jsonb
language sql stable security definer set search_path = auc, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from auc.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from auc.players where room_id = r.id and not has_left))
  from auc.rooms r
  where exists (select 1 from auc.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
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
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from auc.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update auc.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from auc.players where room_id = rm.id and not has_left;
    if n >= 2 then raise exception 'That draft is full (2 players).'; end if;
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

-- Host starts the draft (or a rematch): the host is red, the other player blue, $20 each, and an empty roster.
create or replace function public.auc_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; n int;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the draft.'; end if;
  if rm.phase = 'auction' then return auc.state(a.rid, a.pid); end if;
  select count(*) into n from auc.players where room_id = a.rid and not has_left and auc.connected(last_seen);
  if n < 2 then raise exception 'You need 2 players to start.'; end if;
  update auc.players set seat = null where room_id = a.rid;
  update auc.players p set seat = q.s, money = 20, ros = '[]'
    from (select id, (row_number() over (order by (id = rm.host_id) desc, joined_at, id) - 1)::int s from auc.players
           where room_id = a.rid and not has_left and auc.connected(last_seen) order by (id = rm.host_id) desc, joined_at, id limit 2) q
   where p.id = q.id;
  update auc.rooms set phase = 'auction', pool = array(select id from auc.legends order by random()), pos = 0, bid = 0, lead = -1,
    ends_at = null, sold = null, sold_at = null, res = null where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- Bid. p_amount is the total you're bidding; it has to beat the current bid and fit under your max.
create or replace function public.auc_bid(p_code text, p_token uuid, p_amount int) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players; other auc.players; amt int;
begin
  a := auc.auth(p_code, p_token);
  perform auc.tick(a.rid);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null then raise exception 'There is no draft running.'; end if;
  if rm.sold is not null then raise exception 'Too late, he''s gone.'; end if;
  if rm.lead = me.seat then raise exception 'You already have the high bid.'; end if;
  if not auc.can_top(me, rm.bid) then raise exception 'You can''t go any higher.'; end if;
  if p_amount is null or p_amount <= rm.bid then raise exception 'Someone just bid $%. Try again.', rm.bid; end if;
  amt := least(p_amount, auc.max_bid(me));
  update auc.rooms set bid = amt, lead = me.seat, ends_at = now() + interval '6 seconds' where id = a.rid;
  other := auc.seat(a.rid, 1 - me.seat);
  if not auc.can_top(other, amt) then perform auc.sell(a.rid); end if;     -- they can't beat it: sold straight away
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- Pass on a legend nobody has bid on.
create or replace function public.auc_skip(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null then raise exception 'There is no draft running.'; end if;
  if rm.bid > 0 or rm.sold is not null then raise exception 'Someone has already bid on him.'; end if;
  update auc.rooms set sold = jsonb_build_object('who', -1, 'id', rm.pool[rm.pos + 1], 'price', 0), sold_at = now() where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- "Sold now": the player who's been outbid lets him go without waiting out the clock.
create or replace function public.auc_sell_now(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null or rm.lead < 0 or rm.sold is not null then return auc.state(a.rid, a.pid); end if;
  if rm.lead = me.seat then raise exception 'Only the other player can let him go early.'; end if;
  perform auc.sell(a.rid);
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
  if rm.host_id = a.pid then perform auc.pick_host(a.rid); end if;
  if rm.phase = 'auction' and seated then              -- a draft can't go on with one team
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
-- 82-0 Auction: the 50 legends, each at his standout season (approximate). Steals and blocks weren't
-- tracked before 1973-74, so those are null and count as zero.
insert into auc.legends (id, name, season, pts, reb, ast, stl, blk) values
  (0, 'Wilt Chamberlain', '1961-62', 50.4, 25.7, 2.4, null, null),
  (1, 'Michael Jordan', '1987-88', 35.0, 5.5, 5.9, 3.2, 1.6),
  (2, 'LeBron James', '2009-10', 29.7, 7.3, 8.6, 1.6, 1.0),
  (3, 'Kareem Abdul-Jabbar', '1971-72', 34.8, 16.6, 4.6, null, null),
  (4, 'Magic Johnson', '1986-87', 23.9, 6.3, 12.2, 1.7, 0.5),
  (5, 'Larry Bird', '1987-88', 29.9, 9.3, 6.1, 1.6, 0.8),
  (6, 'Shaquille O''Neal', '1999-00', 29.7, 13.6, 3.8, 0.5, 3.0),
  (7, 'Kobe Bryant', '2005-06', 35.4, 5.3, 4.5, 1.8, 0.4),
  (8, 'Stephen Curry', '2015-16', 30.1, 5.4, 6.7, 2.1, 0.2),
  (9, 'Kevin Durant', '2013-14', 32.0, 7.4, 5.5, 1.3, 0.7),
  (10, 'Tim Duncan', '2001-02', 25.5, 12.7, 3.7, 0.7, 2.5),
  (11, 'Hakeem Olajuwon', '1993-94', 27.3, 11.9, 3.6, 1.6, 3.7),
  (12, 'Oscar Robertson', '1961-62', 30.8, 12.5, 11.4, null, null),
  (13, 'Bill Russell', '1963-64', 15.0, 24.7, 4.7, null, null),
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
  (26, 'Elgin Baylor', '1961-62', 38.3, 18.6, 4.6, null, null),
  (27, 'Jerry West', '1965-66', 31.3, 7.1, 6.1, null, null),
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
  (40, 'Bob Pettit', '1961-62', 31.1, 18.7, 3.7, null, null),
  (41, 'Shai Gilgeous-Alexander', '2024-25', 32.7, 5.0, 6.4, 1.7, 1.0),
  (42, 'Jayson Tatum', '2022-23', 30.1, 8.8, 4.6, 1.1, 0.7),
  (43, 'Ben Wallace', '2002-03', 6.9, 15.4, 1.6, 1.4, 3.2),
  (44, 'Draymond Green', '2015-16', 14.0, 9.5, 7.4, 1.5, 1.4),
  (45, 'Rajon Rondo', '2011-12', 11.9, 4.8, 11.7, 1.8, 0.1),
  (46, 'Dikembe Mutombo', '1995-96', 11.0, 11.8, 1.5, 0.4, 4.5),
  (47, 'Gary Payton', '1999-00', 24.2, 6.5, 8.9, 1.9, 0.2),
  (48, 'Reggie Miller', '1989-90', 24.6, 3.6, 3.8, 1.3, 0.2),
  (49, 'Tony Allen', '2012-13', 8.9, 4.6, 1.4, 1.6, 0.4)
on conflict (id) do update set name = excluded.name, season = excluded.season, pts = excluded.pts, reb = excluded.reb,
  ast = excluded.ast, stl = excluded.stl, blk = excluded.blk;
