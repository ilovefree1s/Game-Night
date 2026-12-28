-- Euchre: 2 on 2 with 24 cards (9 up to ace), both bowers, going alone, first to 10 (or 5). Everyone only ever gets sent their own cards.
-- Computer players fill the empty seats, and look after the seat of anyone who leaves or gets skipped until they're back.
-- Seats 0 and 2 are partners, and 1 and 3. A card is its rank and suit: 9h, Th, Jh, Qh, Kh, Ah.
-- Run the whole file in the Supabase SQL editor.

drop schema if exists euch cascade;
create schema euch;

create table euch.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby', -- lobby | play | over
  step          text,                          -- in play: deal, order (the turned-up card), name (any other suit), redeal, discard, card, trick (it's being won), score
  goal          int not null default 10,
  stick         boolean not null default true, -- the dealer has to call it if everyone passes twice
  hand_no       int not null default 0,
  dealer        int not null default 0,
  turn          int,
  up            text,                          -- the turned-up card
  kitty         text[],
  trump         text,
  maker         int,
  alone         boolean not null default false,
  bids          jsonb not null default '{}',   -- seat -> pass, pass2, order, name: what everyone said
  trick         jsonb not null default '[]',   -- [{"s": seat, "c": card}, ...]
  trick_no      int not null default 0,
  won           int[] not null default '{0,0,0,0}', -- tricks by seat (1 is seat 0)
  score         int[] not null default '{0,0}',
  last          jsonb,                         -- how the hand came out
  winner        int,                           -- team 0 or 1
  phase_ends_at timestamptz,                   -- when this step moves along, or when a computer player acts
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table euch.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references euch.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  seat      int,                               -- 0 to 3, or nobody's: watching
  is_bot    boolean not null default false,
  in_game   boolean not null default false,
  hand      text[] not null default '{}',
  score     int not null default 0,            -- their team's points at the end, which is what the Trophy Room looks at
  ok        boolean not null default false,    -- ready for the next hand
  has_left  boolean not null default false,
  skipped   boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on euch.players (room_id);

drop table if exists public.euch_pings;
create table public.euch_pings (room_id uuid primary key, version bigint not null);
alter table public.euch_pings enable row level security;
create policy "anyone can read pings" on public.euch_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.euch_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create or replace function euch.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function euch.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function euch.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function euch.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update euch.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.euch_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function euch.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from euch.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function euch.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from euch.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function euch.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from euch.players where room_id = rid and not has_left and not is_bot and euch.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update euch.rooms set host_id = nh where id = rid; end if;
end $$;

create or replace function euch.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from euch.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from euch.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones euchlock with the scoring)
  if exists (select 1 from euch.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from euch.rooms where id = rid for update skip locked;
  if found then update euch.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;


-- ---------------------------------------------------------------- the cards
-- The jack of trump's color (the left bower) belongs to the trump suit.
create or replace function euch.mate(s text) returns text language sql immutable as $$ select case s when 'h' then 'd' when 'd' then 'h' when 's' then 'c' when 'c' then 's' end $$;
create or replace function euch.suit(c text, t text) returns text language sql immutable as $$ select case when left(c, 1) = 'J' and right(c, 1) = euch.mate(t) then t else right(c, 1) end $$;
create or replace function euch.power(c text, t text, led text) returns int language sql immutable as $$
  select case when c = 'J' || t then 100 when c = 'J' || euch.mate(t) then 99 when right(c, 1) = t then 50 + strpos('9TJQKA', left(c, 1)) when led is null or right(c, 1) = led then strpos('9TJQKA', left(c, 1)) else 0 end
$$;
create or replace function euch.legal(h text[], t text, led text) returns text[] language sql immutable as $$
  select case when led is null or not exists (select 1 from unnest(h) x where euch.suit(x, t) = led) then h else array(select x from unnest(h) x where euch.suit(x, t) = led) end
$$;
create or replace function euch.led(rm euch.rooms) returns text language sql immutable as $$ select euch.suit(rm.trick -> 0 ->> 'c', rm.trump) $$;
create or replace function euch.best(rm euch.rooms) returns int language sql immutable as $$          -- the seat winning the trick so far
  select (x ->> 's')::int from jsonb_array_elements(rm.trick) x order by euch.power(x ->> 'c', rm.trump, euch.led(rm)) desc limit 1
$$;
-- Next to act: around to the left, past the partner of anyone going alone.
create or replace function euch.after(rm euch.rooms, s int) returns int language sql immutable as $$
  select case when rm.alone and (s + 1) % 4 = (rm.maker + 2) % 4 then (s + 2) % 4 else (s + 1) % 4 end
$$;

create or replace function euch.go(rid uuid, st text, s int, secs numeric) returns void language sql as $$
  update euch.rooms set step = st, turn = s, phase_ends_at = now() + make_interval(secs => secs) where id = rid
$$;

-- ---------------------------------------------------------------- the hand
create or replace function euch.deal(rid uuid) returns void language plpgsql as $$
declare rm euch.rooms; k text[];
begin
  select array_agg(r || s order by random()) into k from unnest(array['9', 'T', 'J', 'Q', 'K', 'A']) r, unnest(array['s', 'h', 'd', 'c']) s;
  select * into rm from euch.rooms where id = rid;
  update euch.players set hand = k[seat * 5 + 1 : seat * 5 + 5], ok = false where room_id = rid and in_game and seat is not null;
  update euch.rooms set dealer = case when rm.hand_no = 0 then floor(random() * 4)::int else (rm.dealer + 1) % 4 end, hand_no = rm.hand_no + 1, up = k[21], kitty = k[22:24], trump = null, maker = null, alone = false,
    bids = '{}', trick = '[]', trick_no = 0, won = '{0,0,0,0}', last = null where id = rid;
  perform euch.go(rid, 'deal', null, 1.6);
end $$;

create or replace function euch.lead_off(rid uuid) returns void language plpgsql as $$
declare rm euch.rooms;
begin
  select * into rm from euch.rooms where id = rid;
  update euch.rooms set trick = '[]', trick_no = 1 where id = rid;
  perform euch.go(rid, 'card', euch.after(rm, rm.dealer), 1.4);
end $$;

-- what: pass, order, name
create or replace function euch.bid(rid uuid, s int, what text, su text, solo boolean) returns boolean language plpgsql as $$
declare rm euch.rooms;
begin
  select * into rm from euch.rooms where id = rid;
  if rm.turn is distinct from s then return false; end if;
  if what = 'pass' then
    if rm.step = 'name' and s = rm.dealer and rm.stick then return false; end if;
    update euch.rooms set bids = bids || jsonb_build_object(s, case rm.step when 'name' then 'pass2' else 'pass' end) where id = rid;
    if s <> rm.dealer then perform euch.go(rid, rm.step, (s + 1) % 4, 1.1);
    elsif rm.step = 'order' then perform euch.go(rid, 'name', (s + 1) % 4, 1.8);
    else perform euch.go(rid, 'redeal', null, 2.4); end if;
    return true;
  end if;
  if what = 'order' and rm.step = 'order' then su := right(rm.up, 1);
  elsif what = 'name' and rm.step = 'name' and su in ('s', 'h', 'd', 'c') and su <> right(rm.up, 1) then null;
  else return false; end if;
  update euch.rooms set trump = su, maker = s, alone = coalesce(solo, false), bids = bids || jsonb_build_object(s, what) where id = rid;
  -- the dealer picks the card up and puts one back, unless they're sitting this one out
  if what = 'order' and not (coalesce(solo, false) and rm.dealer = (s + 2) % 4) then
    update euch.players set hand = hand || rm.up where room_id = rid and in_game and seat = rm.dealer;
    perform euch.go(rid, 'discard', rm.dealer, 1.4);
  else perform euch.lead_off(rid); end if;
  return true;
end $$;

create or replace function euch.toss(rid uuid, s int, c text) returns boolean language plpgsql as $$
declare rm euch.rooms;
begin
  select * into rm from euch.rooms where id = rid;
  if rm.step <> 'discard' or rm.turn is distinct from s then return false; end if;
  update euch.players set hand = array_remove(hand, c) where room_id = rid and in_game and seat = s and c = any (hand);
  if not found then return false; end if;
  perform euch.lead_off(rid); return true;
end $$;

create or replace function euch.lay(rid uuid, s int, c text) returns boolean language plpgsql as $$
declare rm euch.rooms; h text[];
begin
  select * into rm from euch.rooms where id = rid;
  if rm.step <> 'card' or rm.turn is distinct from s then return false; end if;
  select hand into h from euch.players where room_id = rid and in_game and seat = s;
  if c is null or not c = any (euch.legal(h, rm.trump, euch.led(rm))) then return false; end if;
  update euch.players set hand = array_remove(hand, c) where room_id = rid and in_game and seat = s;
  update euch.rooms set trick = trick || jsonb_build_object('s', s, 'c', c) where id = rid returning * into rm;
  if jsonb_array_length(rm.trick) < (case when rm.alone then 3 else 4 end) then perform euch.go(rid, 'card', euch.after(rm, s), 1.1);
  else
    s := euch.best(rm); update euch.rooms set won[s + 1] = won[s + 1] + 1 where id = rid;
    perform euch.go(rid, 'trick', s, 1.9);
  end if;
  return true;
end $$;

create or replace function euch.score_hand(rid uuid) returns void language plpgsql as $$
declare rm euch.rooms; t int; n int; pts int; win int;
begin
  select * into rm from euch.rooms where id = rid;
  t := rm.maker % 2; n := rm.won[t + 1] + rm.won[t + 3];
  if n < 3 then win := 1 - t; pts := 2; else win := t; pts := case when n < 5 then 1 when rm.alone then 4 else 2 end; end if;
  update euch.rooms set score[win + 1] = score[win + 1] + pts, last = jsonb_build_object('team', win, 'pts', pts, 'made', n >= 3, 'n', n, 'maker', rm.maker, 'alone', rm.alone, 'trump', rm.trump) where id = rid;
  perform euch.go(rid, 'score', null, 12);
end $$;

-- ---------------------------------------------------------------- computer players (they only look at their own cards)
-- How good a hand is if t is trump: about how many tricks it's worth, times ten.
create or replace function euch.worth(h text[], t text) returns int language sql immutable as $$
  select (coalesce(sum(case when euch.power(x, t, null) = 100 then 30 when euch.power(x, t, null) = 99 then 25 when right(x, 1) = t then 11 + strpos('9TJQKA', left(x, 1)) when left(x, 1) = 'A' then 11 when left(x, 1) = 'K' then 3 else 0 end), 0)
    + case when exists (select 1 from unnest(h) y where euch.suit(y, t) = t) then 5 * (4 - count(distinct euch.suit(x, t))) else 0 end)::int from unnest(h) x
$$;
create or replace function euch.worst(h text[], t text) returns text language sql immutable as $$          -- the one to put back: a lone low card first, so there's a suit to trump
  select x from unnest(h) x order by euch.power(x, t, null) + case when euch.suit(x, t) <> t and left(x, 1) = 'A' then 12 else 0 end
    + case when euch.suit(x, t) <> t and (select count(*) from unnest(h) y where euch.suit(y, t) = euch.suit(x, t)) = 1 then -4 else 0 end, x limit 1
$$;

create or replace function euch.bot(rid uuid) returns void language plpgsql as $$
declare rm euch.rooms; h text[]; s int; t text; v int; best int := -1; su text; ok text[]; led text; c text; top int; ahead int; final boolean;
begin
  select * into rm from euch.rooms where id = rid; s := rm.turn;
  select hand into h from euch.players where room_id = rid and in_game and seat = s;
  if rm.step = 'order' then
    t := right(rm.up, 1);
    if s = rm.dealer then h := array_remove(h || rm.up, euch.worst(h || rm.up, t)); v := euch.worth(h, t);
    else v := euch.worth(h, t) + case when rm.dealer = (s + 2) % 4 then 1 else -1 end * least(18, euch.power(rm.up, t, null) - 42); end if;      -- helps or hurts, depending on who gets it
    perform euch.bid(rid, s, case when v >= 52 then 'order' else 'pass' end, null, v >= 90);
  elsif rm.step = 'name' then
    foreach t in array array['s', 'h', 'd', 'c'] loop
      continue when t = right(rm.up, 1); v := euch.worth(h, t); if v > best then best := v; su := t; end if;
    end loop;
    if best >= 52 or (s = rm.dealer and rm.stick) then perform euch.bid(rid, s, 'name', su, best >= 90); else perform euch.bid(rid, s, 'pass', null, false); end if;
  elsif rm.step = 'discard' then perform euch.toss(rid, s, euch.worst(h, rm.trump));
  elsif rm.step = 'card' then
    t := rm.trump; led := euch.led(rm); ok := euch.legal(h, t, led);
    if led is null then                                             -- leading: the caller pulls trump with the big ones, then aces, then whatever's lowest
      if rm.maker = s or (rm.maker = (s + 2) % 4 and rm.trick_no > 1) then select x into c from unnest(ok) x where euch.power(x, t, null) >= 99 or (rm.maker = s and rm.trick_no = 1 and euch.suit(x, t) = t and euch.power(x, t, null) >= 55) order by euch.power(x, t, null) desc limit 1; end if;
      if c is null then select x into c from unnest(ok) x where left(x, 1) = 'A' and euch.suit(x, t) <> t order by (select count(*) from unnest(h) y where right(y, 1) = right(x, 1)), random() limit 1; end if;
      if c is null then select x into c from unnest(ok) x order by euch.power(x, t, null), random() limit 1; end if;
    else
      ahead := euch.best(rm); select max(euch.power(x ->> 'c', t, led)) into top from jsonb_array_elements(rm.trick) x;
      final := jsonb_array_length(rm.trick) = case when rm.alone then 2 else 3 end;
      if ahead = (s + 2) % 4 and (final or top >= 6) then c := null;                                   -- partner has it: save the good ones
      elsif final or led <> t then select x into c from unnest(ok) x where euch.power(x, t, led) > top order by case when final or euch.suit(x, t) = t then euch.power(x, t, led) else -euch.power(x, t, led) end limit 1;      -- take it as cheaply as it can
      else select x into c from unnest(ok) x where euch.power(x, t, led) > top order by euch.power(x, t, led) desc limit 1; end if;
      if c is null then select x into c from unnest(ok) x order by euch.power(x, t, null) + case when euch.suit(x, t) <> t and left(x, 1) = 'A' then 7 else 0 end, random() limit 1; end if;
    end if;
    perform euch.lay(rid, s, c);
  end if;
end $$;

-- ---------------------------------------------------------------- keeping it moving
create or replace function euch.tick(rid uuid) returns void language plpgsql as $$
declare rm euch.rooms; changed boolean := false; auto boolean;
begin
  select * into rm from euch.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from euch.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform euch.pick_host(rid);
    if (select host_id from euch.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' then
    if rm.step in ('order', 'name', 'discard', 'card') then
      select is_bot or has_left or skipped into auto from euch.players where room_id = rid and in_game and seat = rm.turn;
      if coalesce(auto, false) and now() >= rm.phase_ends_at then perform euch.bot(rid); changed := true; end if;
    elsif rm.step = 'score' then
      if now() >= rm.phase_ends_at or not exists (select 1 from euch.players where room_id = rid and in_game and seat is not null and not is_bot and not has_left and not skipped and not ok) then
        if greatest(rm.score[1], rm.score[2]) >= rm.goal then
          update euch.players set score = rm.score[seat % 2 + 1] where room_id = rid and in_game and seat is not null;
          update euch.rooms set phase = 'over', step = null, turn = null, phase_ends_at = null, winner = case when rm.score[1] > rm.score[2] then 0 else 1 end where id = rid;
        else perform euch.deal(rid); end if; changed := true;
      end if;
    elsif now() >= rm.phase_ends_at then
      if rm.step = 'deal' then perform euch.go(rid, 'order', (rm.dealer + 1) % 4, 1.2);
      elsif rm.step = 'redeal' then perform euch.deal(rid);
      elsif rm.step = 'trick' then
        if rm.trick_no >= 5 then perform euch.score_hand(rid);
        else update euch.rooms set trick = '[]', trick_no = trick_no + 1 where id = rid; perform euch.go(rid, 'card', rm.turn, 1.1); end if;
      end if; changed := true;
    end if;
  end if;
  if changed then perform euch.bump(rid); end if;
end $$;

create or replace function euch.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm euch.rooms; me euch.players; mine boolean;
begin
  select * into rm from euch.rooms where id = rid; select * into me from euch.players where id = pid;
  mine := rm.phase = 'play' and me.in_game and me.seat is not null;
  return jsonb_build_object('now', euch.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'step', rm.step, 'goal', rm.goal, 'stick', rm.stick, 'hand_no', rm.hand_no, 'dealer', rm.dealer, 'turn', rm.turn,
      'up', case when rm.step in ('order', 'name', 'redeal') then rm.up end, 'trump', rm.trump, 'maker', rm.maker, 'alone', rm.alone, 'bids', rm.bids, 'trick', rm.trick, 'trick_no', rm.trick_no,
      'won', to_jsonb(rm.won), 'score', to_jsonb(rm.score), 'last', rm.last, 'winner', rm.winner, 'phase_ends_at', euch.ms(rm.phase_ends_at),
      'hand', case when mine then to_jsonb(me.hand) end, 'legal', case when mine and rm.step = 'card' and rm.turn = me.seat then to_jsonb(euch.legal(me.hand, rm.trump, euch.led(rm))) end),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'seat', p.seat, 'is_bot', p.is_bot, 'in_game', p.in_game, 'cards', cardinality(p.hand), 'ok', p.ok,
        'gone', p.has_left, 'skipped', p.skipped, 'connected', p.is_bot or euch.connected(p.last_seen)) order by p.joined_at, p.id), '[]'::jsonb)
      from euch.players p where p.room_id = rid and (not p.has_left or (p.in_game and p.seat is not null and rm.phase <> 'lobby'))));
end $$;

-- ---------------------------------------------------------------- what the phones call
create or replace function public.euch_current_lobby() returns jsonb
language sql stable security definer set search_path = euch, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from euch.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from euch.players where room_id = r.id and not has_left and not is_bot))
  from euch.rooms r
  where exists (select 1 from euch.players p where p.room_id = r.id and not p.has_left and not p.is_bot and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.euch_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = euch, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.euch_pings where room_id in (select id from euch.rooms where updated_at < now() - interval '12 hours');
  delete from euch.rooms where updated_at < now() - interval '12 hours';
  insert into euch.rooms (code) values (euch.gen_code()) returning id into rid;
  insert into euch.players (room_id, token, nickname, slot, seat) values (rid, p_token, euch.clean_nick(rid, p_nickname), 0, 0) returning id into pid;
  update euch.rooms set host_id = pid where id = rid;
  perform euch.bump(rid);
  return euch.state(rid, pid);
end $$;

create or replace function public.euch_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = euch, public, pg_temp as $$
declare rm euch.rooms; pid uuid; s int; st int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from euch.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from euch.players where room_id = rm.id and token = p_token and not is_bot;
  if rm.phase = 'lobby' then      -- the second person in sits across from the first, so two people start out as partners
    select x into st from unnest(array[0, 2, 1, 3]) with ordinality z(x, o) where not exists (select 1 from euch.players where room_id = rm.id and not has_left and seat = x and id is distinct from pid) order by o limit 1;
  end if;
  if pid is not null then update euch.players set has_left = false, skipped = false, last_seen = now(), seat = case when rm.phase = 'lobby' then coalesce(st, seat) else seat end where id = pid and has_left;
  else
    if (select count(*) from euch.players where room_id = rm.id and not has_left and not is_bot) >= 12 then raise exception 'That lobby is full (12 people).'; end if;
    select min(g) into s from generate_series(0, 40) g where g not in (select slot from euch.players where room_id = rm.id);
    insert into euch.players (room_id, token, nickname, slot, seat) values (rm.id, p_token, euch.clean_nick(rm.id, p_nickname), coalesce(s, 0), st) returning id into pid;
  end if;
  perform euch.bump(rm.id);
  return euch.state(rm.id, pid);
end $$;

create or replace function public.euch_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = euch, public, pg_temp as $$
declare a record;
begin
  a := euch.auth(p_code, p_token);
  perform euch.tick(a.rid);
  return euch.state(a.rid, a.pid);
end $$;

create or replace function public.euch_set_options(p_code text, p_token uuid, p_goal int default null, p_stick boolean default null, p_mix boolean default null) returns jsonb
language plpgsql security definer set search_path = euch, public, pg_temp as $$
declare a record; rm euch.rooms;
begin
  a := euch.auth(p_code, p_token);
  select * into rm from euch.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update euch.rooms set goal = case when p_goal in (5, 10) then p_goal else goal end, stick = coalesce(p_stick, stick) where id = a.rid;
  if p_mix then                                                     -- everyone at the table, dealt out to the seats again
    with t as (select id, row_number() over (order by random()) n from euch.players where room_id = a.rid and not has_left and seat is not null), z as (select x, row_number() over (order by random()) n from generate_series(0, 3) x)
    update euch.players p set seat = z.x from t join z using (n) where p.id = t.id;
  end if;
  perform euch.bump(a.rid);
  return euch.state(a.rid, a.pid);
end $$;

-- Sit somewhere. In the lobby you trade with whoever is there. Once it's going, someone watching can take over from the computer.
create or replace function public.euch_sit(p_code text, p_token uuid, p_seat int) returns jsonb
language plpgsql security definer set search_path = euch, public, pg_temp as $$
declare a record; rm euch.rooms; me euch.players; o euch.players;
begin
  a := euch.auth(p_code, p_token);
  select * into rm from euch.rooms where id = a.rid for update;
  select * into me from euch.players where id = a.pid;
  if p_seat is null or p_seat not between 0 and 3 or me.seat is not distinct from p_seat then return euch.state(a.rid, a.pid); end if;
  if rm.phase = 'lobby' then
    update euch.players set seat = me.seat where room_id = a.rid and seat = p_seat;
    update euch.players set seat = p_seat where id = a.pid;
  elsif rm.phase = 'play' and me.seat is null then
    select * into o from euch.players where room_id = a.rid and in_game and seat = p_seat and (is_bot or has_left);
    if o.id is null then raise exception 'Somebody is sitting there.'; end if;
    if o.is_bot then delete from euch.players where id = o.id; else update euch.players set seat = null, in_game = false, hand = '{}' where id = o.id; end if;
    update euch.players set seat = p_seat, in_game = true, hand = o.hand, ok = o.ok where id = a.pid;
  end if;
  perform euch.bump(a.rid);
  return euch.state(a.rid, a.pid);
end $$;

create or replace function public.euch_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = euch, public, pg_temp as $$
declare a record; rm euch.rooms; s int; k int;
begin
  a := euch.auth(p_code, p_token);
  select * into rm from euch.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return euch.state(a.rid, a.pid); end if;
  update euch.players set seat = null where room_id = a.rid and (has_left or skipped or not euch.around(last_seen));
  if not exists (select 1 from euch.players where room_id = a.rid and seat is not null) then raise exception 'Somebody has to sit down first.'; end if;
  delete from euch.players where room_id = a.rid and is_bot;
  for s in select x from generate_series(0, 3) x where not exists (select 1 from euch.players where room_id = a.rid and seat = x) loop
    select min(g) into k from generate_series(0, 40) g where g not in (select slot from euch.players where room_id = a.rid);
    insert into euch.players (room_id, token, nickname, slot, seat, is_bot, joined_at) values (a.rid, gen_random_uuid(),
      euch.clean_nick(a.rid, (select u.x from unnest(array['Dusty', 'Marge', 'Lefty', 'Pickles', 'Big Earl', 'Dot']) u(x) where u.x not in (select nickname from euch.players where room_id = a.rid) order by random() limit 1)), k, s, true, clock_timestamp());
  end loop;
  update euch.players set in_game = seat is not null, score = 0, ok = false, hand = '{}' where room_id = a.rid;
  update euch.rooms set phase = 'play', hand_no = 0, score = '{0,0}', winner = null where id = a.rid;
  perform euch.deal(a.rid);
  perform euch.bump(a.rid);
  return euch.state(a.rid, a.pid);
end $$;

-- p_do: pass, order, name (with p_suit), toss (with p_card), play (with p_card), ok. A tap that comes too late is just ignored.
create or replace function public.euch_act(p_code text, p_token uuid, p_do text, p_card text default null, p_suit text default null, p_alone boolean default false) returns jsonb
language plpgsql security definer set search_path = euch, public, pg_temp as $$
declare a record; rm euch.rooms; me euch.players; done boolean := false;
begin
  a := euch.auth(p_code, p_token);
  select * into rm from euch.rooms where id = a.rid for update;
  select * into me from euch.players where id = a.pid;
  if rm.phase = 'play' and me.in_game and me.seat is not null then
    if p_do in ('pass', 'order', 'name') and rm.step in ('order', 'name') then done := euch.bid(a.rid, me.seat, p_do, p_suit, p_alone);
    elsif p_do = 'toss' then done := euch.toss(a.rid, me.seat, p_card);
    elsif p_do = 'play' then done := euch.lay(a.rid, me.seat, p_card);
    elsif p_do = 'ok' and rm.step = 'score' and not me.ok then update euch.players set ok = true where id = a.pid; done := true; end if;
    if done then perform euch.bump(a.rid); end if;
    if p_do = 'ok' then perform euch.tick(a.rid); end if;
  end if;
  return euch.state(a.rid, a.pid);
end $$;

create or replace function public.euch_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = euch, public, pg_temp as $$
declare a record; rm euch.rooms;
begin
  a := euch.auth(p_code, p_token);
  select * into rm from euch.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase = 'over' then
    delete from euch.players where room_id = a.rid and is_bot;
    update euch.players set seat = null where room_id = a.rid and has_left;
    update euch.players set in_game = false, hand = '{}' where room_id = a.rid;
    update euch.rooms set phase = 'lobby', step = null, turn = null, trump = null, trick = '[]', last = null, hand_no = 0 where id = a.rid;
    perform euch.bump(a.rid);
  end if;
  return euch.state(a.rid, a.pid);
end $$;

create or replace function public.euch_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = euch, public, pg_temp as $$
declare a record; rm euch.rooms;
begin
  a := euch.auth(p_code, p_token);
  select * into rm from euch.rooms where id = a.rid for update;
  update euch.players set has_left = true, last_seen = now() - interval '1 hour', seat = case when rm.phase = 'lobby' then null else seat end where id = a.pid;
  if rm.host_id = a.pid then perform euch.pick_host(a.rid); end if;
  perform euch.bump(a.rid);
  perform euch.tick(a.rid);
end $$;

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as fn from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'euch\_%' loop
    execute format('revoke all on function %s from public', f.fn);
    if exists (select 1 from pg_roles where rolname = 'anon') then execute format('grant execute on function %s to anon', f.fn); end if;
    if exists (select 1 from pg_roles where rolname = 'authenticated') then execute format('grant execute on function %s to authenticated', f.fn); end if;
  end loop;
end $$;

notify pgrst, 'reload schema';
