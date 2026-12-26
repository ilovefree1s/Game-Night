-- Fake It: an imposter word game for 3 to 12 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Everyone is sent the secret word except the imposter(s), whose phones are never told what it is.
-- One at a time, each player says a one-word clue out loud and hits Pass. After everyone has gone once, everyone votes.
-- Points: 2 for each imposter you name. Each imposter gets 1 for every regular player who didn't name them.

drop schema if exists fakeit cascade;
create schema fakeit;

create table fakeit.words (
  id       int primary key,
  category text not null,
  word     text not null
);

create table fakeit.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',   -- lobby | play | vote | result
  round_no      int not null default 0,
  show_category boolean not null default true,   -- does the imposter get told the category?
  imposters     int not null default 1,          -- 1 or 2, picked by the host (2 needs 5 players)
  turn_order    uuid[] not null default '{}',    -- who gives a clue, in order
  turn_no       int not null default 0,          -- whose turn it is in that list
  word_id       int,
  used_words    int[] not null default '{}',
  phase_ends_at timestamptz,
  result        jsonb,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table fakeit.players (
  id          uuid primary key default gen_random_uuid(),
  room_id     uuid not null references fakeit.rooms(id) on delete cascade,
  token       uuid not null,
  nickname    text not null,
  slot        int not null,
  in_game     boolean not null default false,
  is_imposter boolean not null default false,
  voted       boolean not null default false,
  vote_for    uuid[] not null default '{}',
  score       int not null default 0,
  gain        int not null default 0,            -- points from the last vote
  has_left    boolean not null default false,
  last_seen   timestamptz not null default now(),
  joined_at   timestamptz not null default now(),
  unique (room_id, token)
);
create index on fakeit.players (room_id);

drop table if exists public.fakeit_pings;
create table public.fakeit_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.fakeit_pings enable row level security;
create policy "anyone can read pings" on public.fakeit_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.fakeit_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function fakeit.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function fakeit.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function fakeit.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update fakeit.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.fakeit_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function fakeit.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from fakeit.rooms where code = c);
  end loop;
  return c;
end $$;

create function fakeit.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from fakeit.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function fakeit.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from fakeit.players
   where room_id = rid and not has_left and fakeit.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update fakeit.rooms set host_id = nh where id = rid; end if;
end $$;

-- 6 players or fewer: one imposter. 7 to 12: two.
-- ---------------------------------------------------------------- game flow

-- The one and only vote. Each player names as many suspects as there are imposters.
-- The most-named players are accused; the crew wins only if that is exactly the imposters.
-- If the vote does not single out a clear set of suspects (a tie), the imposters get away.
-- Points don't depend on that: they go by who each person named.
create function fakeit.resolve_vote(rid uuid) returns void language plpgsql as $$
declare
  rm fakeit.rooms;
  k int;
  votes jsonb;
  tally jsonb;
  accused uuid[];
  kth int;
  nxt int;
  imps uuid[];
  w fakeit.words;
  tie boolean := false;
  caught boolean := false;
begin
  select * into rm from fakeit.rooms where id = rid;
  select * into w from fakeit.words where id = rm.word_id;
  select coalesce(array_agg(id), '{}') into imps from fakeit.players where room_id = rid and in_game and is_imposter;
  k := greatest(coalesce(array_length(imps, 1), 0), 1);

  select coalesce(jsonb_agg(jsonb_build_object('voter_id', id, 'targets', to_jsonb(vote_for)) order by joined_at), '[]'::jsonb)
    into votes from fakeit.players where room_id = rid and in_game and voted;

  create temp table if not exists fakeit_tally (pid uuid, n int) on commit drop;
  delete from fakeit_tally where pid is not null;
  insert into fakeit_tally
    select t, count(*) from fakeit.players p, unnest(p.vote_for) t
     where p.room_id = rid and p.in_game and p.voted group by t;
  select coalesce(jsonb_agg(jsonb_build_object('player_id', pid, 'votes', n) order by n desc), '[]'::jsonb) into tally from fakeit_tally;

  select n into kth from fakeit_tally order by n desc offset k - 1 limit 1;
  select n into nxt from fakeit_tally order by n desc offset k limit 1;
  if kth is null or kth = nxt then
    tie := true;                         -- nobody, or no clear cut between suspect k and k+1
  else
    select array_agg(pid) into accused from (select pid from fakeit_tally order by n desc limit k) x;
    caught := (accused @> imps and imps @> accused);
  end if;

  update fakeit.players p set gain = case
      when p.is_imposter then (select count(*) from fakeit.players c where c.room_id = rid and c.in_game and not c.is_imposter
                                 and not c.has_left and not (c.voted and p.id = any (c.vote_for)))
      when p.voted then 2 * (select count(*) from unnest(p.vote_for) t where t = any (imps))
      else 0 end
   where p.room_id = rid and p.in_game;
  update fakeit.players set score = score + gain where room_id = rid and in_game;

  update fakeit.rooms set phase = 'result', phase_ends_at = null,
    result = jsonb_build_object(
      'word', w.word, 'category', w.category, 'imposters', to_jsonb(imps),
      'accused', to_jsonb(coalesce(accused, '{}'::uuid[])), 'tie', tie, 'crew_wins', caught,
      'votes', votes, 'tally', tally)
  where id = rid;
end $$;

-- On to the next clue. Anyone who has left is passed over. After the last one, the vote opens by itself.
create function fakeit.next_turn(rid uuid) returns void language plpgsql as $$
declare rm fakeit.rooms;
begin
  select * into rm from fakeit.rooms where id = rid;
  loop
    rm.turn_no := rm.turn_no + 1;
    exit when rm.turn_no > coalesce(array_length(rm.turn_order, 1), 0)
      or exists (select 1 from fakeit.players where id = rm.turn_order[rm.turn_no] and not has_left);
  end loop;
  if rm.turn_no <= coalesce(array_length(rm.turn_order, 1), 0) then
    update fakeit.rooms set turn_no = rm.turn_no where id = rid;
  else
    update fakeit.players set voted = false, vote_for = '{}' where room_id = rid;
    update fakeit.rooms set turn_no = rm.turn_no, phase = 'vote', phase_ends_at = now() + interval '90 seconds' where id = rid;
  end if;
end $$;

create function fakeit.tick(rid uuid) returns void language plpgsql as $$
declare rm fakeit.rooms; changed boolean := false;
begin
  select * into rm from fakeit.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from fakeit.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform fakeit.pick_host(rid);
    if (select host_id from fakeit.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' and not exists (select 1 from fakeit.players where id = rm.turn_order[rm.turn_no] and not has_left) then
    perform fakeit.next_turn(rid);
    changed := true;
  end if;
  if rm.phase = 'vote' and (now() >= rm.phase_ends_at or not exists (
       select 1 from fakeit.players where room_id = rid and in_game and not has_left and not voted and fakeit.connected(last_seen))) then
    perform fakeit.resolve_vote(rid);
    changed := true;
  end if;
  if changed then perform fakeit.bump(rid); end if;
end $$;

-- What one player may see. The secret word is left out entirely for an imposter.
create function fakeit.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare
  rm fakeit.rooms;
  me fakeit.players;
  w fakeit.words;
  n int;
begin
  select * into rm from fakeit.rooms where id = rid;
  select * into me from fakeit.players where id = pid;
  select * into w from fakeit.words where id = rm.word_id;
  select count(*) into n from fakeit.players where room_id = rid and in_game and is_imposter;
  return jsonb_build_object(
    'now', fakeit.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'round_no', rm.round_no,
      'host_id', rm.host_id, 'show_category', rm.show_category, 'want', rm.imposters,
      'turn_order', case when rm.phase = 'play' then to_jsonb(rm.turn_order) end, 'turn_no', rm.turn_no,
      'imposters', case when rm.phase = 'lobby' then null else n end,
      'phase_ends_at', case when rm.phase_ends_at is null then null else fakeit.ms(rm.phase_ends_at) end,
      'result', case when rm.phase = 'result' then rm.result end),
    'my', jsonb_build_object(
      'in_game', me.in_game, 'is_imposter', me.is_imposter and me.in_game,
      'word', case when me.in_game and not me.is_imposter and rm.phase in ('play', 'vote') then w.word end,
      'category', case when me.in_game and rm.phase in ('play', 'vote') and (not me.is_imposter or rm.show_category) then w.category end,
      'voted', me.voted, 'vote_for', to_jsonb(me.vote_for)),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game,
        'connected', fakeit.connected(p.last_seen), 'left', p.has_left, 'voted', p.voted, 'score', p.score, 'gain', case when rm.phase = 'result' then p.gain end
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from fakeit.players p where p.room_id = rid and (not p.has_left or p.in_game)));
end $$;

create function fakeit.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from fakeit.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from fakeit.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from fakeit.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from fakeit.rooms where id = rid for update skip locked;
  if found then update fakeit.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.fakeit_current_lobby() returns jsonb
language sql stable security definer set search_path = fakeit, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from fakeit.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from fakeit.players where room_id = r.id and not has_left))
  from fakeit.rooms r
  where exists (select 1 from fakeit.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.fakeit_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fakeit, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.fakeit_pings where room_id in
    (select id from fakeit.rooms where updated_at < now() - interval '12 hours');
  delete from fakeit.rooms where updated_at < now() - interval '12 hours';
  insert into fakeit.rooms (code) values (fakeit.gen_code()) returning id into rid;
  insert into fakeit.players (room_id, token, nickname, slot)
    values (rid, p_token, fakeit.clean_nick(rid, p_nickname), 0) returning id into pid;
  update fakeit.rooms set host_id = pid where id = rid;
  perform fakeit.bump(rid);
  return fakeit.state(rid, pid);
end $$;

create or replace function public.fakeit_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fakeit, public, pg_temp as $$
declare
  rm fakeit.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from fakeit.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from fakeit.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update fakeit.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from fakeit.players where room_id = rm.id and not has_left;
    if n >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g
     where g not in (select slot from fakeit.players where room_id = rm.id and (not has_left or in_game));
    insert into fakeit.players (room_id, token, nickname, slot)
      values (rm.id, p_token, fakeit.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform fakeit.bump(rm.id);
  return fakeit.state(rm.id, pid);
end $$;

create or replace function public.fakeit_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fakeit, public, pg_temp as $$
declare a record;
begin
  a := fakeit.auth(p_code, p_token);
  perform fakeit.tick(a.rid);
  return fakeit.state(a.rid, a.pid);
end $$;

create or replace function public.fakeit_set_category_hint(p_code text, p_token uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = fakeit, public, pg_temp as $$
declare a record; rm fakeit.rooms;
begin
  a := fakeit.auth(p_code, p_token);
  select * into rm from fakeit.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase in ('play', 'vote') then raise exception 'Settings can only be changed between rounds.'; end if;
  update fakeit.rooms set show_category = coalesce(p_on, true) where id = a.rid;
  perform fakeit.bump(a.rid);
  return fakeit.state(a.rid, a.pid);
end $$;

create or replace function public.fakeit_set_imposters(p_code text, p_token uuid, p_count int) returns jsonb
language plpgsql security definer set search_path = fakeit, public, pg_temp as $$
declare a record; rm fakeit.rooms;
begin
  a := fakeit.auth(p_code, p_token);
  select * into rm from fakeit.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase in ('play', 'vote') then raise exception 'Settings can only be changed between rounds.'; end if;
  if p_count in (1, 2) then update fakeit.rooms set imposters = p_count where id = a.rid; end if;
  perform fakeit.bump(a.rid);
  return fakeit.state(a.rid, a.pid);
end $$;

-- Deals a new secret word and picks the imposter(s). Works from the lobby or straight after a result.
create or replace function public.fakeit_start_round(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fakeit, public, pg_temp as $$
declare
  a record;
  rm fakeit.rooms;
  n int;
  k int;
  wid int;
  ord uuid[];
  f int;
begin
  a := fakeit.auth(p_code, p_token);
  select * into rm from fakeit.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a round.'; end if;
  if rm.phase in ('play', 'vote') then return fakeit.state(a.rid, a.pid); end if;
  select count(*) into n from fakeit.players where room_id = a.rid and not has_left and fakeit.connected(last_seen);
  if n < 3 then raise exception 'You need at least 3 players to start.'; end if;
  n := least(n, 12);
  k := case when n >= 5 then rm.imposters else 1 end;                      -- two fakers need at least 5 players

  select id into wid from fakeit.words where id <> all (rm.used_words) order by random() limit 1;
  if wid is null then
    rm.used_words := '{}';
    select id into wid from fakeit.words order by random() limit 1;
  end if;
  if wid is null then raise exception 'No words are loaded. Run the words SQL.'; end if;

  update fakeit.players set in_game = false, is_imposter = false, voted = false, vote_for = '{}', gain = 0 where room_id = a.rid;
  update fakeit.players set in_game = true where id in (
    select id from fakeit.players
     where room_id = a.rid and not has_left and fakeit.connected(last_seen) order by joined_at, id limit 12);
  update fakeit.players set is_imposter = true where id in (
    select id from fakeit.players where room_id = a.rid and in_game order by random() limit k);

  -- around the group once, starting with someone at random
  select array_agg(id order by joined_at, id) into ord from fakeit.players where room_id = a.rid and in_game;
  f := 1 + floor(random() * array_length(ord, 1))::int;
  ord := ord[f:] || ord[:f - 1];

  update fakeit.rooms set phase = 'play', round_no = round_no + 1, word_id = wid, used_words = rm.used_words || wid,
    turn_order = ord, turn_no = 1, result = null, phase_ends_at = null
  where id = a.rid;
  perform fakeit.bump(a.rid);
  return fakeit.state(a.rid, a.pid);
end $$;

-- Clue given: pass it on. The host can also pass for someone who's stuck.
create or replace function public.fakeit_pass(p_code text, p_token uuid, p_round int, p_turn int) returns jsonb
language plpgsql security definer set search_path = fakeit, public, pg_temp as $$
declare a record; rm fakeit.rooms;
begin
  a := fakeit.auth(p_code, p_token);
  select * into rm from fakeit.rooms where id = a.rid for update;
  if rm.phase = 'play' and rm.round_no = p_round and rm.turn_no = p_turn then       -- anything else is a late or double tap
    if a.pid is distinct from rm.turn_order[rm.turn_no] and a.pid is distinct from rm.host_id then
      raise exception 'It''s not your turn yet.';
    end if;
    perform fakeit.next_turn(a.rid);
    perform fakeit.bump(a.rid);
  end if;
  return fakeit.state(a.rid, a.pid);
end $$;

-- p_targets: a JSON array of the player ids you accuse. You must name exactly as many as there are imposters.
create or replace function public.fakeit_vote(p_code text, p_token uuid, p_targets jsonb) returns jsonb
language plpgsql security definer set search_path = fakeit, public, pg_temp as $$
declare
  a record;
  rm fakeit.rooms;
  me fakeit.players;
  t uuid[];
  k int;
begin
  a := fakeit.auth(p_code, p_token);
  perform fakeit.tick(a.rid);
  select * into rm from fakeit.rooms where id = a.rid for update;
  select * into me from fakeit.players where id = a.pid;
  if rm.phase <> 'vote' then raise exception 'Voting has closed.'; end if;
  if not me.in_game then raise exception 'Only players in this round can vote.'; end if;
  if jsonb_typeof(p_targets) is distinct from 'array' then raise exception 'Pick who you think the imposter is.'; end if;
  select coalesce(array_agg(distinct x::uuid), '{}') into t from jsonb_array_elements_text(p_targets) x;
  select count(*) into k from fakeit.players where room_id = a.rid and in_game and is_imposter;
  if coalesce(array_length(t, 1), 0) <> k then
    raise exception 'Pick exactly % player%.', k, case when k = 1 then '' else 's' end;
  end if;
  if a.pid = any (t) then raise exception 'You can''t vote for yourself.'; end if;
  if exists (select 1 from unnest(t) x where x not in (select id from fakeit.players where room_id = a.rid and in_game)) then
    raise exception 'Pick players who are in this round.';
  end if;
  update fakeit.players set voted = true, vote_for = t where id = a.pid;
  perform fakeit.bump(a.rid);
  perform fakeit.tick(a.rid);
  return fakeit.state(a.rid, a.pid);
end $$;

create or replace function public.fakeit_back_to_lobby(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = fakeit, public, pg_temp as $$
declare a record; rm fakeit.rooms;
begin
  a := fakeit.auth(p_code, p_token);
  select * into rm from fakeit.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  update fakeit.players set in_game = false, is_imposter = false, voted = false, vote_for = '{}', score = 0, gain = 0 where room_id = a.rid;
  update fakeit.rooms set phase = 'lobby', word_id = null, turn_order = '{}', turn_no = 0, result = null,
    phase_ends_at = null where id = a.rid;
  perform fakeit.bump(a.rid);
  return fakeit.state(a.rid, a.pid);
end $$;

create or replace function public.fakeit_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = fakeit, public, pg_temp as $$
declare a record; rm fakeit.rooms;
begin
  a := fakeit.auth(p_code, p_token);
  select * into rm from fakeit.rooms where id = a.rid for update;
  update fakeit.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform fakeit.pick_host(a.rid); end if;
  perform fakeit.bump(a.rid);
  perform fakeit.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema fakeit from anon, authenticated;
    grant select on public.fakeit_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'fakeit\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

-- Fake It: the secret words. To add your own, append rows with new ids and run this again.
insert into fakeit.words (id, category, word) values
(1, 'Food', 'Pizza'), (2, 'Food', 'Spaghetti'), (3, 'Food', 'Pancakes'), (4, 'Food', 'Popcorn'),
(5, 'Food', 'Ice cream'), (6, 'Food', 'Hamburger'), (7, 'Food', 'Taco'), (8, 'Food', 'Sushi'),
(9, 'Food', 'Donut'), (10, 'Food', 'Watermelon'), (11, 'Food', 'Chocolate'), (12, 'Food', 'Sandwich'),
(13, 'Food', 'French fries'), (14, 'Food', 'Cereal'), (15, 'Food', 'Hot dog'), (16, 'Food', 'Cupcake'),
(17, 'Animals', 'Elephant'), (18, 'Animals', 'Penguin'), (19, 'Animals', 'Giraffe'), (20, 'Animals', 'Dolphin'),
(21, 'Animals', 'Kangaroo'), (22, 'Animals', 'Octopus'), (23, 'Animals', 'Butterfly'), (24, 'Animals', 'Crocodile'),
(25, 'Animals', 'Owl'), (26, 'Animals', 'Shark'), (27, 'Animals', 'Monkey'), (28, 'Animals', 'Turtle'),
(29, 'Animals', 'Zebra'), (30, 'Animals', 'Squirrel'), (31, 'Animals', 'Flamingo'), (32, 'Animals', 'Hedgehog'),
(33, 'Places', 'Beach'), (34, 'Places', 'Library'), (35, 'Places', 'Airport'), (36, 'Places', 'Zoo'),
(37, 'Places', 'Hospital'), (38, 'Places', 'Museum'), (39, 'Places', 'Farm'), (40, 'Places', 'Castle'),
(41, 'Places', 'Playground'), (42, 'Places', 'Supermarket'), (43, 'Places', 'Movie theater'), (44, 'Places', 'Campsite'),
(45, 'Places', 'Swimming pool'), (46, 'Places', 'Restaurant'), (47, 'Places', 'Lighthouse'), (48, 'Places', 'Desert'),
(49, 'Around the house', 'Toothbrush'), (50, 'Around the house', 'Refrigerator'), (51, 'Around the house', 'Pillow'), (52, 'Around the house', 'Umbrella'),
(53, 'Around the house', 'Mirror'), (54, 'Around the house', 'Vacuum cleaner'), (55, 'Around the house', 'Bathtub'), (56, 'Around the house', 'Couch'),
(57, 'Around the house', 'Microwave'), (58, 'Around the house', 'Doorbell'), (59, 'Around the house', 'Blanket'), (60, 'Around the house', 'Lamp'),
(61, 'Around the house', 'Stairs'), (62, 'Around the house', 'Washing machine'), (63, 'Around the house', 'Remote control'), (64, 'Around the house', 'Alarm clock'),
(65, 'Jobs', 'Firefighter'), (66, 'Jobs', 'Dentist'), (67, 'Jobs', 'Pilot'), (68, 'Jobs', 'Chef'),
(69, 'Jobs', 'Teacher'), (70, 'Jobs', 'Astronaut'), (71, 'Jobs', 'Farmer'), (72, 'Jobs', 'Police officer'),
(73, 'Jobs', 'Lifeguard'), (74, 'Jobs', 'Magician'), (75, 'Jobs', 'Plumber'), (76, 'Jobs', 'Photographer'),
(77, 'Jobs', 'Librarian'), (78, 'Jobs', 'Mail carrier'), (79, 'Jobs', 'Veterinarian'), (80, 'Jobs', 'Clown'),
(81, 'Sports and games', 'Soccer'), (82, 'Sports and games', 'Basketball'), (83, 'Sports and games', 'Bowling'), (84, 'Sports and games', 'Swimming'),
(85, 'Sports and games', 'Chess'), (86, 'Sports and games', 'Hide and seek'), (87, 'Sports and games', 'Skateboarding'), (88, 'Sports and games', 'Tennis'),
(89, 'Sports and games', 'Baseball'), (90, 'Sports and games', 'Gymnastics'), (91, 'Sports and games', 'Golf'), (92, 'Sports and games', 'Ice hockey'),
(93, 'Sports and games', 'Karate'), (94, 'Sports and games', 'Tug of war'), (95, 'Sports and games', 'Jump rope'), (96, 'Sports and games', 'Surfing'),
(97, 'Nature', 'Volcano'), (98, 'Nature', 'Rainbow'), (99, 'Nature', 'Waterfall'), (100, 'Nature', 'Thunderstorm'),
(101, 'Nature', 'Snowman'), (102, 'Nature', 'Forest'), (103, 'Nature', 'Moon'), (104, 'Nature', 'Ocean'),
(105, 'Nature', 'Mountain'), (106, 'Nature', 'Tornado'), (107, 'Nature', 'Cactus'), (108, 'Nature', 'Sunflower'),
(109, 'Nature', 'Iceberg'), (110, 'Nature', 'Cave'), (111, 'Nature', 'River'), (112, 'Nature', 'Island'),
(113, 'Things that go', 'Bicycle'), (114, 'Things that go', 'Airplane'), (115, 'Things that go', 'Submarine'), (116, 'Things that go', 'School bus'),
(117, 'Things that go', 'Helicopter'), (118, 'Things that go', 'Train'), (119, 'Things that go', 'Rocket'), (120, 'Things that go', 'Sailboat'),
(121, 'Things that go', 'Motorcycle'), (122, 'Things that go', 'Tractor'), (123, 'Things that go', 'Hot air balloon'), (124, 'Things that go', 'Scooter'),
(125, 'Things that go', 'Fire truck'), (126, 'Things that go', 'Ambulance'), (127, 'Things that go', 'Canoe'), (128, 'Things that go', 'Roller coaster'),
(129, 'Things you wear', 'Sunglasses'), (130, 'Things you wear', 'Backpack'), (131, 'Things you wear', 'Scarf'), (132, 'Things you wear', 'Helmet'),
(133, 'Things you wear', 'Pajamas'), (134, 'Things you wear', 'Rain boots'), (135, 'Things you wear', 'Crown'), (136, 'Things you wear', 'Necklace'),
(137, 'Things you wear', 'Mittens'), (138, 'Things you wear', 'Flip-flops'), (139, 'Things you wear', 'Apron'), (140, 'Things you wear', 'Wristwatch'),
(141, 'Things you wear', 'Bow tie'), (142, 'Things you wear', 'Swimsuit'), (143, 'Things you wear', 'Cowboy hat'), (144, 'Things you wear', 'Slippers'),
(145, 'Fun and celebrations', 'Birthday party'), (146, 'Fun and celebrations', 'Fireworks'), (147, 'Fun and celebrations', 'Halloween'), (148, 'Fun and celebrations', 'Wedding'),
(149, 'Fun and celebrations', 'Parade'), (150, 'Fun and celebrations', 'Sleepover'), (151, 'Fun and celebrations', 'Picnic'), (152, 'Fun and celebrations', 'Circus'),
(153, 'Fun and celebrations', 'Carnival'), (154, 'Fun and celebrations', 'Treasure hunt'), (155, 'Fun and celebrations', 'Campfire'), (156, 'Fun and celebrations', 'Snowball fight'),
(157, 'Fun and celebrations', 'Talent show'), (158, 'Fun and celebrations', 'Road trip'), (159, 'Fun and celebrations', 'Pinata'), (160, 'Fun and celebrations', 'Karaoke'),
(161, 'Music and art', 'Guitar'), (162, 'Music and art', 'Drums'), (163, 'Music and art', 'Piano'), (164, 'Music and art', 'Trumpet'),
(165, 'Music and art', 'Violin'), (166, 'Music and art', 'Paintbrush'), (167, 'Music and art', 'Crayon'), (168, 'Music and art', 'Microphone'),
(169, 'Music and art', 'Ballet'), (170, 'Music and art', 'Sculpture'), (171, 'Music and art', 'Harmonica'), (172, 'Music and art', 'Choir'),
(173, 'Music and art', 'Origami'), (174, 'Music and art', 'Puppet show'), (175, 'Music and art', 'Tambourine'), (176, 'Music and art', 'Comic book'),
(177, 'School', 'Pencil'), (178, 'School', 'Calculator'), (179, 'School', 'Globe'), (180, 'School', 'Notebook'),
(181, 'School', 'Scissors'), (182, 'School', 'Glue stick'), (183, 'School', 'Whiteboard'), (184, 'School', 'Homework'),
(185, 'School', 'Lunchbox'), (186, 'School', 'Stapler'), (187, 'School', 'Ruler'), (188, 'School', 'Recess'),
(189, 'School', 'Science fair'), (190, 'School', 'Spelling test'), (191, 'School', 'Field trip'), (192, 'School', 'Report card')
on conflict (id) do update set category = excluded.category, word = excluded.word;
