create or replace function bomb.extra(due timestamptz) returns timestamptz language sql stable as $$
  select case when due < now() + interval '1 second' then greatest(due, now()) + interval '0.5 seconds' else due end
$$;

do $$
declare d text;
begin
  d := pg_get_functiondef('public.bomb_pass(text,uuid,uuid)'::regprocedure);
  if position('bomb.extra' in d) = 0 then
    d := replace(d, 'seen2_at = null where', 'seen2_at = null, explode2_at = bomb.extra(explode2_at) where');
    d := replace(d, 'seen_at = null where', 'seen_at = null, explode_at = bomb.extra(explode_at) where');
    execute d;
  end if;
end $$;
