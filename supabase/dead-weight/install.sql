-- Dead Weight: trivia with one shared pot. Right answers build the chain, one miss burns it, and banking makes it safe. After each round everybody
-- votes somebody out. The thrown out play on as ghosts, and with 5 or more players the best ghost gets back in before the last round.
-- The last two go head to head on the same 5 questions, answering in secret, for the whole bank. 3 to 10 players (2 play one round and then the final; 1 is practice).
-- The right answer never leaves the server until the question is over.
-- Run the whole file in the Supabase SQL editor.

drop schema if exists dead cascade;
create schema dead;

create table dead.questions (id int primary key, level int not null, q text not null, a text[] not null);      -- a[1] is right

create table dead.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby', -- lobby | play | vote | votes | tie | back | duel | over
  step          text,                          -- in play and duel: get (countdown), bank, ask, show
  secs          int not null default 120,      -- first round; each one after is 15 seconds shorter
  round_no      int not null default 0,
  started_with  int not null default 0,
  returned      boolean not null default false,
  bank          int not null default 0,
  chain         int not null default 0,        -- how many right in a row since the last bank or miss
  turn_pid      uuid,
  first_pid     uuid,                          -- who starts the next round (the best of the last one)
  question_id   int,
  opts          text[],
  right_ix      int,
  pick          int,                           -- 0 is out of time
  said          jsonb,                         -- what just happened, for everyone to see
  used          int[] not null default '{}',
  ends_at       timestamptz,                   -- the round clock
  phase_ends_at timestamptz,                   -- this step
  votes         jsonb,
  tied          uuid[],
  best_pid      uuid,
  out_pid       uuid,
  duel          jsonb,                         -- {a, b, am: [true, false..], bm: [..], ap, bp: what each picked on this question}
  winner_id     uuid,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table dead.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references dead.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  score     int not null default 0,            -- the winner's prize (everyone else 0), which is what the Trophy Room looks at
  ghost     boolean not null default false,
  out_round int not null default 0,
  asked     int not null default 0,            -- this round
  hits      int not null default 0,
  banked    int not null default 0,
  lost      int not null default 0,
  t_asked   int not null default 0,            -- the whole game
  t_hits    int not null default 0,
  t_banked  int not null default 0,
  t_lost    int not null default 0,
  g_hits    int not null default 0,            -- right answers as a ghost
  g_mode    text not null default 'play',      -- a ghost can play their own questions at their own speed, or watch the real game
  g_q       int,                               -- the question this ghost is on, its shuffled answers and which is right
  g_opts    text[],
  g_right   int,
  g_used    int[] not null default '{}',
  g_last    jsonb,                             -- the one they just answered: {q, opts, pick, right}
  g_wait    timestamptz,                       -- the next one opens then: quick after a right answer, 3 seconds after a wrong one
  vote_for  uuid,
  has_left  boolean not null default false,
  skipped   boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on dead.players (room_id);

drop table if exists public.dead_pings;
create table public.dead_pings (room_id uuid primary key, version bigint not null);
alter table public.dead_pings enable row level security;
create policy "anyone can read pings" on public.dead_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.dead_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create or replace function dead.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function dead.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function dead.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function dead.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update dead.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.dead_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function dead.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from dead.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function dead.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from dead.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function dead.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from dead.players where room_id = rid and not has_left and dead.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update dead.rooms set host_id = nh where id = rid; end if;
end $$;

create or replace function dead.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from dead.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from dead.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones deadlock with the scoring)
  if exists (select 1 from dead.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from dead.rooms where id = rid for update skip locked;
  if found then update dead.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;


create or replace function dead.worth(n int) returns int language sql immutable as $$ select coalesce((array[100, 200, 400, 800, 1500, 2500])[n], 0) $$;

-- Still in the balloon
create or replace function dead.crew(rid uuid) returns setof dead.players language sql stable as $$
  select * from dead.players where room_id = rid and in_game and not ghost and not has_left order by slot
$$;

create or replace function dead.after(rid uuid, pid uuid) returns uuid language sql stable as $$
  select c.id from dead.crew(rid) c order by c.skipped, (c.slot > coalesce((select slot from dead.players where id = pid), -1)) desc, c.slot limit 1
$$;

-- The best of the round: most right, then most banked, then least lost
create or replace function dead.best(rid uuid) returns uuid language sql stable as $$
  select id from dead.crew(rid) order by hits desc, banked desc, lost, slot limit 1
$$;

create or replace function dead.ask(rid uuid) returns void language plpgsql as $$
declare rm dead.rooms; f dead.questions; lv int; o text[];
begin
  select * into rm from dead.rooms where id = rid;
  lv := case when rm.phase = 'duel' then 3 when rm.started_with = 1 then 1 + floor(random() * 2)::int else least(3, 1 + (rm.round_no - 1) * 3 / greatest(1, rm.started_with - 1)) end;
  select * into f from dead.questions where level = lv and id <> all (rm.used) order by random() limit 1;
  if not found then
    rm.used := array(select u from unnest(rm.used) u join dead.questions x on x.id = u where x.level <> lv);
    select * into f from dead.questions where level = lv order by random() limit 1;
  end if;
  if f.id is null then raise exception 'No questions are loaded. Run the last SQL blocks.'; end if;
  select array_agg(x order by random()) into o from unnest(f.a) x;
  update dead.rooms set step = 'ask', question_id = f.id, opts = o, right_ix = array_position(o, f.a[1]), pick = null, duel = duel - 'ap' - 'bp', used = rm.used || f.id, phase_ends_at = now() + interval '15 seconds' where id = rid;
end $$;

-- A ghost's own next question: nothing the balloon has had, and nothing they've had
create or replace function dead.ghost_ask(pid uuid) returns void language plpgsql as $$
declare me dead.players; rm dead.rooms; f dead.questions; o text[];
begin
  select * into me from dead.players where id = pid; select * into rm from dead.rooms where id = me.room_id;
  select * into f from dead.questions where id <> all (me.g_used) and id <> all (rm.used) order by random() limit 1;
  if not found then me.g_used := '{}'; select * into f from dead.questions order by random() limit 1; end if;
  if f.id is null then return; end if;
  select array_agg(x order by random()) into o from unnest(f.a) x;
  update dead.players set g_q = f.id, g_opts = o, g_right = array_position(o, f.a[1]), g_used = me.g_used || f.id where id = pid;
end $$;

create or replace function dead.turn(rid uuid, pid uuid) returns void language plpgsql as $$
begin
  update dead.rooms set turn_pid = pid, step = 'bank', question_id = null, opts = null, right_ix = null, pick = null, said = null,
    phase_ends_at = now() + case when phase = 'play' and chain > 0 then interval '2.4 seconds' else interval '1.3 seconds' end where id = rid;
end $$;

create or replace function dead.begin_round(rid uuid) returns void language plpgsql as $$
begin
  update dead.players set asked = 0, hits = 0, banked = 0, lost = 0, vote_for = null, g_last = null, g_wait = null where room_id = rid;
  update dead.rooms set phase = 'play', step = 'get', round_no = round_no + 1, chain = 0, said = null, question_id = null, opts = null, right_ix = null, pick = null, votes = null, tied = null, out_pid = null, best_pid = null,
    turn_pid = coalesce((select id from dead.crew(rid) where id = first_pid and not skipped), dead.after(rid, null)),
    phase_ends_at = now() + interval '4 seconds', ends_at = now() + make_interval(secs => 4 + greatest(45, secs - 15 * round_no)) where id = rid;
end $$;

create or replace function dead.finish(rid uuid, who uuid) returns void language plpgsql as $$
begin
  update dead.players set score = case when id = who then greatest(1, (select bank from dead.rooms where id = rid)) else 0 end where room_id = rid;
  update dead.rooms set phase = 'over', step = null, winner_id = who, phase_ends_at = null, ends_at = null where id = rid;
end $$;

create or replace function dead.begin_duel(rid uuid) returns void language plpgsql as $$
declare a uuid; b uuid;
begin
  a := dead.best(rid); select id into b from dead.crew(rid) where id <> a limit 1;
  update dead.players set asked = 0, hits = 0, banked = 0, lost = 0 where room_id = rid;
  update dead.rooms set phase = 'duel', step = 'get', chain = 0, said = null, question_id = null, opts = null, pick = null, turn_pid = null, ends_at = null, phase_ends_at = now() + interval '6 seconds',
    duel = jsonb_build_object('a', a, 'b', b, 'am', '[]'::jsonb, 'bm', '[]'::jsonb) where id = rid;
end $$;

-- What happens once the money part of a round is over
create or replace function dead.end_round(rid uuid) returns void language plpgsql as $$
declare rm dead.rooms; n int;
begin
  select * into rm from dead.rooms where id = rid;
  select count(*) into n from dead.crew(rid);
  update dead.rooms set step = null, question_id = null, opts = null, right_ix = null, pick = null, phase_ends_at = null, ends_at = null, best_pid = dead.best(rid), first_pid = dead.best(rid),
    said = jsonb_build_object('burned', dead.worth(rm.chain)) where id = rid;
  if rm.started_with = 1 then perform dead.finish(rid, (select id from dead.crew(rid) limit 1));
  elsif n <= 1 then perform dead.finish(rid, (select id from dead.crew(rid) limit 1));
  elsif n = 2 then perform dead.begin_duel(rid);
  else update dead.rooms set phase = 'vote', chain = 0 where id = rid; end if;
end $$;

-- p: 1 to 4, or 0 for out of time
create or replace function dead.judge(rid uuid, p int) returns void language plpgsql as $$
declare rm dead.rooms; ok boolean; gone int := 0; auto int := 0;
begin
  select * into rm from dead.rooms where id = rid; ok := p = rm.right_ix;
  if ok then
    if rm.chain + 1 >= 6 then auto := dead.worth(6); end if;            -- top of the rope: it banks itself
    update dead.rooms set chain = case when auto > 0 then 0 else chain + 1 end, bank = bank + auto where id = rid;
  else
    gone := dead.worth(rm.chain); update dead.rooms set chain = 0 where id = rid;
  end if;
  update dead.players set asked = asked + 1, t_asked = t_asked + 1, hits = hits + ok::int, t_hits = t_hits + ok::int, banked = banked + auto, t_banked = t_banked + auto, lost = lost + gone, t_lost = t_lost + gone where id = rm.turn_pid;
  update dead.rooms set step = 'show', pick = p, said = jsonb_build_object('ok', ok, 'lost', gone, 'auto', auto), phase_ends_at = now() + case when ok then interval '1.8 seconds' else interval '2.8 seconds' end where id = rid;
end $$;

-- The final: both got the same question and answered in secret. Mark them together.
create or replace function dead.judge_duel(rid uuid) returns void language plpgsql as $$
declare rm dead.rooms; oa boolean; ob boolean;
begin
  select * into rm from dead.rooms where id = rid;
  oa := coalesce((rm.duel ->> 'ap')::int = rm.right_ix, false); ob := coalesce((rm.duel ->> 'bp')::int = rm.right_ix, false);
  update dead.players set asked = asked + 1, t_asked = t_asked + 1, hits = hits + (case when id::text = rm.duel ->> 'a' then oa else ob end)::int, t_hits = t_hits + (case when id::text = rm.duel ->> 'a' then oa else ob end)::int
   where room_id = rid and id::text in (rm.duel ->> 'a', rm.duel ->> 'b');
  update dead.rooms set step = 'show', duel = duel || jsonb_build_object('am', duel -> 'am' || to_jsonb(oa), 'bm', duel -> 'bm' || to_jsonb(ob)), said = null, phase_ends_at = now() + interval '3.6 seconds' where id = rid;
end $$;

-- Who won the final? Null while it's still on. After 5 each it goes on in pairs until one side is ahead.
create or replace function dead.duel_winner(d jsonb) returns uuid language plpgsql immutable as $$
declare na int := jsonb_array_length(d -> 'am'); nb int := jsonb_array_length(d -> 'bm'); a int; b int;
begin
  select count(*) into a from jsonb_array_elements(d -> 'am') x where x = 'true'; select count(*) into b from jsonb_array_elements(d -> 'bm') x where x = 'true';
  if na <= 5 and nb <= 5 then
    if a > b + 5 - nb then return (d ->> 'a')::uuid; end if;
    if b > a + 5 - na then return (d ->> 'b')::uuid; end if;
  elsif na = nb and a <> b then return (case when a > b then d ->> 'a' else d ->> 'b' end)::uuid; end if;
  return null;
end $$;

-- All the votes are in. Order them so the one who's going gets theirs last.
create or replace function dead.tally(rid uuid) returns void language plpgsql as $$
declare top int; t uuid[]; b uuid; bv uuid; o uuid; k int;
begin
  select best_pid into b from dead.rooms where id = rid;
  select vote_for into bv from dead.crew(rid) where id = b;
  select max(n) into top from (select count(*) n from dead.crew(rid) where vote_for is not null group by vote_for) q;
  select array_agg(vote_for) into t from (select vote_for from dead.crew(rid) where vote_for is not null group by vote_for having count(*) = top) q;
  if cardinality(t) = 1 then o := t[1];
  else
    t := array_remove(t, b);                                 -- on a tie the best player is safe, and picks
    if cardinality(t) = 1 then o := t[1]; elsif bv = any (t) then o := bv; end if;
  end if;
  select count(*) into k from dead.crew(rid) where vote_for is not null;
  update dead.rooms set phase = 'votes', out_pid = o, tied = case when o is null then t end,
    votes = (select jsonb_build_object('n', top, 'rows', jsonb_agg(jsonb_build_object('by', id, 'for', vote_for) order by (vote_for = o) nulls first, random()),
      'split', (select count(distinct vote_for) from dead.crew(rid) where vote_for is not null) > 1 and (select count(*) from (select 1 from dead.crew(rid) where vote_for is not null group by vote_for having count(*) = top) z) > 1) from dead.crew(rid) where vote_for is not null),
    phase_ends_at = now() + make_interval(secs => 1.5 + k * 1.3 + 5.5) where id = rid;
end $$;

-- Over the side they go
create or replace function dead.toss(rid uuid) returns void language plpgsql as $$
declare rm dead.rooms; n int; g uuid;
begin
  select * into rm from dead.rooms where id = rid;
  update dead.players set ghost = true, out_round = rm.round_no where id = rm.out_pid;
  select count(*) into n from dead.crew(rid);
  if n <= 1 then perform dead.finish(rid, (select id from dead.crew(rid) limit 1)); return; end if;
  if n = 2 then
    if rm.started_with >= 5 and not rm.returned then
      select id into g from dead.players where room_id = rid and in_game and ghost and not has_left and not skipped and id <> rm.out_pid order by g_hits desc, out_round, slot limit 1;
      if g is not null then
        update dead.players set ghost = false where id = g;
        update dead.rooms set phase = 'back', returned = true, turn_pid = g, first_pid = dead.best(rid), phase_ends_at = now() + interval '6 seconds' where id = rid; return;
      end if;
    end if;
    perform dead.begin_duel(rid);
  else perform dead.begin_round(rid); end if;
end $$;

create or replace function dead.tick(rid uuid) returns void language plpgsql as $$
declare rm dead.rooms; changed boolean := false; n int; w uuid; here boolean;
begin
  perform dead.ghost_ask(id) from dead.players where room_id = rid and in_game and ghost and not has_left and g_q is null;
  select * into rm from dead.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from dead.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform dead.pick_host(rid);
    if (select host_id from dead.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase not in ('lobby', 'over') then
    select count(*) into n from dead.crew(rid);
    here := exists (select 1 from dead.crew(rid) where id = rm.turn_pid and not skipped);
    if n = 0 or (n = 1 and rm.started_with > 1) then perform dead.finish(rid, (select id from dead.crew(rid) limit 1)); changed := true;
    elsif rm.phase = 'play' then
      if rm.step <> 'get' and rm.step <> 'show' and now() >= rm.ends_at then perform dead.end_round(rid); changed := true;
      elsif rm.step = 'show' and now() >= rm.phase_ends_at then
        if now() >= rm.ends_at then perform dead.end_round(rid); else perform dead.turn(rid, dead.after(rid, rm.turn_pid)); end if; changed := true;
      elsif not here and rm.step in ('bank', 'ask') and exists (select 1 from dead.crew(rid) where not skipped) then perform dead.turn(rid, dead.after(rid, rm.turn_pid)); changed := true;
      elsif rm.step = 'get' and now() >= rm.phase_ends_at then perform dead.turn(rid, rm.turn_pid); changed := true;
      elsif rm.step = 'bank' and now() >= rm.phase_ends_at then perform dead.ask(rid); changed := true;
      elsif rm.step = 'ask' and now() >= rm.phase_ends_at + interval '1 second' then perform dead.judge(rid, 0); changed := true;
      end if;
    elsif rm.phase = 'vote' then
      if exists (select 1 from dead.crew(rid) where vote_for is not null) and not exists (select 1 from dead.crew(rid) where vote_for is null and not skipped) then perform dead.tally(rid); changed := true; end if;
    elsif rm.phase = 'votes' and now() >= rm.phase_ends_at then
      if rm.out_pid is null then update dead.rooms set phase = 'tie', phase_ends_at = null where id = rid; else perform dead.toss(rid); end if; changed := true;
    elsif rm.phase = 'tie' and not exists (select 1 from dead.crew(rid) where id = rm.best_pid and not skipped) then
      update dead.rooms set out_pid = tied[1 + floor(random() * cardinality(tied))::int], phase = 'votes', phase_ends_at = now() + interval '5 seconds', votes = votes || '{"quick": true}' where id = rid; changed := true;
    elsif rm.phase = 'back' and now() >= rm.phase_ends_at then perform dead.begin_round(rid); changed := true;
    elsif rm.phase = 'duel' then
      if rm.step = 'show' and now() >= rm.phase_ends_at then
        w := dead.duel_winner(rm.duel);
        if w is not null then perform dead.finish(rid, w); else perform dead.turn(rid, null); end if; changed := true;
      elsif rm.step = 'get' and now() >= rm.phase_ends_at then perform dead.turn(rid, rm.turn_pid); changed := true;
      elsif rm.step = 'bank' and now() >= rm.phase_ends_at then perform dead.ask(rid); changed := true;
      elsif rm.step = 'ask' and (now() >= rm.phase_ends_at + interval '1 second' or ((rm.duel ? 'ap' or rm.duel ? 'bp')
          and not exists (select 1 from dead.crew(rid) where not skipped and ((id::text = rm.duel ->> 'a' and not rm.duel ? 'ap') or (id::text = rm.duel ->> 'b' and not rm.duel ? 'bp'))))) then perform dead.judge_duel(rid); changed := true;
      end if;
    end if;
  end if;
  if changed then perform dead.bump(rid); end if;
end $$;

create or replace function dead.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm dead.rooms; me dead.players; open_ boolean;
begin
  select * into rm from dead.rooms where id = rid;
  select * into me from dead.players where id = pid;
  open_ := rm.step = 'show';
  return jsonb_build_object(
    'now', dead.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'step', rm.step, 'secs', rm.secs, 'round_no', rm.round_no,
      'rounds', case when rm.started_with < 3 then 1 when rm.started_with < 5 then rm.started_with - 2 else rm.started_with - 1 end, 'started_with', rm.started_with,
      'bank', rm.bank, 'chain', rm.chain, 'turn_pid', rm.turn_pid, 'q', case when rm.step in ('ask', 'show') then (select q from dead.questions where id = rm.question_id) end, 'opts', case when rm.step in ('ask', 'show') then to_jsonb(rm.opts) end,
      'right', case when open_ then rm.right_ix end, 'pick', case when open_ then rm.pick end, 'said', case when open_ or rm.step is distinct from 'show' then rm.said end,
      'g_mode', case when me.ghost then me.g_mode end, 'g_q', case when me.ghost and rm.phase = 'play' then (select q from dead.questions where id = me.g_q) end, 'g_opts', case when me.ghost and rm.phase = 'play' then to_jsonb(me.g_opts) end,
      'g_last', case when me.ghost and rm.phase = 'play' then me.g_last end, 'g_wait', dead.ms(me.g_wait), 'my_vote', case when rm.phase = 'vote' then me.vote_for end,
      'ends_at', dead.ms(rm.ends_at), 'phase_ends_at', dead.ms(rm.phase_ends_at), 'votes', case when rm.phase in ('votes', 'tie') then rm.votes end, 'tied', case when rm.phase in ('votes', 'tie') then to_jsonb(rm.tied) end,
      'best_pid', rm.best_pid, 'out_pid', case when rm.phase = 'votes' then rm.out_pid end, 'duel', case when rm.phase = 'duel' and rm.step = 'ask' then (rm.duel - 'ap' - 'bp') || jsonb_build_object('a_in', rm.duel ? 'ap', 'b_in', rm.duel ? 'bp') when rm.phase in ('duel', 'over') then rm.duel end,
      'd_pick', case when rm.phase = 'duel' and rm.step = 'ask' then (case when rm.duel ->> 'a' = pid::text then rm.duel ->> 'ap' when rm.duel ->> 'b' = pid::text then rm.duel ->> 'bp' end)::int end, 'winner_id', case when rm.phase = 'over' then rm.winner_id end),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'nickname', x.nickname, 'slot', x.slot, 'in_game', x.in_game, 'ghost', x.ghost, 'asked', x.asked, 'hits', x.hits, 'banked', x.banked, 'lost', x.lost,
        't_asked', x.t_asked, 't_hits', x.t_hits, 't_banked', x.t_banked, 't_lost', x.t_lost, 'g_hits', x.g_hits, 'voted', x.vote_for is not null, 'out_round', x.out_round,
        'gone', x.has_left, 'skipped', x.skipped, 'connected', dead.connected(x.last_seen)) order by x.joined_at, x.id), '[]'::jsonb)
      from dead.players x where x.room_id = rid and (not x.has_left or (x.in_game and x.t_asked > 0 and rm.phase <> 'lobby'))));
end $$;

create or replace function public.dead_current_lobby() returns jsonb
language sql stable security definer set search_path = dead, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from dead.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from dead.players where room_id = r.id and not has_left))
  from dead.rooms r
  where exists (select 1 from dead.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.dead_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.dead_pings where room_id in (select id from dead.rooms where updated_at < now() - interval '12 hours');
  delete from dead.rooms where updated_at < now() - interval '12 hours';
  insert into dead.rooms (code) values (dead.gen_code()) returning id into rid;
  insert into dead.players (room_id, token, nickname, slot) values (rid, p_token, dead.clean_nick(rid, p_nickname), 0) returning id into pid;
  update dead.rooms set host_id = pid where id = rid;
  perform dead.bump(rid);
  return dead.state(rid, pid);
end $$;

create or replace function public.dead_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare rm dead.rooms; pid uuid; s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from dead.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from dead.players where room_id = rm.id and token = p_token;
  if pid is not null then update dead.players set has_left = false, skipped = false, last_seen = now() where id = pid;
  else
    if (select count(*) from dead.players where room_id = rm.id and not has_left) >= 10 then raise exception 'That lobby is full (10 players).'; end if;
    select min(g) into s from generate_series(0, 19) g where g not in (select slot from dead.players where room_id = rm.id);
    -- walking in mid-game: you start out as a ghost
    insert into dead.players (room_id, token, nickname, slot, in_game, ghost) values (rm.id, p_token, dead.clean_nick(rm.id, p_nickname), coalesce(s, 0), rm.phase not in ('lobby', 'over'), rm.phase not in ('lobby', 'over')) returning id into pid;
  end if;
  perform dead.bump(rm.id);
  return dead.state(rm.id, pid);
end $$;

create or replace function public.dead_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare a record;
begin
  a := dead.auth(p_code, p_token);
  perform dead.tick(a.rid);
  return dead.state(a.rid, a.pid);
end $$;

create or replace function public.dead_set_options(p_code text, p_token uuid, p_secs int) returns jsonb
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare a record; rm dead.rooms;
begin
  a := dead.auth(p_code, p_token);
  select * into rm from dead.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  if p_secs in (90, 120, 150) then update dead.rooms set secs = p_secs where id = a.rid; perform dead.bump(a.rid); end if;
  return dead.state(a.rid, a.pid);
end $$;

create or replace function public.dead_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare a record; rm dead.rooms;
begin
  a := dead.auth(p_code, p_token);
  select * into rm from dead.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return dead.state(a.rid, a.pid); end if;
  update dead.players set in_game = (not has_left and not skipped and dead.around(last_seen)), ghost = false, score = 0, out_round = 0, t_asked = 0, t_hits = 0, t_banked = 0, t_lost = 0, g_hits = 0, g_q = null, g_used = '{}', g_last = null, g_wait = null where room_id = a.rid;
  update dead.rooms set round_no = 0, bank = 0, returned = false, winner_id = null, duel = null, started_with = (select count(*) from dead.crew(a.rid)), first_pid = (select id from dead.crew(a.rid) order by random() limit 1) where id = a.rid;
  perform dead.begin_round(a.rid);
  perform dead.bump(a.rid);
  return dead.state(a.rid, a.pid);
end $$;

create or replace function public.dead_bank(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare a record; rm dead.rooms; v int;
begin
  a := dead.auth(p_code, p_token);
  select * into rm from dead.rooms where id = a.rid for update;
  -- half a second of grace for a tap that was already on its way
  if rm.phase = 'play' and rm.step = 'bank' and rm.turn_pid = a.pid and rm.chain > 0 and now() < rm.phase_ends_at + interval '0.5 seconds' then
    v := dead.worth(rm.chain);
    update dead.players set banked = banked + v, t_banked = t_banked + v where id = a.pid;
    update dead.rooms set bank = bank + v, chain = 0, said = jsonb_build_object('banked', v), phase_ends_at = now() + interval '0.9 seconds' where id = a.rid;
    perform dead.bump(a.rid);
  end if;
  return dead.state(a.rid, a.pid);
end $$;

-- p_q is the question the phone was looking at, so a late tap can't land on the next one
create or replace function public.dead_answer(p_code text, p_token uuid, p_q text, p_pick int) returns jsonb
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare a record; rm dead.rooms; me dead.players; k text;
begin
  a := dead.auth(p_code, p_token);
  select * into rm from dead.rooms where id = a.rid for update;
  select * into me from dead.players where id = a.pid;
  if rm.step in ('ask', 'show') and p_pick between 1 and 4 and p_q = (select q from dead.questions where id = rm.question_id) then
    if rm.phase = 'duel' and rm.step = 'ask' and a.pid::text in (rm.duel ->> 'a', rm.duel ->> 'b') then
      k := case when rm.duel ->> 'a' = a.pid::text then 'ap' else 'bp' end;
      if not rm.duel ? k then update dead.rooms set duel = jsonb_set(duel, array[k], to_jsonb(p_pick)) where id = a.rid; perform dead.bump(a.rid); perform dead.tick(a.rid); end if;
    elsif rm.phase = 'play' and rm.step = 'ask' and rm.turn_pid = a.pid and not me.ghost then perform dead.judge(a.rid, p_pick); perform dead.bump(a.rid);
    end if;
  end if;
  return dead.state(a.rid, a.pid);
end $$;

-- A ghost playing on their own. It doesn't ping everybody: the tally shows up when their phones check in.
create or replace function public.dead_ghost_answer(p_code text, p_token uuid, p_q text, p_pick int) returns jsonb
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare a record; rm dead.rooms; me dead.players; ok boolean;
begin
  a := dead.auth(p_code, p_token);
  select * into rm from dead.rooms where id = a.rid;
  select * into me from dead.players where id = a.pid for update;
  if me.ghost and rm.phase = 'play' and now() < rm.ends_at and p_pick between 1 and 4 and (me.g_wait is null or clock_timestamp() >= me.g_wait - interval '0.3 seconds') and p_q = (select q from dead.questions where id = me.g_q) then
    ok := p_pick = me.g_right;
    update dead.players set g_hits = g_hits + ok::int, g_wait = clock_timestamp() + case when ok then interval '0.8 seconds' else interval '3 seconds' end,
      g_last = jsonb_build_object('q', p_q, 'opts', to_jsonb(me.g_opts), 'pick', p_pick, 'right', me.g_right) where id = a.pid;
    perform dead.ghost_ask(a.pid);
  end if;
  return dead.state(a.rid, a.pid);
end $$;

create or replace function public.dead_ghost_mode(p_code text, p_token uuid, p_mode text) returns jsonb
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare a record;
begin
  a := dead.auth(p_code, p_token);
  if p_mode in ('play', 'watch') then update dead.players set g_mode = p_mode where id = a.pid; end if;
  return dead.state(a.rid, a.pid);
end $$;

create or replace function public.dead_vote(p_code text, p_token uuid, p_player uuid) returns jsonb
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare a record; rm dead.rooms;
begin
  a := dead.auth(p_code, p_token);
  select * into rm from dead.rooms where id = a.rid for update;
  if rm.phase = 'vote' and p_player <> a.pid and exists (select 1 from dead.crew(a.rid) where id = p_player) and exists (select 1 from dead.crew(a.rid) where id = a.pid) then
    update dead.players set vote_for = p_player where id = a.pid;
    perform dead.bump(a.rid);
    perform dead.tick(a.rid);
  elsif rm.phase = 'tie' and rm.best_pid = a.pid and p_player = any (rm.tied) then
    update dead.rooms set out_pid = p_player, phase = 'votes', votes = votes || '{"quick": true}', phase_ends_at = now() + interval '5 seconds' where id = a.rid;
    perform dead.bump(a.rid);
  end if;
  return dead.state(a.rid, a.pid);
end $$;

create or replace function public.dead_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare a record; rm dead.rooms;
begin
  a := dead.auth(p_code, p_token);
  select * into rm from dead.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase = 'over' then
    update dead.players set in_game = false, ghost = false where room_id = a.rid;
    update dead.rooms set phase = 'lobby', step = null, round_no = 0, bank = 0, chain = 0, duel = null, winner_id = null, votes = null, said = null, turn_pid = null, started_with = 0 where id = a.rid;
    perform dead.bump(a.rid);
  end if;
  return dead.state(a.rid, a.pid);
end $$;

create or replace function public.dead_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = dead, public, pg_temp as $$
declare a record; rm dead.rooms;
begin
  a := dead.auth(p_code, p_token);
  select * into rm from dead.rooms where id = a.rid for update;
  update dead.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform dead.pick_host(a.rid); end if;
  perform dead.bump(a.rid);
  perform dead.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- joining in with the rest of Game Night
-- Chat and emotes, the host's Skip button, keeping the real host, and the Trophy Room. Each part only if it's there.
do $go$
declare f record; d text;
begin
  for f in select p.oid, n.nspname || '.' || p.proname nm from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where (n.nspname = 'public' and p.proname = 'gnaway_skip') or (n.nspname = 'gnsay' and p.proname = 'me') loop
    d := pg_get_functiondef(f.oid);
    if position('''dead''' in d) = 0 then execute regexp_replace(d, '(''tale''(,''[a-z]+'')*)\]', '\1,''dead'']'); end if;
  end loop;
  if to_regprocedure('gnhost.remember()') is not null then
    alter table dead.rooms add column if not exists main_host uuid;
    drop trigger if exists gn_remember_host on dead.rooms;
    create trigger gn_remember_host before insert or update of host_id on dead.rooms for each row execute function gnhost.remember();
    drop trigger if exists gn_give_host_back on dead.players;
    create trigger gn_give_host_back after update of last_seen on dead.players for each row when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
  if to_regprocedure('gnstat.ended()') is not null then
    drop trigger if exists gn_ended on dead.rooms;
    create constraint trigger gn_ended after update of phase on dead.rooms deferrable initially deferred for each row
      when (old.phase is distinct from new.phase and new.phase = 'over') execute function gnstat.ended();
  end if;
end $go$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema dead from anon, authenticated;
    grant select on public.dead_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'dead\_%' loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

-- The questions: level, question, the right answer, three wrong ones
insert into dead.questions (id, level, q, a)
select 0 + n, s[1]::int, s[2], s[3:6] from unnest(string_to_array('1|Which planet is closest to the sun?|Mercury|Venus|Mars|Earth
1|How many sides does a hexagon have?|6|5|7|8
1|What do you call a group of lions?|A pride|A pack|A herd|A flock
1|What do bees make?|Honey|Milk|Silk|Syrup
1|How many legs does a spider have?|8|6|10|12
1|Which animal is known as man''s best friend?|Dog|Cat|Horse|Goldfish
1|What''s the capital of France?|Paris|Rome|London|Madrid
1|How many continents are there?|7|5|6|8
1|What color do you get when you mix blue and yellow?|Green|Purple|Orange|Brown
1|What color do you get when you mix red and white?|Pink|Purple|Orange|Gray
1|What''s frozen water called?|Ice|Steam|Fog|Dew
1|How many minutes are in an hour?|60|30|90|100
1|How many days are in a leap year?|366|365|364|360
1|Which month has the fewest days?|February|April|June|November
1|What do caterpillars turn into?|Butterflies|Birds|Bees|Beetles
1|What''s the tallest animal in the world?|Giraffe|Elephant|Camel|Moose
1|What''s the biggest animal in the world?|Blue whale|Elephant|Great white shark|Hippo
1|Which fruit do you use to make guacamole?|Avocado|Lime|Mango|Papaya
1|What''s the main ingredient in french fries?|Potatoes|Corn|Carrots|Wheat
1|What do you call a baby cat?|Kitten|Puppy|Cub|Calf
1|What do you call a baby kangaroo?|Joey|Cub|Kid|Pup
1|What do you call a baby goat?|Kid|Lamb|Foal|Calf
1|What''s a male chicken called?|Rooster|Drake|Gander|Tom
1|Which one of these is a vegetable you''d pull out of the ground?|Carrot|Broccoli|Lettuce|Cucumber
1|How many wheels does a tricycle have?|3|2|4|1
1|What do you call the person who flies a plane?|Pilot|Captain Hook|Conductor|Jockey
1|What''s the opposite of hot?|Cold|Wet|Dry|Dark
1|In which sport do you try to get a strike with a heavy ball?|Bowling|Golf|Tennis|Hockey
1|How many bases do you touch for a home run, counting home plate?|4|3|5|6
1|How many points is a touchdown worth before the extra point?|6|7|3|5
1|How many players from one basketball team are on the court?|5|6|7|9
1|What''s a perfect score in bowling?|300|100|200|500
1|Which sport is played at Wimbledon?|Tennis|Golf|Soccer|Cricket
1|Which sport uses a puck?|Ice hockey|Lacrosse|Curling|Polo
1|What color is a stop sign?|Red|Yellow|Orange|Blue
1|How many sides does a stop sign have?|8|6|7|10
1|What color are emeralds?|Green|Red|Blue|Purple
1|What color are rubies?|Red|Green|Blue|Yellow
1|Who lives at the North Pole and brings presents?|Santa Claus|The Easter Bunny|The Tooth Fairy|Jack Frost
1|What''s the name of the red-nosed reindeer?|Rudolph|Dasher|Blitzen|Comet
1|What holiday is on October 31st?|Halloween|Thanksgiving|Labor Day|Easter
1|What holiday is on February 14th?|Valentine''s Day|St. Patrick''s Day|Groundhog Day|April Fools'' Day
1|How many letters are in the English alphabet?|26|24|25|28
1|Which of these letters is a vowel?|E|B|K|T
1|What''s 9 times 9?|81|72|89|99
1|What''s half of 50?|25|20|15|30
1|How many cents are in a quarter?|25|10|20|50
1|How many are in a dozen?|12|10|6|20
1|How many inches are in a foot?|12|10|16|36
1|How many feet are in a yard?|3|2|4|10
1|Whose face is on the one dollar bill?|George Washington|Abraham Lincoln|Benjamin Franklin|Thomas Jefferson
1|Whose face is on the penny?|Abraham Lincoln|George Washington|Franklin D. Roosevelt|Thomas Jefferson
1|How many states are in the United States?|50|48|51|52
1|Which state is known for the Alamo?|Texas|Arizona|Nevada|Florida
1|Which state is made up of islands?|Hawaii|Alaska|Maine|Florida
1|Which city is called the Big Apple?|New York|Chicago|Boston|Los Angeles
1|What''s the capital of the United States?|Washington, D.C.|New York|Philadelphia|Boston
1|Which country is shaped like a boot?|Italy|Greece|Spain|Portugal
1|In which country would you find the Great Wall?|China|Japan|India|Korea
1|In which country are the pyramids of Giza?|Egypt|Mexico|Greece|Iraq
1|What''s the largest ocean?|Pacific|Atlantic|Indian|Arctic
1|Where would you find the Statue of Liberty?|New York|Washington, D.C.|Boston|Philadelphia
1|What do pandas mostly eat?|Bamboo|Fish|Honey|Berries
1|Which bird can''t fly?|Penguin|Robin|Eagle|Seagull
1|Which animal has black and white stripes?|Zebra|Giraffe|Cheetah|Panda
1|What''s the fastest animal on land?|Cheetah|Lion|Horse|Greyhound
1|What do cows drink?|Water|Milk|Cream|Juice
1|Which part of the plant is usually under the ground?|Roots|Leaves|Petals|Stem
1|What gas do we need to breathe to stay alive?|Oxygen|Helium|Hydrogen|Neon
1|What pulls things down to the ground?|Gravity|Magnetism|Friction|Electricity
1|What''s the center of our solar system?|The sun|The moon|Earth|Jupiter
1|What do you use to see stars up close?|Telescope|Microscope|Stethoscope|Periscope
1|What tool does a doctor use to listen to your heart?|Stethoscope|Thermometer|Telescope|Scalpel
1|Which body part pumps blood?|Heart|Lungs|Liver|Stomach
1|Which body part do you smell with?|Nose|Ear|Elbow|Tongue
1|How many fingers and thumbs do most people have?|10|8|12|20
1|What''s the hard white stuff on the outside of your teeth?|Enamel|Plaque|Marrow|Cartilage
1|Who wrote Romeo and Juliet?|William Shakespeare|Charles Dickens|Mark Twain|Jane Austen
1|Which fairy tale girl lost a glass slipper?|Cinderella|Snow White|Rapunzel|Goldilocks
1|How many dwarfs did Snow White live with?|7|6|8|3
1|Who climbed the beanstalk?|Jack|Hansel|Peter Pan|Pinocchio
1|Whose nose grew when he lied?|Pinocchio|Peter Pan|Aladdin|Gepetto
1|How many bears did Goldilocks run into?|3|2|4|7
1|What did Little Miss Muffet sit on?|A tuffet|A wall|A chair|A spider
1|What did Humpty Dumpty sit on?|A wall|A hill|A horse|A roof
1|Which vegetable makes your eyes water when you cut it?|Onion|Potato|Celery|Pepper
1|What do you put in a toaster?|Bread|Soup|Ice|Eggs
1|What''s sushi usually wrapped in?|Seaweed|Lettuce|Bacon|Paper
1|What nut is used to make peanut butter?|Peanut|Almond|Cashew|Walnut
1|What''s the main ingredient in an omelet?|Eggs|Flour|Cheese|Milk
1|What fruit is wine usually made from?|Grapes|Apples|Cherries|Plums
1|What do you call a dried grape?|Raisin|Prune|Date|Fig
1|What do you call a pickled cucumber?|A pickle|A relish|A caper|An olive
1|What instrument has 88 keys?|Piano|Accordion|Organ|Harp
1|How many strings does a regular guitar have?|6|4|5|8
1|Which one of these do you hit with sticks?|Drums|Trumpet|Violin|Flute
1|How many cards are in a deck, not counting jokers?|52|48|50|54
1|Which game piece can only move diagonally in chess?|Bishop|Rook|Knight|King
1|What do you yell when you win at bingo?|Bingo|Jackpot|Checkmate|Yahtzee
1|What do you call the big wheel you ride at a fair?|Ferris wheel|Fortune wheel|Water wheel|Hamster wheel
1|Which season comes after winter?|Spring|Summer|Fall|Monsoon
1|What do you call a scientist who studies the stars?|Astronomer|Astrologer|Geologist|Biologist
2|What''s the capital of Australia?|Canberra|Sydney|Melbourne|Perth
2|What''s the capital of Canada?|Ottawa|Toronto|Montreal|Vancouver
2|What''s the capital of Japan?|Tokyo|Kyoto|Osaka|Hiroshima
2|What''s the capital of Germany?|Berlin|Munich|Hamburg|Frankfurt
2|What''s the capital of Ireland?|Dublin|Belfast|Cork|Galway
2|What''s the capital of Texas?|Austin|Houston|Dallas|San Antonio', E'\n')) with ordinality z(l, n), lateral (select string_to_array(btrim(l, E' \r'), '|') s) y
on conflict (id) do update set level = excluded.level, q = excluded.q, a = excluded.a;

insert into dead.questions (id, level, q, a)
select 1000 + n, s[1]::int, s[2], s[3:6] from unnest(string_to_array('2|What''s the capital of Florida?|Tallahassee|Miami|Orlando|Tampa
2|What''s the capital of California?|Sacramento|Los Angeles|San Francisco|San Diego
2|What''s the capital of New York State?|Albany|New York City|Buffalo|Syracuse
2|Which is the smallest state by area?|Rhode Island|Delaware|Connecticut|New Jersey
2|Which is the largest state by area?|Alaska|Texas|California|Montana
2|Which state is Mount Rushmore in?|South Dakota|North Dakota|Wyoming|Montana
2|Which state is the Grand Canyon in?|Arizona|Utah|Colorado|Nevada
2|What''s the largest country in the world by area?|Russia|Canada|China|United States
2|What''s the smallest country in the world?|Vatican City|Monaco|San Marino|Liechtenstein
2|What''s the tallest mountain above sea level?|Mount Everest|K2|Kilimanjaro|Denali
2|Which country gave the U.S. the Statue of Liberty?|France|England|Italy|Spain
2|Which language do most people in Brazil speak?|Portuguese|Spanish|French|Italian
2|Which country has a maple leaf on its flag?|Canada|Lebanon|Norway|Switzerland
2|Which river runs through London?|Thames|Seine|Danube|Rhine
2|Which river runs through Paris?|Seine|Thames|Rhine|Tiber
2|Which city has canals instead of streets and lots of gondolas?|Venice|Naples|Milan|Florence
2|Which planet has the famous rings?|Saturn|Mars|Venus|Mercury
2|What''s the largest planet in our solar system?|Jupiter|Saturn|Neptune|Uranus
2|Which planet is called the Red Planet?|Mars|Jupiter|Venus|Mercury
2|Who was the first person to walk on the moon?|Neil Armstrong|Buzz Aldrin|John Glenn|Yuri Gagarin
2|What year did people first land on the moon?|1969|1959|1965|1972
2|What year did the Titanic sink?|1912|1905|1918|1923
2|What year did World War II end?|1945|1941|1943|1950
2|What year did the Berlin Wall come down?|1989|1979|1985|1995
2|What year did the Declaration of Independence get adopted?|1776|1765|1787|1812
2|Who was the first president of the United States?|George Washington|John Adams|Thomas Jefferson|Benjamin Franklin
2|Who was president during the Civil War?|Abraham Lincoln|Ulysses S. Grant|Andrew Jackson|James Madison
2|Who''s on the hundred dollar bill?|Benjamin Franklin|Alexander Hamilton|Andrew Jackson|Ulysses S. Grant
2|Who''s on the ten dollar bill?|Alexander Hamilton|Andrew Jackson|Thomas Jefferson|Ulysses S. Grant
2|How many stripes are on the American flag?|13|12|15|50
2|What''s the chemical symbol for gold?|Au|Ag|Go|Gd
2|What''s the chemical symbol for iron?|Fe|Ir|In|Fr
2|What is H2O better known as?|Water|Salt|Bleach|Sugar
2|What is table salt made of?|Sodium and chlorine|Carbon and oxygen|Iron and zinc|Hydrogen and helium
2|What''s the hardest natural material?|Diamond|Steel|Granite|Quartz
2|What gas do plants take in from the air?|Carbon dioxide|Oxygen|Nitrogen|Helium
2|At what Fahrenheit temperature does water freeze?|32|0|10|100
2|At what Fahrenheit temperature does water boil at sea level?|212|100|180|300
2|How many bones does an adult human have?|206|106|306|412
2|Where in your body is the smallest bone?|Ear|Nose|Finger|Toe
2|How many teeth does a full set of adult teeth have, with wisdom teeth?|32|28|30|36
2|Which blood type can be given to almost anybody?|O negative|AB positive|A positive|B negative
2|How many hearts does an octopus have?|3|1|2|8
2|What do you call a group of crows?|A murder|A gaggle|A school|A swarm
2|What do you call a group of wolves?|A pack|A pride|A murder|A pod
2|What do you call a female deer?|Doe|Buck|Mare|Ewe
2|What do you call a female sheep?|Ewe|Ram|Doe|Sow
2|Which mammal can truly fly?|Bat|Flying squirrel|Lemur|Platypus
2|Which of these mammals lays eggs?|Platypus|Beaver|Otter|Dolphin
2|What''s the biggest cat in the world?|Tiger|Lion|Jaguar|Leopard
2|A tomato is technically a what?|Fruit|Root|Seed|Leaf
2|What''s tofu made from?|Soybeans|Rice|Milk|Wheat
2|What''s hummus made from?|Chickpeas|Lentils|Black beans|Peas
2|What spice comes from the bark of a tree?|Cinnamon|Pepper|Paprika|Ginger
2|Which country did pizza come from?|Italy|Greece|United States|Turkey
2|Which pasta is shaped like little bow ties?|Farfalle|Penne|Rigatoni|Fusilli
2|What alcohol is in a margarita?|Tequila|Vodka|Gin|Whiskey
2|What alcohol is in a mojito?|Rum|Tequila|Vodka|Gin
2|What is sake made from?|Rice|Grapes|Potatoes|Barley
2|Who painted the Mona Lisa?|Leonardo da Vinci|Michelangelo|Vincent van Gogh|Pablo Picasso
2|Who painted The Starry Night?|Vincent van Gogh|Claude Monet|Pablo Picasso|Salvador Dali
2|Who painted the ceiling of the Sistine Chapel?|Michelangelo|Leonardo da Vinci|Raphael|Donatello
2|Which artist cut off part of his own ear?|Vincent van Gogh|Pablo Picasso|Claude Monet|Andy Warhol
2|Who wrote the Harry Potter books?|J.K. Rowling|J.R.R. Tolkien|Stephen King|C.S. Lewis
2|Who wrote The Cat in the Hat?|Dr. Seuss|Roald Dahl|Shel Silverstein|Maurice Sendak
2|Who wrote The Shining?|Stephen King|Dean Koontz|Edgar Allan Poe|Anne Rice
2|In The Wizard of Oz, what does the Tin Man want?|A heart|A brain|Courage|To go home
2|In The Wizard of Oz, what does the Scarecrow want?|A brain|A heart|Courage|A new hat
2|Which movie has the line "I''ll be back"?|The Terminator|Rocky|Die Hard|RoboCop
2|What kind of fish is Nemo?|Clownfish|Goldfish|Angelfish|Blue tang
2|What''s the name of the cowboy in Toy Story?|Woody|Buzz|Andy|Rex
2|What''s the name of the snowman in Frozen?|Olaf|Sven|Hans|Kristoff
2|Who directed Jaws?|Steven Spielberg|George Lucas|James Cameron|Alfred Hitchcock
2|What''s the name of the coffee shop in Friends?|Central Perk|Cafe Nervosa|The Peach Pit|Monk''s
2|What''s the name of the bar in Cheers?|Cheers|Moe''s|The Boar''s Nest|The Drunken Clam
2|What town do the Simpsons live in?|Springfield|Quahog|South Park|Bedrock
2|Which band sang "Hey Jude"?|The Beatles|The Rolling Stones|The Who|The Beach Boys
2|Who was called the King of Pop?|Michael Jackson|Elvis Presley|Prince|Stevie Wonder
2|Who was known as the King of Rock and Roll?|Elvis Presley|Chuck Berry|Little Richard|Buddy Holly
2|Which singer was born Stefani Germanotta?|Lady Gaga|Madonna|Katy Perry|Pink
2|How many holes are on a full golf course?|18|9|12|20
2|How long is a marathon, in miles?|26.2|20.5|13.1|30
2|How many players from one baseball team are on the field on defense?|9|8|10|11
2|How many players from one football team are on the field?|11|9|10|12
2|How many rings are on the Olympic flag?|5|4|6|7
2|In golf, what''s one under par called?|Birdie|Bogey|Eagle|Albatross
2|In tennis, what''s a score of zero called?|Love|Nil|Deuce|Duck
2|Which boxer was born Cassius Clay?|Muhammad Ali|Mike Tyson|Joe Frazier|George Foreman
2|Which sport has a pommel horse?|Gymnastics|Horse racing|Polo|Fencing
2|What does the Roman numeral X stand for?|10|5|50|100
2|What does the Roman numeral C stand for?|100|50|500|1,000
2|How many degrees are in a right angle?|90|45|180|360
2|How many degrees are in a full circle?|360|180|270|400
2|What''s the square root of 144?|12|11|13|14
2|What do you call a shape with five sides?|Pentagon|Hexagon|Octagon|Heptagon
2|How many ounces are in a pound?|16|8|12|20
2|How many cups are in a pint?|2|4|3|8
2|How many quarts are in a gallon?|4|2|8|6
2|What does CPU stand for on a computer?|Central processing unit|Computer power unit|Control program utility|Central print unit
2|What does ATM stand for?|Automated teller machine|Any time money|Automatic transfer method|Account to money
3|What''s the capital of Turkey?|Ankara|Istanbul|Izmir|Antalya
3|What''s the capital of Switzerland?|Bern|Zurich|Geneva|Basel
3|What''s the capital of Brazil?|Brasilia|Rio de Janeiro|Sao Paulo|Salvador
3|What''s the capital of New Zealand?|Wellington|Auckland|Christchurch|Queenstown
3|What''s the capital of Morocco?|Rabat|Casablanca|Marrakesh|Fez
3|What''s the capital of Vietnam?|Hanoi|Ho Chi Minh City|Da Nang|Hue
3|What''s the capital of Kentucky?|Frankfort|Louisville|Lexington|Bowling Green
3|What''s the capital of Vermont?|Montpelier|Burlington|Concord|Augusta', E'\n')) with ordinality z(l, n), lateral (select string_to_array(btrim(l, E' \r'), '|') s) y
on conflict (id) do update set level = excluded.level, q = excluded.q, a = excluded.a;

insert into dead.questions (id, level, q, a)
select 2000 + n, s[1]::int, s[2], s[3:6] from unnest(string_to_array('3|What''s the capital of South Dakota?|Pierre|Sioux Falls|Rapid City|Bismarck
3|What''s the capital of Nevada?|Carson City|Las Vegas|Reno|Henderson
3|What''s the capital of Illinois?|Springfield|Chicago|Peoria|Rockford
3|What''s the capital of Washington State?|Olympia|Seattle|Tacoma|Spokane
3|Which U.S. state has only one syllable?|Maine|Texas|Georgia|Utah
3|Which U.S. state borders only one other state?|Maine|Florida|Washington|Rhode Island
3|Which two South American countries have no coastline?|Bolivia and Paraguay|Peru and Chile|Uruguay and Ecuador|Colombia and Guyana
3|What''s the largest desert in the world, counting the frozen ones?|Antarctica|Sahara|Gobi|Arabian
3|What''s the largest island in the world?|Greenland|Madagascar|Borneo|New Guinea
3|What''s the deepest lake in the world?|Lake Baikal|Lake Superior|Lake Tanganyika|Crater Lake
3|Which of the Great Lakes is completely inside the United States?|Michigan|Superior|Huron|Erie
3|Which continent has no countries of its own?|Antarctica|Australia|South America|Africa
3|What''s the longest river in South America?|Amazon|Orinoco|Parana|Magdalena
3|Which country was once called Siam?|Thailand|Vietnam|Cambodia|Myanmar
3|Which country was once called Persia?|Iran|Iraq|Turkey|Syria
3|Which country was once called Ceylon?|Sri Lanka|Myanmar|Bangladesh|Nepal
3|What city was once called New Amsterdam?|New York|Boston|Philadelphia|Baltimore
3|What city was once called Constantinople?|Istanbul|Athens|Cairo|Rome
3|What''s the currency of Japan?|Yen|Yuan|Won|Baht
3|What''s the currency of India?|Rupee|Rial|Ringgit|Taka
3|What''s the currency of South Korea?|Won|Yen|Yuan|Dong
3|Which planet spins on its side?|Uranus|Neptune|Saturn|Venus
3|Which is the hottest planet in our solar system?|Venus|Mercury|Mars|Jupiter
3|What''s the largest moon of Saturn?|Titan|Europa|Ganymede|Triton
3|Who was the first person in space?|Yuri Gagarin|Neil Armstrong|Alan Shepard|John Glenn
3|What''s the most common gas in the air we breathe?|Nitrogen|Oxygen|Carbon dioxide|Argon
3|What''s the lightest element?|Hydrogen|Helium|Oxygen|Lithium
3|What''s the chemical symbol for silver?|Ag|Au|Si|Sr
3|What''s the chemical symbol for lead?|Pb|Le|Ld|Pt
3|What''s the chemical symbol for potassium?|K|P|Po|Pt
3|What metal is liquid at room temperature?|Mercury|Lead|Zinc|Tin
3|Bronze is mostly copper and what else?|Tin|Zinc|Iron|Nickel
3|Brass is mostly copper and what else?|Zinc|Tin|Lead|Silver
3|What does a seismograph measure?|Earthquakes|Wind|Rain|Air pressure
3|What does a barometer measure?|Air pressure|Wind speed|Humidity|Earthquakes
3|What does an entomologist study?|Insects|Words|Fish|Bones
3|What does an ornithologist study?|Birds|Fish|Fossils|Ears
3|What''s the study of the origin of words called?|Etymology|Entomology|Ecology|Phonics
3|What''s the fear of spiders called?|Arachnophobia|Agoraphobia|Acrophobia|Ophidiophobia
3|What''s the fear of heights called?|Acrophobia|Agoraphobia|Claustrophobia|Aerophobia
3|What''s the longest bone in the body?|Femur|Tibia|Humerus|Spine
3|What''s the medical name for the kneecap?|Patella|Scapula|Clavicle|Sternum
3|What''s the medical name for the collarbone?|Clavicle|Scapula|Patella|Ulna
3|What''s the medical name for the shoulder blade?|Scapula|Clavicle|Sternum|Femur
3|Which organ makes insulin?|Pancreas|Liver|Kidney|Spleen
3|Which vitamin does your skin make from sunlight?|Vitamin D|Vitamin C|Vitamin A|Vitamin K
3|A lack of which vitamin causes scurvy?|Vitamin C|Vitamin D|Vitamin B12|Vitamin A
3|How many chambers does the human heart have?|4|2|3|6
3|What do you call a group of owls?|A parliament|A murder|A congress|A jury
3|What do you call a baby swan?|Cygnet|Gosling|Owlet|Eaglet
3|What do you call a baby hare?|Leveret|Kit|Joey|Cub
3|What''s a male swan called?|Cob|Drake|Gander|Stag
3|Which bird lays the biggest eggs?|Ostrich|Emu|Albatross|Eagle
3|What''s the largest land carnivore?|Polar bear|Lion|Tiger|Grizzly bear
3|What color is a polar bear''s skin?|Black|White|Pink|Gray
3|How many legs does a lobster have, counting the claws?|10|6|8|12
3|Who painted The Last Supper?|Leonardo da Vinci|Michelangelo|Raphael|Caravaggio
3|Who painted The Scream?|Edvard Munch|Vincent van Gogh|Gustav Klimt|Salvador Dali
3|Who painted the melting clocks?|Salvador Dali|Pablo Picasso|Rene Magritte|Andy Warhol
3|Who sculpted The Thinker?|Auguste Rodin|Michelangelo|Donatello|Bernini
3|Who composed The Four Seasons?|Vivaldi|Bach|Mozart|Beethoven
3|Who composed Swan Lake?|Tchaikovsky|Chopin|Brahms|Mozart
3|Who composed "Fur Elise"?|Beethoven|Mozart|Bach|Chopin
3|Who wrote Frankenstein?|Mary Shelley|Bram Stoker|Edgar Allan Poe|H.G. Wells
3|Who wrote Dracula?|Bram Stoker|Mary Shelley|Edgar Allan Poe|Oscar Wilde
3|Who wrote 1984?|George Orwell|Aldous Huxley|Ray Bradbury|H.G. Wells
3|Who wrote Pride and Prejudice?|Jane Austen|Emily Bronte|Virginia Woolf|Louisa May Alcott
3|Who wrote To Kill a Mockingbird?|Harper Lee|Truman Capote|John Steinbeck|Mark Twain
3|Who wrote The Great Gatsby?|F. Scott Fitzgerald|Ernest Hemingway|John Steinbeck|William Faulkner
3|Who wrote Moby-Dick?|Herman Melville|Nathaniel Hawthorne|Jack London|Mark Twain
3|In Moby-Dick, who''s the captain chasing the whale?|Ahab|Nemo|Hook|Bligh
3|How many lines are in a sonnet?|14|12|10|16
3|How many syllables are in a haiku?|17|14|15|21
3|Who was the second president of the United States?|John Adams|Thomas Jefferson|James Madison|Benjamin Franklin
3|Which president served the most terms?|Franklin D. Roosevelt|Theodore Roosevelt|Ulysses S. Grant|Dwight Eisenhower
3|Who was the first president to resign?|Richard Nixon|Andrew Johnson|Lyndon Johnson|Warren Harding
3|Who''s on the fifty dollar bill?|Ulysses S. Grant|Andrew Jackson|Alexander Hamilton|Benjamin Franklin
3|How many justices sit on the U.S. Supreme Court?|9|7|11|12
3|How many U.S. senators are there?|100|50|435|538
3|Which amendment gave American women the right to vote?|19th|13th|15th|21st
3|Which amendment ended Prohibition?|21st|18th|19th|26th
3|Which ship brought the Pilgrims to America in 1620?|Mayflower|Santa Maria|Pinta|Bounty
3|Which ancient wonder is still standing?|Great Pyramid of Giza|Hanging Gardens of Babylon|Colossus of Rhodes|Lighthouse of Alexandria
3|Which volcano buried Pompeii?|Mount Vesuvius|Mount Etna|Krakatoa|Stromboli
3|What year was the Magna Carta sealed?|1215|1066|1315|1492
3|What year did the Battle of Hastings happen?|1066|1215|1415|1588
3|Who was the Greek god of the sea?|Poseidon|Zeus|Hades|Apollo
3|Who was the Greek god of the underworld?|Hades|Ares|Hermes|Poseidon
3|Who was the Roman god of war?|Mars|Mercury|Neptune|Vulcan
3|In Greek myth, who had snakes for hair?|Medusa|Athena|Helen|Pandora
3|What does the Roman numeral D stand for?|500|50|100|1,000
3|What''s the only even prime number?|2|4|0|6
3|How many sides does a dodecagon have?|12|10|20|8
3|What''s the longest side of a right triangle called?|Hypotenuse|Radius|Tangent|Median
3|How many furlongs are in a mile?|8|4|10|12
3|How many zeros are in a billion?|9|6|12|8
3|What nut is used to make marzipan?|Almond|Cashew|Hazelnut|Pistachio
3|What''s the most expensive spice by weight?|Saffron|Vanilla|Cardamom|Cinnamon
3|What''s couscous made from?|Wheat|Rice|Corn|Oats
3|What gives tonic water its bitter taste?|Quinine|Caffeine|Citric acid|Ginger
3|What berries give gin its flavor?|Juniper|Elderberry|Blueberry|Cranberry
3|What kind of milk is real buffalo mozzarella made from?|Water buffalo|Goat|Sheep|Yak
3|Which horse race comes first in the Triple Crown?|Kentucky Derby|Preakness|Belmont|Breeders'' Cup
3|How many points is a ringer worth in horseshoes?|3|1|2|5
3|What''s three strikes in a row in bowling called?|A turkey|A hat trick|A trifecta|A goose
3|In golf, what''s two under par on one hole called?|Eagle|Birdie|Albatross|Bogey
3|How many squares are on a chessboard?|64|49|81|100
3|How many dots are on a pair of dice, all together?|42|36|40|21', E'\n')) with ordinality z(l, n), lateral (select string_to_array(btrim(l, E' \r'), '|') s) y
on conflict (id) do update set level = excluded.level, q = excluded.q, a = excluded.a;

notify pgrst, 'reload schema';
