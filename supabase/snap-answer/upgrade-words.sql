update snap.questions set q = 'Which way is left when you face north?', a = 'WEST|W' where id = 265;
update snap.questions set a = 'J|JAY' where id = 281;
update snap.questions set a = 'COW|COWS|BULL' where id = 301;
update snap.questions set a = 'OHIO|OH' where id = 315;
update snap.questions set a = 'UTAH|UT' where id = 316;
update snap.questions set a = 'ACE|ACES|A' where id = 325;
update snap.questions set a = 'NEST|TREE' where id = 326;

create or replace function public.snap_answer(p_code text, p_token uuid, p_answer text, p_ms int, p_round int) returns jsonb
language plpgsql security definer set search_path = snap, public, pg_temp as $$
declare
  a record;
  rm snap.rooms;
  me snap.players;
  k text;
  pers boolean;
  x text := upper(btrim(coalesce(p_answer, '')));
  gone int;
begin
  a := snap.auth(p_code, p_token);
  select * into rm from snap.rooms where id = a.rid for update;
  select * into me from snap.players where id = a.pid;
  if rm.phase <> 'play' or rm.round_no <> p_round or not me.in_game or me.answer is not null
     or now() > rm.ends_at + interval '1.5 seconds' then
    return snap.state(a.rid, a.pid);
  end if;
  if now() < rm.starts_at - interval '0.5 seconds' then raise exception 'Wait for the question!'; end if;
  select kind, personal into k, pers from snap.questions where id = rm.question_id;
  if k = 'n' and x !~ '^[0-9]{1,4}$' then raise exception 'Type a number first.'; end if;
  if k = 'l' and x !~ '^[A-Z]{1,4}$' then raise exception 'Type your answer first.'; end if;
  if k = 'n' then x := (x::int)::text; end if;
  if k = 'l' and pers then x := case when rm.question_id = 381 and x in ('NONE', 'NO', 'NA') then 'X' else left(x, 1) end; end if;
  gone := greatest(0, (extract(epoch from (now() - rm.starts_at)) * 1000)::int);
  update snap.players set answer = x, took_ms = least(gone, greatest(coalesce(p_ms, gone), gone - 4000, 200)) where id = a.pid;
  perform snap.bump(a.rid);
  perform snap.tick(a.rid);
  return snap.state(a.rid, a.pid);
end $$;

notify pgrst, 'reload schema';
