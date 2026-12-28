-- Fill It In: one hidden phrase, one team. Everybody secretly picks a letter, then all the picks show at once. 2 to 10 players (1 is practice).
-- The phrase never leaves the server until it's filled in: phones only get the letters that are showing.
-- Run the whole file in the Supabase SQL editor.

drop schema if exists fill cascade;
create schema fill;

create table fill.phrases (
  id  int primary key,
  cat text not null,
  p   text not null
);

create table fill.records (                    -- the most this group has ever banked, for each length of game
  phrases int primary key,
  best    int not null,
  names   text not null
);

create table fill.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby', -- lobby | pick | reveal | done | over
  phrases       int not null default 5,
  secs          int not null default 40,       -- to pick a letter; 0 = no timer
  round_no      int not null default 0,
  turn_no       int not null default 0,
  phrase_id     int,
  used          int[] not null default '{}',
  shown         text not null default '',      -- letters picked so far, right or wrong
  pickers       uuid[] not null default '{}',  -- at most 5 people pick each turn, and it goes around
  hearts        int not null default 5,
  bank          int not null default 0,        -- safe
  pot           int not null default 0,        -- this phrase; lost if the hearts run out
  outcome       text,                          -- solved | filled | lost
  phase_ends_at timestamptz,
  result        jsonb,
  record        jsonb,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table fill.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references fill.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  score     int not null default 0,            -- what this person brought in
  gain      int not null default 0,            -- of that, from this phrase
  solves    int not null default 0,
  misses    int not null default 0,
  pick      text,                              -- a letter, - for nothing, or ! and the whole phrase
  picked_at timestamptz,
  has_left  boolean not null default false,
  skipped   boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on fill.players (room_id);

drop table if exists public.fill_pings;
create table public.fill_pings (room_id uuid primary key, version bigint not null);
alter table public.fill_pings enable row level security;
create policy "anyone can read pings" on public.fill_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.fill_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create or replace function fill.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function fill.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function fill.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function fill.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update fill.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.fill_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function fill.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from fill.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function fill.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from fill.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function fill.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from fill.players where room_id = rid and not has_left and fill.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update fill.rooms set host_id = nh where id = rid; end if;
end $$;

create or replace function fill.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from fill.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from fill.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones deadlock with the scoring)
  if exists (select 1 from fill.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from fill.rooms where id = rid for update skip locked;
  if found then update fill.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;

create or replace function fill.bare(t text) returns text language sql immutable as $$ select regexp_replace(upper(coalesce(t, '')), '[^A-Z]', '', 'g') $$;

-- The board the way phones see it: letters nobody has found are _
create or replace function fill.board(p text, shown text) returns text language sql immutable as $$
  select coalesce(string_agg(case when c between 'A' and 'Z' and position(c in shown) = 0 then '_' else c end, '' order by n), '') from regexp_split_to_table(p, '') with ordinality q(c, n)
$$;

create or replace function fill.next_turn(rid uuid) returns void language plpgsql as $$
declare rm fill.rooms;
begin
  update fill.players set in_game = true where room_id = rid and not in_game and not has_left and not skipped and fill.around(last_seen);
  update fill.players set pick = null, picked_at = null where room_id = rid;
  update fill.rooms set phase = 'pick', turn_no = turn_no + 1, result = null, phase_ends_at = case when secs > 0 then now() + make_interval(secs => secs) end,
    pickers = array(select id from (select id, (row_number() over (order by slot) - 1 - turn_no * 5) n, count(*) over () k from fill.players where room_id = rid and in_game and not has_left and not skipped) q order by ((n % k) + k) % k limit 5) where id = rid;
end $$;

create or replace function fill.next_phrase(rid uuid) returns void language plpgsql as $$
declare rm fill.rooms; pid int; n int; old fill.records; who text;
begin
  select * into rm from fill.rooms where id = rid;
  rm.bank := rm.bank + rm.pot;                             -- this phrase's money is safe now
  update fill.rooms set bank = rm.bank, pot = 0 where id = rid;
  update fill.players set gain = 0 where room_id = rid;
  if rm.round_no >= rm.phrases then
    select * into old from fill.records where phrases = rm.phrases;
    select string_agg(nickname, ', ' order by score desc, joined_at) into who from fill.players where room_id = rid and in_game;
    if rm.bank > coalesce(old.best, 0) then insert into fill.records (phrases, best, names) values (rm.phrases, rm.bank, who) on conflict (phrases) do update set best = excluded.best, names = excluded.names; end if;
    update fill.rooms set phase = 'over', phase_ends_at = null, record = jsonb_build_object('old', old.best, 'names', old.names, 'new', rm.bank > coalesce(old.best, 0)) where id = rid;
    return;
  end if;
  select id into pid from fill.phrases where id <> all (rm.used) order by random() limit 1;
  if pid is null then rm.used := '{}'; select id into pid from fill.phrases order by random() limit 1; end if;
  if pid is null then raise exception 'No phrases are loaded. Run the last SQL block.'; end if;
  select count(*) into n from fill.players where room_id = rid and not has_left and not skipped and fill.around(last_seen);
  update fill.rooms set round_no = round_no + 1, phrase_id = pid, used = rm.used || pid, shown = '', hearts = 4 + (least(n, 10) + 1) / 2, outcome = null where id = rid;
  perform fill.next_turn(rid);
end $$;

-- Everybody's in: work it all out together. A right solve beats everything. Two people on one letter: the first gets it, the rest are wasted.
create or replace function fill.resolve(rid uuid) returns void language plpgsql as $$
declare rm fill.rooms; p text; hidden int; x record; rows jsonb := '[]'; won boolean; k text; g int; n int; firsts text := ''; lost int := 0; added text := ''; total int := 0; o text;
begin
  select * into rm from fill.rooms where id = rid;
  select f.p into p from fill.phrases f where id = rm.phrase_id;
  hidden := length(regexp_replace(fill.board(p, rm.shown), '[^_]', '', 'g'));
  won := exists (select 1 from fill.players where room_id = rid and in_game and pick like '!%' and fill.bare(pick) = fill.bare(p));
  for x in select * from fill.players where room_id = rid and in_game and (pick is not null or id = any (rm.pickers)) and (not has_left or pick is not null) order by picked_at nulls last, joined_at loop
    g := 0; n := 0;
    if x.pick is null or x.pick = '-' then k := case when x.id = any (rm.pickers) then 'none' else 'rest' end;
    elsif x.pick like '!%' then
      if fill.bare(x.pick) = fill.bare(p) then k := 'solve'; g := case when total = 0 then hidden * 200 else 0 end; total := total + g; update fill.players set solves = solves + 1 where id = x.id;
      else k := 'bad'; lost := lost + 2; update fill.players set misses = misses + 1 where id = x.id; end if;
    elsif won then k := 'late';                              -- somebody solved it: the letters don't matter
    elsif position(x.pick in firsts) > 0 then k := 'dup';
    else
      firsts := firsts || x.pick; n := length(p) - length(replace(p, x.pick, ''));
      if n > 0 then k := case when x.pick in ('A', 'E', 'I', 'O', 'U') then 'vowel' else 'hit' end; g := case when k = 'hit' then n * 100 else 0 end; total := total + g; added := added || x.pick;
      else k := 'miss'; lost := lost + 1; update fill.players set misses = misses + 1 where id = x.id; end if;
    end if;
    if g > 0 then update fill.players set score = score + g, gain = gain + g where id = x.id; end if;
    rows := rows || jsonb_build_array(jsonb_build_object('id', x.id, 'k', k, 'pick', case when x.pick like '!%' then upper(substr(x.pick, 2)) else x.pick end, 'n', n, 'gain', g));
  end loop;
  if won then lost := 0; end if;
  o := case when won then 'solved' when position('_' in fill.board(p, rm.shown || firsts)) = 0 then 'filled' when rm.hearts - lost <= 0 then 'lost' end;
  if o = 'lost' then update fill.players set score = score - gain, gain = 0 where room_id = rid; end if;
  update fill.rooms set shown = shown || firsts, hearts = greatest(0, hearts - lost), pot = case when o = 'lost' then 0 else pot + total end, outcome = o,
    result = jsonb_build_object('rows', rows, 'new', added, 'lost', lost, 'hidden', hidden, 'gave_up', case when o = 'lost' then rm.pot + total end),
    phase = case when won then 'done' else 'reveal' end, phase_ends_at = now() + case when won then interval '30 seconds' else make_interval(secs => 5 + least(4, jsonb_array_length(rows) / 2)) end where id = rid;
end $$;

create or replace function fill.tick(rid uuid) returns void language plpgsql as $$
declare rm fill.rooms; changed boolean := false;
begin
  select * into rm from fill.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from fill.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform fill.pick_host(rid);
    if (select host_id from fill.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'pick' and (now() >= rm.phase_ends_at + interval '1.5 seconds' or not exists (select 1 from fill.players where room_id = rid and in_game and not has_left and not skipped and pick is null))
     and exists (select 1 from fill.players where room_id = rid and in_game and not has_left and not skipped) then perform fill.resolve(rid); changed := true;
  elsif rm.phase = 'reveal' and now() >= rm.phase_ends_at then
    if rm.outcome is null then perform fill.next_turn(rid); else update fill.rooms set phase = 'done', phase_ends_at = now() + interval '30 seconds' where id = rid; end if; changed := true;
  elsif rm.phase = 'done' and now() >= rm.phase_ends_at then perform fill.next_phrase(rid); changed := true;
  end if;
  if changed then perform fill.bump(rid); end if;
end $$;

create or replace function fill.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm fill.rooms; me fill.players; f fill.phrases; on_ boolean;
begin
  select * into rm from fill.rooms where id = rid;
  select * into me from fill.players where id = pid;
  select * into f from fill.phrases where id = rm.phrase_id;
  on_ := rm.phase in ('pick', 'reveal', 'done');
  return jsonb_build_object(
    'now', fill.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'phrases', rm.phrases, 'secs', rm.secs, 'round_no', rm.round_no, 'turn_no', rm.turn_no, 'hearts', rm.hearts, 'bank', rm.bank, 'pot', rm.pot, 'outcome', case when rm.phase in ('reveal', 'done') then rm.outcome end, 'phase_ends_at', fill.ms(rm.phase_ends_at),
      'cat', case when on_ then f.cat end, 'board', case when rm.phase = 'done' then f.p when on_ then fill.board(f.p, rm.shown) end, 'shown', case when on_ then rm.shown end,
      'pickers', case when rm.phase = 'pick' then to_jsonb(rm.pickers) end, 'pick', case when rm.phase = 'pick' then me.pick end,
      'result', case when rm.phase in ('reveal', 'done') then rm.result end, 'record', case when rm.phase = 'over' then rm.record end,
      'best', (select best from fill.records where phrases = rm.phrases)),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'nickname', x.nickname, 'slot', x.slot, 'in_game', x.in_game, 'score', x.score, 'solves', x.solves, 'misses', x.misses,
        'in', x.pick is not null, 'gone', x.has_left, 'skipped', x.skipped, 'connected', fill.connected(x.last_seen)) order by x.joined_at, x.id), '[]'::jsonb)
      from fill.players x where x.room_id = rid and (not x.has_left or (x.in_game and x.score > 0 and rm.phase <> 'lobby'))));
end $$;

create or replace function public.fill_current_lobby() returns jsonb
language sql stable security definer set search_path = fill, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from fill.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from fill.players where room_id = r.id and not has_left))
  from fill.rooms r
  where exists (select 1 from fill.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.fill_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fill, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.fill_pings where room_id in (select id from fill.rooms where updated_at < now() - interval '12 hours');
  delete from fill.rooms where updated_at < now() - interval '12 hours';
  insert into fill.rooms (code) values (fill.gen_code()) returning id into rid;
  insert into fill.players (room_id, token, nickname, slot) values (rid, p_token, fill.clean_nick(rid, p_nickname), 0) returning id into pid;
  update fill.rooms set host_id = pid where id = rid;
  perform fill.bump(rid);
  return fill.state(rid, pid);
end $$;

create or replace function public.fill_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fill, public, pg_temp as $$
declare rm fill.rooms; pid uuid; s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from fill.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from fill.players where room_id = rm.id and token = p_token;
  if pid is not null then update fill.players set has_left = false, skipped = false, last_seen = now() where id = pid;
  else
    if (select count(*) from fill.players where room_id = rm.id and not has_left) >= 10 then raise exception 'That lobby is full (10 players).'; end if;
    select min(g) into s from generate_series(0, 9) g where g not in (select slot from fill.players where room_id = rm.id and (not has_left or in_game));
    -- walking in mid-round: in on this turn right away
    insert into fill.players (room_id, token, nickname, slot, in_game) values (rm.id, p_token, fill.clean_nick(rm.id, p_nickname), coalesce(s, 0), rm.phase in ('pick', 'reveal', 'done')) returning id into pid;
    if rm.phase = 'pick' and cardinality(rm.pickers) < 5 then update fill.rooms set pickers = pickers || pid where id = rm.id; end if;
  end if;
  perform fill.bump(rm.id);
  return fill.state(rm.id, pid);
end $$;

create or replace function public.fill_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fill, public, pg_temp as $$
declare a record;
begin
  a := fill.auth(p_code, p_token);
  perform fill.tick(a.rid);
  return fill.state(a.rid, a.pid);
end $$;

create or replace function public.fill_set_options(p_code text, p_token uuid, p_phrases int default null, p_secs int default null) returns jsonb
language plpgsql security definer set search_path = fill, public, pg_temp as $$
declare a record; rm fill.rooms;
begin
  a := fill.auth(p_code, p_token);
  select * into rm from fill.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update fill.rooms set phrases = case when p_phrases in (3, 5, 8) then p_phrases else phrases end, secs = case when p_secs in (0, 20, 40) then p_secs else secs end where id = a.rid;
  perform fill.bump(a.rid);
  return fill.state(a.rid, a.pid);
end $$;

create or replace function public.fill_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fill, public, pg_temp as $$
declare a record; rm fill.rooms;
begin
  a := fill.auth(p_code, p_token);
  select * into rm from fill.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return fill.state(a.rid, a.pid); end if;
  update fill.players set in_game = (not has_left and not skipped and fill.around(last_seen)), score = 0, gain = 0, solves = 0, misses = 0 where room_id = a.rid;
  update fill.rooms set round_no = 0, turn_no = 0, bank = 0, pot = 0, record = null where id = a.rid;
  perform fill.next_phrase(a.rid);
  perform fill.bump(a.rid);
  return fill.state(a.rid, a.pid);
end $$;

-- p_pick: a letter, "-" to sit it out, or "!" and the whole phrase
create or replace function public.fill_pick(p_code text, p_token uuid, p_turn int, p_pick text) returns jsonb
language plpgsql security definer set search_path = fill, public, pg_temp as $$
declare a record; rm fill.rooms; me fill.players; t text := upper(btrim(coalesce(p_pick, '')));
begin
  a := fill.auth(p_code, p_token);
  select * into rm from fill.rooms where id = a.rid for update;
  select * into me from fill.players where id = a.pid;
  if rm.phase <> 'pick' or rm.turn_no <> p_turn or not me.in_game or me.pick is not null then return fill.state(a.rid, a.pid); end if;
  if t ~ '^[A-Z]$' then
    if not a.pid = any (rm.pickers) then raise exception 'You''re sitting this pick out.'; end if;
    if position(t in rm.shown) > 0 then raise exception 'That letter was already picked.'; end if;
  elsif t like '!%' and length(fill.bare(t)) > 0 then t := left(t, 60);
  elsif t <> '-' then return fill.state(a.rid, a.pid); end if;
  update fill.players set pick = t, picked_at = clock_timestamp() where id = a.pid;
  perform fill.bump(a.rid);
  perform fill.tick(a.rid);
  return fill.state(a.rid, a.pid);
end $$;

create or replace function public.fill_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fill, public, pg_temp as $$
declare a record; rm fill.rooms;
begin
  a := fill.auth(p_code, p_token);
  select * into rm from fill.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if rm.phase = 'done' then perform fill.next_phrase(a.rid); perform fill.bump(a.rid); end if;
  return fill.state(a.rid, a.pid);
end $$;

create or replace function public.fill_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fill, public, pg_temp as $$
declare a record; rm fill.rooms;
begin
  a := fill.auth(p_code, p_token);
  select * into rm from fill.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update fill.players set in_game = false, score = 0, gain = 0, solves = 0, misses = 0, pick = null where room_id = a.rid;
    update fill.rooms set phase = 'lobby', round_no = 0, phrase_id = null, shown = '', bank = 0, pot = 0, outcome = null, result = null, record = null, phase_ends_at = null where id = a.rid;
    perform fill.bump(a.rid);
  end if;
  return fill.state(a.rid, a.pid);
end $$;

create or replace function public.fill_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = fill, public, pg_temp as $$
declare a record; rm fill.rooms;
begin
  a := fill.auth(p_code, p_token);
  select * into rm from fill.rooms where id = a.rid for update;
  update fill.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform fill.pick_host(a.rid); end if;
  perform fill.bump(a.rid);
  perform fill.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- joining in with the rest of Game Night
-- Chat and emotes, the host's Skip button, keeping the real host, and the Trophy Room. Each part only if it's there.
do $go$
declare f record; d text;
begin
  for f in select p.oid, n.nspname || '.' || p.proname nm from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where (n.nspname = 'public' and p.proname = 'gnaway_skip') or (n.nspname = 'gnsay' and p.proname = 'me') loop
    d := pg_get_functiondef(f.oid);
    if position('''fill''' in d) = 0 then execute regexp_replace(d, '(''tale''(,''[a-z]+'')*)\]', '\1,''fill'']'); end if;
  end loop;
  if to_regprocedure('gnhost.remember()') is not null then
    alter table fill.rooms add column if not exists main_host uuid;
    drop trigger if exists gn_remember_host on fill.rooms;
    create trigger gn_remember_host before insert or update of host_id on fill.rooms for each row execute function gnhost.remember();
    drop trigger if exists gn_give_host_back on fill.players;
    create trigger gn_give_host_back after update of last_seen on fill.players for each row when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
end $go$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema fill from anon, authenticated;
    grant select on public.fill_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'fill\_%' loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

-- The phrases: a category, then what goes with it
insert into fill.phrases (id, cat, p)
select row_number() over (order by l.n, w.n), btrim(split_part(l.t, ': ', 1), E' \t\r\n'), btrim(w.t, E' \r\n') from unnest(string_to_array('Something a kid would say: THE DOG ATE MY HOMEWORK;ARE WE THERE YET;HE STARTED IT;FIVE MORE MINUTES PLEASE;I DON''T LIKE VEGETABLES;THERE''S A MONSTER UNDER MY BED;CAN WE GET A PUPPY;IT WAS LIKE THAT WHEN I FOUND IT;WATCH ME DO A CARTWHEEL;I''M TELLING MOM
Something Mom would say: CLEAN YOUR ROOM;BECAUSE I SAID SO;DON''T MAKE ME TURN THIS CAR AROUND;CLOSE THE REFRIGERATOR;PUT ON A JACKET;WE HAVE FOOD AT HOME;CALL YOUR GRANDMOTHER;DON''T RUN WITH SCISSORS
Something Dad would say: WHO TOUCHED THE THERMOSTAT;MONEY DOESN''T GROW ON TREES;I''M NOT ASLEEP;TURN OFF THE LIGHTS;WE''RE NOT LOST;GO ASK YOUR MOTHER;PULL MY FINGER
Something Grandma would say: YOU LOOK SO SKINNY;EAT SOMETHING;LOOK HOW BIG YOU GOT;WHEN ARE YOU GETTING MARRIED
Something your boss would say: DO YOU HAVE A MINUTE;LET''S CIRCLE BACK;THIS COULD HAVE BEEN AN EMAIL;I NEED YOU TO WORK SATURDAY;WE''RE LIKE A FAMILY HERE
Something a teacher would say: EYES ON YOUR OWN PAPER;NO RUNNING IN THE HALLWAY;DID YOU BRING ENOUGH FOR EVERYBODY
Something a waiter would say: HOW IS EVERYTHING TASTING;CAREFUL THE PLATE IS HOT;WHO HAD THE CHEESEBURGER;DID YOU SAVE ROOM FOR DESSERT
Something a pilot would say: FASTEN YOUR SEAT BELTS;WE''RE EXPECTING SOME TURBULENCE
Something a doctor would say: TAKE A DEEP BREATH;THIS MIGHT PINCH A LITTLE
Something a dentist would say: HAVE YOU BEEN FLOSSING;OPEN WIDE
Something a cop would say: DO YOU KNOW HOW FAST YOU WERE GOING;LICENSE AND REGISTRATION
Something a pirate would say: WALK THE PLANK;WHERE''S THE BURIED TREASURE
Something a robber would say: PUT THE MONEY IN THE BAG;NOBODY MOVE
Something you''d text: ON MY WAY;NEW PHONE WHO DIS;SORRY JUST SAW THIS;DID YOU MAKE IT HOME OKAY
Something you''d yell at the TV: HE WAS SAFE;DON''T GO IN THE BASEMENT;THROW THE BALL;ARE YOU BLIND REF
Something you''d yell in traffic: LEARN HOW TO DRIVE;USE YOUR TURN SIGNAL;THE LIGHT IS GREEN
Bad news: YOUR CAR GOT TOWED;WE''RE OUT OF TOILET PAPER;THE FLIGHT IS CANCELLED;YOUR CARD WAS DECLINED;THE ICE CREAM MACHINE IS BROKEN;YOU''RE NOT THE FATHER
Good news: IT''S A SNOW DAY;DRINKS ARE ON THE HOUSE;YOU WON THE LOTTERY;THE PIZZA IS HERE;SCHOOL IS CANCELLED
A lie everybody tells: I''M FIVE MINUTES AWAY;I READ THE TERMS AND CONDITIONS;MY DIET STARTS MONDAY;I LOVE THE GIFT;JUST ONE MORE EPISODE
A bad excuse: MY ALARM DIDN''T GO OFF;I LOST TRACK OF TIME;MY PHONE DIED;I WAS STUCK IN TRAFFIC
Food: PEANUT BUTTER AND JELLY;MACARONI AND CHEESE;CHICKEN AND WAFFLES;DEEP DISH PIZZA;LEFTOVER CHINESE FOOD;GRILLED CHEESE SANDWICH;BISCUITS AND GRAVY;CHOCOLATE CHIP COOKIES;BUFFALO WINGS WITH RANCH;SPAGHETTI AND MEATBALLS;THANKSGIVING TURKEY;BACON EGG AND CHEESE;HOT DOG WITH EVERYTHING;BANANA SPLIT;CORN ON THE COB;STRAWBERRY SHORTCAKE;LOADED BAKED POTATO;JALAPENO POPPERS
In the kitchen: DIRTY FRYING PAN;JUNK DRAWER;EXPIRED SALAD DRESSING;MICROWAVE POPCORN;GARBAGE DISPOSAL
In the bathroom: ELECTRIC TOOTHBRUSH;CLOGGED TOILET;EMPTY SHAMPOO BOTTLE;RUBBER DUCK
In the garage: EXTENSION CORD;BROKEN LAWN MOWER;CHRISTMAS DECORATIONS;FLAT BASKETBALL
At a wedding: DRUNK UNCLE;THROWING THE BOUQUET;OPEN BAR;CHICKEN DANCE;UGLY BRIDESMAID DRESSES;YOU MAY NOW KISS THE BRIDE
At a birthday party: BLOW OUT THE CANDLES;PIN THE TAIL ON THE DONKEY;BOUNCY CASTLE;CREEPY CLOWN
At the beach: SAND IN YOUR SHORTS;REALLY BAD SUNBURN;VOLLEYBALL GAME;SEAGULL STOLE MY SANDWICH
At the airport: LOST LUGGAGE;TAKE OFF YOUR SHOES;MIDDLE SEAT;CRYING BABY IN ROW SEVEN
At the gym: SOMEBODY ELSE''S SWEAT;JUMPING JACKS;BROKEN TREADMILL
At the zoo: DO NOT FEED THE BEARS;PENGUIN EXHIBIT;MONKEY THROWING SOMETHING
At the casino: LUCKY NUMBER SEVEN;DOUBLE DOWN ON BLACKJACK;ALL YOU CAN EAT BUFFET
At a baseball game: SEVENTH INNING STRETCH;HOT DOG VENDOR;BASES ARE LOADED;HOME RUN
Sports: BUZZER BEATER;HAIL MARY PASS;SLAM DUNK CONTEST;HOLE IN ONE;OVERTIME VICTORY;TRIPLE DOUBLE;MARCH MADNESS;FANTASY FOOTBALL
Place: GRAND CANYON;NIAGARA FALLS;MOUNT RUSHMORE;BROOKLYN BRIDGE;GOLDEN GATE BRIDGE;LAS VEGAS NEVADA;STATUE OF LIBERTY;HAUNTED HOUSE;TRAILER PARK;GAS STATION BATHROOM;BERMUDA TRIANGLE;DOLLAR STORE
Person: MAIL CARRIER;USED CAR SALESMAN;ANGRY NEIGHBOR;EVIL STEPMOTHER;SUBSTITUTE TEACHER;TOOTH FAIRY;MOTHER IN LAW;BRAIN SURGEON;HIGH SCHOOL PRINCIPAL
Animal: GOLDEN RETRIEVER;GREAT WHITE SHARK;THREE LEGGED DOG;LAUGHING HYENA;FAT ORANGE CAT;BLACK WIDOW SPIDER;WILD TURKEY;ANGRY RACCOON
Old saying: EVERY CLOUD HAS A SILVER LINING;DON''T CRY OVER SPILLED MILK;THE EARLY BIRD GETS THE WORM;TWO WRONGS DON''T MAKE A RIGHT;A PENNY SAVED IS A PENNY EARNED;CURIOSITY KILLED THE CAT;WHEN PIGS FLY;PRACTICE MAKES PERFECT;BETTER LATE THAN NEVER;HONESTY IS THE BEST POLICY;DON''T JUDGE A BOOK BY ITS COVER;WHAT GOES UP MUST COME DOWN;TOO MANY COOKS IN THE KITCHEN;LET SLEEPING DOGS LIE
Expression: PIECE OF CAKE;BREAK A LEG;UNDER THE WEATHER;COLD FEET;SPILL THE BEANS;HIT THE NAIL ON THE HEAD;RAINING CATS AND DOGS;ONCE IN A BLUE MOON;BARKING UP THE WRONG TREE;LET THE CAT OUT OF THE BAG;KILL TWO BIRDS WITH ONE STONE;COSTS AN ARM AND A LEG;BEATING A DEAD HORSE;THE ELEPHANT IN THE ROOM;BITE THE BULLET;JUMP ON THE BANDWAGON
Things that go together: SALT AND PEPPER;THUNDER AND LIGHTNING;BRIDE AND GROOM;SOCKS AND SHOES;LOCK AND KEY;HAMMER AND NAILS;KETCHUP AND MUSTARD;COPS AND ROBBERS;COFFEE AND DONUTS
Job nobody wants: PORTA POTTY CLEANER;SHARK DENTIST;CRASH TEST DUMMY;ROADKILL COLLECTOR
Something annoying: SLOW INTERNET;CAR ALARM AT MIDNIGHT;LOUD CHEWING;ROBOCALLS DURING DINNER;STEPPING IN A PUDDLE WITH SOCKS ON;TANGLED HEADPHONES
Something scary: FOOTSTEPS IN THE ATTIC;TWO PERCENT BATTERY;SPIDER ON THE CEILING;BLUE LIGHTS BEHIND YOU;WE NEED TO TALK
Holiday: TRICK OR TREAT;UGLY CHRISTMAS SWEATER;KISS UNDER THE MISTLETOE;FOURTH OF JULY FIREWORKS;VALENTINE''S DAY CHOCOLATES;NEW YEAR''S RESOLUTION;EASTER EGG HUNT;MILK AND COOKIES FOR SANTA
Song everybody knows: HAPPY BIRTHDAY TO YOU;TWINKLE TWINKLE LITTLE STAR;JINGLE BELLS;TAKE ME OUT TO THE BALLGAME;OLD MACDONALD HAD A FARM;ROW ROW ROW YOUR BOAT', E'\n')) with ordinality l(t, n), unnest(string_to_array(split_part(l.t, ': ', 2), ';')) with ordinality w(t, n)
on conflict (id) do update set cat = excluded.cat, p = excluded.p;

notify pgrst, 'reload schema';
