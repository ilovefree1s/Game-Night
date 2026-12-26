-- Over or Under install, part 2 of 4. Run the parts in order.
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
