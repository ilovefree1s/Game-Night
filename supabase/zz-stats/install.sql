-- Game Night: the Trophy Room. Run this after the games. Safe to re-run: it never erases anyone's record.
-- When any game reaches its end, the database itself writes down who played and who won. Phones can only read.
-- (Re-installing a game rebuilds its tables, so run this again afterwards.)
--   Fake It and Wrong Question have no last round, so every round counts as a game.
--   Teams and sides: everyone on the winning side gets the win. One Mind: everyone wins or nobody does.
--   A game only counts with two or more real people in it. Bots are never written down.

create schema if not exists gnstat;
revoke all on schema gnstat from public;

create table if not exists gnstat.games (
  id      bigserial primary key,
  game    text not null,
  room_id uuid not null,
  at      timestamptz not null default now()
);
create table if not exists gnstat.seats (
  game_id  bigint not null references gnstat.games(id) on delete cascade,
  name_key text not null,                     -- the name in lower case
  name     text not null,
  won      boolean not null,
  primary key (game_id, name_key)
);
create index if not exists gnstat_seats_name on gnstat.seats (name_key);
create table if not exists gnstat.log (at timestamptz not null default now(), game text, note text);

create or replace function gnstat.record(g text, rid uuid) returns void language plpgsql as $$
declare
  rm jsonb; ids uuid[] := '{}'; win uuid[] := '{}'; gid bigint; top numeric;
begin
  execute format('select to_jsonb(r) from %I.rooms r where id = $1', g) into rm using rid;

  -- who was in it (someone who left halfway still played)
  if g in ('ou', 'insync') then execute format('select array_agg(id) from %I.players where room_id = $1 and not has_left', g) into ids using rid;
  elsif g in ('auc', 'fb') then execute format('select array_agg(id) from %I.players where room_id = $1 and seat is not null', g) into ids using rid;
  elsif g in ('walls', 'dpath', 'szero') then execute format('select array_agg(id) from %I.players where room_id = $1 and playing', g) into ids using rid;
  elsif g = 'link' and rm ->> 'mode' in ('duel', 'bridge') then select array_agg(id) into ids from link.players where room_id = rid and in_game and duelist;
  else execute format('select array_agg(id) from %I.players where room_id = $1 and in_game', g) into ids using rid;
  end if;

  -- who won
  if g in ('walls', 'snap') then win := array[(rm ->> 'winner_id')::uuid];
  elsif g in ('bomb', 'dpath') then win := array(select jsonb_array_elements_text(rm -> 'winner_ids')::uuid);
  elsif g = 'insync' then if rm ->> 'phase' = 'won' then win := ids; end if;
  elsif g = 'wolf' then select array_agg(id) into win from wolf.players where id = any (ids) and (role = 'wolf') = (rm ->> 'winner' = 'wolves');
  elsif g = 'fakeit' then select array_agg(id) into win from fakeit.players where id = any (ids) and is_imposter <> (rm -> 'result' ->> 'crew_wins')::boolean;
  elsif g = 'wrongq' then select array_agg(id) into win from wrongq.players where id = any (ids) and (id = (rm ->> 'odd_id')::uuid) <> (rm -> 'result' ->> 'caught')::boolean;
  elsif g in ('auc', 'fb') then execute format('select array_agg(id) from %I.players where id = any ($1) and seat = $2', g) into win using ids, (rm -> 'res' ->> 'champ')::int;
  elsif g = 'szero' then
    if rm ->> 'outcome' = 'commando' then
      select array_agg(p.id) into win from szero.players p, szero.players w where p.id = any (ids) and w.id = (rm ->> 'winner_id')::uuid
         and (p.id = w.id or rm ->> 'mode' = 'coop' or (rm ->> 'mode' = 'teams' and p.slot % 2 = w.slot % 2));
    end if;
  elsif g = 'link' and rm ->> 'mode' in ('team', 'bridge_team') then
    with t as (select (x ->> 't')::int t, rank() over (order by (x ->> 'wins')::int desc, (x ->> 'total')::int desc) r, (x ->> 'wins')::int + (x ->> 'total')::int n
                 from jsonb_array_elements(link.state(rid, null) -> 'teams') x)
    select array_agg(p.id) into win from link.players p join t on t.t = p.team where p.id = any (ids) and t.r = 1 and t.n > 0;
  elsif g = 'link' and rm ->> 'mode' = 'potato' then select array_agg(id) into win from link.players where id = any (ids) and lives > 0 and not has_left;
  else                                                -- the highest score, and ties share it
    execute format('select max(score) from %I.players where id = any ($1)', g) into top using ids;
    if top > 0 then execute format('select array_agg(id) from %I.players where id = any ($1) and score = $2', g) into win using ids, top; end if;
  end if;

  create temp table if not exists gnstat_now (name_key text, name text, won boolean) on commit drop;
  delete from gnstat_now where true;
  execute format('insert into gnstat_now select lower(btrim(p.nickname)), min(btrim(p.nickname)), bool_or(p.id = any ($2)) from %I.players p
                   where p.id = any ($1) and not coalesce((to_jsonb(p) ->> ''is_bot'')::boolean, false) group by 1', g)
    using ids, coalesce(array_remove(win, null), '{}');
  if (select count(*) from gnstat_now) < 2 then return; end if;
  insert into gnstat.games (game, room_id) values (g, rid) returning id into gid;
  insert into gnstat.seats (game_id, name_key, name, won) select gid, name_key, name, won from gnstat_now;
end $$;

-- Runs once everything about the ending has been saved. If anything goes wrong it's noted, and the game never notices.
create or replace function gnstat.ended() returns trigger language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $$
begin
  begin
    perform gnstat.record(tg_table_schema, new.id);
  exception when others then
    insert into gnstat.log (game, note) values (tg_table_schema, sqlerrm);
  end;
  return null;
end $$;

do $go$
declare r record;
begin
  for r in select * from (values ('ou','final'), ('insync','won,lost'), ('walls','done'), ('wolf','over'), ('fakeit','result'), ('bomb','over'), ('wrongq','result'), ('dpath','over'), ('szero','over'),
      ('auc','done'), ('fb','done'), ('crew','done'), ('link','done'), ('snap','over'), ('dial','over'), ('said','over'), ('tale','over'), ('draw','over'), ('race','over'), ('screw','over'), ('scram','over'), ('ball','over'), ('stick','over'), ('dead','over'), ('euch','over'), ('cube','over')) v(s, ends) loop
    continue when to_regclass(r.s || '.rooms') is null;
    execute format('drop trigger if exists gn_ended on %I.rooms', r.s);
    execute format('create constraint trigger gn_ended after update of phase on %I.rooms deferrable initially deferred for each row
      when (old.phase is distinct from new.phase and new.phase = any (%L::text[])) execute function gnstat.ended()', r.s, string_to_array(r.ends, ','));
  end loop;
end $go$;

-- Everything the Trophy Room shows for one person, and the list of everyone.
create or replace function public.gnstat_room(p_name text) returns jsonb
language sql stable security definer set search_path = gnstat, public, pg_temp as $$
  with k as (select lower(btrim(coalesce(p_name, ''))) as k),
  mine as (select s.game_id, s.won, g.game from gnstat.seats s join gnstat.games g on g.id = s.game_id, k where s.name_key = k.k)
  select jsonb_build_object(
    'played', (select count(*) from mine),
    'won', (select count(*) from mine where won),
    'favorite', (select jsonb_build_object('game', game, 'n', n) from (select game, count(*) n, max(game_id) l from mine group by game order by 2 desc, 3 desc limit 1) f),
    'nemesis', (select jsonb_build_object('name', name, 'n', n) from (
        select (array_agg(s.name order by s.game_id desc))[1] name, count(*) n, max(s.game_id) l from mine m join gnstat.seats s on s.game_id = m.game_id and s.won, k
         where not m.won and s.name_key <> k.k group by s.name_key order by 2 desc, 3 desc limit 1) b),
    'victim', (select jsonb_build_object('name', name, 'n', n) from (
        select (array_agg(s.name order by s.game_id desc))[1] name, count(*) n, max(s.game_id) l from mine m join gnstat.seats s on s.game_id = m.game_id and not s.won, k
         where m.won and s.name_key <> k.k group by s.name_key order by 2 desc, 3 desc limit 1) b),
    'everyone', (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'played', played, 'won', won) order by played desc, won desc, name), '[]'::jsonb) from (
        select (array_agg(name order by game_id desc))[1] name, count(*) played, count(*) filter (where won) won from gnstat.seats group by name_key order by 2 desc, 3 desc limit 60) e))
$$;

do $$
begin
  revoke all on function public.gnstat_room(text) from public;
  if exists (select 1 from pg_roles where rolname = 'anon') then grant execute on function public.gnstat_room(text) to anon; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then grant execute on function public.gnstat_room(text) to authenticated; end if;
end $$;

notify pgrst, 'reload schema';
