-- 82-0 Auction upgrade: 2-4 players ($10 a team per player), seeded playoffs, skip and Sold now for everyone.

alter table auc.rooms add column if not exists nseats int not null default 2;

alter table auc.rooms add column if not exists sellnow int[] not null default '{}';

-- finished drafts saved the old results layout: send those rooms back to the lobby

update auc.players set seat = null where room_id in (select id from auc.rooms where phase = 'done');

update auc.rooms set phase = 'lobby', res = null where phase = 'done';

create or replace function auc.drafting(rid uuid) returns int[] language sql stable as $$
  select coalesce(array_agg(seat order by seat), '{}') from auc.players where room_id = rid and seat is not null and jsonb_array_length(ros) < 5
$$;

create or replace function auc.series(a int, b int, sc numeric[]) returns jsonb language plpgsql as $$
declare pa numeric; w int[] := array[0, 0]; g jsonb := '[]'; x int; hi int;
begin
  pa := 1 / (1 + exp(-(sc[a + 1] - sc[b + 1]) / 25));
  while w[1] < 4 and w[2] < 4 loop
    x := case when random() < pa then 0 else 1 end;
    w[x + 1] := w[x + 1] + 1;
    hi := 98 + floor(random() * 28)::int;
    g := g || jsonb_build_array(jsonb_build_object('win', case when x = 0 then a else b end, 'hi', hi, 'lo', hi - 1 - floor(random() * 16)::int));
  end loop;
  return jsonb_build_object('a', a, 'b', b, 'wa', w[1], 'wb', w[2], 'win', case when w[1] = 4 then a else b end, 'pA', round(pa, 4), 'games', g);
end $$;

create or replace function auc.simulate(rid uuid) returns void language plpgsql as $$
declare
  n int; sc numeric[]; rec int[]; seeds int[]; p numeric; t numeric; s int; g int;
  semis jsonb := '[]'; f jsonb; x jsonb; y jsonb;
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
  if n = 2 then
    f := auc.series(seeds[1], seeds[2], sc);
  elsif n = 3 then
    x := auc.series(seeds[2], seeds[3], sc); semis := jsonb_build_array(x);
    f := auc.series(seeds[1], (x ->> 'win')::int, sc);
  else
    x := auc.series(seeds[1], seeds[4], sc); y := auc.series(seeds[2], seeds[3], sc); semis := jsonb_build_array(x, y);
    f := auc.series((x ->> 'win')::int, (y ->> 'win')::int, sc);
  end if;
  update auc.rooms set phase = 'done', res = jsonb_build_object(
    'sc', to_jsonb(array(select round(v, 1) from unnest(sc) with ordinality u(v, o) order by o)), 'rec', to_jsonb(rec),
    'seeds', to_jsonb(seeds), 'semis', semis, 'finals', f, 'champ', (f ->> 'win')::int) where id = rid;
end $$;

create or replace function auc.advance(rid uuid) returns void language plpgsql as $$
declare rm auc.rooms; taken int[]; d int[];
begin
  update auc.rooms set sold = null, sold_at = null, pos = pos + 1, bid = 0, lead = -1, ends_at = null, skips = '{}', sellnow = '{}' where id = rid returning * into rm;
  d := auc.drafting(rid);
  if cardinality(d) = 0 then
    perform auc.simulate(rid); return;
  end if;
  if rm.pos >= cardinality(rm.pool) then
    select array_agg((r ->> 'id')::int) into taken from auc.players pl, jsonb_array_elements(pl.ros) r where pl.room_id = rid;
    update auc.rooms set pool = pool || array(select id from auc.legends where not (id = any (coalesce(taken, '{}'))) and auc.in_era(season, rm.era) order by random()) where id = rid;
  end if;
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
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id, 'era', rm.era,
      'up', case when rm.phase = 'auction' then rm.pool[rm.pos + 1] end, 'pick', rm.pos,
      'nseats', rm.nseats, 'bid', rm.bid, 'lead', rm.lead, 'skips', to_jsonb(rm.skips), 'sellnow', to_jsonb(rm.sellnow), 'solo_skips', rm.solo_skips, 'ends_at', auc.ms(rm.ends_at), 'sold', rm.sold, 'sold_at', auc.ms(rm.sold_at), 'res', rm.res),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'nickname', p.nickname, 'seat', p.seat, 'money', p.money,
        'ros', p.ros, 'open', auc.open_slots(p), 'max', auc.max_bid(p), 'connected', auc.connected(p.last_seen)) order by p.seat nulls last, p.joined_at), '[]'::jsonb)
      from auc.players p where p.room_id = rid and (not p.has_left or (p.seat is not null and rm.phase <> 'lobby'))));
end $$;

create or replace function public.auc_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare rm auc.rooms; pid uuid; n int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from auc.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from auc.players where room_id = rm.id and token = p_token;
  if pid is not null then
    update auc.players set has_left = false, last_seen = now() where id = pid;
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
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the draft.'; end if;
  if rm.phase = 'auction' then return auc.state(a.rid, a.pid); end if;
  select least(count(*), 4) into n from auc.players where room_id = a.rid and not has_left and auc.connected(last_seen);
  if n < 2 then raise exception 'You need 2 players to start.'; end if;
  update auc.players set seat = null where room_id = a.rid;
  update auc.players p set seat = q.s, money = 10 * n, ros = '[]'
    from (select id, (row_number() over (order by (id = rm.host_id) desc, joined_at, id) - 1)::int s from auc.players
           where room_id = a.rid and not has_left and auc.connected(last_seen) order by (id = rm.host_id) desc, joined_at, id limit n) q
   where p.id = q.id;
  update auc.rooms set phase = 'auction', nseats = n, pool = array(select id from auc.legends where auc.in_era(season, rm.era) order by random()), pos = 0, bid = 0, lead = -1,
    skips = '{}', sellnow = '{}', solo_skips = 0, ends_at = null, sold = null, sold_at = null, res = null where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_bid(p_code text, p_token uuid, p_amount int) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players; amt int; others int[]; lastone boolean;
begin
  a := auc.auth(p_code, p_token);
  perform auc.tick(a.rid);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null then raise exception 'There is no draft running.'; end if;
  if rm.sold is not null then raise exception 'Too late, he''s gone.'; end if;
  if rm.lead = me.seat then raise exception 'You already have the high bid.'; end if;
  if not auc.can_top(me, rm.bid) then raise exception 'You can''t go any higher.'; end if;
  if p_amount is null or p_amount <= rm.bid then raise exception 'Someone just bid $%. Try again.', rm.bid; end if;
  others := array(select x from unnest(auc.drafting(a.rid)) x where x <> me.seat);
  lastone := rm.bid = 0 and cardinality(others) > 0 and others <@ rm.skips;     -- everyone else skipped him
  amt := case when lastone then 1 else least(p_amount, auc.max_bid(me)) end;
  update auc.rooms set bid = amt, lead = me.seat, ends_at = now() + interval '6 seconds', skips = '{}', sellnow = '{}' where id = a.rid;
  if lastone or not exists (select 1 from auc.players p where p.room_id = a.rid and p.seat is not null and p.seat <> me.seat and auc.can_top(p, amt)) then
    perform auc.sell(a.rid);                                                     -- nobody can beat it: sold straight away
  end if;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_skip(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms; me auc.players; d int[];
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  select * into me from auc.players where id = a.pid;
  if rm.phase <> 'auction' or me.seat is null then raise exception 'There is no draft running.'; end if;
  if rm.bid > 0 or rm.sold is not null then raise exception 'Someone has already bid on him.'; end if;
  if auc.open_slots(me) <= 0 then raise exception 'Your team is already full.'; end if;
  d := auc.drafting(a.rid);
  if cardinality(d) = 1 then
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
  need := array(select p.seat from auc.players p where p.room_id = a.rid and p.seat is not null and p.seat <> rm.lead and auc.can_top(p, rm.bid));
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
