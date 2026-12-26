-- Station Zero: a talking space-station hunt for 1 to 4 players. Server-side rules for Supabase (Postgres).
-- It follows the rules of a 1992 electronic board game; the map, name and wording here are our own.
-- Safe to re-run: it rebuilds only this game's own schema (games in progress are wiped).
--
-- A virus has taken over the station and is hiding in one of its 24 rooms. Commandos search rooms for
-- access cards (to open red, blue and yellow rooms), their probe (a second piece to search with) and three
-- anti-virus devices. The first commando to stand in the virus's room with all three devices and press the
-- right termination button wins. If the clock runs out first, the virus wins and everyone loses.
-- The clock is never shown; the station only calls out warnings.
--
-- Buttons are 0, 1, 2 and R, stored here as 0, 1, 2, 3.

drop schema if exists szero cascade;
create schema szero;

create table szero.nodes (
  id     text primary key,
  kind   text not null,        -- bay | pad | room
  sector text,                 -- red | yellow | green | blue; null for the link pads between sectors
  color  text,                 -- a room's door color (the access card it needs), or a bay's owner color
  code   text,                 -- a room's 3-digit code, digits 0-2
  x      int not null,
  y      int not null
);
create table szero.edges (
  a text not null,
  b text not null,
  primary key (a, b)
);

create table szero.rooms (
  id          uuid primary key default gen_random_uuid(),
  code        text unique not null,
  host_id     uuid,
  phase       text not null default 'lobby',     -- lobby | play | over
  skill       int not null default 0,            -- 0 longest clock, 1 shorter, 2 shortest (and no sector shutdowns)
  mode        text not null default 'ffa',       -- ffa: one winner, like the original | teams: two sides | coop: everyone against the virus
  turn_id     uuid,
  turn_piece  text,                              -- commando | probe
  turn_from   text,                              -- where the piece stood when its move began
  turn_at     timestamptz,
  virus_node  text,                              -- secret
  term_btn    int,                               -- secret: the button that terminates the virus
  hazards     text[] not null default '{}',      -- secret: rooms that are usually trapped
  closed      text[] not null default '{}',      -- sectors that have shut down
  ends_at     timestamptz,                       -- when the virus wins; never sent to phones
  last_warn   int,
  last_zap    timestamptz,
  pending     jsonb,                             -- someone has to press buttons: a virus attack, a player attack, or the final battle
  events      jsonb not null default '[]',       -- recent things the station and the virus said
  event_seq   int not null default 0,
  winner_id   uuid,
  outcome     text,                              -- commando | virus
  version     bigint not null default 0,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table szero.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references szero.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,                        -- 0 red, 1 yellow, 2 green, 3 blue
  playing   boolean not null default false,
  secret    text not null default '00',          -- my 2-digit code; hearing it after a search means the virus is in that room
  pos       text,
  has_probe boolean not null default false,
  probe_pos text,
  cards     text[] not null default '{green}',
  avds      text[] not null default '{}',        -- negatron | disruptor | decoder
  last_c    text,                                -- the room my commando searched last (searching it again straight away finds nothing)
  last_p    text,
  trapped_in text,                             -- the room my commando is sealed in (only counts while it is still standing there)
  trapped_turns int not null default 0,        -- turns missed while sealed in; on the third it breaks out by itself
  log       jsonb not null default '{}',         -- my exploration log: room -> '+', '-', '0' or 'V'
  knows     boolean not null default false,
  has_left  boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on szero.players (room_id);

-- What each player has still to find, and where it is hidden for them. Secret.
create table szero.items (
  room_id   uuid not null references szero.rooms(id) on delete cascade,
  player_id uuid not null,
  item      text not null,                       -- card:red | card:blue | card:yellow | probe | negatron | disruptor | decoder
  node      text not null,
  primary key (room_id, player_id, item)
);

drop table if exists public.szero_pings;
create table public.szero_pings (
  room_id uuid primary key,
  version bigint not null
);
alter table public.szero_pings enable row level security;
create policy "anyone can read pings" on public.szero_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.szero_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers

create function szero.ms(ts timestamptz) returns bigint language sql immutable as $$
  select (extract(epoch from ts) * 1000)::bigint
$$;

create function szero.connected(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '12 seconds'
$$;

create function szero.color(slot int) returns text language sql immutable as $$
  select (array['red', 'yellow', 'green', 'blue'])[slot + 1]
$$;

create function szero.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update szero.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.szero_pings (room_id, version) values (rid, v)
  on conflict (room_id) do update set version = excluded.version;
end $$;

create function szero.gen_code() returns text language plpgsql as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  c text;
begin
  loop
    select string_agg(substr(alphabet, 1 + floor(random() * length(alphabet))::int, 1), '')
      into c from generate_series(1, 5);
    exit when not exists (select 1 from szero.rooms where code = c);
  end loop;
  return c;
end $$;

create function szero.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare
  base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16);
  nick text;
  i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from szero.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1;
    nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create function szero.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from szero.players
   where room_id = rid and not has_left and szero.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update szero.rooms set host_id = nh where id = rid; end if;
end $$;

-- A random 2-digit code using only 0, 1 and 2.
create function szero.rand_code() returns text language sql as $$
  select floor(random() * 3)::int::text || floor(random() * 3)::int::text
$$;

-- Are these two players on the same side? Never in a free-for-all; always when everyone is against the virus;
-- in a team game, red and green play yellow and blue (the corners opposite each other).
create function szero.allies(p_mode text, slot_a int, slot_b int) returns boolean language sql immutable as $$
  select case p_mode when 'coop' then true when 'teams' then slot_a % 2 = slot_b % 2 else false end
$$;

-- Something is said out loud. `speaker` is the player whose phone speaks it (whoever's turn it is).
-- The clock doesn't run while the station is talking, so each line gives a few seconds back.
create function szero.say(rid uuid, p_voice text, p_kind text, p_data jsonb default '{}') returns void language plpgsql as $$
declare rm szero.rooms; ev jsonb;
begin
  select * into rm from szero.rooms where id = rid;
  ev := rm.events || jsonb_build_array(jsonb_build_object(
    'seq', rm.event_seq + 1, 'speaker', rm.turn_id, 'voice', p_voice, 'kind', p_kind, 'data', coalesce(p_data, '{}'::jsonb)));
  select coalesce(jsonb_agg(e order by o), '[]'::jsonb) into ev
    from (select e, o from jsonb_array_elements(ev) with ordinality t(e, o) order by o desc limit 16) q;
  update szero.rooms set events = ev, event_seq = event_seq + 1,
    ends_at = case when phase = 'play' and ends_at is not null and p_kind not in ('denied', 'wrong_code') then ends_at + interval '4 seconds' else ends_at end
  where id = rid;
end $$;

-- ---------------------------------------------------------------- the map: who can go where

-- Can this player's piece be on this node? Not in a shut-down sector, and rooms need the matching access card.
create function szero.enterable(rm szero.rooms, pl szero.players, n szero.nodes) returns boolean language sql immutable as $$
  select (n.sector is null or not (n.sector = any (rm.closed)))
     and (n.kind <> 'room' or n.color = any (pl.cards))
$$;

-- A commando moves up to 3 spaces. Pads, rooms and bays each count as one, and it can only pass through rooms it has the card for.
create function szero.reach_commando(rid uuid, pid uuid, p_from text) returns text[] language plpgsql stable as $$
declare
  rm szero.rooms; pl szero.players;
  seen text[] := array[p_from];
  frontier text[] := array[p_from];
  nxt text[];
begin
  select * into rm from szero.rooms where id = rid;
  select * into pl from szero.players where id = pid;
  for i in 1..3 loop
    select array_agg(distinct e.b) into nxt from szero.edges e join szero.nodes n on n.id = e.b
     where e.a = any (frontier) and not (e.b = any (seen)) and szero.enterable(rm, pl, n);
    exit when nxt is null;
    seen := seen || nxt; frontier := nxt;
  end loop;
  return seen;
end $$;

-- A probe never stops on a pad: it runs along the pads to the next room or docking bay, and must stop there.
create function szero.reach_probe(rid uuid, pid uuid, p_from text) returns text[] language plpgsql stable as $$
declare
  rm szero.rooms; pl szero.players;
  seen text[] := array[p_from];
  frontier text[] := array[p_from];
  dest text[] := array[p_from];
  nxt text[];
  n szero.nodes;
begin
  select * into rm from szero.rooms where id = rid;
  select * into pl from szero.players where id = pid;
  loop
    select array_agg(distinct e.b) into nxt from szero.edges e where e.a = any (frontier) and not (e.b = any (seen));
    exit when nxt is null;
    seen := seen || nxt; frontier := '{}';
    for n in select * from szero.nodes where id = any (nxt) loop
      if n.sector is not null and n.sector = any (rm.closed) then continue; end if;
      if n.kind = 'pad' then frontier := frontier || n.id;
      elsif szero.enterable(rm, pl, n) then dest := dest || n.id;
      end if;
    end loop;
    exit when cardinality(frontier) = 0;
  end loop;
  return dest;
end $$;

-- A random docking bay in a sector that is still open (the player's own if it is).
create function szero.open_bay(rid uuid, pid uuid, p_random boolean) returns text language plpgsql as $$
declare rm szero.rooms; pl szero.players; own text; r text;
begin
  select * into rm from szero.rooms where id = rid;
  select * into pl from szero.players where id = pid;
  own := szero.color(pl.slot);
  if not p_random and not (own = any (rm.closed)) then return own || '.D'; end if;
  select id into r from szero.nodes where kind = 'bay' and not (sector = any (rm.closed)) order by random() limit 1;
  return r;
end $$;

-- ---------------------------------------------------------------- hidden items

-- Hides one of a player's items in a room that is still open and that they aren't standing in.
--   devices sit in a room of their own color (negatron red, disruptor blue, decoder yellow)
--   a card never sits in a room of its own color; it goes in a green room, or one the player can already open
--   the probe goes in a green room
create function szero.hide(rid uuid, pid uuid, p_item text) returns void language plpgsql as $$
declare
  rm szero.rooms; pl szero.players;
  want text;
  spot text;
begin
  select * into rm from szero.rooms where id = rid;
  select * into pl from szero.players where id = pid;
  want := case p_item when 'negatron' then 'red' when 'disruptor' then 'blue' when 'decoder' then 'yellow' else null end;
  select n.id into spot from szero.nodes n
   where n.kind = 'room' and not (n.sector = any (rm.closed)) and n.id is distinct from rm.virus_node
     and n.id is distinct from pl.pos and n.id is distinct from pl.probe_pos
     and not exists (select 1 from szero.items it where it.room_id = rid and it.player_id = pid and it.node = n.id)
     and case
           when want is not null then n.color = want
           when p_item = 'probe' then n.color = 'green'
           else n.color <> split_part(p_item, ':', 2)
                and (n.color = 'green' or (n.color = any (pl.cards) and random() < 0.5))
         end
   order by random() limit 1;
  if spot is null then      -- nowhere ideal is left open: any open room will do
    select n.id into spot from szero.nodes n
     where n.kind = 'room' and not (n.sector = any (rm.closed)) and n.id is distinct from rm.virus_node
     order by (n.color = 'green') desc, random() limit 1;
  end if;
  if spot is null then return; end if;
  insert into szero.items (room_id, player_id, item, node) values (rid, pid, p_item, spot)
  on conflict (room_id, player_id, item) do update set node = excluded.node;
end $$;

-- A player loses something to an attack. Returns what: 'card:blue', 'negatron', 'probe'... or null if they had nothing to lose.
-- The green card can't be lost. Whatever is lost goes back to the command center and is hidden again.
create function szero.lose_item(rid uuid, pid uuid, p_rehide boolean) returns text language plpgsql as $$
declare pl szero.players; pool text[]; it text;
begin
  select * into pl from szero.players where id = pid;
  select array_agg(x) into pool from (
    select 'card:' || c as x from unnest(pl.cards) c where c <> 'green'
    union all select a from unnest(pl.avds) a
    union all select 'probe' where pl.has_probe) q;
  if pool is null then return null; end if;
  it := pool[1 + floor(random() * cardinality(pool))::int];
  if it = 'probe' then
    update szero.players set has_probe = false, probe_pos = null, last_p = null where id = pid;
  elsif it like 'card:%' then
    update szero.players set cards = array_remove(cards, split_part(it, ':', 2)) where id = pid;
  else
    update szero.players set avds = array_remove(avds, it) where id = pid;
  end if;
  if p_rehide then perform szero.hide(rid, pid, it); end if;
  return it;
end $$;

-- ---------------------------------------------------------------- turns

-- The piece that just acted is done: the same player's probe goes next, or the next player's commando.
-- All-against-the-virus games have sealed rooms: a commando locked in misses its turns until another player's
-- commando or probe, or its own probe, ends a turn in that room. Third turn in, it breaks out.
create or replace function szero.advance(rid uuid) returns void language plpgsql as $$
declare
  rm szero.rooms; cur szero.players; nx szero.players; prev uuid;
  here text; t record; guard int := 0;
begin
  select * into rm from szero.rooms where id = rid;
  if rm.phase <> 'play' then return; end if;
  select * into cur from szero.players where id = rm.turn_id;
  prev := cur.id;
  -- a rescue
  here := case when rm.turn_piece = 'probe' then cur.probe_pos else cur.pos end;
  for t in select p.* from szero.players p
            where p.room_id = rid and p.playing and p.trapped_in is not null and p.trapped_in = p.pos and p.pos = here
              and ((p.id = cur.id and rm.turn_piece = 'probe') or (p.id <> cur.id and szero.allies(rm.mode, cur.slot, p.slot))) loop
    update szero.players set trapped_in = null, trapped_turns = 0 where id = t.id;
    perform szero.say(rid, 'station', 'rescued', jsonb_build_object('color', szero.color(t.slot), 'by', szero.color(cur.slot), 'piece', rm.turn_piece));
  end loop;
  if rm.turn_piece = 'commando' and cur.has_probe and not cur.has_left then
    update szero.rooms set turn_piece = 'probe', turn_from = cur.probe_pos, turn_at = now(), pending = null where id = rid;
    return;
  end if;
  loop
    guard := guard + 1;
    select * into nx from szero.players
     where room_id = rid and playing and not has_left and id <> cur.id
     order by (slot < cur.slot), slot limit 1;
    if nx.id is null then select * into nx from szero.players where id = cur.id; end if;
    if nx.trapped_in is not null and nx.trapped_in = nx.pos and guard <= 8 then
      if nx.trapped_turns >= 2 then
        update szero.players set trapped_in = null, trapped_turns = 0 where id = nx.id;
        perform szero.say(rid, 'station', 'escaped', jsonb_build_object('color', szero.color(nx.slot)));
      else
        update szero.players set trapped_turns = trapped_turns + 1 where id = nx.id;
        perform szero.say(rid, 'station', 'still_trapped', jsonb_build_object('color', szero.color(nx.slot)));
        if nx.has_probe then      -- its probe can still go
          update szero.rooms set turn_id = nx.id, turn_piece = 'probe', turn_from = nx.probe_pos, turn_at = now(), pending = null where id = rid;
          return;
        end if;
        cur := nx;
        continue;
      end if;
    end if;
    exit;
  end loop;
  update szero.rooms set turn_id = nx.id, turn_piece = 'commando', turn_from = nx.pos, turn_at = now(), pending = null where id = rid;
  if nx.id is distinct from prev then
    perform szero.say(rid, 'station', 'turn', jsonb_build_object('color', szero.color(nx.slot)));
  end if;
end $$;

-- Sends a piece to a docking bay.
create function szero.teleport(rid uuid, pid uuid, p_piece text, p_bay text) returns void language plpgsql as $$
begin
  if p_piece = 'probe' then update szero.players set probe_pos = p_bay where id = pid;
  else update szero.players set pos = p_bay where id = pid; end if;
  update szero.rooms set turn_from = p_bay where id = rid and turn_id = pid and turn_piece = p_piece;
end $$;

-- A sector shuts down. Never the one the virus is in. Pieces there are thrown to a docking bay, and
-- anything hidden there moves to rooms that are still open.
create function szero.shut_sector(rid uuid) returns void language plpgsql as $$
declare
  rm szero.rooms; s text; pl record; it record;
begin
  select * into rm from szero.rooms where id = rid;
  select n.sector into s from (select distinct sector from szero.nodes where sector is not null) n
   where not (n.sector = any (rm.closed))
     and n.sector <> (select sector from szero.nodes where id = rm.virus_node)
   order by random() limit 1;
  if s is null then return; end if;
  update szero.rooms set closed = closed || s where id = rid;
  perform szero.say(rid, 'virus', 'shutdown', jsonb_build_object('sector', s));
  for pl in select p.* from szero.players p where p.room_id = rid and p.playing loop
    if (select sector from szero.nodes where id = pl.pos) = s then
      perform szero.teleport(rid, pl.id, 'commando', szero.open_bay(rid, pl.id, false));
    end if;
    if pl.has_probe and (select sector from szero.nodes where id = pl.probe_pos) = s then
      perform szero.teleport(rid, pl.id, 'probe', szero.open_bay(rid, pl.id, false));
    end if;
  end loop;
  for it in select i.* from szero.items i join szero.nodes n on n.id = i.node where i.room_id = rid and n.sector = s loop
    perform szero.hide(rid, it.player_id, it.item);
  end loop;
end $$;

-- The clock, the shutdowns, and anyone who has stopped answering. Runs whenever a phone checks in.
create function szero.tick(rid uuid) returns void language plpgsql as $$
declare
  rm szero.rooms; tp szero.players;
  left_s numeric; mins int;
  changed boolean := false;
  victim szero.players;
  lost text;
begin
  select * into rm from szero.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from szero.players
                  where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform szero.pick_host(rid);
    if (select host_id from szero.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase <> 'play' then
    if changed then perform szero.bump(rid); end if;
    return;
  end if;

  left_s := extract(epoch from rm.ends_at - now());
  if left_s <= 0 then
    update szero.rooms set phase = 'over', outcome = 'virus', pending = null where id = rid;
    perform szero.say(rid, 'virus', 'lose');
    perform szero.bump(rid);
    return;
  end if;

  -- warnings: every 5 minutes, then every minute for the last 5
  mins := ceil(left_s / 60.0)::int;
  if mins < coalesce(rm.last_warn, 999) and (mins <= 5 or mins % 5 = 0) then
    update szero.rooms set last_warn = mins where id = rid;
    perform szero.say(rid, 'virus', 'time', jsonb_build_object('minutes', mins));
    changed := true;
  end if;

  -- sectors shut down with about 9, 6 and 3 minutes left (not on the shortest clock)
  if rm.skill < 2 and cardinality(rm.closed) < 3
     and left_s <= (array[540, 360, 180])[cardinality(rm.closed) + 1] then
    perform szero.shut_sector(rid);
    changed := true;
  end if;

  -- in the last two minutes the virus picks off probes
  if left_s <= 120 and (rm.last_zap is null or rm.last_zap < now() - interval '30 seconds') then
    select * into victim from szero.players where room_id = rid and playing and has_probe order by random() limit 1;
    update szero.rooms set last_zap = now() where id = rid;
    if victim.id is not null then
      update szero.players set has_probe = false, probe_pos = null where id = victim.id;
      perform szero.say(rid, 'virus', 'probe_destroyed', jsonb_build_object('color', szero.color(victim.slot)));
      if rm.turn_id = victim.id and rm.turn_piece = 'probe' and rm.pending is null then perform szero.advance(rid); end if;
      changed := true;
    end if;
  end if;

  select * into rm from szero.rooms where id = rid;
  -- someone ran out of time to press their buttons
  if rm.pending is not null and now() >= (rm.pending ->> 'expires')::timestamptz then
    perform szero.resolve(rid, null);
    changed := true;
  elsif rm.pending is null then
    select * into tp from szero.players where id = rm.turn_id;
    if tp.id is null or tp.has_left or tp.last_seen < now() - interval '45 seconds' then
      perform szero.advance(rid);       -- whoever's turn it is has wandered off
      changed := true;
    end if;
  end if;
  if changed then perform szero.bump(rid); end if;
end $$;

-- Someone answered a button prompt (or ran out of time: p_buttons null). Works out what happens.
--   breach: the virus picked a button; you energize N shields (N different buttons). Cover its button and it misses.
--   pvp:    the same, but the attacker picked the button.
--   battle: one press. The right termination button ends the game.
create function szero.resolve(rid uuid, p_buttons int[]) returns void language plpgsql as $$
declare
  rm szero.rooms;
  pd jsonb;
  kind text;
  who uuid; atk uuid;
  pl szero.players; ap szero.players;
  blocked boolean;
  lost text; bay text;
  tpiece text;
begin
  select * into rm from szero.rooms where id = rid;
  pd := rm.pending; kind := pd ->> 'type'; who := (pd ->> 'pid')::uuid;
  select * into pl from szero.players where id = who;
  update szero.rooms set pending = null where id = rid;

  if kind = 'battle' then
    if p_buttons is not null and p_buttons[1] = rm.term_btn then
      update szero.rooms set phase = 'over', outcome = 'commando', winner_id = who where id = rid;
      perform szero.say(rid, 'virus', 'win', jsonb_build_object('color', szero.color(pl.slot)));
    else
      perform szero.say(rid, 'virus', 'battle_miss');
      perform szero.advance(rid);
    end if;
    return;
  end if;

  blocked := p_buttons is not null and (pd ->> 'btn')::int = any (p_buttons);

  if kind = 'breach' then
    if blocked then
      perform szero.say(rid, 'virus', 'breach_blocked');
    else
      lost := szero.lose_item(rid, who, true);
      if lost is null then
        bay := szero.open_bay(rid, who, true);
        perform szero.teleport(rid, who, pd ->> 'piece', bay);
        perform szero.say(rid, 'virus', 'breach_hit', jsonb_build_object('lost', 'teleport', 'bay', split_part(bay, '.', 1)));
      else
        perform szero.say(rid, 'virus', 'breach_hit', jsonb_build_object('lost', lost));
      end if;
    end if;
    perform szero.advance(rid);
    return;
  end if;

  -- pvp
  atk := (pd ->> 'attacker')::uuid; tpiece := pd ->> 'target_piece';
  select * into ap from szero.players where id = atk;
  if blocked then
    perform szero.say(rid, 'station', 'attack_miss', jsonb_build_object('color', szero.color(pl.slot)));
  elsif tpiece = 'probe' then
    update szero.players set has_probe = false, probe_pos = null, last_p = null where id = who;
    perform szero.hide(rid, who, 'probe');
    perform szero.say(rid, 'station', 'attack_hit', jsonb_build_object('result', 'probe', 'color', szero.color(pl.slot)));
  else
    lost := szero.lose_item(rid, who, false);
    if lost is null then
      bay := szero.open_bay(rid, who, true);
      perform szero.teleport(rid, who, 'commando', bay);
      perform szero.say(rid, 'station', 'attack_hit', jsonb_build_object('result', 'teleport', 'color', szero.color(pl.slot), 'bay', split_part(bay, '.', 1)));
    elsif lost like 'card:%' and not (split_part(lost, ':', 2) = any (ap.cards)) then
      update szero.players set cards = cards || split_part(lost, ':', 2) where id = atk;
      delete from szero.items where room_id = rid and player_id = atk and item = lost;
      perform szero.say(rid, 'station', 'attack_hit', jsonb_build_object('result', 'steal', 'item', lost, 'color', szero.color(pl.slot)));
    elsif lost in ('negatron', 'disruptor', 'decoder') and not (lost = any (ap.avds)) then
      update szero.players set avds = avds || lost where id = atk;
      delete from szero.items where room_id = rid and player_id = atk and item = lost;
      perform szero.say(rid, 'station', 'attack_hit', jsonb_build_object('result', 'steal', 'item', lost, 'color', szero.color(pl.slot)));
    else
      perform szero.say(rid, 'station', 'attack_hit', jsonb_build_object('result', 'destroy', 'item', lost, 'color', szero.color(pl.slot)));
    end if;
    if lost is not null then perform szero.hide(rid, who, lost); end if;
  end if;
  perform szero.advance(rid);
end $$;

create or replace function szero.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm szero.rooms; me szero.players;
begin
  select * into rm from szero.rooms where id = rid;
  select * into me from szero.players where id = pid;
  return jsonb_build_object(
    'now', szero.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'skill', rm.skill, 'mode', rm.mode,
      'turn_id', rm.turn_id, 'turn_piece', rm.turn_piece, 'turn_from', rm.turn_from, 'closed', to_jsonb(rm.closed),
      'pending', case when rm.pending is null then null else jsonb_build_object(
          'type', rm.pending ->> 'type', 'pid', rm.pending ->> 'pid', 'n', (rm.pending ->> 'n')::int,
          'attacker', rm.pending ->> 'attacker', 'expires', szero.ms((rm.pending ->> 'expires')::timestamptz)) end,
      'events', rm.events, 'event_seq', rm.event_seq,
      'outcome', rm.outcome, 'winner_id', rm.winner_id,
      'virus_node', case when rm.phase = 'over' then rm.virus_node end),
    'my', jsonb_build_object('secret', me.secret, 'log', me.log, 'knows', me.knows),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'color', szero.color(p.slot), 'playing', p.playing,
        'pos', p.pos, 'has_probe', p.has_probe, 'probe_pos', p.probe_pos, 'trapped', (p.trapped_in is not null and p.trapped_in = p.pos),
        'cards', to_jsonb(p.cards), 'avds', to_jsonb(p.avds),
        'connected', szero.connected(p.last_seen)
      ) order by p.slot), '[]'::jsonb)
      from szero.players p where p.room_id = rid and (not p.has_left or p.playing)));
end $$;

create function szero.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from szero.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from szero.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from szero.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from szero.rooms where id = rid for update skip locked;
  if found then update szero.players set last_seen = now() where players.id = pid; end if;
end $$;

-- Checks that it is this player's go and nobody is waiting on a button prompt. Returns the room.
create function szero.my_turn(rid uuid, pid uuid) returns szero.rooms language plpgsql as $$
declare rm szero.rooms;
begin
  select * into rm from szero.rooms where id = rid for update;
  if rm.phase <> 'play' then raise exception 'There is no mission running.'; end if;
  if rm.turn_id is distinct from pid then raise exception 'It is not your turn.'; end if;
  if rm.pending is not null then raise exception 'Answer the alarm first.'; end if;
  return rm;
end $$;

-- ---------------------------------------------------------------- public API

create or replace function public.szero_map() returns jsonb
language sql stable security definer set search_path = szero, public, pg_temp as $$
  select jsonb_build_object(
    'nodes', (select jsonb_agg(jsonb_build_object('id', id, 'kind', kind, 'sector', sector, 'color', color, 'code', code, 'x', x, 'y', y) order by id) from szero.nodes),
    'edges', (select jsonb_agg(jsonb_build_array(a, b)) from szero.edges where a < b))
$$;

create or replace function public.szero_current_lobby() returns jsonb
language sql stable security definer set search_path = szero, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from szero.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from szero.players where room_id = r.id and not has_left))
  from szero.rooms r
  where exists (select 1 from szero.players p
                 where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.szero_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.szero_pings where room_id in
    (select id from szero.rooms where updated_at < now() - interval '12 hours');
  delete from szero.rooms where updated_at < now() - interval '12 hours';
  insert into szero.rooms (code) values (szero.gen_code()) returning id into rid;
  insert into szero.players (room_id, token, nickname, slot, secret)
    values (rid, p_token, szero.clean_nick(rid, p_nickname), 0, szero.rand_code()) returning id into pid;
  update szero.rooms set host_id = pid where id = rid;
  perform szero.bump(rid);
  return szero.state(rid, pid);
end $$;

create or replace function public.szero_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare
  rm szero.rooms;
  pid uuid;
  n int;
  s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from szero.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from szero.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update szero.players set has_left = false, last_seen = now() where id = pid;
  else
    select count(*) into n from szero.players where room_id = rm.id and not has_left;
    if n >= 4 then raise exception 'That lobby is full (4 commandos).'; end if;
    if rm.phase = 'play' then raise exception 'A mission is already under way. Join the next one.'; end if;
    select min(g) into s from generate_series(0, 3) g
     where g not in (select slot from szero.players where room_id = rm.id and (not has_left or playing));
    insert into szero.players (room_id, token, nickname, slot, secret)
      values (rm.id, p_token, szero.clean_nick(rm.id, p_nickname), coalesce(s, 0), szero.rand_code()) returning id into pid;
  end if;
  perform szero.bump(rm.id);
  return szero.state(rm.id, pid);
end $$;

create or replace function public.szero_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare a record;
begin
  a := szero.auth(p_code, p_token);
  perform szero.tick(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

-- Host picks the skill level (how long the clock is).
create or replace function public.szero_set_skill(p_code text, p_token uuid, p_skill int) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare a record; rm szero.rooms;
begin
  a := szero.auth(p_code, p_token);
  select * into rm from szero.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change the skill level.'; end if;
  if rm.phase = 'play' then raise exception 'Not during a mission.'; end if;
  if p_skill not in (0, 1, 2) then raise exception 'Skill level is 0, 1 or 2.'; end if;
  update szero.rooms set skill = p_skill where id = a.rid;
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

-- Host picks who is against whom: 'ffa' (every commando for themselves, like the original),
-- 'teams' (red and green against yellow and blue) or 'coop' (everyone against the virus).
create or replace function public.szero_set_mode(p_code text, p_token uuid, p_mode text) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare a record; rm szero.rooms;
begin
  a := szero.auth(p_code, p_token);
  select * into rm from szero.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change the mode.'; end if;
  if rm.phase = 'play' then raise exception 'Not during a mission.'; end if;
  if p_mode not in ('ffa', 'teams', 'coop') then raise exception 'Unknown mode.'; end if;
  update szero.rooms set mode = p_mode where id = a.rid;
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

-- Choose my own secret code: two digits, each 0, 1 or 2.
create or replace function public.szero_set_secret(p_code text, p_token uuid, p_secret text) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare a record; rm szero.rooms;
begin
  a := szero.auth(p_code, p_token);
  select * into rm from szero.rooms where id = a.rid;
  if rm.phase = 'play' then raise exception 'Not during a mission.'; end if;
  if p_secret !~ '^[012]{2}$' then raise exception 'Your code is two digits, each 0, 1 or 2.'; end if;
  update szero.players set secret = p_secret where id = a.pid;
  return szero.state(a.rid, a.pid);
end $$;

-- Starts the mission: everyone to their docking bay with a green card, the virus hides, the clock starts.
create or replace function public.szero_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare
  a record;
  rm szero.rooms;
  n int;
  mins int;
  pl record;
  order3 text[];
  first uuid;
begin
  a := szero.auth(p_code, p_token);
  select * into rm from szero.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the mission.'; end if;
  if rm.phase = 'play' then return szero.state(a.rid, a.pid); end if;
  select count(*) into n from szero.players where room_id = a.rid and not has_left and szero.connected(last_seen);
  if n < 1 then raise exception 'Nobody is here.'; end if;
  n := least(n, 4);
  -- minutes on the clock, by skill level and number of players
  mins := (array[array[20, 25, 30, 35], array[15, 15, 20, 25], array[10, 10, 15, 15]])[rm.skill + 1][n];

  delete from szero.items where room_id = a.rid;
  update szero.players set playing = false where room_id = a.rid;
  update szero.players set playing = true, pos = szero.color(slot) || '.D', has_probe = false, probe_pos = null,
    cards = '{green}', avds = '{}', last_c = null, last_p = null, log = '{}', knows = false
   where id in (select id from szero.players
                 where room_id = a.rid and not has_left and szero.connected(last_seen) order by joined_at, id limit 4);

  select id into first from szero.players where room_id = a.rid and playing order by random() limit 1;
  update szero.rooms set phase = 'play', closed = '{}', pending = null, events = '[]', winner_id = null, outcome = null,
    virus_node = (select id from szero.nodes where kind = 'room' order by random() limit 1),
    term_btn = floor(random() * 4)::int,
    hazards = array(select id from szero.nodes where kind = 'room' order by random() limit 6),
    ends_at = now() + make_interval(mins => mins), last_warn = null, last_zap = null,
    turn_id = first, turn_piece = 'commando', turn_from = (select pos from szero.players where id = first), turn_at = now()
  where id = a.rid;

  -- hide every player's seven finds: two cards and the probe where a green card can reach, the third card
  -- behind one of the first two, and each device in a room of its own color
  for pl in select id from szero.players where room_id = a.rid and playing loop
    select array_agg(c order by random()) into order3 from unnest(array['red', 'blue', 'yellow']) c;
    perform szero.hide(a.rid, pl.id, 'card:' || order3[1]);
    perform szero.hide(a.rid, pl.id, 'card:' || order3[2]);
    insert into szero.items (room_id, player_id, item, node)
      select a.rid, pl.id, 'card:' || order3[3], n.id from szero.nodes n
       where n.kind = 'room' and n.color in (order3[1], order3[2]) and n.id <> (select virus_node from szero.rooms where id = a.rid)
       order by random() limit 1;
    perform szero.hide(a.rid, pl.id, 'probe');
    perform szero.hide(a.rid, pl.id, 'negatron');
    perform szero.hide(a.rid, pl.id, 'disruptor');
    perform szero.hide(a.rid, pl.id, 'decoder');
  end loop;

  perform szero.say(a.rid, 'station', 'start', jsonb_build_object('color', (select szero.color(slot) from szero.players where id = first)));
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

-- Move the piece whose go it is. You can change your mind until you press a command button.
create or replace function public.szero_move(p_code text, p_token uuid, p_node text) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare a record; rm szero.rooms; ok text[];
begin
  a := szero.auth(p_code, p_token);
  rm := szero.my_turn(a.rid, a.pid);
  if rm.turn_piece = 'probe' then ok := szero.reach_probe(a.rid, a.pid, rm.turn_from);
  else ok := szero.reach_commando(a.rid, a.pid, rm.turn_from); end if;
  if p_node is null or not (p_node = any (ok)) then
    perform szero.say(a.rid, 'station', 'denied');
    perform szero.bump(a.rid);
    raise exception 'Access denied. You can''t reach that from here.';
  end if;
  if rm.turn_piece = 'probe' then update szero.players set probe_pos = p_node where id = a.pid;
  else update szero.players set pos = p_node where id = a.pid; end if;
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

-- Button 0: pass. From a docking bay you may teleport to another open docking bay instead (p_bay).
create or replace function public.szero_pass(p_code text, p_token uuid, p_bay text default null) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare a record; rm szero.rooms; me szero.players; here szero.nodes; dest szero.nodes;
begin
  a := szero.auth(p_code, p_token);
  rm := szero.my_turn(a.rid, a.pid);
  select * into me from szero.players where id = a.pid;
  select * into here from szero.nodes where id = case when rm.turn_piece = 'probe' then me.probe_pos else me.pos end;
  if p_bay is not null then
    select * into dest from szero.nodes where id = p_bay and kind = 'bay';
    if here.kind <> 'bay' then raise exception 'You can only teleport from a docking bay.'; end if;
    if dest.id is null or dest.sector = any (rm.closed) then raise exception 'That docking bay is offline.'; end if;
    perform szero.teleport(a.rid, a.pid, rm.turn_piece, p_bay);
    perform szero.say(a.rid, 'station', 'teleported', jsonb_build_object('bay', dest.sector));
  end if;
  perform szero.advance(a.rid);
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

-- Button 2, then the room's code: search the room this piece is standing in.
create or replace function public.szero_explore(p_code text, p_token uuid, p_room_code text) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare
  a record;
  rm szero.rooms; me szero.players; here szero.nodes;
  probe boolean;
  it szero.items;
  spoken text;
  mark text := '0';
  bay text;
  again boolean;
begin
  a := szero.auth(p_code, p_token);
  rm := szero.my_turn(a.rid, a.pid);
  select * into me from szero.players where id = a.pid;
  probe := rm.turn_piece = 'probe';
  select * into here from szero.nodes where id = case when probe then me.probe_pos else me.pos end;
  if here.kind <> 'room' then raise exception 'There is nothing to explore here. Move into a room first.'; end if;
  if p_room_code is distinct from here.code then
    perform szero.say(a.rid, 'station', 'wrong_code');
    perform szero.bump(a.rid);
    raise exception 'Wrong! That is not this room''s code.';
  end if;

  -- the final battle: a commando with all three devices, in the virus's room
  if not probe and here.id = rm.virus_node and cardinality(me.avds) >= 3 then
    update szero.players set knows = true, log = log || jsonb_build_object(here.id, 'V') where id = a.pid;
    update szero.rooms set pending = jsonb_build_object('type', 'battle', 'pid', a.pid, 'n', 1,
      'expires', now() + interval '15 seconds') where id = a.rid;
    perform szero.say(a.rid, 'virus', 'battle');
    perform szero.bump(a.rid);
    return szero.state(a.rid, a.pid);
  end if;

  again := here.id is not distinct from (case when probe then me.last_p else me.last_c end);
  if probe then update szero.players set last_p = here.id where id = a.pid;
  else update szero.players set last_c = here.id where id = a.pid; end if;

  select * into it from szero.items where room_id = a.rid and player_id = a.pid and node = here.id limit 1;
  if again then
    perform szero.say(a.rid, 'station', 'nothing');
    mark := null;
  elsif it.item is not null then
    delete from szero.items where room_id = a.rid and player_id = a.pid and item = it.item;
    mark := '+';
    if it.item = 'probe' then
      update szero.players set has_probe = true, probe_pos = here.id, last_p = here.id where id = a.pid;
      perform szero.say(a.rid, 'station', 'found_probe');
    elsif it.item like 'card:%' then
      update szero.players set cards = cards || split_part(it.item, ':', 2) where id = a.pid;
      perform szero.say(a.rid, 'station', 'found_card', jsonb_build_object('card', split_part(it.item, ':', 2)));
    else
      update szero.players set avds = avds || it.item where id = a.pid;
      perform szero.say(a.rid, 'station', 'found_avd', jsonb_build_object('avd', it.item));
    end if;
  elsif here.id <> rm.virus_node and random() < (case when here.id = any (rm.hazards) then 0.65 else 0.10 end) then
    mark := '-';
    if not probe and rm.mode = 'coop' and random() < 0.3 and exists (select 1 from szero.players o
          where o.room_id = a.rid and o.playing and not o.has_left and o.id <> a.pid) then
      -- sealed in: only when everyone is against the virus, and there is someone who could come and get you
      update szero.players set trapped_in = here.id, trapped_turns = 0 where id = a.pid;
      perform szero.say(a.rid, 'virus', 'trapped', jsonb_build_object('color', szero.color(me.slot)));
    elsif random() < 0.5 then
      bay := szero.open_bay(a.rid, a.pid, true);
      perform szero.teleport(a.rid, a.pid, rm.turn_piece, bay);
      perform szero.say(a.rid, 'virus', 'teleport_trap', jsonb_build_object('bay', split_part(bay, '.', 1)));
    else
      update szero.rooms set pending = jsonb_build_object('type', 'breach', 'pid', a.pid, 'piece', rm.turn_piece,
        'n', 1 + floor(random() * 3)::int, 'btn', floor(random() * 4)::int, 'expires', now() + interval '12 seconds') where id = a.rid;
    end if;
  else
    perform szero.say(a.rid, 'station', 'nothing');
  end if;

  -- then a code is read out. If it is the searcher's own secret code, the virus is in this room.
  if here.id = rm.virus_node then
    spoken := me.secret; mark := 'V';
    if not me.knows then
      update szero.players set knows = true where id = a.pid;
    end if;
  else
    loop spoken := szero.rand_code(); exit when spoken <> me.secret; end loop;
  end if;
  -- the log keeps the news about a room: an empty search doesn't rub out a find or a trap
  if mark is not null and not (mark = '0' and me.log ? here.id) then
    update szero.players set log = log || jsonb_build_object(here.id, mark) where id = a.pid;
  end if;
  perform szero.say(a.rid, 'station', 'code', jsonb_build_object('code', spoken));
  if here.id = rm.virus_node and not me.knows then
    perform szero.say(a.rid, 'virus', 'taunt_knows', jsonb_build_object('color', szero.color(me.slot)));
  end if;

  if (select pending from szero.rooms where id = a.rid) is not null then
    perform szero.say(a.rid, 'virus', 'breach', jsonb_build_object('n', (select (pending ->> 'n')::int from szero.rooms where id = a.rid)));
  else
    perform szero.advance(a.rid);
  end if;
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

-- Attack another player's piece on my space: their command code, then my secret attack button.
-- Command codes: commandos red 100, yellow 101, green 102, blue 110; probes red 111, yellow 112, green 120, blue 121.
create or replace function public.szero_attack(p_code text, p_token uuid, p_target text, p_button int) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare
  a record;
  rm szero.rooms; me szero.players; tg szero.players;
  idx int; tpiece text; tpos text; mypos text;
  here szero.nodes;
begin
  a := szero.auth(p_code, p_token);
  rm := szero.my_turn(a.rid, a.pid);
  select * into me from szero.players where id = a.pid;
  idx := array_position(array['100', '101', '102', '110', '111', '112', '120', '121'], p_target);
  if idx is null then raise exception 'Wrong! That is not a command code.'; end if;
  if p_button is null or p_button < 0 or p_button > 3 then raise exception 'Press 0, 1, 2 or R to attack.'; end if;
  tpiece := case when idx <= 4 then 'commando' else 'probe' end;
  select * into tg from szero.players where room_id = a.rid and playing and not has_left and slot = (idx - 1) % 4;
  if tg.id is null or tg.id = a.pid then raise exception 'That piece is not in this mission.'; end if;
  if szero.allies(rm.mode, me.slot, tg.slot) then
    raise exception '%', case when rm.mode = 'coop' then 'No attacks in this mode. You are all on the same side.' else 'That is your teammate.' end;
  end if;
  if tpiece = 'probe' and not tg.has_probe then raise exception 'They have no probe to attack.'; end if;
  mypos := case when rm.turn_piece = 'probe' then me.probe_pos else me.pos end;
  tpos := case when tpiece = 'probe' then tg.probe_pos else tg.pos end;
  if tpos is distinct from mypos then raise exception 'You have to be on the same space to attack.'; end if;
  select * into here from szero.nodes where id = mypos;
  if here.kind = 'bay' then raise exception 'No attacks in a docking bay.'; end if;
  if here.kind = 'pad' and (rm.turn_piece = 'probe' or tpiece = 'probe') then
    raise exception 'Probes only fight inside rooms.';
  end if;
  update szero.rooms set pending = jsonb_build_object('type', 'pvp', 'pid', tg.id, 'attacker', a.pid, 'target_piece', tpiece,
    'n', 1 + floor(random() * 3)::int, 'btn', p_button, 'expires', now() + interval '15 seconds') where id = a.rid;
  perform szero.say(a.rid, 'station', 'attack', jsonb_build_object('attacker', szero.color(me.slot), 'color', szero.color(tg.slot), 'piece', tpiece,
    'n', (select (pending ->> 'n')::int from szero.rooms where id = a.rid)));
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

-- Hand something to an ally standing on the same space as my commando. It takes my action for the turn.
-- Only in team games and all-against-the-virus games. p_item: card:red | card:blue | card:yellow | negatron | disruptor | decoder
create or replace function public.szero_give(p_code text, p_token uuid, p_item text, p_to uuid) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare
  a record;
  rm szero.rooms; me szero.players; tg szero.players;
  is_card boolean := p_item like 'card:%';
  thing text := split_part(p_item, ':', 2);
begin
  a := szero.auth(p_code, p_token);
  rm := szero.my_turn(a.rid, a.pid);
  if rm.turn_piece <> 'commando' then raise exception 'Only your commando can hand things over.'; end if;
  select * into me from szero.players where id = a.pid;
  select * into tg from szero.players where id = p_to and room_id = a.rid and playing and not has_left;
  if tg.id is null or tg.id = a.pid then raise exception 'They are not in this mission.'; end if;
  if not szero.allies(rm.mode, me.slot, tg.slot) then raise exception 'You can only give to someone on your side.'; end if;
  if tg.pos is distinct from me.pos then raise exception 'You have to be on the same space to hand it over.'; end if;
  if is_card then
    if thing = 'green' or not (thing = any (me.cards)) then raise exception 'You don''t have that to give.'; end if;
    if thing = any (tg.cards) then raise exception 'They already have one.'; end if;
    update szero.players set cards = array_remove(cards, thing) where id = a.pid;
    update szero.players set cards = cards || thing where id = tg.id;
  else
    if not (p_item = any (me.avds)) then raise exception 'You don''t have that to give.'; end if;
    if p_item = any (tg.avds) then raise exception 'They already have one.'; end if;
    update szero.players set avds = array_remove(avds, p_item) where id = a.pid;
    update szero.players set avds = avds || p_item where id = tg.id;
  end if;
  delete from szero.items where room_id = a.rid and player_id = tg.id and item = p_item;   -- they needn't find their own now
  perform szero.hide(a.rid, a.pid, p_item);                                                  -- and mine is out there again
  perform szero.say(a.rid, 'station', 'gave', jsonb_build_object('from', szero.color(me.slot), 'to', szero.color(tg.slot), 'item', p_item));
  perform szero.advance(a.rid);
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

-- Answer a button prompt: N different shield buttons against an attack, or one termination button in the final battle.
create or replace function public.szero_press(p_code text, p_token uuid, p_buttons jsonb) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare a record; rm szero.rooms; need int; btns int[];
begin
  if jsonb_typeof(p_buttons) = 'array' then
    btns := array(select x::int from jsonb_array_elements_text(p_buttons) x);
  end if;
  a := szero.auth(p_code, p_token);
  select * into rm from szero.rooms where id = a.rid for update;
  if rm.phase <> 'play' or rm.pending is null or (rm.pending ->> 'pid')::uuid is distinct from a.pid then
    return szero.state(a.rid, a.pid);       -- too late, or not yours to answer
  end if;
  need := (rm.pending ->> 'n')::int;
  if btns is null or cardinality(btns) <> need
     or (select count(distinct b) from unnest(btns) b where b between 0 and 3) <> need then
    raise exception 'Press % different button%.', need, case when need = 1 then '' else 's' end;
  end if;
  perform szero.resolve(a.rid, btns);
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

create or replace function public.szero_back_to_lobby(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare a record; rm szero.rooms;
begin
  a := szero.auth(p_code, p_token);
  select * into rm from szero.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can do that.'; end if;
  update szero.players set playing = false where room_id = a.rid;
  update szero.rooms set phase = 'lobby', pending = null, turn_id = null, events = '[]' where id = a.rid;
  perform szero.bump(a.rid);
  return szero.state(a.rid, a.pid);
end $$;

create or replace function public.szero_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = szero, public, pg_temp as $$
declare a record; rm szero.rooms;
begin
  a := szero.auth(p_code, p_token);
  select * into rm from szero.rooms where id = a.rid for update;
  update szero.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform szero.pick_host(a.rid); end if;
  if rm.phase = 'play' and rm.pending is not null and (rm.pending ->> 'pid')::uuid = a.pid then
    perform szero.resolve(a.rid, null);
  end if;
  if rm.phase = 'play' and not exists (select 1 from szero.players where room_id = a.rid and playing and not has_left) then
    update szero.rooms set phase = 'lobby', pending = null, turn_id = null where id = a.rid;
  end if;
  perform szero.bump(a.rid);
  perform szero.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- permissions
do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema szero from anon, authenticated;
    grant select on public.szero_pings to anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'szero\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
-- Station Zero: the map. 4 sectors, each with a docking bay, 6 coded rooms and connector pads; link pads join neighbouring sectors.
insert into szero.nodes (id, kind, sector, color, code, x, y) values
('red.D', 'bay', 'red', 'red', null, 70, 70),
('red.P0', 'pad', 'red', null, null, 160, 160),
('red.G1', 'room', 'red', 'green', '101', 285, 90),
('red.G2', 'room', 'red', 'green', '011', 90, 285),
('red.P1', 'pad', 'red', null, null, 400, 95),
('red.P2', 'pad', 'red', null, null, 95, 400),
('red.C1', 'room', 'red', 'blue', '110', 410, 215),
('red.C2', 'room', 'red', 'yellow', '202', 215, 410),
('red.G3', 'room', 'red', 'green', '001', 250, 250),
('red.PC', 'pad', 'red', null, null, 335, 335),
('red.C3', 'room', 'red', 'red', '002', 425, 425),
('yellow.D', 'bay', 'yellow', 'yellow', null, 930, 70),
('yellow.P0', 'pad', 'yellow', null, null, 840, 160),
('yellow.G1', 'room', 'yellow', 'green', '122', 715, 90),
('yellow.G2', 'room', 'yellow', 'green', '010', 910, 285),
('yellow.P1', 'pad', 'yellow', null, null, 600, 95),
('yellow.P2', 'pad', 'yellow', null, null, 905, 400),
('yellow.C1', 'room', 'yellow', 'red', '102', 590, 215),
('yellow.C2', 'room', 'yellow', 'blue', '210', 785, 410),
('yellow.G3', 'room', 'yellow', 'green', '020', 750, 250),
('yellow.PC', 'pad', 'yellow', null, null, 665, 335),
('yellow.C3', 'room', 'yellow', 'yellow', '000', 575, 425),
('green.D', 'bay', 'green', 'green', null, 930, 930),
('green.P0', 'pad', 'green', null, null, 840, 840),
('green.G1', 'room', 'green', 'green', '121', 715, 910),
('green.G2', 'room', 'green', 'green', '120', 910, 715),
('green.P1', 'pad', 'green', null, null, 600, 905),
('green.P2', 'pad', 'green', null, null, 905, 600),
('green.C1', 'room', 'green', 'yellow', '212', 590, 785),
('green.C2', 'room', 'green', 'red', '111', 785, 590),
('green.G3', 'room', 'green', 'green', '200', 750, 750),
('green.PC', 'pad', 'green', null, null, 665, 665),
('green.C3', 'room', 'green', 'blue', '221', 575, 575),
('blue.D', 'bay', 'blue', 'blue', null, 70, 930),
('blue.P0', 'pad', 'blue', null, null, 160, 840),
('blue.G1', 'room', 'blue', 'green', '201', 285, 910),
('blue.G2', 'room', 'blue', 'green', '112', 90, 715),
('blue.P1', 'pad', 'blue', null, null, 400, 905),
('blue.P2', 'pad', 'blue', null, null, 95, 600),
('blue.C1', 'room', 'blue', 'yellow', '220', 410, 785),
('blue.C2', 'room', 'blue', 'blue', '021', 215, 590),
('blue.G3', 'room', 'blue', 'green', '022', 250, 750),
('blue.PC', 'pad', 'blue', null, null, 335, 665),
('blue.C3', 'room', 'blue', 'red', '211', 425, 575),
('L.top', 'pad', null, null, null, 500, 95),
('L.right', 'pad', null, null, null, 905, 500),
('L.bottom', 'pad', null, null, null, 500, 905),
('L.left', 'pad', null, null, null, 95, 500)
on conflict (id) do update set kind = excluded.kind, sector = excluded.sector, color = excluded.color, code = excluded.code, x = excluded.x, y = excluded.y;
insert into szero.edges (a, b) values
('red.D', 'red.P0'),
('red.P0', 'red.G1'),
('red.P0', 'red.G2'),
('red.G1', 'red.P1'),
('red.G2', 'red.P2'),
('red.P1', 'red.C1'),
('red.P2', 'red.C2'),
('red.P0', 'red.G3'),
('red.G3', 'red.PC'),
('red.C1', 'red.PC'),
('red.C2', 'red.PC'),
('red.PC', 'red.C3'),
('yellow.D', 'yellow.P0'),
('yellow.P0', 'yellow.G1'),
('yellow.P0', 'yellow.G2'),
('yellow.G1', 'yellow.P1'),
('yellow.G2', 'yellow.P2'),
('yellow.P1', 'yellow.C1'),
('yellow.P2', 'yellow.C2'),
('yellow.P0', 'yellow.G3'),
('yellow.G3', 'yellow.PC'),
('yellow.C1', 'yellow.PC'),
('yellow.C2', 'yellow.PC'),
('yellow.PC', 'yellow.C3'),
('green.D', 'green.P0'),
('green.P0', 'green.G1'),
('green.P0', 'green.G2'),
('green.G1', 'green.P1'),
('green.G2', 'green.P2'),
('green.P1', 'green.C1'),
('green.P2', 'green.C2'),
('green.P0', 'green.G3'),
('green.G3', 'green.PC'),
('green.C1', 'green.PC'),
('green.C2', 'green.PC'),
('green.PC', 'green.C3'),
('blue.D', 'blue.P0'),
('blue.P0', 'blue.G1'),
('blue.P0', 'blue.G2'),
('blue.G1', 'blue.P1'),
('blue.G2', 'blue.P2'),
('blue.P1', 'blue.C1'),
('blue.P2', 'blue.C2'),
('blue.P0', 'blue.G3'),
('blue.G3', 'blue.PC'),
('blue.C1', 'blue.PC'),
('blue.C2', 'blue.PC'),
('blue.PC', 'blue.C3'),
('L.top', 'red.P1'),
('L.top', 'yellow.P1'),
('L.right', 'yellow.P2'),
('L.right', 'green.P2'),
('L.bottom', 'green.P1'),
('L.bottom', 'blue.P1'),
('L.left', 'blue.P2'),
('L.left', 'red.P2'),
('red.P0', 'red.D'),
('red.G1', 'red.P0'),
('red.G2', 'red.P0'),
('red.P1', 'red.G1'),
('red.P2', 'red.G2'),
('red.C1', 'red.P1'),
('red.C2', 'red.P2'),
('red.G3', 'red.P0'),
('red.PC', 'red.G3'),
('red.PC', 'red.C1'),
('red.PC', 'red.C2'),
('red.C3', 'red.PC'),
('yellow.P0', 'yellow.D'),
('yellow.G1', 'yellow.P0'),
('yellow.G2', 'yellow.P0'),
('yellow.P1', 'yellow.G1'),
('yellow.P2', 'yellow.G2'),
('yellow.C1', 'yellow.P1'),
('yellow.C2', 'yellow.P2'),
('yellow.G3', 'yellow.P0'),
('yellow.PC', 'yellow.G3'),
('yellow.PC', 'yellow.C1'),
('yellow.PC', 'yellow.C2'),
('yellow.C3', 'yellow.PC'),
('green.P0', 'green.D'),
('green.G1', 'green.P0'),
('green.G2', 'green.P0'),
('green.P1', 'green.G1'),
('green.P2', 'green.G2'),
('green.C1', 'green.P1'),
('green.C2', 'green.P2'),
('green.G3', 'green.P0'),
('green.PC', 'green.G3'),
('green.PC', 'green.C1'),
('green.PC', 'green.C2'),
('green.C3', 'green.PC'),
('blue.P0', 'blue.D'),
('blue.G1', 'blue.P0'),
('blue.G2', 'blue.P0'),
('blue.P1', 'blue.G1'),
('blue.P2', 'blue.G2'),
('blue.C1', 'blue.P1'),
('blue.C2', 'blue.P2'),
('blue.G3', 'blue.P0'),
('blue.PC', 'blue.G3'),
('blue.PC', 'blue.C1'),
('blue.PC', 'blue.C2'),
('blue.C3', 'blue.PC'),
('red.P1', 'L.top'),
('yellow.P1', 'L.top'),
('yellow.P2', 'L.right'),
('green.P2', 'L.right'),
('green.P1', 'L.bottom'),
('blue.P1', 'L.bottom'),
('blue.P2', 'L.left'),
('red.P2', 'L.left')
on conflict do nothing;
