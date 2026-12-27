-- Photo Finish: secret bets on a horse race that everyone can tamper with, for 2 to 12 players (computer players too).
-- Server-side rules for Supabase (Postgres). Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Bet in secret, watch the race, and at each of three stops give one horse a carrot (faster) or a banana (slower).
-- Everyone sees what hit each horse, but not who did it until the race is over. Most money after the last race wins.
-- Nothing here runs out of time: the race waits for everybody (the host can skip someone who's away).

drop schema if exists race cascade;
create schema race;

create table race.rooms (
  id         uuid primary key default gen_random_uuid(),
  code       text unique not null,
  host_id    uuid,
  phase      text not null default 'lobby',   -- lobby | bet | run | stop | finish | over
  races      int not null default 6,
  race_no    int not null default 0,
  leg        int not null default 0,          -- 1 to 4
  pays       int[] not null default '{}',     -- what each of the six horses pays today
  form       numeric[] not null default '{}', -- how good each one is today
  total      numeric[] not null default '{}', -- how far each has really run
  pos        jsonb not null default '[]',     -- where each one is on the track (0 to 100) at the start and after each leg
  hits       jsonb not null default '[]',     -- for each stop, carrots and bananas for each horse
  places     int[],                           -- horses from first to last, once the race is over
  starts_at  timestamptz,
  ends_at    timestamptz,
  version    bigint not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table race.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references race.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  is_bot    boolean not null default false,
  in_game   boolean not null default false,
  score     int not null default 0,           -- their money
  gain      int not null default 0,
  helped    boolean not null default false,   -- went broke and got $100 from the house
  bet_h     int,                              -- 1 to 6
  bet       int,
  picks     jsonb not null default '[]',      -- [{h, k}] one for each stop, k is carrot or banana
  has_left  boolean not null default false,
  skipped   boolean not null default false,   -- away, and the host went on without them
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on race.players (room_id);

drop table if exists public.race_pings;
create table public.race_pings (room_id uuid primary key, version bigint not null);
alter table public.race_pings enable row level security;
create policy "anyone can read pings" on public.race_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.race_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create or replace function race.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function race.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function race.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function race.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update race.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.race_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function race.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from race.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function race.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from race.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function race.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from race.players where room_id = rid and not has_left and not is_bot and race.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update race.rooms set host_id = nh where id = rid; end if;
end $$;

create or replace function race.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from race.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from race.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones deadlock with the scoring)
  if exists (select 1 from race.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from race.rooms where id = rid for update skip locked;
  if found then update race.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;

-- Everyone the race is waiting for has picked (someone who left or was skipped isn't waited for)
create or replace function race.all_in(rid uuid) returns boolean language sql stable as $$
  select exists (select 1 from race.players where room_id = rid and in_game and not is_bot and not has_left and not skipped)
     and not exists (select 1 from race.players p join race.rooms r on r.id = p.room_id where p.room_id = rid and p.in_game and not p.has_left and not p.skipped
       and case r.phase when 'bet' then p.bet is null else jsonb_array_length(p.picks) < r.leg end)
$$;

-- ---------------------------------------------------------------- game flow

-- Computer players: they like a long shot now and then, mostly help their own horse, and sometimes go after whoever's in front.
create or replace function race.bots(rid uuid) returns void language plpgsql as $$
declare rm race.rooms; b race.players; h int; k text;
begin
  select * into rm from race.rooms where id = rid;
  for b in select * from race.players where room_id = rid and is_bot and in_game and not has_left loop
    if rm.phase = 'bet' and b.bet is null then
      select g into h from generate_series(1, 6) g order by random() ^ rm.pays[g] desc limit 1;
      update race.players set bet_h = h, bet = least(b.score, greatest(100, (round(b.score * (0.1 + random() * 0.35) / 100) * 100)::int)) where id = b.id;
    elsif rm.phase = 'stop' and jsonb_array_length(b.picks) < rm.leg then
      if random() < 0.6 then h := b.bet_h; k := 'carrot';
      else select g into h from generate_series(1, 6) g where g <> b.bet_h order by rm.total[g] + random() * 4 desc limit 1; k := 'banana'; end if;
      update race.players set picks = b.picks || jsonb_build_array(jsonb_build_object('h', h, 'k', k)) where id = b.id;
    end if;
  end loop;
end $$;

-- New race: the odds are shuffled. The better a horse is today, the less it pays.
create or replace function race.next_race(rid uuid) returns void language plpgsql as $$
declare o int[];
begin
  -- anyone who joined during the last race is in from here on, with as much as whoever has the least
  update race.players set in_game = true, score = least(1000, coalesce((select min(score) from race.players q where q.room_id = rid and q.in_game and not q.has_left), 1000))
   where room_id = rid and not in_game and not has_left and not skipped and (is_bot or race.around(last_seen));
  update race.players set bet_h = null, bet = null, picks = '[]', gain = 0, helped = false where room_id = rid;
  o := array(select g from generate_series(1, 6) g order by random());
  update race.rooms set race_no = race_no + 1, phase = 'bet', leg = 0, places = null, hits = '[]', pos = '[[0,0,0,0,0,0]]', total = '{0,0,0,0,0,0}', starts_at = null, ends_at = null,
    pays = array(select (array[2, 3, 4, 5, 7, 10])[x] from unnest(o) with ordinality u(x, n) order by n),
    form = array(select (array[3.4, 2.0, 0.3, -0.8, -1.8, -3.2])[x] from unnest(o) with ordinality u(x, n) order by n) where id = rid;
  perform race.bots(rid);
end $$;

-- Run the next quarter of the race. Carrots and bananas from the stop just before count here, a little less each when there are more people.
create or replace function race.run_leg(rid uuid) returns void language plpgsql as $$
declare rm race.rooms; n int; unit numeric; c int[]; b int[]; t numeric[]; p jsonb; best numeric; prev numeric; x numeric; w int; lg int;
begin
  select * into rm from race.rooms where id = rid; lg := rm.leg + 1; t := rm.total;
  select count(*) into n from race.players where room_id = rid and in_game and not has_left; unit := 1.4 * sqrt(2.0 / greatest(2, n));
  c := '{0,0,0,0,0,0}'; b := c;
  if rm.leg > 0 then
    select array_agg(v.k order by v.g), array_agg(v.l order by v.g) into c, b from (
      select g, count(*) filter (where q ->> 'k' = 'carrot')::int k, count(*) filter (where q ->> 'k' = 'banana')::int l
        from generate_series(1, 6) g left join (select z.picks -> (rm.leg - 1) q from race.players z where z.room_id = rid and z.in_game) y on (y.q ->> 'h')::int = g group by g) v;
    rm.hits := rm.hits || jsonb_build_array(jsonb_build_object('c', to_jsonb(c), 'b', to_jsonb(b)));
  end if;
  for h in 1..6 loop
    t[h] := t[h] + greatest(10, 25 + rm.form[h] / 4 + (random() + random() + random() - 1.5) * 6 + unit * (c[h] - b[h]));
  end loop;
  select max(v) into best from unnest(t) v; p := '[]'; select g into w from generate_series(1, 6) g order by t[g] desc limit 1;
  for h in 1..6 loop
    prev := (rm.pos -> rm.leg ->> (h - 1))::numeric;
    if lg < 4 then x := greatest(prev + 3, t[h] * 0.88);
    elsif h = w then x := 100;                                                -- its nose is on the line, and that's when the photo is taken
    else x := 100 - (best - t[h]) * 1.15; end if;
    p := p || to_jsonb(round(x, 2));
  end loop;
  update race.rooms set phase = 'run', leg = lg, total = t, hits = rm.hits, pos = rm.pos || jsonb_build_array(p),
    starts_at = now() + interval '1.2 seconds', ends_at = now() + make_interval(secs => case when lg = 4 then 8.2 else 6.2 end) where id = rid;
end $$;

-- Pay up. First place pays the odds, second place gives the bet back.
create or replace function race.finish(rid uuid) returns void language plpgsql as $$
declare rm race.rooms; o int[];
begin
  select * into rm from race.rooms where id = rid;
  o := array(select g from generate_series(1, 6) g order by rm.total[g] desc);
  update race.players set gain = case when bet is null or bet_h = o[2] then 0 when bet_h = o[1] then bet * (rm.pays[bet_h] - 1) else -bet end where room_id = rid and in_game;
  update race.players set score = greatest(100, score + gain), helped = score + gain < 100 where room_id = rid and in_game;
  update race.rooms set phase = 'finish', places = o where id = rid;
end $$;

-- Moves things along on the server clock whenever any phone checks in.
create or replace function race.tick(rid uuid) returns void language plpgsql as $$
declare rm race.rooms; changed boolean := false;
begin
  select * into rm from race.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from race.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform race.pick_host(rid);
    if (select host_id from race.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase in ('bet', 'stop') and race.all_in(rid) then perform race.run_leg(rid); changed := true;
  elsif rm.phase = 'run' and now() >= rm.ends_at then
    if rm.leg >= 4 then perform race.finish(rid); else update race.rooms set phase = 'stop' where id = rid; perform race.bots(rid); end if;
    changed := true;
  end if;
  if changed then perform race.bump(rid); end if;
end $$;

create or replace function race.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm race.rooms; shown boolean;
begin
  select * into rm from race.rooms where id = rid; shown := rm.phase in ('finish', 'over');
  return jsonb_build_object(
    'now', race.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'races', rm.races, 'race_no', rm.race_no, 'leg', rm.leg, 'pays', to_jsonb(rm.pays), 'pos', rm.pos, 'hits', rm.hits,
      'places', case when shown then to_jsonb(rm.places) end, 'starts_at', race.ms(rm.starts_at), 'ends_at', race.ms(rm.ends_at)),
    'players', (select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'is_bot', p.is_bot, 'in_game', p.in_game, 'score', p.score,
        'done', case rm.phase when 'bet' then p.bet is not null when 'stop' then jsonb_array_length(p.picks) >= rm.leg else true end,
        'bet_h', case when shown or p.id = pid then p.bet_h end, 'bet', case when shown or p.id = pid then p.bet end,
        'picks', case when shown or p.id = pid then p.picks end, 'gain', case when shown then p.gain end, 'helped', shown and p.helped,
        'gone', p.has_left, 'skipped', p.skipped, 'connected', p.is_bot or race.connected(p.last_seen)) order by p.joined_at, p.id), '[]'::jsonb)
      from race.players p where p.room_id = rid and (not p.has_left or (p.in_game and rm.phase <> 'lobby'))));
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.race_current_lobby() returns jsonb
language sql stable security definer set search_path = race, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from race.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from race.players where room_id = r.id and not has_left and not is_bot))
  from race.rooms r
  where exists (select 1 from race.players p where p.room_id = r.id and not p.has_left and not p.is_bot and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.race_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = race, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.race_pings where room_id in (select id from race.rooms where updated_at < now() - interval '12 hours');
  delete from race.rooms where updated_at < now() - interval '12 hours';
  insert into race.rooms (code) values (race.gen_code()) returning id into rid;
  insert into race.players (room_id, token, nickname, slot) values (rid, p_token, race.clean_nick(rid, p_nickname), 0) returning id into pid;
  update race.rooms set host_id = pid where id = rid;
  perform race.bump(rid);
  return race.state(rid, pid);
end $$;

create or replace function public.race_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = race, public, pg_temp as $$
declare rm race.rooms; pid uuid; s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from race.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from race.players where room_id = rm.id and token = p_token and not is_bot;
  if pid is not null then update race.players set has_left = false, skipped = false, last_seen = now() where id = pid;
  else
    if (select count(*) from race.players where room_id = rm.id and not has_left) >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g where g not in (select slot from race.players where room_id = rm.id and (not has_left or in_game));
    insert into race.players (room_id, token, nickname, slot) values (rm.id, p_token, race.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform race.bump(rm.id);
  return race.state(rm.id, pid);
end $$;

create or replace function public.race_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = race, public, pg_temp as $$
declare a record;
begin
  a := race.auth(p_code, p_token);
  perform race.tick(a.rid);
  return race.state(a.rid, a.pid);
end $$;

-- Host, in the lobby: how many races, and how many computer players (0 to 5).
create or replace function public.race_set_options(p_code text, p_token uuid, p_races int default null, p_bots int default null) returns jsonb
language plpgsql security definer set search_path = race, public, pg_temp as $$
declare a record; rm race.rooms; s int;
begin
  a := race.auth(p_code, p_token);
  select * into rm from race.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  if p_races in (3, 6, 9) then update race.rooms set races = p_races where id = a.rid; end if;
  if p_bots between 0 and 5 then
    delete from race.players where id in (select id from race.players where room_id = a.rid and is_bot order by joined_at, slot offset p_bots);
    while (select count(*) from race.players where room_id = a.rid and is_bot) < p_bots and (select count(*) from race.players where room_id = a.rid and not has_left) < 12 loop
      select min(g) into s from generate_series(0, 11) g where g not in (select slot from race.players where room_id = a.rid and not has_left);
      insert into race.players (room_id, token, nickname, slot, is_bot, joined_at) values (a.rid, gen_random_uuid(),
        race.clean_nick(a.rid, (select u.x from unnest(array['Dusty', 'Marge', 'Lefty', 'Pickles', 'Big Earl']) with ordinality u(x, o)
          where u.x not in (select nickname from race.players where room_id = a.rid and is_bot) order by u.o limit 1)), s, true, clock_timestamp());
    end loop;
  end if;
  perform race.bump(a.rid);
  return race.state(a.rid, a.pid);
end $$;

create or replace function public.race_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = race, public, pg_temp as $$
declare a record; rm race.rooms;
begin
  a := race.auth(p_code, p_token);
  select * into rm from race.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return race.state(a.rid, a.pid); end if;
  if (select count(*) from race.players where room_id = a.rid and not has_left and not skipped and (is_bot or race.around(last_seen))) < 2 then raise exception 'You need at least 2 players. Computer players count.'; end if;
  update race.players set in_game = (not has_left and not skipped and (is_bot or race.around(last_seen))), score = 1000 where room_id = a.rid;
  update race.rooms set race_no = 0 where id = a.rid;
  perform race.next_race(a.rid);
  perform race.bump(a.rid);
  return race.state(a.rid, a.pid);
end $$;

create or replace function public.race_bet(p_code text, p_token uuid, p_race int, p_horse int, p_amount int) returns jsonb
language plpgsql security definer set search_path = race, public, pg_temp as $$
declare a record; rm race.rooms; me race.players;
begin
  a := race.auth(p_code, p_token);
  select * into rm from race.rooms where id = a.rid for update;
  select * into me from race.players where id = a.pid;
  if rm.phase = 'bet' and rm.race_no = p_race and me.in_game and me.bet is null and p_horse between 1 and 6 then
    if p_amount is null or p_amount < 100 or p_amount > me.score then raise exception 'You can bet from $100 up to everything you have.'; end if;
    update race.players set bet_h = p_horse, bet = p_amount where id = a.pid;
    perform race.bump(a.rid);
    perform race.tick(a.rid);
  end if;
  return race.state(a.rid, a.pid);
end $$;

create or replace function public.race_pick(p_code text, p_token uuid, p_race int, p_leg int, p_horse int, p_kind text) returns jsonb
language plpgsql security definer set search_path = race, public, pg_temp as $$
declare a record; rm race.rooms; me race.players;
begin
  a := race.auth(p_code, p_token);
  select * into rm from race.rooms where id = a.rid for update;
  select * into me from race.players where id = a.pid;
  if rm.phase = 'stop' and rm.race_no = p_race and rm.leg = p_leg and me.in_game and jsonb_array_length(me.picks) < rm.leg and p_horse between 1 and 6 and p_kind in ('carrot', 'banana') then
    -- (blanks for any stop they were away for)
    update race.players set picks = (select me.picks || coalesce(jsonb_agg('{}'::jsonb), '[]'::jsonb) from generate_series(1, rm.leg - 1 - jsonb_array_length(me.picks)))
      || jsonb_build_array(jsonb_build_object('h', p_horse, 'k', p_kind)) where id = a.pid;
    perform race.bump(a.rid);
    perform race.tick(a.rid);
  end if;
  return race.state(a.rid, a.pid);
end $$;

create or replace function public.race_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = race, public, pg_temp as $$
declare a record; rm race.rooms;
begin
  a := race.auth(p_code, p_token);
  select * into rm from race.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if rm.phase = 'finish' then
    if rm.race_no >= rm.races then update race.rooms set phase = 'over' where id = a.rid; else perform race.next_race(a.rid); end if;
    perform race.bump(a.rid);
  end if;
  return race.state(a.rid, a.pid);
end $$;

create or replace function public.race_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = race, public, pg_temp as $$
declare a record; rm race.rooms;
begin
  a := race.auth(p_code, p_token);
  select * into rm from race.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update race.players set in_game = false, score = 0, gain = 0, helped = false, bet_h = null, bet = null, picks = '[]' where room_id = a.rid;
    update race.rooms set phase = 'lobby', race_no = 0, leg = 0, places = null, hits = '[]', pos = '[]', starts_at = null, ends_at = null where id = a.rid;
    perform race.bump(a.rid);
  end if;
  return race.state(a.rid, a.pid);
end $$;

create or replace function public.race_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = race, public, pg_temp as $$
declare a record; rm race.rooms;
begin
  a := race.auth(p_code, p_token);
  select * into rm from race.rooms where id = a.rid for update;
  update race.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform race.pick_host(a.rid); end if;
  perform race.bump(a.rid);
  perform race.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- joining in with the rest of Game Night
-- Chat and emotes, the host's Skip button, keeping the real host, and the Trophy Room. Each part only if it's there.
do $go$
declare f record; d text;
begin
  for f in select p.oid, n.nspname || '.' || p.proname nm from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where (n.nspname = 'public' and p.proname = 'gnaway_skip') or (n.nspname = 'gnsay' and p.proname = 'me') loop
    d := pg_get_functiondef(f.oid);
    if position('''race''' in d) = 0 then execute regexp_replace(d, '(''tale''(,''[a-z]+'')*)\]', '\1,''race'']'); end if;
  end loop;
  if to_regprocedure('gnhost.remember()') is not null then
    alter table race.rooms add column if not exists main_host uuid;
    drop trigger if exists gn_remember_host on race.rooms;
    create trigger gn_remember_host before insert or update of host_id on race.rooms for each row execute function gnhost.remember();
    drop trigger if exists gn_give_host_back on race.players;
    create trigger gn_give_host_back after update of last_seen on race.players for each row when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
  if to_regprocedure('gnstat.ended()') is not null then
    drop trigger if exists gn_ended on race.rooms;
    create constraint trigger gn_ended after update of phase on race.rooms deferrable initially deferred for each row
      when (old.phase is distinct from new.phase and new.phase = 'over') execute function gnstat.ended();
  end if;
end $go$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema race from anon, authenticated;
    grant select on public.race_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'race\_%' loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

notify pgrst, 'reload schema';
