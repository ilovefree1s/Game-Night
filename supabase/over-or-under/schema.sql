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
