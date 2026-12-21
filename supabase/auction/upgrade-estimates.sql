-- 82-0 Auction upgrade: estimated steals and blocks for the nine legends from before 1973-74.

alter table auc.legends add column if not exists est boolean not null default false;

update auc.legends l set stl = v.stl, blk = v.blk, est = true from (values (0, 1.1, 5.4), (3, 1.4, 3.5), (12, 1.1, 0.1), (13, 1.2, 5.5), (26, 1.6, 0.8), (27, 2.6, 0.7), (40, 1.0, 1.0), (98, 2.0, 0.2), (99, 1.6, 0.2)) v(id, stl, blk) where l.id = v.id;

create or replace function public.auc_legends() returns jsonb
language sql stable security definer set search_path = auc, public, pg_temp as $$
  select jsonb_agg(jsonb_build_array(name, season, pts, reb, ast, stl, blk, pos, est) order by id) from auc.legends
$$;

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
