-- Over or Under: server-side game logic for Supabase (Postgres).
-- Safe to re-run: it rebuilds the game schema (active rooms are wiped).
-- Run this file first, then seed.sql (or just run install.sql, which is both).

drop schema if exists ou cascade;
create schema ou;

-- ---------------------------------------------------------------- tables
-- Everything in schema "ou" is private: it is not exposed through the API.
-- Clients can only call the public.ou_* functions at the bottom of this file.

create table ou.questions (
  id           int primary key,
  category     text not null,
  question     text not null,
  answer       numeric not null,
  unit         text,
  source       text,
  fun_fact     text,
  kid_friendly boolean not null default true
);

create table ou.rooms (
  id             uuid primary key default gen_random_uuid(),
  code           text unique not null,
  host_id        uuid,
  phase          text not null default 'lobby',  -- lobby | guess | vote | reveal | leaderboard | final
  settings       jsonb not null,
  match_no       int not null default 0,
  round_no       int not null default 0,
  hot_seat_id    uuid,
  hot_seat_done  uuid[] not null default '{}',
  question_id    int,
  used_questions int[] not null default '{}',
  guess          numeric,
  phase_ends_at  timestamptz,
  result         jsonb,
  final          jsonb,
  version        bigint not null default 0,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

create table ou.players (
  id            uuid primary key default gen_random_uuid(),
  room_id       uuid not null references ou.rooms(id) on delete cascade,
  token         uuid not null,           -- secret, known only to that player's device
  nickname      text not null,
  slot          int not null,            -- picks color + avatar
  score         int not null default 0,
  last_delta    int not null default 0,
  correct_votes int not null default 0,
  wagered       int not null default 0,
  guess_count   int not null default 0,
  err_sum       numeric not null default 0,
  worst_err     numeric,
  exact_count   int not null default 0,
  has_left      boolean not null default false,
  last_seen     timestamptz not null default now(),
  joined_at     timestamptz not null default now(),
  unique (room_id, token)
);
create index on ou.players (room_id);

create table ou.votes (
  room_id   uuid not null references ou.rooms(id) on delete cascade,
  match_no  int not null,
  round_no  int not null,
  player_id uuid not null,
  choice    text not null check (choice in ('over', 'under', 'exact', 'know')),
  answer    numeric,                     -- 'know': they typed the answer in instead of calling over or under
  wager     int not null default 100,
  primary key (room_id, match_no, round_no, player_id)
);

-- The only table clients can see. It holds no game data: just a counter per
-- room that changes whenever the room changes, so Realtime can nudge phones
-- to re-fetch their (sanitized) state.
drop table if exists public.ou_pings;
create table public.ou_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.ou_pings enable row level security;
create policy "anyone can read pings" on public.ou_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.ou_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function ou.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function ou.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function ou.default_settings() returns jsonb language sql immutable as $$
  select jsonb_build_object(
    'rounds', 10,
    'guess_timer', 20,
    'vote_timer', 10,
    'categories', '[]'::jsonb,     -- empty = all categories
    'kid_only', false,
    'double_final', true,
    'wagering', false,
    'auto_advance', true
  )
$$;

-- Validates host-supplied settings; anything invalid falls back to the current value.
create function ou.clean_settings(cur jsonb, new jsonb) returns jsonb
language plpgsql stable as $$
declare
  s jsonb := cur;
  n int;
  cats jsonb;
begin
  if jsonb_typeof(new) is distinct from 'object' then return cur; end if;

  if jsonb_typeof(new->'rounds') = 'number' then
    n := (new->>'rounds')::numeric::int;
    if n in (5, 10, 15, 20, 30) then s := s || jsonb_build_object('rounds', n); end if;
  end if;
  if jsonb_typeof(new->'guess_timer') = 'number' then
    n := (new->>'guess_timer')::numeric::int;
    if n in (10, 15, 20, 30, 45, 60) then s := s || jsonb_build_object('guess_timer', n); end if;
  end if;
  if jsonb_typeof(new->'vote_timer') = 'number' then
    n := (new->>'vote_timer')::numeric::int;
    if n in (5, 10, 15, 20, 30) then s := s || jsonb_build_object('vote_timer', n); end if;
  end if;
  if jsonb_typeof(new->'kid_only') = 'boolean' then s := s || jsonb_build_object('kid_only', new->'kid_only'); end if;
  if jsonb_typeof(new->'double_final') = 'boolean' then s := s || jsonb_build_object('double_final', new->'double_final'); end if;
  if jsonb_typeof(new->'wagering') = 'boolean' then s := s || jsonb_build_object('wagering', new->'wagering'); end if;
  if jsonb_typeof(new->'auto_advance') = 'boolean' then s := s || jsonb_build_object('auto_advance', new->'auto_advance'); end if;
  if jsonb_typeof(new->'categories') = 'array' then
    select coalesce(jsonb_agg(c), '[]'::jsonb) into cats
    from (select distinct category as c from ou.questions
          where category in (select jsonb_array_elements_text(new->'categories'))
          order by 1) x;
    s := s || jsonb_build_object('categories', cats);
  end if;
  return s;
end $$;

create function ou.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update ou.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.ou_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function ou.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';  -- no I or O
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 4);
    exit when not exists (select 1 from ou.rooms where code = c);
  end loop;
  return c;
end $$;

create function ou.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from ou.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

-- Hands the host role to the longest-present connected player.
create function ou.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from ou.players
   where room_id = rid and not has_left and ou.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update ou.rooms set host_id = nh where id = rid; end if;
end $$;

-- ---------------------------------------------------------------- round flow

create function ou.start_round(rid uuid) returns void language plpgsql as $$
declare
  r ou.rooms;
  hs uuid;
  q int;
  cats text[];
  kid boolean;
begin
  select * into r from ou.rooms where id = rid;

  -- Hot Seat: everyone gets a turn before anyone repeats.
  select id into hs from ou.players
   where room_id = rid and not has_left and ou.connected(last_seen) and id <> all (r.hot_seat_done)
   order by random() limit 1;
  if hs is null then
    r.hot_seat_done := '{}';
    select id into hs from ou.players
     where room_id = rid and not has_left and ou.connected(last_seen)
       and (r.hot_seat_id is null or id <> r.hot_seat_id)
     order by random() limit 1;
  end if;
  if hs is null then
    select id into hs from ou.players where room_id = rid and not has_left order by random() limit 1;
  end if;

  -- Question: honor filters, never repeat within the room if avoidable.
  select array_agg(x) into cats from jsonb_array_elements_text(r.settings->'categories') x;
  kid := coalesce((r.settings->>'kid_only')::boolean, false);
  select id into q from ou.questions
   where (cats is null or category = any (cats)) and (not kid or kid_friendly) and id <> all (r.used_questions)
   order by random() limit 1;
  if q is null then
    select id into q from ou.questions
     where (not kid or kid_friendly) and id <> all (r.used_questions) order by random() limit 1;
  end if;
  if q is null then
    r.used_questions := '{}';
    select id into q from ou.questions where (not kid or kid_friendly) order by random() limit 1;
  end if;
  if q is null then raise exception 'No questions are loaded. Run seed.sql.'; end if;

  update ou.players set last_delta = 0 where room_id = rid;
  update ou.rooms set
    round_no = r.round_no + 1,
    hot_seat_id = hs,
    hot_seat_done = r.hot_seat_done || hs,
    question_id = q,
    used_questions = r.used_questions || q,
    guess = null,
    result = null,
    phase = 'guess',
    phase_ends_at = now() + make_interval(secs => (r.settings->>'guess_timer')::int)
  where id = rid;
end $$;

-- Scores the round and moves to the reveal phase.
create function ou.finish_round(rid uuid) returns void language plpgsql as $$
declare
  r ou.rooms;
  q ou.questions;
  mult int := 1;
  wagering boolean;
  exact boolean := false;
  is_year boolean;
  err numeric;
  bonus int := 0;
  correct text;
  v record;
  d int;
  cur int;
  hit boolean;
  votes jsonb := '[]'::jsonb;
begin
  select * into r from ou.rooms where id = rid;
  select * into q from ou.questions where id = r.question_id;
  is_year := q.question ~* '^(in what|which) year';
  wagering := coalesce((r.settings->>'wagering')::boolean, false);
  if coalesce((r.settings->>'double_final')::boolean, false) and r.round_no >= (r.settings->>'rounds')::int then
    mult := 2;
  end if;

  update ou.players set last_delta = 0 where room_id = rid;

  if r.guess is not null then
    exact := (r.guess = q.answer);
    -- Years go by how many years off, not percent (40 years out of 1990 is only 2%).
    -- 50 years counts as 100% off, so within 2 years is "within 5%" and within 5 years is "within 10%".
    if is_year then
      err := abs(r.guess - q.answer) / 50;
    elsif q.answer <> 0 then
      err := abs(r.guess - q.answer) / abs(q.answer);
    elsif exact then
      err := 0;
    end if;
    -- Only the highest applicable Hot Seat bonus is awarded.
    if exact then bonus := 500;
    elsif err is not null and err <= 0.05 then bonus := 300;
    elsif err is not null and err <= 0.10 then bonus := 200;
    end if;
    bonus := bonus * mult;

    update ou.players set
      score = score + bonus,
      last_delta = bonus,
      guess_count = guess_count + 1,
      err_sum = err_sum + coalesce(least(err, 1000), 1000),
      worst_err = greatest(coalesce(worst_err, 0), coalesce(least(err, 1000), 1000)),
      exact_count = exact_count + (case when exact then 1 else 0 end)
    where id = r.hot_seat_id;

    correct := case when exact then 'exact' when q.answer > r.guess then 'over' else 'under' end;
    for v in
      select vt.player_id, vt.choice, vt.wager, vt.answer from ou.votes vt
       where vt.room_id = rid and vt.match_no = r.match_no and vt.round_no = r.round_no
    loop
      select score into cur from ou.players where id = v.player_id;
      if cur is null then continue; end if;
      hit := case when v.choice = 'know' then v.answer = q.answer else v.choice = correct end;
      if v.choice = 'know' then                         -- typed the answer in: big win or a real loss (it can go below zero)
        d := case when hit then 300 else -200 end * mult;
      elsif hit then
        d := v.wager * mult;
      elsif wagering then
        d := -greatest(0, least(v.wager * mult, cur));   -- scores never drop below zero
      else
        d := 0;
      end if;
      update ou.players set
        score = score + d,
        last_delta = d,
        correct_votes = correct_votes + (case when hit then 1 else 0 end),
        wagered = wagered + (case when wagering and v.choice <> 'know' then v.wager * mult else 0 end)
      where id = v.player_id;
      votes := votes || jsonb_build_object(
        'player_id', v.player_id, 'choice', v.choice, 'wager', v.wager,
        'correct', hit, 'delta', d, 'answer', v.answer);
    end loop;
  end if;

  update ou.rooms set
    phase = 'reveal',
    phase_ends_at = case when coalesce((r.settings->>'auto_advance')::boolean, true)
                         then now() + interval '10 seconds' end,
    result = jsonb_build_object(
      'answer', q.answer,
      'unit', q.unit,
      'fun_fact', q.fun_fact,
      'source', q.source,
      'guess', r.guess,
      'no_guess', r.guess is null,
      'exact', exact,
      'pct_off', case when err is null then null else round(err * 100, 1) end,
      'years_off', case when is_year then abs(r.guess - q.answer) end,
      'correct_choice', correct,
      'hot_seat_bonus', bonus,
      'multiplier', mult,
      'votes', votes)
  where id = rid;
end $$;

create function ou.title(k text, t text, blurb text, ids jsonb) returns jsonb language sql immutable as $$
  select case when ids is null or jsonb_array_length(ids) = 0 then null
              else jsonb_build_object('key', k, 'title', t, 'blurb', blurb, 'player_ids', ids) end
$$;

create function ou.finish_game(rid uuid) returns void language plpgsql as $$
declare
  r ou.rooms;
  standings jsonb;
  titles jsonb := '[]'::jsonb;
  t jsonb;
begin
  select * into r from ou.rooms where id = rid;

  select coalesce(jsonb_agg(jsonb_build_object('player_id', id, 'score', score, 'rank', rnk)
                            order by rnk, joined_at), '[]'::jsonb)
    into standings
  from (select id, score, joined_at, rank() over (order by score desc) as rnk
          from ou.players where room_id = rid and not has_left) s;

  -- Ties share a title.
  select ou.title('champion', 'Family Champion', 'Highest overall score', jsonb_agg(id)) into t
    from ou.players where room_id = rid and not has_left
     and score = (select max(score) from ou.players where room_id = rid and not has_left);
  if t is not null then titles := titles || t; end if;

  select ou.title('know_it_all', 'The Know-It-All', 'Closest Hot Seat guesses overall', jsonb_agg(id)) into t
    from ou.players where room_id = rid and not has_left and guess_count > 0
     and err_sum / guess_count = (select min(err_sum / guess_count) from ou.players
                                   where room_id = rid and not has_left and guess_count > 0);
  if t is not null then titles := titles || t; end if;

  select ou.title('psychic', 'Psychic', 'Most correct Over/Under calls', jsonb_agg(id)) into t
    from ou.players where room_id = rid and not has_left and correct_votes > 0
     and correct_votes = (select max(correct_votes) from ou.players where room_id = rid and not has_left);
  if t is not null then titles := titles || t; end if;

  select ou.title('gambler', 'The Gambler', 'Most points wagered', jsonb_agg(id)) into t
    from ou.players where room_id = rid and not has_left and wagered > 0
     and wagered = (select max(wagered) from ou.players where room_id = rid and not has_left);
  if t is not null then titles := titles || t; end if;

  select ou.title('not_even_close', 'Not Even Close', 'Wildest Hot Seat miss', jsonb_agg(id)) into t
    from ou.players where room_id = rid and not has_left and worst_err > 0.10
     and worst_err = (select max(worst_err) from ou.players where room_id = rid and not has_left);
  if t is not null then titles := titles || t; end if;

  select ou.title('lucky_guess', 'Lucky Guess', 'Nailed an exact answer', jsonb_agg(id)) into t
    from ou.players where room_id = rid and not has_left and exact_count > 0;
  if t is not null then titles := titles || t; end if;

  update ou.rooms set
    phase = 'final', phase_ends_at = null,
    final = jsonb_build_object('standings', standings, 'titles', titles)
  where id = rid;
end $$;

-- reveal -> leaderboard -> next round (or final results)
create function ou.advance(rid uuid) returns void language plpgsql as $$
declare
  r ou.rooms;
  auto boolean;
begin
  select * into r from ou.rooms where id = rid;
  auto := coalesce((r.settings->>'auto_advance')::boolean, true);
  if r.phase = 'reveal' then
    update ou.rooms set phase = 'leaderboard',
      phase_ends_at = case when auto then now() + interval '7 seconds' end
    where id = rid;
  elsif r.phase = 'leaderboard' then
    if r.round_no >= (r.settings->>'rounds')::int then
      perform ou.finish_game(rid);
    else
      perform ou.start_round(rid);
    end if;
  end if;
end $$;

-- Timers are enforced here, on the server clock. Any client asking for state
-- triggers the check, so the game moves on even if the host's phone sleeps.
create function ou.tick(rid uuid) returns void language plpgsql as $$
declare
  r ou.rooms;
  host_ok boolean;
  changed boolean := false;
begin
  select * into r from ou.rooms where id = rid;
  if not found then return; end if;
  select exists (select 1 from ou.players
                  where id = r.host_id and not has_left and last_seen > now() - interval '20 seconds')
    into host_ok;
  if host_ok and (r.phase_ends_at is null or now() < r.phase_ends_at) then return; end if;

  select * into r from ou.rooms where id = rid for update;   -- re-check under lock

  select exists (select 1 from ou.players
                  where id = r.host_id and not has_left and last_seen > now() - interval '20 seconds')
    into host_ok;
  if not host_ok then
    perform ou.pick_host(rid);
    if (select host_id from ou.rooms where id = rid) is distinct from r.host_id then changed := true; end if;
  end if;

  if r.phase_ends_at is not null and now() >= r.phase_ends_at then
    if r.phase in ('guess', 'vote') then
      perform ou.finish_round(rid);
      changed := true;
    elsif r.phase in ('reveal', 'leaderboard') then
      perform ou.advance(rid);
      changed := true;
    end if;
  end if;

  if changed then perform ou.bump(rid); end if;
end $$;

-- ---------------------------------------------------------------- state

-- What one player is allowed to see. The correct answer and other players'
-- votes are only included once the round has been revealed.
create function ou.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare
  r ou.rooms;
  q ou.questions;
  out jsonb;
  mv ou.votes;
begin
  select * into r from ou.rooms where id = rid;

  out := jsonb_build_object(
    'now', ou.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', r.id, 'code', r.code, 'phase', r.phase, 'version', r.version,
      'match_no', r.match_no, 'round_no', r.round_no,
      'rounds', (r.settings->>'rounds')::int,
      'settings', r.settings,
      'host_id', r.host_id, 'hot_seat_id', r.hot_seat_id,
      'phase_ends_at', case when r.phase_ends_at is null then null else ou.ms(r.phase_ends_at) end,
      'double_round', coalesce((r.settings->>'double_final')::boolean, false)
                      and r.round_no >= (r.settings->>'rounds')::int and r.phase <> 'lobby'),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'score', p.score,
        'last_delta', p.last_delta, 'connected', ou.connected(p.last_seen),
        'voted', exists (select 1 from ou.votes v where v.room_id = rid and v.match_no = r.match_no
                          and v.round_no = r.round_no and v.player_id = p.id)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from ou.players p where p.room_id = rid and not p.has_left)
  );

  if r.phase = 'lobby' then
    out := out || jsonb_build_object('categories', (
      select coalesce(jsonb_agg(jsonb_build_object('name', category, 'count', n) order by category), '[]'::jsonb)
      from (select category, count(*) as n from ou.questions group by category) c));
  end if;

  if r.phase in ('guess', 'vote', 'reveal', 'leaderboard') then
    select * into q from ou.questions where id = r.question_id;
    out := out || jsonb_build_object('question',
      jsonb_build_object('text', q.question, 'category', q.category, 'unit', q.unit));
  end if;

  if r.phase in ('vote', 'reveal', 'leaderboard') then
    out := out || jsonb_build_object('guess', r.guess);
    select * into mv from ou.votes
     where room_id = rid and match_no = r.match_no and round_no = r.round_no and player_id = pid;
    if found then
      out := out || jsonb_build_object('my_vote', jsonb_build_object('choice', mv.choice, 'wager', mv.wager, 'answer', mv.answer));
    end if;
  end if;

  if r.phase in ('reveal', 'leaderboard') then
    out := out || jsonb_build_object('result', r.result);
  end if;

  if r.phase = 'final' then
    out := out || jsonb_build_object('final', r.final);
  end if;

  return out;
end $$;

-- Looks up room + player from the room code and the player's secret token.
create function ou.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from ou.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That room no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from ou.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this room.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from ou.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from ou.rooms where id = rid for update skip locked;
  if found then update ou.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public API
-- These are the only things a phone can call.

create or replace function public.ou_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ou, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.ou_pings where room_id in
    (select id from ou.rooms where updated_at < now() - interval '12 hours');
  delete from ou.rooms where updated_at < now() - interval '12 hours';

  insert into ou.rooms (code, settings) values (ou.gen_code(), ou.default_settings()) returning id into rid;
  insert into ou.players (room_id, token, nickname, slot)
    values (rid, p_token, ou.clean_nick(rid, p_nickname), 0) returning id into pid;
  update ou.rooms set host_id = pid where id = rid;
  perform ou.bump(rid);
  return ou.state(rid, pid);
end $$;

create or replace function public.ou_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ou, public, pg_temp as $$
declare
  r ou.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into r from ou.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'No game found with that code.'; end if;

  select id into pid from ou.players where room_id = r.id and token = p_token;
  if pid is not null then
    -- Rejoining: same device, same seat, same score.
    update ou.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from ou.players where room_id = r.id and not has_left;
    if n >= 20 then raise exception 'That game is full (20 players).'; end if;
    select min(g) into s from generate_series(0, 19) g
     where g not in (select slot from ou.players where room_id = r.id and not has_left);
    insert into ou.players (room_id, token, nickname, slot)
      values (r.id, p_token, ou.clean_nick(r.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform ou.bump(r.id);
  return ou.state(r.id, pid);
end $$;

-- Polled by every phone: heartbeat + timer check + sanitized state.
create or replace function public.ou_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ou, public, pg_temp as $$
declare a record;
begin
  a := ou.auth(p_code, p_token);
  perform ou.tick(a.rid);
  return ou.state(a.rid, a.pid);
end $$;

create or replace function public.ou_update_settings(p_code text, p_token uuid, p_settings jsonb) returns jsonb
language plpgsql security definer set search_path = ou, public, pg_temp as $$
declare a record; r ou.rooms;
begin
  a := ou.auth(p_code, p_token);
  select * into r from ou.rooms where id = a.rid for update;
  if r.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if r.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update ou.rooms set settings = ou.clean_settings(r.settings, p_settings) where id = a.rid;
  perform ou.bump(a.rid);
  return ou.state(a.rid, a.pid);
end $$;

create or replace function public.ou_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ou, public, pg_temp as $$
declare a record; r ou.rooms; n int;
begin
  a := ou.auth(p_code, p_token);
  select * into r from ou.rooms where id = a.rid for update;
  if r.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if r.phase <> 'lobby' then return ou.state(a.rid, a.pid); end if;
  select count(*) into n from ou.players where room_id = a.rid and not has_left and ou.connected(last_seen);
  if n < 3 then raise exception 'You need at least 3 players to start.'; end if;

  delete from ou.votes where room_id = a.rid;
  update ou.players set score = 0, last_delta = 0, correct_votes = 0, wagered = 0,
    guess_count = 0, err_sum = 0, worst_err = null, exact_count = 0
  where room_id = a.rid;
  update ou.rooms set match_no = match_no + 1, round_no = 0, hot_seat_done = '{}',
    hot_seat_id = null, final = null, result = null where id = a.rid;
  perform ou.start_round(a.rid);
  perform ou.bump(a.rid);
  return ou.state(a.rid, a.pid);
end $$;

create or replace function public.ou_submit_guess(p_code text, p_token uuid, p_guess numeric) returns jsonb
language plpgsql security definer set search_path = ou, public, pg_temp as $$
declare a record; r ou.rooms;
begin
  a := ou.auth(p_code, p_token);
  perform ou.tick(a.rid);
  select * into r from ou.rooms where id = a.rid for update;
  if r.hot_seat_id is distinct from a.pid then raise exception 'You are not in the Hot Seat.'; end if;
  if r.guess is not null then return ou.state(a.rid, a.pid); end if;        -- duplicate submission: first one stands
  if r.phase <> 'guess' then raise exception 'Too late! The guess timer ran out.'; end if;
  if p_guess is null or p_guess < 0 or p_guess > 1e15 then
    raise exception 'Enter a number between 0 and 1,000,000,000,000,000.';
  end if;

  update ou.rooms set guess = p_guess where id = a.rid;
  -- An exact guess goes to the vote like any other, so nobody can tell; calling it "spot on" is one of the choices.
  update ou.rooms set phase = 'vote',
    phase_ends_at = now() + make_interval(secs => (r.settings->>'vote_timer')::int)
  where id = a.rid;
  perform ou.bump(a.rid);
  return ou.state(a.rid, a.pid);
end $$;

create or replace function public.ou_submit_vote(p_code text, p_token uuid, p_choice text, p_wager int default 100)
returns jsonb
language plpgsql security definer set search_path = ou, public, pg_temp as $$
declare a record; r ou.rooms; w int := 100; waiting int;
begin
  a := ou.auth(p_code, p_token);
  perform ou.tick(a.rid);
  select * into r from ou.rooms where id = a.rid for update;
  if r.phase <> 'vote' then raise exception 'Too late! Voting has closed.'; end if;
  if r.hot_seat_id = a.pid then raise exception 'The Hot Seat player does not vote.'; end if;
  if p_choice is null or p_choice not in ('over', 'under', 'exact') then raise exception 'Pick OVER, UNDER or SPOT ON.'; end if;
  if coalesce((r.settings->>'wagering')::boolean, false) and p_wager in (100, 200, 300) then w := p_wager; end if;

  insert into ou.votes (room_id, match_no, round_no, player_id, choice, wager)
    values (a.rid, r.match_no, r.round_no, a.pid, p_choice, w)
    on conflict do nothing;                 -- first vote stands; duplicates are ignored

  select count(*) into waiting from ou.players p
   where p.room_id = a.rid and not p.has_left and ou.connected(p.last_seen) and p.id <> r.hot_seat_id
     and not exists (select 1 from ou.votes v where v.room_id = a.rid and v.match_no = r.match_no
                      and v.round_no = r.round_no and v.player_id = p.id);
  if waiting = 0 then perform ou.finish_round(a.rid); end if;
  perform ou.bump(a.rid);
  return ou.state(a.rid, a.pid);
end $$;

-- Instead of calling over or under: type the answer in. Exactly right is +300, wrong is -200.
create or replace function public.ou_submit_answer(p_code text, p_token uuid, p_answer numeric) returns jsonb
language plpgsql security definer set search_path = ou, public, pg_temp as $$
declare a record; r ou.rooms; waiting int;
begin
  a := ou.auth(p_code, p_token);
  perform ou.tick(a.rid);
  select * into r from ou.rooms where id = a.rid for update;
  if r.phase <> 'vote' then raise exception 'Too late! Voting has closed.'; end if;
  if r.hot_seat_id = a.pid then raise exception 'The Hot Seat player does not vote.'; end if;
  if p_answer is null or p_answer < 0 or p_answer > 1e15 then raise exception 'Type a number first.'; end if;
  if p_answer = r.guess then raise exception 'That is their guess. Tap SPOT ON instead.'; end if;

  insert into ou.votes (room_id, match_no, round_no, player_id, choice, answer)
    values (a.rid, r.match_no, r.round_no, a.pid, 'know', p_answer)
    on conflict do nothing;

  select count(*) into waiting from ou.players p
   where p.room_id = a.rid and not p.has_left and ou.connected(p.last_seen) and p.id <> r.hot_seat_id
     and not exists (select 1 from ou.votes v where v.room_id = a.rid and v.match_no = r.match_no
                      and v.round_no = r.round_no and v.player_id = p.id);
  if waiting = 0 then perform ou.finish_round(a.rid); end if;
  perform ou.bump(a.rid);
  return ou.state(a.rid, a.pid);
end $$;

-- Host skips ahead from the reveal or leaderboard screen (manual advance, or impatience).
create or replace function public.ou_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ou, public, pg_temp as $$
declare a record; r ou.rooms;
begin
  a := ou.auth(p_code, p_token);
  select * into r from ou.rooms where id = a.rid for update;
  if r.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if r.phase in ('reveal', 'leaderboard') then
    perform ou.advance(a.rid);
    perform ou.bump(a.rid);
  end if;
  return ou.state(a.rid, a.pid);
end $$;

-- Back to the lobby with everyone still in the room.
create or replace function public.ou_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ou, public, pg_temp as $$
declare a record; r ou.rooms;
begin
  a := ou.auth(p_code, p_token);
  select * into r from ou.rooms where id = a.rid for update;
  if r.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if r.phase <> 'lobby' then
    update ou.players set score = 0, last_delta = 0 where room_id = a.rid;
    update ou.rooms set phase = 'lobby', phase_ends_at = null, round_no = 0, hot_seat_id = null,
      question_id = null, guess = null, result = null, final = null where id = a.rid;
    perform ou.bump(a.rid);
  end if;
  return ou.state(a.rid, a.pid);
end $$;

create or replace function public.ou_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = ou, public, pg_temp as $$
declare a record; r ou.rooms;
begin
  a := ou.auth(p_code, p_token);
  select * into r from ou.rooms where id = a.rid for update;
  update ou.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if r.host_id = a.pid then perform ou.pick_host(a.rid); end if;
  perform ou.bump(a.rid);
end $$;

-- No room codes on screen: the page asks "is there a lobby open right now?" and joins it.
-- The open lobby is the newest room that still has someone connected.
create or replace function public.ou_current_lobby() returns jsonb
language sql stable security definer set search_path = ou, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from ou.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from ou.players where room_id = r.id and not has_left))
  from ou.rooms r
  where exists (select 1 from ou.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema ou from anon, authenticated;
    grant select on public.ou_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'ou\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

-- Generated by scripts/build-seed.mjs from supabase/over-or-under/questions.json. Do not edit by hand.
insert into ou.questions (id, category, question, answer, unit, source, fun_fact, kid_friendly) values
(1, 'Animals', 'How many legs does a lobster have, counting its claws?', 10, 'legs', 'Encyclopaedia Britannica, ''Decapod''', 'Lobsters are decapods, which literally means ''ten feet''.', true),
(2, 'Animals', 'How many hearts does an octopus have?', 3, 'hearts', 'Smithsonian National Zoo', 'Two pump blood through the gills and one pumps it to the rest of the body.', true),
(3, 'Animals', 'How many bones are in a giraffe''s neck?', 7, 'bones', 'San Diego Zoo Wildlife Alliance', 'That is the same number as in a human neck. Each one can be about 10 inches long.', true),
(4, 'Animals', 'How many compartments does a cow''s stomach have?', 4, 'compartments', 'Encyclopaedia Britannica, ''Ruminant''', 'They are the rumen, reticulum, omasum and abomasum.', true),
(5, 'Animals', 'How many teeth does an adult dog have?', 42, 'teeth', 'American Kennel Club', 'Puppies start with only 28 baby teeth.', true),
(6, 'Animals', 'How many teeth does an adult cat have?', 30, 'teeth', 'Cornell Feline Health Center', null, true),
(7, 'Animals', 'How many eyes does a honeybee have?', 5, 'eyes', 'Encyclopaedia Britannica, ''Honeybee''', 'Two large compound eyes plus three tiny simple eyes on top of the head.', true),
(8, 'Animals', 'About how many months is an African elephant pregnant?', 22, 'months', 'World Wildlife Fund', 'It is the longest pregnancy of any land mammal.', true),
(9, 'Animals', 'How many toes does an ostrich have on each foot?', 2, 'toes', 'San Diego Zoo Wildlife Alliance', 'It is the only bird with two toes per foot.', true),
(10, 'Animals', 'How many wings does a bee have?', 4, 'wings', 'Encyclopaedia Britannica, ''Bee''', 'The front and back wings hook together in flight, so they look like two.', true),
(11, 'Animals', 'How many chromosomes does a dog have?', 78, 'chromosomes', 'National Human Genome Research Institute', 'Humans have just 46.', true),
(12, 'Animals', 'How many toes does a typical cat have in total?', 18, 'toes', 'Cornell Feline Health Center', 'Five on each front paw and four on each back paw.', true),
(13, 'Animals', 'How many eyelids does a camel have on each eye?', 3, 'eyelids', 'San Diego Zoo Wildlife Alliance', 'The third is a thin lid that wipes sand away like a windshield wiper.', true),
(14, 'Animals', 'How old, in years, was Creme Puff, the oldest cat ever recorded?', 38, 'years', 'Guinness World Records', 'She lived in Austin, Texas, from 1967 to 2005.', true),
(15, 'Animals', 'How many legs does a scorpion have?', 8, 'legs', 'Encyclopaedia Britannica, ''Scorpion''', 'Scorpions are arachnids, like spiders. The pincers are not legs.', true),
(16, 'Animals', 'How many toes does a rhinoceros have on each foot?', 3, 'toes', 'International Rhino Foundation', null, true),
(17, 'Animals', 'How many days does a chicken egg take to hatch?', 21, 'days', 'University of Illinois Extension', null, true),
(18, 'Animals', 'How many species of bear are alive today?', 8, 'species', 'IUCN Bear Specialist Group', 'Including the giant panda, which really is a bear.', true),
(19, 'Animals', 'How many living species of elephant are recognized?', 3, 'species', 'IUCN Red List', 'African savanna, African forest and Asian.', true),
(20, 'Animals', 'What is the fastest recorded dive of a peregrine falcon, in miles per hour?', 242, 'mph', 'Guinness World Records', 'It is the fastest animal on Earth.', true),
(21, 'Animals', 'How many teeth does an adult pig have?', 44, 'teeth', 'Merck Veterinary Manual', null, true),
(22, 'Animals', 'How many gill slits do most sharks have on each side?', 5, 'gill slits', 'Florida Museum of Natural History', 'A few unusual species have six or seven.', true),
(23, 'Animals', 'How many species of rhinoceros are alive today?', 5, 'species', 'International Rhino Foundation', 'White, black, greater one-horned, Javan and Sumatran.', true),
(24, 'Animals', 'How many species of sea turtle are there?', 7, 'species', 'NOAA Fisheries', null, true),
(25, 'Animals', 'How many species of flamingo are there?', 6, 'species', 'Encyclopaedia Britannica, ''Flamingo''', 'Their pink color comes from pigments in the food they eat.', true),
(26, 'Geography', 'How many countries are in Africa, counting UN member states?', 54, 'countries', 'United Nations', null, true),
(27, 'Geography', 'How tall is Mount Everest, to the nearest meter?', 8849, 'meters', 'Nepal and China joint survey, 2020', 'The official 2020 figure is 8,848.86 meters.', true),
(28, 'Geography', 'How many time zones does Russia span?', 11, 'time zones', 'Encyclopaedia Britannica, ''Russia''', null, true),
(29, 'Geography', 'How many countries share a land border with Germany?', 9, 'countries', 'CIA World Factbook', null, true),
(30, 'Geography', 'How many countries share a land border with China?', 14, 'countries', 'CIA World Factbook', 'It is tied with Russia for the most neighbors.', true),
(31, 'Geography', 'How many provinces does Canada have, not counting territories?', 10, 'provinces', 'Government of Canada', 'There are also three territories.', true),
(32, 'Geography', 'How many member states does the United Nations have?', 193, 'member states', 'United Nations', 'South Sudan became the 193rd in 2011.', true),
(33, 'Geography', 'How many emirates make up the United Arab Emirates?', 7, 'emirates', 'Government of the UAE', null, true),
(34, 'Geography', 'How many other U.S. states border Tennessee?', 8, 'states', 'U.S. Census Bureau', 'It is tied with Missouri for the most.', true),
(35, 'Geography', 'How many independent countries are in South America?', 12, 'countries', 'United Nations', null, true),
(36, 'Geography', 'How tall is the Eiffel Tower including its antennas, in meters?', 330, 'meters', 'Societe d''Exploitation de la Tour Eiffel', 'A new antenna added 6 meters in 2022.', true),
(37, 'Geography', 'How tall is the Burj Khalifa in Dubai, in meters?', 828, 'meters', 'Council on Tall Buildings and Urban Habitat', 'It has been the world''s tallest building since 2010.', true),
(38, 'Geography', 'How many counties does Texas have?', 254, 'counties', 'Texas Association of Counties', 'That is more than any other U.S. state.', true),
(39, 'Geography', 'How many stars are on the flag of the European Union?', 12, 'stars', 'European Union', 'The number has never depended on how many members there are.', true),
(40, 'Geography', 'How many countries does the equator pass through?', 13, 'countries', 'National Geographic', null, true),
(41, 'Geography', 'How many cantons does Switzerland have?', 26, 'cantons', 'Swiss Federal Chancellery', null, true),
(42, 'Geography', 'How many states does Mexico have, not counting Mexico City?', 31, 'states', 'Government of Mexico (INEGI)', null, true),
(43, 'Geography', 'How tall is the Statue of Liberty from the ground to the tip of the torch, in feet?', 305, 'feet', 'U.S. National Park Service', null, true),
(44, 'Geography', 'How long is the main span of the Golden Gate Bridge, in feet?', 4200, 'feet', 'Golden Gate Bridge Highway and Transportation District', 'It was the longest suspension span in the world when it opened in 1937.', true),
(45, 'Geography', 'How many countries share a border with Brazil?', 10, 'countries', 'CIA World Factbook', 'Every South American country except Chile and Ecuador.', true),
(46, 'Geography', 'How tall is Denali, North America''s highest peak, in feet?', 20310, 'feet', 'U.S. Geological Survey, 2015', null, true),
(47, 'Geography', 'How many prefectures does Japan have?', 47, 'prefectures', 'Government of Japan', null, true),
(48, 'Geography', 'How tall is Mount Kilimanjaro, in meters?', 5895, 'meters', 'Tanzania National Parks', 'It is the tallest free-standing mountain in the world.', true),
(49, 'Geography', 'How long is the Great Wall of China in kilometers, according to China''s official 2012 survey?', 21196, 'km', 'China State Administration of Cultural Heritage, 2012', 'That counts every section built over about 2,000 years.', true),
(50, 'Geography', 'How tall is Angel Falls in Venezuela, the world''s highest waterfall, in meters?', 979, 'meters', 'Encyclopaedia Britannica, ''Angel Falls''', null, true),
(51, 'Food', 'How many calories are in one gram of fat?', 9, 'calories', 'U.S. Department of Agriculture', 'Protein and carbohydrates have only 4 per gram.', true),
(52, 'Food', 'How many teaspoons are in a tablespoon?', 3, 'teaspoons', 'U.S. National Institute of Standards and Technology', null, true),
(53, 'Food', 'How many tablespoons are in a U.S. cup?', 16, 'tablespoons', 'U.S. National Institute of Standards and Technology', null, true),
(54, 'Food', 'How many cups are in a U.S. gallon?', 16, 'cups', 'U.S. National Institute of Standards and Technology', null, true),
(55, 'Food', 'How many herbs and spices are in KFC''s Original Recipe?', 11, 'herbs and spices', 'KFC', null, true),
(56, 'Food', 'How many ''varieties'' does the Heinz label famously advertise?', 57, 'varieties', 'Kraft Heinz', 'The company already sold more than 60 products when the slogan started in 1896.', true),
(57, 'Food', 'How many flavors is Baskin-Robbins famous for?', 31, 'flavors', 'Baskin-Robbins', 'One for every day of the month.', true),
(58, 'Food', 'In what year was Coca-Cola invented?', 1886, null, 'The Coca-Cola Company', 'Pharmacist John Pemberton first sold it in Atlanta for five cents a glass.', true),
(59, 'Food', 'In what year was the Oreo cookie introduced?', 1912, null, 'Mondelez International', null, true),
(60, 'Food', 'In what year were M&M''s first sold?', 1941, null, 'Mars, Incorporated', null, true),
(61, 'Food', 'How many items are in a baker''s dozen?', 13, 'items', 'Merriam-Webster', null, true),
(62, 'Food', 'In what year was the Twinkie invented?', 1930, null, 'Hostess Brands', 'The original filling was banana cream.', true),
(63, 'Food', 'How many ingredients did Germany''s original 1516 beer purity law allow?', 3, 'ingredients', 'Encyclopaedia Britannica, ''Reinheitsgebot''', 'Water, barley and hops. Yeast had not been discovered yet.', false),
(64, 'Food', 'How many milliliters are in a standard bottle of wine?', 750, 'ml', 'U.S. Alcohol and Tobacco Tax and Trade Bureau', null, false),
(65, 'Food', 'In what year was SPAM introduced?', 1937, null, 'Hormel Foods', null, true),
(66, 'Food', 'How many flavors are blended into Dr Pepper?', 23, 'flavors', 'Keurig Dr Pepper', null, true),
(67, 'Food', 'How many calories are in one gram of alcohol?', 7, 'calories', 'U.S. National Institutes of Health', null, false),
(68, 'Food', 'How old was Frank Epperson when he accidentally invented the Popsicle?', 11, 'years old', 'Popsicle (Unilever)', 'He left a cup of soda with a stirring stick outside on a cold night in 1905.', true),
(69, 'Food', 'To what internal temperature, in degrees Fahrenheit, does the USDA say chicken should be cooked?', 165, 'degrees F', 'U.S. Department of Agriculture', null, true),
(70, 'Food', 'In what year was the Hershey''s milk chocolate bar introduced?', 1900, null, 'The Hershey Company', null, true),
(71, 'Food', 'In what year was Starbucks founded?', 1971, null, 'Starbucks Corporation', 'The first store opened at Seattle''s Pike Place Market.', true),
(72, 'Food', 'In what year was the Big Mac first sold?', 1967, null, 'McDonald''s Corporation', 'It was created by a franchise owner near Pittsburgh and cost 45 cents.', true),
(73, 'Food', 'What is the highest number of Michelin stars a restaurant can earn?', 3, 'stars', 'Michelin Guide', null, true),
(74, 'Food', 'How many calories are in one gram of protein?', 4, 'calories', 'U.S. Department of Agriculture', null, true),
(75, 'Food', 'How many fingers are in a standard Kit Kat bar?', 4, 'fingers', 'Nestle', null, true),
(76, 'Sports', 'How long is a marathon in miles, to one decimal place?', 26.2, 'miles', 'World Athletics', 'The exact distance is 42.195 kilometers.', true),
(77, 'Sports', 'How many double stitches are on a Major League baseball?', 108, 'stitches', 'Major League Baseball', 'Each ball is still stitched by hand.', true),
(78, 'Sports', 'What is the maximum break in snooker?', 147, 'points', 'World Snooker Tour', null, true),
(79, 'Sports', 'What is a perfect score in ten-pin bowling?', 300, 'points', 'United States Bowling Congress', 'It takes twelve strikes in a row.', true),
(80, 'Sports', 'How many feet is it from the pitcher''s rubber to home plate in Major League Baseball, to one decimal place?', 60.5, 'feet', 'Official Baseball Rules', null, true),
(81, 'Sports', 'In what year were the first modern Olympic Games held?', 1896, null, 'International Olympic Committee', 'They took place in Athens, Greece.', true),
(82, 'Sports', 'In what year was the first Super Bowl played?', 1967, null, 'National Football League', 'Green Bay beat Kansas City 35-10.', true),
(83, 'Sports', 'In what year was the first FIFA World Cup held?', 1930, null, 'FIFA', 'Uruguay hosted it and won it.', true),
(84, 'Sports', 'How many Olympic medals did swimmer Michael Phelps win in his career?', 28, 'medals', 'International Olympic Committee', 'Of those, 23 were gold.', true),
(85, 'Sports', 'What is Usain Bolt''s 100-meter world record, in seconds?', 9.58, 'seconds', 'World Athletics', 'He set it in Berlin in 2009.', true),
(86, 'Sports', 'How many points did Wilt Chamberlain score in his record-setting NBA game in 1962?', 100, 'points', 'National Basketball Association', null, true),
(87, 'Sports', 'How many consecutive games did Cal Ripken Jr. play to set baseball''s record?', 2632, 'games', 'Major League Baseball', 'The streak ran from 1982 to 1998.', true),
(88, 'Sports', 'How many games long was Joe DiMaggio''s record hitting streak in 1941?', 56, 'games', 'National Baseball Hall of Fame', null, true),
(89, 'Sports', 'How many regular-season games does each Major League Baseball team play?', 162, 'games', 'Major League Baseball', null, true),
(90, 'Sports', 'How many regular-season games does each NBA team play?', 82, 'games', 'National Basketball Association', null, true),
(91, 'Sports', 'How many players does a rugby union team have on the field?', 15, 'players', 'World Rugby', null, true),
(92, 'Sports', 'In what year was the first Tour de France held?', 1903, null, 'Amaury Sport Organisation', null, true),
(93, 'Sports', 'How long is an Olympic swimming pool, in meters?', 50, 'meters', 'World Aquatics', null, true),
(94, 'Sports', 'What is the highest possible score with three darts?', 180, 'points', 'Professional Darts Corporation', 'Three triple 20s.', true),
(95, 'Sports', 'What is the diameter of a golf hole in inches, to two decimal places?', 4.25, 'inches', 'The R&A and USGA Rules of Golf', null, true),
(96, 'Sports', 'What uniform number did Jackie Robinson wear, now retired across Major League Baseball?', 42, null, 'Major League Baseball', null, true),
(97, 'Sports', 'How many career home runs did Hank Aaron hit?', 755, 'home runs', 'National Baseball Hall of Fame', null, true),
(98, 'Sports', 'How many laps is the Indianapolis 500?', 200, 'laps', 'Indianapolis Motor Speedway', 'Each lap is 2.5 miles.', true),
(99, 'Sports', 'In what year was the first Wimbledon tennis championship held?', 1877, null, 'All England Lawn Tennis Club', null, true),
(100, 'Sports', 'How many events are in a decathlon?', 10, 'events', 'World Athletics', null, true),
(101, 'Science', 'How many elements are on the periodic table?', 118, 'elements', 'International Union of Pure and Applied Chemistry', null, true),
(102, 'Science', 'What is the speed of light in kilometers per second, to the nearest whole number?', 299792, 'km/s', 'U.S. National Institute of Standards and Technology', null, true),
(103, 'Science', 'At what temperature does water boil at sea level, in degrees Fahrenheit?', 212, 'degrees F', 'U.S. National Institute of Standards and Technology', null, true),
(104, 'Science', 'What is the atomic number of gold?', 79, null, 'Royal Society of Chemistry', null, true),
(105, 'Science', 'How many moons does Mars have?', 2, 'moons', 'NASA', 'They are named Phobos and Deimos.', true),
(106, 'Science', 'About how many seconds does sunlight take to reach Earth?', 499, 'seconds', 'NASA', 'That is about 8 minutes and 19 seconds.', true),
(107, 'Science', 'How old is the universe in billions of years, to one decimal place?', 13.8, 'billion years', 'NASA / ESA Planck mission', null, true),
(108, 'Science', 'What is the speed of sound in air at 20 degrees Celsius, in meters per second?', 343, 'm/s', 'Encyclopaedia Britannica, ''Speed of sound''', null, true),
(109, 'Science', 'What is Earth''s diameter at the equator, to the nearest kilometer?', 12756, 'km', 'NASA Earth Fact Sheet', null, true),
(110, 'Science', 'What is the average distance from Earth to the Moon, in kilometers?', 384400, 'km', 'NASA', 'All the other planets could fit side by side in that gap.', true),
(111, 'Science', 'In what year was Pluto reclassified as a dwarf planet?', 2006, null, 'International Astronomical Union', null, true),
(112, 'Science', 'In what year did Watson and Crick publish the structure of DNA?', 1953, null, 'Nature, 25 April 1953', null, true),
(113, 'Science', 'How many Earth days long is a year on Mars?', 687, 'days', 'NASA', null, true),
(114, 'Science', 'How many people have walked on the Moon?', 12, 'people', 'NASA', 'All were Apollo astronauts between 1969 and 1972.', true),
(115, 'Science', 'In what year did Mendeleev publish his periodic table?', 1869, null, 'Royal Society of Chemistry', null, true),
(116, 'Science', 'How many hydrogen atoms are in one molecule of glucose?', 12, 'atoms', 'PubChem, U.S. National Library of Medicine', 'The formula is C6H12O6.', true),
(117, 'Science', 'How many zeros are in a googol?', 100, 'zeros', 'Encyclopaedia Britannica, ''Googol''', 'The name was made up by a nine-year-old in 1920.', true),
(118, 'Science', 'How many base units are in the International System of Units (SI)?', 7, 'units', 'International Bureau of Weights and Measures', null, true),
(119, 'Science', 'In what year was Sputnik, the first artificial satellite, launched?', 1957, null, 'NASA', null, true),
(120, 'Science', 'In what year was the Hubble Space Telescope launched?', 1990, null, 'NASA', null, true),
(121, 'Science', 'In what year was the Voyager 1 space probe launched?', 1977, null, 'NASA Jet Propulsion Laboratory', 'It is the most distant human-made object.', true),
(122, 'Science', 'What does diamond score on the Mohs hardness scale?', 10, null, 'Gemological Institute of America', null, true),
(123, 'Science', 'What is the atomic number of uranium?', 92, null, 'Royal Society of Chemistry', null, true),
(124, 'Science', 'In what year was Dolly the sheep, the first cloned mammal, born?', 1996, null, 'Roslin Institute, University of Edinburgh', null, true),
(125, 'Science', 'What is the tilt of Earth''s axis in degrees, to one decimal place?', 23.4, 'degrees', 'NASA Earth Fact Sheet', 'That tilt is the reason we have seasons.', true),
(126, 'History', 'In what year was the Magna Carta sealed?', 1215, null, 'British Library', null, true),
(127, 'History', 'In what year was the Battle of Hastings?', 1066, null, 'English Heritage', null, true),
(128, 'History', 'In what year did the Titanic sink?', 1912, null, 'Encyclopaedia Britannica, ''Titanic''', null, true),
(129, 'History', 'In what year did the Berlin Wall fall?', 1989, null, 'Encyclopaedia Britannica, ''Berlin Wall''', null, true),
(130, 'History', 'In what year did the Mayflower arrive in America?', 1620, null, 'Plimoth Patuxet Museums', null, true),
(131, 'History', 'In what year was the U.S. Constitution signed?', 1787, null, 'U.S. National Archives', null, true),
(132, 'History', 'How many wives did King Henry VIII have?', 6, 'wives', 'Historic Royal Palaces', null, true),
(133, 'History', 'How many years did the Hundred Years'' War actually last?', 116, 'years', 'Encyclopaedia Britannica, ''Hundred Years War''', 'It ran from 1337 to 1453.', true),
(134, 'History', 'How many amendments does the U.S. Constitution have?', 27, 'amendments', 'U.S. National Archives', 'The 27th was proposed in 1789 and ratified in 1992.', true),
(135, 'History', 'How many people signed the U.S. Declaration of Independence?', 56, 'signers', 'U.S. National Archives', null, true),
(136, 'History', 'In what year was the Great Fire of London?', 1666, null, 'Museum of London', null, true),
(137, 'History', 'How many seconds did the Wright brothers'' first powered flight last?', 12, 'seconds', 'Smithsonian National Air and Space Museum', 'It covered 120 feet, shorter than the wingspan of a 747.', true),
(138, 'History', 'In what year did the Western Roman Empire fall?', 476, null, 'Encyclopaedia Britannica, ''Roman Empire''', null, true),
(139, 'History', 'How many full years did Queen Victoria reign?', 63, 'years', 'The Royal Household', null, true),
(140, 'History', 'In what year did the 19th Amendment give American women the right to vote?', 1920, null, 'U.S. National Archives', null, true),
(141, 'History', 'How many lifeboats did the Titanic carry?', 20, 'lifeboats', 'Encyclopaedia Britannica, ''Titanic''', 'That was enough for about half the people on board.', true),
(142, 'History', 'In what year did Alexander Graham Bell patent the telephone?', 1876, null, 'U.S. Library of Congress', null, true),
(143, 'History', 'How many million dollars did the United States pay Russia for Alaska in 1867?', 7.2, 'million dollars', 'U.S. Department of State, Office of the Historian', 'That worked out to about two cents an acre.', true),
(144, 'History', 'In what year did the Soviet Union dissolve?', 1991, null, 'Encyclopaedia Britannica, ''Soviet Union''', null, true),
(145, 'History', 'In what year did Constantinople fall to the Ottoman Empire?', 1453, null, 'Encyclopaedia Britannica, ''Fall of Constantinople''', null, true),
(146, 'History', 'In what year was the Statue of Liberty dedicated?', 1886, null, 'U.S. National Park Service', null, true),
(147, 'History', 'In what year did the Panama Canal open?', 1914, null, 'Panama Canal Authority', null, true),
(148, 'History', 'In what year AD did Mount Vesuvius bury Pompeii?', 79, null, 'Encyclopaedia Britannica, ''Pompeii''', null, true),
(149, 'History', 'How many Apollo missions landed people on the Moon?', 6, 'missions', 'NASA', 'Apollo 11, 12, 14, 15, 16 and 17.', true),
(150, 'History', 'In what year did the French Revolution begin?', 1789, null, 'Encyclopaedia Britannica, ''French Revolution''', null, true),
(151, 'Movies and television', 'How many Dalmatians are in the title of Disney''s classic film?', 101, 'Dalmatians', 'Walt Disney Studios', null, true),
(152, 'Movies and television', 'In what year was the first Star Wars film released?', 1977, null, 'Lucasfilm', null, true),
(153, 'Movies and television', 'How many Academy Awards did Titanic (1997) win?', 11, 'Oscars', 'Academy of Motion Picture Arts and Sciences', 'It shares the record with Ben-Hur and The Return of the King.', true),
(154, 'Movies and television', 'How many episodes of Friends were made?', 236, 'episodes', 'Warner Bros. Television', null, true),
(155, 'Movies and television', 'How many Harry Potter films are in the main series?', 8, 'films', 'Warner Bros. Pictures', 'The seventh book was split into two films.', true),
(156, 'Movies and television', 'In what year was Toy Story released?', 1995, null, 'Pixar Animation Studios', 'It was the first fully computer-animated feature film.', true),
(157, 'Movies and television', 'How many seasons of Seinfeld were made?', 9, 'seasons', 'NBC', null, true),
(158, 'Movies and television', 'In what year was Jaws released?', 1975, null, 'Universal Pictures', null, true),
(159, 'Movies and television', 'In what year was The Wizard of Oz released?', 1939, null, 'Library of Congress National Film Registry', null, true),
(160, 'Movies and television', 'In what year was Snow White and the Seven Dwarfs released?', 1937, null, 'Walt Disney Animation Studios', 'It was Disney''s first full-length animated feature.', true),
(161, 'Movies and television', 'How many minutes long is The Godfather?', 175, 'minutes', 'Paramount Pictures', null, false),
(162, 'Movies and television', 'How many competitive Academy Awards did Walt Disney win?', 22, 'Oscars', 'Academy of Motion Picture Arts and Sciences', 'That is the most of any person.', true),
(163, 'Movies and television', 'How many episodes of Game of Thrones were made?', 73, 'episodes', 'HBO', null, false),
(164, 'Movies and television', 'How many episodes of the U.S. version of The Office were made?', 201, 'episodes', 'NBC', null, true),
(165, 'Movies and television', 'How many episodes of Breaking Bad were made?', 62, 'episodes', 'AMC', null, false),
(166, 'Movies and television', 'How fast, in miles per hour, must the DeLorean go to time travel in Back to the Future?', 88, 'mph', 'Universal Pictures', null, true),
(167, 'Movies and television', 'In what year was E.T. the Extra-Terrestrial released?', 1982, null, 'Universal Pictures', null, true),
(168, 'Movies and television', 'In what year did The Simpsons premiere as its own series?', 1989, null, 'Fox Broadcasting Company', null, true),
(169, 'Movies and television', 'In what year did Sesame Street first air?', 1969, null, 'Sesame Workshop', null, true),
(170, 'Movies and television', 'In what year was Jurassic Park released?', 1993, null, 'Universal Pictures', null, true),
(171, 'Movies and television', 'How many Infinity Stones are in the Marvel films?', 6, 'stones', 'Marvel Studios', null, true),
(172, 'Movies and television', 'How many contestants start the games in the first season of Squid Game?', 456, 'contestants', 'Netflix', null, false),
(173, 'Movies and television', 'What racing number does Herbie the Love Bug wear?', 53, null, 'Walt Disney Studios', null, true),
(174, 'Movies and television', 'In what year did Doctor Who first air?', 1963, null, 'BBC', null, true),
(175, 'Movies and television', 'In what year was Disney''s animated The Lion King released?', 1994, null, 'Walt Disney Animation Studios', null, true),
(176, 'Human body', 'How many bones are in the adult human body?', 206, 'bones', 'Encyclopaedia Britannica, ''Human skeleton''', 'Babies are born with many more, which fuse together as they grow.', true),
(177, 'Human body', 'How many teeth does an adult human have, including wisdom teeth?', 32, 'teeth', 'American Dental Association', null, true),
(178, 'Human body', 'How many baby teeth do children have?', 20, 'teeth', 'American Dental Association', null, true),
(179, 'Human body', 'How many chromosomes are in a typical human cell?', 46, 'chromosomes', 'National Human Genome Research Institute', null, true),
(180, 'Human body', 'How many ribs does a typical person have?', 24, 'ribs', 'Encyclopaedia Britannica, ''Rib''', null, true),
(181, 'Human body', 'How many bones are in one human hand, including the wrist?', 27, 'bones', 'American Society for Surgery of the Hand', null, true),
(182, 'Human body', 'How many bones are in one human foot?', 26, 'bones', 'American Academy of Orthopaedic Surgeons', 'Your two feet hold about a quarter of all your bones.', true),
(183, 'Human body', 'How many vertebrae is a person born with, including those that later fuse?', 33, 'vertebrae', 'American Association of Neurological Surgeons', null, true),
(184, 'Human body', 'What is the traditional ''normal'' human body temperature, in degrees Fahrenheit?', 98.6, 'degrees F', 'U.S. National Library of Medicine', null, true),
(185, 'Human body', 'How many lobes do the two human lungs have in total?', 5, 'lobes', 'American Lung Association', 'Three on the right and two on the left, leaving room for the heart.', true),
(186, 'Human body', 'How many pairs of cranial nerves do humans have?', 12, 'pairs', 'U.S. National Library of Medicine', null, true),
(187, 'Human body', 'How many bones make up the human skull?', 22, 'bones', 'Encyclopaedia Britannica, ''Skull''', null, true),
(188, 'Human body', 'How many tiny bones are inside each human ear?', 3, 'bones', 'U.S. National Institute on Deafness and Other Communication Disorders', 'One of them, the stapes, is the smallest bone in the body.', true),
(189, 'Human body', 'How many main blood types are there, counting positive and negative?', 8, 'blood types', 'American Red Cross', null, true),
(190, 'Human body', 'How many finger and thumb bones (phalanges) are in one hand?', 14, 'bones', 'American Society for Surgery of the Hand', null, true),
(191, 'Human body', 'How many amino acids are essential for adults to get from food?', 9, 'amino acids', 'U.S. National Library of Medicine', null, true),
(192, 'Human body', 'How many pairs of spinal nerves do humans have?', 31, 'pairs', 'U.S. National Library of Medicine', null, true),
(193, 'Human body', 'How many small bones are in each human wrist?', 8, 'bones', 'American Society for Surgery of the Hand', null, true),
(194, 'Human body', 'How many weeks long is a typical full-term pregnancy?', 40, 'weeks', 'American College of Obstetricians and Gynecologists', null, true),
(195, 'Human body', 'How many bones are in the human face?', 14, 'bones', 'Encyclopaedia Britannica, ''Skull''', null, true),
(196, 'Human body', 'How many valves does the human heart have?', 4, 'valves', 'American Heart Association', null, true),
(197, 'Human body', 'What is the normal pH of human blood, to one decimal place?', 7.4, null, 'U.S. National Library of Medicine', null, true),
(198, 'Human body', 'How many thoracic vertebrae (the ones attached to ribs) do humans have?', 12, 'vertebrae', 'American Association of Neurological Surgeons', null, true),
(199, 'Human body', 'How many wisdom teeth do most adults develop?', 4, 'teeth', 'American Dental Association', null, true),
(200, 'Human body', 'How many different amino acids build human proteins?', 20, 'amino acids', 'National Human Genome Research Institute', null, true),
(201, 'Everyday objects', 'How many keys are on a standard piano?', 88, 'keys', 'Steinway & Sons', null, true),
(202, 'Everyday objects', 'How many colored stickers are on a standard Rubik''s Cube?', 54, 'stickers', 'Rubik''s Brand', null, true),
(203, 'Everyday objects', 'How many sheets of paper are in a ream?', 500, 'sheets', 'Merriam-Webster', null, true),
(204, 'Everyday objects', 'How many dots are on a standard six-sided die?', 21, 'dots', 'Encyclopaedia Britannica, ''Dice''', 'Opposite sides always add up to seven.', true),
(205, 'Everyday objects', 'How many keys are on a standard full-size U.S. computer keyboard?', 104, 'keys', 'Microsoft hardware documentation', null, true),
(206, 'Everyday objects', 'How many tiles are in a standard double-six set of dominoes?', 28, 'tiles', 'Encyclopaedia Britannica, ''Dominoes''', null, true),
(207, 'Everyday objects', 'How many letter tiles are in an English Scrabble set?', 100, 'tiles', 'Hasbro', 'Two of them are blank.', true),
(208, 'Everyday objects', 'How many spaces are on a Monopoly board?', 40, 'spaces', 'Hasbro', null, true),
(209, 'Everyday objects', 'How many feet are in a mile?', 5280, 'feet', 'U.S. National Institute of Standards and Technology', null, true),
(210, 'Everyday objects', 'How many ridges are on the edge of a U.S. dime?', 118, 'ridges', 'U.S. Mint', 'A quarter has 119.', true),
(211, 'Everyday objects', 'How many balls are racked to start a game of eight-ball pool, not counting the cue ball?', 15, 'balls', 'World Pool-Billiard Association', null, true),
(212, 'Everyday objects', 'How many studs are on top of a classic 2x4 LEGO brick?', 8, 'studs', 'The LEGO Group', null, true),
(213, 'Everyday objects', 'How many staples are in a standard full strip?', 210, 'staples', 'Swingline', null, true),
(214, 'Everyday objects', 'How tall is a sheet of A4 paper, in millimeters?', 297, 'mm', 'ISO 216', null, true),
(215, 'Everyday objects', 'How many pieces are on the board at the start of a chess game?', 32, 'pieces', 'FIDE Laws of Chess', null, true),
(216, 'Everyday objects', 'How many black keys are on a standard piano?', 36, 'keys', 'Steinway & Sons', null, true),
(217, 'Everyday objects', 'How many balls are used in American bingo?', 75, 'balls', 'Encyclopaedia Britannica, ''Bingo''', null, true),
(218, 'Everyday objects', 'How many dollars of play money come in a modern standard Monopoly game?', 20580, 'dollars', 'Hasbro', null, true),
(219, 'Everyday objects', 'How many rooms are on the Clue (Cluedo) game board?', 9, 'rooms', 'Hasbro', null, true),
(220, 'Everyday objects', 'How many grams does a U.S. nickel weigh?', 5, 'grams', 'U.S. Mint', null, true),
(221, 'Everyday objects', 'How tall is a standard U.S. interior door, in inches?', 80, 'inches', 'International Residential Code', null, true),
(222, 'Everyday objects', 'How many digits are in a standard UPC barcode?', 12, 'digits', 'GS1 US', null, true),
(223, 'Everyday objects', 'How many dots are in a single braille cell?', 6, 'dots', 'American Foundation for the Blind', null, true),
(224, 'Everyday objects', 'How many minutes are in a day?', 1440, 'minutes', 'U.S. National Institute of Standards and Technology', null, true),
(225, 'Everyday objects', 'How many hours are in a week?', 168, 'hours', 'U.S. National Institute of Standards and Technology', null, true),
(226, 'Weird and unusual facts', 'For how many years did Charles Osborne have the hiccups, the longest attack on record?', 68, 'years', 'Guinness World Records', 'They started in 1922 and stopped, for no clear reason, in 1990.', true),
(227, 'Weird and unusual facts', 'How many steps lead to the top of the Eiffel Tower?', 1665, 'steps', 'Societe d''Exploitation de la Tour Eiffel', null, true),
(228, 'Weird and unusual facts', 'How many minutes did the shortest war in history, between Britain and Zanzibar in 1896, last?', 38, 'minutes', 'Guinness World Records', null, true),
(229, 'Weird and unusual facts', 'How many children were reportedly born to one woman in 18th-century Russia, the most on record?', 69, 'children', 'Guinness World Records', 'The record lists 16 pairs of twins, 7 sets of triplets and 4 sets of quadruplets.', false),
(230, 'Weird and unusual facts', 'How many times was park ranger Roy Sullivan struck by lightning, and survived?', 7, 'times', 'Guinness World Records', null, true),
(231, 'Weird and unusual facts', 'How many letters are in the longest word in major English dictionaries?', 45, 'letters', 'Oxford English Dictionary', 'It is pneumonoultramicroscopicsilicovolcanoconiosis, a lung disease.', true),
(232, 'Weird and unusual facts', 'How tall was Robert Wadlow, the tallest person ever measured, in centimeters?', 272, 'cm', 'Guinness World Records', 'That is 8 feet 11 inches.', true),
(233, 'Weird and unusual facts', 'How old was Jeanne Calment, the oldest person ever verified, when she died?', 122, 'years', 'Guinness World Records', 'She was born in 1875 and died in 1997.', true),
(234, 'Weird and unusual facts', 'How many years did it take to build the Leaning Tower of Pisa?', 199, 'years', 'Opera della Primaziale Pisana', 'Work kept stopping for wars, which let the soil settle and probably saved it.', true),
(235, 'Weird and unusual facts', 'How many windows does the Empire State Building have?', 6514, 'windows', 'Empire State Realty Trust', null, true),
(236, 'Weird and unusual facts', 'How many rays are on the Statue of Liberty''s crown?', 7, 'rays', 'U.S. National Park Service', null, true),
(237, 'Weird and unusual facts', 'How many letters are in the world''s longest place name, a hill in New Zealand?', 85, 'letters', 'Guinness World Records', 'Locals just call it Taumata.', true),
(238, 'Weird and unusual facts', 'In what year did France last use the guillotine?', 1977, null, 'Encyclopaedia Britannica, ''Guillotine''', 'That was the same year the first Star Wars film came out.', false),
(239, 'Weird and unusual facts', 'How many Earth years does Pluto take to orbit the Sun?', 248, 'years', 'NASA', 'It has not finished a single orbit since it was discovered in 1930.', true),
(240, 'Weird and unusual facts', 'How many U.S. presidents have had the first name James?', 6, 'presidents', 'The White House Historical Association', 'Madison, Monroe, Polk, Buchanan, Garfield and Carter.', true),
(241, 'Weird and unusual facts', 'At least how many grams of gold must an Olympic gold medal contain?', 6, 'grams', 'International Olympic Committee', 'The rest is mostly silver.', true),
(242, 'Weird and unusual facts', 'In what year was tug of war last an Olympic event?', 1920, null, 'International Olympic Committee', null, true),
(243, 'Weird and unusual facts', 'In what year was the Mona Lisa stolen from the Louvre?', 1911, null, 'Musee du Louvre', 'It was missing for more than two years.', true),
(244, 'Weird and unusual facts', 'How many seconds long is ''Me at the zoo'', the first video ever uploaded to YouTube?', 19, 'seconds', 'YouTube', null, true),
(245, 'Weird and unusual facts', 'How many minutes did the longest tennis match ever, Isner v. Mahut at Wimbledon in 2010, last?', 665, 'minutes', 'All England Lawn Tennis Club', 'It was spread over three days. The final set alone ended 70-68.', true),
(246, 'Weird and unusual facts', 'How many Earth days does Venus take to spin once on its axis?', 243, 'days', 'NASA', 'That is longer than its year, which is about 225 Earth days.', true),
(247, 'Weird and unusual facts', 'How many bones does a shark have?', 0, 'bones', 'NOAA Fisheries', 'Shark skeletons are made entirely of cartilage.', true),
(248, 'Weird and unusual facts', 'In what year did Australia''s military fight the ''Great Emu War''?', 1932, null, 'National Museum of Australia', 'The emus won.', true),
(249, 'Weird and unusual facts', 'Which year is known as the ''Year Without a Summer''?', 1816, null, 'Encyclopaedia Britannica, ''Mount Tambora''', 'A huge volcanic eruption in Indonesia cooled the whole planet.', true),
(250, 'Weird and unusual facts', 'In what year did the ''dancing plague'' strike Strasbourg?', 1518, null, 'Encyclopaedia Britannica, ''Dancing plague of 1518''', null, true),
(251, 'Video games', 'In what year was Pac-Man released?', 1980, null, 'Bandai Namco', null, true),
(252, 'Video games', 'How many Pokemon were in the original games?', 151, 'Pokemon', 'The Pokemon Company', null, true),
(253, 'Video games', 'In what year was Tetris created?', 1984, null, 'The Tetris Company', null, true),
(254, 'Video games', 'In what year was Super Mario Bros. released?', 1985, null, 'Nintendo', null, true),
(255, 'Video games', 'In what year was the original Game Boy released?', 1989, null, 'Nintendo', null, true),
(256, 'Video games', 'In what year was Pong released?', 1972, null, 'Smithsonian National Museum of American History', null, true),
(257, 'Video games', 'What is the highest possible score in the original Pac-Man arcade game?', 3333360, 'points', 'Guinness World Records', 'The first perfect game was played by Billy Mitchell in 1999.', true),
(258, 'Video games', 'At which level does the original Pac-Man arcade game glitch into its famous ''kill screen''?', 256, null, 'Guinness World Records', null, true),
(259, 'Video games', 'How many different shapes of falling block are there in Tetris?', 7, 'shapes', 'The Tetris Company', null, true),
(260, 'Video games', 'In what year was the first The Legend of Zelda game released?', 1986, null, 'Nintendo', null, true),
(261, 'Video games', 'How many blocks fit in a full stack in Minecraft?', 64, 'blocks', 'Mojang Studios', null, true),
(262, 'Video games', 'How many Pokemon types are there in the modern games?', 18, 'types', 'The Pokemon Company', null, true),
(263, 'Video games', 'How many players start a classic Fortnite Battle Royale match?', 100, 'players', 'Epic Games', null, true),
(264, 'Video games', 'How many Power Stars can you collect in Super Mario 64?', 120, 'stars', 'Nintendo', null, true),
(265, 'Video games', 'How many Korok seeds are hidden in The Legend of Zelda: Breath of the Wild?', 900, 'seeds', 'Nintendo', null, true),
(266, 'Video games', 'How many button presses are in the Konami Code, not counting Start?', 10, 'presses', 'Konami', 'Up, up, down, down, left, right, left, right, B, A.', true),
(267, 'Video games', 'In what year was the Nintendo Switch released?', 2017, null, 'Nintendo', null, true),
(268, 'Video games', 'How many colossi must you defeat in Shadow of the Colossus?', 16, 'colossi', 'Sony Interactive Entertainment', null, true),
(269, 'Video games', 'What is Pikachu''s number in the Pokedex?', 25, null, 'The Pokemon Company', null, true),
(270, 'Video games', 'How many levels are in the original Super Mario Bros.?', 32, 'levels', 'Nintendo', 'Eight worlds with four levels each.', true),
(271, 'Video games', 'What is Master Chief''s Spartan number in the Halo series?', 117, null, 'Halo Studios (Microsoft)', null, true),
(272, 'Video games', 'How many playable characters are in the original Super Smash Bros. for Nintendo 64?', 12, 'characters', 'Nintendo', null, true),
(273, 'Video games', 'In what year was Space Invaders released?', 1978, null, 'Taito', null, true),
(274, 'Video games', 'In what year did Minecraft get its full official release?', 2011, null, 'Mojang Studios', null, true),
(275, 'Video games', 'How many guesses do you get in Wordle?', 6, 'guesses', 'The New York Times', null, true),
(276, 'General knowledge', 'How many squares are on a chessboard?', 64, 'squares', 'FIDE Laws of Chess', null, true),
(277, 'General knowledge', 'How many letters are in the Greek alphabet?', 24, 'letters', 'Encyclopaedia Britannica, ''Greek alphabet''', null, true),
(278, 'General knowledge', 'How many sonnets did William Shakespeare write?', 154, 'sonnets', 'Folger Shakespeare Library', null, true),
(279, 'General knowledge', 'In what year was the first iPhone released?', 2007, null, 'Apple', null, true),
(280, 'General knowledge', 'How many voting members are in the U.S. House of Representatives?', 435, 'members', 'U.S. House of Representatives', null, true),
(281, 'General knowledge', 'How many electoral votes does a candidate need to win the U.S. presidency?', 270, 'electoral votes', 'U.S. National Archives', 'There are 538 in total.', true),
(282, 'General knowledge', 'How many lines are in a sonnet?', 14, 'lines', 'Poetry Foundation', null, true),
(283, 'General knowledge', 'How many syllables are in a traditional haiku?', 17, 'syllables', 'Poetry Foundation', 'Arranged five, seven, five.', true),
(284, 'General knowledge', 'How many symphonies did Beethoven complete?', 9, 'symphonies', 'Beethoven-Haus Bonn', null, true),
(285, 'General knowledge', 'How many cards are in a standard tarot deck?', 78, 'cards', 'Encyclopaedia Britannica, ''Tarot''', null, true),
(286, 'General knowledge', 'How many squares are on a Scrabble board?', 225, 'squares', 'Hasbro', 'The board is 15 by 15.', true),
(287, 'General knowledge', 'What temperature, in degrees Fahrenheit, is in the title of Ray Bradbury''s novel about burning books?', 451, 'degrees F', 'Simon & Schuster', null, true),
(288, 'General knowledge', 'How many official languages does the United Nations have?', 6, 'languages', 'United Nations', 'Arabic, Chinese, English, French, Russian and Spanish.', true),
(289, 'General knowledge', 'How many Nobel Prize categories are there, including economics?', 6, 'categories', 'Nobel Prize Outreach', null, true),
(290, 'General knowledge', 'In what year did euro banknotes and coins enter circulation?', 2002, null, 'European Central Bank', null, true),
(291, 'General knowledge', 'How many points are on the maple leaf on Canada''s flag?', 11, 'points', 'Government of Canada', null, true),
(292, 'General knowledge', 'How many years is ''four score and seven years''?', 87, 'years', 'U.S. Library of Congress', 'It is the opening of Lincoln''s Gettysburg Address.', true),
(293, 'General knowledge', 'How many seconds are in a day?', 86400, 'seconds', 'U.S. National Institute of Standards and Technology', null, true),
(294, 'General knowledge', 'How many books are in the Protestant Bible?', 66, 'books', 'Encyclopaedia Britannica, ''Biblical literature''', null, true),
(295, 'General knowledge', 'What is the minimum age to be President of the United States?', 35, 'years old', 'U.S. Constitution, Article II', null, true),
(296, 'General knowledge', 'In what year was Google founded?', 1998, null, 'Google', null, true),
(297, 'General knowledge', 'Which wedding anniversary is traditionally the ''diamond'' anniversary?', 60, null, 'Encyclopaedia Britannica, ''Wedding anniversary''', null, true),
(298, 'General knowledge', 'How many justices sit on the U.S. Supreme Court?', 9, 'justices', 'Supreme Court of the United States', 'The number has been nine since 1869.', true),
(299, 'General knowledge', 'In The Hitchhiker''s Guide to the Galaxy, what number is the answer to life, the universe and everything?', 42, null, 'Pan Macmillan', null, true),
(300, 'General knowledge', 'In what year was Apple founded?', 1976, null, 'Apple', null, true),
(301, 'Geography', 'How tall is the Gateway Arch in St. Louis, in feet?', 630, 'feet', 'National Park Service', 'It''s exactly as wide as it is tall.', true),
(302, 'Geography', 'How tall is the Washington Monument, in feet?', 555, 'feet', 'National Park Service', null, true),
(303, 'Geography', 'How tall is Seattle''s Space Needle, in feet?', 605, 'feet', 'World Atlas', 'It was built for the 1962 World''s Fair.', true),
(304, 'Geography', 'How tall is the Hoover Dam, in feet?', 726, 'feet', 'PBS', null, true),
(305, 'Geography', 'How thick is the Hoover Dam at its base, in feet?', 660, 'feet', 'PBS', 'That''s two football fields laid end to end.', true),
(306, 'Geography', 'How tall is each president''s head on Mount Rushmore, in feet?', 60, 'feet', 'CNN', null, true),
(307, 'Geography', 'How many miles long is the Grand Canyon?', 277, 'miles', 'National Park Service', null, true),
(308, 'Geography', 'How many miles wide is the Grand Canyon at its widest?', 18, 'miles', 'National Park Service', null, true),
(309, 'Geography', 'How many feet below sea level is Badwater Basin in Death Valley?', 282, 'feet', 'National Geographic', 'It''s the lowest point in North America.', true),
(310, 'Geography', 'What is the hottest air temperature on record in Death Valley, in degrees Fahrenheit?', 134, 'degrees F', 'National Geographic', 'It was recorded at Furnace Creek in 1913.', true),
(311, 'Geography', 'How tall is the General Sherman Tree, the world''s biggest tree, to the nearest foot?', 275, 'feet', 'National Park Service', null, true),
(312, 'History', 'How many years did it take to carve Mount Rushmore?', 14, 'years', 'Matador Network', null, true),
(313, 'History', 'About how many workers carved Mount Rushmore?', 400, 'workers', 'CNN', null, true),
(314, 'History', 'How old was Neil Armstrong when he walked on the Moon?', 38, 'years old', 'Phys.org', null, true),
(315, 'History', 'How old was Theodore Roosevelt when he became president?', 42, 'years old', 'Wikipedia', 'He''s still the youngest person ever to become president.', true),
(316, 'History', 'How old was John F. Kennedy when he was elected president?', 43, 'years old', 'PBS', null, true),
(317, 'History', 'How old was John F. Kennedy when he was assassinated?', 46, 'years old', 'PBS', null, true),
(318, 'History', 'How old was Ronald Reagan when he was first sworn in as president?', 69, 'years old', 'Wikipedia', 'He was 17 days away from turning 70.', true),
(319, 'History', 'How old was King Tut when he became pharaoh?', 9, 'years old', 'HowStuffWorks', null, true),
(320, 'History', 'How old was King Tut when he died?', 19, 'years old', 'HowStuffWorks', null, true),
(321, 'History', 'How old was Cleopatra when she became queen?', 18, 'years old', 'HowStuffWorks', null, true),
(322, 'History', 'How old was Elvis Presley when he died?', 42, 'years old', 'HowStuffWorks', null, true),
(323, 'History', 'How old was John Lennon when he died?', 40, 'years old', 'HowStuffWorks', null, true),
(324, 'History', 'How old was Martin Luther King Jr. when he gave his ''I Have a Dream'' speech?', 34, 'years old', 'HowStuffWorks', null, true),
(325, 'History', 'How many million dollars did it cost to build the Hoover Dam?', 165, 'million dollars', 'PBS', null, true),
(326, 'Movies and television', 'How many episodes of The Big Bang Theory were made?', 279, 'episodes', 'TV series records', null, true),
(327, 'Movies and television', 'How many episodes of Cheers were made?', 275, 'episodes', 'TV Insider', null, true),
(328, 'Movies and television', 'How many episodes of the original Frasier (1993 to 2004) were made?', 264, 'episodes', 'TV Insider', null, true),
(329, 'Movies and television', 'How many episodes of M*A*S*H were made?', 256, 'episodes', 'Stacker', 'The show lasted 11 seasons. The Korean War lasted about 3 years.', true),
(330, 'Movies and television', 'How many episodes of Full House were made?', 192, 'episodes', 'TV series records', null, true),
(331, 'Movies and television', 'How many episodes of Happy Days were made?', 255, 'episodes', 'TV series records', null, true),
(332, 'Movies and television', 'How many minutes long is Avengers: Endgame?', 182, 'minutes', 'NPR', null, true),
(333, 'Movies and television', 'How many episodes of How I Met Your Mother were made?', 208, 'episodes', 'JetPunk', null, true),
(334, 'Sports', 'How many home runs did Barry Bonds hit in 2001, the single-season record?', 73, 'home runs', 'MLB', null, true),
(335, 'Sports', 'How many career home runs did Barry Bonds hit, the all-time record?', 762, 'home runs', 'MLB', null, true),
(336, 'Sports', 'How many career home runs did Babe Ruth hit?', 714, 'home runs', 'ESPN', null, true),
(337, 'Sports', 'How many career strikeouts did pitcher Nolan Ryan throw?', 5714, 'strikeouts', 'MLB', null, true),
(338, 'Sports', 'How many no-hitters did Nolan Ryan throw?', 7, 'no-hitters', 'MLB', null, true),
(339, 'Sports', 'How many career hits did Pete Rose get, the all-time record?', 4256, 'hits', 'MLB', null, true),
(340, 'Sports', 'How many games did pitcher Cy Young win in his career?', 511, 'wins', 'MLB', 'He also lost 316, which is a record too.', true),
(341, 'Sports', 'How many hits did Ichiro Suzuki get in 2004, the single-season record?', 262, 'hits', 'MLB', null, true),
(342, 'Sports', 'How many career saves did Mariano Rivera have?', 652, 'saves', 'MLB', null, true),
(343, 'Sports', 'How many bases did Rickey Henderson steal in his record 1982 season?', 130, 'stolen bases', 'JetPunk', null, true),
(344, 'Sports', 'How many career touchdowns did Jerry Rice score, the NFL record?', 208, 'touchdowns', 'NFL records', null, true),
(345, 'Sports', 'How many career receiving yards did Jerry Rice have?', 22895, 'yards', 'Bleacher Report', null, true),
(346, 'Sports', 'How many career rushing yards did Emmitt Smith have, the NFL record?', 18355, 'yards', 'Bleacher Report', null, true),
(347, 'Sports', 'How many regular-season touchdown passes did Tom Brady throw in his career?', 649, 'touchdowns', 'Covers', null, true),
(348, 'Sports', 'How many career passing yards did Tom Brady have in the regular season?', 89214, 'yards', 'Covers', null, true),
(349, 'Sports', 'How many touchdowns did LaDainian Tomlinson score in 2006, the NFL season record?', 31, 'touchdowns', 'NFL records', null, true),
(350, 'Science', 'How many Earth days long is a year on Mercury?', 88, 'Earth days', 'NASA', null, true),
(351, 'Science', 'How many Earth days long is a year on Venus?', 225, 'Earth days', 'NASA', 'A day on Venus is longer than its year.', true),
(352, 'Science', 'About how many Earth years does Uranus take to orbit the Sun?', 84, 'Earth years', 'Astronomy', null, true),
(353, 'Science', 'About how many Earth years does Neptune take to orbit the Sun?', 165, 'Earth years', 'NASA', 'It has only finished one lap since it was discovered in 1846.', true),
(354, 'Science', 'About how many Earth years does Jupiter take to orbit the Sun?', 12, 'Earth years', 'Astronomy', null, true),
(355, 'Science', 'About how many Earth years does Saturn take to orbit the Sun, to one decimal place?', 29.4, 'Earth years', 'Astronomy', null, true),
(356, 'Science', 'About how many hours long is a day on Jupiter?', 10, 'hours', 'Astronomy', 'It''s the shortest day of any planet.', true),
(357, 'Science', 'About how many hours long is a day on Neptune?', 16, 'hours', 'NASA', null, true),
(358, 'Science', 'About how many million miles is Earth from the Sun?', 93, 'million miles', 'NASA', null, true),
(359, 'Science', 'About how many million miles is Mercury from the Sun?', 36, 'million miles', 'NASA', null, true),
(360, 'Food', 'In what year were Cheetos invented?', 1948, null, 'Fox News', null, true),
(361, 'Food', 'In what year did Doritos go on sale across the U.S.?', 1966, null, 'Tasting Table', 'The first ones came from a restaurant at Disneyland.', true),
(362, 'Food', 'In what year did nacho cheese Doritos come out?', 1972, null, 'Fox News', null, true),
(363, 'Food', 'In what year did Pop-Tarts first come out?', 1964, null, 'Reader''s Digest', 'The first ones weren''t frosted.', true),
(364, 'Food', 'In what year were Reese''s Peanut Butter Cups created?', 1928, null, 'The Daily Meal', null, true),
(365, 'Food', 'In what year was the Snickers bar introduced?', 1930, null, 'The Daily Meal', null, true),
(366, 'Food', 'In what year were Fritos invented?', 1932, null, 'Fox News', null, true),
(367, 'Food', 'In what year were Ritz Crackers introduced?', 1934, null, 'The Daily Meal', null, true),
(368, 'General knowledge', 'In what year was the first Barbie doll introduced?', 1959, null, 'Fox News', null, true),
(369, 'General knowledge', 'In what year did the Slinky first go on sale?', 1945, null, 'Smithsonian Magazine', null, true),
(370, 'General knowledge', 'In what year was the Etch A Sketch introduced?', 1960, null, 'Reader''s Digest', null, true),
(371, 'General knowledge', 'In what year was the Easy-Bake Oven introduced?', 1963, null, 'Good Housekeeping', null, true),
(372, 'General knowledge', 'In what year did G.I. Joe come out?', 1964, null, 'Fox News', null, true),
(373, 'General knowledge', 'In what year did Twister come out?', 1966, null, 'Reader''s Digest', null, true),
(374, 'General knowledge', 'In what year did the first Hot Wheels cars come out?', 1968, null, 'Fox News', null, true),
(375, 'General knowledge', 'In what year did Erno Rubik invent the Rubik''s Cube?', 1974, null, 'CNN', null, true),
(376, 'General knowledge', 'In what year did Parker Brothers first sell Monopoly?', 1935, null, 'CNN', null, true),
(377, 'Video games', 'In what year was the Atari 2600 released?', 1977, null, 'History.com', null, true),
(378, 'Video games', 'In what year did Donkey Kong come out?', 1981, null, 'Console history', 'It was Mario''s first game.', true),
(379, 'Video games', 'In what year was the first PlayStation released, starting in Japan?', 1994, null, 'Console history', null, true),
(380, 'Video games', 'In what year was the Nintendo 64 released?', 1996, null, 'Tom''s Hardware', null, true),
(381, 'Video games', 'In what year did the first Xbox come out?', 2001, null, 'History.com', null, true),
(382, 'Video games', 'In what year did the Nintendo Wii come out?', 2006, null, 'Tom''s Hardware', null, true),
(383, 'Video games', 'About how many million PlayStation 2 consoles were sold?', 160, 'million', 'HandWiki', 'It''s the best-selling game console ever.', true),
(384, 'Human body', 'About how many times does your heart beat in a day?', 100000, 'beats', 'Cleveland Clinic', null, true),
(385, 'Human body', 'About how many hairs are on the average person''s head?', 100000, 'hairs', 'HowStuffWorks', null, true),
(386, 'Human body', 'About how many gallons of blood does your heart pump in a day?', 2000, 'gallons', 'HowStuffWorks', null, true),
(387, 'Human body', 'About how many inches does your hair grow in a year?', 6, 'inches', 'FactRetriever', null, true),
(388, 'Animals', 'About how many hours a day does a giant panda spend eating?', 12, 'hours', 'National Geographic', null, true),
(389, 'Animals', 'How tall was Zeus, the tallest dog ever, in inches from paw to shoulder?', 44, 'inches', 'Guinness World Records', 'Standing on his back legs, he was 7 feet 4 inches.', true),
(390, 'Animals', 'How old was Bluey, the oldest dog on record, in full years?', 29, 'years old', 'Guinness World Records', null, true),
(391, 'Animals', 'How many inches long was the tongue of Brandy, a record-holding boxer dog?', 17, 'inches', 'Dogster', null, true),
(392, 'Animals', 'How many miles per hour can an ostrich sprint, at top speed?', 43, 'miles per hour', 'Smithsonian National Zoo', null, true),
(393, 'Animals', 'At most, how many feet does a three-toed sloth usually crawl on the ground in one minute?', 8, 'feet', 'Guinness World Records', null, true),
(394, 'Weird and unusual facts', 'How many feet long, all added up, are the longest fingernails ever on a woman? Skip the extra inches.', 42, 'feet', 'Guinness World Records', 'Diana Armstrong went more than 25 years without cutting them.', true),
(395, 'Weird and unusual facts', 'What is the most fingers and toes on one living person?', 28, 'fingers and toes', 'Guinness World Records', null, true),
(396, 'Weird and unusual facts', 'How many pounds did the world''s heaviest pumpkin weigh, set in October 2026?', 3156, 'pounds', 'Guinness World Records', 'It was the first pumpkin ever to pass 3,000 pounds.', true)
on conflict (id) do update set
  category = excluded.category, question = excluded.question, answer = excluded.answer,
  unit = excluded.unit, source = excluded.source, fun_fact = excluded.fun_fact,
  kid_friendly = excluded.kid_friendly;
delete from ou.questions where id not in (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83, 84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95, 96, 97, 98, 99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126, 127, 128, 129, 130, 131, 132, 133, 134, 135, 136, 137, 138, 139, 140, 141, 142, 143, 144, 145, 146, 147, 148, 149, 150, 151, 152, 153, 154, 155, 156, 157, 158, 159, 160, 161, 162, 163, 164, 165, 166, 167, 168, 169, 170, 171, 172, 173, 174, 175, 176, 177, 178, 179, 180, 181, 182, 183, 184, 185, 186, 187, 188, 189, 190, 191, 192, 193, 194, 195, 196, 197, 198, 199, 200, 201, 202, 203, 204, 205, 206, 207, 208, 209, 210, 211, 212, 213, 214, 215, 216, 217, 218, 219, 220, 221, 222, 223, 224, 225, 226, 227, 228, 229, 230, 231, 232, 233, 234, 235, 236, 237, 238, 239, 240, 241, 242, 243, 244, 245, 246, 247, 248, 249, 250, 251, 252, 253, 254, 255, 256, 257, 258, 259, 260, 261, 262, 263, 264, 265, 266, 267, 268, 269, 270, 271, 272, 273, 274, 275, 276, 277, 278, 279, 280, 281, 282, 283, 284, 285, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309, 310, 311, 312, 313, 314, 315, 316, 317, 318, 319, 320, 321, 322, 323, 324, 325, 326, 327, 328, 329, 330, 331, 332, 333, 334, 335, 336, 337, 338, 339, 340, 341, 342, 343, 344, 345, 346, 347, 348, 349, 350, 351, 352, 353, 354, 355, 356, 357, 358, 359, 360, 361, 362, 363, 364, 365, 366, 367, 368, 369, 370, 371, 372, 373, 374, 375, 376, 377, 378, 379, 380, 381, 382, 383, 384, 385, 386, 387, 388, 389, 390, 391, 392, 393, 394, 395, 396);
