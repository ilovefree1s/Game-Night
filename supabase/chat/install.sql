-- Game Night: chat in lobbies and on end screens, and emotes during games. For Supabase (Postgres).
-- Works for every game. Safe to re-run. It keeps its own tables and changes nothing in the games.
-- Only someone who is in the room can read or send. Messages are thrown away after a day.

create schema if not exists gnsay;
revoke all on schema gnsay from public;

create table if not exists gnsay.lines (
  id      bigserial primary key,
  room_id uuid not null,
  who     uuid not null,                      -- the player's id in that game
  name    text not null,
  kind    text not null,                      -- c = chat, e = emote, x = left the table
  body    text not null,
  at      timestamptz not null default clock_timestamp()
);
create index if not exists gnsay_lines_room on gnsay.lines (room_id, id);

-- Phones listen to this one: it only says "something new in this room", never what.
create table if not exists public.gnsay_pings (room_id uuid primary key, version bigint not null default 0);
alter table public.gnsay_pings enable row level security;
drop policy if exists "anyone can read pings" on public.gnsay_pings;
create policy "anyone can read pings" on public.gnsay_pings for select using (true);
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'gnsay_pings') then
    alter publication supabase_realtime add table public.gnsay_pings;
  end if;
end $$;

create or replace function gnsay.me(p_game text, p_code text, p_token uuid, out rid uuid, out pid uuid, out nm text) language plpgsql as $$
begin
  if p_game <> all (array['ou','insync','walls','wolf','fakeit','bomb','wrongq','dpath','inkc','szero','auc','fb','crew','link','snap','dial','said','tale','draw','race','screw','scram','ball','stick','fill','skey','dead','euch','cube']) then
    raise exception 'Unknown game.';
  end if;
  execute format('select r.id, p.id, p.nickname from %1$I.rooms r join %1$I.players p on p.room_id = r.id where r.code = upper(btrim($1)) and p.token = $2 and not p.has_left', p_game)
    into rid, pid, nm using p_code, p_token;
  if pid is null then raise exception 'You''re not in this lobby.'; end if;
end $$;

create or replace function gnsay.since(p_rid uuid, p_after bigint) returns jsonb language sql stable as $$
  select jsonb_build_object(
    'last', coalesce((select max(id) from gnsay.lines where room_id = p_rid), 0),
    'lines', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'who', who, 'name', name, 'kind', kind, 'body', body) order by id)
      from (select * from gnsay.lines where room_id = p_rid and id > p_after
              and (kind in ('c', 'x') or (p_after >= 0 and at > now() - interval '8 seconds'))
            order by id desc limit 60) x), '[]'::jsonb))
$$;

-- ---------------------------------------------------------------- ready for another?
-- After a game anyone can say they're ready to go again. Each yes belongs to the end screen it was tapped on, so it's gone once the room moves on.
create table if not exists gnsay.ready (
  room_id uuid not null,
  who     uuid not null,
  phase   text not null,
  at      timestamptz not null default now(),
  primary key (room_id, who)
);

create or replace function gnsay.ready_list(p_game text, p_rid uuid) returns jsonb language plpgsql as $$
declare ph text;
begin
  execute format('select phase from %I.rooms where id = $1', p_game) into ph using p_rid;
  delete from gnsay.ready where room_id = p_rid and (phase is distinct from ph or at < now() - interval '2 hours');
  return (select coalesce(jsonb_agg(who order by at), '[]'::jsonb) from gnsay.ready where room_id = p_rid);
end $$;

-- ---------------------------------------------------------------- the host brings everybody to the next game
-- While to_code is empty the host is still picking. Everyone in the old lobby reads this row and follows.
create table if not exists gnsay.moves (
  room_id uuid primary key,
  who     uuid not null,
  name    text not null,
  to_slug text,                                -- the new game's folder, like short-fuse
  to_name text,
  at      timestamptz not null default clock_timestamp()
);

-- p_step: pick = I'm choosing, stay = never mind, go = here it is (p_to and p_to_code are a lobby the caller is already in).
create or replace function public.gnsay_move(p_game text, p_code text, p_token uuid, p_step text, p_to text default null, p_to_code text default null, p_to_token uuid default null, p_slug text default null, p_name text default null) returns jsonb
language plpgsql security definer set search_path = gnsay, public, pg_temp as $$
declare m record; h uuid; mine boolean;
begin
  m := gnsay.me(p_game, p_code, p_token);
  mine := exists (select 1 from gnsay.moves where room_id = m.rid and who = m.pid);
  if p_step = 'pick' then
    execute format('select host_id from %I.rooms where id = $1', p_game) into h using m.rid;
    if h is distinct from m.pid then raise exception 'Only the host can pick the next game.'; end if;
    delete from gnsay.moves where room_id = m.rid or at < now() - interval '1 hour';
    insert into gnsay.moves (room_id, who, name) values (m.rid, m.pid, m.nm);
  elsif p_step = 'stay' then
    delete from gnsay.moves where room_id = m.rid and who = m.pid;
  elsif p_step = 'go' and mine then
    perform gnsay.me(p_to, p_to_code, p_to_token);
    if coalesce(p_slug, '') !~ '^[a-z0-9-]{2,30}$' then raise exception 'Unknown game.'; end if;
    update gnsay.moves set to_slug = p_slug, to_name = left(coalesce(p_name, 'the next game'), 40), at = clock_timestamp() where room_id = m.rid;
  else raise exception 'That move is over.'; end if;
  insert into public.gnsay_pings (room_id, version) values (m.rid, 1) on conflict (room_id) do update set version = public.gnsay_pings.version + 1;
  return jsonb_build_object('ok', true);
end $$;

-- Who's ready, and who has left (some games keep a leaver on the scoreboard, so the phones can't tell by themselves).
create or replace function gnsay.extra(p_game text, p_rid uuid) returns jsonb language plpgsql as $$
declare g jsonb;
begin
  execute format('select coalesce(jsonb_agg(id), ''[]''::jsonb) from %I.players where room_id = $1 and has_left', p_game) into g using p_rid;
  return jsonb_build_object('ready', gnsay.ready_list(p_game, p_rid), 'left', g, 'move',
    (select jsonb_build_object('id', at, 'who', who, 'name', name, 'slug', to_slug, 'game', to_name) from gnsay.moves
      where room_id = p_rid and at > now() - case when to_slug is null then interval '5 minutes' else interval '10 minutes' end));
end $$;

-- "Justin has left the table", in every game. It must never get in the way of leaving, so any trouble here is ignored.
create or replace function gnsay.left_table() returns trigger language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if coalesce((to_jsonb(new) ->> 'is_bot')::boolean, false) then return null; end if;
  insert into gnsay.lines (room_id, who, name, kind, body) values (new.room_id, new.id, new.nickname, 'x', 'left');
  insert into public.gnsay_pings (room_id, version) values (new.room_id, 1) on conflict (room_id) do update set version = public.gnsay_pings.version + 1;
  return null;
exception when others then return null;
end $$;

create or replace function public.gnsay_ready(p_game text, p_code text, p_token uuid, p_on boolean) returns jsonb
language plpgsql security definer set search_path = gnsay, public, pg_temp as $$
declare m record; ph text;
begin
  m := gnsay.me(p_game, p_code, p_token);
  execute format('select phase from %I.rooms where id = $1', p_game) into ph using m.rid;
  if ph = 'lobby' then return jsonb_build_object('ready', '[]'::jsonb); end if;
  if p_on then insert into gnsay.ready (room_id, who, phase) values (m.rid, m.pid, ph) on conflict (room_id, who) do update set phase = excluded.phase, at = now();
  else delete from gnsay.ready where room_id = m.rid and who = m.pid; end if;
  insert into public.gnsay_pings (room_id, version) values (m.rid, 1) on conflict (room_id) do update set version = public.gnsay_pings.version + 1;
  return gnsay.extra(p_game, m.rid);
end $$;

-- p_after: the newest line this phone already has (-1 = just arrived: chat so far, no old emotes)
create or replace function public.gnsay_get(p_game text, p_code text, p_token uuid, p_after bigint default -1) returns jsonb
language plpgsql security definer set search_path = gnsay, public, pg_temp as $$
declare m record;
begin
  m := gnsay.me(p_game, p_code, p_token);
  return gnsay.since(m.rid, coalesce(p_after, -1)) || gnsay.extra(p_game, m.rid);
end $$;

create or replace function public.gnsay_send(p_game text, p_code text, p_token uuid, p_kind text, p_body text, p_after bigint default -1) returns jsonb
language plpgsql security definer set search_path = gnsay, public, pg_temp as $$
declare
  m record;
  b text := left(btrim(regexp_replace(coalesce(p_body, ''), '\s+', ' ', 'g')), 160);
begin
  m := gnsay.me(p_game, p_code, p_token);
  if p_kind = 'e' then
    if b <> all (array['happy','laugh','sad','angry','shock','clap','yawn','sick']) then raise exception 'Unknown emote.'; end if;
  elsif p_kind = 'c' then
    if b = '' then raise exception 'Type something first.'; end if;
  else raise exception 'Unknown message.'; end if;
  insert into public.gnsay_pings (room_id, version) values (m.rid, 1)
    on conflict (room_id) do update set version = public.gnsay_pings.version + 1;      -- first, so one room's lines go in one at a time, in order
  if exists (select 1 from gnsay.lines where room_id = m.rid and who = m.pid and kind = p_kind
              and at > clock_timestamp() - case when p_kind = 'e' then interval '2 seconds' else interval '0.6 seconds' end) then
    raise exception 'Slow down a second.';
  end if;
  insert into gnsay.lines (room_id, who, name, kind, body) values (m.rid, m.pid, m.nm, p_kind, b);
  if random() < 0.03 then
    delete from gnsay.lines where at < now() - interval '1 day';
  end if;
  return gnsay.since(m.rid, coalesce(p_after, -1)) || gnsay.extra(p_game, m.rid);
end $$;

do $$
declare f text;
begin
  foreach f in array array['public.gnsay_ready(text,text,uuid,boolean)', 'public.gnsay_move(text,text,uuid,text,text,text,uuid,text,text)', 'public.gnsay_get(text,text,uuid,bigint)', 'public.gnsay_send(text,text,uuid,text,text,bigint)'] loop
    execute format('revoke all on function %s from public', f);
    if exists (select 1 from pg_roles where rolname = 'anon') then execute format('grant execute on function %s to anon', f); end if;
    if exists (select 1 from pg_roles where rolname = 'authenticated') then execute format('grant execute on function %s to authenticated', f); end if;
  end loop;
end $$;

notify pgrst, 'reload schema';
