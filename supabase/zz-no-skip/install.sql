-- Game Night: nobody gets skipped for being away. Run this LAST, after the games and zz-keep-host. Safe to re-run.
-- Games used to stop waiting for a phone that had been quiet for 12 to 45 seconds (minimized, locked). Now they wait
-- until that player comes back, leaves for real, or the host taps "Skip". Coming back undoes the skip by itself.
-- (Round timers still run. Re-installing a game brings its old rule back: run this again afterwards.)
create schema if not exists gnaway;
revoke all on schema gnaway from public;

create table if not exists gnaway.log (fn text, note text);
delete from gnaway.log where fn is not null;

-- dealt in at the start of a game: anyone whose phone was here in the last 10 minutes
create or replace function gnaway.around(ts timestamptz) returns boolean language sql stable as $$
  select ts > now() - interval '10 minutes'
$$;

-- their phone checked in: no longer skipped
create or replace function gnaway.back() returns trigger language plpgsql as $$
begin
  new.skipped := false;
  return new;
end $$;

-- swap one rule inside one function
create or replace function gnaway.swap(p_schema text, p_fn text, p_old text, p_new text) returns void language plpgsql as $$
declare d text; o oid;
begin
  if to_regclass(p_schema || '.rooms') is null then return; end if;
  for o in select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where p.proname = p_fn and n.nspname in (p_schema, 'public') loop
    d := pg_get_functiondef(o);
    if position(p_old in d) > 0 and not (position(p_old in p_new) > 0 and position(p_new in d) > 0) then execute replace(d, p_old, p_new);
    elsif position(p_new in d) = 0 then insert into gnaway.log values (p_fn, p_old); end if;
    return;
  end loop;
  insert into gnaway.log values (p_fn, 'not found');
end $$;

do $go$
declare s text; f text; r record;
begin
  foreach s in array array['ou','insync','walls','wolf','fakeit','bomb','wrongq','dpath','inkc','szero','auc','fb','crew','link','snap','dial','said','tale'] loop
    continue when to_regclass(s || '.players') is null;
    execute format('alter table %I.players add column if not exists skipped boolean not null default false', s);
    execute format('drop trigger if exists gn_back on %I.players', s);
    execute format('create trigger gn_back before update of last_seen on %I.players for each row
      when (new.skipped and new.last_seen > old.last_seen) execute function gnaway.back()', s);
  end loop;

  -- starting a game: a phone that's only minimized still gets dealt in
  for r in select * from (values ('ou','ou_start_game'), ('insync','insync_start_game'), ('walls','walls_start_game'), ('wolf','wolf_start_game'),
      ('fakeit','fakeit_start_round'), ('bomb','bomb_start_game'), ('wrongq','wrongq_start_round'), ('dpath','dpath_start_game'), ('inkc','inkc_start_round'),
      ('szero','szero_start_game'), ('auc','auc_start_game'), ('fb','fb_start_game'), ('crew','crew_start_game'), ('link','link_start_game'), ('snap','snap_start_game'),
      ('dial','dial_start_game'), ('said','said_start_game'), ('tale','tale_start_game')) v(s, f) loop
    perform gnaway.swap(r.s, r.f, r.s || '.connected(last_seen)', case when r.f in ('fakeit_start_round', 'wrongq_start_round', 'inkc_start_round')
      then '(not skipped and (rm.phase <> ''lobby'' or gnaway.around(last_seen)))' else '(not skipped and gnaway.around(last_seen))' end);
  end loop;
  perform gnaway.swap('link', 'link_start_game', 'link.connected(p.last_seen)', '(not p.skipped and gnaway.around(p.last_seen))');

  -- waiting for answers, votes and picks
  foreach s in array array['wolf','fakeit','snap','said','tale','dial'] loop
    perform gnaway.swap(s, 'tick', s || '.connected(last_seen)', 'not skipped');
  end loop;
  perform gnaway.swap('crew', 'tick', 'crew.connected(g.last_seen)', 'not g.skipped');
  perform gnaway.swap('link', 'tick', 'link.connected(p.last_seen)', 'not p.skipped');
  perform gnaway.swap('insync', 'tick', 'insync.connected(last_seen)', 'not skipped');
  foreach f in array array['ou_submit_vote','ou_submit_answer'] loop
    perform gnaway.swap('ou', f, 'ou.connected(p.last_seen)', 'not p.skipped');
  end loop;

  perform gnaway.swap('wrongq', 'check_done', 'wrongq.connected(last_seen)', 'not skipped');

  -- the drafts closed 10 seconds after the host minimized the results
  perform gnaway.swap('auc', 'tick', 'last_seen > now() - interval ''10 seconds''', 'last_seen > now() - interval ''10 minutes''');
  perform gnaway.swap('fb', 'tick', 'last_seen > now() - interval ''10 seconds''', 'last_seen > now() - interval ''10 minutes''');

  -- waiting for someone's turn
  perform gnaway.swap('inkc', 'tick', 'tp.last_seen < now() - interval ''45 seconds''', 'tp.skipped');
  perform gnaway.swap('link', 'link_get_state', 'p.last_seen < now() - interval ''45 seconds''', 'p.skipped');
  perform gnaway.swap('szero', 'tick', 'tp.last_seen < now() - interval ''45 seconds''', 'tp.skipped');
  perform gnaway.swap('walls', 'tick', 'tp.last_seen < now() - interval ''30 seconds''', 'tp.skipped');
  perform gnaway.swap('dpath', 'tick', 'tp.last_seen < now() - interval ''25 seconds''', 'tp.skipped');
  perform gnaway.swap('insync', 'tick', 'last_seen < now() - interval ''30 seconds''', 'skipped');
  perform gnaway.swap('dial', 'tick', 'last_seen > now() - interval ''25 seconds''', 'not skipped');
  perform gnaway.swap('dial', 'next_round', 'id = q[pos] and not has_left and dial.connected(last_seen)', 'id = q[pos] and not has_left and not skipped');
  perform gnaway.swap('bomb', 'tick', 'h.last_seen < now() - interval ''8 seconds'' or (seen is null and got < now() - interval ''4 seconds'')', 'h.skipped');
  perform gnaway.swap('fakeit', 'tick', 'id = rm.turn_order[rm.turn_no] and not has_left)', 'id = rm.turn_order[rm.turn_no] and not has_left and not skipped)');
  perform gnaway.swap('fakeit', 'next_turn', 'id = rm.turn_order[rm.turn_no] and not has_left)', 'id = rm.turn_order[rm.turn_no] and not has_left and not skipped)');
  perform gnaway.swap('link', 'alive', 'lives > 0 and not has_left order', 'lives > 0 and not has_left and not skipped order');
  perform gnaway.swap('link', 'tick', 'id = rm.turn_pid and has_left)', 'id = rm.turn_pid and (has_left or skipped))');

  -- Over or Under: someone who's away gets the hot seat last, but isn't passed over
  -- (matched loosely, because code pasted from Windows has different line breaks)
  select pg_get_functiondef(p.oid) into f from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'ou' and p.proname = 'start_round';
  if f !~ 'not skipped and id <> all' then
    f := regexp_replace(f, 'ou\.connected\(last_seen\)\s+and\s+id\s*<>\s*all\s*\(r\.hot_seat_done\)\s+order\s+by\s+random\(\)',
      'not skipped and id <> all (r.hot_seat_done) order by ou.connected(last_seen) desc, random()');
    if f ~ 'not skipped and id <> all' then execute f; else insert into gnaway.log values ('start_round', 'hot seat'); end if;
  end if;

  -- phones get told who has left and who the host skipped
  foreach s in array array['ou','insync','walls','wolf','fakeit','bomb','wrongq','dpath','inkc','szero','auc','fb','crew','link','snap','dial','said','tale'] loop
    perform gnaway.swap(s, 'state', format('''connected'', %s.connected(p.last_seen)', s), format('''gone'', p.has_left, ''skipped'', p.skipped, ''connected'', %s.connected(p.last_seen) ', s));
  end loop;

  -- the next round or level keeps everyone who's away
  perform gnaway.swap('insync', 'deal', 'insync.connected(last_seen)', 'not skipped and (r.level > 1 or gnaway.around(last_seen))');
  perform gnaway.swap('dial', 'next_round', 'dial.connected(last_seen)', '(not skipped and gnaway.around(last_seen))');
  perform gnaway.swap('snap', 'next_round', 'not in_game and not has_left and snap.connected(last_seen)', 'not in_game and not has_left and not skipped and gnaway.around(last_seen)');
  perform gnaway.swap('said', 'next_question', 'said.connected(last_seen)', 'not skipped and gnaway.around(last_seen)');
  perform gnaway.swap('tale', 'next_fact', 'tale.connected(last_seen)', 'not skipped and gnaway.around(last_seen)');
end $go$;

-- The host skips someone who's away. It sticks until their phone checks in again.
create or replace function public.gnaway_skip(p_game text, p_code text, p_token uuid, p_player uuid) returns text
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare rid uuid; me uuid; host uuid; ph text; who text; n int;
begin
  if p_game <> all (array['ou','insync','walls','wolf','fakeit','bomb','wrongq','dpath','inkc','szero','auc','fb','crew','link','snap','dial','said','tale','draw','race','screw','scram','ball','stick','fill','skey','dead','euch','cube']) then
    raise exception 'Unknown game.';
  end if;
  execute format('select a.rid, a.pid from %I.auth($1, $2) a', p_game) into rid, me using p_code, p_token;
  execute format('select host_id, phase from %I.rooms where id = $1 for update', p_game) into host, ph using rid;
  if host is distinct from me then raise exception 'Only the host can do that.'; end if;
  execute format('update %1$I.players set skipped = true where id = $1 and room_id = $2 and id <> $3 and not %1$I.connected(last_seen) returning nickname', p_game)
    into who using p_player, rid, me;
  if who is null then return null; end if;                 -- they just came back
  if p_game = 'ou' then
    select count(*) into n from ou.players p join ou.rooms r on r.id = p.room_id
     where r.id = rid and not p.has_left and not p.skipped and p.id <> r.hot_seat_id
       and not exists (select 1 from ou.votes v where v.room_id = rid and v.match_no = r.match_no and v.round_no = r.round_no and v.player_id = p.id);
    if (ph = 'vote' and n = 0) or (ph = 'guess' and exists (select 1 from ou.rooms where id = rid and hot_seat_id = p_player)) then perform ou.finish_round(rid); end if;
  elsif p_game = 'crew' and ph = 'guess' and exists (select 1 from crew.rooms where id = rid and guesser_id = p_player) then
    perform public.crew_next(p_code, p_token);
  end if;
  execute format('select %I.bump($1)', p_game) using rid;
  execute format('select %I.tick($1)', p_game) using rid;
  return who;
end $$;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on function public.gnaway_skip(text, text, uuid, uuid) from public;
    grant execute on function public.gnaway_skip(text, text, uuid, uuid) to anon, authenticated;
  end if;
end $$;

notify pgrst, 'reload schema';

select coalesce('Tell Claude: ' || string_agg(fn || ' (' || note || ')', ', '), 'All games updated') as result from gnaway.log;
