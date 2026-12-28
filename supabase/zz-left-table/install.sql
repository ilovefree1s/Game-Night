-- Game Night: "Justin has left the table", in every game. For Supabase (Postgres).
-- Needs the chat installer. Run it last, and again after adding a game. Safe to re-run.

do $$
declare s text;
begin
  foreach s in array array['ou','insync','walls','wolf','fakeit','bomb','wrongq','dpath','inkc','szero','auc','fb','crew','link','snap','dial','said','tale','draw','race','screw','scram','ball','stick','fill','skey','dead','euch','cube'] loop
    continue when to_regclass(s || '.players') is null;
    execute format('drop trigger if exists gn_left_table on %I.players', s);
    execute format('create trigger gn_left_table after update of has_left on %I.players for each row when (new.has_left and not old.has_left) execute function gnsay.left_table()', s);
  end loop;
end $$;

notify pgrst, 'reload schema';
