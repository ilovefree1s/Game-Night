-- Inkception: everyone watches the drawing as it is made. Safe to run more than once.
-- The drawer's phone saves its picture-so-far here every second or so; other phones read it back.
-- (When realtime is available the strokes also travel phone to phone directly, which is smoother.
-- This copy is what a phone falls back on, and what it shows if it joins part-way through.)

alter table inkc.rooms add column if not exists live jsonb;
alter table inkc.rooms add column if not exists live_round int;
alter table inkc.rooms add column if not exists live_step int;

-- The drawer saves the picture so far. Only the player whose turn it is can, and only on a drawing step.
create or replace function public.inkc_live(p_code text, p_token uuid, p_step int, p_drawing jsonb) returns void
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid;
  if rm.phase <> 'play' or p_step is distinct from rm.step or rm.step % 2 <> 0
     or inkc.turn_of(rm) is distinct from a.pid then return; end if;
  if p_drawing is null or jsonb_typeof(p_drawing) <> 'array' or octet_length(p_drawing::text) > 150000 then return; end if;
  update inkc.rooms set live = p_drawing, live_round = rm.round_no, live_step = rm.step where id = a.rid;
end $$;

-- The latest drawing of this chain: the one being made now, or the one being guessed.
create or replace function public.inkc_get_live(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = inkc, public, pg_temp as $$
declare a record; rm inkc.rooms;
begin
  a := inkc.auth(p_code, p_token);
  select * into rm from inkc.rooms where id = a.rid;
  if rm.phase <> 'play' or rm.live_round is distinct from rm.round_no then return null; end if;
  return jsonb_build_object('round_no', rm.round_no, 'step', rm.live_step, 'drawing', rm.live);
end $$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    for f in
      select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname = 'public' and p.proname like 'inkc\_%'
    loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;
