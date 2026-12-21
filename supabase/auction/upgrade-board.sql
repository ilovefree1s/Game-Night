-- 82-0 Auction upgrade: Board of 50 (the draft only uses 50 random legends; the last one drafting picks from what's left for $1).

alter table auc.rooms add column if not exists fifty boolean not null default false;

alter table auc.rooms add column if not exists board int[];

create or replace function auc.make_board(p_era text, p_five boolean, p_n int) returns int[] language plpgsql as $$
declare b int[] := '{}'; ps text;
begin
  if p_five then
    foreach ps in array array['PG', 'SG', 'SF', 'PF', 'C'] loop
      b := b || array(select id from auc.legends where pos = ps and auc.in_era(season, p_era) order by random() limit p_n);
    end loop;
  end if;
  b := b || array(select id from auc.legends where auc.in_era(season, p_era) and not (id = any (b)) order by random() limit 50 - cardinality(b));
  return array(select x from unnest(b) x order by random());
end $$;

create or replace function auc.advance(rid uuid) returns void language plpgsql as $$
declare rm auc.rooms; taken int[]; d int[]; guard int := 0;
begin
  update auc.rooms set sold = null, sold_at = null, pos = pos + 1, bid = 0, lead = -1, ends_at = null, skips = '{}', sellnow = '{}' where id = rid returning * into rm;
  d := auc.drafting(rid);
  if cardinality(d) = 0 then
    perform auc.simulate(rid); return;
  end if;
  loop
    if rm.pos >= cardinality(rm.pool) then
      select array_agg((r ->> 'id')::int) into taken from auc.players pl, jsonb_array_elements(pl.ros) r where pl.room_id = rid;
      update auc.rooms set pool = pool || array(select id from auc.legends where not (id = any (coalesce(taken, '{}'))) and auc.in_era(season, rm.era)
                                                   and (rm.board is null or id = any (rm.board)) order by random())
       where id = rid returning * into rm;
    end if;
    -- Starting Five: positions nobody still needs never come up.
    exit when not rm.five or cardinality(auc.eligible(rid, rm.pool[rm.pos + 1])) > 0 or guard > 400;
    update auc.rooms set pos = pos + 1 where id = rid returning * into rm;
    guard := guard + 1;
  end loop;
  -- Drafting alone and your one skip is used: he's yours for $1. (Board of 50: you pick from the board instead.)
  if rm.board is null and rm.solo_skips >= 1 and cardinality(d) = 1 then
    update auc.rooms set bid = 1, lead = d[1] where id = rid;
    perform auc.sell(rid);
  end if;
end $$;

create or replace function auc.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm auc.rooms;
begin
  select * into rm from auc.rooms where id = rid;
  return jsonb_build_object(
    'now', auc.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'era', rm.era, 'five', rm.five, 'fifty', rm.fifty, 'board', to_jsonb(rm.board),
      'up', case when rm.phase = 'auction' then rm.pool[rm.pos + 1] end, 'pick', rm.pos,
      'nseats', rm.nseats, 'bid', rm.bid, 'lead', rm.lead, 'skips', to_jsonb(rm.skips), 'sellnow', to_jsonb(rm.sellnow), 'solo_skips', rm.solo_skips, 'ends_at', auc.ms(rm.ends_at), 'sold', rm.sold, 'sold_at', auc.ms(rm.sold_at), 'res', rm.res, 'closes_at', auc.ms(rm.closes_at)),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'seat', p.seat, 'money', p.money,
        'ros', p.ros, 'open', auc.open_slots(p), 'max', auc.max_bid(p), 'connected', auc.connected(p.last_seen)) order by p.seat nulls last, p.joined_at), '[]'::jsonb)
      from auc.players p where p.room_id = rid and (not p.has_left or (p.seat is not null and rm.phase <> 'lobby'))));
end $$;

create or replace function public.auc_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; n int;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.phase = 'auction' then return auc.state(a.rid, a.pid); end if;
  if rm.phase = 'done' then
    -- Rematch: anyone can start it. If the host is gone, whoever tapped it takes over.
    if not exists (select 1 from auc.players where id = rm.host_id and not has_left and auc.connected(last_seen)) then
      update auc.rooms set host_id = a.pid where id = a.rid returning * into rm;
    end if;
  elsif rm.host_id is distinct from a.pid then raise exception 'Only the host can start the draft.';
  end if;
  select least(count(*), 4) into n from auc.players where room_id = a.rid and not has_left and auc.connected(last_seen);
  if n < 2 then raise exception 'You need 2 players to start.'; end if;
  update auc.players set seat = null where room_id = a.rid;
  update auc.players p set seat = q.s, money = 10 * n, ros = '[]'
    from (select id, (row_number() over (order by (id = rm.host_id) desc, joined_at, id) - 1)::int s from auc.players
           where room_id = a.rid and not has_left and auc.connected(last_seen) order by (id = rm.host_id) desc, joined_at, id limit n) q
   where p.id = q.id;
  update auc.rooms set board = case when rm.fifty then auc.make_board(rm.era, rm.five, n) end where id = a.rid returning * into rm;
  update auc.rooms set phase = 'auction', nseats = n, pool = coalesce(rm.board, array(select id from auc.legends where auc.in_era(season, rm.era) order by random())), pos = 0, bid = 0, lead = -1,
    skips = '{}', sellnow = '{}', solo_skips = 0, closes_at = null, ends_at = null, sold = null, sold_at = null, res = null where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_set_fifty(p_code text, p_token uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick the mode.'; end if;
  if rm.phase = 'auction' then raise exception 'Not during a draft.'; end if;
  update auc.rooms set fifty = coalesce(p_on, false) where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_pick(p_code text, p_token uuid, p_legend int) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players;
begin
  a := auc.auth(p_code, p_token);
  perform auc.tick(a.rid);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null or rm.board is null then raise exception 'There is no board to pick from.'; end if;
  if rm.sold is not null then raise exception 'One moment…'; end if;
  if auc.drafting(a.rid) <> array[me.seat] then raise exception 'You can pick from the board once everyone else is full.'; end if;
  if not (p_legend = any (rm.board)) then raise exception 'He isn''t on the board.'; end if;
  if exists (select 1 from auc.players pl, jsonb_array_elements(pl.ros) r where pl.room_id = a.rid and (r ->> 'id')::int = p_legend) then
    raise exception 'He''s already taken.';
  end if;
  if rm.five and auc.has_pos(me, (select pos from auc.legends where id = p_legend)) then
    raise exception 'You already have a %.', (select pos from auc.legends where id = p_legend);
  end if;
  rm.pool[rm.pos + 1] := p_legend;
  update auc.rooms set pool = rm.pool, bid = 1, lead = me.seat, skips = '{}', sellnow = '{}' where id = a.rid;
  perform auc.sell(a.rid);
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_bid(p_code text, p_token uuid, p_amount int) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players; amt int; el int[]; others int[]; lastone boolean; lp text;
begin
  a := auc.auth(p_code, p_token);
  perform auc.tick(a.rid);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null then raise exception 'There is no draft running.'; end if;
  if rm.sold is not null then raise exception 'Too late, he''s gone.'; end if;
  if rm.lead = me.seat then raise exception 'You already have the high bid.'; end if;
  if rm.board is not null and auc.drafting(a.rid) = array[me.seat] then raise exception 'Everyone else is full: pick from the board.'; end if;
  el := auc.eligible(a.rid, rm.pool[rm.pos + 1]);
  if not (me.seat = any (el)) and auc.open_slots(me) > 0 then
    select pos into lp from auc.legends where id = rm.pool[rm.pos + 1];
    raise exception 'You already have a %.', lp;
  end if;
  if not auc.can_top(me, rm.bid) then raise exception 'You can''t go any higher.'; end if;
  if p_amount is null or p_amount <= rm.bid then raise exception 'Someone just bid $%. Try again.', rm.bid; end if;
  others := array(select x from unnest(el) x where x <> me.seat);
  -- Everyone else who could take him skipped (or, in Starting Five, nobody else needs his position): he's yours for $1.
  lastone := rm.bid = 0 and ((cardinality(others) > 0 and others <@ rm.skips)
             or (rm.five and cardinality(others) = 0 and cardinality(auc.drafting(a.rid)) > 1));
  amt := case when lastone then 1 else least(p_amount, auc.max_bid(me)) end;
  update auc.rooms set bid = amt, lead = me.seat, ends_at = now() + interval '6 seconds', skips = '{}', sellnow = '{}' where id = a.rid;
  if lastone or not exists (select 1 from auc.players p where p.room_id = a.rid and p.seat = any (others) and auc.can_top(p, amt)) then
    perform auc.sell(a.rid);                                                     -- nobody can beat it: sold straight away
  end if;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_skip(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players; d int[]; lp text;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null then raise exception 'There is no draft running.'; end if;
  if rm.bid > 0 or rm.sold is not null then raise exception 'Someone has already bid on him.'; end if;
  if auc.open_slots(me) <= 0 then raise exception 'Your team is already full.'; end if;
  if rm.board is not null and auc.drafting(a.rid) = array[me.seat] then raise exception 'Everyone else is full: pick from the board.'; end if;
  d := auc.eligible(a.rid, rm.pool[rm.pos + 1]);
  if not (me.seat = any (d)) then
    select pos into lp from auc.legends where id = rm.pool[rm.pos + 1];
    raise exception 'You already have a %.', lp;
  end if;
  if cardinality(auc.drafting(a.rid)) = 1 then
    -- Drafting alone: one skip for the rest of the draft.
    if rm.solo_skips >= 1 then raise exception 'You''ve used your one skip.'; end if;
    update auc.rooms set solo_skips = solo_skips + 1, sold = jsonb_build_object('who', -1, 'id', rm.pool[rm.pos + 1], 'price', 0), sold_at = now() where id = a.rid;
  else
    if not (me.seat = any (rm.skips)) then
      update auc.rooms set skips = skips || me.seat where id = a.rid returning * into rm;
    end if;
    if d <@ rm.skips then
      update auc.rooms set sold = jsonb_build_object('who', -1, 'id', rm.pool[rm.pos + 1], 'price', 0), sold_at = now() where id = a.rid;
    end if;
  end if;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema auc from anon, authenticated;
    grant select on public.auc_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
              where n.nspname = 'public' and p.proname like 'auc\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
