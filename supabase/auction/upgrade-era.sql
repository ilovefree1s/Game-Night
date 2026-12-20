-- 82-0 Auction: adds the All-Time / New School mode and 45 more legends from 2000-01 on. Safe to re-run.

alter table auc.rooms add column if not exists era text not null default 'all';

create or replace function auc.in_era(p_season text, p_era text) returns boolean language sql immutable as $$
  select p_era <> 'new' or p_season >= '2000'
$$;

create or replace function auc.advance(rid uuid) returns void language plpgsql as $$
declare rm auc.rooms; taken int[];
begin
  update auc.rooms set sold = null, sold_at = null, pos = pos + 1, bid = 0, lead = -1, ends_at = null where id = rid returning * into rm;
  if auc.open_slots(auc.seat(rid, 0)) <= 0 and auc.open_slots(auc.seat(rid, 1)) <= 0 then
    perform auc.simulate(rid); return;
  end if;
  if rm.pos >= cardinality(rm.pool) then      -- everyone was skipped: bring back the ones nobody owns
    select array_agg((r ->> 'id')::int) into taken from auc.players pl, jsonb_array_elements(pl.ros) r where pl.room_id = rid;
    update auc.rooms set pool = pool || array(select id from auc.legends where not (id = any (coalesce(taken, '{}'))) and auc.in_era(season, rm.era) order by random()) where id = rid;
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
      'bid', rm.bid, 'lead', rm.lead, 'ends_at', auc.ms(rm.ends_at), 'sold', rm.sold, 'sold_at', auc.ms(rm.sold_at), 'res', rm.res),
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
  update auc.rooms set phase = 'auction', pool = array(select id from auc.legends where auc.in_era(season, rm.era) order by random()), pos = 0, bid = 0, lead = -1,
    ends_at = null, sold = null, sold_at = null, res = null where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

create or replace function public.auc_set_era(p_code text, p_token uuid, p_era text) returns jsonb
language plpgsql security definer set search_path = auc, public, pg_temp as $$
declare a record; rm auc.rooms;
begin
  a := auc.auth(p_code, p_token);
  select * into rm from auc.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can pick the mode.'; end if;
  if rm.phase = 'auction' then raise exception 'Not during a draft.'; end if;
  if p_era not in ('all', 'new') then raise exception 'Unknown mode.'; end if;
  update auc.rooms set era = p_era where id = a.rid;
  perform auc.bump(a.rid);
  return auc.state(a.rid, a.pid);
end $$;

-- ---------------------------------------------------------------- permissions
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

insert into auc.legends (id, name, season, pts, reb, ast, stl, blk) values
  (100, 'Gilbert Arenas', '2006-07', 28.4, 4.6, 6.0, 1.9, 0.2),
  (101, 'Steve Francis', '2000-01', 19.9, 6.9, 6.5, 1.8, 0.4),
  (102, 'Baron Davis', '2003-04', 22.9, 4.3, 7.5, 2.4, 0.4),
  (103, 'Chauncey Billups', '2005-06', 18.5, 3.1, 8.6, 0.9, 0.1),
  (104, 'Rasheed Wallace', '2001-02', 19.3, 8.2, 1.9, 1.3, 1.3),
  (105, 'Jermaine O''Neal', '2003-04', 20.1, 10.0, 2.1, 0.8, 2.6),
  (106, 'Elton Brand', '2005-06', 24.7, 10.0, 2.6, 1.0, 2.5),
  (107, 'Shawn Marion', '2005-06', 21.8, 11.8, 1.8, 2.0, 1.7),
  (108, 'Joe Johnson', '2006-07', 25.0, 4.2, 4.4, 1.1, 0.2),
  (109, 'Deron Williams', '2008-09', 19.4, 2.9, 10.7, 1.1, 0.3),
  (110, 'Brandon Roy', '2008-09', 22.6, 4.7, 5.1, 1.1, 0.3),
  (111, 'Andrei Kirilenko', '2003-04', 16.5, 8.1, 3.1, 1.9, 2.8),
  (112, 'Peja Stojakovic', '2003-04', 24.2, 6.3, 2.1, 1.3, 0.2),
  (113, 'Michael Redd', '2006-07', 26.7, 3.7, 2.3, 1.2, 0.2),
  (114, 'Kyle Lowry', '2015-16', 21.2, 4.7, 6.4, 2.1, 0.4),
  (115, 'DeMar DeRozan', '2016-17', 27.3, 5.2, 3.9, 1.1, 0.2),
  (116, 'Kemba Walker', '2018-19', 25.6, 4.4, 5.9, 1.2, 0.4),
  (117, 'John Wall', '2016-17', 23.1, 4.2, 10.7, 2.0, 0.6),
  (118, 'Bradley Beal', '2019-20', 30.5, 4.2, 6.1, 1.2, 0.4),
  (119, 'Karl-Anthony Towns', '2017-18', 21.3, 12.3, 2.4, 0.8, 1.4),
  (120, 'Zion Williamson', '2020-21', 27.0, 7.2, 3.7, 0.9, 0.6),
  (121, 'Jaylen Brown', '2023-24', 23.0, 5.5, 3.6, 1.2, 0.5),
  (122, 'Bam Adebayo', '2022-23', 20.4, 9.2, 3.2, 1.2, 0.8),
  (123, 'Domantas Sabonis', '2023-24', 19.4, 13.7, 8.2, 0.9, 0.6),
  (124, 'Tyrese Haliburton', '2023-24', 20.1, 3.9, 10.9, 1.2, 0.7),
  (125, 'De''Aaron Fox', '2022-23', 25.0, 4.2, 6.1, 1.1, 0.3),
  (126, 'Pascal Siakam', '2019-20', 22.9, 7.3, 3.5, 1.0, 0.9),
  (127, 'LaMarcus Aldridge', '2014-15', 23.4, 10.2, 1.7, 0.7, 1.0),
  (128, 'DeMarcus Cousins', '2016-17', 27.0, 11.0, 4.6, 1.4, 1.3),
  (129, 'Marc Gasol', '2014-15', 17.4, 7.8, 3.8, 0.9, 1.6),
  (130, 'Tyson Chandler', '2011-12', 11.3, 9.9, 0.9, 0.9, 1.4),
  (131, 'Andre Drummond', '2015-16', 16.2, 14.8, 0.8, 1.5, 1.4),
  (132, 'Paolo Banchero', '2024-25', 25.9, 7.5, 4.8, 0.8, 0.6),
  (133, 'Cade Cunningham', '2024-25', 26.1, 6.1, 9.1, 1.0, 0.8),
  (134, 'Jamal Murray', '2023-24', 21.2, 4.1, 6.5, 1.0, 0.7),
  (135, 'Jrue Holiday', '2020-21', 17.7, 4.5, 6.1, 1.6, 0.6),
  (136, 'Isaiah Thomas', '2016-17', 28.9, 2.7, 5.9, 0.9, 0.2),
  (137, 'Richard Hamilton', '2005-06', 20.1, 3.2, 3.4, 0.7, 0.2),
  (138, 'Stephon Marbury', '2000-01', 23.9, 3.1, 7.6, 1.2, 0.1),
  (139, 'Antoine Walker', '2001-02', 22.1, 8.8, 5.0, 1.5, 0.5),
  (140, 'Lauri Markkanen', '2022-23', 25.6, 8.6, 1.9, 0.6, 0.6),
  (141, 'Alperen Sengun', '2023-24', 21.1, 9.3, 5.0, 1.2, 0.7),
  (142, 'Andre Iguodala', '2007-08', 19.9, 5.4, 4.8, 2.1, 0.6),
  (143, 'Zach LaVine', '2018-19', 23.7, 4.7, 4.5, 1.0, 0.4),
  (144, 'Al Horford', '2010-11', 15.3, 9.3, 3.5, 0.8, 1.0)
on conflict (id) do update set name = excluded.name, season = excluded.season, pts = excluded.pts, reb = excluded.reb,
  ast = excluded.ast, stl = excluded.stl, blk = excluded.blk;
