-- Over or Under install, part 1 of 4. Run the parts in order.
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

