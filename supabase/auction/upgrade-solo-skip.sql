-- 82-0 Auction upgrade: drafting alone (the other team is full) you get one skip, then each legend is yours for $1.

alter table auc.rooms add column if not exists solo_skips int not null default 0;

create or replace function auc.advance(rid uuid) returns void language plpgsql as $$
declare rm auc.rooms; taken int[]; o0 int; o1 int; s int;
begin
  update auc.rooms set sold = null, sold_at = null, pos = pos + 1, bid = 0, lead = -1, ends_at = null, skips = '{}' where id = rid returning * into rm;
  o0 := auc.open_slots(auc.seat(rid, 0)); o1 := auc.open_slots(auc.seat(rid, 1));
  if o0 <= 0 and o1 <= 0 then
    perform auc.simulate(rid); return;
  end if;
  if rm.pos >= cardinality(rm.pool) then
    select array_agg((r ->> 'id')::int) into taken from auc.players pl, jsonb_array_elements(pl.ros) r where pl.room_id = rid;
    update auc.rooms set pool = pool || array(select id from auc.legends where not (id = any (coalesce(taken, '{}'))) and auc.in_era(season, rm.era) order by random()) where id = rid;
  end if;
  -- Drafting alone and your one skip is used: he's yours for $1.
  if rm.solo_skips >= 1 and (o0 <= 0 or o1 <= 0) then
    s := case when o0 <= 0 then 1 else 0 end;
    update auc.rooms set bid = 1, lead = s where id = rid;
    perform auc.sell(rid);
  end if;
end $$;

create or replace function auc.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm auc.rooms;
begin
  select * into rm from auc.rooms where id = rid;
  return jsonb_build_object(
    'now', auc.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'era', rm.era,
      'up', case when rm.phase = 'auction' then rm.pool[rm.pos + 1] end, 'pick', rm.pos,
      'bid', rm.bid, 'lead', rm.lead, 'skips', to_jsonb(rm.skips), 'solo_skips', rm.solo_skips, 'ends_at', auc.ms(rm.ends_at), 'sold', rm.sold, 'sold_at', auc.ms(rm.sold_at), 'res', rm.res),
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
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the draft.'; end if;
  if rm.phase = 'auction' then return auc.state(a.rid, a.pid); end if;
  select count(*) into n from auc.players where room_id = a.rid and not has_left and auc.connected(last_seen);
  if n < 2 then raise exception 'You need 2 players to start.'; end if;
  update auc.players set seat = null where room_id = a.rid;
  update auc.players p set seat = q.s, money = 20, ros = '[]'
    from (select id, (row_number() over (order by (id = rm.host_id) desc, joined_at, id) - 1)::int s from auc.players
           where room_id = a.rid and not has_left and auc.connected(last_seen) order by (id = rm.host_id) desc, joined_at, id limit 2) q
   where p.id = q.id;
  update auc.rooms set phase = 'auction', pool = array(select id from auc.legends where auc.in_era(season, rm.era) order by random()), pos = 0, bid = 0, lead = -1, skips = '{}', solo_skips = 0,
    ends_at = null, sold = null, sold_at = null, res = null where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_skip(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players; other auc.players;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null then raise exception 'There is no draft running.'; end if;
  if rm.bid > 0 or rm.sold is not null then raise exception 'Someone has already bid on him.'; end if;
  if auc.open_slots(me) <= 0 then raise exception 'Your team is already full.'; end if;
  other := auc.seat(a.rid, 1 - me.seat);
  if other.id is not null and auc.open_slots(other) <= 0 then
    -- Drafting alone: one skip for the rest of the draft.
    if rm.solo_skips >= 1 then raise exception 'You''ve used your one skip.'; end if;
    update auc.rooms set solo_skips = solo_skips + 1, sold = jsonb_build_object('who', -1, 'id', rm.pool[rm.pos + 1], 'price', 0), sold_at = now() where id = a.rid;
  else
    if not (me.seat = any (rm.skips)) then
      update auc.rooms set skips = skips || me.seat where id = a.rid returning * into rm;
    end if;
    if (1 - me.seat) = any (rm.skips) or other.id is null then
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
