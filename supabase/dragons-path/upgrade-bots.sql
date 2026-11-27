-- Dragon's Path: computer players. Safe to run more than once, and on top of a game in progress.
-- A bot's move is worked out here in the database, a moment after its turn starts, whenever any phone checks in.

alter table dpath.players add column if not exists is_bot boolean not null default false;
alter table dpath.players add column if not exists bot_level text;

-- Bots never host.
create or replace function dpath.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from dpath.players
   where room_id = rid and not has_left and not is_bot and dpath.connected(last_seen)
   order by joined_at, id limit 1;
  if nh is not null then update dpath.rooms set host_id = nh where id = rid; end if;
end $$;

-- Where a dragon ends up from (r0, c0, port p0) on a board, and whether that takes it off the edge.
create or replace function dpath.walk(board jsonb, r0 int, c0 int, p0 int,
                                      out r int, out c int, out p int, out dead boolean) language plpgsql immutable as $$
declare
  opp constant int[] := array[5, 4, 7, 6, 1, 0, 3, 2];
  t jsonb; q int; guard int := 0;
begin
  r := r0; c := c0; p := p0; dead := false;
  loop
    t := board -> (r * 6 + c)::text;
    exit when t is null or guard > 80;
    guard := guard + 1;
    q := (t -> 'conn' ->> p)::int;
    if (q / 2 = 0 and r = 0) or (q / 2 = 1 and c = 5) or (q / 2 = 2 and r = 5) or (q / 2 = 3 and c = 0) then
      dead := true; p := q; return;
    end if;
    if q / 2 = 0 then r := r - 1; elsif q / 2 = 1 then c := c + 1; elsif q / 2 = 2 then r := r + 1; else c := c - 1; end if;
    p := opp[q + 1];
  end loop;
end $$;

-- Picks a tile and a turn for a bot.
--   easy:   avoids going out when it can, otherwise plays anything (and one move in five it doesn't even look)
--   medium: also likes knocking others out and staying away from the edge
--   hard:   also checks how many safe moves each choice would leave it next turn
create or replace function dpath.bot_choose(rid uuid, bid uuid, out o_tile int, out o_rot int) language plpgsql as $$
declare
  rm dpath.rooms;
  me dpath.players;
  lvl text;
  h int; k int; h2 int; k2 int;
  conn jsonb; conn2 jsonb;
  b2 jsonb; b3 jsonb;
  w record; w2 record; o record;
  dead boolean;
  kills int; future int;
  s numeric; best numeric := null;
begin
  select * into rm from dpath.rooms where id = rid;
  select * into me from dpath.players where id = bid;
  lvl := coalesce(me.bot_level, 'medium');
  if lvl = 'easy' and random() < 0.2 then
    o_tile := me.hand[1 + floor(random() * cardinality(me.hand))::int]; o_rot := floor(random() * 4)::int;
    return;
  end if;
  foreach h in array me.hand loop
    for k in 0..3 loop
      select dpath.turned(tl.conn, k) into conn from dpath.tiles tl where tl.id = h;
      b2 := rm.board || jsonb_build_object((me.r * 6 + me.c)::text, jsonb_build_object('conn', conn));
      dead := exists (select 1 from dpath.players x where x.room_id = rid and x.playing and x.alive and x.id <> bid
                       and x.r = me.r and x.c = me.c and x.p = (conn ->> me.p)::int);
      if not dead then
        select * into w from dpath.walk(b2, me.r, me.c, me.p);
        dead := w.dead;
      end if;
      if dead then
        s := -1000 + random();
      elsif lvl = 'easy' then
        s := random();
      else
        kills := 0;
        for o in select x.r, x.c, x.p from dpath.players x where x.room_id = rid and x.playing and x.alive and x.id <> bid
                  and x.r = me.r and x.c = me.c loop
          select * into w2 from dpath.walk(b2, o.r, o.c, o.p);
          if w2.dead then kills := kills + 1; end if;
        end loop;
        s := kills * 4 + least(w.r, w.c, 5 - w.r, 5 - w.c) + random() * 0.5;
        if lvl = 'hard' then
          future := 0;
          if cardinality(me.hand) > 1 then
            foreach h2 in array me.hand loop
              continue when h2 = h;
              for k2 in 0..3 loop
                select dpath.turned(tl.conn, k2) into conn2 from dpath.tiles tl where tl.id = h2;
                b3 := b2 || jsonb_build_object((w.r * 6 + w.c)::text, jsonb_build_object('conn', conn2));
                select * into w2 from dpath.walk(b3, w.r, w.c, w.p);
                if not w2.dead then future := future + 1; end if;
              end loop;
            end loop;
          else
            future := 4;
          end if;
          s := s + 1.5 * future - (case when future = 0 then 50 else 0 end);
        end if;
      end if;
      if best is null or s > best then best := s; o_tile := h; o_rot := k; end if;
    end loop;
  end loop;
end $$;

create or replace function dpath.tick(rid uuid) returns void language plpgsql as $$
declare
  rm dpath.rooms;
  tp dpath.players;
  pick record;
  changed boolean := false;
begin
  select * into rm from dpath.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from dpath.players
                  where id = rm.host_id and not has_left and not is_bot and last_seen > now() - interval '20 seconds') then
    perform dpath.pick_host(rid);
    if (select host_id from dpath.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' then
    select * into tp from dpath.players where id = rm.turn_id;
    if tp.id is not null and tp.is_bot then
      if rm.turn_at < now() - interval '1.2 seconds' then          -- a short pause so you can see it "think"
        select * into pick from dpath.bot_choose(rid, tp.id);
        perform dpath.lay(rid, tp.id, pick.o_tile, pick.o_rot);
        changed := true;
      end if;
    elsif tp.id is not null and (tp.has_left or tp.last_seen < now() - interval '25 seconds') then
      perform dpath.lay(rid, tp.id, tp.hand[1 + floor(random() * cardinality(tp.hand))::int], floor(random() * 4)::int);
      changed := true;
    end if;
  end if;
  if changed then perform dpath.bump(rid); end if;
end $$;

create or replace function dpath.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm dpath.rooms; me dpath.players;
begin
  select * into rm from dpath.rooms where id = rid;
  select * into me from dpath.players where id = pid;
  return jsonb_build_object(
    'now', dpath.ms(clock_timestamp()),
    'me', pid,
    'room', jsonb_build_object(
      'id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'turn_id', rm.turn_id, 'winner_ids', to_jsonb(rm.winner_ids), 'deck_count', coalesce(cardinality(rm.deck), 0)),
    'board', rm.board,
    'event', rm.event, 'event_seq', rm.event_seq,
    'hand', (select coalesce(jsonb_agg(jsonb_build_object('id', tl.id, 'conn', to_jsonb(tl.conn)) order by h.ord), '[]'::jsonb)
               from unnest(me.hand) with ordinality h(id, ord) join dpath.tiles tl on tl.id = h.id),
    'players', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'nickname', p.nickname, 'slot', p.slot, 'playing', p.playing, 'alive', p.alive,
        'r', p.r, 'c', p.c, 'p', p.p, 'tiles', cardinality(p.hand), 'turn_order', p.turn_order, 'out_order', p.out_order,
        'is_bot', p.is_bot, 'bot_level', p.bot_level,
        'connected', dpath.connected(p.last_seen)
      ) order by p.joined_at, p.id), '[]'::jsonb)
      from dpath.players p where p.room_id = rid and (not p.has_left or p.playing)));
end $$;

-- A lobby only counts as open while a person is in it.
create or replace function public.dpath_current_lobby() returns jsonb
language sql stable security definer set search_path = dpath, public, pg_temp as $$
  select jsonb_build_object(
    'code', r.code, 'phase', r.phase,
    'host', (select nickname from dpath.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb)
                  from dpath.players where room_id = r.id and not has_left))
  from dpath.rooms r
  where exists (select 1 from dpath.players p
                 where p.room_id = r.id and not p.has_left and not p.is_bot and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.dpath_add_bot(p_code text, p_token uuid, p_level text) returns jsonb
language plpgsql security definer set search_path = dpath, public, pg_temp as $$
declare
  a record; rm dpath.rooms; n int; s int;
  names constant text[] := array['Ember', 'Fang', 'Smoke', 'Scales', 'Cinder', 'Talon', 'Blaze', 'Ash'];
begin
  a := dpath.auth(p_code, p_token);
  select * into rm from dpath.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can add bots.'; end if;
  if rm.phase = 'play' then raise exception 'Wait for this game to finish.'; end if;
  if p_level not in ('easy', 'medium', 'hard') then raise exception 'Unknown bot level.'; end if;
  select count(*) into n from dpath.players where room_id = a.rid and not has_left;
  if n >= 8 then raise exception 'The table is full (8 players).'; end if;
  select min(g) into s from generate_series(0, 7) g
   where g not in (select slot from dpath.players where room_id = a.rid and (not has_left or playing));
  insert into dpath.players (room_id, token, nickname, slot, is_bot, bot_level, last_seen)
    values (a.rid, gen_random_uuid(), dpath.clean_nick(a.rid, names[1 + floor(random() * 8)::int]), coalesce(s, 0),
            true, p_level, 'infinity');
  perform dpath.bump(a.rid);
  return dpath.state(a.rid, a.pid);
end $$;

create or replace function public.dpath_remove_bot(p_code text, p_token uuid, p_bot uuid) returns jsonb
language plpgsql security definer set search_path = dpath, public, pg_temp as $$
declare a record; rm dpath.rooms;
begin
  a := dpath.auth(p_code, p_token);
  select * into rm from dpath.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can remove bots.'; end if;
  if rm.phase = 'play' then raise exception 'Wait for this game to finish.'; end if;
  delete from dpath.players where id = p_bot and room_id = a.rid and is_bot;
  perform dpath.bump(a.rid);
  return dpath.state(a.rid, a.pid);
end $$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'dpath\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
