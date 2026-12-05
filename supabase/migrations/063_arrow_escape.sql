begin;
-- Freeze any older month before replacing the current game's hall slot.
select private.close_game_hall_months();

create function private.arrow_candidate() returns jsonb language plpgsql volatile set search_path='' as $$
declare occupied integer[]:=array_fill(-1,array[144]);arrows jsonb:='[]';path integer[];choices integer[];masks bigint[]:=array_fill(0::bigint,array[24]);depths integer[]:=array_fill(0,array[24]);
 id integer;trial integer;k integer;head integer;prev integer;dir integer;dx integer;dy integer;hx integer;hy integer;x integer;y integer;nx integer;ny integer;c integer;target integer;owner integer;found_path boolean;clear_path boolean;
 cells_count integer:=0;free_count integer:=0;edge_count integer:=0;turn_count integer:=0;max_depth integer:=1;mask bigint;arr jsonb;a integer;b integer;z integer;
begin
 for id in 0..23 loop
  found_path:=false;
  for trial in 1..256 loop
   head:=floor(random()*144)::integer;dir:=floor(random()*4)::integer;dx:=case dir when 1 then 1 when 3 then -1 else 0 end;dy:=case dir when 0 then -1 when 2 then 1 else 0 end;hx:=head%12;hy:=head/12;
   if occupied[head+1]>=0 then continue;end if;
   clear_path:=true;x:=hx+dx;y:=hy+dy;
   while x between 0 and 11 and y between 0 and 11 loop
    if occupied[y*12+x+1]>=0 then clear_path:=false;exit;end if;x:=x+dx;y:=y+dy;
   end loop;
   if not clear_path then continue;end if;
   x:=hx-dx;y:=hy-dy;if x not between 0 and 11 or y not between 0 and 11 or occupied[y*12+x+1]>=0 then continue;end if;
   path:=array[head,y*12+x];target:=3+floor(random()*4)::integer;
   while cardinality(path)<target loop
    choices:='{}';
    for k in 0..3 loop
     nx:=x+case k when 1 then 1 when 3 then -1 else 0 end;ny:=y+case k when 0 then -1 when 2 then 1 else 0 end;c:=ny*12+nx;
     if nx between 0 and 11 and ny between 0 and 11 and occupied[c+1]<0 and not(c=any(path)) and not(dx<>0 and ny=hy and (nx-hx)*dx>0) and not(dy<>0 and nx=hx and (ny-hy)*dy>0) then choices:=array_append(choices,c);end if;
    end loop;
    if cardinality(choices)=0 then exit;end if;c:=choices[1+floor(random()*cardinality(choices))::integer];path:=array_append(path,c);x:=c%12;y:=c/12;
   end loop;
   if cardinality(path)>=3 then select array_agg(v order by ord desc) into path from unnest(path) with ordinality t(v,ord);found_path:=true;exit;end if;
  end loop;
  if not found_path then return null;end if;
  arrows:=arrows||jsonb_build_array(jsonb_build_object('id',id,'cells',to_jsonb(path)));cells_count:=cells_count+cardinality(path);
  foreach c in array path loop occupied[c+1]:=id;end loop;
  for k in 3..cardinality(path) loop a:=path[k-2];b:=path[k-1];z:=path[k];if b%12-a%12<>z%12-b%12 or b/12-a/12<>z/12-b/12 then turn_count:=turn_count+1;end if;end loop;
 end loop;
 for id in reverse 23..0 loop
  arr:=arrows->id->'cells';head:=(arr->>-1)::integer;prev:=(arr->>-2)::integer;dx:=head%12-prev%12;dy:=head/12-prev/12;x:=head%12+dx;y:=head/12+dy;mask:=0;depths[id+1]:=1;
  while x between 0 and 11 and y between 0 and 11 loop
   owner:=occupied[y*12+x+1];
   if owner>=0 then
    if owner<=id then return null;end if;
    if(mask&(1::bigint<<owner))=0 then edge_count:=edge_count+1;mask:=mask|(1::bigint<<owner);end if;
    depths[id+1]:=greatest(depths[id+1],1+depths[owner+1]);
   end if;
   x:=x+dx;y:=y+dy;
  end loop;
  masks[id+1]:=mask;if mask=0 then free_count:=free_count+1;end if;max_depth:=greatest(max_depth,depths[id+1]);
 end loop;
 return jsonb_build_object('board',jsonb_build_object('version',1,'width',12,'height',12,'arrows',arrows),'blockers',to_jsonb(masks),'metrics',jsonb_build_object('cells',cells_count,'free',free_count,'depth',max_depth,'edges',edge_count,'turns',turn_count));
end;$$;
create function private.make_arrow_puzzle() returns jsonb language plpgsql volatile set search_path='' as $$
declare p jsonb;m jsonb;i integer;
begin
 for i in 1..512 loop
  p:=private.arrow_candidate();if p is null then continue;end if;m:=p->'metrics';
  if(m->>'cells')::integer between 96 and 112 and(m->>'free')::integer between 7 and 10 and(m->>'depth')::integer between 4 and 6 and(m->>'edges')::integer between 23 and 32 and(m->>'turns')::integer between 28 and 42 then return p;end if;
 end loop;
 raise exception 'Could not prepare puzzle';
end;$$;
revoke all on function private.arrow_candidate(),private.make_arrow_puzzle() from public,anon,authenticated,service_role;

create table private.arrow_runs(
 id uuid primary key default gen_random_uuid(),user_id uuid not null references public.profiles(id) on delete cascade,
 board jsonb not null,blockers bigint[] not null check(cardinality(blockers)=24),started_at timestamptz not null default now(),finished_at timestamptz,
 elapsed_ms integer check(elapsed_ms between 1 and 86400000)
);
create index arrow_runs_user_time on private.arrow_runs(user_id,started_at desc);
alter table private.arrow_runs enable row level security;
revoke all on private.arrow_runs from public,anon,authenticated,service_role;
create table private.arrow_bests(
 user_id uuid primary key references public.profiles(id) on delete cascade,run_id uuid not null references private.arrow_runs(id) on delete cascade,
 elapsed_ms integer not null check(elapsed_ms between 1 and 86400000),rank_month date not null check(extract(day from rank_month)=1),achieved_at timestamptz not null default now()
);
create index arrow_bests_month_time on private.arrow_bests(rank_month,elapsed_ms,achieved_at,user_id);
alter table private.arrow_bests enable row level security;
revoke all on private.arrow_bests from public,anon,authenticated,service_role;

create function public.begin_arrow_run() returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());p jsonb;r private.arrow_runs;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 perform pg_advisory_xact_lock(hashtextextended('arrow:'||actor::text,0));
 if(select count(*) from private.arrow_runs where user_id=actor and started_at>now()-interval '1 minute')>=20 then raise exception 'Too many game starts';end if;
 p:=private.make_arrow_puzzle();
 insert into private.arrow_runs(user_id,board,blockers) values(actor,p->'board',array(select value::text::bigint from jsonb_array_elements(p->'blockers'))) returning * into r;
 return jsonb_build_object('id',r.id,'board',r.board);
end;$$;
create function public.complete_arrow_run(p_run uuid,p_result jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.arrow_runs;month_key date:=date_trunc('month',now() at time zone 'Asia/Seoul')::date;v numeric;ms integer;item jsonb;id integer;at_ms integer;last_ms integer:=-60;remaining bigint:=(1::bigint<<24)-1;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into r from private.arrow_runs where arrow_runs.id=p_run and user_id=actor for update;if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('elapsedMs',r.elapsed_ms);end if;
 if r.started_at<now()-interval '24 hours' or jsonb_typeof(p_result) is distinct from 'object' then raise exception 'Invalid result';end if;
 if(select count(*) from jsonb_object_keys(p_result))<>3 or p_result->'version' is distinct from '1'::jsonb or jsonb_typeof(p_result->'elapsedMs') is distinct from 'number' or jsonb_typeof(p_result->'order') is distinct from 'array' then raise exception 'Invalid result';end if;
 v:=(p_result->>'elapsedMs')::numeric;if v<1380 or v>86400000 or v<>trunc(v) or mod(v,10)<>0 then raise exception 'Invalid time';end if;ms:=v::integer;
 if ms>extract(epoch from now()-r.started_at)*1000+2000 or jsonb_array_length(p_result->'order')<>24 then raise exception 'Invalid result';end if;
 for item in select value from jsonb_array_elements(p_result->'order') loop
  if jsonb_typeof(item) is distinct from 'object' then raise exception 'Invalid move';end if;
  if(select count(*) from jsonb_object_keys(item))<>2 or jsonb_typeof(item->'id') is distinct from 'number' or jsonb_typeof(item->'atMs') is distinct from 'number' then raise exception 'Invalid move';end if;
  v:=(item->>'id')::numeric;if v<0 or v>23 or v<>trunc(v) then raise exception 'Invalid move';end if;id:=v::integer;
  v:=(item->>'atMs')::numeric;if v<0 or v>ms or v<>trunc(v) then raise exception 'Invalid move';end if;at_ms:=v::integer;
  if at_ms<last_ms+60 or (remaining&(1::bigint<<id))=0 or(r.blockers[id+1]&remaining)<>0 then raise exception 'Invalid move';end if;
  remaining := remaining & ~(1::bigint << id);last_ms:=at_ms;
 end loop;
 if remaining<>0 or ms-last_ms>100 then raise exception 'Invalid result';end if;
 update private.arrow_runs set elapsed_ms=ms,finished_at=now() where arrow_runs.id=r.id;
 insert into private.arrow_bests as b(user_id,run_id,elapsed_ms,rank_month) values(actor,r.id,ms,month_key)
 on conflict(user_id) do update set run_id=excluded.run_id,elapsed_ms=excluded.elapsed_ms,rank_month=excluded.rank_month,achieved_at=now()
 where excluded.rank_month<>b.rank_month or excluded.elapsed_ms<b.elapsed_ms;
 return jsonb_build_object('elapsedMs',ms);
end;$$;
create function public.get_arrow_leaderboard() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());month_key date:=date_trunc('month',now() at time zone 'Asia/Seoul')::date;entries jsonb;best jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select jsonb_agg(jsonb_build_object('userId',t.user_id,'name',t.nickname,'elapsedMs',t.elapsed_ms,'at',floor(extract(epoch from t.achieved_at)*1000)) order by t.elapsed_ms,t.achieved_at,t.user_id) into entries
 from(select b.*,p.nickname from private.arrow_bests b join public.profiles p on p.id=b.user_id where b.rank_month=month_key and private.member_approved(b.user_id) order by b.elapsed_ms,b.achieved_at,b.user_id limit 30)t;
 select jsonb_build_object('elapsedMs',elapsed_ms) into best from private.arrow_bests where user_id=actor and rank_month=month_key;
 return jsonb_build_object('entries',coalesce(entries,'[]'::jsonb),'personalBest',best,'month',month_key,'serverNow',floor(extract(epoch from now())*1000),'resetsAt',floor(extract(epoch from ((month_key+interval '1 month') at time zone 'Asia/Seoul'))*1000));
end;$$;
revoke all on function public.begin_arrow_run(),public.complete_arrow_run(uuid,jsonb),public.get_arrow_leaderboard() from public,anon,authenticated,service_role;
grant execute on function public.begin_arrow_run(),public.complete_arrow_run(uuid,jsonb),public.get_arrow_leaderboard() to authenticated;

alter table private.game_hall_podium drop constraint game_hall_podium_game_check;
alter table private.game_hall_podium add constraint game_hall_podium_game_check check(game in('baseball','2048','solitaire','snake','stack','arrow'));
alter table private.game_hall_records drop constraint game_hall_records_game_check;
alter table private.game_hall_records add constraint game_hall_records_game_check check(game in('baseball','2048','solitaire','snake','stack','arrow'));
create or replace function private.game_hall_rows(p_month date) returns table(game text,user_id uuid,name text,score integer,elapsed_ms integer,achieved_at timestamptz,month date,details jsonb)
language sql stable security definer set search_path='' as $$
 select 'baseball'::text,b.user_id,p.nickname,b.score,null::integer,b.achieved_at,b.rank_month,jsonb_build_object('maxLevel',b.max_level)
 from private.baseball_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id)
 union all select '2048',b.user_id,p.nickname,b.score,null::integer,b.achieved_at,b.rank_month,jsonb_build_object('maxTile',b.max_tile)
 from private.game2048_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id)
 union all select 'solitaire',b.user_id,p.nickname,b.score,b.elapsed_ms,b.achieved_at,b.rank_month,'{}'::jsonb
 from private.solitaire_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id)
 union all select 'snake',b.user_id,p.nickname,b.score,b.elapsed_ms,b.achieved_at,b.rank_month,'{}'::jsonb
 from private.snake_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id)
 union all select 'stack',b.user_id,p.nickname,b.score,b.elapsed_ms,b.achieved_at,b.rank_month,jsonb_build_object('floors',b.floors)
 from private.stack_bests b join public.profiles p on p.id=b.user_id where b.rank_month<date '2026-12-01' and(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id)
 union all select 'arrow',b.user_id,p.nickname,0,b.elapsed_ms,b.achieved_at,b.rank_month,'{}'::jsonb
 from private.arrow_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id);
$$;
create function private.arrow_after_best() returns trigger language plpgsql security definer set search_path='' as $$
declare member_name text;
begin
 select nickname into member_name from public.profiles where id=new.user_id;
 if member_name is not null and private.member_approved(new.user_id) then perform private.remember_game_hall_record('arrow',new.user_id,member_name,0,new.elapsed_ms,new.achieved_at,new.rank_month,'{}'::jsonb);end if;return new;
end;$$;
revoke all on function private.arrow_after_best() from public,anon,authenticated,service_role;
create trigger game_hall_before_change before insert or update or delete on private.arrow_bests for each row execute function private.game_hall_before_change();
create trigger game_hall_after_best after insert or update on private.arrow_bests for each row execute function private.arrow_after_best();
create function private.reset_arrow_monthly() returns jsonb language plpgsql security definer set search_path='' as $$
declare month_key date:=date_trunc('month',now() at time zone 'Asia/Seoul')::date;removed_bests integer;removed_runs integer;
begin
 perform pg_advisory_xact_lock(hashtextextended('arrow-monthly-reset',0));perform private.close_game_hall_months();
 delete from private.arrow_bests where rank_month<month_key;get diagnostics removed_bests=row_count;
 delete from private.arrow_runs r where((r.finished_at is not null and r.finished_at<(month_key::timestamp at time zone 'Asia/Seoul')) or(r.finished_at is null and r.started_at<now()-interval '24 hours')) and not exists(select 1 from private.arrow_bests b where b.run_id=r.id);get diagnostics removed_runs=row_count;
 return jsonb_build_object('month',month_key,'rankingsRemoved',removed_bests,'runsRemoved',removed_runs);
end;$$;
revoke all on function private.reset_arrow_monthly() from public,anon,authenticated,service_role;
select cron.schedule('arrow-monthly-ranking-maintenance','0 15 * * *','select private.reset_arrow_monthly();');
-- Retire live Stack play. Historical podiums and records stay intact.
revoke all on function public.begin_stack_run(),public.complete_stack_run(uuid,jsonb),public.get_stack_leaderboard() from public,anon,authenticated,service_role;
select cron.alter_job(jobid,active:=false) from cron.job where jobname='stack-monthly-ranking-maintenance';
notify pgrst,'reload schema';
commit;
