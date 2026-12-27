-- Loose Screw: a yelling game on a falling-apart spaceship, for 2 to 10 players, with a secret saboteur (4 or more).
-- Server-side rules for Supabase (Postgres). Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
-- Your phone shows an order to yell; the button for it is on somebody else's phone. Four rounds, each one faster.
-- The saboteur can swap their order for a fake one, or just "miss" things. After each round the ship's log says what went
-- wrong but never who did it, and everybody votes. Crew wins by catching them or lasting all four rounds.

drop schema if exists screw cascade;
create schema screw;

create table screw.controls (
  id   int primary key,
  kind text not null,                          -- flip (on/off) | push | num (1 to 5) | pick (one of three)
  say  text not null,                          -- how it's yelled: "the Wobbler"
  verb text,                                   -- push: what you do to it
  opts text[]                                  -- what it can be set to
);

create table screw.rooms (
  id         uuid primary key default gen_random_uuid(),
  code       text unique not null,
  host_id    uuid,
  phase      text not null default 'lobby',    -- lobby | job | fly | meet | verdict | over
  mode       text not null default 'sab',      -- sab | team
  level      int not null default 2,           -- 1 easy, 2 normal, 3 hard
  round      int not null default 0,
  health     numeric not null default 100,
  sab_id     uuid,
  fake_at    timestamptz,                      -- when the saboteur can fake again
  starts_at  timestamptz,
  ends_at    timestamptz,
  verdict    jsonb,
  winner     text,                             -- crew | sab | none
  why        text,                             -- caught | survived | blew | left
  version    bigint not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table screw.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references screw.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  ready     boolean not null default false,
  vote      uuid,                              -- who they think it is; their own id means "not sure"
  score     int not null default 0,            -- 1 for everyone on the winning side (the Trophy Room reads this)
  has_left  boolean not null default false,
  skipped   boolean not null default false,    -- away, and the host went on without them
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on screw.players (room_id);

-- Who has which button this round, and what it's set to
create table screw.panel (
  room_id uuid not null references screw.rooms(id) on delete cascade,
  ctl     int not null,
  owner   uuid not null,
  val     text not null,
  primary key (room_id, ctl)
);

-- What each person is being told to yell right now
create table screw.orders (
  id      bigserial primary key,
  room_id uuid not null references screw.rooms(id) on delete cascade,
  by_id   uuid not null,
  ctl     int not null,
  val     text not null,
  fake    boolean not null default false,
  made_at timestamptz not null,
  ends_at timestamptz not null,
  unique (room_id, by_id)
);

-- Everything that went wrong
create table screw.log (
  id      bigserial primary key,
  room_id uuid not null references screw.rooms(id) on delete cascade,
  round   int not null,
  kind    text not null,                       -- stray (nobody was told to) | missed | wrong
  ctl     int not null,
  val     text not null,
  owner   uuid,
  by_id   uuid,
  fake    boolean not null default false
);
create index on screw.log (room_id);

drop table if exists public.screw_pings;
create table public.screw_pings (room_id uuid primary key, version bigint not null);
alter table public.screw_pings enable row level security;
create policy "anyone can read pings" on public.screw_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.screw_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- the buttons
insert into screw.controls (id, kind, say, verb, opts)
select 100 + n, 'flip', w, null, array['ON', 'OFF'] from unnest(array['the Space Toaster', 'the Disco Lights', 'the Fog Machine', 'the Wi-Fi', 'the Ceiling Fan', 'the Bubble Machine',
  'the Night Light', 'the Hot Tub', 'the Popcorn Maker', 'the Karaoke Machine', 'the Robot Butler', 'the Lava Lamp', 'the Leaf Blower', 'the Force Field', 'the Air Horn', 'the Seat Warmers',
  'the Espresso Machine', 'the Alien Radio']) with ordinality u(w, n)
union all
select 200 + n, 'push', split_part(w, '|', 2), split_part(w, '|', 1), array['go'] from unnest(array['Flush|the Moon Toilet', 'Feed|the Laser Hamster', 'Honk|the Space Goose', 'Launch|the Pickles', 'Poke|the Engine',
  'Wake up|the Captain', 'Drop|the Anchor', 'Ring|the Dinner Bell', 'Fire|the Confetti Cannon', 'Release|the Bees', 'Kick|the Reactor', 'Squeeze|the Fuel Sponge', 'Pet|the Ship Cat', 'Slap|the Radar',
  'Shake|the Snow Globe', 'Tickle|the Robot', 'Eject|the Couch', 'Water|the Space Cactus']) with ordinality u(w, n)
union all
select 300 + n, 'num', w, null, array['1', '2', '3', '4', '5'] from unnest(array['the Wobbler', 'Gravity', 'the Cheese Level', 'the Turbo Noodle', 'the Spice Level', 'the Ketchup Pressure', 'the Moon Juice',
  'the Nap Timer', 'the Banana Meter', 'the Sock Dryer', 'the Thermostat', 'the Wiggle Dial', 'the Slime Tank', 'the Bass Booster', 'the Oxygen Mixer', 'the Gravy Pump', 'the Zoom Knob', 'the Itch Scratcher']) with ordinality u(w, n)
union all
select 400 + n, 'pick', split_part(w, '|', 1), null, string_to_array(split_part(w, '|', 2), ',') from unnest(array['the Soup|Hot,Cold,Angry', 'the Thruster|Up,Down,Sideways', 'the Captain''s Hat|Big,Small,Fancy',
  'the Shields|Red,Green,Blue', 'the Music|Jazz,Polka,Metal', 'the Space Suit|Tight,Loose,Sparkly', 'the Wipers|Slow,Fast,Crazy', 'the Pizza Oven|Thin,Thick,Burnt', 'the Alien Translator|Nice,Rude,Pirate',
  'the Steering Wheel|Left,Right,Both', 'the Mood Ring|Happy,Sad,Hungry', 'the Ship Smell|Lemon,Bacon,Feet']) with ordinality u(w, n);

-- "Set the Wobbler to 3"
create or replace function screw.words(c int, v text) returns text language sql stable as $$
  select case kind when 'flip' then 'Turn ' || lower(v) || ' ' || say when 'push' then verb || ' ' || say else 'Set ' || say || ' to ' || v end from screw.controls where id = c
$$;

-- ---------------------------------------------------------------- helpers
create or replace function screw.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function screw.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function screw.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function screw.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update screw.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.screw_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function screw.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from screw.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function screw.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from screw.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function screw.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from screw.players where room_id = rid and not has_left and screw.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update screw.rooms set host_id = nh where id = rid; end if;
end $$;

create or replace function screw.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from screw.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from screw.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones deadlock with the scoring)
  if exists (select 1 from screw.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from screw.rooms where id = rid for update skip locked;
  if found then update screw.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;

-- Playing right now: here, and their phone has been heard from lately
create or replace function screw.active(p screw.players) returns boolean language sql stable as $$ select p.in_game and not p.has_left and not p.skipped and screw.connected(p.last_seen) $$;

-- ---------------------------------------------------------------- game flow

create or replace function screw.over(rid uuid, w text, y text) returns void language plpgsql as $$
declare s uuid;
begin
  select sab_id into s from screw.rooms where id = rid;
  delete from screw.orders where room_id = rid;
  update screw.players set score = case when w = 'crew' and id is distinct from s then 1 when w = 'sab' and id = s then 1 else 0 end where room_id = rid and in_game;
  update screw.rooms set phase = 'over', winner = w, why = y, health = greatest(0, health) where id = rid;
end $$;

-- A miss costs more with fewer people, since fewer orders are flying around. A fake costs one and a half misses.
create or replace function screw.hurt(rid uuid, times numeric) returns void language sql as $$
  update screw.rooms set health = health - times * 14.0 / greatest(2, (select count(*) from screw.players where room_id = rid and in_game and not has_left)) where id = rid
$$;

create or replace function screw.secs(rm screw.rooms) returns numeric language sql immutable as $$
  select (array[15, 13, 11, 9.5])[greatest(1, least(4, rm.round))] * (array[1.3, 1, 0.82])[rm.level]
$$;

-- Something for this person to yell: a button on somebody else's phone that nobody's yelling about yet
create or replace function screw.give(rid uuid, who uuid, is_fake boolean, t0 timestamptz) returns void language plpgsql as $$
declare rm screw.rooms; c record; v text;
begin
  select * into rm from screw.rooms where id = rid;
  select k.*, a.val into c from screw.panel a join screw.controls k on k.id = a.ctl join screw.players p on p.id = a.owner
   where a.room_id = rid and a.owner <> who and screw.active(p) and not exists (select 1 from screw.orders o where o.room_id = rid and o.ctl = a.ctl)
   order by (select count(*) from screw.orders o join screw.panel b on b.room_id = rid and b.ctl = o.ctl where o.room_id = rid and b.owner = a.owner) + random() * 2 limit 1;
  if c.id is null then return; end if;
  select x into v from unnest(c.opts) x where x <> c.val order by random() limit 1;
  insert into screw.orders (room_id, by_id, ctl, val, fake, made_at, ends_at) values (rid, who, c.id, v, is_fake, t0, t0 + make_interval(secs => case when is_fake then 11 else screw.secs(rm) end))
    on conflict (room_id, by_id) do update set id = excluded.id, ctl = excluded.ctl, val = excluded.val, fake = excluded.fake, made_at = excluded.made_at, ends_at = excluded.ends_at;
end $$;

-- A new round: everyone gets four new buttons, one of each kind
create or replace function screw.launch(rid uuid) returns void language plpgsql as $$
declare p record; k text; c screw.controls; t0 timestamptz := now() + interval '4 seconds'; rm screw.rooms;
begin
  update screw.players set in_game = true where room_id = rid and not in_game and not has_left and not skipped and screw.around(last_seen);      -- joined late: crew from here on
  update screw.players set vote = null, ready = false where room_id = rid;
  delete from screw.panel where room_id = rid; delete from screw.orders where room_id = rid;
  update screw.rooms set round = round + 1, phase = 'fly', verdict = null, starts_at = t0, ends_at = t0 + interval '60 seconds', fake_at = t0 + interval '6 seconds' where id = rid returning * into rm;
  for p in select id from screw.players where room_id = rid and in_game and not has_left and not skipped loop
    foreach k in array array['flip', 'push', 'num', 'pick'] loop
      select * into c from screw.controls where kind = k and id not in (select ctl from screw.panel where room_id = rid) order by random() limit 1;
      insert into screw.panel (room_id, ctl, owner, val) values (rid, c.id, p.id, case when k = 'push' then '' else c.opts[1 + floor(random() * cardinality(c.opts))::int] end);
    end loop;
  end loop;
  for p in select * from screw.players x where room_id = rid and screw.active(x) loop perform screw.give(rid, p.id, false, t0); end loop;
end $$;

-- Everybody votes at once. More than half on one person and they're accused.
create or replace function screw.count_votes(rid uuid) returns void language plpgsql as $$
declare rm screw.rooms; n int; t uuid; k int; hit boolean;
begin
  select * into rm from screw.rooms where id = rid;
  select count(*) into n from screw.players where room_id = rid and in_game and not has_left and vote is not null;
  select vote, count(*) into t, k from screw.players where room_id = rid and in_game and not has_left and vote is not null and vote <> id group by vote order by count(*) desc limit 1;
  if t is null or k * 2 <= n then t := null; end if;
  hit := t is not null and t = rm.sab_id;
  update screw.rooms set phase = 'verdict', health = greatest(1, health - case when t is not null and not hit then 12 else 0 end),
    verdict = jsonb_build_object('out', t, 'right', hit, 'votes', (select coalesce(jsonb_agg(jsonb_build_object('who', id, 'for', nullif(vote, id)) order by joined_at), '[]'::jsonb) from screw.players where room_id = rid and in_game and vote is not null)) where id = rid;
  if hit then perform screw.over(rid, 'crew', 'caught'); end if;
end $$;

create or replace function screw.all_done(rid uuid) returns boolean language sql stable as $$
  select exists (select 1 from screw.players where room_id = rid and in_game and not has_left and not skipped)
     and not exists (select 1 from screw.players p join screw.rooms r on r.id = p.room_id where p.room_id = rid and p.in_game and not p.has_left and not p.skipped
       and case r.phase when 'job' then not p.ready else p.vote is null end)
$$;

-- Moves things along on the server clock whenever any phone checks in.
create or replace function screw.tick(rid uuid) returns void language plpgsql as $$
declare rm screw.rooms; o record; changed boolean := false;
begin
  select * into rm from screw.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from screw.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform screw.pick_host(rid);
    if (select host_id from screw.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase in ('job', 'fly', 'meet', 'verdict') and (select count(*) from screw.players where room_id = rid and in_game and not has_left) < 2 then
    perform screw.over(rid, 'none', 'left'); changed := true;
  elsif rm.phase in ('job', 'fly', 'meet', 'verdict') and rm.sab_id is not null and exists (select 1 from screw.players where id = rm.sab_id and has_left) then
    perform screw.over(rid, 'crew', 'left'); changed := true;
  elsif rm.phase = 'job' and screw.all_done(rid) then perform screw.launch(rid); changed := true;
  elsif rm.phase = 'meet' and rm.mode = 'sab' and screw.all_done(rid) then perform screw.count_votes(rid); changed := true;
  elsif rm.phase = 'fly' and now() >= rm.starts_at then
    -- time's up on an order (a second of slack for slow wifi)
    for o in select q.*, b.owner, screw.active(p) and screw.active(y) both_here from screw.orders q join screw.panel b on b.room_id = rid and b.ctl = q.ctl
               join screw.players p on p.id = b.owner join screw.players y on y.id = q.by_id where q.room_id = rid and q.ends_at + interval '1 second' < now() loop
      delete from screw.orders where id = o.id; changed := true;
      if o.fake then update screw.rooms set fake_at = now() + interval '7 seconds' where id = rid;
      elsif o.both_here then
        insert into screw.log (room_id, round, kind, ctl, val, owner, by_id) values (rid, rm.round, 'missed', o.ctl, o.val, o.owner, o.by_id);
        perform screw.hurt(rid, 1);
      end if;
    end loop;
    if (select health from screw.rooms where id = rid) <= 0 then perform screw.over(rid, 'sab', 'blew');
    elsif now() >= rm.ends_at then
      delete from screw.orders where room_id = rid;
      if rm.round >= 4 then perform screw.over(rid, 'crew', 'survived'); else update screw.rooms set phase = 'meet' where id = rid; end if;
      changed := true;
    else
      for o in select x.id from screw.players x where x.room_id = rid and screw.active(x) and exists (select 1 from screw.panel b where b.room_id = rid and b.owner = x.id)
                 and not exists (select 1 from screw.orders q where q.room_id = rid and q.by_id = x.id) loop
        perform screw.give(rid, o.id, false, now()); changed := true;
      end loop;
    end if;
  end if;
  if changed then perform screw.bump(rid); end if;
end $$;

-- The ship's log for a round: what went wrong, never who. Strange things first.
create or replace function screw.report(rid uuid, rn int) returns jsonb language sql stable as $$
  select coalesce(jsonb_agg(jsonb_build_object('k', kind, 't', screw.words(ctl, val), 'n', n) order by case kind when 'stray' then 0 when 'missed' then 1 else 2 end, n desc, first), '[]'::jsonb)
  from (select kind, ctl, val, count(*) n, min(id) first from screw.log where room_id = rid and round = rn group by kind, ctl, val order by case kind when 'stray' then 0 when 'missed' then 1 else 2 end, count(*) desc, min(id) limit 9) z
$$;

create or replace function screw.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm screw.rooms; o screw.orders; sab boolean; fin boolean;
begin
  select * into rm from screw.rooms where id = rid; sab := coalesce(rm.sab_id = pid, false); fin := rm.phase = 'over';
  select * into o from screw.orders where room_id = rid and by_id = pid;
  return jsonb_build_object(
    'now', screw.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'mode', rm.mode, 'level', rm.level,
      'round', rm.round, 'health', ceil(greatest(0, rm.health)), 'starts_at', screw.ms(rm.starts_at), 'ends_at', screw.ms(rm.ends_at),
      'sab', sab, 'fake_at', case when sab then screw.ms(rm.fake_at) end,
      'order', case when rm.phase = 'fly' and o.id is not null then jsonb_build_object('id', o.id, 't', screw.words(o.ctl, o.val), 'from', screw.ms(o.made_at), 'to', screw.ms(o.ends_at)) || case when o.fake then '{"fake":true}'::jsonb else '{}'::jsonb end end,
      'panel', case when rm.phase in ('fly', 'meet') then (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'kind', c.kind, 'n', regexp_replace(c.say, '^the ', ''), 'verb', c.verb, 'opts', to_jsonb(c.opts), 'val', a.val) order by c.id % 7, c.id), '[]'::jsonb)
         from screw.panel a join screw.controls c on c.id = a.ctl where a.room_id = rid and a.owner = pid) end,
      'log', case when rm.phase in ('meet', 'verdict') then screw.report(rid, rm.round) end, 'verdict', case when rm.phase in ('verdict', 'over') then rm.verdict end,
      'winner', rm.winner, 'why', rm.why,
      'truth', case when fin and rm.sab_id is not null then jsonb_build_object('id', rm.sab_id,
         'fakes', (select coalesce(jsonb_agg(screw.words(ctl, val) order by id), '[]'::jsonb) from screw.log where room_id = rid and fake),
         'ignored', (select coalesce(jsonb_agg(screw.words(ctl, val) order by id), '[]'::jsonb) from screw.log where room_id = rid and kind = 'missed' and owner = rm.sab_id),
         'silent', (select coalesce(jsonb_agg(screw.words(ctl, val) order by id), '[]'::jsonb) from screw.log where room_id = rid and kind = 'missed' and by_id = rm.sab_id)) end),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'in_game', p.in_game, 'score', case when fin then p.score else 0 end,
        'done', case rm.phase when 'job' then p.ready when 'meet' then p.vote is not null else true end, 'vote', case when p.id = pid then p.vote end,
        'gone', p.has_left, 'skipped', p.skipped, 'connected', screw.connected(p.last_seen)) order by p.joined_at, p.id), '[]'::jsonb)
      from screw.players p where p.room_id = rid and (not p.has_left or (p.in_game and rm.phase <> 'lobby'))));
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.screw_current_lobby() returns jsonb
language sql stable security definer set search_path = screw, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from screw.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from screw.players where room_id = r.id and not has_left))
  from screw.rooms r
  where exists (select 1 from screw.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.screw_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.screw_pings where room_id in (select id from screw.rooms where updated_at < now() - interval '12 hours');
  delete from screw.rooms where updated_at < now() - interval '12 hours';
  insert into screw.rooms (code) values (screw.gen_code()) returning id into rid;
  insert into screw.players (room_id, token, nickname, slot) values (rid, p_token, screw.clean_nick(rid, p_nickname), 0) returning id into pid;
  update screw.rooms set host_id = pid where id = rid;
  perform screw.bump(rid);
  return screw.state(rid, pid);
end $$;

create or replace function public.screw_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare rm screw.rooms; pid uuid; s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from screw.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from screw.players where room_id = rm.id and token = p_token;
  if pid is not null then update screw.players set has_left = false, skipped = false, last_seen = now() where id = pid;
  else
    if (select count(*) from screw.players where room_id = rm.id and not has_left) >= 10 then raise exception 'That lobby is full (10 players).'; end if;
    select min(g) into s from generate_series(0, 11) g where g not in (select slot from screw.players where room_id = rm.id and (not has_left or in_game));
    insert into screw.players (room_id, token, nickname, slot) values (rm.id, p_token, screw.clean_nick(rm.id, p_nickname), coalesce(s, 0)) returning id into pid;
  end if;
  perform screw.bump(rm.id);
  return screw.state(rm.id, pid);
end $$;

create or replace function public.screw_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare a record;
begin
  a := screw.auth(p_code, p_token);
  perform screw.tick(a.rid);
  return screw.state(a.rid, a.pid);
end $$;

create or replace function public.screw_set_options(p_code text, p_token uuid, p_mode text default null, p_level int default null) returns jsonb
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare a record; rm screw.rooms;
begin
  a := screw.auth(p_code, p_token);
  select * into rm from screw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update screw.rooms set mode = case when p_mode in ('sab', 'team') then p_mode else mode end, level = case when p_level between 1 and 3 then p_level else level end where id = a.rid;
  perform screw.bump(a.rid);
  return screw.state(a.rid, a.pid);
end $$;

create or replace function public.screw_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare a record; rm screw.rooms; n int;
begin
  a := screw.auth(p_code, p_token);
  select * into rm from screw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return screw.state(a.rid, a.pid); end if;
  select count(*) into n from screw.players where room_id = a.rid and not has_left and not skipped and screw.around(last_seen);
  if n < 2 then raise exception 'You need at least 2 players to start.'; end if;
  if rm.mode = 'sab' and n < 4 then raise exception 'You need at least 4 players for a saboteur.'; end if;
  update screw.players set in_game = (not has_left and not skipped and screw.around(last_seen)), ready = false, vote = null, score = 0 where room_id = a.rid;
  delete from screw.log where room_id = a.rid;
  update screw.rooms set round = 0, health = 100, phase = 'job', winner = null, why = null, verdict = null,
    sab_id = case when rm.mode = 'sab' then (select id from screw.players where room_id = a.rid and in_game order by random() limit 1) end where id = a.rid;
  if rm.mode = 'team' then perform screw.launch(a.rid); end if;
  perform screw.bump(a.rid);
  return screw.state(a.rid, a.pid);
end $$;

create or replace function public.screw_ready(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare a record;
begin
  a := screw.auth(p_code, p_token);
  perform 1 from screw.rooms where id = a.rid for update;
  update screw.players set ready = true where id = a.pid and in_game;
  perform screw.bump(a.rid); perform screw.tick(a.rid);
  return screw.state(a.rid, a.pid);
end $$;

-- Somebody worked one of their own buttons.
create or replace function public.screw_press(p_code text, p_token uuid, p_round int, p_ctl int, p_val text) returns jsonb
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare a record; rm screw.rooms; b screw.panel; c screw.controls; o screw.orders;
begin
  a := screw.auth(p_code, p_token);
  select * into rm from screw.rooms where id = a.rid for update;
  select * into b from screw.panel where room_id = a.rid and ctl = p_ctl and owner = a.pid;
  select * into c from screw.controls where id = p_ctl;
  if rm.phase <> 'fly' or rm.round <> p_round or b.ctl is null or not (p_val = any (c.opts)) or now() < rm.starts_at or now() > rm.ends_at then return screw.state(a.rid, a.pid); end if;
  if c.kind <> 'push' then
    if b.val = p_val then return screw.state(a.rid, a.pid); end if;                  -- it was already like that
    update screw.panel set val = p_val where room_id = a.rid and ctl = p_ctl;
  end if;
  select * into o from screw.orders where room_id = a.rid and ctl = p_ctl;
  if o.id is not null and o.val = p_val then
    delete from screw.orders where id = o.id;
    if o.fake then                                                                    -- fell for it
      insert into screw.log (room_id, round, kind, ctl, val, owner, by_id, fake) values (a.rid, rm.round, 'stray', p_ctl, p_val, a.pid, o.by_id, true);
      perform screw.hurt(a.rid, 1.5 * greatest(1, (select count(*) from screw.players where room_id = a.rid and in_game and not has_left) / 6.0));      -- one saboteur against a big crew needs it
      update screw.rooms set fake_at = now() + interval '7 seconds' where id = a.rid;
    end if;
    perform screw.give(a.rid, o.by_id, false, now());
  elsif o.id is not null and not o.fake then
    insert into screw.log (room_id, round, kind, ctl, val, owner, by_id) values (a.rid, rm.round, 'wrong', o.ctl, o.val, a.pid, o.by_id);
    perform screw.hurt(a.rid, 0.5);
  else
    insert into screw.log (room_id, round, kind, ctl, val, owner) values (a.rid, rm.round, 'stray', p_ctl, p_val, a.pid);
    perform screw.hurt(a.rid, 0.75);
  end if;
  perform screw.bump(a.rid); perform screw.tick(a.rid);
  return screw.state(a.rid, a.pid);
end $$;

-- The saboteur swaps their order for one that's made up.
create or replace function public.screw_fake(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare a record; rm screw.rooms;
begin
  a := screw.auth(p_code, p_token);
  select * into rm from screw.rooms where id = a.rid for update;
  if rm.phase = 'fly' and rm.sab_id = a.pid and now() >= rm.fake_at and now() >= rm.starts_at and not exists (select 1 from screw.orders where room_id = a.rid and by_id = a.pid and fake) then
    delete from screw.orders where room_id = a.rid and by_id = a.pid;
    perform screw.give(a.rid, a.pid, true, now());
    perform screw.bump(a.rid);
  end if;
  return screw.state(a.rid, a.pid);
end $$;

-- p_for is who you think it is, or null for "not sure".
create or replace function public.screw_vote(p_code text, p_token uuid, p_round int, p_for uuid default null) returns jsonb
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare a record; rm screw.rooms;
begin
  a := screw.auth(p_code, p_token);
  select * into rm from screw.rooms where id = a.rid for update;
  if rm.phase = 'meet' and rm.mode = 'sab' and rm.round = p_round and (p_for is null or exists (select 1 from screw.players where id = p_for and room_id = a.rid and in_game and not has_left)) then
    update screw.players set vote = coalesce(p_for, id) where id = a.pid and in_game and vote is null;
    perform screw.bump(a.rid); perform screw.tick(a.rid);
  end if;
  return screw.state(a.rid, a.pid);
end $$;

create or replace function public.screw_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare a record; rm screw.rooms;
begin
  a := screw.auth(p_code, p_token);
  select * into rm from screw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if rm.phase = 'verdict' or (rm.phase = 'meet' and rm.mode = 'team') then perform screw.launch(a.rid); perform screw.bump(a.rid); end if;
  return screw.state(a.rid, a.pid);
end $$;

create or replace function public.screw_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare a record; rm screw.rooms;
begin
  a := screw.auth(p_code, p_token);
  select * into rm from screw.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update screw.players set in_game = false, score = 0, ready = false, vote = null where room_id = a.rid;
    delete from screw.orders where room_id = a.rid; delete from screw.panel where room_id = a.rid; delete from screw.log where room_id = a.rid;
    update screw.rooms set phase = 'lobby', round = 0, health = 100, sab_id = null, winner = null, why = null, verdict = null where id = a.rid;
    perform screw.bump(a.rid);
  end if;
  return screw.state(a.rid, a.pid);
end $$;

create or replace function public.screw_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = screw, public, pg_temp as $$
declare a record; rm screw.rooms;
begin
  a := screw.auth(p_code, p_token);
  select * into rm from screw.rooms where id = a.rid for update;
  update screw.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform screw.pick_host(a.rid); end if;
  perform screw.bump(a.rid);
  perform screw.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- joining in with the rest of Game Night
-- Chat and emotes, the host's Skip button, keeping the real host, and the Trophy Room. Each part only if it's there.
do $go$
declare f record; d text;
begin
  for f in select p.oid, n.nspname || '.' || p.proname nm from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where (n.nspname = 'public' and p.proname = 'gnaway_skip') or (n.nspname = 'gnsay' and p.proname = 'me') loop
    d := pg_get_functiondef(f.oid);
    if position('''screw''' in d) = 0 then execute regexp_replace(d, '(''tale''(,''[a-z]+'')*)\]', '\1,''screw'']'); end if;
  end loop;
  if to_regprocedure('gnhost.remember()') is not null then
    alter table screw.rooms add column if not exists main_host uuid;
    drop trigger if exists gn_remember_host on screw.rooms;
    create trigger gn_remember_host before insert or update of host_id on screw.rooms for each row execute function gnhost.remember();
    drop trigger if exists gn_give_host_back on screw.players;
    create trigger gn_give_host_back after update of last_seen on screw.players for each row when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
  if to_regprocedure('gnstat.ended()') is not null then
    drop trigger if exists gn_ended on screw.rooms;
    create constraint trigger gn_ended after update of phase on screw.rooms deferrable initially deferred for each row
      when (old.phase is distinct from new.phase and new.phase = 'over') execute function gnstat.ended();
  end if;
end $go$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema screw from anon, authenticated;
    grant select on public.screw_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'screw\_%' loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

notify pgrst, 'reload schema';
