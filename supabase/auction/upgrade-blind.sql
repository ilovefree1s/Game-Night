-- 82-0 Auction: Super Blind mode (each legend shows one clue; everything else is classified). Safe to run more than once.
alter table auc.rooms add column if not exists blind boolean not null default false;
alter table auc.rooms add column if not exists clues int[];
create or replace function auc.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm auc.rooms;
begin
  select * into rm from auc.rooms where id = rid;
  return jsonb_build_object(
    'now', auc.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'era', rm.era, 'five', rm.five, 'blind', rm.blind, 'clues', to_jsonb(rm.clues), 'fifty', rm.fifty, 'board', to_jsonb(rm.board),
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
  -- Super Blind: one random clue per legend for this game, the same on every phone.
  update auc.rooms set clues = case when rm.blind then array(select floor(random() * 6)::int from generate_series(0, (select max(id) from auc.legends))) end where id = a.rid;
  update auc.rooms set phase = 'auction', nseats = n, pool = coalesce(rm.board, array(select id from auc.legends where auc.in_era(season, rm.era) order by random())), pos = 0, bid = 0, lead = -1,
    skips = '{}', sellnow = '{}', solo_skips = 0, closes_at = null, ends_at = null, sold = null, sold_at = null, res = null where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_set_blind(p_code text, p_token uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick the mode.'; end if;
  if rm.phase = 'auction' then raise exception 'Not during a draft.'; end if;
  update auc.rooms set blind = coalesce(p_on, false) where id = a.rid;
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
notify pgrst, 'reload schema';
