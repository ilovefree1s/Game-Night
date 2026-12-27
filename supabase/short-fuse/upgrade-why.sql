-- Short Fuse: everyone sees why the bomb blew up. For a database that already has Short Fuse; safe to run twice.
alter table bomb.rooms add column if not exists why jsonb;

create or replace function bomb.explode(rid uuid) returns void language plpgsql as $$
declare rm bomb.rooms;
begin
  select * into rm from bomb.rooms where id = rid;
  update bomb.players set strikes = strikes + (case when rm.tiebreak then 0 else 1 end),
    alive = (rm.mode <> 'last' and not rm.tiebreak) where id = rm.holder_id;
  update bomb.rooms set phase = 'boom', loser_id = rm.holder_id, explode_at = null, holder2_id = null, explode2_at = null,
    why = null, phase_ends_at = now() + interval '6 seconds' where id = rid;
end $$;

do $go$
declare d text;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'bomb' and p.proname = 'state';
  if position('rm.why' in d) = 0 then
    if position('''wrong_boom'', rm.wrong_boom,' in d) = 0 then raise exception 'Something looks different. Nothing was changed. Tell Claude: why state'; end if;
    execute replace(d, '''wrong_boom'', rm.wrong_boom,', '''wrong_boom'', rm.wrong_boom, ''why'', rm.why,');
  end if;
end $go$;

drop function if exists public.bomb_wrong(text, uuid);
create or replace function public.bomb_wrong(p_code text, p_token uuid, p_why jsonb default null) returns jsonb
language plpgsql security definer set search_path = bomb, public, pg_temp as $$
declare a record; rm bomb.rooms;
begin
  a := bomb.auth(p_code, p_token);
  select * into rm from bomb.rooms where id = a.rid for update;
  if rm.phase = 'play' and rm.wrong_boom and (rm.holder_id = a.pid or rm.holder2_id = a.pid) then
    if rm.holder_id is distinct from a.pid then
      update bomb.rooms set holder_id = holder2_id, prev_holder_id = prev2_id, passes = passes2 where id = a.rid;
    end if;
    perform bomb.explode(a.rid);
    update bomb.rooms set why = jsonb_build_object('did', coalesce(left(p_why->>'did', 120), 'got it wrong'), 'want', coalesce(left(p_why->>'want', 200), '')) where id = a.rid;
    perform bomb.bump(a.rid);
  end if;
  return bomb.state(a.rid, a.pid);
end $$;
revoke all on function public.bomb_wrong(text, uuid, jsonb) from public;
grant execute on function public.bomb_wrong(text, uuid, jsonb) to anon, authenticated;

notify pgrst, 'reload schema';
