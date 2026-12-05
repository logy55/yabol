begin;
-- Separate cube records from the earlier 24-arrow flat game; retain the old data.
select private.close_game_hall_months();
create function private.arrow_cube_candidate(p_count integer) returns jsonb language plpgsql volatile set search_path='' as $$
declare occupied integer[]:=array_fill(-1,array[225]);arrows jsonb:='[]';path integer[];choices integer[];masks bigint[]:=array_fill(0::bigint,array[p_count]);depths integer[]:=array_fill(0,array[p_count]);
 id integer;trial integer;k integer;head integer;prev integer;dir integer;dx integer;dy integer;hx integer;hy integer;x integer;y integer;nx integer;ny integer;c integer;target integer;owner integer;found_path boolean;clear_path boolean;
 cells_count integer:=0;free_count integer:=0;edge_count integer:=0;turn_count integer:=0;max_depth integer:=1;mask bigint;arr jsonb;a integer;b integer;z integer;best_path integer[];best_score double precision;candidate_score double precision;valid_count integer;j integer;old_ray jsonb;old_head integer;old_prev integer;jx integer;jy integer;dxx integer;dyy integer;old_free boolean;hit boolean;run_length integer;
begin
 for id in 0..(p_count-1) loop
  found_path:=false;best_path:=null;best_score:=-1;valid_count:=0;
  for trial in 1..256 loop
   head:=floor(random()*225)::integer;dir:=floor(random()*4)::integer;dx:=case dir when 1 then 1 when 3 then -1 else 0 end;dy:=case dir when 0 then -1 when 2 then 1 else 0 end;hx:=head%15;hy:=head/15;
   if occupied[head+1]>=0 then continue;end if;
   clear_path:=true;x:=hx+dx;y:=hy+dy;
   while x between 0 and 14 and y between 0 and 14 loop
    if occupied[y*15+x+1]>=0 then clear_path:=false;exit;end if;x:=x+dx;y:=y+dy;
   end loop;
   if not clear_path then continue;end if;
   x:=hx-dx;y:=hy-dy;if x not between 0 and 14 or y not between 0 and 14 or occupied[y*15+x+1]>=0 then continue;end if;
   path:=array[head,y*15+x];target:=4+floor(random()*5)::integer;
   while cardinality(path)<target loop
    choices:='{}';
    for k in 0..3 loop
     nx:=x+case k when 1 then 1 when 3 then -1 else 0 end;ny:=y+case k when 0 then -1 when 2 then 1 else 0 end;c:=ny*15+nx;
     if nx between 0 and 14 and ny between 0 and 14 and occupied[c+1]<0 and not(c=any(path)) and not(dx<>0 and ny=hy and (nx-hx)*dx>0) and not(dy<>0 and nx=hx and (ny-hy)*dy>0) then choices:=array_append(choices,c);end if;
    end loop;
    if cardinality(choices)=0 then exit;end if;c:=choices[1+floor(random()*cardinality(choices))::integer];path:=array_append(path,c);x:=c%15;y:=c/15;
   end loop;
   if cardinality(path)>=3 then
    run_length:=case when dx>0 then 14-hx when dx<0 then hx when dy>0 then 14-hy else hy end;candidate_score:=random()+least(run_length,3)*.75-case when run_length=0 then 4 else 0 end;
    for j in 0..(id-1) loop
     old_ray:=arrows->j->'cells';old_head:=(old_ray->>-1)::integer;old_prev:=(old_ray->>-2)::integer;dxx:=old_head%15-old_prev%15;dyy:=old_head/15-old_prev/15;jx:=old_head%15+dxx;jy:=old_head/15+dyy;old_free:=true;hit:=false;
     while jx between 0 and 14 and jy between 0 and 14 loop c:=jy*15+jx;if occupied[c+1]>=0 then old_free:=false;end if;if c=any(path) then hit:=true;end if;jx:=jx+dxx;jy:=jy+dyy;end loop;
     if hit then candidate_score:=candidate_score+case when old_free then 4 else 1 end;end if;
    end loop;
    valid_count:=valid_count+1;if candidate_score>best_score then best_score:=candidate_score;best_path:=path;end if;if valid_count>=12 then exit;end if;
   end if;
  end loop;
  if best_path is null then return null;end if;select array_agg(v order by ord desc) into path from unnest(best_path) with ordinality t(v,ord);
  arrows:=arrows||jsonb_build_array(jsonb_build_object('id',id,'cells',to_jsonb(path)));cells_count:=cells_count+cardinality(path);
  foreach c in array path loop occupied[c+1]:=id;end loop;
  for k in 3..cardinality(path) loop a:=path[k-2];b:=path[k-1];z:=path[k];if b%15-a%15<>z%15-b%15 or b/15-a/15<>z/15-b/15 then turn_count:=turn_count+1;end if;end loop;
 end loop;
 for id in reverse (p_count-1)..0 loop
  arr:=arrows->id->'cells';head:=(arr->>-1)::integer;prev:=(arr->>-2)::integer;dx:=head%15-prev%15;dy:=head/15-prev/15;x:=head%15+dx;y:=head/15+dy;mask:=0;depths[id+1]:=1;
  while x between 0 and 14 and y between 0 and 14 loop
   owner:=occupied[y*15+x+1];
   if owner>=0 then
    if owner<=id then return null;end if;
    if(mask&(1::bigint<<owner))=0 then edge_count:=edge_count+1;mask:=mask|(1::bigint<<owner);end if;
    depths[id+1]:=greatest(depths[id+1],1+depths[owner+1]);
   end if;
   x:=x+dx;y:=y+dy;
  end loop;
  masks[id+1]:=mask;if mask=0 then free_count:=free_count+1;end if;max_depth:=greatest(max_depth,depths[id+1]);
 end loop;
 return jsonb_build_object('board',jsonb_build_object('version',1,'width',15,'height',15,'arrows',arrows),'blockers',to_jsonb(masks),'metrics',jsonb_build_object('count',p_count,'cells',cells_count,'free',free_count,'depth',max_depth,'edges',edge_count,'turns',turn_count));
end;$$;
create function private.make_arrow_cube_face(p_count integer) returns jsonb language plpgsql volatile set search_path='' as $$
declare p jsonb;m jsonb;i integer;
begin
 for i in 1..512 loop
  p:=private.arrow_cube_candidate(p_count);if p is null then continue;end if;m:=p->'metrics';
  if(m->>'cells')::integer between 165 and 186 and(m->>'free')::integer between 5 and 8 and(m->>'depth')::integer between 8 and 16 and(m->>'edges')::integer between 50 and 85 and(m->>'turns')::integer between 60 and 95 then return p;end if;
 end loop;raise exception 'Could not prepare cube face';
end;$$;
create function private.make_arrow_cube_puzzle() returns jsonb language plpgsql volatile set search_path='' as $$
declare arrows jsonb:='[]';result_arrows jsonb:='[]';metrics jsonb:='[]';blockers jsonb:='[]';new_blockers jsonb:='[]';local_list jsonb;remapped jsonb;perm integer[]:=array(select generate_series(0,179));mapping integer[]:=array_fill(0,array[180]);face integer;i integer;j integer;offset_id integer:=0;tmp integer;p jsonb;a jsonb;mask bigint;
begin
 for face in 0..5 loop
  p:=private.make_arrow_cube_face(30);metrics:=metrics||jsonb_build_array(p->'metrics');
  for i in 0..29 loop
   a:=p->'board'->'arrows'->i;arrows:=arrows||jsonb_build_array(a||jsonb_build_object('id',offset_id+i,'face',face));mask:=(p->'blockers'->>i)::bigint;local_list:='[]';
   for j in 0..29 loop if(mask&(1::bigint<<j))<>0 then local_list:=local_list||to_jsonb(offset_id+j);end if;end loop;blockers:=blockers||jsonb_build_array(local_list);
  end loop;offset_id:=offset_id+30;
 end loop;
 for i in reverse 179..1 loop j:=floor(random()*(i+1))::integer;tmp:=perm[i+1];perm[i+1]:=perm[j+1];perm[j+1]:=tmp;end loop;
 for i in 0..179 loop mapping[perm[i+1]+1]:=i;end loop;
 for i in 0..179 loop
  result_arrows:=result_arrows||jsonb_build_array((arrows->perm[i+1])||jsonb_build_object('id',i));
  select coalesce(jsonb_agg(mapping[value::integer+1] order by mapping[value::integer+1]),'[]') into remapped from jsonb_array_elements_text(blockers->perm[i+1]);new_blockers:=new_blockers||jsonb_build_array(remapped);
 end loop;
 return jsonb_build_object('board',jsonb_build_object('version',2,'width',15,'height',15,'faces',6,'arrows',result_arrows),'blockers',new_blockers,'faces',metrics);
end;$$;
revoke all on function private.arrow_cube_candidate(integer),private.make_arrow_cube_face(integer),private.make_arrow_cube_puzzle() from public,anon,authenticated,service_role;
create table private.arrow_cube_runs(
 id uuid primary key default gen_random_uuid(),user_id uuid not null references public.profiles(id) on delete cascade,
 board jsonb not null,blockers jsonb not null check(jsonb_typeof(blockers)='array' and jsonb_array_length(blockers)=180),started_at timestamptz not null default now(),finished_at timestamptz,
 elapsed_ms integer check(elapsed_ms between 1 and 86400000)
);
create index arrow_cube_runs_user_time on private.arrow_cube_runs(user_id,started_at desc);
alter table private.arrow_cube_runs enable row level security;
revoke all on private.arrow_cube_runs from public,anon,authenticated,service_role;
create table private.arrow_cube_bests(
 user_id uuid primary key references public.profiles(id) on delete cascade,run_id uuid not null references private.arrow_cube_runs(id) on delete cascade,
 elapsed_ms integer not null check(elapsed_ms between 1 and 86400000),rank_month date not null check(extract(day from rank_month)=1),achieved_at timestamptz not null default now()
);
create index arrow_cube_bests_month_time on private.arrow_cube_bests(rank_month,elapsed_ms,achieved_at,user_id);
alter table private.arrow_cube_bests enable row level security;
revoke all on private.arrow_cube_bests from public,anon,authenticated,service_role;

create function public.begin_arrow_cube_run() returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());p jsonb;r private.arrow_cube_runs;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 perform pg_advisory_xact_lock(hashtextextended('arrow-cube:'||actor::text,0));
 if(select count(*) from private.arrow_cube_runs where user_id=actor and started_at>now()-interval '1 minute')>=20 then raise exception 'Too many game starts';end if;
 p:=private.make_arrow_cube_puzzle();
 insert into private.arrow_cube_runs(user_id,board,blockers) values(actor,p->'board',p->'blockers') returning * into r;
 return jsonb_build_object('id',r.id,'board',r.board);
end;$$;
create function public.complete_arrow_cube_run(p_run uuid,p_result jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.arrow_cube_runs;month_key date:=date_trunc('month',now() at time zone 'Asia/Seoul')::date;v numeric;ms integer;item jsonb;ev record;id integer;at_ms integer;last_ms integer:=-60;remaining boolean[]:=array_fill(true,array[180]);is_blocked boolean;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into r from private.arrow_cube_runs where arrow_cube_runs.id=p_run and user_id=actor for update;if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('elapsedMs',r.elapsed_ms);end if;
 if r.started_at<now()-interval '24 hours' or jsonb_typeof(p_result) is distinct from 'object' then raise exception 'Invalid result';end if;
 if(select count(*) from jsonb_object_keys(p_result))<>4 or p_result->'version' is distinct from '2'::jsonb or jsonb_typeof(p_result->'elapsedMs') is distinct from 'number' or jsonb_typeof(p_result->'order') is distinct from 'array' or jsonb_typeof(p_result->'mistakes') is distinct from 'array' then raise exception 'Invalid result';end if;
 v:=(p_result->>'elapsedMs')::numeric;if v<10740 or v>86400000 or v<>trunc(v) or mod(v,10)<>0 then raise exception 'Invalid time';end if;ms:=v::integer;
 if ms>extract(epoch from now()-r.started_at)*1000+2000 or jsonb_array_length(p_result->'order')<>180 or jsonb_array_length(p_result->'mistakes')>4 then raise exception 'Invalid result';end if;
 for item in select value from jsonb_array_elements((p_result->'order')||(p_result->'mistakes')) loop
  if jsonb_typeof(item) is distinct from 'object' then raise exception 'Invalid move';end if;
  if(select count(*) from jsonb_object_keys(item))<>2 or jsonb_typeof(item->'id') is distinct from 'number' or jsonb_typeof(item->'atMs') is distinct from 'number' then raise exception 'Invalid move';end if;
  v:=(item->>'id')::numeric;if v<0 or v>179 or v<>trunc(v) then raise exception 'Invalid move';end if;
  v:=(item->>'atMs')::numeric;if v<0 or v>ms or v<>trunc(v) then raise exception 'Invalid move';end if;
 end loop;
 for ev in select * from(select value as data,true as correct from jsonb_array_elements(p_result->'order') union all select value,false from jsonb_array_elements(p_result->'mistakes')) events order by(data->>'atMs')::integer loop
  id:=(ev.data->>'id')::integer;at_ms:=(ev.data->>'atMs')::integer;
  if at_ms<last_ms+60 or not remaining[id+1] then raise exception 'Invalid move';end if;
  select exists(select 1 from jsonb_array_elements_text(r.blockers->id) where remaining[value::integer+1]) into is_blocked;
  if ev.correct then if is_blocked then raise exception 'Invalid move';end if;remaining[id+1]:=false;
  elsif not is_blocked then raise exception 'Invalid mistake';end if;
  last_ms:=at_ms;
 end loop;
 if true=any(remaining) or ms-last_ms>100 then raise exception 'Invalid result';end if;
 update private.arrow_cube_runs set elapsed_ms=ms,finished_at=now() where arrow_cube_runs.id=r.id;
 insert into private.arrow_cube_bests as b(user_id,run_id,elapsed_ms,rank_month) values(actor,r.id,ms,month_key)
 on conflict(user_id) do update set run_id=excluded.run_id,elapsed_ms=excluded.elapsed_ms,rank_month=excluded.rank_month,achieved_at=now()
 where excluded.rank_month<>b.rank_month or excluded.elapsed_ms<b.elapsed_ms;
 return jsonb_build_object('elapsedMs',ms);
end;$$;
create or replace function public.get_arrow_leaderboard() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());month_key date:=date_trunc('month',now() at time zone 'Asia/Seoul')::date;entries jsonb;best jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select jsonb_agg(jsonb_build_object('userId',t.user_id,'name',t.nickname,'elapsedMs',t.elapsed_ms,'at',floor(extract(epoch from t.achieved_at)*1000)) order by t.elapsed_ms,t.achieved_at,t.user_id) into entries
 from(select b.*,p.nickname from private.arrow_cube_bests b join public.profiles p on p.id=b.user_id where b.rank_month=month_key and private.member_approved(b.user_id) order by b.elapsed_ms,b.achieved_at,b.user_id limit 30)t;
 select jsonb_build_object('elapsedMs',elapsed_ms) into best from private.arrow_cube_bests where user_id=actor and rank_month=month_key;
 return jsonb_build_object('entries',coalesce(entries,'[]'::jsonb),'personalBest',best,'month',month_key,'serverNow',floor(extract(epoch from now())*1000),'resetsAt',floor(extract(epoch from ((month_key+interval '1 month') at time zone 'Asia/Seoul'))*1000));
end;$$;
revoke all on function public.begin_arrow_cube_run(),public.complete_arrow_cube_run(uuid,jsonb),public.get_arrow_leaderboard() from public,anon,authenticated,service_role;
grant execute on function public.begin_arrow_cube_run(),public.complete_arrow_cube_run(uuid,jsonb),public.get_arrow_leaderboard() to authenticated;

alter table private.game_hall_podium drop constraint game_hall_podium_game_check;
alter table private.game_hall_podium add constraint game_hall_podium_game_check check(game in('baseball','2048','solitaire','snake','stack','arrow','arrow_cube'));
alter table private.game_hall_records drop constraint game_hall_records_game_check;
alter table private.game_hall_records add constraint game_hall_records_game_check check(game in('baseball','2048','solitaire','snake','stack','arrow','arrow_cube'));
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
 union all select 'arrow_cube',b.user_id,p.nickname,0,b.elapsed_ms,b.achieved_at,b.rank_month,'{}'::jsonb
 from private.arrow_cube_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id);
$$;
create function private.arrow_cube_after_best() returns trigger language plpgsql security definer set search_path='' as $$
declare member_name text;
begin
 select nickname into member_name from public.profiles where id=new.user_id;
 if member_name is not null and private.member_approved(new.user_id) then perform private.remember_game_hall_record('arrow_cube',new.user_id,member_name,0,new.elapsed_ms,new.achieved_at,new.rank_month,'{}'::jsonb);end if;return new;
end;$$;
revoke all on function private.arrow_cube_after_best() from public,anon,authenticated,service_role;
create trigger game_hall_before_change before insert or update or delete on private.arrow_cube_bests for each row execute function private.game_hall_before_change();
create trigger game_hall_after_best after insert or update on private.arrow_cube_bests for each row execute function private.arrow_cube_after_best();
create function private.reset_arrow_cube_monthly() returns jsonb language plpgsql security definer set search_path='' as $$
declare month_key date:=date_trunc('month',now() at time zone 'Asia/Seoul')::date;removed_bests integer;removed_runs integer;
begin
 perform pg_advisory_xact_lock(hashtextextended('arrow-cube-monthly-reset',0));perform private.close_game_hall_months();
 delete from private.arrow_cube_bests where rank_month<month_key;get diagnostics removed_bests=row_count;
 delete from private.arrow_cube_runs r where((r.finished_at is not null and r.finished_at<(month_key::timestamp at time zone 'Asia/Seoul')) or(r.finished_at is null and r.started_at<now()-interval '24 hours')) and not exists(select 1 from private.arrow_cube_bests b where b.run_id=r.id);get diagnostics removed_runs=row_count;
 return jsonb_build_object('month',month_key,'rankingsRemoved',removed_bests,'runsRemoved',removed_runs);
end;$$;
revoke all on function private.reset_arrow_cube_monthly() from public,anon,authenticated,service_role;
select cron.schedule('arrow-cube-monthly-ranking-maintenance','0 15 * * *','select private.reset_arrow_cube_monthly();');
revoke all on function public.begin_arrow_run() from public,anon,authenticated,service_role;
select cron.alter_job(jobid,active:=false) from cron.job where jobname='arrow-monthly-ranking-maintenance';
notify pgrst,'reload schema';
commit;
