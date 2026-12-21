-- 82-0 Auction upgrade: the Board holds 15 legends per player (30 / 45 / 60).

create or replace function auc.make_board(p_era text, p_five boolean, p_n int) returns int[] language plpgsql as $$
declare b int[] := '{}'; ps text;
begin
  if p_five then
    foreach ps in array array['PG', 'SG', 'SF', 'PF', 'C'] loop
      b := b || array(select id from auc.legends where pos = ps and auc.in_era(season, p_era) order by random() limit p_n);
    end loop;
  end if;
  b := b || array(select id from auc.legends where auc.in_era(season, p_era) and not (id = any (b)) order by random() limit 15 * p_n - cardinality(b));
  return array(select x from unnest(b) x order by random());
end $$;
