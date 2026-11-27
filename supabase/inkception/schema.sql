-- Inkception: draw it, guess it, draw the guess. For 3 to 10 players, everyone on their own phone.
-- Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
--
-- Every player starts a chain by drawing a secret prompt. Each step the chains move one seat along:
-- the next player sees only the drawing and writes what they think it is, the next draws that guess, and so on.
-- At the end the host reveals every chain, one piece at a time.

drop schema if exists inkc cascade;
create schema inkc;

create table inkc.prompts (
  id   int primary key,
  text text not null
);

create table inkc.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',   -- lobby | play | reveal
  round_no      int not null default 0,
  n             int not null default 0,          -- players (and chains) this round
  step          int not null default 0,          -- even steps are drawings, odd steps are guesses
  steps_total   int not null default 0,
  draw_secs     int not null default 60,
  guess_secs    int not null default 35,
  phase_ends_at timestamptz,
  reveal_chain  int not null default 0,
  reveal_step   int not null default 0,          -- how many pieces of the current chain are showing
  used          int[] not null default '{}',
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table inkc.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references inkc.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  seat      int,
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on inkc.players (room_id);

-- One chain per player per round: the prompt it started from.
create table inkc.chains (
  room_id  uuid not null references inkc.rooms(id) on delete cascade,
  round_no int not null,
  chain    int not null,
  prompt   text not null,
  primary key (room_id, round_no, chain)
);

-- One piece of a chain: a drawing (a list of strokes) or a guess.
create table inkc.entries (
  room_id   uuid not null references inkc.rooms(id) on delete cascade,
  round_no  int not null,
  chain     int not null,
  step      int not null,
  player_id uuid,
  drawing   jsonb,
  guess     text,
  primary key (room_id, round_no, chain, step)
);

drop table if exists public.inkc_pings;
create table public.inkc_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.inkc_pings enable row level security;
create policy "anyone can read pings" on public.inkc_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.inkc_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function inkc.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function inkc.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function inkc.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update inkc.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.inkc_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function inkc.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from inkc.rooms where code = c);
  end loop;
  return c;
end $$;

create function inkc.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from inkc.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function inkc.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from inkc.players
   where room_id = rid and not has_left and inkc.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update inkc.rooms set host_id = nh where id = rid; end if;
end $$;

-- ---------------------------------------------------------------- game flow

-- The step is over: anything not handed in becomes a blank, then on to the next step or the reveal.
create function inkc.advance(rid uuid) returns void language plpgsql as $$
declare rm inkc.rooms;
begin
  select * into rm from inkc.rooms where id = rid;
  insert into inkc.entries (room_id, round_no, chain, step, player_id, drawing, guess)
  select rid, rm.round_no, c, rm.step,
         (select id from inkc.players where room_id = rid and in_game and seat = (c + rm.step) % rm.n),
         case when rm.step % 2 = 0 then '[]'::jsonb end,
         case when rm.step % 2 = 1 then '' end
    from generate_series(0, rm.n - 1) c
  on conflict do nothing;
  if rm.step + 1 >= rm.steps_total then
    update inkc.rooms set phase = 'reveal', reveal_chain = 0, reveal_step = 0, phase_ends_at = null where id = rid;
  else
    update inkc.rooms set step = rm.step + 1,
      phase_ends_at = now() + make_interval(secs => case when (rm.step + 1) % 2 = 0 then rm.draw_secs else rm.guess_secs end)
    where id = rid;
  end if;
end $$;

-- True once everyone who is still here has handed in this step.
create function inkc.all_in(rid uuid) returns boolean language plpgsql stable as $$
declare rm inkc.rooms;
begin
  select * into rm from inkc.rooms where id = rid;
  return not exists (
    select 1 from inkc.players p
     where p.room_id = rid and p.in_game and not p.has_left and inkc.connected(p.last_seen)
       and not exists (select 1 from inkc.entries e where e.room_id = rid and e.round_no = rm.round_no
                        and e.step = rm.step and e.chain = ((p.seat - rm.step) % rm.n + rm.n) % rm.n));
end $$;

create function inkc.tick(rid uuid) returns void language plpgsql as $$
declare
  rm inkc.rooms;
  changed boolean := false;
begin
  select * into rm from inkc.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from inkc.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform inkc.pick_host(rid);
    if (select host_id from inkc.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  -- Phones hand their work in themselves when the clock runs out; this is the backstop a few seconds later.
  if rm.phase = 'play' and (now() >= rm.phase_ends_at + interval '4 seconds' or inkc.all_in(rid)) then
    perform inkc.advance(rid);
    changed := true;
  end if;
  if changed then perform inkc.bump(rid); end if;
end $$;

create function inkc.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm inkc.rooms; me inkc.players;
begin
  select * into rm from inkc.rooms where id = rid;
  select * into me from inkc.players where id = pid;
  return jsonb_build_object(
    'now', inkc.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'round_no', rm.round_no, 'n', rm.n, 'step', rm.step, 'steps_total', rm.steps_total,
      'draw_secs', rm.draw_secs, 'guess_secs', rm.guess_secs,
      'phase_ends_at', case when rm.phase_ends_at is null then null else inkc.ms(rm.phase_ends_at) end,
      'reveal_chain', rm.reveal_chain, 'reveal_step', rm.reveal_step),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game, 'seat', p.seat,
        'connected', inkc.connected(p.last_seen),
        'done', rm.phase = 'play' and p.in_game and exists (
                  select 1 from inkc.entries e where e.room_id = rid and e.round_no = rm.round_no and e.step = rm.step
                     and e.chain = ((p.seat - rm.step) % rm.n + rm.n) % rm.n)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from inkc.players p where p.room_id = rid and (not p.has_left or p.in_game)));
end $$;

create function inkc.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from inkc.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from inkc.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  update inkc.players set last_seen = now() where id = pid;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.inkc_current_lobby() returns jsonb
language sql stable security definer set search_path = inkc, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from inkc.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from inkc.players where room_id = r.id and not has_left))
  from inkc.rooms r
  where exists (select 1 from inkc.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.inkc_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.inkc_pings where room_id in
    (select id from inkc.rooms where updated_at < now() - interval '12 hours');
  delete from inkc.rooms where updated_at < now() - interval '12 hours';
  insert into inkc.rooms (code) values (inkc.gen_code()) returning id into rid;
  insert into inkc.players (room_id, token, nickname, slot)
    values (rid, p_token, inkc.clean_nick(rid, p_nickname), 0) returning id into pid;
  update inkc.rooms set host_id = pid where id = rid;
  perform inkc.bump(rid);
  return inkc.state(rid, pid);
end $$;

create or replace function public.inkc_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare
  rm inkc.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from inkc.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from inkc.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update inkc.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from inkc.players where room_id = rm.id and not has_left;
    if n >= 10 then raise exception 'That lobby is full (10 players).'; end if;
    select min(g) into s from generate_series(0, 9) g
     where g not in (select slot from inkc.players where room_id = rm.id and (not has_left or in_game));
    insert into inkc.players (room_id, token, nickname, slot)
      values (rm.id, p_token, inkc.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform inkc.bump(rm.id);
  return inkc.state(rm.id, pid);
end $$;

create or replace function public.inkc_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record;
begin
  a := inkc.auth(p_code, p_token);
  perform inkc.tick(a.rid);
  return inkc.state(a.rid, a.pid);
end $$;

-- Host picks how long everyone gets to draw.
create or replace function public.inkc_set_draw_time(p_code text, p_token uuid, p_secs int) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change that.'; end if;
  if p_secs not in (45, 60, 90) then raise exception 'Pick 45, 60 or 90 seconds.'; end if;
  update inkc.rooms set draw_secs = p_secs where id = a.rid;
  perform inkc.bump(a.rid);
  return inkc.state(a.rid, a.pid);
end $$;

-- Seats everyone, deals each player a secret prompt, and starts the first drawing.
create or replace function public.inkc_start_round(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare
  a record;
  rm inkc.rooms;
  cnt int;
  ids int[];
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start.'; end if;
  if rm.phase = 'play' then return inkc.state(a.rid, a.pid); end if;
  select count(*) into cnt from inkc.players where room_id = a.rid and not has_left and inkc.connected(last_seen);
  if cnt < 3 then raise exception 'You need at least 3 players.'; end if;
  cnt := least(cnt, 10);

  update inkc.players set in_game = false, seat = null where room_id = a.rid;
  update inkc.players p set in_game = true, seat = s.seat from (
    select id, (row_number() over (order by random()) - 1)::int as seat from (
      select id from inkc.players
       where room_id = a.rid and not has_left and inkc.connected(last_seen) order by joined_at, id limit 10) x) s
   where p.id = s.id;

  if (select count(*) from inkc.prompts where id <> all (rm.used)) < cnt then rm.used := '{}'; end if;
  select array_agg(id) into ids from (select id from inkc.prompts where id <> all (rm.used) order by random() limit cnt) q;
  if coalesce(cardinality(ids), 0) < cnt then raise exception 'The prompt list is empty. Run the install script again.'; end if;

  delete from inkc.entries where room_id = a.rid;
  delete from inkc.chains where room_id = a.rid;
  insert into inkc.chains (room_id, round_no, chain, prompt)
    select a.rid, rm.round_no + 1, g - 1, (select text from inkc.prompts where id = ids[g]) from generate_series(1, cnt) g;
  update inkc.rooms set phase = 'play', round_no = round_no + 1, n = cnt, step = 0, steps_total = least(cnt, 6),
    used = rm.used || ids, reveal_chain = 0, reveal_step = 0,
    phase_ends_at = now() + make_interval(secs => rm.draw_secs) where id = a.rid;
  perform inkc.bump(a.rid);
  return inkc.state(a.rid, a.pid);
end $$;

-- What I have to do this step: the prompt to draw, or the drawing to guess. Only ever my own chain's last piece.
create or replace function public.inkc_get_task(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare
  a record;
  rm inkc.rooms;
  me inkc.players;
  ch int;
  prev inkc.entries;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid;
  select * into me from inkc.players where id = a.pid;
  if rm.phase <> 'play' or not me.in_game then return null; end if;
  ch := ((me.seat - rm.step) % rm.n + rm.n) % rm.n;
  if rm.step > 0 then
    select * into prev from inkc.entries where room_id = a.rid and round_no = rm.round_no and chain = ch and step = rm.step - 1;
  end if;
  return jsonb_build_object(
    'round_no', rm.round_no, 'step', rm.step,
    'kind', case when rm.step % 2 = 0 then 'draw' else 'guess' end,
    'prompt', case when rm.step = 0 then (select prompt from inkc.chains where room_id = a.rid and round_no = rm.round_no and chain = ch)
                   when rm.step % 2 = 0 then prev.guess end,
    'drawing', case when rm.step % 2 = 1 then prev.drawing end,
    'from', (select nickname from inkc.players where id = prev.player_id),
    'done', exists (select 1 from inkc.entries where room_id = a.rid and round_no = rm.round_no and chain = ch and step = rm.step));
end $$;

-- Hand in my drawing or my guess for this step.
create or replace function public.inkc_submit(p_code text, p_token uuid, p_step int,
                                              p_drawing jsonb default null, p_guess text default null) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare
  a record;
  rm inkc.rooms;
  me inkc.players;
  ch int;
  g text;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid for update;
  select * into me from inkc.players where id = a.pid;
  if rm.phase <> 'play' or p_step is distinct from rm.step then return inkc.state(a.rid, a.pid); end if;   -- too late: the game moved on
  if not me.in_game then raise exception 'You are watching this round.'; end if;
  ch := ((me.seat - rm.step) % rm.n + rm.n) % rm.n;
  if rm.step % 2 = 0 then
    if p_drawing is null or jsonb_typeof(p_drawing) <> 'array' then raise exception 'That is not a drawing.'; end if;
    if octet_length(p_drawing::text) > 150000 then raise exception 'That drawing is too big. Undo a few strokes.'; end if;
    insert into inkc.entries (room_id, round_no, chain, step, player_id, drawing)
      values (a.rid, rm.round_no, ch, rm.step, a.pid, p_drawing)
    on conflict (room_id, round_no, chain, step) do update set drawing = excluded.drawing, player_id = excluded.player_id;
  else
    g := left(btrim(regexp_replace(coalesce(p_guess, ''), '\s+', ' ', 'g')), 60);
    insert into inkc.entries (room_id, round_no, chain, step, player_id, guess)
      values (a.rid, rm.round_no, ch, rm.step, a.pid, g)
    on conflict (room_id, round_no, chain, step) do update set guess = excluded.guess, player_id = excluded.player_id;
  end if;
  if inkc.all_in(a.rid) then perform inkc.advance(a.rid); end if;
  perform inkc.bump(a.rid);
  return inkc.state(a.rid, a.pid);
end $$;

-- Host shows the next piece of the chain, or moves on to the next chain.
create or replace function public.inkc_reveal_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host reveals the chains.'; end if;
  if rm.phase = 'reveal' then
    if rm.reveal_step < rm.steps_total then
      update inkc.rooms set reveal_step = reveal_step + 1 where id = a.rid;
    elsif rm.reveal_chain < rm.n - 1 then
      update inkc.rooms set reveal_chain = reveal_chain + 1, reveal_step = 0 where id = a.rid;
    end if;
    perform inkc.bump(a.rid);
  end if;
  return inkc.state(a.rid, a.pid);
end $$;

-- A whole chain, for the reveal. Chains the host hasn't reached yet stay hidden.
create or replace function public.inkc_get_chain(p_code text, p_token uuid, p_chain int) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid;
  if rm.phase <> 'reveal' or p_chain is null or p_chain < 0 or p_chain > rm.reveal_chain then return null; end if;
  return jsonb_build_object(
    'round_no', rm.round_no, 'chain', p_chain,
    'prompt', (select prompt from inkc.chains where room_id = a.rid and round_no = rm.round_no and chain = p_chain),
    'entries', (select coalesce(jsonb_agg(jsonb_build_object(
                  'step', e.step, 'player_id', e.player_id, 'drawing', e.drawing, 'guess', e.guess) order by e.step), '[]'::jsonb)
                  from inkc.entries e where e.room_id = a.rid and e.round_no = rm.round_no and e.chain = p_chain));
end $$;

create or replace function public.inkc_back_to_lobby(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  update inkc.players set in_game = false, seat = null where room_id = a.rid;
  update inkc.rooms set phase = 'lobby', phase_ends_at = null where id = a.rid;
  perform inkc.bump(a.rid);
  return inkc.state(a.rid, a.pid);
end $$;

create or replace function public.inkc_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid for update;
  update inkc.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform inkc.pick_host(a.rid); end if;
  perform inkc.bump(a.rid);
  perform inkc.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema inkc from anon, authenticated;
    grant select on public.inkc_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'inkc\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
