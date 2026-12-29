-- Daily word games: Pile Up, Daily Ballgle, Use Em Up and Five Racks. Everybody gets the same letters all day; new ones at midnight Eastern.
-- There are no lobbies. The phone makes the day's puzzle from the date, plays it, and sends in the score. This only keeps the scoreboard.
-- Run this in Supabase (SQL Editor). Safe to run again.
create schema if not exists day;
revoke all on schema day from public;

create table if not exists day.scores (
  day         date not null,
  game        text not null,               -- pile | tray | use | racks
  who         text not null,               -- the name in lower case: one row a day for each person
  nickname    text not null,
  token       uuid,
  started_at  timestamptz not null default now(),
  tries       int not null default 1,
  score       int,                         -- null until they finish
  secs        int not null default 0,      -- racks: how long it took, which settles ties
  detail      jsonb,                       -- the words, to look back at
  at          timestamptz,                 -- when they got this score: whoever got there first wins any other tie
  primary key (day, game, who)
);
create index if not exists day_scores_day on day.scores (day, game, score desc);

create or replace function day.today() returns date language sql stable as $$ select (now() at time zone 'America/New_York')::date $$;
create or replace function day.once(p_game text) returns boolean language sql immutable as $$ select p_game <> 'pile' $$;

create or replace function day.check_in(p_game text, p_name text) returns text language plpgsql immutable as $$
declare n text := left(btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g')), 16);
begin
  if p_game is null or p_game not in ('pile', 'tray', 'use', 'racks') then raise exception 'That game is not here.'; end if;
  if n = '' then raise exception 'Pick your name first.'; end if;
  return n;
end $$;

-- everyone's place on one day in one game
create or replace function day.places(p_day date, p_game text) returns table (who text, nickname text, score int, tries int, secs int, place int) language sql stable as $$
  select s.who, s.nickname, s.score, s.tries, s.secs, row_number() over (order by s.score desc, s.secs, s.at)::int from day.scores s where s.day = p_day and s.game = p_game and s.score is not null
$$;

create or replace function day.view(p_game text, p_who text) returns jsonb language sql stable as $$
  select jsonb_build_object('day', day.today(), 'game', p_game,
    'left_ms', (extract(epoch from (day.today() + 1)::timestamp at time zone 'America/New_York' - clock_timestamp()) * 1000)::bigint,
    'board', (select coalesce(jsonb_agg(jsonb_build_object('name', nickname, 'score', score, 'tries', tries, 'me', who = p_who) order by place), '[]'::jsonb) from day.places(day.today(), p_game)),
    'yesterday', (select jsonb_build_object('name', nickname, 'score', score) from day.places(day.today() - 1, p_game) where place = 1),
    'mine', (select jsonb_build_object('done', score is not null and day.once(p_game), 'score', score, 'secs', secs, 'tries', tries, 'detail', detail, 'age_ms', (extract(epoch from clock_timestamp() - started_at) * 1000)::bigint)
      from day.scores where day = day.today() and game = p_game and who = p_who))
$$;

-- the sign on the home page
create or replace function public.day_home(p_name text default '') returns jsonb
language sql stable security definer set search_path = day, public, pg_temp as $$
  select jsonb_build_object('day', day.today(), 'games', (select jsonb_object_agg(g, jsonb_build_object(
      'top', (select jsonb_build_object('name', nickname, 'score', score) from day.places(day.today(), g) where place = 1),
      'mine', (select score from day.scores where day = day.today() and game = g and who = lower(btrim(coalesce(p_name, '')))),
      'yesterday', (select jsonb_build_object('name', nickname, 'score', score) from day.places(day.today() - 1, g) where place = 1)))
    from unnest(array['pile', 'tray', 'use', 'racks']) g))
$$;

create or replace function public.day_look(p_game text, p_name text) returns jsonb
language plpgsql stable security definer set search_path = day, public, pg_temp as $$
begin
  return day.view(p_game, lower(day.check_in(p_game, p_name)));
end $$;

-- Start playing. The one-try games keep the time you first started, so closing the page doesn't buy another go.
create or replace function public.day_start(p_game text, p_name text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = day, public, pg_temp as $$
declare n text := day.check_in(p_game, p_name);
begin
  insert into day.scores as s (day, game, who, nickname, token) values (day.today(), p_game, lower(n), n, p_token)
    on conflict (day, game, who) do update set nickname = n, tries = s.tries + case when day.once(p_game) then 0 else 1 end;
  return day.view(p_game, lower(n));
end $$;

-- Send in a score. Pile Up keeps your best. The others take the first one and that's it.
-- A game that started before midnight still counts for that day if it's in by 12:30.
create or replace function public.day_finish(p_game text, p_day date, p_name text, p_token uuid, p_score int, p_secs int default 0, p_detail jsonb default null) returns jsonb
language plpgsql security definer set search_path = day, public, pg_temp as $$
declare n text := day.check_in(p_game, p_name); top int := case p_game when 'pile' then 99999 when 'tray' then 999 when 'use' then 500 else 35 end;
begin
  if p_day is distinct from day.today() and not (p_day = day.today() - 1 and (now() at time zone 'America/New_York')::time < '00:30') then raise exception 'That was yesterday''s game. There''s a new one now.'; end if;
  if p_score is null or p_score < 0 or p_score > top or length(coalesce(p_detail::text, '')) > 6000 then raise exception 'That score doesn''t look right.'; end if;
  update day.scores s set score = p_score, secs = case when p_game = 'racks' then greatest(0, least(9999, coalesce(p_secs, 0))) else 0 end, detail = p_detail, at = now(), nickname = n
   where s.day = p_day and s.game = p_game and s.who = lower(n) and (s.score is null or (p_game = 'pile' and p_score > s.score));
  return day.view(p_game, lower(n));
end $$;

-- the Trophy Room: how many days each person finished on top
create or replace function public.day_wins(p_name text) returns jsonb
language sql stable security definer set search_path = day, public, pg_temp as $$
  with w as (select distinct on (day, game) day, game, who, nickname from day.scores where score is not null and day < day.today() order by day, game, score desc, secs, at)
  select jsonb_build_object('mine', (select count(*) from w where who = lower(btrim(coalesce(p_name, '')))), 'game', (select game from w where who = lower(btrim(coalesce(p_name, ''))) group by game order by count(*) desc, max(day) desc limit 1),
    'best', (select jsonb_build_object('name', (array_agg(nickname order by day desc))[1], 'n', count(*)) from w group by who order by count(*) desc, max(day) desc limit 1))
$$;

-- Tap a name on the board to see their words, but only once you have a score of your own that day.
create or replace function public.day_words(p_game text, p_day date, p_name text, p_who text) returns jsonb
language plpgsql stable security definer set search_path = day, public, pg_temp as $$
declare me text := lower(day.check_in(p_game, p_name)); r day.scores;
begin
  if not exists (select 1 from day.scores where day = p_day and game = p_game and who = me and score is not null) then raise exception 'Play it first, then you can look.'; end if;
  select * into r from day.scores where day = p_day and game = p_game and who = lower(btrim(p_who)) and score is not null;
  if not found then raise exception 'They haven''t played yet.'; end if;
  return jsonb_build_object('name', r.nickname, 'score', r.score, 'secs', r.secs, 'w', case when jsonb_typeof(r.detail -> 'w') = 'array' then r.detail -> 'w' else '[]'::jsonb end);
end $$;

do $$
declare f text; r text;
begin
  foreach f in array array['day_home(text)', 'day_look(text, text)', 'day_start(text, text, uuid)', 'day_finish(text, date, text, uuid, int, int, jsonb)', 'day_wins(text)', 'day_words(text, date, text, text)'] loop
    execute 'revoke all on function public.' || f || ' from public';
    foreach r in array array['anon', 'authenticated'] loop
      if exists (select 1 from pg_roles where rolname = r) then execute 'grant execute on function public.' || f || ' to ' || r; end if;
    end loop;
  end loop;
end $$;

notify pgrst, 'reload schema';
