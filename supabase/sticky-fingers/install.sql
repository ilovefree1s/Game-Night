-- Sticky Fingers: letters flip over in the middle, the first one to spell a word takes it, and anybody can steal it. 2 to 8 players (1 is practice).
-- The phone knows which words are real (games/sticky-fingers/words.txt). This decides who got there first and whose letters they were.
-- Run the whole file in the Supabase SQL editor.

drop schema if exists stick cascade;
create schema stick;

create table stick.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',
  letters       int not null default 60,
  pace          int not null default 5,        -- seconds between letters
  game_no       int not null default 0,
  deck          text not null default '',      -- still face down
  pool          text not null default '',      -- face up in the middle, oldest first
  feed          jsonb not null default '[]',   -- the last few grabs, newest last
  feed_n        int not null default 0,
  starts_at     timestamptz,
  next_at       timestamptz,                   -- when the next letter flips
  ends_at       timestamptz,                   -- set once the last letter is out
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table stick.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references stick.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  score     int not null default 0,
  steals    int not null default 0,
  has_left  boolean not null default false,
  skipped   boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on stick.players (room_id);

create table stick.words (
  id      bigint generated always as identity primary key,
  room_id uuid not null references stick.rooms(id) on delete cascade,
  owner   uuid not null references stick.players(id) on delete cascade,
  w       text not null
);
create index on stick.words (room_id);

drop table if exists public.stick_pings;
create table public.stick_pings (room_id uuid primary key, version bigint not null);
alter table public.stick_pings enable row level security;
create policy "anyone can read pings" on public.stick_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.stick_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create or replace function stick.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function stick.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function stick.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function stick.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update stick.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.stick_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function stick.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from stick.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function stick.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from stick.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function stick.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from stick.players where room_id = rid and not has_left and stick.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update stick.rooms set host_id = nh where id = rid; end if;
end $$;

create or replace function stick.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from stick.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from stick.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones deadlock with the scoring)
  if exists (select 1 from stick.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from stick.rooms where id = rid for update skip locked;
  if found then update stick.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;

-- Takes the letters of b out of a, one for one. Null if a doesn't have them all.
create or replace function stick.less(a text, b text) returns text language plpgsql immutable as $$
declare c text; k int;
begin
  foreach c in array regexp_split_to_array(b, '') loop
    if c = '' then continue; end if;
    k := position(c in a); if k = 0 then return null; end if;
    a := overlay(a placing '' from k for 1);
  end loop;
  return a;
end $$;

-- A fair pile: no Q, and every five letters in a row off the top hold two vowels.
create or replace function stick.pile(n int) returns text language sql volatile as $$
  with v as (select c, row_number() over (order by random()) - 1 i from regexp_split_to_table('EEEEEEEEEEEEAAAAAAAAAIIIIIIIOOOOOOOOUUUU', '') c),
       k as (select c, row_number() over (order by random()) - 1 i from regexp_split_to_table('NNNNNNRRRRRRTTTTTTLLLLSSSSDDDDGGGBBCCMMPPFFHHVWWYYKJXZ', '') c)
  select left(string_agg(c, '' order by five, random()), n) from (select c, i / 2 five from v union all select c, i / 3 from k) z where five < 16
$$;

create or replace function stick.finish(rid uuid) returns void language plpgsql as $$
begin
  update stick.players p set score = coalesce((select sum(length(w)) from stick.words where owner = p.id), 0) where p.room_id = rid;
  update stick.rooms set phase = 'over', next_at = null, ends_at = null where id = rid;
end $$;

create or replace function stick.tick(rid uuid) returns void language plpgsql as $$
declare rm stick.rooms; changed boolean := false;
begin
  select * into rm from stick.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from stick.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform stick.pick_host(rid);
    if (select host_id from stick.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' then
    if rm.deck <> '' and now() >= rm.next_at then              -- flip one. The middle holds 14; after that the oldest falls off the table
      update stick.rooms set pool = right(pool || left(deck, 1), 14), deck = substr(deck, 2), next_at = now() + make_interval(secs => pace),
        ends_at = case when length(deck) = 1 then now() + interval '30 seconds' end where id = rid;
      changed := true;
    elsif rm.deck = '' and now() >= rm.ends_at then perform stick.finish(rid); changed := true;
    end if;
  end if;
  if changed then perform stick.bump(rid); end if;
end $$;

create or replace function stick.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm stick.rooms; up boolean;
begin
  select * into rm from stick.rooms where id = rid;
  up := rm.phase = 'over' or (rm.phase = 'play' and now() >= rm.starts_at);
  return jsonb_build_object(
    'now', stick.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'letters', rm.letters, 'pace', rm.pace, 'game_no', rm.game_no, 'starts_at', stick.ms(rm.starts_at), 'next_at', stick.ms(rm.next_at), 'ends_at', stick.ms(rm.ends_at),
      'pool', case when up then rm.pool end, 'left', length(rm.deck), 'feed', rm.feed),
    'words', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'o', owner, 'w', w) order by id), '[]'::jsonb) from stick.words where room_id = rid and rm.phase <> 'lobby'),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'nickname', x.nickname, 'slot', x.slot, 'in_game', x.in_game, 'score', x.score, 'steals', x.steals,
        'gone', x.has_left, 'skipped', x.skipped, 'connected', stick.connected(x.last_seen)) order by x.joined_at, x.id), '[]'::jsonb)
      from stick.players x where x.room_id = rid and (not x.has_left or (x.in_game and rm.phase <> 'lobby' and exists (select 1 from stick.words where owner = x.id)))));
end $$;

create or replace function public.stick_current_lobby() returns jsonb
language sql stable security definer set search_path = stick, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from stick.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from stick.players where room_id = r.id and not has_left))
  from stick.rooms r
  where exists (select 1 from stick.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.stick_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = stick, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.stick_pings where room_id in (select id from stick.rooms where updated_at < now() - interval '12 hours');
  delete from stick.rooms where updated_at < now() - interval '12 hours';
  insert into stick.rooms (code) values (stick.gen_code()) returning id into rid;
  insert into stick.players (room_id, token, nickname, slot) values (rid, p_token, stick.clean_nick(rid, p_nickname), 0) returning id into pid;
  update stick.rooms set host_id = pid where id = rid;
  perform stick.bump(rid);
  return stick.state(rid, pid);
end $$;

create or replace function public.stick_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = stick, public, pg_temp as $$
declare rm stick.rooms; pid uuid; s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from stick.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from stick.players where room_id = rm.id and token = p_token;
  if pid is not null then update stick.players set has_left = false, skipped = false, last_seen = now() where id = pid;
  else
    if (select count(*) from stick.players where room_id = rm.id and not has_left) >= 8 then raise exception 'That lobby is full (8 players).'; end if;
    select min(g) into s from generate_series(0, 7) g where g not in (select slot from stick.players where room_id = rm.id and (not has_left or in_game));
    -- walking in mid-round: start grabbing right away
    insert into stick.players (room_id, token, nickname, slot, in_game) values (rm.id, p_token, stick.clean_nick(rm.id, p_nickname), coalesce(s, 0), rm.phase = 'play') returning id into pid;
  end if;
  perform stick.bump(rm.id);
  return stick.state(rm.id, pid);
end $$;

create or replace function public.stick_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = stick, public, pg_temp as $$
declare a record;
begin
  a := stick.auth(p_code, p_token);
  perform stick.tick(a.rid);
  return stick.state(a.rid, a.pid);
end $$;

create or replace function public.stick_set_options(p_code text, p_token uuid, p_letters int default null, p_pace int default null) returns jsonb
language plpgsql security definer set search_path = stick, public, pg_temp as $$
declare a record; rm stick.rooms;
begin
  a := stick.auth(p_code, p_token);
  select * into rm from stick.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update stick.rooms set letters = case when p_letters in (40, 60, 80) then p_letters else letters end, pace = case when p_pace in (3, 5, 8) then p_pace else pace end where id = a.rid;
  perform stick.bump(a.rid);
  return stick.state(a.rid, a.pid);
end $$;

create or replace function public.stick_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = stick, public, pg_temp as $$
declare a record; rm stick.rooms;
begin
  a := stick.auth(p_code, p_token);
  select * into rm from stick.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return stick.state(a.rid, a.pid); end if;
  delete from stick.words where room_id = a.rid;
  update stick.players set in_game = (not has_left and not skipped and stick.around(last_seen)), score = 0, steals = 0 where room_id = a.rid;
  update stick.rooms set phase = 'play', game_no = game_no + 1, feed = '[]', deck = stick.pile(letters), starts_at = now() + interval '3 seconds', next_at = now() + make_interval(secs => 3 + pace), ends_at = null where id = a.rid;
  update stick.rooms set pool = left(deck, 5), deck = substr(deck, 6) where id = a.rid;
  perform stick.bump(a.rid);
  return stick.state(a.rid, a.pid);
end $$;

-- Somebody spelled something. First look for a word of someone else's it can be made from (the longest one), then just the middle,
-- then one of their own. All of the old word has to be used, plus at least one letter from the middle, and tacking on S, D, ED, ES or ING doesn't count.
create or replace function public.stick_grab(p_code text, p_token uuid, p_word text) returns jsonb
language plpgsql security definer set search_path = stick, public, pg_temp as $$
declare a record; rm stick.rooms; me stick.players; t text := upper(coalesce(p_word, '')); x record; rest text; np text; kind text; old stick.words; cheap boolean := false; added text; tries int[] := array[1, 2, 3]; k int;
begin
  a := stick.auth(p_code, p_token);
  select * into rm from stick.rooms where id = a.rid for update;
  select * into me from stick.players where id = a.pid;
  if rm.phase <> 'play' or now() < rm.starts_at or not me.in_game or t !~ '^[A-Z]{3,14}$' then return stick.state(a.rid, a.pid) || '{"judge":"no"}'; end if;
  foreach k in array tries loop
    if k = 2 then
      np := stick.less(rm.pool, t); if np is not null then kind := 'new'; added := t; end if;
    else
      for x in select * from stick.words where room_id = a.rid and (owner = a.pid) = (k = 3) and length(w) < length(t) order by length(w) desc, id loop
        rest := stick.less(t, x.w); if rest is null then continue; end if;
        np := stick.less(rm.pool, rest); if np is null then continue; end if;
        if t in (x.w || 'S', x.w || 'D', x.w || 'ED', x.w || 'ES', x.w || 'ING') then cheap := true; np := null; continue; end if;
        kind := case k when 1 then 'steal' else 'own' end; added := rest; old := x; exit;
      end loop;
    end if;
    exit when kind is not null;
  end loop;
  if kind is null then return stick.state(a.rid, a.pid) || jsonb_build_object('judge', case when cheap then 'cheap' else 'gone' end); end if;
  if old.id is not null then delete from stick.words where id = old.id; end if;
  insert into stick.words (room_id, owner, w) values (a.rid, a.pid, t);
  if kind = 'steal' then update stick.players set steals = steals + 1 where id = a.pid; end if;
  update stick.rooms set pool = np, feed_n = feed_n + 1,
    feed = (select coalesce(jsonb_agg(e order by n), '[]'::jsonb) from (select e, n from jsonb_array_elements(rm.feed) with ordinality q(e, n) order by n desc limit 5) z)
      || jsonb_build_array(jsonb_build_object('n', rm.feed_n + 1, 'by', a.pid, 'kind', kind, 'w', t, 'old', old.w, 'from', old.owner, 'add', added)),
    ends_at = case when ends_at is not null then greatest(ends_at, now() + interval '12 seconds') end where id = a.rid;
  perform stick.bump(a.rid);
  return stick.state(a.rid, a.pid) || jsonb_build_object('judge', kind);
end $$;

create or replace function public.stick_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = stick, public, pg_temp as $$
declare a record; rm stick.rooms;
begin
  a := stick.auth(p_code, p_token);
  select * into rm from stick.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update stick.players set in_game = false, score = 0, steals = 0 where room_id = a.rid;
    update stick.rooms set phase = 'lobby', deck = '', pool = '', feed = '[]', next_at = null, ends_at = null where id = a.rid;
    delete from stick.words where room_id = a.rid;
    perform stick.bump(a.rid);
  end if;
  return stick.state(a.rid, a.pid);
end $$;

create or replace function public.stick_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = stick, public, pg_temp as $$
declare a record; rm stick.rooms;
begin
  a := stick.auth(p_code, p_token);
  select * into rm from stick.rooms where id = a.rid for update;
  update stick.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform stick.pick_host(a.rid); end if;
  perform stick.bump(a.rid);
  perform stick.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- joining in with the rest of Game Night
-- Chat and emotes, the host's Skip button, keeping the real host, and the Trophy Room. Each part only if it's there.
do $go$
declare f record; d text;
begin
  for f in select p.oid, n.nspname || '.' || p.proname nm from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where (n.nspname = 'public' and p.proname = 'gnaway_skip') or (n.nspname = 'gnsay' and p.proname = 'me') loop
    d := pg_get_functiondef(f.oid);
    if position('''stick''' in d) = 0 then execute regexp_replace(d, '(''tale''(,''[a-z]+'')*)\]', '\1,''stick'']'); end if;
  end loop;
  if to_regprocedure('gnhost.remember()') is not null then
    alter table stick.rooms add column if not exists main_host uuid;
    drop trigger if exists gn_remember_host on stick.rooms;
    create trigger gn_remember_host before insert or update of host_id on stick.rooms for each row execute function gnhost.remember();
    drop trigger if exists gn_give_host_back on stick.players;
    create trigger gn_give_host_back after update of last_seen on stick.players for each row when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
  if to_regprocedure('gnstat.ended()') is not null then
    drop trigger if exists gn_ended on stick.rooms;
    create constraint trigger gn_ended after update of phase on stick.rooms deferrable initially deferred for each row
      when (old.phase is distinct from new.phase and new.phase = 'over') execute function gnstat.ended();
  end if;
end $go$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema stick from anon, authenticated;
    grant select on public.stick_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'stick\_%' loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

notify pgrst, 'reload schema';
