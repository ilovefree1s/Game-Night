-- 82-0 Auction upgrade: best record is champ (no playoff games); anyone can tap Rematch after a game;
-- if the host leaves (or their phone goes quiet for 10 seconds) the finished game closes.

alter table auc.rooms add column if not exists closes_at timestamptz;

create or replace function auc.simulate(rid uuid) returns void language plpgsql as $$
declare n int; sc numeric[]; rec int[]; seeds int[]; p numeric; t numeric; s int; g int;
begin
  select nseats into n from auc.rooms where id = rid;
  sc := array_fill(0::numeric, array[n]); rec := array_fill(0, array[n]);
  for s in 0..n - 1 loop
    select coalesce(sum(auc.val(l)), 0) into t
      from auc.players pl, jsonb_array_elements(pl.ros) r, auc.legends l
     where pl.room_id = rid and pl.seat = s and l.id = (r ->> 'id')::int;
    sc[s + 1] := t;
    p := 1 / (1 + exp(-(t - 215) / 18));
    for g in 1..82 loop if random() < p then rec[s + 1] := rec[s + 1] + 1; end if; end loop;
  end loop;
  select array_agg(k order by rec[k + 1] desc, sc[k + 1] desc, random()) into seeds from generate_series(0, n - 1) k;
  update auc.rooms set phase = 'done', res = jsonb_build_object(
    'sc', to_jsonb(array(select round(v, 1) from unnest(sc) with ordinality u(v, o) order by o)), 'rec', to_jsonb(rec),
    'seeds', to_jsonb(seeds), 'champ', seeds[1]) where id = rid;
end $$;

drop function if exists auc.series(int, int, numeric[]);

create or replace function auc.tick(rid uuid) returns void language plpgsql as $$
declare rm auc.rooms; changed boolean := false;
begin
  select * into rm from auc.rooms where id = rid for update;
  if not found then return; end if;
  -- After a game, the host leaving (or their phone going quiet for 10 seconds) closes it.
  if rm.phase = 'done' and (now() >= rm.closes_at
      or (rm.closes_at is null and not exists (select 1 from auc.players where id = rm.host_id and not has_left and last_seen > now() - interval '10 seconds'))) then
    update auc.rooms set phase = 'closed', closes_at = null where id = rid;
    perform auc.bump(rid);
    return;
  end if;
  if rm.closes_at is null and not exists (select 1 from auc.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform auc.pick_host(rid);
    if (select host_id from auc.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'auction' then
    if rm.sold is null and rm.lead >= 0 and rm.ends_at is not null and now() >= rm.ends_at then
      perform auc.sell(rid); changed := true;
    elsif rm.sold is not null and now() >= rm.sold_at + interval '1.6 seconds' then
      perform auc.advance(rid); changed := true;
    end if;
  end if;
  if changed then perform auc.bump(rid); end if;
end $$;

create or replace function auc.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from auc.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  if exists (select 1 from auc.rooms where id = rid and phase = 'closed') then raise exception 'The host left, so that game closed.' using errcode = 'P0002'; end if;
  select id into pid from auc.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- Check in at most every 3 seconds, and always lock the room before the player.
  -- (Locking them the other way round made phones deadlock with the scoring.)
  if exists (select 1 from auc.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from auc.rooms where id = rid for update skip locked;
  if found then update auc.players set last_seen = now() where players.id = pid; end if;
end $$;

create or replace function auc.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm auc.rooms;
begin
  select * into rm from auc.rooms where id = rid;
  return jsonb_build_object(
    'now', auc.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'era', rm.era,
      'up', case when rm.phase = 'auction' then rm.pool[rm.pos + 1] end, 'pick', rm.pos,
      'nseats', rm.nseats, 'bid', rm.bid, 'lead', rm.lead, 'skips', to_jsonb(rm.skips), 'sellnow', to_jsonb(rm.sellnow), 'solo_skips', rm.solo_skips, 'ends_at', auc.ms(rm.ends_at), 'sold', rm.sold, 'sold_at', auc.ms(rm.sold_at), 'res', rm.res, 'closes_at', auc.ms(rm.closes_at)),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'seat', p.seat, 'money', p.money,
        'ros', p.ros, 'open', auc.open_slots(p), 'max', auc.max_bid(p), 'connected', auc.connected(p.last_seen)) order by p.seat nulls last, p.joined_at), '[]'::jsonb)
      from auc.players p where p.room_id = rid and (not p.has_left or (p.seat is not null and rm.phase <> 'lobby'))));
end $$;

create or replace function public.auc_current_lobby() returns jsonb
language sql stable security definer set search_path = auc, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from auc.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from auc.players where room_id = r.id and not has_left))
  from auc.rooms r
  where exists (select 1 from auc.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
    and r.phase <> 'closed'
    and not (r.phase = 'done' and (r.closes_at is not null
             or not exists (select 1 from auc.players h where h.id = r.host_id and not h.has_left and h.last_seen > now() - interval '10 seconds')))
  order by r.created_at desc limit 1
$$;

create or replace function public.auc_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare rm auc.rooms; pid uuid; n int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from auc.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found or rm.phase = 'closed' then raise exception 'That lobby has closed.'; end if;
  select id into pid from auc.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update auc.players set has_left = false, last_seen = now() where id = pid;
    if pid = rm.host_id then update auc.rooms set closes_at = null where id = rm.id; end if;   -- the host came back in time
  else
    select count(*) into n from auc.players where room_id = rm.id and not has_left;
    if n >= 4 then raise exception 'That draft is full (4 players).'; end if;
    if rm.phase = 'auction' then raise exception 'A draft is already under way. Join the next one.'; end if;
    insert into auc.players (room_id, token, nickname) values (rm.id, p_token, auc.clean_nick(rm.id, p_nickname)) returning id into pid;
  end if;
  perform auc.bump(rm.id);
  return auc.state(rm.id, pid);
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
  update auc.rooms set phase = 'auction', nseats = n, pool = array(select id from auc.legends where auc.in_era(season, rm.era) order by random()), pos = 0, bid = 0, lead = -1,
    skips = '{}', sellnow = '{}', solo_skips = 0, closes_at = null, ends_at = null, sold = null, sold_at = null, res = null where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; seated boolean;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  select seat is not null into seated from auc.players where id = a.pid;
  update auc.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.phase = 'done' and rm.host_id = a.pid then
    update auc.rooms set closes_at = now() + interval '10 seconds' where id = a.rid;   -- closes unless someone taps Rematch
  elsif rm.host_id = a.pid then perform auc.pick_host(a.rid);
  end if;
  if rm.phase = 'auction' and seated then              -- a team walked out: back to the lobby
    update auc.players set seat = null where room_id = a.rid;
    update auc.rooms set phase = 'lobby', sold = null, ends_at = null where id = a.rid;
  end if;
  perform auc.bump(a.rid);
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
