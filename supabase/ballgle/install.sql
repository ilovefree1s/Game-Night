-- Ballgle: everybody hunts for words in the same tray of 16 letter balls, for 1 to 12 players (1 is practice).
-- Each phone knows the words hiding in the tray (games/ballgle/boards.txt) and sends in what its player found;
-- nobody's words leave the server until time is up. Run the whole file in the Supabase SQL editor.

drop schema if exists ball cascade;
create schema ball;

create table ball.boards (
  id int primary key,
  b  text not null              -- 16 letters, left to right, top to bottom. q is the Qu ball.
);

create table ball.rooms (
  id            uuid primary key default gen_random_uuid(),
  code          text unique not null,
  host_id       uuid,
  phase         text not null default 'lobby',
  rounds        int not null default 3,
  secs          int not null default 120,
  share         boolean not null default false,
  round_no      int not null default 0,
  board_id      int,
  letters       text,
  used          int[] not null default '{}',
  starts_at     timestamptz,
  ends_at       timestamptz,
  phase_ends_at timestamptz,
  result        jsonb,
  version       bigint not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table ball.players (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references ball.rooms(id) on delete cascade,
  token     uuid not null,
  nickname  text not null,
  slot      int not null,
  in_game   boolean not null default false,
  score     int not null default 0,
  gain      int not null default 0,
  words     text[] not null default '{}',
  is_done   boolean not null default false,
  has_left  boolean not null default false,
  skipped   boolean not null default false,
  last_seen timestamptz not null default now(),
  joined_at timestamptz not null default now(),
  unique (room_id, token)
);
create index on ball.players (room_id);

drop table if exists public.ball_pings;
create table public.ball_pings (room_id uuid primary key, version bigint not null);
alter table public.ball_pings enable row level security;
create policy "anyone can read pings" on public.ball_pings for select using (true);

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.ball_pings;
  end if;
end $$;

-- ---------------------------------------------------------------- helpers
create or replace function ball.ms(ts timestamptz) returns bigint language sql immutable as $$ select (extract(epoch from ts) * 1000)::bigint $$;
create or replace function ball.connected(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '12 seconds' $$;
create or replace function ball.around(ts timestamptz) returns boolean language sql stable as $$ select ts > now() - interval '10 minutes' $$;

create or replace function ball.bump(rid uuid) returns void language plpgsql as $$
declare v bigint;
begin
  update ball.rooms set version = version + 1, updated_at = now() where id = rid returning version into v;
  insert into public.ball_pings (room_id, version) values (rid, v) on conflict (room_id) do update set version = excluded.version;
end $$;

create or replace function ball.gen_code() returns text language plpgsql as $$
declare c text;
begin
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random() * 24)::int, 1), '') into c from generate_series(1, 5);
    exit when not exists (select 1 from ball.rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function ball.clean_nick(rid uuid, raw text) returns text language plpgsql as $$
declare base text := left(btrim(regexp_replace(coalesce(raw, ''), '\s+', ' ', 'g')), 16); nick text; i int := 1;
begin
  if base = '' then base := 'Player'; end if;
  nick := base;
  while exists (select 1 from ball.players where room_id = rid and not has_left and lower(nickname) = lower(nick)) loop
    i := i + 1; nick := left(base, 14) || ' ' || i;
  end loop;
  return nick;
end $$;

create or replace function ball.pick_host(rid uuid) returns void language plpgsql as $$
declare nh uuid;
begin
  select id into nh from ball.players where room_id = rid and not has_left and ball.connected(last_seen) order by joined_at, id limit 1;
  if nh is not null then update ball.rooms set host_id = nh where id = rid; end if;
end $$;

create or replace function ball.auth(p_code text, p_token uuid, out rid uuid, out pid uuid) language plpgsql as $$
begin
  select id into rid from ball.rooms where code = upper(btrim(coalesce(p_code, '')));
  if rid is null then raise exception 'That lobby no longer exists.' using errcode = 'P0002'; end if;
  select id into pid from ball.players where room_id = rid and token = p_token and not has_left;
  if pid is null then raise exception 'You are not in this lobby.' using errcode = 'P0002'; end if;
  -- check in at most every 3 seconds, and always lock the room before the player (the other way round, phones deadlock with the scoring)
  if exists (select 1 from ball.players where id = pid and last_seen > now() - interval '3 seconds') then return; end if;
  perform 1 from ball.rooms where id = rid for update skip locked;
  if found then update ball.players set last_seen = now(), skipped = false where players.id = pid; end if;
end $$;

-- What a word is worth. The Qu ball counts as two letters.
create or replace function ball.pts(w text) returns int language sql immutable as $$ select case when length(w) >= 8 then 11 when length(w) = 7 then 5 when length(w) = 6 then 3 when length(w) = 5 then 2 when length(w) >= 3 then 1 else 0 end $$;

create or replace function ball.next_round(rid uuid) returns void language plpgsql as $$
declare rm ball.rooms; p ball.boards;
begin
  select * into rm from ball.rooms where id = rid;
  update ball.players set in_game = true where room_id = rid and not in_game and not has_left and not skipped and ball.around(last_seen);
  update ball.players set words = '{}', gain = 0, is_done = false where room_id = rid;
  if rm.round_no >= rm.rounds then update ball.rooms set phase = 'over', phase_ends_at = null where id = rid; return; end if;
  select * into p from ball.boards where id <> all (rm.used) order by random() limit 1;
  if p.id is null then rm.used := '{}'; select * into p from ball.boards order by random() limit 1; end if;
  if p.id is null then raise exception 'No boards are loaded. Run the last SQL block.'; end if;
  update ball.rooms set phase = 'play', round_no = round_no + 1, board_id = p.id, letters = p.b, used = rm.used || p.id, result = null, phase_ends_at = null,
    starts_at = now() + interval '3 seconds', ends_at = now() + make_interval(secs => 3 + rm.secs) where id = rid;
end $$;

-- Time's up: line up everyone's words. A word two people found is worth nothing, unless the host lets everybody keep it.
create or replace function ball.finish(rid uuid) returns void language plpgsql as $$
declare rm ball.rooms; rows jsonb;
begin
  select * into rm from ball.rooms where id = rid;
  with f as (select p.id, w, count(*) over (partition by w) n from ball.players p, unnest(p.words) w where p.room_id = rid and p.in_game),
       v as (select id, w, case when n > 1 and not rm.share then 0 else ball.pts(w) end s from f),
       t as (select p.id, coalesce(sum(v.s), 0)::int g, coalesce(jsonb_agg(jsonb_build_array(v.w, v.s) order by v.s desc, length(v.w) desc, v.w) filter (where v.w is not null), '[]'::jsonb) ws
             from ball.players p left join v on v.id = p.id where p.room_id = rid and p.in_game group by p.id),
       u as (update ball.players p set gain = t.g, score = p.score + t.g from t where p.id = t.id returning p.id, p.gain, p.score, p.joined_at, p.has_left, t.ws)
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'gain', gain, 'words', ws) order by gain desc, score desc, joined_at) filter (where not has_left or ws <> '[]'::jsonb), '[]'::jsonb) into rows from u;
  update ball.rooms set phase = 'words', phase_ends_at = now() + interval '45 seconds', result = jsonb_build_object('rows', rows) where id = rid;
end $$;

create or replace function ball.tick(rid uuid) returns void language plpgsql as $$
declare rm ball.rooms; changed boolean := false;
begin
  select * into rm from ball.rooms where id = rid for update;
  if not found then return; end if;
  if not exists (select 1 from ball.players where id = rm.host_id and not has_left and last_seen > now() - interval '20 seconds') then
    perform ball.pick_host(rid);
    if (select host_id from ball.rooms where id = rid) is distinct from rm.host_id then changed := true; end if;
  end if;
  if rm.phase = 'play' and now() > rm.starts_at then
    if now() > rm.ends_at + interval '2 seconds' or not exists (select 1 from ball.players where room_id = rid and in_game and not has_left and not skipped and not is_done) then
      perform ball.finish(rid); changed := true;
    end if;
  elsif rm.phase = 'words' and now() >= rm.phase_ends_at then
    update ball.rooms set phase = 'show', phase_ends_at = now() + interval '30 seconds' where id = rid; changed := true;
  elsif rm.phase = 'show' and now() >= rm.phase_ends_at then perform ball.next_round(rid); changed := true;
  end if;
  if changed then perform ball.bump(rid); end if;
end $$;

-- What one player's phone gets to see. While people are still looking, other players are just a word count.
create or replace function ball.state(rid uuid, pid uuid) returns jsonb language plpgsql stable as $$
declare rm ball.rooms; me ball.players; up boolean;
begin
  select * into rm from ball.rooms where id = rid;
  select * into me from ball.players where id = pid;
  up := (rm.phase = 'play' and now() >= rm.starts_at) or rm.phase in ('words', 'show');
  return jsonb_build_object(
    'now', ball.ms(clock_timestamp()), 'me', pid,
    'room', jsonb_build_object('id', rm.id, 'code', rm.code, 'phase', rm.phase, 'version', rm.version, 'host_id', rm.host_id,
      'rounds', rm.rounds, 'secs', rm.secs, 'share', rm.share, 'round_no', rm.round_no, 'starts_at', ball.ms(rm.starts_at), 'ends_at', ball.ms(rm.ends_at), 'phase_ends_at', ball.ms(rm.phase_ends_at),
      'letters', case when up then rm.letters end, 'mine', case when rm.phase = 'play' then to_jsonb(me.words) end,
      'result', case when rm.phase in ('words', 'show') then rm.result end),
    'players', (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'nickname', x.nickname, 'slot', x.slot, 'in_game', x.in_game, 'score', x.score,
        'n', cardinality(x.words), 'done', x.is_done,
        'gone', x.has_left, 'skipped', x.skipped, 'connected', ball.connected(x.last_seen)) order by x.joined_at, x.id), '[]'::jsonb)
      from ball.players x where x.room_id = rid and (not x.has_left or (x.in_game and x.score > 0 and rm.phase <> 'lobby'))));
end $$;

create or replace function public.ball_current_lobby() returns jsonb
language sql stable security definer set search_path = ball, public, pg_temp as $$
  select jsonb_build_object('code', r.code, 'phase', r.phase, 'host', (select nickname from ball.players where id = r.host_id),
    'players', (select coalesce(jsonb_agg(nickname order by joined_at), '[]'::jsonb) from ball.players where room_id = r.id and not has_left))
  from ball.rooms r
  where exists (select 1 from ball.players p where p.room_id = r.id and not p.has_left and p.last_seen > now() - interval '45 seconds')
  order by r.created_at desc limit 1
$$;

create or replace function public.ball_create_room(p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ball, public, pg_temp as $$
declare rid uuid; pid uuid;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  delete from public.ball_pings where room_id in (select id from ball.rooms where updated_at < now() - interval '12 hours');
  delete from ball.rooms where updated_at < now() - interval '12 hours';
  insert into ball.rooms (code) values (ball.gen_code()) returning id into rid;
  insert into ball.players (room_id, token, nickname, slot) values (rid, p_token, ball.clean_nick(rid, p_nickname), 0) returning id into pid;
  update ball.rooms set host_id = pid where id = rid;
  perform ball.bump(rid);
  return ball.state(rid, pid);
end $$;

create or replace function public.ball_join_room(p_code text, p_nickname text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ball, public, pg_temp as $$
declare rm ball.rooms; pid uuid; s int;
begin
  if p_token is null then raise exception 'Missing player token.'; end if;
  select * into rm from ball.rooms where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then raise exception 'That lobby has closed.'; end if;
  select id into pid from ball.players where room_id = rm.id and token = p_token;
  if pid is not null then update ball.players set has_left = false, skipped = false, last_seen = now() where id = pid;
  else
    if (select count(*) from ball.players where room_id = rm.id and not has_left) >= 12 then raise exception 'That lobby is full (12 players).'; end if;
    select min(g) into s from generate_series(0, 11) g where g not in (select slot from ball.players where room_id = rm.id and (not has_left or in_game));
    -- walking in mid-round: start hunting right away
    insert into ball.players (room_id, token, nickname, slot, in_game) values (rm.id, p_token, ball.clean_nick(rm.id, p_nickname), coalesce(s, 0), rm.phase = 'play') returning id into pid;
  end if;
  perform ball.bump(rm.id);
  return ball.state(rm.id, pid);
end $$;

create or replace function public.ball_get_state(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ball, public, pg_temp as $$
declare a record;
begin
  a := ball.auth(p_code, p_token);
  perform ball.tick(a.rid);
  return ball.state(a.rid, a.pid);
end $$;

create or replace function public.ball_set_options(p_code text, p_token uuid, p_rounds int default null, p_secs int default null, p_share boolean default null) returns jsonb
language plpgsql security definer set search_path = ball, public, pg_temp as $$
declare a record; rm ball.rooms;
begin
  a := ball.auth(p_code, p_token);
  select * into rm from ball.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can change settings.'; end if;
  if rm.phase <> 'lobby' then raise exception 'Settings can only be changed in the lobby.'; end if;
  update ball.rooms set rounds = case when p_rounds in (1, 3, 5) then p_rounds else rounds end, secs = case when p_secs in (60, 120, 180) then p_secs else secs end, share = coalesce(p_share, share) where id = a.rid;
  perform ball.bump(a.rid);
  return ball.state(a.rid, a.pid);
end $$;

create or replace function public.ball_start_game(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ball, public, pg_temp as $$
declare a record; rm ball.rooms;
begin
  a := ball.auth(p_code, p_token);
  select * into rm from ball.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start the game.'; end if;
  if rm.phase <> 'lobby' then return ball.state(a.rid, a.pid); end if;
  update ball.players set in_game = (not has_left and not skipped and ball.around(last_seen)), score = 0 where room_id = a.rid;
  update ball.rooms set round_no = 0 where id = a.rid;
  perform ball.next_round(a.rid);
  perform ball.bump(a.rid);
  return ball.state(a.rid, a.pid);
end $$;

-- A phone sends its whole list every time, so one that got lost on the wifi doesn't matter.
create or replace function public.ball_words(p_code text, p_token uuid, p_round int, p_words jsonb, p_done boolean default false) returns jsonb
language plpgsql security definer set search_path = ball, public, pg_temp as $$
declare a record; rm ball.rooms; me ball.players; ws text[];
begin
  a := ball.auth(p_code, p_token);
  select * into rm from ball.rooms where id = a.rid for update;
  select * into me from ball.players where id = a.pid;
  if rm.phase <> 'play' or rm.round_no <> p_round or not me.in_game or now() < rm.starts_at then return ball.state(a.rid, a.pid); end if;
  select coalesce(array_agg(distinct w), '{}') into ws from (select unnest(me.words) w union select upper(x) from jsonb_array_elements_text(case when jsonb_typeof(p_words) = 'array' then p_words else '[]' end) x) q where w ~ '^[A-Z]{3,17}$';
  if cardinality(ws) > 400 then ws := me.words; end if;
  update ball.players set words = ws, is_done = coalesce(p_done, false) where id = a.pid;
  if coalesce(p_done, false) <> me.is_done then perform ball.bump(a.rid); perform ball.tick(a.rid); end if;
  return ball.state(a.rid, a.pid);
end $$;

create or replace function public.ball_next(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ball, public, pg_temp as $$
declare a record; rm ball.rooms;
begin
  a := ball.auth(p_code, p_token);
  select * into rm from ball.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can continue.'; end if;
  if rm.phase = 'words' then update ball.rooms set phase = 'show', phase_ends_at = now() + interval '30 seconds' where id = a.rid; perform ball.bump(a.rid);
  elsif rm.phase = 'show' then perform ball.next_round(a.rid); perform ball.bump(a.rid); end if;
  return ball.state(a.rid, a.pid);
end $$;

create or replace function public.ball_play_again(p_code text, p_token uuid) returns jsonb
language plpgsql security definer set search_path = ball, public, pg_temp as $$
declare a record; rm ball.rooms;
begin
  a := ball.auth(p_code, p_token);
  select * into rm from ball.rooms where id = a.rid for update;
  if rm.host_id is distinct from a.pid then raise exception 'Only the host can start a new game.'; end if;
  if rm.phase <> 'lobby' then
    update ball.players set in_game = false, score = 0, gain = 0, words = '{}', is_done = false where room_id = a.rid;
    update ball.rooms set phase = 'lobby', round_no = 0, board_id = null, letters = null, result = null, phase_ends_at = null where id = a.rid;
    perform ball.bump(a.rid);
  end if;
  return ball.state(a.rid, a.pid);
end $$;

create or replace function public.ball_leave_room(p_code text, p_token uuid) returns void
language plpgsql security definer set search_path = ball, public, pg_temp as $$
declare a record; rm ball.rooms;
begin
  a := ball.auth(p_code, p_token);
  select * into rm from ball.rooms where id = a.rid for update;
  update ball.players set has_left = true, last_seen = now() - interval '1 hour' where id = a.pid;
  if rm.host_id = a.pid then perform ball.pick_host(a.rid); end if;
  perform ball.bump(a.rid);
  perform ball.tick(a.rid);
end $$;

-- ---------------------------------------------------------------- joining in with the rest of Game Night
-- Chat and emotes, the host's Skip button, keeping the real host, and the Trophy Room. Each part only if it's there.
do $go$
declare f record; d text;
begin
  for f in select p.oid, n.nspname || '.' || p.proname nm from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where (n.nspname = 'public' and p.proname = 'gnaway_skip') or (n.nspname = 'gnsay' and p.proname = 'me') loop
    d := pg_get_functiondef(f.oid);
    if position('''ball''' in d) = 0 then execute regexp_replace(d, '(''tale''(,''[a-z]+'')*)\]', '\1,''ball'']'); end if;
  end loop;
  if to_regprocedure('gnhost.remember()') is not null then
    alter table ball.rooms add column if not exists main_host uuid;
    drop trigger if exists gn_remember_host on ball.rooms;
    create trigger gn_remember_host before insert or update of host_id on ball.rooms for each row execute function gnhost.remember();
    drop trigger if exists gn_give_host_back on ball.players;
    create trigger gn_give_host_back after update of last_seen on ball.players for each row when (not new.has_left and new.last_seen > old.last_seen) execute function gnhost.give_back();
  end if;
  if to_regprocedure('gnstat.ended()') is not null then
    drop trigger if exists gn_ended on ball.rooms;
    create constraint trigger gn_ended after update of phase on ball.rooms deferrable initially deferred for each row
      when (old.phase is distinct from new.phase and new.phase = 'over') execute function gnstat.ended();
  end if;
end $go$;

do $$
declare f text;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all on schema ball from anon, authenticated;
    grant select on public.ball_pings to anon, authenticated;
    for f in select p.oid::regprocedure::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname like 'ball\_%' loop
      execute format('revoke all on function %s from public', f);
      execute format('grant execute on function %s to anon, authenticated', f);
    end loop;
  end if;
end $$;

-- 500 boards, checked to have plenty of everyday words in them (scripts/make-ballgle-boards.py). games/ballgle/boards.txt lists the same ones.
insert into ball.boards (id, b)
select n, btrim(w, E' \r\n') from unnest(string_to_array('tlutdhlycieitpes,awereitydtrdveak,ieclfdpifsrconeh,mdsmlsoihtldgead,stmrhremildwuedo,mtadiqnrsebehldl,ynslhenuitthwrot,itmtnlasseaksuin,akeannsseapllcrn,mehhrmtdeoeahtin,
etneudpiolasgwal,iclnertorecagids,uiedahvbcmoenash,tletypsaedhiecgt,maseulqopeithunn,ntlvautisteeaose,fmetornekltukusc,rseerisbenknbaca,regruodbtuipasit,bhtekrbfciabstki,
lukrenteosdemrnb,rfikfuihssetysne,oaplyadsnatelist,fsrripemglotpnce,iyalzeonhtsupetr,aoercstovntvidek,tdmodiorwubssnts,leheimayntdtrbes,geetoangtsrisrhe,biegtnirsbdfcsfo,
splepauldpisngle,olednflrguwotars,tcategiamermcebr,ulytcebihortnlea,ralwomeawourlhia,bpntahtidvmeyers,lfewhonsadreeank,nkgynitudtalmern,nbelpmgnaierdtaa,tgtuniaienmlzceq,
rnsaeekroentgiho,mgoainehcplioaer,varttelawyceebpn,cheienglsfodlebu,nennprlilaolwwhs,rtonbalmlpikcero,iloaastorbhfgtee,ihssiobfdtlaiute,tsrnnoancdrethid,teerhlnostgdoeki,
ahsttbooreareegt,meoebuppblhaieds,smaklduyonolimrg,yspelerpeihdtord,ceomanoeglnpreyd,ihdknsieyekslham,tosehnsroipenili,haaegcrpktaufere,suailprrnaechblp,onshclemlrneirta,
detmderlsoareito,esihacnphtdonwsn,psdarecmdleilaht,ppiaocwpresnnaro,segesrteckantlnn,irlytnesifekeutp,portlntskiapdeua,xseefiriermonnon,eriotdgraonearse,tlsaenhwpbilinca,
ientonrghaceaeca,utolenardcweueod,geltoisrohaocewi,dieesdlrolctynhr,sanetriraliendar,ufemealircgitict,fragtisteedklsts,thratauweenbftre,rlielebmsiyifeur,itnrdlordeneimet,
erhiwdielsamosud,bneoteadytlocfoi,bhrlrcidenegoedu,ktaefionlatcmsik,gihrorcoerykamos,wtirpslnemseeblf,hrekoaiswitpepda,cmsreemolreosaly,lxdcaaaiornihlto,usekaenmtkanscli,
egtslolaetsscond,apencrdssfikrdbu,lsntsdfeudeamahi,filntselalttqrra,eoolptsalsrquaot,csetgnjeoiuserps,enohatibenrrkpof,ccedrohtkelemuyi,sasheskettulintw,demyissfhfesealq,
pehteesoqliurnso,cirehtrobesdngre,aksiadleryadbcin,dhetenildtycpsas,vofrpneitchdlhse,tdlcanmestefiaie,htxlnotdnamosbeu,fremirttconiaotr,kcvlletoopsecoan,orcinelalamrosrt,
oiidmanetsbllidt,weeysmndlapnrcoq,imnhnkingsahpitr,dnteioisdcfoheat,rsnynirarmiewulu,aaidcsyhratiipey,tlaeeadshrhpakin,oreniesthdoeabdu,hepstsflsfeeitaa,nsbarotneerblire,
bmeiidrgtronodou,toirndneueipipat,fengidnlesrpkeca,hrtnpceutlohaeme,atiddentrlcudset,wlgtefreteaslzkr,vjhuaoysulrptafo,yotsaradckpeehih,tbmebagsgeekgncs,edpbrienosaasrll,
nrdhseolxnrqmaio,blwkwososllnsage,ocnglidessigangi,nohdtisweneelxrs,ntuiynsgraebmrem,tgyegcsranniedem,kntaaitorbeeqpnr,iyenfertctwiosae,heatyldeibennrnr,lccsileaklctteas,
osptrenigoyopigb,ssuotineoctpdarb,toglosthldonanim,tpldeemotapcenak,oroyettonhacesma,tsetcauihbrsomla,gdeaameujlinsttr,aonoaeossgatrirl,uncrxuaevonseynl,belanitligslnhaa,
usnrpdtetlscenio,eyljssnelecidsub,remgnthafrnsoeet,hettdpcadcaxisei,kejehrchyoaresot,tsoepaibelaetthb,gshlelasvmiolnas,aowuhtrrsnpsyald,aetzdecerinbcwry,owsiietcutrhwjiu,
hecueaeolcnorthh,euoltrftaxhliena,dimersrouteoclzq,ofermsdsylaeaylb,eoaeircdmuettrsi,grexrnlewsasaiei,ggeilastkicensnp,pfernooliesebrab,saddlrtlgaenatus,orictiaawldieetr,
hwehsmitpedllfey,ruahtsnoonfdlpee,eherlotnxthamelk,ineuohzsrltcaaml,onrmbyoowldisred,ssekhraoiyrbipns,gpsiltiiwheaerde,wjneuicsmnrotbgs,minybitsnjrenhye,ilereaecunmttapm,
oenawlrseftccrio,protouseespsdald,ufeoaesdsttnepca,istrneduoaetoeyb,dsrannsceelerpds,kngyosaersuepeth,punakditgassmlda,eaasnitkirtivpsk,rgllsmerreteasah,etgaroaoriqrpeti,
tleahaftrhheksml,araenhesshuhdrcs,upnrdahiteifired,tratnitigfcgeuaa,modertdlitsacaga,aolsentricohhscv,showigawxpestono,cytpdrakpgtiaseg,uvoeleiuobtsrhap,isirottniearawub,
ylrcesumrotexeti,bwepeitpcmotanre,ladrtqamroesehrm,pksvrttnbeauulrr,tgweeamieanlufos,aaanslseeilgince,nasoeetanpeuoprl,salretyaerhcaine,nyebmlaoeignuweb,yagjnrnpatroeatf,
wuthrtbargeaseur,veltimsirwhorscr,mgrehuiaitanltov,rolankistromeern,sgliriopcaplsaet,isoaeprefheprgas,srielbkeeturinsi,dencqetokinbuarf,panasrfroieblomm,upchnraaessmradn,
orseioesmlrvnrme,osssneautmhtytfc,helrrodtcnijevdb,aroohensssnmacra,terohnmkainhomuz,hiprspsebuveieub,srelrabcnellbcne,rlvueeslbcsrlode,tnsghueysappucri,dzdstcliseadacci,
mimoldraeporoney,eingsnslodrtmeti,elicdpveeillatps,trhhntcaionkisoe,rejetfbbsemaluoa,hmsponailiohegte,ssedsttgheaollqt,ininstyscteesler,wriarmsdesieloso,detrduhaegsildlt,
ossartokereeatto,roheornsnigtencs,eetflsutilnaozop,eotrrtssestarcqa,trorearlmmaboetf,tlueanlcetregypo,whneedpmeiailtpf,ptereopglutarecs,niatlslgaeetgboi,sptyiapperelwhmn,
adomrrdiherscsst,ilnioeewfqrsnttl,pigmtplosrnapdaf,vapnisrinouatsee,walrivitzssettig,seiokbcmyeoualre,nlbisasekvdgsiae,mlesbsbtsoegranr,olgsaddsdeeunaal,bipeahndctstqifm,
tssnallixgkniage,psepiauleepflrwo,aonbuadelyuroits,lszibpesoteoqotl,fuoubrtoeandetko,ipsomeohererkmnd,uastdoomrdiesnrn,frsidpodsimagnom,fleaganmkdedsssh,peshehibletrnmnu,
ewrksidpeotcesas,otteelrsnsiipesi,nhbkgelaodinolme,denrhotlwewidicm,brtuarenusersohb,btnvahaisteloorc,gemlvgstaslaieud,mermheomtladtlts,liounternudslmce,diwiaegcsrrallls,
anneedtmhyrsopap,oismvadeeiitcbsn,lbsamendpircnhre,mosiolgntditceab,isoasinthirvldan,tsscmeaptaoliaon,heohrogyusentigi,fswerrhlmotirein,ftrgdaepnogksitc,chdhtatyrcaeiihr,
nawtgehhlxencisd,lnountmfraguelse,ehstrdmetmpapect,mlscthokaaeizdwh,mdaegtjrseilggus,eorylntedsatwgta,psihuhiecidnnaet,rfctdaicelgloiwr,utmecnoagndaaers,ckagdinrmitohbze,
dteeouarrdieahgn,mboneolknsoepeup,eycfptzaeacenrtq,ihotneltsroirhtm,tarolicyehidemsn,pweiaritgntuyuhe,xmensedlernllwto,yrohhceiernhaame,srocdedrluentwae,tetmanrvlihsillo,
ctseotemsaduxrds,iwoturnlcreemvak,fsevqhrsmaatgaye,thpkauglruaetrob,drtoeisselpmrlse,iltrlenurrtsstwe,trselipveavorfia,shvtsetjerytaeld,lobwpreenmdnianl,wdosschtpenevaik,
mpfvtaqerntianps,sumeglybuiosarsn,trdipgnecapseeth,eposxseyourstlil,rseiceptsdirgage,ytanesiylfadfrpt,totonuciohhssate,hntadnmlisetmnme,ercpmladrfboyatn,ityltseljewgobor,
sniduslgsenletca,asdugroitonotipn,ooshertakuelsthi,hqaogltacirnttel,nnmdmnhgelauedic,swoctylleedtrpse,gsonrsipeeudtsga,massqnesoerubadw,seneyfosarntbnem,oaeebesydosydans,
nthuieeenibrnoih,oerctpocapamenrq,ogenemasnwnstsge,igdfnespieeazips,enpaoilteleohbar,tajlesoeaeutwqli,ranelteigchpuaoj,saeitcdrletregnr,aojlcrellooersrn,isonsvprtenpfmat,
hswfinsuotalsone,eiqoesohtgadatom,bnlnglacetneombd,emsihowaaskosrei,lcasranikaoshrwe,lfaoqadfaeptibrh,slsxenzegnwoator,cwatcitasmewsrla,cycentiweaiisdbl,rmtrlnapseaindpe,
cefqetieipontarl,atlrcelecitepinu,srildfahrctokipy,lttnreapxoheoevt,lerozcrinegasshs,anetruirdtnfeadn,aotreduoispllaop,risattopqonnrpsr,inatoliselctiktd,hiitdlascyanenre,
atynoqceifertndi,rhsltewbiteaoceo,antntnmdleeyesgl,rreheaeongnuotis,aedrttekhpmompat,seigydantiirolau,thkwpasesinmtihb,ibshooudliessprr,reotpssanetspaog,octidiuesnmeetah,
iftlrlrooavemwdl,caeapceronientst,pritskinuaxlwsta,jesworoisrdwyeoe,foeuarnssriipgoy,rpnwarttcotoiseo,ltrciditrleihace,knniareraestatou,lueurshrabinotdi,eeooritlqaeawwlb,
mdpoveiscsutditb,dbaevalpidreciar,wdnycidutatoneln,uawestghgengtwul,yhtorelacpeqtcza,nhntrnesxrulaita,srkirlpedneseasp,trdoanecndywdoje,eennrdeaolitatgc,aouertpdsixtirua,
cnarnysddeuoettp,mvgsanaohoulreta,berrotwooaruteta,oadroinecjfsitli,kvanoethlgnaeoii,uteasrtipspfamod,slscenalgpteewbz,irenelnflaagnash,oekujnbagrirlaca,tyeasiaonesngcyn,
berwodotrereyllf,igmitonlrdjfenad,lfeitcthugiosasp,petarcsoshipefco,oatpnsaebltgoygt,fnryeanthoetehgd,eisoqmthtimrilar,tmnietsgpuenbpes,glupohtseeaifmdo,mltenarekrslvato,
kspgddrbniaeaomu,frlekmadpeftvesn,srmeacpsaiprrtsm,tlsdeelaaisbcens,ekmittraputerann,ilthfensqsefolof,pkhehonrmidtrele,nspbulrorateqrei,agldtlamlysiietr,rntliaaosepnehap,
ialinsbbotihaare,doienoetsricunfl,ermoroadnelshyhe,lscrfehitnmtaere,ylegeislhcarlier,niditnssabetraya,aguardegbslttalu,sbonesiobrtkrioy,sinhrfimoalikosb,iaeogsnnoxiteqhs,
wrevsssudeliiayo,dleneuiarbvmoeot,ralrkcruttonssit,heprttnagnienbty,yeenfesadtrahyod,bnscntapaeolupki,ireapiececsocost,luosaieetcgwareq,tepaiuseetaithny,fhcsedeenidhgvga,
otetriniyahrwmns,gogahetalsodtnss,napitilvenpdanso,nsesitfnylataegy,ieanetaerdlrxltt,irisrttweuelppmf,ebrboasovmeropec,eddttopolsoclbis,syrwdagoherenhtd,ttegjlebreddmhti,
eoomatgetianclre,raesqeabohirptom,thtdoeterreasscn,ifarsmfdcleastes,olrsscretoorudhx,rdsnetmiassebpua,isznaainnirtesrs,awssetmirsedbnfn,rcwnelichdamsomt,uhloredackoaruse,
etiroasnhlcpetnt,npllsezewdkatoes,trraoeefsdluudcp,etfeehsdadsslcla,pekcndcrriuftatc,egsesaahgrfioikt,nleraoeulotlmuhs,wiypgnprimielaot,taothlnddseroxhi,risietnnviseeoon,
nitosserdstcrfne,ttllreetswaynaha,elldhastrueiritk,spamettsbnpdtele,eaiptsnifcetoadi,qfoirirtesontona,asecllarlohsduei,eptifotarjreaeoc,taecerlhndazvcur,gtalhesxonoedrut,
osdimrakemclrued,iebxcatlosistlme,whenrllelevryiny,athifrsxsbrenotp,mrrnalouracksiam,tuttoihlrnrrfeke,rnwiapasdpocstrn,mntdecieudhamioi,appnlsxadehiaruh,daltrcpeoeioagqi', ',')) with ordinality t(w, n)
on conflict (id) do update set b = excluded.b;

notify pgrst, 'reload schema';
