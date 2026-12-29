-- Game Night: profile pictures people add themselves. For Supabase (Postgres).
-- Safe to re-run: it never deletes pictures that have already been added.
--
-- Anyone can add a face: a name and a small square photo (the phone shrinks it before sending).
-- The phone that added a face is the only one that can replace or remove it.
-- The family pictures built into the site can be swapped too: the first phone to change one owns that swap.
-- One phone can be the admin (the first to claim it). The admin can delete any profile, family ones included,
-- and bring deleted family pictures back. To move admin to another phone: delete from gnface.admins;

create schema if not exists gnface;

create table if not exists gnface.faces (
  name_key   text primary key,               -- the name in lower case: one face per name
  name       text not null,
  image      text not null,                  -- a small JPEG as a data: URL
  owner      uuid not null,                  -- the phone that added it
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- family pictures the admin took down, and the admin phone
create table if not exists gnface.hidden (name_key text primary key, hidden_at timestamptz not null default now());
create table if not exists gnface.admins (token uuid primary key, created_at timestamptz not null default now());

create or replace function gnface.builtin(k text) returns boolean language sql immutable as $$
  select k = any (array['justin', 'craig', 'brad', 'jeff', 'ally', 'derek', 'monica', 'sandy', 'kevin', 'tracy', 'som', 'bun', 'chelsea', 'richard'])
$$;
create or replace function gnface.is_admin(p_token uuid) returns boolean language sql stable as $$
  select p_token is not null and exists (select 1 from gnface.admins where token = p_token)
$$;

-- Everyone's added faces. `mine` marks the ones this phone added.
-- Rows with hidden = true are family pictures the admin took down.
create or replace function public.gnface_list(p_token uuid default null) returns jsonb
language sql stable security definer set search_path = gnface, public, pg_temp as $$
  select coalesce((select jsonb_agg(jsonb_build_object('name', name, 'image', image, 'mine', owner = p_token) order by created_at) from gnface.faces), '[]'::jsonb)
      || coalesce((select jsonb_agg(jsonb_build_object('name', name_key, 'hidden', true)) from gnface.hidden), '[]'::jsonb)
$$;

-- Add yourself, or replace your own picture.
create or replace function public.gnface_add(p_name text, p_image text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = gnface, public, pg_temp as $$
declare
  nm text := left(btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g')), 16);
  k text;
  cur gnface.faces;
begin
  if p_token is null then raise exception 'Missing device token.'; end if;
  if nm = '' then raise exception 'Type your name first.'; end if;
  if nm !~ '^[[:alnum:] .''-]+$' then raise exception 'Names can only use letters, numbers and spaces.'; end if;
  k := lower(nm);
  -- a family picture the admin took down can't be taken over
  if exists (select 1 from gnface.hidden where name_key = k) then raise exception 'Pick a different name.'; end if;
  if p_image is null or p_image !~ '^data:image/jpeg;base64,[A-Za-z0-9+/=]+$' or length(p_image) > 60000 then
    raise exception 'That photo didn''t work. Try another one.';
  end if;
  select * into cur from gnface.faces where name_key = k;
  if found and cur.owner <> p_token then
    raise exception '%', case when gnface.builtin(k) then 'Someone else already changed ' || cur.name || '''s picture.' else 'Someone else is already ' || cur.name || '. Pick a different name.' end;
  end if;
  if not found and not gnface.builtin(k) then
    if (select count(*) from gnface.faces) >= 80 then raise exception 'The picture wall is full. Ask Justin to clear some out.'; end if;
    if (select count(*) from gnface.faces where owner = p_token) >= 6 then raise exception 'This phone has added enough faces. Remove one first.'; end if;
  end if;
  insert into gnface.faces (name_key, name, image, owner) values (k, nm, p_image, p_token)
  on conflict (name_key) do update set name = excluded.name, image = excluded.image, updated_at = now();
  return public.gnface_list(p_token);
end $$;

-- Take your own face back down.
create or replace function public.gnface_remove(p_name text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = gnface, public, pg_temp as $$
begin
  delete from gnface.faces where name_key = lower(btrim(coalesce(p_name, ''))) and owner = p_token;
  if not found then raise exception 'Only the phone that added that picture can remove it.'; end if;
  return public.gnface_list(p_token);
end $$;

-- Admin: the first phone to ask becomes the admin.
create or replace function public.gnface_admin_status(p_token uuid) returns jsonb
language sql stable security definer set search_path = gnface, public, pg_temp as $$
  select jsonb_build_object('exists', exists (select 1 from gnface.admins), 'me', gnface.is_admin(p_token))
$$;

create or replace function public.gnface_claim_admin(p_token uuid) returns jsonb
language plpgsql security definer set search_path = gnface, public, pg_temp as $$
begin
  if p_token is null then raise exception 'Missing device token.'; end if;
  if exists (select 1 from gnface.admins) and not gnface.is_admin(p_token) then raise exception 'Another phone is already the admin.'; end if;
  insert into gnface.admins (token) values (p_token) on conflict do nothing;
  return public.gnface_admin_status(p_token);
end $$;

-- Admin: delete any profile. A family picture is taken down (it can be brought back); an added one is gone.
create or replace function public.gnface_admin_delete(p_name text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = gnface, public, pg_temp as $$
declare k text := lower(btrim(coalesce(p_name, '')));
begin
  if not gnface.is_admin(p_token) then raise exception 'Only the admin phone can do that.'; end if;
  delete from gnface.faces where name_key = k;
  if gnface.builtin(k) then insert into gnface.hidden (name_key) values (k) on conflict do nothing; end if;
  return public.gnface_list(p_token);
end $$;

-- Admin: put a swapped family picture back to the original.
create or replace function public.gnface_admin_reset(p_name text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = gnface, public, pg_temp as $$
declare k text := lower(btrim(coalesce(p_name, '')));
begin
  if not gnface.is_admin(p_token) then raise exception 'Only the admin phone can do that.'; end if;
  if gnface.builtin(k) then delete from gnface.faces where name_key = k; end if;
  return public.gnface_list(p_token);
end $$;

-- Admin: bring back every family picture that was taken down.
create or replace function public.gnface_admin_restore(p_token uuid) returns jsonb
language plpgsql security definer set search_path = gnface, public, pg_temp as $$
begin
  if not gnface.is_admin(p_token) then raise exception 'Only the admin phone can do that.'; end if;
  delete from gnface.hidden;
  return public.gnface_list(p_token);
end $$;

-- Who's online. Every phone checks in twice a minute while the site is open on its screen: its name, the page it's on, and the time.
-- Only the admin phone gets the list back. Everybody else gets nothing.
create table if not exists gnface.here (
  token uuid primary key,
  name  text not null default '',
  spot  text not null default '',
  open  boolean not null default true,
  seen  timestamptz not null default now()
);

create or replace function public.gnface_here(p_token uuid, p_name text, p_spot text, p_open boolean default true) returns jsonb
language plpgsql security definer set search_path = gnface, public, pg_temp as $$
declare nm text := left(btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g')), 16); sp text := left(btrim(coalesce(p_spot, '')), 30);
begin
  if p_token is null then return null; end if;
  if p_open then
    if not exists (select 1 from gnface.here where token = p_token) then
      delete from gnface.here where seen < now() - interval '30 days' or token in (select token from gnface.here order by seen desc offset 299);
    end if;
    insert into gnface.here (token, name, spot) values (p_token, nm, sp) on conflict (token) do update set name = excluded.name, spot = excluded.spot, open = true, seen = now();
  else
    update gnface.here set open = false, seen = now() where token = p_token and spot = sp;
    return null;
  end if;
  if not gnface.is_admin(p_token) then return null; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'spot', spot, 'on', live, 'ago', ago) order by live desc, ago), '[]'::jsonb) from (
    select * from (select distinct on (coalesce(nullif(lower(name), ''), token::text)) name, spot, open and seen > now() - interval '80 seconds' as live, extract(epoch from now() - seen)::int as ago
      from gnface.here where seen > now() - interval '7 days' order by coalesce(nullif(lower(name), ''), token::text), (open and seen > now() - interval '80 seconds') desc, seen desc) a
    order by live desc, ago limit 40) b);
end $$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema gnface from anon, authenticated;
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'gnface\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

notify pgrst, 'reload schema';
