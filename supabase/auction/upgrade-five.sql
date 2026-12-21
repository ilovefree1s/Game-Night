-- 82-0 Auction upgrade: Starting Five variant (one PG, SG, SF, PF and C per team).

alter table auc.rooms add column if not exists five boolean not null default false;

create or replace function auc.has_pos(p auc.players, pos text) returns boolean language sql stable as $$
  select exists (select 1 from jsonb_array_elements(p.ros) r join auc.legends l on l.id = (r ->> 'id')::int where l.pos = has_pos.pos)
$$;

create or replace function auc.eligible(rid uuid, lid int) returns int[] language sql stable as $$
  select coalesce(array_agg(p.seat order by p.seat), '{}') from auc.players p, auc.rooms rm
   where rm.id = rid and p.room_id = rid and p.seat is not null and jsonb_array_length(p.ros) < 5
     and (not rm.five or not auc.has_pos(p, (select pos from auc.legends where id = lid)))
$$;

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
      update auc.rooms set pool = pool || array(select id from auc.legends where not (id = any (coalesce(taken, '{}'))) and auc.in_era(season, rm.era) order by random())
       where id = rid returning * into rm;
    end if;
    -- Starting Five: positions nobody still needs never come up.
    exit when not rm.five or cardinality(auc.eligible(rid, rm.pool[rm.pos + 1])) > 0 or guard > 400;
    update auc.rooms set pos = pos + 1 where id = rid returning * into rm;
    guard := guard + 1;
  end loop;
  -- Drafting alone and your one skip is used: he's yours for $1.
  if rm.solo_skips >= 1 and cardinality(d) = 1 then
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
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'era', rm.era, 'five', rm.five,
      'up', case when rm.phase = 'auction' then rm.pool[rm.pos + 1] end, 'pick', rm.pos,
      'nseats', rm.nseats, 'bid', rm.bid, 'lead', rm.lead, 'skips', to_jsonb(rm.skips), 'sellnow', to_jsonb(rm.sellnow), 'solo_skips', rm.solo_skips, 'ends_at', auc.ms(rm.ends_at), 'sold', rm.sold, 'sold_at', auc.ms(rm.sold_at), 'res', rm.res, 'closes_at', auc.ms(rm.closes_at)),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'seat', p.seat, 'money', p.money,
        'ros', p.ros, 'open', auc.open_slots(p), 'max', auc.max_bid(p), 'connected', auc.connected(p.last_seen)) order by p.seat nulls last, p.joined_at), '[]'::jsonb)
      from auc.players p where p.room_id = rid and (not p.has_left or (p.seat is not null and rm.phase <> 'lobby'))));
end $$;

create or replace function public.auc_set_five(p_code text, p_token uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick the mode.'; end if;
  if rm.phase = 'auction' then raise exception 'Not during a draft.'; end if;
  update auc.rooms set five = coalesce(p_on, false) where id = a.rid;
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

create or replace function public.auc_sell_now(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players; need int[];
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null or rm.lead < 0 or rm.sold is not null then return auc.state(a.rid, a.pid); end if;
  if rm.lead = me.seat then raise exception 'Only the players who''ve been outbid can let him go early.'; end if;
  if not (me.seat = any (rm.sellnow)) then
    update auc.rooms set sellnow = sellnow || me.seat where id = a.rid returning * into rm;
  end if;
  need := array(select p.seat from auc.players p where p.room_id = a.rid and p.seat = any (auc.eligible(a.rid, rm.pool[rm.pos + 1])) and p.seat <> rm.lead and auc.can_top(p, rm.bid));
  if need <@ rm.sellnow then perform auc.sell(a.rid); end if;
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
