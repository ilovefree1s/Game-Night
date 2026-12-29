-- Blockheads: cubes fly across the screen from every side and are gone. Everybody counts, and the first right answer gets the most.
-- Sometimes they all come through at once, lined up in rows, or a whole stack flashes up on a grid with some of it hidden behind the rest. The questions: how many, how many of one color (only asked once they're gone),
-- or only the cubes when there are balls mixed in. Every phone draws the same thing from the same plan, on the same clock.
-- Run the whole file in the Supabase SQL editor.

drop schema if exists cube cascade;
create schema cube;

create table cube.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby', -- lobby | play | over
  step          text,                          -- watch (3-2-1 and then they fly), answer, show
  rounds        int not null default 10,
  kind          text not null default 'stack', -- stack (the main game: boxes on a floor, with single cubes flying by now and then) | fly | lit | side | mix (all of them)
  round_no      int not null default 0,
  plan          jsonb,                         -- {seed, wall, items: [color, or color + 10 for a ball], spread, d, ask: all | cubes | 0 to 4 (a color), n, lo, stack: heights on a grid,
                                               --  lit: squares that light up, left and right: two bunches (n is then the side with more of the color, 1 or 2), cnt: steps in the count at the end}
  go_at         timestamptz,                   -- when the first one flies
  phase_ends_at timestamptz,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table cube.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references cube.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  score     int not null default 0,
  hits      int not null default 0,            -- right answers this game
  firsts    int not null default 0,
  best_ms   int,                               -- fastest right answer this game
  pick      int,                               -- this round
  ms        int,
  pts       int not null default 0,
  tiles     int[],                             -- the squares they tapped, in a lights round (pick is then how many were right)
  has_left  boolean not null default false,
  skipped   boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on cube.players (room_id);

drop table if exists public.cube_pings;
create table public.cube_pings (room_id uuid primary key, version bigint not null);
alter table public.cube_pings enable row level security;
create policy "anyone can read pings" on public.cube_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.cube_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create or replace function cube.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function cube.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function cube.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function cube.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update cube.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.cube_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function cube.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from cube.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function cube.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from cube.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function cube.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from cube.players where room_id = rid and not has_left and cube.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update cube.rooms set host_id = nh where id = rid; end if;
end $$;

create or replace function cube.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from cube.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from cube.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones cubelock with the scoring)
  if exists (select 1 from cube.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from cube.rooms where id = rid for update skip locked;
  if found then update cube.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;


-- ---------------------------------------------------------------- a round
-- A stack of n cubes on a g by g grid, as heights in one long row. Nothing floats, and every column's top shows at least a little,
-- so the hidden ones can always be worked out: something is holding the others up.
create or replace function cube.shows(h int[], g int, i int, j int) returns boolean language plpgsql immutable as $$
declare side int; t int; a int; b int; c int; m int; ok boolean;
begin
  for side in 0..1 loop                                 -- the left and the right half of the top, looking along the line of sight
    ok := true;
    for t in 0..g loop
      for m in 0..2 loop
        a := i + t + case when m = 2 or (m = 1 and side = 0) then 1 else 0 end; b := j + t + case when m = 2 or (m = 1 and side = 1) then 1 else 0 end; c := h[i * g + j + 1] + t;
        if a < g and b < g and h[a * g + b + 1] > c then ok := false; end if;
      end loop;
    end loop;
    if ok then return true; end if;
  end loop;
  return false;
end $$;
create or replace function cube.build(n int, g int) returns int[] language plpgsql as $$
declare h int[]; try int; style int; cells int[]; most int; tall int; k int; c int; fine boolean; a int; b int; i int; j int; hid int;
begin
  for try in 1..150 loop
    style := case when n >= 7 and random() < 0.78 then 0 when random() < 0.5 then 1 else 2 end;      -- 0 a chunky heap with some buried, 1 a few towers, 2 wide and low
    h := array_fill(0, array[g * g]); hid := 0;
    if style = 0 then
      tall := case when n > 11 then 5 else 4 end; a := 2 + floor(random() * 2)::int; b := 2 + floor(random() * 2)::int;
      continue when a * b > n - 2 or a * b * 3 < n;
      i := floor(random() * (g - a + 1))::int; j := floor(random() * (g - b + 1))::int;
      select array_agg((i + x) * g + j + y + 1) into cells from generate_series(0, a - 1) x, generate_series(0, b - 1) y;
      if random() < 0.5 and n > 9 then                  -- and one or two loose ones next to it
        for k in 1..2 loop select x into c from generate_series(1, g * g) x where not x = any (cells) order by random() limit 1; cells := cells || c; end loop;
      end if;
    else
      tall := case style when 1 then 5 else 2 end; most := case style when 1 then greatest(2, least(6, 1 + n / 3)) else least(g * g, greatest(4, n)) end;
      if style = 1 then select array_agg(x) into cells from (select x from generate_series(1, g * g) x order by random() limit most) z;
      else                                              -- grown out from one square
        cells := array[1 + floor(random() * g * g)::int];
        for k in 2..most loop
          select x into c from generate_series(1, g * g) x where not x = any (cells) and exists (select 1 from unnest(cells) y where (abs(y - x) = g) or (abs(y - x) = 1 and (y - 1) / g = (x - 1) / g)) order by random() limit 1;
          exit when c is null; cells := cells || c;
        end loop;
      end if;
    end if;
    continue when cardinality(cells) * tall < n;
    for k in 1..n loop                                  -- one on every square first, then up, a heap higher toward the back
      select x into c from unnest(cells) x where h[x] < tall order by (h[x] = 0 and style <> 1) desc, case when style = 0 then ((x - 1) / g + (x - 1) % g) * 0.7 + h[x] * 0.6 + random() * 2.2 else random() end limit 1; h[c] := h[c] + 1;
    end loop;
    fine := true;
    for k in 0..g * g - 1 loop
      a := k / g; b := k % g; continue when h[k + 1] = 0;
      if not cube.shows(h, g, a, b) then fine := false; exit; end if;
      if a < g - 1 and b < g - 1 then hid := hid + greatest(0, least(h[k + 1] - 1, h[k + g + 1], h[k + 2])); end if;      -- covered on top and on both sides you'd see
    end loop;
    if fine and (style <> 0 or hid >= least(4, (n - 4) / 3)) then return h; end if;
  end loop;
  h := array_fill(0, array[g * g]); for k in 1..n loop h[(k - 1) % (g * g) + 1] := h[(k - 1) % (g * g) + 1] + 1; end loop; return h;      -- never yet needed
end $$;

create or replace function cube.deal(rid uuid) returns void language plpgsql as $$
declare rm cube.rooms; f numeric; r numeric := random(); w boolean; q text := 'all'; n int; hues int[]; it int[]; a int; sp numeric := 0; d numeric; c int; dur numeric; st int[]; sz int; lit int[]; lf int[]; rt int[]; cnt int; tn int[]; gl text; z text; o int; hue int; slide int := 0;
begin
  select * into rm from cube.rooms where id = rid;
  f := case when rm.rounds > 1 then rm.round_no::numeric / (rm.rounds - 1) else 0 end;      -- 0 in the first round, 1 in the last
  w := case when rm.kind = 'stack' then false when coalesce((rm.plan ->> 'wall')::boolean, false) then random() < 0.15 else random() < 0.42 and rm.round_no > 0 end;
  if rm.round_no > 1 then q := case when r < 0.42 then 'all' when r < 0.74 then 'hue' else 'cubes' end; end if;
  if q <> 'all' and rm.plan ->> 'q' = q then q := 'all'; end if;
  n := round(5 + f * 9 + random() * 3) + case when w then 2 + round(f * 3)::int else 0 end;
  select array_agg(x order by random()) into hues from generate_series(0, 4) x;
  if q = 'hue' then                                     -- three colors to keep track of, and not too many
    n := least(n, 8 + round(f * 4)::int);
    loop
      select array_agg(hues[1 + floor(random() * 3)::int]) into it from generate_series(1, n);
      select count(*) into a from unnest(it) x where x = hues[1];
      exit when a between 2 and n - 2;
    end loop;
    c := hues[1];
  elsif q = 'cubes' then
    a := greatest(3, round(n * (0.5 + random() * 0.25))::int);
    select array_agg(y order by random()) into it from (select floor(random() * 5)::int + case when g > a then 10 else 0 end y from generate_series(1, n) g) z;
  else
    a := n; select array_agg(floor(random() * 5)::int) into it from generate_series(1, n);
  end if;
  -- what comes out this round. Mixed games never give the same thing twice in a row.
  z := case when rm.round_no = 0 or rm.plan is null then '' when rm.plan ->> 'q' in ('stack', 'lit', 'side') then rm.plan ->> 'q' when rm.plan ->> 'q' = 'glow' then 'lit' else 'fly' end;      -- last time
  z := case rm.kind when 'stack' then case when z = 'stack' and random() < 0.45 then 'fly' else 'stack' end
    when 'mix' then (select x from unnest(array['stack', 'fly', 'lit', 'side']) x where x <> z order by random() limit 1) else rm.kind end;
  if z <> 'fly' then q := z; w := false; it := '{}'; end if;
  if q = 'stack' then a := round(4 + f * 16 + random() * 3); sz := case when f > 0.55 then 5 else 4 end; st := cube.build(a, sz);
  elsif q = 'lit' then
    a := least(12, 6 + round(f * 6 + random() * 0.9)::int); sz := case when f < 0.3 then 4 when f < 0.7 then 5 else 6 end;
    select array_agg(x) into lit from (select x from generate_series(0, sz * sz - 1) x order by random() limit a) y;
    d := 1.0 + a * 0.06 - f * 0.35;
    loop                                                 -- three colors. About half the time it asks for a number and not where they were: usually one color, sometimes all of them
      select array_agg(hues[1 + floor(random() * 3)::int]) into tn from generate_series(1, a);
      select count(*) into cnt from unnest(tn) x where x = hues[1];
      exit when cnt between 2 and a - 2;
    end loop;
    if random() < 0.55 then q := 'glow'; if random() < 0.75 then gl := hues[1]::text; a := cnt; else gl := 'all'; end if; end if;
    cnt := a;
  elsif q = 'side' then                                 -- one side has more of the color, and usually the other one has more cubes (not always, or you'd just pick the small pile)
    hue := floor(random() * 5)::int; cnt := 4 + round(f * 3 + random())::int; o := cnt + 2 + round(random() + f)::int; c := cnt - (3 - round(f * 2)::int);
    select array_agg(v order by random()) into lf from (select case when g <= cnt then hue else (hue + 1 + floor(random() * 4)::int) % 5 end v from generate_series(1, o) g) y;
    select array_agg(v order by random()) into rt from (select case when g <= c then hue else (hue + 1 + floor(random() * 4)::int) % 5 end v from generate_series(1, case when random() < 0.75 then o + 3 + round(random())::int else greatest(c + 2, o - 2) end) g) y;
    a := 1; if random() < 0.5 then a := 2; st := lf; lf := rt; rt := st; st := null; end if;
  end if;
  if q in ('lit', 'glow') then null;
  elsif q = 'side' then d := 2.1 - f * 0.7;
  elsif q = 'stack' then                                 -- a flash, and it's gone. Or the whole floor slides away while you're still counting.
    if rm.round_no > 0 and random() < 0.35 then slide := 1 + floor(random() * 4)::int; end if;
    d := 1.0 + a * 0.04 - f * 0.3 + case when slide > 0 then 0.35 else 0 end;
  elsif w then d := 2.7 - f * 1.0;                          -- all at once, straight through
  else d := 1.45 - f * 0.6; sp := n * (0.40 - f * 0.21); end if;
  dur := sp + d + 0.25;
  update cube.players set pick = null, ms = null, pts = 0, tiles = null, in_game = true where room_id = rid and not has_left;
  update cube.rooms set step = 'watch', round_no = rm.round_no + 1, go_at = now() + case when rm.round_no = 0 then interval '3.4 seconds' else interval '2.4 seconds' end,
    phase_ends_at = now() + case when rm.round_no = 0 then interval '3.4 seconds' else interval '2.4 seconds' end + make_interval(secs => dur),
    plan = jsonb_build_object('seed', floor(random() * 2000000000)::bigint + 1, 'wall', w, 'items', to_jsonb(it), 'spread', round(sp, 3), 'd', round(d, 3), 'q', q,
      'stack', to_jsonb(st), 'slide', slide, 'grid', sz, 'lit', to_jsonb(lit), 'tint', to_jsonb(tn), 'left', to_jsonb(lf), 'right', to_jsonb(rt), 'cnt', coalesce(cnt, a), 'hue', hue, 'ask', case when q = 'glow' then gl when q = 'hue' then c::text when q = 'stack' then 'all' else q end, 'n', a, 'lo', greatest(1, a - floor(random() * 8)::int)) where id = rid;
end $$;

-- First right answer 3, second 2, every other right one 1
create or replace function cube.reveal(rid uuid) returns void language plpgsql as $$
declare rm cube.rooms;
begin
  select * into rm from cube.rooms where id = rid;
  with ok as (select id, ms, rank() over (order by ms) p from cube.players where room_id = rid and not has_left and pick = (rm.plan ->> 'n')::int)
  update cube.players p set pts = greatest(1, 4 - ok.p)::int, score = score + greatest(1, 4 - ok.p)::int, hits = hits + 1, firsts = firsts + (ok.p = 1)::int, best_ms = least(p.best_ms, ok.ms) from ok where p.id = ok.id;
  -- nobody counted it right: whoever came closest gets 1 (not when you're playing alone)
  if rm.plan ->> 'q' not in ('lit', 'side') and (select count(pick) > 1 and count(*) filter (where pick = (rm.plan ->> 'n')::int) = 0 from cube.players where room_id = rid and not has_left) then
    update cube.players p set pts = 1, score = score + 1 where p.room_id = rid and not p.has_left
      and abs(p.pick - (rm.plan ->> 'n')::int) = (select min(abs(z.pick - (rm.plan ->> 'n')::int)) from cube.players z where z.room_id = rid and not z.has_left);
  end if;
  update cube.rooms set step = 'show', phase_ends_at = now() + make_interval(secs => 4.6 + 0.17 * (rm.plan ->> 'cnt')::int) where id = rid;
end $$;

create or replace function cube.tick(rid uuid) returns void language plpgsql as $$
declare rm cube.rooms; changed boolean := false;
begin
  select * into rm from cube.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from cube.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform cube.pick_host(rid);
    if (select host_id from cube.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' then
    if rm.step = 'watch' and now() >= rm.phase_ends_at then
      update cube.rooms set step = 'answer', phase_ends_at = rm.phase_ends_at + interval '12 seconds' where id = rid returning * into rm; changed := true;
    end if;
    if rm.step = 'answer' and (now() >= rm.phase_ends_at + interval '0.7 seconds' or (exists (select 1 from cube.players where room_id = rid and pick is not null)
        and not exists (select 1 from cube.players where room_id = rid and in_game and not has_left and not skipped and pick is null))) then perform cube.reveal(rid); changed := true;
    elsif rm.step = 'show' and now() >= rm.phase_ends_at then
      if rm.round_no >= rm.rounds then update cube.rooms set phase = 'over', step = null, phase_ends_at = null where id = rid; else perform cube.deal(rid); end if; changed := true;
    end if;
  end if;
  if changed then perform cube.bump(rid); end if;
end $$;

create or replace function cube.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm cube.rooms; open_ boolean;
begin
  select * into rm from cube.rooms where id = rid; open_ := rm.step = 'show';
  return jsonb_build_object('now', cube.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'step', rm.step, 'rounds', rm.rounds, 'kind', rm.kind, 'round_no', rm.round_no,
      'plan', case when rm.phase = 'play' then case when open_ then rm.plan else rm.plan - 'n' end end, 'go_at', cube.ms(rm.go_at), 'phase_ends_at', cube.ms(rm.phase_ends_at), 'my_pick', (select case when pick is null or open_ then pick when rm.plan ->> 'q' = 'lit' then 0 else pick end from cube.players where id = pid), 'my_tiles', (select to_jsonb(tiles) from cube.players where id = pid)),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game, 'score', p.score, 'hits', p.hits, 'firsts', p.firsts, 'best_ms', p.best_ms, 'in', p.pick is not null,
        'pick', case when open_ then p.pick end, 'ms', case when open_ then p.ms end, 'pts', case when open_ then p.pts end,
        'gone', p.has_left, 'skipped', p.skipped, 'connected', cube.connected(p.last_seen)) order by p.joined_at, p.id), '[]'::jsonb)
      from cube.players p where p.room_id = rid and (not p.has_left or (p.in_game and p.score > 0 and rm.phase <> 'lobby'))));
end $$;

-- ---------------------------------------------------------------- what the phones call
create or replace function public.cube_current_lobby() returns jsonb
language sql stable security definer set search_path = cube, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from cube.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from cube.players where room_id = r.id and not has_left))
  from cube.rooms r
  where exists (select 1 from cube.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.cube_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = cube, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.cube_pings where room_id in (select id from cube.rooms where updated_at < now() - interval '12 hours');
  delete from cube.rooms where updated_at < now() - interval '12 hours';
  insert into cube.rooms (code) values (cube.gen_code()) returning id into rid;
  insert into cube.players (room_id, token, nickname, slot) values (rid, p_token, cube.clean_nick(rid, p_nickname), 0) returning id into pid;
  update cube.rooms set host_id = pid where id = rid;
  perform cube.bump(rid);
  return cube.state(rid, pid);
end $$;

-- Walking in halfway is fine: you're in from the next round.
create or replace function public.cube_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = cube, public, pg_temp as $$
declare rm cube.rooms; pid uuid; s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from cube.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from cube.players where room_id = rm.id and token = p_token;
  if pid is not null then update cube.players set has_left = false, skipped = false, last_seen = now() where id = pid;
  else
    if (select count(*) from cube.players where room_id = rm.id and not has_left) >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 30) g where g not in (select slot from cube.players where room_id = rm.id);
    insert into cube.players (room_id, token, nickname, slot) values (rm.id, p_token, cube.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform cube.bump(rm.id);
  return cube.state(rm.id, pid);
end $$;

create or replace function public.cube_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = cube, public, pg_temp as $$
declare a record;
begin
  a := cube.auth(p_code, p_token);
  perform cube.tick(a.rid);
  return cube.state(a.rid, a.pid);
end $$;

create or replace function public.cube_set_options(p_code text, p_token uuid, p_rounds int default null, p_kind text default null) returns jsonb
language plpgsql security definer set search_path = cube, public, pg_temp as $$
declare a record; rm cube.rooms;
begin
  a := cube.auth(p_code, p_token);
  select * into rm from cube.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update cube.rooms set rounds = case when p_rounds in (5, 10, 15) then p_rounds else rounds end, kind = case when p_kind in ('mix', 'fly', 'stack', 'lit', 'side') then p_kind else kind end where id = a.rid;
  perform cube.bump(a.rid);
  return cube.state(a.rid, a.pid);
end $$;

create or replace function public.cube_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = cube, public, pg_temp as $$
declare a record; rm cube.rooms;
begin
  a := cube.auth(p_code, p_token);
  select * into rm from cube.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return cube.state(a.rid, a.pid); end if;
  update cube.players set score = 0, hits = 0, firsts = 0, best_ms = null, in_game = false where room_id = a.rid;
  update cube.rooms set phase = 'play', round_no = 0, plan = null where id = a.rid;
  perform cube.deal(a.rid);
  perform cube.bump(a.rid);
  return cube.state(a.rid, a.pid);
end $$;

-- p_ms is how long it took on that phone, from when the question showed up, so slow wifi doesn't cost anybody. It can't be wildly less than what the server saw.
create or replace function public.cube_answer(p_code text, p_token uuid, p_round int, p_pick int, p_ms int) returns jsonb
language plpgsql security definer set search_path = cube, public, pg_temp as $$
declare a record; rm cube.rooms; saw numeric;
begin
  a := cube.auth(p_code, p_token);
  select * into rm from cube.rooms where id = a.rid for update;
  if rm.phase = 'play' and rm.round_no = p_round and p_pick between 0 and 99 and (rm.step = 'answer' or (rm.step = 'watch' and clock_timestamp() >= rm.phase_ends_at - interval '1 second')) then
    saw := extract(epoch from clock_timestamp() - case when rm.step = 'watch' then rm.phase_ends_at else rm.phase_ends_at - interval '12 seconds' end) * 1000;
    update cube.players set pick = p_pick, ms = greatest(100, saw - 4000, least(coalesce(p_ms, 12000), 13000))::int where id = a.pid and in_game and pick is null;
    if found then perform cube.bump(a.rid); end if;
    perform cube.tick(a.rid);
  end if;
  return cube.state(a.rid, a.pid);
end $$;

-- A lights round: all the squares at once. It counts as right only if every one of them was lit.
create or replace function public.cube_tap(p_code text, p_token uuid, p_round int, p_tiles jsonb, p_ms int) returns jsonb
language plpgsql security definer set search_path = cube, public, pg_temp as $$
declare a record; rm cube.rooms; t int[]; good int;
begin
  a := cube.auth(p_code, p_token);
  select * into rm from cube.rooms where id = a.rid;
  if rm.round_no = p_round and rm.plan ->> 'q' = 'lit' then
    select array_agg(distinct x::int) into t from jsonb_array_elements_text(p_tiles) x;
    if cardinality(t) = (rm.plan ->> 'n')::int then
      select count(*) into good from unnest(t) x where rm.plan -> 'lit' @> to_jsonb(x);
      perform public.cube_answer(p_code, p_token, p_round, good, p_ms);
      update cube.players set tiles = t where id = a.pid and tiles is null and pick is not null;
    end if;
  end if;
  return cube.state(a.rid, a.pid);
end $$;

create or replace function public.cube_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = cube, public, pg_temp as $$
declare a record; rm cube.rooms;
begin
  a := cube.auth(p_code, p_token);
  select * into rm from cube.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase = 'over' then
    update cube.players set in_game = false, pick = null where room_id = a.rid;
    update cube.rooms set phase = 'lobby', step = null, plan = null, round_no = 0 where id = a.rid;
    perform cube.bump(a.rid);
  end if;
  return cube.state(a.rid, a.pid);
end $$;

create or replace function public.cube_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = cube, public, pg_temp as $$
declare a record; rm cube.rooms;
begin
  a := cube.auth(p_code, p_token);
  select * into rm from cube.rooms where id = a.rid for update;
  update cube.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform cube.pick_host(a.rid); end if;
  perform cube.bump(a.rid);
  perform cube.tick(a.rid);
end $$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as fn from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'cube\_%' loop
    execute format('revoke all on function %s from public', f.fn);
    if exists (select 1 from pg_roles where rolname = 'anon') then execute format('grant execute on function %s to anon', f.fn); end if;
    if exists (select 1 from pg_roles where rolname = 'authenticated') then execute format('grant execute on function %s to authenticated', f.fn); end if;
  end loop;
end $$;

notify pgrst, 'reload schema';
