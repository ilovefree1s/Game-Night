-- Draw N Guess: draw a word while everyone types guesses, for 2 to 12 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Free for all: one person draws, everyone else races to type it. The earlier you get it, the more points.
-- Teams: one person on each team draws the SAME word at the same time. First team to type it wins the round.
-- Each phone times its own player; the server checks it. The word never leaves the server for anyone still guessing.

drop schema if exists draw cascade;
create schema draw;

create table draw.words (
  id    int primary key,
  level int not null,                          -- 1 easy, 2 medium (points x1.5), 3 hard (points x2)
  w     text not null                          -- the word, then other answers that count, split by |
);

create table draw.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby', -- lobby | pick | draw | reveal | over
  mode          text not null default 'ffa',   -- ffa | teams
  rounds        int not null default 2,        -- free for all: how many times each person draws
  target        int not null default 5,        -- teams: first to this many rounds
  secs          int not null default 80,       -- seconds for each drawing
  turn_no       int not null default 0,
  drawer_id     uuid,                          -- free for all: who draws. Teams: who draws for red
  drawer2_id    uuid,                          -- teams: who draws for blue
  options       int[] not null default '{}',   -- the three words to pick from
  word_id       int,
  used          int[] not null default '{}',
  wins          int[] not null default '{0,0}',
  guesses       jsonb not null default '[]',   -- the latest guesses, oldest first
  guess_no      int not null default 0,
  starts_at     timestamptz,
  ends_at       timestamptz,
  phase_ends_at timestamptz,
  result        jsonb,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table draw.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references draw.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  team      int not null default 0,            -- 0 red, 1 blue
  in_game   boolean not null default false,
  score     int not null default 0,            -- teams: the rounds their team has won
  gain      int not null default 0,
  draws     int not null default 0,            -- times they've drawn this game
  got_ms    int,                               -- how long it took them to get this word
  has_left  boolean not null default false,
  skipped   boolean not null default false,    -- away, and the host went on without them
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on draw.players (room_id);

-- The picture so far: one row for each side. (Lines also go phone to phone directly; this is the copy phones fall back on.)
create table draw.art (
  room_id uuid not null references draw.rooms(id) on delete cascade,
  side    int not null,
  turn_no int not null,
  strokes jsonb not null default '[]',
  primary key (room_id, side)
);

drop table if exists public.draw_pings;
create table public.draw_pings (room_id uuid primary key, version bigint not null);
alter table public.draw_pings enable row level security;
create policy "anyone can read pings" on public.draw_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.draw_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create or replace function draw.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function draw.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function draw.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function draw.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update draw.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.draw_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function draw.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from draw.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function draw.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from draw.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function draw.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from draw.players where room_id = rid and not has_left and draw.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update draw.rooms set host_id = nh where id = rid; end if;
end $$;

-- "The Snow-Man!" and "snowman" are the same answer
create or replace function draw.norm(t text) returns text language sql immutable as $$
  select regexp_replace(regexp_replace(regexp_replace(translate(lower(btrim(coalesce(t, ''))), 'áàâäãéèêëíìîïóòôöõúùûüñç', 'aaaaaeeeeiiiiooooouuuunc'),
    '^(a|an|the)\s+', ''), '&', 'and', 'g'), '[^a-z0-9]', '', 'g')
$$;

-- how many letters you'd have to change, add, drop or swap
create or replace function draw.dist(a text, b text) returns int language plpgsql immutable as $$
declare p2 int[]; p1 int[]; c int[]; i int; j int; cost int; la int := length(a); lb int := length(b);
begin
  if abs(la - lb) > 3 then return 9; end if;
  p1 := array(select g from generate_series(0, lb) g);
  for i in 1..la loop
    c := array[i];
    for j in 1..lb loop
      cost := case when substr(a, i, 1) = substr(b, j, 1) then 0 else 1 end;
      c[j + 1] := least(p1[j + 1] + 1, c[j] + 1, p1[j] + cost);
      if i > 1 and j > 1 and substr(a, i, 1) = substr(b, j - 1, 1) and substr(a, i - 1, 1) = substr(b, j, 1) then c[j + 1] := least(c[j + 1], p2[j - 1] + 1); end if;
    end loop;
    p2 := p1; p1 := c;
  end loop;
  return p1[lb + 1];
end $$;

-- 2 = right, 1 = close, 0 = no. Small typos count in longer words, unless the "typo" is a different word from the list (clown is not crown).
create or replace function draw.judge(guess text, wid int) returns int language plpgsql stable as $$
declare g text := draw.norm(guess); a text; d int; best int := 0; known boolean;
begin
  if g = '' then return 0; end if;
  for a in select draw.norm(x) from draw.words, unnest(string_to_array(w, '|')) x where id = wid loop
    if g = a or g = a || 's' or g || 's' = a or g = a || 'es' then return 2; end if;
    d := draw.dist(g, a);
    if (length(a) >= 6 and d <= 1) or (length(a) >= 9 and d <= 2) then
      if known is null then known := exists (select 1 from draw.words, unnest(string_to_array(w, '|')) x where id <> wid and draw.norm(x) in (g, g || 's')); end if;
      if not known then return 2; end if;
    end if;
    if (length(a) >= 4 and d <= 1) or (length(a) >= 6 and d <= 2) or (length(a) >= 4 and length(g) > length(a) and position(a in g) > 0) then best := 1; end if;
  end loop;
  return best;
end $$;

-- s _ _ _ m a _: one letter at half time, another with a quarter of the time left
create or replace function draw.mask(rm draw.rooms) returns text language plpgsql stable as $$
declare t text; n int := 0; spots int[]; i int; o text := ''; ch text; gone numeric;
begin
  select split_part(w, '|', 1) into t from draw.words where id = rm.word_id;
  if t is null then return null; end if;
  spots := array(select g from generate_series(1, length(t)) g where substr(t, g, 1) ~ '[a-zA-Z0-9]' order by md5(rm.id::text || rm.turn_no || ':' || g));
  gone := extract(epoch from (now() - rm.starts_at)) / rm.secs;
  if gone >= 0.5 and cardinality(spots) >= 4 then n := 1; end if;
  if gone >= 0.75 and cardinality(spots) >= 6 then n := 2; end if;
  for i in 1..length(t) loop
    ch := substr(t, i, 1);
    o := o || case when ch !~ '[a-zA-Z0-9]' then ch when i = any (spots[1:n]) then ch else '_' end;
  end loop;
  return o;
end $$;
-- ---------------------------------------------------------------- game flow

-- Whose turn: whoever has drawn the fewest times. Free for all: the next one. Teams: one from each side, the same word for both.
create or replace function draw.next_turn(rid uuid) returns void language plpgsql as $$
declare rm draw.rooms; d1 uuid; d2 uuid; o int[] := '{}'; lv int; w int;
begin
  select * into rm from draw.rooms where id = rid;
  -- anyone who joined during the last drawing is in from here on, as if they'd been taking turns all along
  update draw.players p set in_game = true, draws = coalesce((select min(draws) from draw.players q where q.room_id = rid and q.in_game and not q.has_left), 0),
      score = case when rm.mode = 'teams' then rm.wins[p.team + 1] else 0 end
   where room_id = rid and not in_game and not has_left and not skipped and draw.around(last_seen);
  update draw.players set got_ms = null, gain = 0 where room_id = rid;
  if rm.mode = 'teams' then
    if greatest(rm.wins[1], rm.wins[2]) >= rm.target then update draw.rooms set phase = 'over', phase_ends_at = null where id = rid; return; end if;
    select id into d1 from draw.players where room_id = rid and in_game and not has_left and not skipped and team = 0 order by draws, joined_at, id limit 1;
    select id into d2 from draw.players where room_id = rid and in_game and not has_left and not skipped and team = 1 order by draws, joined_at, id limit 1;
    if d1 is null or d2 is null then update draw.rooms set phase = 'over', phase_ends_at = null where id = rid; return; end if;      -- a whole team has gone
    lv := case when random() < 0.45 then 1 when random() < 0.7 then 2 else 3 end;
  else
    select id into d1 from draw.players where room_id = rid and in_game and not has_left and not skipped and draws < rm.rounds order by draws, joined_at, id limit 1;
    if d1 is null or (select count(*) from draw.players where room_id = rid and in_game and not has_left) < 2 then update draw.rooms set phase = 'over', phase_ends_at = null where id = rid; return; end if;
  end if;
  for lv in select g from generate_series(case when rm.mode = 'teams' then lv else 1 end, case when rm.mode = 'teams' then lv else 3 end) g loop
    select id into w from draw.words where level = lv and id <> all (rm.used) order by random() limit 1;
    if w is null then                                    -- been through them all: start that pile again
      rm.used := array(select u from unnest(rm.used) u join draw.words x on x.id = u where x.level <> lv);
      select id into w from draw.words where level = lv order by random() limit 1;
    end if;
    if w is null then raise exception 'No words are loaded. Run the words SQL.'; end if;
    o := o || w;
  end loop;
  update draw.players set draws = draws + 1 where id in (d1, d2);
  delete from draw.art where room_id = rid;
  update draw.rooms set turn_no = turn_no + 1, drawer_id = d1, drawer2_id = d2, used = rm.used || o, guesses = '[]', result = null,
    phase = case when rm.mode = 'teams' then 'draw' else 'pick' end, options = case when rm.mode = 'teams' then '{}' else o end,
    word_id = case when rm.mode = 'teams' then o[1] end,
    starts_at = case when rm.mode = 'teams' then now() + interval '5 seconds' end,
    ends_at = case when rm.mode = 'teams' then now() + make_interval(secs => 5 + rm.secs) end,
    phase_ends_at = case when rm.mode = 'teams' then null else now() + interval '20 seconds' end
  where id = rid;
end $$;

create or replace function draw.begin_drawing(rid uuid, wid int) returns void language sql as $$
  update draw.rooms set phase = 'draw', word_id = wid, starts_at = now() + interval '1 second', ends_at = now() + make_interval(secs => 1 + secs), phase_ends_at = null where id = rid
$$;

-- The drawing is over: hand out the points.
-- First to get it 100, then 80, 60, 50, 40 and 30 for everyone after. The drawer gets 25 for each person who got it, up to 100.
-- Medium words are worth one and a half times that, hard words double.
create or replace function draw.finish(rid uuid) returns void language plpgsql as $$
declare rm draw.rooms; wd draw.words; k numeric; n int; f draw.players; rows jsonb; nw int[];
begin
  select * into rm from draw.rooms where id = rid;
  select * into wd from draw.words where id = rm.word_id;
  if rm.mode = 'teams' then
    select * into f from draw.players where room_id = rid and got_ms is not null order by got_ms, joined_at limit 1;
    if f.id is not null then
      nw := rm.wins; nw[f.team + 1] := nw[f.team + 1] + 1;
      update draw.rooms set wins = nw where id = rid;
      update draw.players set score = nw[team + 1] where room_id = rid and in_game;
    end if;
    rows := '[]';
  else
    k := (array[1, 1.5, 2])[wd.level];
    update draw.players p set gain = round((array[100, 80, 60, 50, 40, 30])[least(q.pl, 6)] * k)
      from (select id, row_number() over (order by got_ms, joined_at)::int pl from draw.players where room_id = rid and in_game and got_ms is not null) q where p.id = q.id;
    select count(*) into n from draw.players where room_id = rid and in_game and got_ms is not null;
    update draw.players set gain = round(least(100, 25 * n) * k) where id = rm.drawer_id;
    update draw.players set score = score + gain where room_id = rid and in_game;
    select coalesce(jsonb_agg(jsonb_build_object('id', id, 'ms', got_ms, 'gain', gain, 'drew', id = rm.drawer_id) order by got_ms nulls last, gain desc, joined_at), '[]'::jsonb) into rows
      from draw.players where room_id = rid and in_game and (not has_left or gain > 0);
  end if;
  update draw.rooms set phase = 'reveal', phase_ends_at = now() + interval '14 seconds',
    result = jsonb_build_object('word', split_part(wd.w, '|', 1), 'level', wd.level, 'rows', rows, 'team', f.team, 'by', f.id, 'ms', f.got_ms) where id = rid;
end $$;

-- Timers and housekeeping, run on the server clock whenever any phone checks in.
create or replace function draw.tick(rid uuid) returns void language plpgsql as $$
declare rm draw.rooms; changed boolean := false; first_ms int;
begin
  select * into rm from draw.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from draw.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform draw.pick_host(rid);
    if (select host_id from draw.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'pick' then
    if exists (select 1 from draw.players where id = rm.drawer_id and (has_left or skipped)) then perform draw.next_turn(rid); changed := true;
    elsif now() >= rm.phase_ends_at then perform draw.begin_drawing(rid, rm.options[1]); changed := true; end if;      -- too slow: you get the easy one
  elsif rm.phase = 'draw' and now() > rm.starts_at then
    -- a second and a half of slack lets a last-moment guess arrive
    if now() > rm.ends_at + interval '1.5 seconds' or exists (select 1 from draw.players where id = rm.drawer_id and has_left) and rm.mode = 'ffa'
       or (rm.mode = 'ffa' and not exists (select 1 from draw.players where room_id = rid and in_game and not has_left and not skipped and id <> rm.drawer_id and got_ms is null)) then
      perform draw.finish(rid); changed := true;
    end if;
  elsif rm.phase = 'reveal' and now() >= rm.phase_ends_at then perform draw.next_turn(rid); changed := true;
  end if;
  if changed then perform draw.bump(rid); end if;
end $$;

create or replace function draw.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm draw.rooms; me draw.players; knows boolean; wd text;
begin
  select * into rm from draw.rooms where id = rid;
  select * into me from draw.players where id = pid;
  knows := pid in (rm.drawer_id, rm.drawer2_id) or me.got_ms is not null or rm.phase = 'reveal';
  if rm.phase in ('draw', 'reveal') then select split_part(w, '|', 1) into wd from draw.words where id = rm.word_id; end if;
  return jsonb_build_object(
    'now', draw.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'mode', rm.mode, 'rounds', rm.rounds, 'target', rm.target, 'secs', rm.secs, 'turn_no', rm.turn_no, 'wins', to_jsonb(rm.wins),
      'turns', rm.turn_no + (select coalesce(sum(greatest(0, rm.rounds - draws)), 0) from draw.players where room_id = rid and in_game and not has_left and not skipped),
      'drawer_id', rm.drawer_id, 'drawer2_id', rm.drawer2_id,
      'options', case when rm.phase = 'pick' and pid = rm.drawer_id then (select jsonb_agg(jsonb_build_object('id', w.id, 'w', split_part(w.w, '|', 1), 'level', w.level) order by w.level) from draw.words w where w.id = any (rm.options)) end,
      'word', case when knows then wd end,
      'level', case when rm.phase in ('draw', 'reveal') then (select level from draw.words where id = rm.word_id) end,
      'mask', case when rm.phase = 'draw' and not coalesce(knows, false) then draw.mask(rm) end,
      'guesses', case when rm.phase = 'draw' then (select coalesce(jsonb_agg(g - 'team'), '[]'::jsonb) from (
          select g from jsonb_array_elements(rm.guesses) with ordinality x(g, o) where rm.mode = 'ffa' or (g ->> 'team')::int = me.team order by o desc limit 14) y) end,
      'starts_at', draw.ms(rm.starts_at), 'ends_at', draw.ms(rm.ends_at), 'phase_ends_at', draw.ms(rm.phase_ends_at),
      'result', case when rm.phase = 'reveal' then rm.result end),
    'players', (select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'team', p.team, 'in_game', p.in_game, 'score', p.score,
        'got', p.got_ms is not null and (rm.mode = 'ffa' or p.team = me.team), 'ms', case when p.id = pid or rm.phase = 'reveal' then p.got_ms end,
        'gone', p.has_left, 'skipped', p.skipped, 'connected', draw.connected(p.last_seen)) order by p.joined_at, p.id), '[]'::jsonb)
      from draw.players p where p.room_id = rid and (not p.has_left or (p.in_game and p.score > 0 and rm.phase <> 'lobby'))));
end $$;

create or replace function draw.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from draw.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from draw.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones deadlock with the scoring)
  if exists (select 1 from draw.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from draw.rooms where id = rid for update skip locked;
  if found then update draw.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;
-- ---------------------------------------------------------------- public API

create or replace function public.draw_current_lobby() returns jsonb
language sql stable security definer set search_path = draw, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from draw.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from draw.players where room_id = r.id and not has_left))
  from draw.rooms r
  where exists (select 1 from draw.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.draw_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.draw_pings where room_id in (select id from draw.rooms where updated_at < now() - interval '12 hours');
  delete from draw.rooms where updated_at < now() - interval '12 hours';
  insert into draw.rooms (code) values (draw.gen_code()) returning id into rid;
  insert into draw.players (room_id, token, nickname, slot) values (rid, p_token, draw.clean_nick(rid, p_nickname), 0) returning id into pid;
  update draw.rooms set host_id = pid where id = rid;
  perform draw.bump(rid);
  return draw.state(rid, pid);
end $$;

create or replace function public.draw_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare rm draw.rooms; pid uuid; s int; t int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from draw.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from draw.players where room_id = rm.id and token = p_token;
  if pid is not null then update draw.players set has_left = false, skipped = false, last_seen = now() where id = pid;
  else
    if (select count(*) from draw.players where room_id = rm.id and not has_left) >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g where g not in (select slot from draw.players where room_id = rm.id and (not has_left or in_game));
    select case when count(*) filter (where team = 0) > count(*) filter (where team = 1) then 1 else 0 end into t from draw.players where room_id = rm.id and not has_left;
    insert into draw.players (room_id, token, nickname, slot, team) values (rm.id, p_token, draw.clean_nick(rm.id, p_nickname), coalesce(s, 0), t) returning id into pid;
  end if;
  -- walking in while someone's drawing: you're in right away, as if you'd been taking turns all along
  if rm.phase in ('pick', 'draw') then
    update draw.players p set in_game = true, got_ms = null, gain = 0, score = case when rm.mode = 'teams' then rm.wins[p.team + 1] else 0 end,
        draws = coalesce((select min(draws) from draw.players q where q.room_id = rm.id and q.in_game and not q.has_left), 0)
     where id = pid and not in_game;
  end if;
  perform draw.bump(rm.id);
  return draw.state(rm.id, pid);
end $$;

create or replace function public.draw_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record;
begin
  a := draw.auth(p_code, p_token);
  perform draw.tick(a.rid);
  return draw.state(a.rid, a.pid);
end $$;

-- Host options. Any argument left null keeps its current value.
create or replace function public.draw_set_options(p_code text, p_token uuid, p_mode text default null, p_rounds int default null, p_target int default null, p_secs int default null) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update draw.rooms set mode = case when p_mode in ('ffa', 'teams') then p_mode else mode end, rounds = case when p_rounds between 1 and 4 then p_rounds else rounds end,
    target = case when p_target in (3, 5, 7) then p_target else target end, secs = case when p_secs in (60, 80, 120) then p_secs else secs end where id = a.rid;
  perform draw.bump(a.rid);
  return draw.state(a.rid, a.pid);
end $$;

-- Switch to the other team, or (host) deal everyone out again.
create or replace function public.draw_set_team(p_code text, p_token uuid, p_shuffle boolean default false) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.phase <> 'lobby' then return draw.state(a.rid, a.pid); end if;
  if p_shuffle then
    if rm.host_id is distinct from a.pid then raise exception 'Only the host can shuffle the teams.'; end if;
    update draw.players p set team = q.n % 2 from (select id, row_number() over (order by random()) n from draw.players where room_id = a.rid and not has_left) q where p.id = q.id;
  else update draw.players set team = 1 - team where id = a.pid; end if;
  perform draw.bump(a.rid);
  return draw.state(a.rid, a.pid);
end $$;

create or replace function public.draw_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms; n int; r int;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return draw.state(a.rid, a.pid); end if;
  select count(*), count(*) filter (where team = 0) into n, r from draw.players where room_id = a.rid and not has_left and not skipped and draw.around(last_seen);
  if n < 2 then raise exception 'You need at least 2 players to start.'; end if;
  if rm.mode = 'teams' and (r < 2 or n - r < 2) then raise exception 'Each team needs at least 2 players.'; end if;
  update draw.players set in_game = (not has_left and not skipped and draw.around(last_seen)), score = 0, gain = 0, draws = 0, got_ms = null where room_id = a.rid;
  update draw.rooms set turn_no = 0, wins = '{0,0}' where id = a.rid;
  perform draw.next_turn(a.rid);
  perform draw.bump(a.rid);
  return draw.state(a.rid, a.pid);
end $$;

create or replace function public.draw_pick(p_code text, p_token uuid, p_word int) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.phase = 'pick' and rm.drawer_id = a.pid and p_word = any (rm.options) then perform draw.begin_drawing(a.rid, p_word); perform draw.bump(a.rid); end if;
  return draw.state(a.rid, a.pid);
end $$;

-- A guess. p_ms is how long this phone has been showing the drawing: never longer than it has been up, nor more than 4 seconds shorter
-- (that covers slow wifi without letting a phone claim it was instant). Returns the state plus 'judge': right, close or no.
create or replace function public.draw_guess(p_code text, p_token uuid, p_guess text, p_ms int, p_turn int) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms; me draw.players; j int; gone int; txt text := left(btrim(regexp_replace(coalesce(p_guess, ''), '\s+', ' ', 'g')), 32);
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  select * into me from draw.players where id = a.pid;
  if rm.phase <> 'draw' or rm.turn_no <> p_turn or not me.in_game or me.got_ms is not null or txt = '' or a.pid in (rm.drawer_id, coalesce(rm.drawer2_id, rm.drawer_id))
     or now() < rm.starts_at or now() > rm.ends_at + interval '1.5 seconds' then return draw.state(a.rid, a.pid); end if;
  j := draw.judge(txt, rm.word_id);
  if j = 2 then
    gone := greatest(0, (extract(epoch from (now() - rm.starts_at)) * 1000)::int);
    update draw.players set got_ms = least(gone, greatest(coalesce(p_ms, gone), gone - 4000, 300)) where id = a.pid;
    -- teams: the other side gets a second and a half, in case someone there was quicker and their wifi was slower
    if rm.mode = 'teams' then update draw.rooms set ends_at = least(ends_at, now()) where id = a.rid; end if;
  end if;
  update draw.rooms set guess_no = guess_no + 1, guesses = (select coalesce(jsonb_agg(g order by o), '[]'::jsonb) from (
      select g, o from jsonb_array_elements(guesses || jsonb_build_array(jsonb_build_object('n', guess_no + 1, 'who', a.pid, 'team', me.team, 'ok', j = 2, 't', case when j < 2 then txt end))) with ordinality x(g, o) order by o desc limit 40) y) where id = a.rid;
  perform draw.bump(a.rid);
  perform draw.tick(a.rid);
  return draw.state(a.rid, a.pid) || jsonb_build_object('judge', (array['no', 'close', 'right'])[j + 1]);
end $$;

-- The drawer saves the picture so far.
create or replace function public.draw_ink(p_code text, p_token uuid, p_turn int, p_strokes jsonb) returns void
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms; s int;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid;
  s := case a.pid when rm.drawer_id then 0 when rm.drawer2_id then 1 end;
  if s is null or rm.turn_no <> p_turn or rm.phase not in ('draw', 'reveal') or jsonb_typeof(p_strokes) is distinct from 'array' or octet_length(p_strokes::text) > 250000 then return; end if;
  insert into draw.art (room_id, side, turn_no, strokes) values (a.rid, s, p_turn, p_strokes) on conflict (room_id, side) do update set strokes = excluded.strokes, turn_no = excluded.turn_no;
end $$;

-- The picture so far: your own side's while it's being drawn, both once it's over.
create or replace function public.draw_art(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms; t int;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid;
  select team into t from draw.players where id = a.pid;
  return jsonb_build_object('turn', rm.turn_no, 'art', (select coalesce(jsonb_object_agg(side, strokes), '{}'::jsonb) from draw.art
    where room_id = a.rid and turn_no = rm.turn_no and (rm.phase = 'reveal' or rm.mode = 'ffa' or side = t)));
end $$;

-- Host skips the rest of the results.
create or replace function public.draw_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if rm.phase = 'reveal' then perform draw.next_turn(a.rid); perform draw.bump(a.rid); end if;
  return draw.state(a.rid, a.pid);
end $$;

create or replace function public.draw_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update draw.players set in_game = false, score = 0, gain = 0, draws = 0, got_ms = null where room_id = a.rid;
    update draw.rooms set phase = 'lobby', turn_no = 0, drawer_id = null, drawer2_id = null, word_id = null, result = null, wins = '{0,0}', guesses = '[]', phase_ends_at = null where id = a.rid;
    perform draw.bump(a.rid);
  end if;
  return draw.state(a.rid, a.pid);
end $$;

create or replace function public.draw_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = draw, public, pg_temp as $$
declare a record; rm draw.rooms;
begin
  a := draw.auth(p_code, p_token);
  select * into rm from draw.rooms where id = a.rid for update;
  update draw.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform draw.pick_host(a.rid); end if;
  perform draw.bump(a.rid);
  perform draw.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- joining in with the rest of Game Night
-- Chat and emotes, the host's Skip button, keeping the real host, and the Trophy Room. Each part only if it's there.
do $go$
declare f record; d text;
begin
  for f in select p.oid, n.nspname || '.' || p.proname nm from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where (n.nspname = 'public' and p.proname = 'gnaway_skip') or (n.nspname = 'gnsay' and p.proname = 'me') loop
    d := pg_get_functiondef(f.oid);
    if position('''draw''' in d) = 0 then execute replace(d, '''tale'']', '''tale'',''draw'']'); end if;
  end loop;
  if to_regprocedure('gnhost.remember()') is not null then
    alter table draw.rooms add column if not exists main_host uuid;
    drop trigger if exists gn_remember_host on draw.rooms;
    create trigger gn_remember_host before insert or update of host_id on draw.rooms for each row execute function gnhost.remember();
    drop trigger if exists gn_give_host_back on draw.players;
    create trigger gn_give_host_back after update of last_seen on draw.players for each row when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
  if to_regprocedure('gnstat.ended()') is not null then
    drop trigger if exists gn_ended on draw.rooms;
    create constraint trigger gn_ended after update of phase on draw.rooms deferrable initially deferred for each row
      when (old.phase is distinct from new.phase and new.phase = 'over') execute function gnstat.ended();
  end if;
end $go$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema draw from anon, authenticated;
    grant select on public.draw_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'draw\_%' loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

notify pgrst, 'reload schema';
-- Draw N Guess: the words. Level 1 easy, 2 medium, 3 hard, split by ; and after a | come other answers that count.
-- To add your own, put them at the END of a list and run this again.
insert into draw.words (id, level, w)
select l.level * 1000 + x.n, l.level, btrim(x.w, E' \r\n')
from (values
(1, 'cat|kitty;dog|puppy;fish;bird;cow;pig;horse|pony;duck;snake;spider;butterfly;turtle|tortoise;rabbit|bunny;snail;bee;elephant;giraffe;octopus;whale;shark;mouse;frog;
penguin;owl;lion;monkey;crab;dinosaur;caterpillar;ladybug;sun;moon;star;cloud;rain;rainbow;snowman;snowflake;lightning|lightning bolt;tree;flower;leaf;cactus;mushroom;
mountain;volcano;island;house|home;door;window;chair;table;bed;lamp;clock;key;book;pencil;scissors;umbrella;balloon;kite;ball;drum;guitar;bell;candle;cup|mug;fork;spoon;
knife;plate;bottle;hat;shoe;sock;shirt|t-shirt;pants|jeans;dress;glasses;ring;crown;tie|necktie;glove;mitten;car;bus;truck;train;bicycle|bike;boat;airplane|plane|jet;
rocket|rocket ship|spaceship;helicopter;tractor;skateboard;wheel|tire;apple;banana;orange;pear;strawberry;cherry|cherries;grapes;watermelon;pineapple;carrot;corn;egg;
pizza;hamburger|burger;hot dog;taco;ice cream|ice cream cone;cake;cupcake;donut|doughnut;cookie;lollipop|sucker;bread;cheese;eye;nose;mouth|lips;ear;hand;foot;tooth;heart;
bone;ghost;robot;alien;angel;witch;pirate;clown;baby;king;queen;ladder;bridge;fence;anchor;flag;sword;hammer;saw;broom;bucket;rope;box;gift|present;camera;
phone|cell phone|telephone;television|tv;computer|laptop;battery;light bulb|lightbulb;fire|flame;campfire;tent;pumpkin|jack-o-lantern;zipper;button;basketball;football;
baseball;swing;slide;feather;egg carton;smile|smiley face;stop sign;traffic light|stoplight;mailbox|mail box;trash can|garbage can|trash;toilet;bathtub|bath;toothbrush'),
(2, 'lighthouse;treasure map;roller coaster;ferris wheel;hot air balloon;sandcastle|sand castle;waterfall;tornado;igloo;castle;windmill;barn;skyscraper;pyramid;playground;
swimming pool|pool;fishing;fishing pole|fishing rod;camping;bowling;golf;tennis;hockey;boxing;surfing;skiing;ice skating;jump rope;karate;yoga;juggling;magician;astronaut;
firefighter|fireman;police officer|cop|policeman;chef|cook;dentist;doctor;farmer;cowboy;ninja;mermaid;unicorn;dragon;vampire;zombie;werewolf;mummy;scarecrow;superhero;
snowboard;surfboard;scuba diver|diver;parachute|skydiving;submarine;sailboat;canoe;motorcycle;ambulance;fire truck;school bus;garbage truck;bulldozer;race car;
limousine|limo;tank;jellyfish;seahorse;lobster;kangaroo;koala;camel;zebra;gorilla;flamingo;peacock;parrot;ostrich;hedgehog|porcupine;squirrel;beaver;skunk;raccoon;bat;
scorpion;ant;mosquito;dragonfly;grasshopper;starfish;dolphin;alligator|crocodile;wolf;bear;panda;sloth;deer;moose;rooster;turkey;eagle;swan;popcorn;french fries|fries;
spaghetti|noodles;sushi;pancakes;bacon;pretzel;sandwich;peanut butter;birthday cake;milkshake;coffee;lemonade;ketchup;salt and pepper;toaster;microwave;
refrigerator|fridge;blender;washing machine|washer;vacuum|vacuum cleaner;iron;hair dryer|blow dryer;couch|sofa;rocking chair;bunk bed;pillow;blanket;alarm clock;mirror;
chandelier;fireplace;chimney;stairs|staircase;elevator;garage;doorbell;keyhole;padlock|lock;treasure chest|treasure;wallet;purse|handbag;backpack;suitcase|luggage;
high heels|heels;flip flops|sandals;cowboy hat;baseball cap|cap;necklace;earrings;sunglasses;mustache|moustache;beard;ponytail;haircut;tattoo;lipstick;bandage|band-aid;
wheelchair;crutches;x-ray|xray;skeleton;brain;muscle;fingerprint;handshake;high five;headphones;microphone;piano;violin;trumpet;saxophone;harmonica;bagpipes;record player;
disco ball;fireworks;birthday party;wedding;halloween;christmas tree;stocking;santa claus|santa;reindeer;easter egg;turkey dinner;parade;circus;zoo;aquarium;library;
hospital;airport;gas station;grocery store|supermarket;movie theater|cinema;haunted house;graveyard|cemetery;jail|prison;desert;jungle;beach;palm tree;coconut;beehive;
bird nest|nest;spider web|spiderweb|cobweb;dog house|doghouse;fishbowl|fish bowl;lawn mower|lawnmower;wheelbarrow;shovel;flashlight;binoculars;telescope;magnifying glass;
compass;globe;calculator;paint brush|paintbrush;easel;crayon;stapler;paper clip|paperclip;envelope;newspaper;typewriter;dice;playing cards|cards;chess;puzzle;yo-yo;
teddy bear;puppet;slingshot;bow and arrow;boomerang;trampoline;seesaw|teeter totter;merry-go-round|carousel;water slide;bubble bath|bubbles;shower;sneeze;snoring;
nightmare;sleepwalking;picnic;barbecue|bbq|grill;marshmallow;snowball fight;sled|sledding;hockey stick;trophy;medal;referee;cheerleader;finish line;stadium;tug of war'),
(3, 'gravity;time travel|time machine;jealousy;déjà vu;traffic jam;hibernation|hibernate;solar system;black hole;eclipse;electricity;evolution;global warming;recycling|recycle;
earthquake;avalanche;quicksand;tsunami;northern lights;drought;hurricane;invisible|invisible man;shadow;reflection;echo;silence;secret;surprise;boredom|bored;homesick;
brainstorm;daydream|daydreaming;stage fright;cold feet;butterflies in your stomach;piece of cake;raining cats and dogs;couch potato;spill the beans;break a leg;
when pigs fly;elephant in the room;hit the road;cat nap;bookworm;night owl;early bird;copycat;scapegoat;wild goose chase;needle in a haystack;double dip;brain freeze;
pinky promise;blind date;first date;speed dating;honeymoon;divorce;babysitter;family reunion;mother-in-law;identical twins|twins;midlife crisis;garage sale|yard sale;
road trip;jet lag;lost luggage;speeding ticket;flat tire;parallel parking;car wash;hitchhiker;carpool;job interview;overtime;lunch break;boss;lazy;hangover;food poisoning;
leftovers;food fight;all you can eat|buffet;tip jar;coupon;black friday;bankruptcy|broke;lottery;poker face;high score;video game;password;selfie;wifi|wi-fi;autocorrect;
power outage|blackout;low battery;group chat;photobomb;karaoke;air guitar;rock band;stand-up comedy|comedian;magic trick;ventriloquist;tightrope|tightrope walker;
escape room;hide and seek;musical chairs;simon says;truth or dare;rock paper scissors;staring contest;hot potato;capture the flag;home run;slam dunk;hole in one;
photo finish;overtime win;armchair quarterback;benchwarmer;personal trainer;marathon;sunburn;goosebumps;hiccups;bad breath;bed head|bedhead;wedgie;toothache;
stomach ache|stomachache;allergies;fever;claustrophobia;insomnia;sleep talking;tooth fairy;monster under the bed;boogeyman;urban legend;bigfoot|sasquatch;
loch ness monster;crop circles;alien abduction;fountain of youth;pot of gold;message in a bottle;desert island;shipwreck;pirate ship;buried treasure;crime scene;
bank robbery;getaway car;undercover|spy;lie detector;jury duty;witness;prison break;guard dog;witch doctor;crystal ball;fortune teller;voodoo doll;haunted doll;
zombie apocalypse;end of the world;world record;weekend;monday morning;yesterday;birthday suit;thunder;wind;gossip;peer pressure;practical joke|prank;april fools;
whoopee cushion;knock knock joke;dad joke;awkward;charades;third wheel;personal space;cutting in line;elevator music;out of order;lost and found;do not disturb;happy hour;
last call;designated driver')) l(level, list), unnest(string_to_array(l.list, ';')) with ordinality x(w, n)
on conflict (id) do update set level = excluded.level, w = excluded.w;
