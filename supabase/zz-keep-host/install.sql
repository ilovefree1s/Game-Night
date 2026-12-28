-- Game Night: keep the host. Run this LAST, after the games. Safe to re-run, even mid-game.
-- When the host's phone goes quiet for 20 seconds (minimized, locked), a game lends the host job to someone else so
-- nobody gets stuck. This remembers whose job it really is and gives it back the moment they return. Leaving the
-- game for real hands it over for good. (Re-installing a game wipes this for that game: run it again afterwards.)
-- It also carries the deadlock fix for games installed from older SQL.
create schema if not exists gnhost;

-- rooms: remember the real host. It only changes hands when that player has left.
create or replace function gnhost.remember() returns trigger language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare here boolean;
begin
  if new.host_id is null then return new; end if;
  if new.main_host is null then
    new.main_host := new.host_id;
    if tg_op = 'UPDATE' and old.host_id is not null then new.main_host := old.host_id; end if;
  end if;
  if new.main_host is distinct from new.host_id then
    execute format('select exists (select 1 from %I.players where id = $1 and not has_left)', tg_table_schema) into here using new.main_host;
    if not here then new.main_host := new.host_id; end if;
  end if;
  return new;
end $$;

-- players: the real host just checked in, so they get the job back.
create or replace function gnhost.give_back() returns trigger language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  execute format('update %I.rooms set host_id = $1, version = version + 1 where id = $2 and main_host = $1 and host_id is distinct from $1', tg_table_schema)
    using new.id, new.room_id;
  return null;
end $$;

revoke all on schema gnhost from public;

do $keep$
declare s text; d text; old_line text; new_line text; n int := 0;
begin
  foreach s in array array['ou','insync','walls','wolf','fakeit','bomb','wrongq','dpath','inkc','szero','auc','fb','crew','link','snap','dial','said','tale','draw','race','screw','scram','ball','stick','fill','skey','dead','euch','cube'] loop
    continue when to_regclass(s || '.rooms') is null or to_regclass(s || '.players') is null;
    d := null;
    select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace x on x.oid = p.pronamespace
     where x.nspname = s and p.proname = 'auth';
    old_line := format('update %s.players set last_seen = now() where id = pid;', s);
    new_line := format('if exists (select 1 from %1$s.players where id = pid and last_seen > now() - interval ''3 seconds'') then return; end if;
  perform 1 from %1$s.rooms where id = rid for update skip locked;
  if found then update %1$s.players set last_seen = now() where players.id = pid; end if;', s);
    if position(old_line in d) > 0 then execute replace(d, old_line, new_line); end if;

    execute format('alter table %I.rooms add column if not exists main_host uuid', s);
    execute format('update %I.rooms set main_host = host_id where main_host is null', s);
    execute format('drop trigger if exists gn_remember_host on %I.rooms', s);
    execute format('create trigger gn_remember_host before insert or update of host_id on %I.rooms for each row execute function gnhost.remember()', s);
    execute format('drop trigger if exists gn_give_host_back on %I.players', s);
    execute format('create trigger gn_give_host_back after update of last_seen on %I.players for each row
      when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back()', s);
    n := n + 1;
  end loop;
  raise notice 'The host is kept in % games', n;
end $keep$;

notify pgrst, 'reload schema';
