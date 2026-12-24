begin;
create function private.tetris_award(n integer,spin integer,lvl integer,combo integer,b2b boolean) returns jsonb language plpgsql immutable set search_path='' as $$
declare base integer;difficult boolean;back boolean;c integer;attack integer;
begin
 if n not between 0 and 4 or spin not between 0 and 2 or(spin=1 and n>2)or(spin=2 and n>3)or lvl not between 1 and 20 then raise exception 'Invalid clear';end if;
 base:=case spin when 2 then(array[400,800,1200,1600])[n+1] when 1 then(array[100,200,400])[n+1] else(array[0,100,300,500,800])[n+1] end;
 difficult:=n>0 and(n=4 or spin>0);back:=difficult and b2b;c:=case when n>0 then combo+1 else -1 end;
 attack:=case when n=0 then 0 else(case spin when 2 then(array[0,2,4,6])[n+1]when 1 then(array[0,0,1])[n+1]else(array[0,0,1,2,4])[n+1]end)+case when back then 1 else 0 end+least(4,c/2)end;
 return jsonb_build_object('points',(base+case when back then base/2 else 0 end+case when n>0 then greatest(0,c)*50 else 0 end)*lvl,'combo',c,'b2b',case when n=0 then b2b else difficult end,'attack',attack);
end;$$;
create function private.tetris_summary(p jsonb) returns jsonb language plpgsql immutable set search_path='' as $$
declare e jsonb;a jsonb;k text;v numeric;n integer;spin integer;sc bigint:=0;ln integer:=0;c integer:=-1;b boolean:=false;pieces integer;
begin
 if jsonb_typeof(p) is distinct from 'object' or p->'version' is distinct from '1'::jsonb or jsonb_typeof(p->'events') is distinct from 'array' then raise exception 'Invalid result';end if;
 foreach k in array array['score','lines','pieces','soft','hard','elapsedMs']loop if jsonb_typeof(p->k) is distinct from 'number' then raise exception 'Invalid result';end if;v:=(p->>k)::numeric;if v<>trunc(v)or v<0 or v>2000000000 then raise exception 'Invalid result';end if;end loop;
 pieces:=(p->>'pieces')::integer;
 if pieces not between 1 and 10000 or jsonb_array_length(p->'events')<>pieces or(p->>'soft')::integer>pieces*44 or(p->>'hard')::integer>pieces*44 or(p->>'elapsedMs')::integer not between greatest(80,(pieces-1)*60)and 7200000 or coalesce(p->>'reason','')not in('blocked','topped','garbage','limit')then raise exception 'Invalid result';end if;
 for e in select value from jsonb_array_elements(p->'events')loop
  if jsonb_typeof(e)is distinct from 'array' or jsonb_array_length(e)<>2 or jsonb_typeof(e->0)is distinct from 'number' or jsonb_typeof(e->1)is distinct from 'number' or(e->>0)::numeric<>trunc((e->>0)::numeric)or(e->>1)::numeric<>trunc((e->>1)::numeric)then raise exception 'Invalid event';end if;
  n:=(e->>0)::integer;spin:=(e->>1)::integer;a:=private.tetris_award(n,spin,least(20,1+ln/10),c,b);sc:=sc+(a->>'points')::integer;ln:=ln+n;c:=(a->>'combo')::integer;b:=(a->>'b2b')::boolean;
 end loop;
 sc:=sc+(p->>'soft')::integer+2*(p->>'hard')::integer;if sc<>(p->>'score')::bigint or ln<>(p->>'lines')::integer then raise exception 'Invalid score';end if;
 return jsonb_build_object('score',sc,'lines',ln,'combo',c,'b2b',b);
end;$$;
revoke all on function private.tetris_award(integer,integer,integer,integer,boolean),private.tetris_summary(jsonb) from public,anon,authenticated,service_role;
create table private.tetris_runs(id uuid primary key default gen_random_uuid(),user_id uuid not null references public.profiles(id)on delete cascade,seed bigint not null check(seed between 0 and 4294967295),started_at timestamptz not null default now(),finished_at timestamptz,score integer check(score between 0 and 2000000000),lines integer check(lines between 0 and 40000),elapsed_ms integer check(elapsed_ms between 80 and 7200000));
create index tetris_runs_user_time on private.tetris_runs(user_id,started_at desc);
create table private.tetris_bests(user_id uuid primary key references public.profiles(id)on delete cascade,run_id uuid not null references private.tetris_runs(id)on delete cascade,score integer not null check(score>0),lines integer not null,elapsed_ms integer not null,rank_month date not null check(extract(day from rank_month)=1),achieved_at timestamptz not null default now());
create index tetris_bests_month on private.tetris_bests(rank_month,score desc,lines desc,elapsed_ms,achieved_at,user_id);
alter table private.tetris_runs enable row level security;alter table private.tetris_bests enable row level security;
revoke all on private.tetris_runs,private.tetris_bests from public,anon,authenticated,service_role;
create function public.begin_tetris_run()returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.tetris_runs;
begin if not private.member_approved(actor)then raise exception 'Approved member required';end if;perform pg_advisory_xact_lock(hashtextextended('tetris:'||actor::text,0));if(select count(*)from private.tetris_runs where user_id=actor and started_at>now()-interval '1 minute')>=20 then raise exception 'Too many game starts';end if;insert into private.tetris_runs(user_id,seed)values(actor,floor(random()*4294967296)::bigint)returning * into r;return jsonb_build_object('id',r.id,'seed',r.seed);end;$$;
create function public.complete_tetris_run(p_run uuid,p_result jsonb)returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.tetris_runs;result jsonb;month_key date:=date_trunc('month',now()at time zone 'Asia/Seoul')::date;ms integer;sc integer;ln integer;
begin
 if not private.member_approved(actor)then raise exception 'Approved member required';end if;select * into r from private.tetris_runs where id=p_run and user_id=actor for update;if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('score',r.score,'lines',r.lines,'elapsedMs',r.elapsed_ms);end if;
 if r.started_at<now()-interval '24 hours' then raise exception 'Game expired';end if;result:=private.tetris_summary(p_result);ms:=(p_result->>'elapsedMs')::integer;sc:=(result->>'score')::integer;ln:=(result->>'lines')::integer;
 if ms>extract(epoch from(now()-r.started_at))*1000+2000 then raise exception 'Invalid duration';end if;
 update private.tetris_runs set finished_at=now(),score=sc,lines=ln,elapsed_ms=ms where id=r.id;
 if sc>0 then insert into private.tetris_bests as b(user_id,run_id,score,lines,elapsed_ms,rank_month)values(actor,r.id,sc,ln,ms,month_key)on conflict(user_id)do update set run_id=excluded.run_id,score=excluded.score,lines=excluded.lines,elapsed_ms=excluded.elapsed_ms,rank_month=excluded.rank_month,achieved_at=now()where excluded.rank_month<>b.rank_month or(excluded.score,excluded.lines,-excluded.elapsed_ms)>(b.score,b.lines,-b.elapsed_ms);end if;
 return jsonb_build_object('score',sc,'lines',ln,'elapsedMs',ms);
end;$$;
create function public.get_tetris_leaderboard()returns jsonb language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());month_key date:=date_trunc('month',now()at time zone 'Asia/Seoul')::date;entries jsonb;best jsonb;
begin
 if not private.member_approved(actor)then raise exception 'Approved member required';end if;
 select jsonb_agg(jsonb_build_object('userId',t.user_id,'name',t.nickname,'score',t.score,'lines',t.lines,'elapsedMs',t.elapsed_ms,'at',floor(extract(epoch from t.achieved_at)*1000))order by t.score desc,t.lines desc,t.elapsed_ms,t.achieved_at,t.user_id)into entries from(select b.*,p.nickname from private.tetris_bests b join public.profiles p on p.id=b.user_id where b.rank_month=month_key and private.member_approved(b.user_id)order by b.score desc,b.lines desc,b.elapsed_ms,b.achieved_at,b.user_id limit 30)t;
 select jsonb_build_object('score',score,'lines',lines,'elapsedMs',elapsed_ms)into best from private.tetris_bests where user_id=actor and rank_month=month_key;
 return jsonb_build_object('entries',coalesce(entries,'[]'::jsonb),'personalBest',best,'serverNow',floor(extract(epoch from now())*1000),'resetsAt',floor(extract(epoch from((month_key+interval '1 month')at time zone 'Asia/Seoul'))*1000));
end;$$;
revoke all on function public.begin_tetris_run(),public.complete_tetris_run(uuid,jsonb),public.get_tetris_leaderboard()from public,anon,authenticated,service_role;
grant execute on function public.begin_tetris_run(),public.complete_tetris_run(uuid,jsonb),public.get_tetris_leaderboard()to authenticated;
alter table private.game_hall_podium drop constraint game_hall_podium_game_check;
alter table private.game_hall_podium add constraint game_hall_podium_game_check check(game in('baseball','2048','solitaire','snake','stack','arrow','arrow_cube','tetris'));
alter table private.game_hall_records drop constraint game_hall_records_game_check;
alter table private.game_hall_records add constraint game_hall_records_game_check check(game in('baseball','2048','solitaire','snake','stack','arrow','arrow_cube','tetris'));
create or replace function private.game_hall_floor(p_game text,p_details jsonb)returns integer language sql immutable set search_path='' as $$select case when p_game='stack'then coalesce((p_details->>'floors')::integer,0)when p_game='tetris'then coalesce((p_details->>'lines')::integer,0)else 0 end$$;
create or replace function private.game_hall_rows(p_month date)returns table(game text,user_id uuid,name text,score integer,elapsed_ms integer,achieved_at timestamptz,month date,details jsonb)language sql stable security definer set search_path='' as $$
 select 'baseball'::text,b.user_id,p.nickname,b.score,null::integer,b.achieved_at,b.rank_month,jsonb_build_object('maxLevel',b.max_level)from private.baseball_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month)and private.member_approved(b.user_id)
 union all select '2048',b.user_id,p.nickname,b.score,null::integer,b.achieved_at,b.rank_month,jsonb_build_object('maxTile',b.max_tile)from private.game2048_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month)and private.member_approved(b.user_id)
 union all select 'solitaire',b.user_id,p.nickname,b.score,b.elapsed_ms,b.achieved_at,b.rank_month,'{}'::jsonb from private.solitaire_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month)and private.member_approved(b.user_id)
 union all select 'snake',b.user_id,p.nickname,b.score,b.elapsed_ms,b.achieved_at,b.rank_month,'{}'::jsonb from private.snake_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month)and private.member_approved(b.user_id)
 union all select 'stack',b.user_id,p.nickname,b.score,b.elapsed_ms,b.achieved_at,b.rank_month,jsonb_build_object('floors',b.floors)from private.stack_bests b join public.profiles p on p.id=b.user_id where b.rank_month<date '2026-12-01'and(p_month is null or b.rank_month=p_month)and private.member_approved(b.user_id)
 union all select 'arrow_cube',b.user_id,p.nickname,0,b.elapsed_ms,b.achieved_at,b.rank_month,'{}'::jsonb from private.arrow_cube_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month)and private.member_approved(b.user_id)
 union all select 'tetris',b.user_id,p.nickname,b.score,b.elapsed_ms,b.achieved_at,b.rank_month,jsonb_build_object('lines',b.lines)from private.tetris_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month)and private.member_approved(b.user_id);
$$;
create function private.tetris_after_best()returns trigger language plpgsql security definer set search_path='' as $$declare name text;begin select nickname into name from public.profiles where id=new.user_id;if name is not null and private.member_approved(new.user_id)then perform private.remember_game_hall_record('tetris',new.user_id,name,new.score,new.elapsed_ms,new.achieved_at,new.rank_month,jsonb_build_object('lines',new.lines));end if;return new;end;$$;
revoke all on function private.tetris_after_best()from public,anon,authenticated,service_role;
create trigger game_hall_before_change before insert or update or delete on private.tetris_bests for each row execute function private.game_hall_before_change();
create trigger game_hall_after_best after insert or update on private.tetris_bests for each row execute function private.tetris_after_best();
create function private.reset_tetris_monthly()returns void language plpgsql security definer set search_path='' as $$declare month_key date:=date_trunc('month',now()at time zone 'Asia/Seoul')::date;begin perform pg_advisory_xact_lock(hashtextextended('tetris-monthly-reset',0));perform private.close_game_hall_months();delete from private.tetris_bests where rank_month<month_key;delete from private.tetris_runs r where((r.finished_at is not null and r.finished_at<(month_key::timestamp at time zone 'Asia/Seoul'))or(r.finished_at is null and r.started_at<now()-interval '24 hours'))and not exists(select 1 from private.tetris_bests b where b.run_id=r.id);end;$$;
revoke all on function private.reset_tetris_monthly()from public,anon,authenticated,service_role;
select cron.schedule('tetris-monthly-ranking-maintenance','0 15 * * *','select private.reset_tetris_monthly();');
notify pgrst,'reload schema';
commit;
