-- Hamilton Game Night: profile pictures people add themselves. For Supabase (Postgres).
-- Safe to re-run: it never deletes pictures that have already been added.
--
-- Anyone can add a face: a name and a small square photo (the phone shrinks it before sending).
-- The phone that added a face is the only one that can replace or remove it.

create schema if not exists gnface;

create table if not exists gnface.faces (
  name_key   text primary key,               -- the name in lower case: one face per name
  name       text not null,
  image      text not null,                  -- a small JPEG as a data: URL
  owner      uuid not null,                  -- the phone that added it
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Everyone's added faces. `mine` marks the ones this phone added.
create or replace function public.gnface_list(p_token uuid default null) returns jsonb
language sql stable security definer set search_path = gnface, public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object('name', name, 'image', image, 'mine', owner = p_token) order by created_at), '[]'::jsonb)
  from gnface.faces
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
  -- the family pictures built into the site
  if k = any (array['justin', 'craig', 'brad', 'jeff', 'ally', 'derek', 'monica', 'sandy', 'kevin', 'tracy', 'som', 'bun', 'chelsea', 'richard']) then
    raise exception '% already has a picture. Pick a different name.', nm;
  end if;
  if p_image is null or p_image !~ '^data:image/jpeg;base64,[A-Za-z0-9+/=]+$' or length(p_image) > 60000 then
    raise exception 'That photo didn''t work. Try another one.';
  end if;
  select * into cur from gnface.faces where name_key = k;
  if found and cur.owner <> p_token then
    raise exception 'Someone else is already %. Pick a different name.', cur.name;
  end if;
  if not found then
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
