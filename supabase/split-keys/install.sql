-- Split Keys: the keyboard is split up between everybody's phones. A clue comes up and the team types the answer together,
-- each person hitting only their own letters, in order, against one clock. 2 to 8 players (1 is practice).
-- The answer never leaves the server until it's typed or skipped, and nobody's phone is told who has the next letter until it's been stuck a while.
-- Run the whole file in the Supabase SQL editor.

drop schema if exists skey cascade;
create schema skey;

create table skey.words (w text primary key, clue text not null);

create table skey.records (                    -- the most words this group has ever typed, for each length of game
  secs  int primary key,
  best  int not null,
  names text not null
);

create table skey.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby', -- lobby | play | over
  secs          int not null default 180,
  round_no      int not null default 0,        -- which word we're on, counting skipped ones
  score         int not null default 0,        -- words finished
  word          text,
  used          text[] not null default '{}',
  at            int not null default 0,        -- letters typed so far
  open_at       timestamptz,                   -- keys work from here: 3-2-1 at the start, a breath between words
  turn_at       timestamptz,                   -- when the letter we're waiting on became the next one
  dealt         uuid[] not null default '{}',  -- who has keys right now, in slot order
  last          jsonb,                         -- the word that just ended, for everyone to see
  record        jsonb,
  phase_ends_at timestamptz,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table skey.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references skey.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  keys      text not null default '',          -- this phone's letters
  hits      int not null default 0,
  wrong     int not null default 0,
  held_ms   int not null default 0,            -- how long everybody waited on this person's letters
  worst     jsonb,                             -- their longest one: {c, ms}
  frozen_at timestamptz,                       -- a wrong letter locks your keys until then
  skip      boolean not null default false,
  has_left  boolean not null default false,
  skipped   boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on skey.players (room_id);

drop table if exists public.skey_pings;
create table public.skey_pings (room_id uuid primary key, version bigint not null);
alter table public.skey_pings enable row level security;
create policy "anyone can read pings" on public.skey_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.skey_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create or replace function skey.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function skey.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function skey.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function skey.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update skey.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.skey_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function skey.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from skey.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function skey.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from skey.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function skey.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from skey.players where room_id = rid and not has_left and skey.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update skey.rooms set host_id = nh where id = rid; end if;
end $$;

create or replace function skey.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from skey.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from skey.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones deadlock with the scoring)
  if exists (select 1 from skey.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from skey.rooms where id = rid for update skip locked;
  if found then update skey.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;


create or replace function skey.active(rid uuid) returns uuid[] language sql stable as $$
  select coalesce(array_agg(id order by slot), '{}') from skey.players where room_id = rid and in_game and not has_left and not skipped
$$;

-- Hand out the keys: every letter still needed goes to somebody, spread around, then extra letters fill up each phone.
create or replace function skey.deal(rid uuid) returns void language plpgsql as $$
declare rm skey.rooms; ids uuid[]; k int; per int; need text[]; extra text[]; hands text[]; c text; i int := 0; j int;
begin
  select * into rm from skey.rooms where id = rid;
  ids := skey.active(rid); k := cardinality(ids);
  update skey.players set keys = '' where room_id = rid;
  update skey.rooms set dealt = ids where id = rid;
  if k = 0 then return; end if;
  per := case k when 1 then 12 when 2 then 8 when 3 then 6 when 4 then 6 when 5 then 5 when 6 then 4 else 3 end;
  select array_agg(x order by random()) into need from (select distinct x from regexp_split_to_table(substr(rm.word, rm.at + 1), '') x) q;
  select array_agg(x order by random() * case when x in ('J', 'Q', 'X', 'Z') then 4 else 1 end) into extra from regexp_split_to_table('ABCDEFGHIJKLMNOPQRSTUVWXYZ', '') x where x <> all (need);
  select array_agg(x order by random()) into ids from unnest(ids) x;
  hands := array_fill(''::text, array[k]);
  foreach c in array need || extra loop
    j := i % k + 1;
    exit when length(hands[j]) >= per and i >= cardinality(need);
    hands[j] := hands[j] || c; i := i + 1;
  end loop;
  update skey.players p set keys = (select string_agg(x, '' order by random()) from regexp_split_to_table(hands[array_position(ids, p.id)], '') x) where p.id = any (ids);
end $$;

create or replace function skey.next_word(rid uuid, wait numeric) returns void language plpgsql as $$
declare rm skey.rooms; nw text;
begin
  select * into rm from skey.rooms where id = rid;
  select w into nw from skey.words where w <> all (rm.used) order by random() limit 1;
  if nw is null then rm.used := '{}'; select w into nw from skey.words where w is distinct from rm.word order by random() limit 1; end if;
  if nw is null then raise exception 'No words are loaded. Run the last SQL block.'; end if;
  update skey.players set skip = false, frozen_at = null where room_id = rid;
  -- the clock stops for the breath between words
  update skey.rooms set word = nw, used = rm.used || nw, round_no = round_no + 1, at = 0, open_at = now() + make_interval(secs => wait), turn_at = now() + make_interval(secs => wait),
    phase_ends_at = phase_ends_at + make_interval(secs => wait) where id = rid;
  perform skey.deal(rid);
end $$;

create or replace function skey.finish(rid uuid) returns void language plpgsql as $$
declare rm skey.rooms; old skey.records; who text;
begin
  select * into rm from skey.rooms where id = rid;
  select * into old from skey.records where secs = rm.secs;
  select string_agg(nickname, ', ' order by joined_at) into who from skey.players where room_id = rid and in_game;
  if rm.score > coalesce(old.best, 0) then insert into skey.records (secs, best, names) values (rm.secs, rm.score, who) on conflict (secs) do update set best = excluded.best, names = excluded.names; end if;
  update skey.rooms set phase = 'over', phase_ends_at = null, last = jsonb_build_object('w', rm.word, 'at', rm.at, 'clue', (select clue from skey.words where w = rm.word)),
    record = jsonb_build_object('old', old.best, 'names', old.names, 'new', rm.score > coalesce(old.best, 0)) where id = rid;
end $$;

create or replace function skey.tick(rid uuid) returns void language plpgsql as $$
declare rm skey.rooms; changed boolean := false; ids uuid[];
begin
  select * into rm from skey.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from skey.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform skey.pick_host(rid);
    if (select host_id from skey.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' then
    update skey.players set in_game = true where room_id = rid and not in_game and not has_left and not skipped;
    ids := skey.active(rid);
    if now() >= rm.phase_ends_at then perform skey.finish(rid); changed := true;
    elsif cardinality(ids) > 0 and ids <> rm.dealt then      -- somebody came, left or was skipped: nobody's letters leave with them
      perform skey.deal(rid); update skey.rooms set turn_at = greatest(now(), open_at) where id = rid; changed := true;
    end if;
    if (select phase from skey.rooms where id = rid) = 'play' and (select count(*) filter (where skip) * 2 > count(*) from skey.players where id = any (ids)) then
      update skey.rooms set last = jsonb_build_object('w', rm.word, 'skip', true) where id = rid;
      perform skey.next_word(rid, 2); changed := true;
    end if;
  end if;
  if changed then perform skey.bump(rid); end if;
end $$;

create or replace function skey.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm skey.rooms; me skey.players; on_ boolean; stuck boolean;
begin
  select * into rm from skey.rooms where id = rid;
  select * into me from skey.players where id = pid;
  on_ := rm.phase = 'play' and (rm.round_no > 1 or now() >= rm.open_at);      -- the first clue waits for GO
  stuck := on_ and clock_timestamp() > rm.turn_at + interval '5 seconds';
  return jsonb_build_object(
    'now', skey.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'secs', rm.secs, 'round_no', rm.round_no, 'score', rm.score,
      'clue', case when on_ then (select clue from skey.words where w = rm.word) end, 'len', case when on_ then length(rm.word) end, 'shown', case when on_ then substr(rm.word, 1, rm.at) end,
      'keys', case when on_ then me.keys end, 'frozen_at', skey.ms(me.frozen_at), 'my_skip', me.skip, 'open_at', skey.ms(rm.open_at), 'turn_at', skey.ms(rm.turn_at), 'phase_ends_at', skey.ms(rm.phase_ends_at),
      'stuck', case when stuck then case when position(substr(rm.word, rm.at + 1, 1) in me.keys) > 0 then 'you' else 'other' end end,
      'last', rm.last, 'record', case when rm.phase = 'over' then rm.record end, 'best', (select best from skey.records where secs = rm.secs)),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'nickname', x.nickname, 'slot', x.slot, 'in_game', x.in_game, 'skip', x.skip, 'gone', x.has_left, 'skipped', x.skipped, 'connected', skey.connected(x.last_seen),
        'hits', case when rm.phase = 'over' then x.hits end, 'wrong', case when rm.phase = 'over' then x.wrong end, 'held_ms', case when rm.phase = 'over' then x.held_ms end, 'worst', case when rm.phase = 'over' then x.worst end) order by x.joined_at, x.id), '[]'::jsonb)
      from skey.players x where x.room_id = rid and (not x.has_left or (x.in_game and x.hits > 0 and rm.phase = 'over'))));
end $$;

create or replace function public.skey_current_lobby() returns jsonb
language sql stable security definer set search_path = skey, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from skey.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from skey.players where room_id = r.id and not has_left))
  from skey.rooms r
  where exists (select 1 from skey.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.skey_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = skey, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.skey_pings where room_id in (select id from skey.rooms where updated_at < now() - interval '12 hours');
  delete from skey.rooms where updated_at < now() - interval '12 hours';
  insert into skey.rooms (code) values (skey.gen_code()) returning id into rid;
  insert into skey.players (room_id, token, nickname, slot) values (rid, p_token, skey.clean_nick(rid, p_nickname), 0) returning id into pid;
  update skey.rooms set host_id = pid where id = rid;
  perform skey.bump(rid);
  return skey.state(rid, pid);
end $$;

create or replace function public.skey_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = skey, public, pg_temp as $$
declare rm skey.rooms; pid uuid; s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from skey.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from skey.players where room_id = rm.id and token = p_token;
  if pid is not null then update skey.players set has_left = false, skipped = false, last_seen = now() where id = pid;
  else
    if (select count(*) from skey.players where room_id = rm.id and not has_left) >= 8 then raise exception 'That lobby is full (8 players).'; end if;
    select min(g) into s from generate_series(0, 15) g where g not in (select slot from skey.players where room_id = rm.id);
    insert into skey.players (room_id, token, nickname, slot) values (rm.id, p_token, skey.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform skey.bump(rm.id);
  perform skey.tick(rm.id);                                -- walking in mid-game: the tick deals them in right away
  return skey.state(rm.id, pid);
end $$;

create or replace function public.skey_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = skey, public, pg_temp as $$
declare a record;
begin
  a := skey.auth(p_code, p_token);
  perform skey.tick(a.rid);
  return skey.state(a.rid, a.pid);
end $$;

create or replace function public.skey_set_options(p_code text, p_token uuid, p_secs int) returns jsonb
language plpgsql security definer set search_path = skey, public, pg_temp as $$
declare a record; rm skey.rooms;
begin
  a := skey.auth(p_code, p_token);
  select * into rm from skey.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  if p_secs in (120, 180, 300) then update skey.rooms set secs = p_secs where id = a.rid; perform skey.bump(a.rid); end if;
  return skey.state(a.rid, a.pid);
end $$;

create or replace function public.skey_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = skey, public, pg_temp as $$
declare a record; rm skey.rooms;
begin
  a := skey.auth(p_code, p_token);
  select * into rm from skey.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return skey.state(a.rid, a.pid); end if;
  update skey.players set in_game = (not has_left and not skipped and skey.around(last_seen)), hits = 0, wrong = 0, held_ms = 0, worst = null where room_id = a.rid;
  update skey.rooms set phase = 'play', round_no = 0, score = 0, last = null, record = null, phase_ends_at = now() + make_interval(secs => secs) where id = a.rid;
  perform skey.next_word(a.rid, 3.5);
  perform skey.bump(a.rid);
  return skey.state(a.rid, a.pid);
end $$;

-- p_word and p_at say what the phone was looking at. If the team moved on while the tap was in the air, a letter that no longer fits is just ignored.
create or replace function public.skey_press(p_code text, p_token uuid, p_word int, p_at int, p_key text) returns jsonb
language plpgsql security definer set search_path = skey, public, pg_temp as $$
declare a record; rm skey.rooms; me skey.players; ms int;
begin
  a := skey.auth(p_code, p_token);
  perform skey.tick(a.rid);
  select * into rm from skey.rooms where id = a.rid for update;
  select * into me from skey.players where id = a.pid;
  if rm.phase <> 'play' or rm.round_no <> p_word or clock_timestamp() < rm.open_at or clock_timestamp() < me.frozen_at or p_key !~ '^[A-Z]$' or position(p_key in me.keys) = 0 then return skey.state(a.rid, a.pid); end if;
  if substr(rm.word, rm.at + 1, 1) = p_key then
    ms := case when rm.at > 0 then greatest(0, (extract(epoch from (clock_timestamp() - rm.turn_at)) * 1000)::int) else 0 end;      -- the first letter is everybody working it out, so nobody gets blamed
    update skey.players set hits = hits + 1, held_ms = held_ms + ms, worst = case when ms > coalesce((worst ->> 'ms')::int, 0) then jsonb_build_object('c', p_key, 'ms', ms) else worst end where id = a.pid;
    update skey.rooms set at = at + 1, turn_at = clock_timestamp() where id = a.rid;
    if rm.at + 1 = length(rm.word) then
      update skey.rooms set score = score + 1, last = jsonb_build_object('w', rm.word) where id = a.rid;
      perform skey.next_word(a.rid, 1.6);
    end if;
  elsif p_at = rm.at then
    update skey.players set wrong = wrong + 1, frozen_at = clock_timestamp() + interval '2 seconds' where id = a.pid;
  else return skey.state(a.rid, a.pid);
  end if;
  perform skey.bump(a.rid);
  return skey.state(a.rid, a.pid);
end $$;

-- a new word once more than half of you ask
create or replace function public.skey_skip(p_code text, p_token uuid, p_word int) returns jsonb
language plpgsql security definer set search_path = skey, public, pg_temp as $$
declare a record; rm skey.rooms;
begin
  a := skey.auth(p_code, p_token);
  select * into rm from skey.rooms where id = a.rid for update;
  if rm.phase = 'play' and rm.round_no = p_word and now() >= rm.open_at then
    update skey.players set skip = not skip where id = a.pid and in_game;
    perform skey.bump(a.rid);
    perform skey.tick(a.rid);
  end if;
  return skey.state(a.rid, a.pid);
end $$;

create or replace function public.skey_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = skey, public, pg_temp as $$
declare a record; rm skey.rooms;
begin
  a := skey.auth(p_code, p_token);
  select * into rm from skey.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase = 'over' then
    update skey.players set in_game = false, keys = '', skip = false where room_id = a.rid;
    update skey.rooms set phase = 'lobby', round_no = 0, word = null, at = 0, score = 0, last = null, record = null, phase_ends_at = null, open_at = null, turn_at = null, dealt = '{}' where id = a.rid;
    perform skey.bump(a.rid);
  end if;
  return skey.state(a.rid, a.pid);
end $$;

create or replace function public.skey_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = skey, public, pg_temp as $$
declare a record; rm skey.rooms;
begin
  a := skey.auth(p_code, p_token);
  select * into rm from skey.rooms where id = a.rid for update;
  update skey.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform skey.pick_host(a.rid); end if;
  perform skey.bump(a.rid);
  perform skey.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- joining in with the rest of Game Night
-- Chat and emotes, the host's Skip button, keeping the real host, and the Trophy Room. Each part only if it's there.
do $go$
declare f record; d text;
begin
  for f in select p.oid, n.nspname || '.' || p.proname nm from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where (n.nspname = 'public' and p.proname = 'gnaway_skip') or (n.nspname = 'gnsay' and p.proname = 'me') loop
    d := pg_get_functiondef(f.oid);
    if position('''skey''' in d) = 0 then execute regexp_replace(d, '(''tale''(,''[a-z]+'')*)\]', '\1,''skey'']'); end if;
  end loop;
  if to_regprocedure('gnhost.remember()') is not null then
    alter table skey.rooms add column if not exists main_host uuid;
    drop trigger if exists gn_remember_host on skey.rooms;
    create trigger gn_remember_host before insert or update of host_id on skey.rooms for each row execute function gnhost.remember();
    drop trigger if exists gn_give_host_back on skey.players;
    create trigger gn_give_host_back after update of last_seen on skey.players for each row when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
end $go$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema skey from anon, authenticated;
    grant select on public.skey_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'skey\_%' loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

-- The words, each with its clue
insert into skey.words (w, clue)
select regexp_replace(split_part(l, ':', 1), '[^A-Z]', '', 'g'), btrim(substr(l, position(':' in l) + 1), E' \r') from unnest(string_to_array('FLOWERS:Something you''d see at a funeral
CASKET:Your last bed
DIVORCE:Half your stuff is gone
WEDDING:Expensive party where somebody''s uncle gets drunk
BOUQUET:The bride throws it
MISTLETOE:Stand under it and you have to kiss
HANGOVER:The price of last night
HICCUPS:Hold your breath and maybe they''ll stop
SNEEZE:It gets you a "bless you"
BURRITO:Food wrapped like a sleeping bag
SPAGHETTI:Don''t wear white when you eat it
MEATBALL:It rolls off your plate
PANCAKES:Breakfast in a stack
WAFFLE:Breakfast with little squares
BACON:The smell that gets everybody out of bed
TOASTER:Never use a fork to get something out of it
MICROWAVE:It beeps when dinner''s ready
BLENDER:Loudest thing in the kitchen
FREEZER:Where the ice cream lives
LEFTOVERS:Dinner, but again
DIARRHEA:The worst thing to get on a road trip
PLUNGER:You need it fast when the toilet backs up
TOILET:The seat you leave up
SHAMPOO:Lather, rinse, repeat
TOOTHBRUSH:Don''t share this one
DENTIST:Asks you questions with their hands in your mouth
CAVITY:Too much candy gets you one
BRACES:Teenage mouth metal
DENTURES:Teeth that sleep in a glass
MUSTACHE:Hair on your lip
EYEBROW:Raise one if you don''t believe it
ARMPIT:Where deodorant goes
ELBOW:Try to lick it. You can''t
KNUCKLES:People crack these
WRINKLES:Raisins and grandparents have them
TATTOO:A drawing you can''t erase
SUNBURN:You fell asleep at the beach
LIFEGUARD:Tells you to stop running by the pool
SEAGULL:Bird that steals your fries
JELLYFISH:It stings and has no brain
SHARK:The reason people won''t go past their knees
OCTOPUS:Eight arms and three hearts
LOBSTER:Dinner that wears a bib. Well, you do
PENGUIN:Bird in a tuxedo
OSTRICH:Biggest bird there is, and it can''t fly
FLAMINGO:Pink bird on one leg
PARROT:Pet that repeats your bad words
ROOSTER:The original alarm clock
CHICKEN:Why did it cross the road?
GIRAFFE:The worst animal to get a sore throat
ELEPHANT:It never forgets
KANGAROO:Its baby comes with a pocket
SQUIRREL:It buries nuts and forgets where
RACCOON:Trash bandit
SKUNK:Don''t scare it. You''ll smell for a week
HEDGEHOG:Tiny ball of needles
PORCUPINE:Bad animal to hug
HAMSTER:Runs all night in a wheel and gets nowhere
GOLDFISH:Prize at the fair that dies by Tuesday
SPIDER:Eight legs, and it''s on the ceiling
MOSQUITO:Little vampire at the campfire
BUTTERFLY:Used to be a caterpillar
SCORPION:Desert bug with a stinger on its tail
TURTLE:It carries its house around
CROCODILE:Looks like a log until it isn''t
VAMPIRE:Can''t stand garlic
ZOMBIE:Slow, hungry and dead
WEREWOLF:Full moon problem
SKELETON:You have one inside you right now
PUMPKIN:Carve a face in it
COSTUME:What you wear on October 31st
CANDLES:Blow them out and make a wish
BALLOON:It ends with a pop
PINATA:Hit it with a stick until candy falls out
CONFETTI:You''ll be finding it on the floor for months
FIREWORKS:Dogs hate them in July
SNOWMAN:He has a carrot for a nose
ICICLE:Sharp thing hanging off your roof in winter
BLIZZARD:Buy all the bread and milk
SHOVEL:You need it when the driveway''s covered
MITTENS:Gloves without fingers
SWEATER:Grandma knits you one
SANTA:Breaks into your house and leaves gifts
REINDEER:They pull the sleigh
ELF:Tiny toy maker
CHIMNEY:Santa''s front door
STOCKING:Giant sock full of presents
THANKSGIVING:Unbutton your pants day
TURKEY:The bird everybody''s thankful for
GRAVY:Pour it on the mashed potatoes
STUFFING:It gets cooked inside the bird
CASSEROLE:Everything in one dish, topped with cheese
AVOCADO:Ripe for about ten minutes
BANANA:Slip on the peel
PINEAPPLE:Fight starter on pizza
WATERMELON:Spit out the seeds
COCONUT:Fruit that could kill you if it falls
ONION:The vegetable that makes you cry
GARLIC:Great on bread, bad for a first date
BROCCOLI:Tiny trees on your plate
PICKLE:Used to be a cucumber
KETCHUP:Smack the bottle to get it out
MUSTARD:Yellow stuff on a hot dog
POPCORN:The movies charge you nine dollars for it
PRETZEL:Twisted salty snack
DOUGHNUT:Snack with a hole in it
CUPCAKE:Dessert for one, with frosting
COOKIE:Dunk it in milk
MILKSHAKE:Ice cream through a straw
LEMONADE:Kids sell it at the end of the driveway
COFFEE:Don''t talk to me until I''ve had it
WHISKEY:Grandpa''s medicine
TEQUILA:Lick the salt and bite the lime
CHAMPAGNE:Pop the cork at midnight
BARTENDER:Cuts you off
BOUNCER:Big guy who checks your ID
KARAOKE:Bad singing with an audience
CASINO:The house always wins
BLACKJACK:Try to get to 21
POKER:Game where your face matters
LOTTERY:Your odds are terrible and you play anyway
JACKPOT:Three sevens
PARACHUTE:Really hope this one opens
AIRPLANE:Crying babies and tiny pretzels
LUGGAGE:Yours is always last on the belt
PASSPORT:It has your worst photo in it
TURBULENCE:Bumpy part of the flight
HELICOPTER:It chops the air
SUBMARINE:Boat that sinks on purpose
SAILBOAT:No wind, no going anywhere
LIGHTHOUSE:Tells ships "you''re too close"
PIRATE:Eye patch, parrot, bad attitude
TREASURE:X marks the spot
ANCHOR:Drop it to stay put
MERMAID:Half lady, half fish
VOLCANO:Mountain with a temper
EARTHQUAKE:The floor is moving
TORNADO:Get in the basement
LIGHTNING:Count the seconds until the boom
UMBRELLA:Forget it and it''ll rain
PUDDLE:Kids jump in it
RAINBOW:There''s supposed to be gold at the end
SUNSET:Everybody takes the same picture of it
CAMPFIRE:Scary stories get told around it
MARSHMALLOW:Put it on a stick and set it on fire
TENT:Hardest thing to put back in its bag
FLASHLIGHT:Hold it under your chin for scary stories
COMPASS:It always points north
BINOCULARS:For birds and nosy neighbors
TELESCOPE:See the moon up close
ASTRONAUT:Floats at work
ALIEN:Visitor from another planet
ROCKET:Three, two, one...
DINOSAUR:Big, dead and in a museum
FOSSIL:Really, really old bone
MUSEUM:Don''t touch anything
LIBRARY:Shhh
DICTIONARY:The book with all the words in it
HOMEWORK:The dog ate it
DETENTION:Where the bad kids go after school
CAFETERIA:Tater tots and mystery meat
BACKPACK:Holds your books and one old banana
CRAYON:Don''t eat it
SCISSORS:Don''t run with them
STAPLER:Bites paper
PRINTER:Never works when you need it
KEYBOARD:Your team is holding pieces of one
PASSWORD:You forgot it again
COMPUTER:Turn it off and back on again
HEADPHONES:They say "leave me alone"
BATTERY:Two percent left
CHARGER:You always leave it at the hotel
TELEVISION:Everybody fights over the remote
MEETING:It could have been an email
PAYCHECK:Gone by Friday
RETIREMENT:No more alarm clock
VACATION:You need another one when you get back
TRAFFIC:Everybody''s honking and nobody''s moving
SPEEDING:What the cop pulled you over for
HANDCUFFS:Jewelry you get from a cop
PRISON:Bars, stripes and bad food
BURGLAR:Wears a mask and works nights
DETECTIVE:Finds out who did it
LAWYER:Charges you to say hello
JUDGE:Order in the court
FIREFIGHTER:Gets cats out of trees
PLUMBER:Shows a little too much when he bends over
MECHANIC:Finds three more things wrong with your car
BARBER:Just a little off the top
WAITRESS:Asks how everything is while your mouth is full
BABYSITTER:Gets paid to eat your snacks
GRANDMA:Thinks you look too skinny
COUSIN:You see them twice a year
TWINS:Two for one baby deal
TODDLER:Tiny drunk person
DIAPER:Hold your nose and change it
PACIFIER:Plug for a crying baby
STROLLER:Baby''s first ride
LULLABY:Song that''s supposed to put you to sleep
NIGHTMARE:You wake up sweating
SNORING:Elbow them and roll them over
PILLOW:Flip it to the cold side
MATTRESS:People hide money under it
PAJAMAS:Best outfit you own
SLIPPERS:Shoes for the couch
UNDERWEAR:Change it every day, please
SUSPENDERS:Pants holders
BIKINI:Two tiny pieces for the beach
FLIPFLOPS:Loud summer shoes
SUNGLASSES:Hide your eyes with them
NECKLACE:It always ends up in a knot
DIAMOND:A very expensive rock
PERFUME:Your aunt wears too much of it
LIPSTICK:Evidence on a collar
MIRROR:Break it and get seven years of bad luck
HORSESHOE:Lucky thing over the door
CLOVER:Find one with four leaves
LADDER:Don''t walk under it
WIZARD:Pointy hat and a long beard
UNICORN:Horse with a horn
DRAGON:It breathes fire
CASTLE:Has a moat and a bad heating bill
KNIGHT:He''s in shining armor
PRINCESS:She kisses frogs
MAGICIAN:Pulls a rabbit out of a hat
CLOWN:Some kids cry when they see him
CIRCUS:Run away and join it
TRAPEZE:Swing and hope somebody catches you
JUGGLER:Keeps a lot of balls in the air
CAROUSEL:Slow ride with painted horses
TRAMPOLINE:Backyard broken arm machine
SKATEBOARD:Teenagers ruin their knees on it
BICYCLE:You never forget how to ride one
TREADMILL:Running without going anywhere
DUMBBELL:Heavy thing at the gym
WRESTLING:Sweaty hugging with a referee
BASEBALL:Three hours and a seventh inning stretch
FOOTBALL:Sunday, wings and yelling
TOUCHDOWN:Six points and a dance
QUARTERBACK:He throws it and gets all the credit
REFEREE:Everybody''s blind to him. He''s blind to everybody
TROPHY:Everybody gets one now
BOWLING:Sport with rented shoes
GOLF:A good walk, ruined
CHEERLEADER:Pyramids and pom poms
MARATHON:26 miles on purpose
HOCKEY:A fight with some skating in it
GUITAR:Somebody always brings one to the party
DRUMMER:The neighbors hate him
TRUMPET:Loud brass thing you blow into
ACCORDION:Polka squeezebox
BAGPIPES:Sounds like a cat, played by a man in a skirt
PIANO:88 keys
OPERA:It''s not over until she sings
BALLERINA:Always on her toes
HAIRSPRAY:The eighties ran on it
MULLET:Business in the front, party in the back
SIDEBURNS:Hair that hangs out by your ears
GARBAGE:Somebody has to take it out
VACUUM:The dog''s worst enemy
LAUNDRY:The pile on the chair
DISHWASHER:Everybody loads it wrong except you
LAWNMOWER:It wakes you up on Saturday morning
HAMMER:Watch your thumb
SCREWDRIVER:A tool and a drink
CHAINSAW:Horror movie yard tool
MAILBOX:Full of bills and coupons
DOORBELL:It makes the dog go crazy
BASEMENT:Don''t go down there in a scary movie
ELEVATOR:Quiet, awkward ride
STAIRS:Your excuse not to live on the third floor
WINDOW:Birds fly into it
CACTUS:Plant you can''t kill but can regret touching
MUSHROOM:It grows in the dark on a pizza
SCARECROW:He stands in a field and does nothing
TRACTOR:You''re always stuck behind one on a back road
COWBOY:Hat, boots and a horse
NINJA:You never hear him coming
VIKING:Horned helmet and a big boat
MUMMY:Wrapped in toilet paper, basically
PYRAMID:Pointy tomb in the desert
SANDWICH:Cut it in triangles
CHEESEBURGER:One of these and a large fry
QUICKSAND:Cartoons made you think this would be a bigger problem
HYPNOTIZE:You are getting sleepy
SARCASM:Oh, sure, that''s a great idea
GOSSIP:You didn''t hear it from me
SELFIE:Arm out and duck lips', E'\n')) l
on conflict (w) do update set clue = excluded.clue;

notify pgrst, 'reload schema';
