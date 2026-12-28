-- Word Link: a word-chain game. Server-side rules for Supabase (Postgres).
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
--
-- Everyone starts from the same word. Each new word has to come AFTER the last one and make a real
-- phrase or compound with it: Merry -> Christmas -> Break -> Out -> Law.
--
-- Solo: turns go around the room. 15 seconds a turn, 3 lives. A new link shows on every phone for
--   5 seconds; anyone can challenge it and the room votes. A good link is +1, a busted link or a
--   timeout costs a life. Last one standing gets +3, and the link with the most stars gets +2.
-- Team: 2 to 4 teams race for 60 seconds, each passing its own chain around its own players (Pass
--   if stuck). At the reveal, other teams challenge links and everyone votes; a link voted down is
--   the only one lost. Most good links wins the round.
-- Head to Head: two players, each with a chess clock (20, 30 or 40 seconds for the whole game). Your clock
--   runs only on your turn and pauses while a word is checked or voted on. A busted word costs 5 seconds
--   and you try again. Run out of time and you lose.
-- Bridge: two players race on their own phones from a start word to a finish word (Merry ... Shoe).
--   First to reach the finish wins, after the other side checks the chain. A busted link is cut out
--   (with everything after it) and the race picks up again with the time that was left.
--   Bridge also comes in a Free-for-all version (bridge_ffa): everyone races, rounds instead of best-of,
--   and a Teams version (bridge_team): each team passes one chain around (Pass if stuck) and races to the finish.
-- Co-op Bridge (coop, 1+ players): everyone is one team against one clock, crossing as many bridges as they can.
-- Hot Potato (potato, 3+ players): whoever holds the potato links a word, then throws it to anyone but the
--   person who threw it to them. A hidden fuse (60-90 s) blows up on whoever is holding it: they lose 1 of 3
--   lives, and the last one standing wins. Anyone can call Fake! on the newest word: the fuse pauses and 2 more
--   people (or everyone else, in a small game) must back it within 10 s. Backed up, the word is cut and the
--   potato goes back to the faker.

drop schema if exists link cascade;
create schema link;

create table link.starts (
  id   int primary key,
  word text not null
);

create table link.finishes (
  id   int primary key,
  word text not null
);

create table link.rooms (
  id          uuid primary key default gen_random_uuid(),
  code        text unique not null,
  host_id     uuid,
  phase       text not null default 'lobby',
  mode        text not null default 'solo',
  rounds      int not null default 3,
  teams       int not null default 2,
  clock       int not null default 20,
  untimed     boolean not null default false,   -- host option: no timer (1v1, Lives and every Bridge)
  round       int not null default 0,
  start_id    int,
  finish_id   int,
  finisher    uuid,
  remain_ms   int,
  used_starts int[] not null default '{}',
  deadline    timestamptz,
  starts_at   timestamptz,
  turn_pid    uuid,
  pending_id  bigint,
  fuse_ms     int,
  passer      uuid,
  held_link   bigint,
  boomed      uuid,
  coop_secs   int not null default 300,         -- Co-op Bridge: length of a run, its word pairs, the last score, best scores by length
  pairs       jsonb not null default '[]',
  res         jsonb,
  coop_best   jsonb not null default '{}',
  version     bigint not null default 0,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table link.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references link.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  team      int not null default 0,
  in_game   boolean not null default false,
  ord       int,
  lives     int not null default 3,
  duelist   boolean not null default false,
  bank_ms   int not null default 0,
  lane      int,
  out_at    int,
  score     int not null default 0,
  ready     boolean not null default false,
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on link.players (room_id);

create table link.teams (
  room_id  uuid not null references link.rooms(id) on delete cascade,
  t        int not null,
  wins     int not null default 0,
  total    int not null default 0,
  last     int not null default 0,
  turn_pid uuid,
  primary key (room_id, t)
);

create table link.links (
  id         bigint generated always as identity primary key,
  room_id    uuid not null references link.rooms(id) on delete cascade,
  team       int not null default 0,
  player_id  uuid not null,
  txt        text not null,
  norm       text not null,
  status     text not null default 'ok',
  challenged boolean not null default false,
  challenger uuid,
  created_at timestamptz not null default clock_timestamp()
);
create index on link.links (room_id);

create table link.votes (
  link_id   bigint not null references link.links(id) on delete cascade,
  player_id uuid not null,
  real      boolean not null,
  primary key (link_id, player_id)
);

create table link.stars (
  link_id   bigint not null references link.links(id) on delete cascade,
  player_id uuid not null,
  primary key (link_id, player_id)
);

drop table if exists public.link_pings;
create table public.link_pings (room_id uuid primary key, version bigint not null);
alter table public.link_pings enable row level security;
create policy "anyone can read pings" on public.link_pings for select using (true);
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.link_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create function link.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;
create function link.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;
create function link.norm(t text) returns text language sql immutable as $$
  select regexp_replace(lower(translate(coalesce(t, ''), 'áàâäãåéèêëíìîïóòôöõúùûüñç', 'aaaaaaeeeeiiiiooooouuuunc')), '[^a-z0-9]', '', 'g')
$$;

create function link.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update link.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.link_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function link.gen_code() returns text language plpgsql as $$
declare alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ'; c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from link.rooms where code = c);
  end loop;
  return c;
end $$;

create function link.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from link.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function link.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from link.players where room_id = rid and not has_left and link.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update link.rooms set host_id = nh where id = rid; end if;
end $$;

-- the team with the fewest players (lowest number on ties)
create function link.small_team(rid uuid) returns int language sql stable as $$
  select g from generate_series(0, (select teams from link.rooms where id = rid) - 1) g
   order by (select count(*) from link.players p where p.room_id = rid and not p.has_left and p.team = g), g limit 1
$$;

-- the word the next link has to follow
create function link.tail(rid uuid, tm int) returns text language sql stable as $$
  select coalesce((select txt from link.links where room_id = rid and team = tm and status = 'ok' order by id desc limit 1),
                  (select word from link.starts where id = (select start_id from link.rooms where id = rid)))
$$;

-- ---------------------------------------------------------------- solo turns
create function link.alive(rid uuid) returns setof link.players language sql stable as $$
  select * from link.players where room_id = rid and in_game and lives > 0 and not has_left order by ord
$$;

create function link.end_solo_round(rid uuid) returns void language plpgsql as $$
declare top int; rnd int;
begin
  select round into rnd from link.rooms where id = rid;
  update link.players set score = score + 3 where id in (select id from link.alive(rid)) and (select count(*) from link.alive(rid)) = 1;
  update link.players set out_at = coalesce(out_at, 999) where room_id = rid and in_game;
  select max(c) into top from (select count(*) c from link.stars s join link.links l on l.id = s.link_id
                                where l.room_id = rid and l.status = 'ok' group by s.link_id) q;
  if top is not null then
    update link.players p set score = score + 2 where p.id in (
      select l.player_id from link.links l where l.room_id = rid and l.status = 'ok'
         and (select count(*) from link.stars s where s.link_id = l.id) = top);
  end if;
  update link.rooms set phase = 'result', deadline = null, turn_pid = null, pending_id = null where id = rid;
end $$;

-- move the turn to the next player still in, or end the round
create function link.next_turn(rid uuid) returns void language plpgsql as $$
declare cur int; nxt uuid;
begin
  if (select count(*) from link.alive(rid)) <= 1 then perform link.end_solo_round(rid); return; end if;
  select ord into cur from link.players where id = (select turn_pid from link.rooms where id = rid);
  select id into nxt from link.alive(rid) where ord > coalesce(cur, -1) order by ord limit 1;
  if nxt is null then select id into nxt from link.alive(rid) order by ord limit 1; end if;
  update link.rooms set phase = 'play', turn_pid = nxt, pending_id = null, deadline = now() + interval '15 seconds' where id = rid;
end $$;

create function link.lose_life(pid uuid) returns void language plpgsql as $$
declare rid uuid; n int;
begin
  select room_id into rid from link.players where id = pid;
  select count(*) into n from link.players where room_id = rid and in_game and lives = 0;
  update link.players set lives = greatest(lives - 1, 0), out_at = case when lives <= 1 then n else out_at end where id = pid;
end $$;

-- a challenged link stays unless more voters call it fake than real
create function link.busted(lid bigint) returns boolean language sql stable as $$
  select (select count(*) from link.votes where link_id = lid and not real) > (select count(*) from link.votes where link_id = lid and real)
$$;

-- ---------------------------------------------------------------- head to head clocks
create function link.duelists(rid uuid) returns setof link.players language sql stable as $$
  select * from link.players where room_id = rid and in_game and duelist order by ord
$$;

create function link.duel_other(rid uuid, pid uuid) returns uuid language sql stable as $$
  select id from link.duelists(rid) where id <> pid limit 1
$$;

-- start a player's clock from whatever time they have left
create function link.duel_turn(rid uuid, pid uuid) returns void language plpgsql as $$
begin
  update link.rooms set phase = 'play', turn_pid = pid, pending_id = null,
    deadline = now() + make_interval(secs => (select bank_ms from link.players where id = pid) / 1000.0) where id = rid;
end $$;

create function link.end_duel(rid uuid, loser uuid) returns void language plpgsql as $$
begin
  update link.players set bank_ms = 0 where id = loser;
  update link.players set score = score + 1 where id = link.duel_other(rid, loser);
  update link.rooms set phase = 'result', deadline = null, turn_pid = null, pending_id = null where id = rid;
end $$;

-- ---------------------------------------------------------------- hot potato
-- how many people must call a word fake (counting whoever called it first): 3, or everyone else in a small game
create function link.potato_need(rid uuid, author uuid) returns int language sql stable as $$
  select greatest(1, least(3, (select count(*)::int from link.players
    where room_id = rid and in_game and not has_left and link.connected(last_seen) and id <> author)))
$$;

-- enough people backed the accusation: the word is cut and the potato goes back to whoever played it
create function link.potato_check(rid uuid) returns void language plpgsql as $$
declare rm link.rooms; lk link.links;
begin
  select * into rm from link.rooms where id = rid;
  if rm.phase <> 'accuse' then return; end if;
  select * into lk from link.links where id = rm.pending_id;
  if (select count(*) from link.votes where link_id = lk.id and not real) >= link.potato_need(rid, lk.player_id) then
    update link.links set status = 'bad' where id = lk.id;
    update link.rooms set phase = 'play', turn_pid = lk.player_id, passer = null, held_link = null, pending_id = null,
      deadline = now() + make_interval(secs => coalesce(rm.remain_ms, 0) / 1000.0), remain_ms = null where id = rid;
  end if;
end $$;

-- ---------------------------------------------------------------- rounds
create function link.begin_round(rid uuid) returns void language plpgsql as $$
declare rm link.rooms; sid int; n int; f int;
begin
  select * into rm from link.rooms where id = rid;
  select id into sid from link.starts where id <> all (rm.used_starts) order by random() limit 1;
  if sid is null then rm.used_starts := '{}'; select id into sid from link.starts order by random() limit 1; end if;
  if sid is null then raise exception 'No start words are loaded.'; end if;
  delete from link.links where room_id = rid;
  -- Hot Potato keeps lives from round to round; everything else starts fresh
  update link.players set ready = false, lives = case when rm.mode = 'potato' then lives else 3 end,
    out_at = case when rm.mode = 'potato' then out_at end where room_id = rid;
  update link.teams set last = 0 where room_id = rid;
  update link.rooms set round = rm.round + 1, start_id = sid, used_starts = rm.used_starts || sid, pending_id = null,
    finish_id = null, finisher = null, remain_ms = null where id = rid;
  if rm.mode in ('team', 'bridge_team') then
    update link.teams tm set turn_pid = (
      select id from link.players p where p.room_id = rid and p.in_game and p.team = tm.t and not p.has_left order by ord
      offset rm.round % greatest(1, (select count(*) from link.players q where q.room_id = rid and q.in_game and q.team = tm.t and not q.has_left)) limit 1)
     where tm.room_id = rid;
  end if;
  if rm.mode = 'team' then
    update link.rooms set phase = 'play', turn_pid = null, deadline = now() + interval '60 seconds' where id = rid;
  elsif rm.mode in ('bridge', 'bridge_ffa', 'bridge_team') then
    update link.rooms set phase = 'play', turn_pid = null, deadline = now() + interval '90 seconds',
      finish_id = (select f.id from link.finishes f where link.norm(f.word) <> (select link.norm(word) from link.starts where id = sid) order by random() limit 1)
     where id = rid;
  elsif rm.mode = 'coop' then perform link.coop_begin(rid);
  elsif rm.mode = 'potato' then
    f := 60000 + floor(random() * 30001)::int;
    update link.rooms set phase = 'play', fuse_ms = f, deadline = now() + make_interval(secs => f / 1000.0), passer = null, held_link = null,
      turn_pid = coalesce((select id from link.alive(rid) where id = rm.boomed), (select id from link.alive(rid) order by random() limit 1))
     where id = rid;
  elsif rm.mode = 'duel' then
    update link.players set bank_ms = rm.clock * 1000 where room_id = rid and in_game and duelist;
    perform link.duel_turn(rid, (select id from link.duelists(rid) offset rm.round % 2 limit 1));
  else
    select count(*) into n from link.players where room_id = rid and in_game;
    update link.rooms set phase = 'play', deadline = now() + interval '15 seconds',
      turn_pid = (select id from link.alive(rid) offset rm.round % greatest(1, (select count(*) from link.alive(rid))) limit 1)
     where id = rid;
  end if;
  -- 3-2-1 countdown before anyone can play; every clock starts after it
  update link.rooms set starts_at = now() + interval '3 seconds', deadline = deadline + interval '3 seconds' where id = rid;
end $$;

create function link.team_next(rid uuid, tm int) returns void language plpgsql as $$
declare cur int; nxt uuid;
begin
  select ord into cur from link.players where id = (select turn_pid from link.teams where room_id = rid and t = tm);
  select id into nxt from link.players where room_id = rid and in_game and team = tm and not has_left and ord > coalesce(cur, -1) order by ord limit 1;
  if nxt is null then select id into nxt from link.players where room_id = rid and in_game and team = tm and not has_left order by ord limit 1; end if;
  update link.teams set turn_pid = nxt where room_id = rid and t = tm;
end $$;

create function link.score_teams(rid uuid) returns void language plpgsql as $$
declare top int;
begin
  update link.links l set status = 'bad' where l.room_id = rid and l.challenged and link.busted(l.id);
  update link.teams tm set last = (select count(*) from link.links l where l.room_id = rid and l.team = tm.t and l.status = 'ok') where tm.room_id = rid;
  update link.teams set total = total + last where room_id = rid;
  select max(last) into top from link.teams where room_id = rid;
  if top > 0 then update link.teams set wins = wins + 1 where room_id = rid and last = top; end if;
  update link.players p set score = score + (select count(*) from link.links l where l.room_id = rid and l.player_id = p.id and l.status = 'ok')
   where p.room_id = rid and p.in_game;
  update link.rooms set phase = 'result', deadline = null where id = rid;
end $$;

-- after the review: a busted link (and everything built on it) is cut and the race goes on; otherwise the finisher wins
create function link.resolve_bridge(rid uuid) returns void language plpgsql as $$
declare rm link.rooms; lane_no int; cut bigint;
begin
  select * into rm from link.rooms where id = rid;
  select case when rm.mode = 'bridge_team' then team else lane end into lane_no from link.players where id = rm.finisher;
  select min(l.id) into cut from link.links l where l.room_id = rid and l.team = lane_no and l.challenged and link.busted(l.id);
  update link.players set ready = false where room_id = rid;
  if cut is not null then
    delete from link.links where room_id = rid and team = lane_no and id >= cut;
    update link.rooms set phase = 'play', finisher = null, deadline = now() + make_interval(secs => coalesce(rm.remain_ms, 0) / 1000.0), remain_ms = null where id = rid;
  else
    if rm.mode = 'bridge_team' then
      update link.teams set wins = wins + 1, last = (select count(*) from link.links where room_id = rid and team = lane_no and status = 'ok') where room_id = rid and t = lane_no;
      update link.teams set total = total + last where room_id = rid and t = lane_no;
      update link.players p set score = score + (select count(*) from link.links l where l.room_id = rid and l.player_id = p.id and l.status = 'ok')
       where p.room_id = rid and p.in_game and p.team = lane_no;
    else
      update link.players set score = score + 1 where id = rm.finisher;
    end if;
    update link.rooms set phase = 'result', deadline = null where id = rid;
  end if;
end $$;

-- ---------------------------------------------------------------- co-op bridge
-- Everyone is one team with one clock (coop_secs). The turn goes around; get from the start word to the finish word,
-- then a new pair comes up, and so on until time runs out. Each pair's links carry its number (0, 1, 2...) in links.team.
-- pairs: [{s, f, st}] with st open / done / skip / bad (a link in it was voted down). A run ends on 'result', never
-- 'done', so it isn't counted as anyone beating anyone in the trophy room.
create or replace function link.away(p link.players) returns boolean language sql stable as $$
  select p.has_left or coalesce((to_jsonb(p) ->> 'skipped')::boolean, false)
$$;

create or replace function link.coop_pair(rid uuid) returns void language plpgsql as $$
declare rm link.rooms; s link.starts; f link.finishes;
begin
  select * into rm from link.rooms where id = rid;
  select * into s from link.starts x where x.id <> all (rm.used_starts) order by random() limit 1;
  if not found then rm.used_starts := '{}'; select * into s from link.starts order by random() limit 1; end if;
  select * into f from link.finishes x where link.norm(x.word) <> link.norm(s.word)
     and not exists (select 1 from jsonb_array_elements(rm.pairs) e where e ->> 'f' = x.word) order by random() limit 1;
  if s.id is null or f.id is null then raise exception 'No more words are loaded.'; end if;
  update link.players set ready = false where room_id = rid;
  update link.rooms set start_id = s.id, finish_id = f.id, used_starts = rm.used_starts || s.id,
    pairs = rm.pairs || jsonb_build_array(jsonb_build_object('s', s.word, 'f', f.word, 'st', 'open')) where id = rid;
end $$;

create or replace function link.coop_begin(rid uuid) returns void language plpgsql as $$
begin
  update link.rooms set pairs = '[]', res = null, phase = 'play', deadline = now() + make_interval(secs => coop_secs),
    turn_pid = (select id from link.players p where p.room_id = rid and p.in_game and not link.away(p) order by random() limit 1) where id = rid;
  perform link.coop_pair(rid);
end $$;

create or replace function link.coop_next(rid uuid) returns void language plpgsql as $$
declare cur int; nxt uuid;
begin
  select ord into cur from link.players where id = (select turn_pid from link.rooms where id = rid);
  select id into nxt from link.players p where p.room_id = rid and p.in_game and not link.away(p)
   order by (p.ord > coalesce(cur, -1)) desc, p.ord limit 1;
  if nxt is not null then update link.rooms set turn_pid = nxt where id = rid; end if;
end $$;

create or replace function link.coop_word(rid uuid, pid uuid, w text, n text) returns void language plpgsql as $$
declare rm link.rooms; k int; fin boolean;
begin
  select * into rm from link.rooms where id = rid;
  k := jsonb_array_length(rm.pairs) - 1;
  fin := n = link.norm(rm.pairs -> k ->> 'f');
  if w = '' or n = '' then raise exception 'Type a word first.'; end if;
  if w ~ '\s' then raise exception 'One word at a time.'; end if;
  if length(w) > 20 then raise exception 'That word is too long.'; end if;
  if n = link.norm(rm.pairs -> k ->> 's') or exists (select 1 from link.links where room_id = rid and team = k and norm = n) then
    raise exception '"%" is already in the chain.', w;
  end if;
  if fin and not exists (select 1 from link.links where room_id = rid and team = k) then raise exception 'Put at least one word in between.'; end if;
  insert into link.links (room_id, team, player_id, txt, norm) values (rid, k, pid, initcap(w), n);
  if fin then
    update link.rooms set pairs = jsonb_set(pairs, array[k::text, 'st'], '"done"') where id = rid;
    perform link.coop_pair(rid);
  end if;
  perform link.coop_next(rid);
end $$;

create or replace function link.coop_undo(rid uuid, pid uuid) returns void language plpgsql as $$
declare rm link.rooms;
begin
  select * into rm from link.rooms where id = rid;
  if rm.phase <> 'play' then raise exception 'Nothing to undo.'; end if;
  if rm.turn_pid is distinct from pid then raise exception 'Wait for your turn.'; end if;
  delete from link.links where id = (select max(id) from link.links where room_id = rid and team = jsonb_array_length(rm.pairs) - 1);
end $$;

-- a new pair once more than half of the players ask
create or replace function link.coop_skip(rid uuid, pid uuid) returns void language plpgsql as $$
declare rm link.rooms;
begin
  select * into rm from link.rooms where id = rid;
  if rm.phase <> 'play' or rm.starts_at > now() or not exists (select 1 from link.players where id = pid and in_game) then raise exception 'You can''t skip right now.'; end if;
  update link.players set ready = not ready where id = pid;
  if (select count(*) filter (where p.ready) * 2 > count(*) from link.players p where p.room_id = rid and p.in_game and not link.away(p)) then
    update link.rooms set pairs = jsonb_set(pairs, array[(jsonb_array_length(pairs) - 1)::text, 'st'], '"skip"') where id = rid;
    perform link.coop_pair(rid);
  end if;
end $$;

create or replace function link.coop_score(rid uuid) returns void language plpgsql as $$
declare rm link.rooms; ps jsonb; n int; old int;
begin
  update link.links l set status = 'bad' where l.room_id = rid and l.challenged and link.busted(l.id);
  select * into rm from link.rooms where id = rid;
  select coalesce(jsonb_agg(case when e.v ->> 'st' = 'done' and exists (select 1 from link.links l where l.room_id = rid and l.team = e.i - 1 and l.status = 'bad')
                                 then e.v || '{"st":"bad"}' else e.v end order by e.i), '[]') into ps from jsonb_array_elements(rm.pairs) with ordinality e(v, i);
  select count(*) into n from jsonb_array_elements(ps) e where e ->> 'st' = 'done';
  old := (rm.coop_best ->> rm.coop_secs::text)::int;
  update link.players p set score = (select count(*) from link.links l where l.room_id = rid and l.player_id = p.id and l.status = 'ok'
     and ps -> l.team ->> 'st' <> 'skip') where p.room_id = rid and p.in_game;
  update link.rooms set pairs = ps, phase = 'result', deadline = null, turn_pid = null, res = jsonb_build_object('n', n, 'old', old),
    coop_best = rm.coop_best || jsonb_build_object(rm.coop_secs::text, greatest(n, coalesce(old, 0))) where id = rid;
end $$;

create or replace function link.coop_tick(rid uuid) returns boolean language plpgsql as $$
declare rm link.rooms;
begin
  select * into rm from link.rooms where id = rid;
  if rm.phase = 'play' and rm.deadline < now() then
    update link.players set ready = false where room_id = rid;
    -- nothing to check, or nobody else to check it: straight to the score
    if not exists (select 1 from jsonb_array_elements(rm.pairs) e where e ->> 'st' = 'done')
       or (select count(*) from link.players p where p.room_id = rid and p.in_game and not link.away(p)) < 2 then
      perform link.coop_score(rid);
    else
      update link.rooms set phase = 'review', deadline = null where id = rid;
    end if;
    return true;
  elsif rm.phase = 'play' and exists (select 1 from link.players p where p.id = rm.turn_pid and link.away(p)) then
    perform link.coop_next(rid);
    return (select turn_pid from link.rooms where id = rid) is distinct from rm.turn_pid;
  elsif rm.phase = 'review' and not exists (select 1 from link.players p where p.room_id = rid and p.in_game and not link.away(p) and not p.ready) then
    perform link.coop_score(rid);
    return true;
  end if;
  return false;
end $$;

create or replace function public.link_set_minutes(p_code text, p_token uuid, p_secs int) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase not in ('lobby', 'done') then raise exception 'Settings can only be changed between games.'; end if;
  if p_secs not in (180, 300, 600) then raise exception 'Pick 3, 5 or 10 minutes.'; end if;
  update link.rooms set coop_secs = p_secs where id = a.rid;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create function link.tick(rid uuid) returns void language plpgsql as $$
declare rm link.rooms; changed boolean := false; lk link.links;
begin
  select * into rm from link.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from link.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform link.pick_host(rid);
    if (select host_id from link.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.mode = 'coop' then changed := link.coop_tick(rid) or changed;
  elsif rm.mode = 'potato' then
    if rm.phase = 'play' and rm.deadline < now() then
      perform link.lose_life(rm.turn_pid);
      update link.rooms set phase = 'result', boomed = rm.turn_pid, deadline = null, pending_id = null where id = rid; changed := true;
    elsif rm.phase = 'play' and not exists (select 1 from link.alive(rid) where id = rm.turn_pid) then
      update link.rooms set turn_pid = (select id from link.alive(rid) order by random() limit 1), held_link = null, passer = null where id = rid; changed := true;
    elsif rm.phase = 'accuse' and rm.deadline < now() then
      delete from link.votes where link_id = rm.pending_id;
      update link.rooms set phase = 'play', deadline = now() + make_interval(secs => coalesce(rm.remain_ms, 0) / 1000.0), pending_id = null, remain_ms = null where id = rid;
      changed := true;
    end if;
  elsif rm.mode in ('bridge', 'bridge_ffa', 'bridge_team') then
    if rm.phase = 'play' and rm.deadline < now() then
      update link.rooms set phase = 'result', deadline = null, finisher = null where id = rid; changed := true;
    elsif rm.phase = 'review' and not exists (
         select 1 from link.players p where p.room_id = rid and p.in_game and not p.has_left and link.connected(p.last_seen) and not p.ready) then
      perform link.resolve_bridge(rid); changed := true;
    end if;
  elsif rm.mode = 'duel' then
    if rm.phase = 'play' and (rm.deadline < now() or exists (select 1 from link.players where id = rm.turn_pid and has_left)) then
      perform link.end_duel(rid, rm.turn_pid); changed := true;
    elsif rm.phase = 'check' and rm.deadline < now() then
      perform link.duel_turn(rid, link.duel_other(rid, (select player_id from link.links where id = rm.pending_id))); changed := true;
    elsif rm.phase = 'vote' then
      select * into lk from link.links where id = rm.pending_id;
      if rm.deadline < now() or not exists (
           select 1 from link.players p where p.room_id = rid and p.in_game and not p.has_left and link.connected(p.last_seen)
              and p.id <> lk.player_id and not exists (select 1 from link.votes v where v.link_id = lk.id and v.player_id = p.id)) then
        if link.busted(lk.id) then
          update link.links set status = 'bad' where id = lk.id;
          update link.players set bank_ms = greatest(0, bank_ms - 5000) where id = lk.player_id;
          if (select bank_ms from link.players where id = lk.player_id) <= 0 then
            perform link.end_duel(rid, lk.player_id);
          else
            perform link.duel_turn(rid, lk.player_id);
          end if;
        else
          perform link.duel_turn(rid, link.duel_other(rid, lk.player_id));
        end if;
        changed := true;
      end if;
    end if;
  elsif rm.mode = 'solo' then
    if rm.phase = 'play' and (rm.deadline < now() or not exists (select 1 from link.alive(rid) where id = rm.turn_pid)) then
      if exists (select 1 from link.alive(rid) where id = rm.turn_pid) then perform link.lose_life(rm.turn_pid); end if;
      perform link.next_turn(rid); changed := true;
    elsif rm.phase = 'check' and rm.deadline < now() then
      update link.players set score = score + 1 where id = (select player_id from link.links where id = rm.pending_id);
      perform link.next_turn(rid); changed := true;
    elsif rm.phase = 'vote' then
      select * into lk from link.links where id = rm.pending_id;
      if rm.deadline < now() or not exists (
           select 1 from link.players p where p.room_id = rid and p.in_game and not p.has_left and link.connected(p.last_seen)
              and p.id <> lk.player_id and not exists (select 1 from link.votes v where v.link_id = lk.id and v.player_id = p.id)) then
        if link.busted(lk.id) then
          update link.links set status = 'bad' where id = lk.id;
          perform link.lose_life(lk.player_id);
        else
          update link.players set score = score + 1 where id = lk.player_id;
        end if;
        perform link.next_turn(rid); changed := true;
      end if;
    end if;
  else
    if rm.phase = 'play' and rm.deadline < now() then
      update link.players set ready = false where room_id = rid;
      update link.rooms set phase = 'review', deadline = null where id = rid; changed := true;
    elsif rm.phase = 'review' and not exists (
         select 1 from link.players p where p.room_id = rid and p.in_game and not p.has_left and link.connected(p.last_seen) and not p.ready) then
      perform link.score_teams(rid); changed := true;
    end if;
  end if;
  if changed then perform link.bump(rid); end if;
end $$;

-- ---------------------------------------------------------------- no timer
-- With the timer off, a turn (or a race) never gets a deadline. In 1v1 both players are kept at 5 seconds in the
-- bank, so a busted word (which costs 5) loses the game.
create or replace function link.no_timer() returns trigger language plpgsql as $$
begin
  if new.untimed and new.phase = 'play' and new.mode in ('solo', 'duel', 'bridge', 'bridge_ffa', 'bridge_team') then
    new.deadline := null;
    new.remain_ms := null;
    if new.mode = 'duel' then update link.players set bank_ms = 5000 where room_id = new.id and in_game and duelist; end if;
  end if;
  return new;
end $$;
drop trigger if exists no_timer on link.rooms;
create trigger no_timer before update on link.rooms for each row execute function link.no_timer();

-- giving up a turn: costs a life in Lives, loses the game in 1v1
create or replace function link.give_up(rid uuid) returns void language plpgsql as $$
declare rm link.rooms;
begin
  select * into rm from link.rooms where id = rid for update;
  if not rm.untimed or rm.phase <> 'play' or rm.turn_pid is null then return; end if;
  if rm.mode = 'duel' then perform link.end_duel(rid, rm.turn_pid);
  elsif rm.mode = 'solo' then perform link.lose_life(rm.turn_pid); perform link.next_turn(rid);
  else return; end if;
  perform link.bump(rid);
end $$;

-- ---------------------------------------------------------------- what each phone sees
create function link.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm link.rooms; me link.players; open_all boolean;
begin
  select * into rm from link.rooms where id = rid;
  select * into me from link.players where id = pid;
  open_all := rm.mode not in ('team', 'bridge', 'bridge_ffa', 'bridge_team') or rm.phase not in ('play');
  return jsonb_build_object(
    'now', link.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'mode', rm.mode, 'rounds', rm.rounds, 'teams', rm.teams, 'clock', rm.clock, 'untimed', rm.untimed, 'round', rm.round, 'turn_pid', rm.turn_pid, 'pending_id', rm.pending_id,
      'start', (select word from link.starts where id = rm.start_id),
      'finish', (select word from link.finishes where id = rm.finish_id), 'finisher', rm.finisher, 'remain_ms', rm.remain_ms,
      'coop_secs', rm.coop_secs, 'pairs', rm.pairs, 'res', rm.res, 'best', rm.coop_best -> rm.coop_secs::text, 'fuse_ms', rm.fuse_ms, 'passer', rm.passer, 'held_link', rm.held_link, 'boomed', rm.boomed,
      'deadline', case when rm.deadline is not null then link.ms(rm.deadline) end,
      'starts_at', case when rm.starts_at is not null then link.ms(rm.starts_at) end),
    'links', (select coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'team', l.team, 'player_id', l.player_id, 'txt', l.txt, 'status', l.status,
        'challenged', l.challenged, 'challenger', l.challenger,
        'real', (select count(*) from link.votes v where v.link_id = l.id and v.real),
        'fake', (select count(*) from link.votes v where v.link_id = l.id and not v.real),
        'my_vote', (select v.real from link.votes v where v.link_id = l.id and v.player_id = pid),
        'stars', (select count(*) from link.stars s where s.link_id = l.id),
        'my_star', exists (select 1 from link.stars s where s.link_id = l.id and s.player_id = pid)) order by l.id), '[]'::jsonb)
      from link.links l where l.room_id = rid and (open_all or l.team = case when rm.mode in ('bridge', 'bridge_ffa') then me.lane else me.team end)),
    'teams', (select coalesce(jsonb_agg(jsonb_build_object('t', tm.t, 'wins', tm.wins, 'total', tm.total, 'last', tm.last, 'turn_pid', tm.turn_pid,
        'count', (select count(*) from link.links l where l.room_id = rid and l.team = tm.t and l.status <> 'bad'),
        'tail', link.tail(rid, tm.t)) order by tm.t), '[]'::jsonb)
      from link.teams tm where tm.room_id = rid),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'team', p.team, 'in_game', p.in_game,
        'ord', p.ord, 'lives', p.lives, 'duelist', p.duelist, 'bank_ms', p.bank_ms, 'lane', p.lane,
        'chain_len', (select count(*) from link.links l where l.room_id = rid and l.player_id = p.id and l.status <> 'bad'), 'out_at', p.out_at, 'score', p.score, 'ready', p.ready, 'connected', link.connected(p.last_seen))
        order by p.joined_at, p.id), '[]'::jsonb)
      from link.players p where p.room_id = rid and (not p.has_left or p.in_game)));
end $$;

create function link.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from link.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from link.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from link.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from link.rooms where id = rid for update skip locked;
  if found then update link.players set last_seen = now() where players.id = pid; end if;
end $$;

-- ---------------------------------------------------------------- public calls
create or replace function public.link_current_lobby() returns jsonb
language sql stable security definer set search_path = link, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from link.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from link.players where room_id = r.id and not has_left))
  from link.rooms r
  where exists (select 1 from link.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.link_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.link_pings where room_id in (select id from link.rooms where updated_at < now() - interval '12 hours');
  delete from link.rooms where updated_at < now() - interval '12 hours';
  insert into link.rooms (code) values (link.gen_code()) returning id into rid;
  insert into link.players (room_id, token, nickname, slot) values (rid, p_token, link.clean_nick(rid, p_nickname), 0) returning id into pid;
  update link.rooms set host_id = pid where id = rid;
  perform link.bump(rid);
  return link.state(rid, pid);
end $$;

create or replace function public.link_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare rm link.rooms; pid uuid; n int; s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from link.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from link.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update link.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from link.players where room_id = rm.id and not has_left;
    if n >= 16 then raise exception 'That lobby is full (16 players).'; end if;
    select min(g) into s from generate_series(0, 15) g
     where g not in (select slot from link.players where room_id = rm.id and (not has_left or in_game));
    insert into link.players (room_id, token, nickname, slot, team)
      values (rm.id, p_token, link.clean_nick(rm.id, p_nickname), coalesce(s, 0), link.small_team(rm.id)) returning id into pid;
  end if;
  perform link.bump(rm.id);
  return link.state(rm.id, pid);
end $$;

create or replace function public.link_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record;
begin
  a := link.auth(p_code, p_token);
  -- no timer to move things on, so someone whose phone has been gone for 45 seconds gives up their turn
  if exists (select 1 from link.rooms r join link.players p on p.id = r.turn_pid
              where r.id = a.rid and r.untimed and r.phase = 'play' and p.last_seen < now() - interval '45 seconds') then
    perform link.give_up(a.rid);
  end if;
  perform link.tick(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_settings(p_code text, p_token uuid, p_mode text, p_rounds int, p_teams int) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase not in ('lobby', 'done') then raise exception 'Settings can only be changed between games.'; end if;
  update link.rooms set mode = case when p_mode in ('solo', 'team', 'duel', 'bridge', 'bridge_ffa', 'bridge_team', 'potato', 'coop') then p_mode else rm.mode end,
    rounds = greatest(1, least(9, coalesce(p_rounds, rm.rounds))),
    teams = greatest(2, least(4, coalesce(p_teams, rm.teams))) where id = a.rid;
  update link.rooms set rounds = least(9, rounds + 1) where id = a.rid and mode in ('duel', 'bridge') and rounds % 2 = 0;
  if (select teams from link.rooms where id = a.rid) <> rm.teams then
    update link.players p set team = q.t
      from (select id, ((row_number() over (order by joined_at, id)) - 1)::int % (select teams from link.rooms where id = a.rid) t
              from link.players where room_id = a.rid and not has_left) q
     where p.id = q.id;
  end if;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

-- host taps a player to move them to the next team
create or replace function public.link_set_team(p_code text, p_token uuid, p_player uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick teams.'; end if;
  if rm.phase not in ('lobby', 'done') then raise exception 'Teams can only be changed between games.'; end if;
  update link.players set team = (team + 1) % rm.teams where id = p_player and room_id = a.rid;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_shuffle_teams(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick teams.'; end if;
  if rm.phase not in ('lobby', 'done') then raise exception 'Teams can only be changed between games.'; end if;
  update link.players p set team = q.t
    from (select id, ((row_number() over (order by random())) - 1)::int % rm.teams t from link.players
           where room_id = a.rid and not has_left) q
   where p.id = q.id;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_set_clock(p_code text, p_token uuid, p_clock int) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase not in ('lobby', 'done') then raise exception 'Settings can only be changed between games.'; end if;
  if p_clock not in (20, 30, 40) then raise exception 'Pick 20, 30 or 40 seconds.'; end if;
  update link.rooms set clock = p_clock where id = a.rid;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_set_timer(p_code text, p_token uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase not in ('lobby', 'done') then raise exception 'Settings can only be changed between games.'; end if;
  update link.rooms set untimed = not coalesce(p_on, true) where id = a.rid;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_give_up(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.phase <> 'play' or rm.turn_pid is distinct from a.pid then raise exception 'It''s not your turn.'; end if;
  if rm.starts_at > now() then raise exception 'Wait for GO!'; end if;
  perform link.give_up(a.rid);
  return link.state(a.rid, a.pid);
end $$;

-- host taps a player to put them in (or take them out of) the head-to-head ring
create or replace function public.link_pick_duelist(p_code text, p_token uuid, p_player uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; pl link.players;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick who plays.'; end if;
  if rm.phase not in ('lobby', 'done') then raise exception 'Players can only be picked between games.'; end if;
  select * into pl from link.players where id = p_player and room_id = a.rid and not has_left;
  if not found then raise exception 'That player left.'; end if;
  if not pl.duelist and (select count(*) from link.players where room_id = a.rid and duelist and not has_left) >= 2 then
    raise exception 'Two players are already in the ring. Tap one to take them out first.';
  end if;
  update link.players set duelist = not pl.duelist where id = pl.id;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; n int; empty int;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase not in ('lobby', 'done') and not (rm.mode = 'coop' and rm.phase = 'result') then return link.state(a.rid, a.pid); end if;
  select count(*) into n from link.players where room_id = a.rid and not has_left and link.connected(last_seen);
  if n < 2 and rm.mode <> 'coop' then raise exception 'You need at least 2 players to start.'; end if;
  if rm.mode = 'potato' and n < 3 then raise exception 'Hot Potato needs at least 3 players.'; end if;
  if rm.mode in ('team', 'bridge_team') then
    select count(*) into empty from generate_series(0, rm.teams - 1) g
     where not exists (select 1 from link.players p where p.room_id = a.rid and not p.has_left and link.connected(p.last_seen) and p.team = g);
    if empty > 0 then raise exception 'Every team needs at least one player.'; end if;
  end if;
  if rm.mode in ('duel', 'bridge') then
    update link.players set duelist = false where room_id = a.rid and (has_left or not link.connected(last_seen));
    update link.players set duelist = true where id in (
      select id from link.players where room_id = a.rid and not has_left and link.connected(last_seen) and not duelist order by joined_at, id
       limit greatest(0, 2 - (select count(*) from link.players where room_id = a.rid and duelist)));
    if (select count(*) from link.players where room_id = a.rid and duelist) <> 2 then raise exception 'This mode needs 2 players in the ring.'; end if;
  end if;
  update link.players set in_game = false, ord = null, score = 0, ready = false, lives = 3, out_at = null where room_id = a.rid;
  update link.players p set in_game = true, ord = q.o
    from (select id, (row_number() over (order by joined_at, id) - 1)::int o from link.players
           where room_id = a.rid and not has_left and link.connected(last_seen)) q
   where p.id = q.id;
  update link.players set lane = null where room_id = a.rid;
  update link.players p set lane = q.n
    from (select id, (row_number() over (order by ord) - 1)::int n from link.players where room_id = a.rid and in_game and (duelist or rm.mode = 'bridge_ffa')) q
   where p.id = q.id and rm.mode in ('bridge', 'bridge_ffa');
  delete from link.teams where room_id = a.rid;
  if rm.mode in ('team', 'bridge_team') then
    insert into link.teams (room_id, t) select a.rid, g from generate_series(0, rm.teams - 1) g;
  end if;
  update link.rooms set round = 0, boomed = null where id = a.rid;
  perform link.begin_round(a.rid);
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_word(p_code text, p_token uuid, p_word text) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; me link.players; w text := btrim(coalesce(p_word, '')); n text := link.norm(p_word); lid bigint; tm int;
begin
  a := link.auth(p_code, p_token);
  perform link.tick(a.rid);
  select * into rm from link.rooms where id = a.rid for update;
  select * into me from link.players where id = a.pid;
  if rm.phase <> 'play' then raise exception 'Hold on, it''s not time for a word.'; end if;
  if rm.starts_at > now() then raise exception 'Wait for GO!'; end if;
  if rm.mode not in ('team', 'bridge', 'bridge_ffa', 'bridge_team') and rm.turn_pid is distinct from a.pid then raise exception 'It''s not your turn.'; end if;
  if rm.mode in ('bridge', 'bridge_ffa') and me.lane is null then raise exception 'You''re watching this one.'; end if;
  if rm.mode in ('team', 'bridge_team') and (select turn_pid from link.teams where room_id = a.rid and t = me.team) is distinct from a.pid then
    raise exception 'It''s a teammate''s turn.';
  end if;
  if rm.mode = 'potato' and rm.held_link is not null then raise exception 'Throw the potato!'; end if;
  if rm.mode = 'coop' then perform link.coop_word(a.rid, a.pid, w, n); perform link.bump(a.rid); return link.state(a.rid, a.pid); end if;
  tm := case when rm.mode in ('team', 'bridge_team') then me.team when rm.mode in ('bridge', 'bridge_ffa') then me.lane else 0 end;
  if w = '' or n = '' then raise exception 'Type a word first.'; end if;
  if w ~ '\s' then raise exception 'One word at a time.'; end if;
  if length(w) > 20 then raise exception 'That word is too long.'; end if;
  if n = link.norm((select word from link.starts where id = rm.start_id))
     or exists (select 1 from link.links where room_id = a.rid and team = tm and status <> 'bad' and norm = n) then
    raise exception '"%" is already in the chain.', w;
  end if;
  if rm.mode in ('bridge', 'bridge_ffa', 'bridge_team') and n = link.norm((select word from link.finishes where id = rm.finish_id))
     and not exists (select 1 from link.links where room_id = a.rid and team = tm and status <> 'bad') then
    raise exception 'Put at least one word in between.';
  end if;
  insert into link.links (room_id, team, player_id, txt, norm) values (a.rid, tm, a.pid, initcap(w), n) returning id into lid;
  if rm.mode in ('bridge', 'bridge_ffa', 'bridge_team') then
    if n = link.norm((select word from link.finishes where id = rm.finish_id)) then
      update link.players set ready = false where room_id = a.rid;
      update link.rooms set phase = 'review', finisher = a.pid, deadline = null,
        remain_ms = greatest(0, (extract(epoch from (rm.deadline - now())) * 1000)::int) where id = a.rid;
    elsif rm.mode = 'bridge_team' then
      perform link.team_next(a.rid, me.team);
    end if;
  elsif rm.mode = 'potato' then
    update link.rooms set held_link = lid where id = a.rid;
  elsif rm.mode <> 'team' then
    if rm.mode = 'duel' then
      update link.players set bank_ms = greatest(0, (extract(epoch from (rm.deadline - now())) * 1000)::int) where id = a.pid;
    end if;
    update link.rooms set phase = 'check', pending_id = lid, deadline = now() + interval '5 seconds' where id = a.rid;
  else
    perform link.team_next(a.rid, me.team);
  end if;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_throw(p_code text, p_token uuid, p_to uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms;
begin
  a := link.auth(p_code, p_token);
  perform link.tick(a.rid);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.mode <> 'potato' or rm.phase <> 'play' then raise exception 'Hold on!'; end if;
  if rm.turn_pid is distinct from a.pid then raise exception 'You don''t have the potato.'; end if;
  if rm.held_link is null then raise exception 'Link a word first!'; end if;
  if p_to = a.pid or not exists (select 1 from link.alive(a.rid) where id = p_to) then raise exception 'Pick someone who''s still in.'; end if;
  if p_to = rm.passer and exists (select 1 from link.alive(a.rid) where id not in (a.pid, rm.passer)) then
    raise exception 'No throwing it straight back!';
  end if;
  update link.rooms set turn_pid = p_to, passer = a.pid, held_link = null where id = a.rid;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

-- call out the newest word: the fuse pauses while others back it up
create or replace function public.link_fake(p_code text, p_token uuid, p_link bigint) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; me link.players; lk link.links;
begin
  a := link.auth(p_code, p_token);
  perform link.tick(a.rid);
  select * into rm from link.rooms where id = a.rid for update;
  select * into me from link.players where id = a.pid;
  if rm.mode <> 'potato' then raise exception 'Not in this mode.'; end if;
  if rm.phase = 'accuse' then raise exception 'Someone already called one out.'; end if;
  if rm.phase <> 'play' or rm.starts_at > now() then raise exception 'Too late.'; end if;
  if not me.in_game then raise exception 'Only players in this game can call it.'; end if;
  select * into lk from link.links where room_id = a.rid and status = 'ok' order by id desc limit 1;
  if lk.id is distinct from p_link then raise exception 'Only the newest word can be called out.'; end if;
  if lk.player_id = a.pid then raise exception 'You can''t call out your own word.'; end if;
  insert into link.votes (link_id, player_id, real) values (lk.id, a.pid, false) on conflict (link_id, player_id) do update set real = false;
  update link.links set challenged = true, challenger = a.pid where id = lk.id;
  update link.rooms set phase = 'accuse', pending_id = lk.id, remain_ms = greatest(0, (extract(epoch from (rm.deadline - now())) * 1000)::int),
    deadline = now() + interval '10 seconds' where id = a.rid;
  perform link.potato_check(a.rid);
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_back(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; me link.players; lk link.links;
begin
  a := link.auth(p_code, p_token);
  perform link.tick(a.rid);
  select * into rm from link.rooms where id = a.rid for update;
  select * into me from link.players where id = a.pid;
  if rm.mode <> 'potato' or rm.phase <> 'accuse' then raise exception 'Too late.'; end if;
  select * into lk from link.links where id = rm.pending_id;
  if not me.in_game or lk.player_id = a.pid then raise exception 'You can''t back this one.'; end if;
  insert into link.votes (link_id, player_id, real) values (lk.id, a.pid, false) on conflict (link_id, player_id) do update set real = false;
  perform link.potato_check(a.rid);
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_undo(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; me link.players;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  select * into me from link.players where id = a.pid;
  if rm.mode = 'coop' then perform link.coop_undo(a.rid, a.pid); perform link.bump(a.rid); return link.state(a.rid, a.pid); end if;
  if rm.mode = 'bridge_team' and rm.phase = 'play' and me.in_game then
    if (select turn_pid from link.teams where room_id = a.rid and t = me.team) is distinct from a.pid then raise exception 'Wait for your turn.'; end if;
    delete from link.links where id = (select max(id) from link.links where room_id = a.rid and team = me.team);
  else
    if rm.mode not in ('bridge', 'bridge_ffa') or rm.phase <> 'play' or me.lane is null then raise exception 'Nothing to undo.'; end if;
    delete from link.links where id = (select max(id) from link.links where room_id = a.rid and team = me.lane);
  end if;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

-- Skip: a new pair (no points) once more than half of the racers ask (both, with two players)
create or replace function public.link_skip(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; me link.players;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  select * into me from link.players where id = a.pid;
  if rm.mode = 'coop' then perform link.coop_skip(a.rid, a.pid); perform link.bump(a.rid); return link.state(a.rid, a.pid); end if;
  if rm.mode not in ('bridge', 'bridge_ffa', 'bridge_team') or rm.phase <> 'play' or not me.in_game
     or (rm.mode <> 'bridge_team' and me.lane is null) then raise exception 'You can''t skip right now.'; end if;
  update link.players set ready = not ready where id = a.pid;
  if (select count(*) filter (where ready) * 2 > count(*) from link.players
       where room_id = a.rid and in_game and (lane is not null or rm.mode = 'bridge_team') and not has_left and link.connected(last_seen)) then
    update link.rooms set round = round - 1 where id = a.rid;
    perform link.begin_round(a.rid);
  end if;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_pass(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; me link.players;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  select * into me from link.players where id = a.pid;
  if rm.mode = 'coop' and rm.phase = 'play' and rm.turn_pid = a.pid then perform link.coop_next(a.rid); perform link.bump(a.rid); return link.state(a.rid, a.pid); end if;
  if rm.mode not in ('team', 'bridge_team') or rm.phase <> 'play' then raise exception 'You can''t pass right now.'; end if;
  if (select turn_pid from link.teams where room_id = a.rid and t = me.team) is distinct from a.pid then raise exception 'It''s a teammate''s turn.'; end if;
  perform link.team_next(a.rid, me.team);
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_challenge(p_code text, p_token uuid, p_link bigint) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; me link.players; lk link.links;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  select * into me from link.players where id = a.pid;
  select * into lk from link.links where id = p_link and room_id = a.rid;
  if not found then raise exception 'That link is gone.'; end if;
  if not me.in_game then raise exception 'Only players in this game can challenge.'; end if;
  if lk.player_id = a.pid then raise exception 'You can''t challenge your own link.'; end if;
  if rm.mode in ('bridge', 'bridge_ffa', 'bridge_team') then
    if rm.phase <> 'review' then raise exception 'Challenges happen once someone finishes.'; end if;
    if rm.mode = 'bridge_team' then
      if lk.team <> (select team from link.players where id = rm.finisher) then raise exception 'Only the finished chain gets checked.'; end if;
      if rm.mode <> 'coop' and lk.team = me.team then raise exception 'You can''t challenge your own team.'; end if;
    elsif lk.player_id <> rm.finisher then raise exception 'Only the finished chain gets checked.'; end if;
    if lk.challenged then return link.state(a.rid, a.pid); end if;
    update link.players set ready = false where room_id = a.rid;
  elsif rm.mode not in ('team', 'coop') then
    if rm.phase <> 'check' or rm.pending_id is distinct from lk.id then raise exception 'Too late to challenge that one.'; end if;
    update link.rooms set phase = 'vote', deadline = now() + interval '12 seconds' where id = a.rid;
  else
    if rm.phase <> 'review' then raise exception 'Challenges happen at the reveal.'; end if;
    if rm.mode <> 'coop' and lk.team = me.team then raise exception 'You can''t challenge your own team.'; end if;
    if lk.challenged then return link.state(a.rid, a.pid); end if;
    update link.players set ready = false where room_id = a.rid;
  end if;
  update link.links set challenged = true, challenger = a.pid where id = lk.id;
  insert into link.votes (link_id, player_id, real) values (lk.id, a.pid, false) on conflict (link_id, player_id) do update set real = false;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_vote(p_code text, p_token uuid, p_link bigint, p_real boolean) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; me link.players; lk link.links;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  select * into me from link.players where id = a.pid;
  select * into lk from link.links where id = p_link and room_id = a.rid;
  if not found or not lk.challenged then raise exception 'That link isn''t up for a vote.'; end if;
  if not me.in_game then raise exception 'Only players in this game can vote.'; end if;
  if not ((rm.mode in ('solo', 'duel') and rm.phase = 'vote' and rm.pending_id = lk.id) or (rm.mode in ('team', 'bridge', 'bridge_ffa', 'bridge_team', 'coop') and rm.phase = 'review')) then
    raise exception 'Voting is closed.';
  end if;
  if rm.mode <> 'team' and lk.player_id = a.pid then raise exception 'You can''t vote on your own link.'; end if;
  insert into link.votes (link_id, player_id, real) values (lk.id, a.pid, coalesce(p_real, true))
    on conflict (link_id, player_id) do update set real = excluded.real;
  perform link.bump(a.rid);
  perform link.tick(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_star(p_code text, p_token uuid, p_link bigint) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; me link.players; lk link.links;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  select * into me from link.players where id = a.pid;
  select * into lk from link.links where id = p_link and room_id = a.rid;
  if not found or lk.status = 'bad' then raise exception 'That link is gone.'; end if;
  if rm.mode <> 'solo' or rm.phase not in ('play', 'check', 'vote') then raise exception 'Stars are for solo rounds in play.'; end if;
  if not me.in_game or lk.player_id = a.pid then raise exception 'Star someone else''s link.'; end if;
  if exists (select 1 from link.stars where link_id = lk.id and player_id = a.pid) then
    delete from link.stars where link_id = lk.id and player_id = a.pid;
  else
    insert into link.stars (link_id, player_id) values (lk.id, a.pid);
  end if;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_ready(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.phase <> 'review' then return link.state(a.rid, a.pid); end if;
  update link.players set ready = true where id = a.pid and in_game;
  perform link.bump(a.rid);
  perform link.tick(a.rid);
  return link.state(a.rid, a.pid);
end $$;

-- host ends the reveal early (someone wandered off)
create or replace function public.link_score_now(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  if rm.phase <> 'review' then return link.state(a.rid, a.pid); end if;
  if rm.mode = 'coop' then perform link.coop_score(a.rid); elsif rm.mode in ('bridge', 'bridge_ffa', 'bridge_team') then perform link.resolve_bridge(a.rid); else perform link.score_teams(a.rid); end if;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; me link.players;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  select * into me from link.players where id = a.pid;
  if not me.in_game then raise exception 'Only players in this game can do that.'; end if;
  if rm.phase <> 'result' or rm.mode = 'coop' then return link.state(a.rid, a.pid); end if;
  if rm.mode = 'potato' then
    if (select count(*) from link.alive(a.rid)) <= 1 then update link.rooms set phase = 'done' where id = a.rid; else perform link.begin_round(a.rid); end if;
    perform link.bump(a.rid);
    return link.state(a.rid, a.pid);
  end if;
  -- 1v1 and Bridge are best-of: over as soon as someone has a majority of the games
  if (rm.mode in ('duel', 'bridge') and (select max(score) from link.players where room_id = a.rid and in_game and duelist) >= rm.rounds / 2 + 1)
     or (rm.mode not in ('duel', 'bridge') and rm.round >= rm.rounds) then
    update link.rooms set phase = 'done' where id = a.rid;
  else
    perform link.begin_round(a.rid);
  end if;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_back_to_lobby(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  delete from link.links where room_id = a.rid;
  update link.players set in_game = false, ord = null, ready = false where room_id = a.rid;
  update link.rooms set phase = 'lobby', deadline = null, turn_pid = null, pending_id = null, start_id = null, finish_id = null, finisher = null where id = a.rid;
  perform link.bump(a.rid);
  return link.state(a.rid, a.pid);
end $$;

create or replace function public.link_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = link, public, pg_temp as $$
declare a record; rm link.rooms; me link.players;
begin
  a := link.auth(p_code, p_token);
  select * into rm from link.rooms where id = a.rid for update;
  select * into me from link.players where id = a.pid;
  update link.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform link.pick_host(a.rid); end if;
  if rm.mode in ('team', 'bridge_team') and rm.phase = 'play' and (select turn_pid from link.teams where room_id = a.rid and t = me.team) = a.pid then
    perform link.team_next(a.rid, me.team);
  end if;
  perform link.bump(a.rid);
  perform link.tick(a.rid);
end $$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema link from anon, authenticated;
    grant select on public.link_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname = 'public' and p.proname like 'link\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

notify pgrst, 'reload schema';
-- Word Link start words: each one has lots of words that can come after it.
insert into link.starts (id, word) values
(0, 'Merry'),
(1, 'Back'),
(2, 'Fire'),
(3, 'Sun'),
(4, 'Hand'),
(5, 'Head'),
(6, 'Water'),
(7, 'Snow'),
(8, 'Rain'),
(9, 'Foot'),
(10, 'Book'),
(11, 'House'),
(12, 'Home'),
(13, 'Light'),
(14, 'Night'),
(15, 'Day'),
(16, 'Play'),
(17, 'School'),
(18, 'Door'),
(19, 'Key'),
(20, 'Air'),
(21, 'Sea'),
(22, 'Star'),
(23, 'Moon'),
(24, 'Horse'),
(25, 'Dog'),
(26, 'Ice'),
(27, 'Butter'),
(28, 'Pop'),
(29, 'Hot'),
(30, 'High'),
(31, 'Over'),
(32, 'Under'),
(33, 'Out'),
(34, 'Down'),
(35, 'Up'),
(36, 'Black'),
(37, 'White'),
(38, 'Red'),
(39, 'Green'),
(40, 'Blue'),
(41, 'Gold'),
(42, 'Big'),
(43, 'Super'),
(44, 'Happy'),
(45, 'Birthday'),
(46, 'Christmas'),
(47, 'Apple'),
(48, 'Peanut'),
(49, 'Candy'),
(50, 'Base'),
(51, 'Team'),
(52, 'Work'),
(53, 'Sand'),
(54, 'Shoe'),
(55, 'Paper'),
(56, 'Fish'),
(57, 'Bed'),
(58, 'Bath'),
(59, 'Stop'),
(60, 'Road'),
(61, 'Time'),
(62, 'Mail'),
(63, 'Ball'),
(64, 'Card'),
(65, 'Game'),
(66, 'Cup'),
(67, 'Tooth'),
(68, 'Hair'),
(69, 'Bubble'),
(70, 'Egg'),
(71, 'Honey'),
(72, 'Side'),
(73, 'Check'),
(74, 'Touch'),
(75, 'Field'),
(76, 'Coffee'),
(77, 'Movie'),
(78, 'Dream'),
(79, 'Love'),
(80, 'Lucky'),
(81, 'Pillow'),
(82, 'Turkey'),
(83, 'Pizza'),
(84, 'Snack'),
(85, 'Spring'),
(86, 'Summer'),
(87, 'Show'),
(88, 'Rock'),
(89, 'Party'),
(90, 'Brain'),
(91, 'Car'),
(92, 'Ship'),
(93, 'Gift'),
(94, 'Lunch'),
(95, 'Pet'),
(96, 'Farm'),
(97, 'Cookie'),
(98, 'Chicken'),
(99, 'Lemon')
on conflict (id) do update set word = excluded.word;
-- Word Link Bridge finish words: common second halves of phrases and compounds.
insert into link.finishes (id, word) values
(0, 'Ball'),
(1, 'Box'),
(2, 'Cake'),
(3, 'House'),
(4, 'Light'),
(5, 'Time'),
(6, 'Line'),
(7, 'Room'),
(8, 'Card'),
(9, 'Game'),
(10, 'Shop'),
(11, 'Book'),
(12, 'Fly'),
(13, 'Man'),
(14, 'Boat'),
(15, 'Bag'),
(16, 'Cup'),
(17, 'Car'),
(18, 'Dog'),
(19, 'Fish'),
(20, 'Bird'),
(21, 'Board'),
(22, 'Bell'),
(23, 'Bug'),
(24, 'Day'),
(25, 'Fire'),
(26, 'Field'),
(27, 'Ground'),
(28, 'Hat'),
(29, 'Head'),
(30, 'Hole'),
(31, 'Jar'),
(32, 'Key'),
(33, 'Land'),
(34, 'Mark'),
(35, 'Night'),
(36, 'Park'),
(37, 'Party'),
(38, 'Pie'),
(39, 'Pot'),
(40, 'Road'),
(41, 'Rock'),
(42, 'Shoe'),
(43, 'Show'),
(44, 'Stick'),
(45, 'Stone'),
(46, 'Storm'),
(47, 'Table'),
(48, 'Top'),
(49, 'Tree'),
(50, 'Truck'),
(51, 'Wall'),
(52, 'Water'),
(53, 'Way'),
(54, 'Work'),
(55, 'Yard'),
(56, 'Bread'),
(57, 'Cream'),
(58, 'Chair'),
(59, 'Pants')
on conflict (id) do update set word = excluded.word;
