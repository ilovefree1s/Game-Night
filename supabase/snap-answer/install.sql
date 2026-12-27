-- Snap Answer: a speed-answer party game for 2 to 12 players. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Everyone gets the same question, types up to 4 characters and slaps. Fastest right answer gets the point.
-- Number questions: if nobody is exact, the closest gets it. Each phone times its own player; the server checks it.

drop schema if exists snap cascade;
create schema snap;

create table snap.questions (
  id        int primary key,
  kind      text not null,                      -- n = number, l = letters
  personal  boolean not null default false,     -- about one player, whose own answer is the right one
  q         text not null,
  a         text                                -- null for personal questions
);

create table snap.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',  -- lobby | play | reveal | over
  target        int not null default 10,
  personal      boolean not null default true,
  round_no      int not null default 0,
  question_id   int,
  about_id      uuid,                           -- who a personal question is about
  last_about    uuid,
  used          int[] not null default '{}',
  starts_at     timestamptz,                    -- when the question shows on every phone
  ends_at       timestamptz,
  revealed_at   timestamptz,
  phase_ends_at timestamptz,
  result        jsonb,
  winner_id     uuid,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table snap.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references snap.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  score     int not null default 0,
  answer    text,
  took_ms   int,
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on snap.players (room_id);

drop table if exists public.snap_pings;
create table public.snap_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.snap_pings enable row level security;
create policy "anyone can read pings" on public.snap_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.snap_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function snap.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function snap.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function snap.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update snap.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.snap_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function snap.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from snap.rooms where code = c);
  end loop;
  return c;
end $$;

create function snap.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from snap.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function snap.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from snap.players
   where room_id = rid and not has_left and snap.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update snap.rooms set host_id = nh where id = rid; end if;
end $$;

-- ---------------------------------------------------------------- game flow

-- Deal the next question. About 1 in 5 is personal (when the host allows it and at least 3 are playing).
create function snap.next_round(rid uuid) returns void language plpgsql as $$
declare
  rm snap.rooms;
  n int;
  pers boolean;
  qid int;
  who uuid;
begin
  select * into rm from snap.rooms where id = rid;
  -- anyone who joined during the last question is in from here on
  update snap.players set in_game = true where room_id = rid and not in_game and not has_left and snap.connected(last_seen);
  update snap.players set answer = null, took_ms = null where room_id = rid;
  select count(*) into n from snap.players where room_id = rid and in_game and not has_left and snap.connected(last_seen);
  pers := rm.personal and n >= 3 and random() < 0.2;
  if pers then
    select id into who from snap.players
     where room_id = rid and in_game and not has_left and snap.connected(last_seen) and id is distinct from rm.last_about
     order by random() limit 1;
  end if;
  select id into qid from snap.questions where personal = pers and id <> all (rm.used) order by random() limit 1;
  if qid is null then                                  -- been through them all: start that pile again
    rm.used := array(select u from unnest(rm.used) u join snap.questions q on q.id = u where q.personal <> pers);
    select id into qid from snap.questions where personal = pers order by random() limit 1;
  end if;
  if qid is null then raise exception 'No questions are loaded. Run the questions SQL.'; end if;
  update snap.rooms set phase = 'play', round_no = round_no + 1, question_id = qid, used = rm.used || qid,
    about_id = who, last_about = coalesce(who, rm.last_about), result = null, revealed_at = null, phase_ends_at = null,
    starts_at = now() + interval '3 seconds',
    ends_at = now() + interval '3 seconds' + case when pers then interval '20 seconds' else interval '15 seconds' end
  where id = rid;
end $$;

-- Time's up, or everyone has slapped: work out who gets the point.
create function snap.resolve(rid uuid) returns void language plpgsql as $$
declare
  rm snap.rooms;
  qu snap.questions;
  ans text;
  rights text[];
  win uuid;
  is_exact boolean := false;
  rows jsonb;
  n int;
begin
  select * into rm from snap.rooms where id = rid;
  select * into qu from snap.questions where id = rm.question_id;
  if qu.personal then select answer into ans from snap.players where id = rm.about_id; else ans := qu.a; end if;
  rights := string_to_array(ans, '|');

  if ans is not null then
    select id into win from snap.players
     where room_id = rid and in_game and answer = any (rights) and id is distinct from rm.about_id
     order by took_ms, joined_at limit 1;
    is_exact := win is not null;
    if win is null and qu.kind = 'n' then
      select id into win from snap.players
       where room_id = rid and in_game and answer is not null and id is distinct from rm.about_id
       order by abs(answer::int - rights[1]::int), took_ms, joined_at limit 1;
    end if;
  end if;
  if win is not null then update snap.players set score = score + 1 where id = win; end if;

  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'answer', answer, 'ms', took_ms,
           'right', coalesce(answer = any (rights), false),
           'off', case when qu.kind = 'n' and ans is not null then abs(answer::int - rights[1]::int) end)
           order by took_ms, joined_at), '[]'::jsonb), count(*)
    into rows, n
    from snap.players where room_id = rid and in_game and answer is not null and id is distinct from rm.about_id;

  update snap.rooms set phase = 'reveal', revealed_at = now(),
    phase_ends_at = now() + make_interval(secs => 5.5 + 0.7 * n),
    result = jsonb_build_object('answer', rights[1], 'exact', is_exact, 'winner_id', win, 'rows', rows)
  where id = rid;
end $$;

create function snap.after_reveal(rid uuid) returns void language plpgsql as $$
declare rm snap.rooms; w uuid;
begin
  select * into rm from snap.rooms where id = rid;
  select id into w from snap.players where room_id = rid and in_game and score >= rm.target order by score desc limit 1;
  if w is not null then
    update snap.rooms set phase = 'over', winner_id = w, phase_ends_at = null where id = rid;
  else
    perform snap.next_round(rid);
  end if;
end $$;

-- Timers and housekeeping, run on the server clock whenever any phone checks in.
create function snap.tick(rid uuid) returns void language plpgsql as $$
declare rm snap.rooms; changed boolean := false;
begin
  select * into rm from snap.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from snap.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform snap.pick_host(rid);
    if (select host_id from snap.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' and now() > rm.starts_at then
    -- a second and a half of slack lets a last-moment slap arrive
    if now() > rm.ends_at + interval '1.5 seconds' or not exists (
         select 1 from snap.players where room_id = rid and in_game and not has_left and answer is null and snap.connected(last_seen)) then
      perform snap.resolve(rid); changed := true;
    end if;
  elsif rm.phase = 'reveal' and now() >= rm.phase_ends_at then
    perform snap.after_reveal(rid); changed := true;
  end if;
  if changed then perform snap.bump(rid); end if;
end $$;

create function snap.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm snap.rooms; qu snap.questions;
begin
  select * into rm from snap.rooms where id = rid;
  select * into qu from snap.questions where id = rm.question_id;
  return jsonb_build_object(
    'now', snap.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'target', rm.target, 'personal', rm.personal, 'round_no', rm.round_no, 'about_id', rm.about_id,
      'q', case when rm.phase in ('play', 'reveal') then qu.q end,
      'kind', case when rm.phase in ('play', 'reveal') then qu.kind end,
      'starts_at', snap.ms(rm.starts_at), 'ends_at', snap.ms(rm.ends_at), 'revealed_at', snap.ms(rm.revealed_at),
      'result', case when rm.phase = 'reveal' then rm.result end, 'winner_id', rm.winner_id),
    'my_answer', (select answer from snap.players where id = pid),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game, 'score', p.score,
        'ms', p.took_ms, 'connected', snap.connected(p.last_seen)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from snap.players p where p.room_id = rid and (not p.has_left or (p.in_game and p.score > 0 and rm.phase <> 'lobby'))));
end $$;

create function snap.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from snap.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from snap.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from snap.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from snap.rooms where id = rid for update skip locked;
  if found then update snap.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.snap_current_lobby() returns jsonb
language sql stable security definer set search_path = snap, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from snap.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from snap.players where room_id = r.id and not has_left))
  from snap.rooms r
  where exists (select 1 from snap.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.snap_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.snap_pings where room_id in
    (select id from snap.rooms where updated_at < now() - interval '12 hours');
  delete from snap.rooms where updated_at < now() - interval '12 hours';
  insert into snap.rooms (code) values (snap.gen_code()) returning id into rid;
  insert into snap.players (room_id, token, nickname, slot)
    values (rid, p_token, snap.clean_nick(rid, p_nickname), 0) returning id into pid;
  update snap.rooms set host_id = pid where id = rid;
  perform snap.bump(rid);
  return snap.state(rid, pid);
end $$;

create or replace function public.snap_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare
  rm snap.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from snap.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from snap.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update snap.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from snap.players where room_id = rm.id and not has_left;
    if n >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g
     where g not in (select slot from snap.players where room_id = rm.id and (not has_left or in_game));
    insert into snap.players (room_id, token, nickname, slot)
      values (rm.id, p_token, snap.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform snap.bump(rm.id);
  return snap.state(rm.id, pid);
end $$;

create or replace function public.snap_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record;
begin
  a := snap.auth(p_code, p_token);
  perform snap.tick(a.rid);
  return snap.state(a.rid, a.pid);
end $$;

-- Host options. Any argument left null keeps its current value.
create or replace function public.snap_set_options(p_code text, p_token uuid, p_target int default null, p_personal boolean default null) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record; rm snap.rooms;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update snap.rooms set target = case when p_target in (5, 10, 15) then p_target else target end,
    personal = coalesce(p_personal, personal) where id = a.rid;
  perform snap.bump(a.rid);
  return snap.state(a.rid, a.pid);
end $$;

create or replace function public.snap_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record; rm snap.rooms; n int;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return snap.state(a.rid, a.pid); end if;
  select count(*) into n from snap.players where room_id = a.rid and not has_left and snap.connected(last_seen);
  if n < 2 then raise exception 'You need at least 2 players to start.'; end if;
  update snap.players set in_game = false, score = 0 where room_id = a.rid;
  update snap.rooms set round_no = 0, winner_id = null, last_about = null where id = a.rid;
  perform snap.next_round(a.rid);
  perform snap.bump(a.rid);
  return snap.state(a.rid, a.pid);
end $$;

-- Slap! p_ms is how long this phone has been showing the question. It can't be longer than the question has been
-- out, or more than 4 seconds shorter (that covers slow wifi without letting a phone claim it was instant).
create or replace function public.snap_answer(p_code text, p_token uuid, p_answer text, p_ms int, p_round int) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare
  a record;
  rm snap.rooms;
  me snap.players;
  k text;
  pers boolean;
  x text := upper(btrim(coalesce(p_answer, '')));
  gone int;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  select * into me from snap.players where id = a.pid;
  if rm.phase <> 'play' or rm.round_no <> p_round or not me.in_game or me.answer is not null
     or now() > rm.ends_at + interval '1.5 seconds' then
    return snap.state(a.rid, a.pid);            -- too late, or already in: nothing to do
  end if;
  if now() < rm.starts_at - interval '0.5 seconds' then raise exception 'Wait for the question!'; end if;
  select kind, personal into k, pers from snap.questions where id = rm.question_id;
  if k = 'n' and x !~ '^[0-9]{1,4}$' then raise exception 'Type a number first.'; end if;
  if k = 'l' and x !~ '^[A-Z]{1,4}$' then raise exception 'Type your answer first.'; end if;
  if k = 'n' then x := (x::int)::text; end if;
  -- About-you questions all want one letter ("Y or N", "first letter of..."): YES counts as Y, BLUE as B.
  if k = 'l' and pers then x := case when rm.question_id = 381 and x in ('NONE', 'NO', 'NA') then 'X' else left(x, 1) end; end if;
  gone := greatest(0, (extract(epoch from (now() - rm.starts_at)) * 1000)::int);
  update snap.players set answer = x, took_ms = least(gone, greatest(coalesce(p_ms, gone), gone - 4000, 200)) where id = a.pid;
  perform snap.bump(a.rid);
  perform snap.tick(a.rid);
  return snap.state(a.rid, a.pid);
end $$;

-- Host skips the rest of the reveal.
create or replace function public.snap_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record; rm snap.rooms;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if rm.phase = 'reveal' then
    perform snap.after_reveal(a.rid);
    perform snap.bump(a.rid);
  end if;
  return snap.state(a.rid, a.pid);
end $$;

create or replace function public.snap_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record; rm snap.rooms;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update snap.players set in_game = false, score = 0, answer = null, took_ms = null where room_id = a.rid;
    update snap.rooms set phase = 'lobby', round_no = 0, question_id = null, about_id = null, result = null,
      winner_id = null, phase_ends_at = null where id = a.rid;
    perform snap.bump(a.rid);
  end if;
  return snap.state(a.rid, a.pid);
end $$;

create or replace function public.snap_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare a record; rm snap.rooms;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  update snap.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform snap.pick_host(a.rid); end if;
  perform snap.bump(a.rid);
  perform snap.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema snap from anon, authenticated;
    grant select on public.snap_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'snap\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

-- Snap Answer questions. kind: n = number, l = letters. personal = about one player.
-- In personal questions [their version|your version], and {n} is the player's name.
insert into snap.questions (id, kind, personal, q, a) values
(1,'n',false,'How many sides does a stop sign have?','8'),
(2,'n',false,'How many legs does a spider have?','8'),
(3,'n',false,'How many legs does an ant have?','6'),
(4,'n',false,'How many states are in the USA?','50'),
(5,'n',false,'How many stripes are on the American flag?','13'),
(6,'n',false,'How many cards are in a deck, not counting jokers?','52'),
(7,'n',false,'How many small squares are on a chessboard?','64'),
(8,'n',false,'How many dots are on one regular die, all sides added up?','21'),
(9,'n',false,'How many keys are on a full-size piano?','88'),
(10,'n',false,'How many strings does a regular guitar have?','6'),
(11,'n',false,'How many strings does a violin have?','4'),
(12,'n',false,'How many minutes are in a day?','1440'),
(13,'n',false,'How many hours are in a week?','168'),
(14,'n',false,'How many seconds are in an hour?','3600'),
(15,'n',false,'How many days are in a leap year?','366'),
(16,'n',false,'How many days are in November?','30'),
(17,'n',false,'How many inches are in a yard?','36'),
(18,'n',false,'How many feet are in a mile?','5280'),
(19,'n',false,'How many ounces are in a pound?','16'),
(20,'n',false,'How many cups are in a gallon?','16'),
(21,'n',false,'How many pints are in a gallon?','8'),
(22,'n',false,'How many teaspoons are in a tablespoon?','3'),
(23,'n',false,'How many bones are in an adult human body?','206'),
(24,'n',false,'How many teeth does an adult have, counting wisdom teeth?','32'),
(25,'n',false,'How many chambers are in a human heart?','4'),
(26,'n',false,'How many ribs do most people have, both sides added up?','24'),
(27,'n',false,'How many planets are in our solar system?','8'),
(28,'n',false,'What year did people first land on the moon?','1969'),
(29,'n',false,'What year did the Titanic sink?','1912'),
(30,'n',false,'What year was the Declaration of Independence adopted?','1776'),
(31,'n',false,'What year did the Berlin Wall fall?','1989'),
(32,'n',false,'What year did World War II end?','1945'),
(33,'n',false,'What year did World War I start?','1914'),
(34,'n',false,'What year did the first iPhone come out?','2007'),
(35,'n',false,'What year did Columbus first sail to the Americas?','1492'),
(36,'n',false,'What year did the U.S. Civil War end?','1865'),
(37,'n',false,'How many U.S. senators are there?','100'),
(38,'n',false,'How many voting members are in the U.S. House?','435'),
(39,'n',false,'How many justices are on the U.S. Supreme Court?','9'),
(40,'n',false,'How many amendments does the U.S. Constitution have?','27'),
(41,'n',false,'How many original American colonies were there?','13'),
(42,'n',false,'How many players does a baseball team have in the field?','9'),
(43,'n',false,'How many players does a basketball team have on the court?','5'),
(44,'n',false,'How many players does a soccer team have on the field?','11'),
(45,'n',false,'How many players does a hockey team have on the ice, with the goalie?','6'),
(46,'n',false,'How many points is a touchdown, before the extra point?','6'),
(47,'n',false,'How many points is a field goal in football?','3'),
(48,'n',false,'How many points is a safety in football?','2'),
(49,'n',false,'How many holes are in a full round of golf?','18'),
(50,'n',false,'How many pins do you try to knock down in bowling?','10'),
(51,'n',false,'What''s a perfect score in bowling?','300'),
(52,'n',false,'How many strikes in a row make a perfect bowling game?','12'),
(53,'n',false,'How many outs are in a full inning, both teams?','6'),
(54,'n',false,'How many feet high is a basketball hoop?','10'),
(55,'n',false,'How many feet apart are the bases in Major League Baseball?','90'),
(56,'n',false,'How many double stitches are on a Major League baseball?','108'),
(57,'n',false,'How many sides does home plate have?','5'),
(58,'n',false,'How many rings are in the Olympic symbol?','5'),
(59,'n',false,'How many miles is a marathon, to the nearest mile?','26'),
(60,'n',false,'How many meters long is an Olympic swimming pool?','50'),
(61,'n',false,'What''s the most you can score with one dart?','60'),
(62,'n',false,'What''s the most you can score with three darts?','180'),
(63,'n',false,'What number is on the black ball in pool?','8'),
(64,'n',false,'How many balls are on the table at the start of 8-ball, with the cue ball?','16'),
(65,'n',false,'What''s the most common total when you roll two dice?','7'),
(66,'n',false,'How many dollars do you get for passing GO in Monopoly?','200'),
(67,'n',false,'How many railroads are in Monopoly?','4'),
(68,'n',false,'How many spaces are around a Monopoly board?','40'),
(69,'n',false,'How many points is the letter Q in Scrabble?','10'),
(70,'n',false,'How many points is the letter K in Scrabble?','5'),
(71,'n',false,'How many tiles do you hold in Scrabble?','7'),
(72,'n',false,'How many tiles come in an English Scrabble set?','100'),
(73,'n',false,'How many tiles are in a regular double-six domino set?','28'),
(74,'n',false,'How many little colored squares are on a 3x3 Rubik''s Cube?','54'),
(75,'n',false,'How many spaces are on a tic-tac-toe board?','9'),
(76,'n',false,'How many checkers does each player start with?','12'),
(77,'n',false,'How many pieces does each player start with in chess?','16'),
(78,'n',false,'How many pawns does each player start with in chess?','8'),
(79,'n',false,'How many dice do you roll in Yahtzee?','5'),
(80,'n',false,'How many points is your first Yahtzee worth?','50'),
(81,'n',false,'How many cards does each player get face down in Texas Hold''em?','2'),
(82,'n',false,'How many pockets are on an American roulette wheel?','38'),
(83,'n',false,'What''s the highest number on a roulette wheel?','36'),
(84,'n',false,'What''s the highest number on an American bingo card?','75'),
(85,'n',false,'How many lives is a cat said to have?','9'),
(86,'n',false,'A picture is worth how many words?','1000'),
(87,'n',false,'How many wheels are on a tricycle?','3'),
(88,'n',false,'How many dwarfs did Snow White live with?','7'),
(89,'n',false,'How many blind mice are in the nursery rhyme?','3'),
(90,'n',false,'How many lords are a-leaping in "The Twelve Days of Christmas"?','10'),
(91,'n',false,'How many swans are a-swimming in "The Twelve Days of Christmas"?','7'),
(92,'n',false,'How many maids are a-milking in "The Twelve Days of Christmas"?','8'),
(93,'n',false,'How many gifts would you get in all from "The Twelve Days of Christmas"?','364'),
(94,'n',false,'How many reindeer does Santa have, counting Rudolph?','9'),
(95,'n',false,'How many wonders of the ancient world were there?','7'),
(96,'n',false,'How many nights is Hanukkah?','8'),
(97,'n',false,'How many deadly sins are there?','7'),
(98,'n',false,'How many days and nights did it rain on Noah?','40'),
(99,'n',false,'How many books are in the New Testament?','27'),
(100,'n',false,'How many zeros are in one million?','6'),
(101,'n',false,'How many zeros are in one billion?','9'),
(102,'n',false,'What number is the Roman numeral L?','50'),
(103,'n',false,'What number is the Roman numeral D?','500'),
(104,'n',false,'What number is XIV in Roman numerals?','14'),
(105,'n',false,'What number is XC in Roman numerals?','90'),
(106,'n',false,'How many is a baker''s dozen?','13'),
(107,'n',false,'How many is a gross?','144'),
(108,'n',false,'How many years is a score?','20'),
(109,'n',false,'How many sides does a hexagon have?','6'),
(110,'n',false,'How many sides does a decagon have?','10'),
(111,'n',false,'How many sides does a heptagon have?','7'),
(112,'n',false,'How many degrees are in a circle?','360'),
(113,'n',false,'How many degrees do the angles of a triangle add up to?','180'),
(114,'n',false,'What''s the square root of 144?','12'),
(115,'n',false,'What''s the square root of 225?','15'),
(116,'n',false,'What''s 7 times 8?','56'),
(117,'n',false,'What''s 12 times 12?','144'),
(118,'n',false,'What''s 6 times 7?','42'),
(119,'n',false,'What''s 15 times 15?','225'),
(120,'n',false,'What''s 100 minus 37?','63'),
(121,'n',false,'What''s 11 times 11?','121'),
(122,'n',false,'What''s 9 times 13?','117'),
(123,'n',false,'What''s 25 times 16?','400'),
(124,'n',false,'What''s 1000 minus 1?','999'),
(125,'n',false,'What do the numbers 1 to 10 add up to?','55'),
(126,'n',false,'What do the numbers on a clock face add up to?','78'),
(127,'n',false,'At sea level, water boils at how many degrees Fahrenheit?','212'),
(128,'n',false,'Water freezes at how many degrees Fahrenheit?','32'),
(129,'n',false,'What''s the atomic number of carbon?','6'),
(130,'n',false,'What''s the atomic number of gold?','79'),
(131,'n',false,'How many elements are on the periodic table?','118'),
(132,'n',false,'How many arms does an octopus have?','8'),
(133,'n',false,'How many hearts does an octopus have?','3'),
(134,'n',false,'How many chambers are in a cow''s stomach?','4'),
(135,'n',false,'How many wings does a bee have?','4'),
(136,'n',false,'How many humps does a dromedary camel have?','1'),
(137,'n',false,'How many toes does a regular cat have in all?','18'),
(138,'n',false,'How many eyelids does a snake have?','0'),
(139,'n',false,'How many teeth does an adult dog have?','42'),
(140,'n',false,'How many teeth does an adult cat have?','30'),
(141,'n',false,'How many horns did a Triceratops have?','3'),
(142,'n',false,'How many legs does a scorpion have?','8'),
(143,'n',false,'How many neck bones does a giraffe have?','7'),
(144,'n',false,'How many legs does a crab have, counting the claws?','10'),
(145,'n',false,'How many continents are there?','7'),
(146,'n',false,'How many Great Lakes are there?','5'),
(147,'n',false,'How many stars are on China''s flag?','5'),
(148,'n',false,'How many points are on the maple leaf on Canada''s flag?','11'),
(149,'n',false,'How many provinces does Canada have?','10'),
(150,'n',false,'How many spikes are on the Statue of Liberty''s crown?','7'),
(151,'n',false,'How many presidents are on Mount Rushmore?','4'),
(152,'n',false,'What''s the number of the famous highway from Chicago to Santa Monica?','66'),
(153,'n',false,'How many nickels make five dollars?','100'),
(154,'n',false,'How many quarters make ten dollars?','40'),
(155,'n',false,'Which bill has Abraham Lincoln on it?','5'),
(156,'n',false,'Which bill has Alexander Hamilton on it?','10'),
(157,'n',false,'Which bill has Ulysses S. Grant on it?','50'),
(158,'n',false,'What number do you call for an emergency in the U.S.?','911'),
(159,'n',false,'What number shows up when a web page isn''t found?','404'),
(160,'n',false,'How many bits are in a byte?','8'),
(161,'n',false,'How many characters could you fit in a tweet when Twitter started?','140'),
(162,'n',false,'Finish the band name: Blink-___','182'),
(163,'n',false,'Finish the band name: Maroon ___','5'),
(164,'n',false,'Finish the band name: Matchbox ___','20'),
(165,'n',false,'How many bottles of beer are on the wall at the start of the song?','99'),
(166,'n',false,'What number was Adele''s first album named?','19'),
(167,'n',false,'How many main friends are on Friends?','6'),
(168,'n',false,'How many seasons of Friends were there?','10'),
(169,'n',false,'How many fingers are on one of Homer Simpson''s hands, with the thumb?','4'),
(170,'n',false,'How many kids are in the Brady Bunch?','6'),
(171,'n',false,'How many main Harry Potter books are there?','7'),
(172,'n',false,'How many dalmatians are in the Disney movie title?','101'),
(173,'n',false,'How many golden tickets did Willy Wonka hide?','5'),
(174,'n',false,'How many Infinity Stones are there?','6'),
(175,'n',false,'How many Ninja Turtles are there?','4'),
(176,'n',false,'How many Teletubbies are there?','4'),
(177,'n',false,'How many miles per hour does the DeLorean need to time travel?','88'),
(178,'n',false,'What year does Marty McFly go back to in the first movie?','1955'),
(179,'n',false,'What year did the first Ghostbusters movie come out?','1984'),
(180,'n',false,'What year did the first Star Wars movie come out?','1977'),
(181,'n',false,'Which Apollo mission was the Tom Hanks movie about?','13'),
(182,'n',false,'How many ghosts chase Pac-Man?','4'),
(183,'n',false,'How many squares make up one Tetris piece?','4'),
(184,'n',false,'How many different Tetris shapes are there?','7'),
(185,'n',false,'What day of July is Independence Day?','4'),
(186,'n',false,'What day of February is Valentine''s Day?','14'),
(187,'n',false,'What day of March is St. Patrick''s Day?','17'),
(188,'n',false,'What day of February is Groundhog Day?','2'),
(189,'n',false,'What day of March are the "Ides of March"?','15'),
(190,'n',false,'What day of November is Veterans Day?','11'),
(191,'n',false,'How old do you have to be to become U.S. president?','35'),
(192,'n',false,'How old do you have to be to vote in a U.S. election?','18'),
(193,'n',false,'How many years is a U.S. senator''s term?','6'),
(194,'n',false,'How many flavors was Baskin-Robbins famous for?','31'),
(195,'n',false,'How many varieties does the Heinz label say?','57'),
(196,'n',false,'How many herbs and spices are in KFC''s secret recipe?','11'),
(197,'n',false,'How many flavors is Dr Pepper famous for?','23'),
(198,'n',false,'What Levi''s jeans number is the classic button-fly?','501'),
(199,'n',false,'How many karats is pure gold?','24'),
(200,'n',false,'Which wedding anniversary is the golden one?','50'),
(201,'n',false,'Which wedding anniversary is the silver one?','25'),
(202,'n',false,'How many syllables are in a haiku?','17'),
(203,'n',false,'How many lines are in a sonnet?','14'),
(204,'n',false,'How many lines are in a limerick?','5'),
(205,'n',false,'How many letters are in the word Mississippi?','11'),
(206,'n',false,'How many R''s are in the word refrigerator?','4'),
(207,'n',false,'How many U.S. states start with the letter M?','8'),
(208,'n',false,'How many U.S. states start with the letter A?','4'),
(209,'n',false,'How many U.S. states start with the word New?','4'),
(210,'n',false,'How many states touch Tennessee?','8'),
(211,'n',false,'How many Muses are in Greek mythology?','9'),
(212,'n',false,'How many signs are in the zodiac?','12'),
(213,'n',false,'How many colors are in the rainbow, the way kids learn it?','7'),
(214,'n',false,'How many laps is the Indianapolis 500?','200'),
(215,'n',false,'How many minutes is a quarter in the NFL?','15'),
(216,'n',false,'How many minutes is a quarter in the NBA?','12'),
(217,'n',false,'How many periods are in a hockey game?','3'),
(218,'n',false,'How many minutes is a soccer match, before stoppage time?','90'),
(219,'n',false,'How many teams are in the NFL?','32'),
(220,'n',false,'How many regular season games does an MLB team play?','162'),
(221,'n',false,'What was Michael Jordan''s famous Bulls number?','23'),
(222,'n',false,'What was Wayne Gretzky''s number?','99'),
(223,'n',false,'What was Jackie Robinson''s number?','42'),
(224,'n',false,'How many events are in a decathlon?','10'),
(225,'n',false,'How many events are in a heptathlon?','7'),
(226,'n',false,'How many wives did Henry VIII have?','6'),
(227,'n',false,'Abraham Lincoln was which number president?','16'),
(228,'n',false,'John F. Kennedy was which number president?','35'),
(229,'n',false,'What''s 3 PM in military time?','1500'),
(230,'n',false,'What''s 8 PM in military time?','2000'),
(231,'n',false,'What''s 11:30 PM in military time?','2330'),
(232,'n',false,'What year was the attack on Pearl Harbor?','1941'),
(233,'n',false,'What year was Martin Luther King''s "I Have a Dream" speech?','1963'),
(234,'n',false,'What year did Hawaii become a state?','1959'),
(235,'n',false,'What year did Disneyland open in California?','1955'),
(236,'n',false,'What year did YouTube start?','2005'),
(237,'n',false,'What year did Elvis die?','1977'),
(238,'n',false,'What year was the Wright brothers'' first airplane flight?','1903'),
(239,'n',false,'What year did the stock market crash that started the Great Depression?','1929'),
(240,'n',false,'What year did Mount St. Helens blow its top?','1980'),
(241,'n',false,'What year was Woodstock?','1969'),
(242,'n',false,'What year did the Challenger space shuttle explode?','1986'),
(243,'n',false,'What year did Princess Diana die?','1997'),
(244,'l',false,'What letters are the symbol for gold?','AU'),
(245,'l',false,'What letters are the symbol for silver?','AG'),
(246,'l',false,'What letters are the symbol for iron?','FE'),
(247,'l',false,'What letters are the symbol for lead?','PB'),
(248,'l',false,'What letters are the symbol for sodium?','NA'),
(249,'l',false,'What letter is the symbol for potassium?','K'),
(250,'l',false,'What letters are the state code for Alaska?','AK'),
(251,'l',false,'What letters are the state code for Hawaii?','HI'),
(252,'l',false,'What letters are the state code for Maine?','ME'),
(253,'l',false,'What letters are the state code for Missouri?','MO'),
(254,'l',false,'What letters are the state code for Mississippi?','MS'),
(255,'l',false,'What letters are the state code for Arizona?','AZ'),
(256,'l',false,'What letters are the state code for Iowa?','IA'),
(257,'l',false,'What letters are the state code for Connecticut?','CT'),
(258,'l',false,'What letters are the state code for Nebraska?','NE'),
(259,'l',false,'Besides Q, which letter is worth 10 points in Scrabble?','Z'),
(260,'l',false,'What letter comes right before U?','T'),
(261,'l',false,'What letter comes right after Q?','R'),
(262,'l',false,'What''s the 13th letter of the alphabet?','M'),
(263,'l',false,'What''s the 10th letter of the alphabet?','J'),
(264,'l',false,'What direction is the opposite of NW?','SE'),
(265,'l',false,'Which way is left when you face north?','WEST|W'),
(266,'l',false,'What''s 100 in Roman numerals?','C'),
(267,'l',false,'What''s 1000 in Roman numerals?','M'),
(268,'l',false,'What''s 9 in Roman numerals?','IX'),
(269,'l',false,'What''s 40 in Roman numerals?','XL'),
(270,'l',false,'Oranges are famous for which vitamin?','C'),
(271,'l',false,'Which vitamin do you get from sunshine?','D'),
(272,'l',false,'What letter is on Superman''s chest?','S'),
(273,'l',false,'What letter is on the Green Bay Packers'' helmet?','G'),
(274,'l',false,'What letter did Hester Prynne have to wear?','A'),
(275,'l',false,'Which letter isn''t in the name of any U.S. state?','Q'),
(276,'l',false,'What''s the most used letter in English?','E'),
(277,'l',false,'What''s Homer Simpson''s middle initial?','J'),
(278,'l',false,'What was President Kennedy''s middle initial?','F'),
(279,'l',false,'What letter is James Bond''s gadget guy?','Q'),
(280,'l',false,'What letter is James Bond''s boss?','M'),
(281,'l',false,'What letter was Will Smith in Men in Black?','J|JAY'),
(282,'l',false,'According to Cookie Monster, what letter is for cookie?','C'),
(283,'l',false,'What letters do you text for "be right back"?','BRB'),
(284,'l',false,'What letters do you text for "I don''t know"?','IDK'),
(285,'l',false,'What''s short for "too much information"?','TMI'),
(286,'l',false,'What''s short for "bring your own beer"?','BYOB'),
(287,'l',false,'What''s short for "as soon as possible"?','ASAP'),
(288,'l',false,'What''s short for "do it yourself"?','DIY'),
(289,'l',false,'What''s short for "for your information"?','FYI'),
(290,'l',false,'What''s short for "fear of missing out"?','FOMO'),
(291,'l',false,'What''s short for "you only live once"?','YOLO'),
(292,'l',false,'What''s short for "estimated time of arrival"?','ETA'),
(293,'l',false,'What''s short for "also known as"?','AKA'),
(294,'l',false,'Who do you pay your U.S. taxes to? Three letters.','IRS'),
(295,'l',false,'What sandwich has bacon, lettuce and tomato?','BLT'),
(296,'l',false,'What''s short for "greatest of all time"?','GOAT'),
(297,'l',false,'What''s a baby sheep?','LAMB'),
(298,'l',false,'What''s a baby goat?','KID'),
(299,'l',false,'What''s a female deer?','DOE'),
(300,'l',false,'What''s a female horse?','MARE'),
(301,'l',false,'What animal says moo?','COW|COWS|BULL'),
(302,'l',false,'Which planet is called the red planet?','MARS'),
(303,'l',false,'What''s the snowman''s name in Frozen?','OLAF'),
(304,'l',false,'Who''s the ice queen in Frozen?','ELSA'),
(305,'l',false,'Who''s the little green Jedi master?','YODA'),
(306,'l',false,'What''s the lost clownfish''s name?','NEMO'),
(307,'l',false,'Who owns the toys in Toy Story?','ANDY'),
(308,'l',false,'Who''s the evil uncle in The Lion King?','SCAR'),
(309,'l',false,'What''s the name of SpongeBob''s snail?','GARY'),
(310,'l',false,'Which Simpson plays the saxophone?','LISA'),
(311,'l',false,'What''s the capital of Peru?','LIMA'),
(312,'l',false,'What''s the capital of Norway?','OSLO'),
(313,'l',false,'Havana is the capital of what country?','CUBA'),
(314,'l',false,'Tehran is the capital of what country?','IRAN'),
(315,'l',false,'What state is Cleveland in?','OHIO|OH'),
(316,'l',false,'What state is Salt Lake City in?','UTAH|UT'),
(317,'l',false,'Which Great Lake has the shortest name?','ERIE'),
(318,'l',false,'What''s the famous long river in Egypt?','NILE'),
(319,'l',false,'What''s the biggest continent?','ASIA'),
(320,'l',false,'What money do they use in Japan?','YEN'),
(321,'l',false,'Who''s the Greek king of the gods?','ZEUS'),
(322,'l',false,'Who''s the Norse god with the hammer?','THOR'),
(323,'l',false,'Red and white paint make what color?','PINK'),
(324,'l',false,'What shape is a die?','CUBE'),
(325,'l',false,'What card beats a king?','ACE|ACES|A'),
(326,'l',false,'What do birds live in?','NEST|TREE'),
(327,'l',false,'What does E.T. want to phone?','HOME'),
(328,'l',false,'Bananas are berries. T or F?','T'),
(329,'l',false,'Bats are totally blind. T or F?','F'),
(330,'l',false,'Venus is hotter than Mercury. T or F?','T'),
(331,'l',false,'Penguins live at the North Pole. T or F?','F'),
(332,'l',false,'Sound travels faster in water than in air. T or F?','T'),
(333,'l',false,'The Statue of Liberty was a gift from France. T or F?','T'),
(334,'l',false,'Lightning never strikes the same place twice. T or F?','F'),
(335,'n',true,'How many pillows are on [{n}''s|your] bed right now?',null),
(336,'n',true,'How many pairs of shoes [does {n}|do you] own?',null),
(337,'n',true,'How many hours did [{n}|you] sleep last night?',null),
(338,'n',true,'How many cups of coffee [has {n}|have you] had today?',null),
(339,'n',true,'What percent is [{n}''s|your] phone battery at right now?',null),
(340,'n',true,'How many unread emails [does {n}|do you] have right now? (9999 is the most you can type)',null),
(341,'n',true,'How many jobs [has {n}|have you] had, ever?',null),
(342,'n',true,'How many U.S. states [has {n}|have you] been to?',null),
(343,'n',true,'How many countries [has {n}|have you] been to?',null),
(344,'n',true,'How many tattoos [does {n}|do you] have?',null),
(345,'n',true,'How many speeding tickets [has {n}|have you] gotten, ever?',null),
(346,'n',true,'How many pets [has {n}|have you] had, ever?',null),
(347,'n',true,'How old [was {n}|were you] when [{n}|you] first kissed someone?',null),
(348,'n',true,'How old [was {n}|were you] at [{n}''s|your] first real job?',null),
(349,'n',true,'How many inches tall [is {n}|are you]?',null),
(350,'n',true,'What''s [{n}''s|your] shoe size, rounded up?',null),
(351,'n',true,'What day of the month is [{n}''s|your] birthday?',null),
(352,'n',true,'How many concerts [has {n}|have you] been to, about?',null),
(353,'n',true,'How many dollars in cash [does {n}|do you] have right here, right now?',null),
(354,'n',true,'How many keys are on [{n}''s|your] keychain?',null),
(355,'n',true,'How many hats [does {n}|do you] own?',null),
(356,'n',true,'How many slices of pizza could [{n}|you] eat in one sitting?',null),
(357,'n',true,'How many minutes is [{n}''s|your] usual shower?',null),
(358,'n',true,'How many minutes [does {n}|do you] take to get ready to go out?',null),
(359,'n',true,'From 0 to 10, how good a singer [is {n}|are you]?',null),
(360,'n',true,'From 0 to 10, how good a driver [is {n}|are you]?',null),
(361,'n',true,'From 0 to 10, how good a dancer [is {n}|are you]?',null),
(362,'n',true,'From 0 to 10, how good a cook [is {n}|are you]?',null),
(363,'n',true,'From 0 to 10, how spicy [does {n}|do you] like food?',null),
(364,'n',true,'From 0 to 10, how scared of spiders [is {n}|are you]?',null),
(365,'n',true,'From 0 to 10, how messy is [{n}''s|your] car right now?',null),
(366,'n',true,'How many TVs are in [{n}''s|your] home?',null),
(367,'n',true,'How many streaming services [does {n}|do you] use?',null),
(368,'n',true,'How many alarms [does {n}|do you] set to wake up?',null),
(369,'n',true,'How many push-ups could [{n}|you] do right now without stopping?',null),
(370,'n',true,'What''s [{n}''s|your] lucky number?',null),
(371,'n',true,'How old [does {n}|do you] feel on the inside?',null),
(372,'n',true,'How many times [has {n}|have you] seen [{n}''s|your] favorite movie?',null),
(373,'n',true,'How many hours was [{n}''s|your] longest drive in one day?',null),
(374,'n',true,'How many bones [has {n}|have you] broken?',null),
(375,'n',true,'How many first cousins [does {n}|do you] have?',null),
(376,'n',true,'How many sodas [does {n}|do you] drink in a week?',null),
(377,'n',true,'What hour of the night [does {n}|do you] usually go to sleep? Type 1 to 12.',null),
(378,'n',true,'How many places [has {n}|have you] lived?',null),
(379,'n',true,'What''s the most dollars [{n} has|you''ve] ever spent on one meal?',null),
(380,'n',true,'How many times a week [does {n}|do you] eat fast food?',null),
(381,'l',true,'What''s the first letter of [{n}''s|your] middle name? (X for none)',null),
(382,'l',true,'What''s the first letter of the city where [{n} was|you were] born?',null),
(383,'l',true,'What''s the first letter of [{n}''s|your] favorite color?',null),
(384,'l',true,'What''s the first letter of [{n}''s|your] favorite food?',null),
(385,'l',true,'What''s the first letter of the last person [{n}|you] texted?',null),
(386,'l',true,'Dogs or cats for [{n}|you]? D or C.',null),
(387,'l',true,'Morning person or night person, [{n}|you]? M or N.',null),
(388,'l',true,'Coffee, tea or neither for [{n}|you]? C, T or N.',null),
(389,'l',true,'[Is {n}|Are you] left- or right-handed? L or R.',null),
(390,'l',true,'[Has {n}|Have you] ever been skydiving? Y or N.',null),
(391,'l',true,'[Has {n}|Have you] ever ghosted someone? Y or N.',null),
(392,'l',true,'[Does {n}|Do you] sing in the shower? Y or N.',null),
(393,'l',true,'Would [{n}|you] eat a bug for 100 dollars? Y or N.',null),
(394,'l',true,'[Has {n}|Have you] ever fallen asleep at work? Y or N.',null),
(395,'l',true,'[Has {n}|Have you] ever faked being sick to skip something? Y or N.',null),
(396,'l',true,'[Does {n}|Do you] believe in ghosts? Y or N.',null),
(397,'l',true,'[Has {n}|Have you] ever regifted a present? Y or N.',null),
(398,'l',true,'[Does {n}|Do you] put pineapple on pizza? Y or N.',null),
(399,'l',true,'[Has {n}|Have you] ever cried at an animated movie? Y or N.',null),
(400,'l',false,'Cleopatra lived closer to the Moon landing than to the building of the Great Pyramid. T or F?','T'),
(401,'l',false,'Oxford University is older than the Aztec Empire. T or F?','T'),
(402,'l',false,'Venus takes longer to spin once than to go around the Sun. T or F?','T'),
(403,'l',false,'Cashews grow on the outside of a fruit. T or F?','T'),
(404,'l',false,'Dolphins sleep with half of their brain awake. T or F?','T'),
(405,'l',false,'Hummingbirds can fly backward. T or F?','T'),
(406,'l',false,'Male seahorses give birth. T or F?','T'),
(407,'l',false,'Antarctica is a desert. T or F?','T'),
(408,'l',false,'Maine is the closest U.S. state to Africa. T or F?','T'),
(409,'l',false,'Reno, Nevada, is farther west than Los Angeles. T or F?','T'),
(410,'l',false,'Istanbul is on two continents. T or F?','T'),
(411,'l',false,'Saturn is less dense than water. T or F?','T'),
(412,'l',false,'The Moon has quakes. T or F?','T'),
(413,'l',false,'A baby has more bones than an adult. T or F?','T'),
(414,'l',false,'Vatican City is the smallest country in the world. T or F?','T'),
(415,'l',false,'Jellyfish don''t have a brain. T or F?','T'),
(416,'l',false,'The fax machine was patented before the telephone. T or F?','T'),
(417,'l',false,'Almost all calico cats are female. T or F?','T'),
(418,'l',false,'Pluto is smaller than our Moon. T or F?','T'),
(419,'l',false,'An avocado is a berry. T or F?','T'),
(420,'l',false,'Goldfish have a 3-second memory. T or F?','F'),
(421,'l',false,'You can see the Great Wall of China from the Moon. T or F?','F'),
(422,'l',false,'Bulls get mad when they see the color red. T or F?','F'),
(423,'l',false,'Chameleons can match any background. T or F?','F'),
(424,'l',false,'Ostriches bury their heads in the sand. T or F?','F'),
(425,'l',false,'Camels store water in their humps. T or F?','F'),
(426,'l',false,'The blood in your veins is blue. T or F?','F'),
(427,'l',false,'Napoleon was much shorter than the average man of his time. T or F?','F'),
(428,'l',false,'Vikings wore helmets with horns. T or F?','F'),
(429,'l',false,'Einstein failed math as a kid. T or F?','F'),
(430,'l',false,'George Washington had wooden teeth. T or F?','F'),
(431,'l',false,'Fortune cookies were invented in China. T or F?','F'),
(432,'l',false,'Peanuts are nuts. T or F?','F'),
(433,'l',false,'A strawberry is a true berry. T or F?','F'),
(434,'l',false,'Koalas are bears. T or F?','F'),
(435,'l',false,'The Hundred Years'' War lasted 100 years. T or F?','F'),
(436,'l',false,'Sydney is the capital of Australia. T or F?','F'),
(437,'l',false,'Owls can turn their heads all the way around in a full circle. T or F?','F'),
(438,'l',false,'Humans only use 10% of their brains. T or F?','F'),
(439,'l',false,'Cracking your knuckles gives you arthritis. T or F?','F'),
(440,'n',false,'How many time zones are in Russia?','11'),
(441,'n',false,'How many moons does Mars have?','2'),
(442,'n',false,'What''s the atomic number of oxygen?','8'),
(443,'n',false,'What''s the atomic number of helium?','2'),
(444,'n',false,'What''s the atomic number of iron?','26'),
(445,'n',false,'What''s the atomic number of uranium?','92'),
(446,'n',false,'How many legs does a lobster have, counting the claws?','10'),
(447,'n',false,'How many arms does a squid have, counting its two tentacles?','10'),
(448,'n',false,'How many chromosomes are in a normal human body cell?','46'),
(449,'n',false,'How many baby teeth does a kid get in all?','20'),
(450,'n',false,'How many stars make up the Big Dipper?','7'),
(451,'n',false,'How many stars are on Australia''s flag?','6'),
(452,'n',false,'What year did American women win the right to vote nationwide?','1920'),
(453,'n',false,'What year did Prohibition end?','1933'),
(454,'n',false,'What year was President Kennedy shot?','1963'),
(455,'n',false,'What year did President Nixon resign?','1974'),
(456,'n',false,'What year was the Louisiana Purchase?','1803'),
(457,'n',false,'What year did George Washington become president?','1789'),
(458,'n',false,'Which amendment ended slavery in the U.S.?','13'),
(459,'n',false,'Which amendment gave American women the right to vote?','19'),
(460,'n',false,'What year did the Eiffel Tower open?','1889'),
(461,'n',false,'What year did Facebook start?','2004'),
(462,'n',false,'What year was the first Super Bowl played?','1967'),
(463,'n',false,'What year were the first modern Olympics?','1896'),
(464,'n',false,'What year was the Chernobyl disaster?','1986'),
(465,'n',false,'What year did the Nintendo Wii come out?','2006'),
(466,'n',false,'What year did the first Toy Story movie come out?','1995'),
(467,'n',false,'What year did the Titanic movie with Leonardo DiCaprio come out?','1997'),
(468,'n',false,'What year did The Wizard of Oz movie with Judy Garland come out?','1939'),
(469,'n',false,'What year did Jaws come out?','1975'),
(470,'n',false,'What year did the first Jurassic Park movie come out?','1993'),
(471,'n',false,'What year did the original Lion King movie come out?','1994'),
(472,'n',false,'How many Oscars did the 1997 movie Titanic win?','11'),
(473,'n',false,'Thomas Jefferson was which number president?','3'),
(474,'n',false,'Franklin D. Roosevelt was which number president?','32'),
(475,'n',false,'Theodore Roosevelt was which number president?','26'),
(476,'n',false,'Ronald Reagan was which number president?','40'),
(477,'n',false,'Barack Obama was which number president?','44'),
(478,'n',false,'How many seconds are on the NBA shot clock?','24'),
(479,'n',false,'How many personal fouls does it take to foul out of an NBA game?','6'),
(480,'n',false,'How many regular season games does an NBA team play?','82'),
(481,'n',false,'How many regular season games does an NFL team play?','17'),
(482,'n',false,'How many minutes is a quarter in the WNBA?','10'),
(483,'n',false,'How many players does an indoor volleyball team have on the court?','6'),
(484,'n',false,'How many players are on a beach volleyball team at the Olympics?','2'),
(485,'n',false,'How many players does a water polo team have in the pool, with the goalie?','7'),
(486,'n',false,'How many players does a rugby union team have on the field?','15'),
(487,'n',false,'How many players are on a cricket team?','11'),
(488,'n',false,'How many points do you need to win a game of table tennis?','11'),
(489,'n',false,'What was Babe Ruth''s Yankees number?','3'),
(490,'n',false,'What was Derek Jeter''s number?','2'),
(491,'n',false,'What was Mickey Mantle''s retired number?','7'),
(492,'n',false,'How many suspects are in the classic board game Clue?','6'),
(493,'n',false,'How many rooms are in the classic board game Clue?','9'),
(494,'n',false,'How many columns does a Connect 4 board have?','7'),
(495,'n',false,'How many hits does it take to sink every ship in Battleship?','17'),
(496,'n',false,'How many dollars does Boardwalk cost in Monopoly?','400'),
(497,'n',false,'How many dollars does each player start with in Monopoly?','1500'),
(498,'n',false,'How many dollars do you pay to get out of jail in Monopoly?','50'),
(499,'n',false,'How many cards does each player get at the start of Uno?','7'),
(500,'l',false,'What letters are the symbol for copper?','CU'),
(501,'l',false,'What letters are the symbol for tin?','SN'),
(502,'l',false,'What letters are the symbol for mercury?','HG'),
(503,'l',false,'What letter is the symbol for tungsten?','W'),
(504,'l',false,'What''s the capital of Italy?','ROME'),
(505,'l',false,'What''s the capital of Ukraine?','KYIV|KIEV'),
(506,'l',false,'What''s the capital of Qatar?','DOHA'),
(507,'l',false,'Machu Picchu is in what country?','PERU'),
(508,'l',false,'Muscat is the capital of what country?','OMAN'),
(509,'l',false,'Baghdad is the capital of what country?','IRAQ'),
(510,'l',false,'What''s a baby cow?','CALF'),
(511,'l',false,'What''s a baby bear?','CUB'),
(512,'l',false,'What''s a baby deer?','FAWN|CALF'),
(513,'l',false,'What''s a baby horse?','FOAL|COLT'),
(514,'l',false,'What''s a female sheep?','EWE'),
(515,'l',false,'What''s a female chicken?','HEN'),
(516,'l',false,'What''s a male sheep?','RAM|BUCK'),
(517,'l',false,'What''s the name of Dorothy''s dog in The Wizard of Oz?','TOTO'),
(518,'l',false,'What''s the name of the robot WALL-E falls for?','EVE'),
(519,'l',false,'What''s the name of Kanga''s baby in Winnie the Pooh?','ROO'),
(520,'l',false,'Wombats poop cubes. T or F?','T'),
(521,'l',false,'Octopus blood is blue. T or F?','T'),
(522,'l',false,'Polar bears have black skin under their fur. T or F?','T'),
(523,'l',false,'Scotland''s national animal is the unicorn. T or F?','T'),
(524,'l',false,'Australia is wider than the Moon. T or F?','T'),
(525,'l',false,'Nintendo started out making playing cards. T or F?','T'),
(526,'l',false,'Ketchup was once sold as medicine. T or F?','T'),
(527,'l',false,'Walt Disney did the voice of Mickey Mouse himself. T or F?','T'),
(528,'l',false,'A day on Jupiter is shorter than a day on Earth. T or F?','T'),
(529,'l',false,'Norway and Russia share a border. T or F?','T'),
(530,'l',false,'Marie Curie won two Nobel Prizes. T or F?','T'),
(531,'l',false,'Canada has the longest coastline of any country. T or F?','T'),
(532,'l',false,'Bananas are slightly radioactive. T or F?','T'),
(533,'l',false,'Big Ben was first the nickname of the bell, not the tower. T or F?','T'),
(534,'l',false,'Flamingos are born pink. T or F?','F'),
(535,'l',false,'Sharks never get cancer. T or F?','F'),
(536,'l',false,'Lemmings jump off cliffs on purpose in big groups. T or F?','F'),
(537,'l',false,'Summer happens because Earth gets closer to the Sun. T or F?','F'),
(538,'l',false,'The far side of the Moon never gets any sunlight. T or F?','F'),
(539,'l',false,'Window glass slowly flows downward over the years. T or F?','F')
on conflict (id) do update set kind = excluded.kind, personal = excluded.personal, q = excluded.q, a = excluded.a;
