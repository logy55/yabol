begin;
create table private.tetris_rooms(id uuid primary key default gen_random_uuid(),host_id uuid not null references public.profiles(id),title text not null check(length(title)between 1 and 40),capacity integer not null check(capacity between 2 and 4),phase text not null default 'waiting'check(phase in('waiting','countdown','playing','finished','closed')),seed bigint not null default floor(random()*4294967296)::bigint,starts_at timestamptz,round integer not null default 1,created_at timestamptz not null default now(),updated_at timestamptz not null default now());
create table private.tetris_players(room_id uuid not null references private.tetris_rooms(id)on delete cascade,user_id uuid not null references public.profiles(id)on delete cascade,ready boolean not null default false,present boolean not null default true,eliminated boolean not null default false,place integer,score integer not null default 0,lines integer not null default 0,pieces integer not null default 0,combo integer not null default -1,b2b boolean not null default false,soft integer not null default 0,hard integer not null default 0,pending integer[]not null default '{}',preview jsonb,last_reply jsonb,last_seen timestamptz not null default now(),joined_at timestamptz not null default now(),primary key(room_id,user_id));
create index tetris_players_user on private.tetris_players(user_id,room_id);create index tetris_rooms_list on private.tetris_rooms(phase,updated_at desc);
alter table private.tetris_rooms enable row level security;alter table private.tetris_players enable row level security;revoke all on private.tetris_rooms,private.tetris_players from public,anon,authenticated,service_role;
create function private.tetris_preview_valid(p jsonb)returns boolean language plpgsql immutable set search_path='' as $$declare row jsonb;cell jsonb;begin
 if jsonb_typeof(p)is distinct from 'object'or jsonb_typeof(p->'board')is distinct from 'array'or jsonb_array_length(p->'board')<>22 then return false;end if;
 for row in select value from jsonb_array_elements(p->'board')loop if jsonb_typeof(row)is distinct from 'array'or jsonb_array_length(row)<>10 then return false;end if;for cell in select value from jsonb_array_elements(row)loop if jsonb_typeof(cell)is distinct from 'number'or cell::text !~'^[0-8]$'then return false;end if;end loop;end loop;
 if p->'active' is not null and p->'active'<>'null'::jsonb then if coalesce(p#>>'{active,type}','')not in('I','J','L','O','S','T','Z')or coalesce(p#>>'{active,r}','')!~'^[0-3]$'or coalesce(p#>>'{active,x}','')!~'^-?[0-9]{1,2}$'or coalesce(p#>>'{active,y}','')!~'^-?[0-9]{1,2}$'then return false;end if;if(p#>>'{active,x}')::integer not between -4 and 10 or(p#>>'{active,y}')::integer not between -4 and 22 then return false;end if;end if;return true;
exception when others then return false;end;$$;
create function private.tetris_tick(p_room uuid)returns void language plpgsql security definer set search_path='' as $$declare r private.tetris_rooms;p record;alive integer;begin
 select * into r from private.tetris_rooms where id=p_room for update;if not found then return;end if;
 if r.phase='countdown'and now()>=r.starts_at then update private.tetris_rooms set phase='playing',updated_at=now()where id=r.id;r.phase:='playing';end if;
 if r.phase='playing'then
  for p in select * from private.tetris_players where room_id=r.id and not eliminated and last_seen<now()-interval '20 seconds'order by last_seen,user_id loop select count(*)into alive from private.tetris_players where room_id=r.id and not eliminated;if alive<=1 then exit;end if;update private.tetris_players set eliminated=true,place=alive where room_id=r.id and user_id=p.user_id;end loop;
  select count(*)into alive from private.tetris_players where room_id=r.id and not eliminated;
  if alive<=1 then update private.tetris_players set place=1 where room_id=r.id and not eliminated;update private.tetris_rooms set phase='finished',updated_at=now()where id=r.id;end if;
 end if;
end;$$;
create function private.tetris_room_json(p_room uuid)returns jsonb language sql stable security definer set search_path='' as $$
select jsonb_build_object('id',r.id,'title',r.title,'capacity',r.capacity,'hostId',r.host_id,'phase',r.phase,'seed',r.seed,'round',r.round,'startsAt',case when r.starts_at is null then null else floor(extract(epoch from r.starts_at)*1000)end,'serverNow',floor(extract(epoch from now())*1000),'players',coalesce((select jsonb_agg(jsonb_build_object('id',p.user_id,'name',f.nickname,'ready',p.ready,'present',p.present,'eliminated',p.eliminated,'place',p.place,'score',p.score,'lines',p.lines,'pieces',p.pieces,'incoming',cardinality(p.pending),'preview',p.preview)order by p.joined_at,p.user_id)from private.tetris_players p join public.profiles f on f.id=p.user_id where p.room_id=r.id),'[]'::jsonb))from private.tetris_rooms r where r.id=p_room;
$$;
create function public.tetris_room_action(p_action text,p_room uuid default null,p_data jsonb default '{}')returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.tetris_rooms;p private.tetris_players;target uuid;n integer;capacity integer;name text;payload jsonb;alive integer;join_count integer;
begin
 if not private.member_approved(actor)then raise exception 'Approved member required';end if;if jsonb_typeof(p_data)is distinct from 'object'then raise exception 'Invalid request';end if;
 if p_action='list'then
  return coalesce((select jsonb_agg(jsonb_build_object('id',t.id,'title',t.title,'capacity',t.capacity,'count',t.count,'hostName',t.nickname)order by t.created_at desc)from(select rr.*,f.nickname,(select count(*)from private.tetris_players pp where pp.room_id=rr.id and pp.present)count from private.tetris_rooms rr join public.profiles f on f.id=rr.host_id where rr.phase='waiting'and rr.updated_at>now()-interval '30 minutes'and exists(select 1 from private.tetris_players pp where pp.room_id=rr.id and pp.present and pp.last_seen>now()-interval '40 seconds')order by rr.created_at desc limit 50)t),'[]'::jsonb);
 end if;
 if p_action='create'then
  perform pg_advisory_xact_lock(hashtextextended('tetris-room-user:'||actor::text,0));
  select rr.*into r from private.tetris_rooms rr join private.tetris_players pp on pp.room_id=rr.id where pp.user_id=actor and pp.present and pp.last_seen>now()-interval '40 seconds'and rr.phase<>'closed'order by rr.created_at desc limit 1;if found then return private.tetris_room_json(r.id);end if;
  if(select count(*)from private.tetris_rooms where host_id=actor and created_at>now()-interval '1 minute')>=10 then raise exception 'Room creation limit';end if;
  if coalesce(p_data->>'capacity','')!~'^[2-4]$'then raise exception 'Invalid capacity';end if;capacity:=(p_data->>'capacity')::integer;select nickname into name from public.profiles where id=actor;name:=coalesce(nullif(trim(p_data->>'title'),''),name||'님의 대기방');if length(name)>40 then raise exception 'Invalid title';end if;
  insert into private.tetris_rooms(host_id,title,capacity)values(actor,name,capacity)returning *into r;insert into private.tetris_players(room_id,user_id)values(r.id,actor);return private.tetris_room_json(r.id);
 end if;
 select *into r from private.tetris_rooms where id=p_room for update;if not found or r.phase='closed'then raise exception 'Room not found';end if;
 perform private.tetris_tick(r.id);select *into r from private.tetris_rooms where id=p_room;select *into p from private.tetris_players where room_id=r.id and user_id=actor;
 if p_action='join'then
  if p.present then update private.tetris_players set last_seen=now()where room_id=r.id and user_id=actor;return private.tetris_room_json(r.id);end if;
  if r.phase<>'waiting'then raise exception 'Game already starting';end if;
  if exists(select 1 from private.tetris_players q join private.tetris_rooms t on t.id=q.room_id where q.user_id=actor and q.room_id<>r.id and q.present and q.last_seen>now()-interval '40 seconds'and t.phase<>'closed')then raise exception 'Already in room';end if;
  delete from private.tetris_players where room_id=r.id and last_seen<now()-interval '60 seconds';select count(*)into n from private.tetris_players where room_id=r.id and present;if n>=r.capacity then raise exception 'Room full';end if;
  insert into private.tetris_players(room_id,user_id)values(r.id,actor)on conflict(room_id,user_id)do update set present=true,ready=false,eliminated=false,place=null,score=0,lines=0,pieces=0,combo=-1,b2b=false,pending='{}',preview=null,last_seen=now(),joined_at=now();
  if not exists(select 1 from private.tetris_players where room_id=r.id and user_id=r.host_id and present)then update private.tetris_rooms set host_id=actor where id=r.id;end if;
 elsif p.user_id is null or not p.present then raise exception 'Room membership required';
 elsif p_action='get'then
  if p_data?'preview'and r.phase='playing'and not p.eliminated then if not private.tetris_preview_valid(p_data->'preview')then raise exception 'Invalid preview';end if;update private.tetris_players set preview=p_data->'preview'where room_id=r.id and user_id=actor;end if;
  update private.tetris_players set last_seen=now()where room_id=r.id and user_id=actor;
 elsif p_action='ready'then
  if r.phase not in('waiting','countdown')or jsonb_typeof(p_data->'ready')is distinct from 'boolean'then raise exception 'Game already starting';end if;
  update private.tetris_players set ready=(p_data->>'ready')::boolean,last_seen=now()where room_id=r.id and user_id=actor;
  if not(p_data->>'ready')::boolean then update private.tetris_rooms set phase='waiting',starts_at=null where id=r.id;
  else select count(*),count(*)filter(where ready)into n,join_count from private.tetris_players where room_id=r.id and present;if n>=2 and n=join_count and r.phase='waiting'then update private.tetris_rooms set phase='countdown',starts_at=now()+interval '5 seconds',seed=floor(random()*4294967296)::bigint where id=r.id;end if;end if;
 elsif p_action='kick'then
  if actor<>r.host_id then raise exception 'Host required';end if;if r.phase not in('waiting','countdown')then raise exception 'Game already starting';end if;target:=(p_data->>'userId')::uuid;if target=actor then raise exception 'Cannot kick host';end if;delete from private.tetris_players where room_id=r.id and user_id=target;update private.tetris_players set ready=false where room_id=r.id;update private.tetris_rooms set phase='waiting',starts_at=null where id=r.id;
 elsif p_action='eliminate'then
  if r.phase='playing'and not p.eliminated then select count(*)into alive from private.tetris_players where room_id=r.id and not eliminated;update private.tetris_players set eliminated=true,place=alive,last_seen=now()where room_id=r.id and user_id=actor;perform private.tetris_tick(r.id);end if;
 elsif p_action='leave'then
  if r.phase in('waiting','countdown')and p.ready then raise exception 'Cancel readiness before leaving';end if;
  if r.phase='playing'then select count(*)into alive from private.tetris_players where room_id=r.id and not eliminated;update private.tetris_players set present=false,eliminated=true,place=coalesce(place,alive)where room_id=r.id and user_id=actor;perform private.tetris_tick(r.id);else delete from private.tetris_players where room_id=r.id and user_id=actor;end if;
  select count(*)into n from private.tetris_players where room_id=r.id and present;if n=0 then update private.tetris_rooms set phase='closed'where id=r.id;elsif actor=r.host_id then update private.tetris_rooms set host_id=(select user_id from private.tetris_players where room_id=r.id and present order by joined_at,user_id limit 1)where id=r.id;end if;
  return jsonb_build_object('left',true);
 elsif p_action='reset'then
  if actor<>r.host_id then raise exception 'Host required';end if;if r.phase<>'finished'then raise exception 'Game not finished';end if;
  delete from private.tetris_players where room_id=r.id and not present;update private.tetris_players set ready=false,eliminated=false,place=null,score=0,lines=0,pieces=0,combo=-1,b2b=false,soft=0,hard=0,pending='{}',preview=null,last_reply=null,last_seen=now()where room_id=r.id;update private.tetris_rooms set phase='waiting',starts_at=null,round=round+1 where id=r.id;
 else raise exception 'Unknown action';end if;
 update private.tetris_rooms set updated_at=now()where id=r.id;return private.tetris_room_json(r.id);
end;$$;
create function public.submit_tetris_lock(p_room uuid,p_round integer,p_delta jsonb)returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.tetris_rooms;p private.tetris_players;k text;v numeric;n integer;spin integer;seq integer;soft_delta integer;hard_delta integer;a jsonb;sc integer;ln integer;attack integer;cancelled integer;holes integer[];target uuid;alive integer;reply jsonb;hole integer;
begin
 if not private.member_approved(actor)then raise exception 'Approved member required';end if;select *into r from private.tetris_rooms where id=p_room for update;if not found then raise exception 'Room not found';end if;perform private.tetris_tick(r.id);select *into r from private.tetris_rooms where id=p_room;select *into p from private.tetris_players where room_id=r.id and user_id=actor for update;
 if p.user_id is null or not p.present then raise exception 'Room membership required';end if;if r.round<>p_round then raise exception 'Round changed';end if;
 foreach k in array array['seq','n','spin','soft','hard']loop if jsonb_typeof(p_delta->k)is distinct from 'number'then raise exception 'Invalid lock';end if;v:=(p_delta->>k)::numeric;if v<0 or v>10000 or v<>trunc(v)then raise exception 'Invalid lock';end if;end loop;
 seq:=(p_delta->>'seq')::integer;if seq=p.pieces and p.last_reply is not null then return p.last_reply;end if;
 if r.phase<>'playing'or p.eliminated then return jsonb_build_object('garbage','[]'::jsonb,'room',private.tetris_room_json(r.id));end if;
 if seq<>p.pieces+1 or seq>10000 or seq>extract(epoch from(now()-r.starts_at))*1000/80+2 then raise exception 'Invalid lock sequence';end if;
 if not private.tetris_preview_valid(p_delta->'preview')or jsonb_typeof(p_delta->'over')is distinct from 'boolean'then raise exception 'Invalid lock preview';end if;
 n:=(p_delta->>'n')::integer;spin:=(p_delta->>'spin')::integer;soft_delta:=(p_delta->>'soft')::integer;hard_delta:=(p_delta->>'hard')::integer;if soft_delta>44 or hard_delta>44 then raise exception 'Invalid drop distance';end if;
 a:=private.tetris_award(n,spin,least(20,1+p.lines/10),p.combo,p.b2b);sc:=p.score+(a->>'points')::integer+soft_delta+2*hard_delta;ln:=p.lines+n;
 if coalesce(p_delta#>>'{preview,score}','')<>sc::text or coalesce(p_delta#>>'{preview,lines}','')<>ln::text then raise exception 'Invalid lock score';end if;
 attack:=(a->>'attack')::integer;cancelled:=least(attack,cardinality(p.pending));attack:=attack-cancelled;p.pending:=coalesce(p.pending[cancelled+1:cardinality(p.pending)],'{}');holes:=coalesce(p.pending[1:12],'{}');p.pending:=coalesce(p.pending[13:cardinality(p.pending)],'{}');
 update private.tetris_players set score=sc,lines=ln,pieces=seq,combo=(a->>'combo')::integer,b2b=(a->>'b2b')::boolean,soft=tetris_players.soft+soft_delta,hard=tetris_players.hard+hard_delta,preview=p_delta->'preview',pending=p.pending,last_seen=now()where room_id=r.id and user_id=actor;
 if(p_delta->>'over')::boolean then select count(*)into alive from private.tetris_players where room_id=r.id and not eliminated;update private.tetris_players set eliminated=true,place=alive where room_id=r.id and user_id=actor;holes:='{}';
 elsif attack>0 then select user_id into target from private.tetris_players where room_id=r.id and user_id<>actor and not eliminated order by random()limit 1;if target is not null then hole:=floor(random()*10)::integer;update private.tetris_players set pending=(pending||array_fill(hole,array[attack]))[1:40]where room_id=r.id and user_id=target;end if;end if;
 perform private.tetris_tick(r.id);reply:=jsonb_build_object('garbage',to_jsonb(holes),'attack',attack,'target',target,'room',private.tetris_room_json(r.id));update private.tetris_players set last_reply=reply where room_id=r.id and user_id=actor;return reply;
end;$$;
revoke all on function private.tetris_preview_valid(jsonb),private.tetris_tick(uuid),private.tetris_room_json(uuid)from public,anon,authenticated,service_role;
revoke all on function public.tetris_room_action(text,uuid,jsonb),public.submit_tetris_lock(uuid,integer,jsonb)from public,anon,authenticated,service_role;
grant execute on function public.tetris_room_action(text,uuid,jsonb),public.submit_tetris_lock(uuid,integer,jsonb)to authenticated;
create function private.cleanup_tetris_rooms()returns void language plpgsql security definer set search_path='' as $$begin delete from private.tetris_rooms where updated_at<now()-interval '24 hours';end;$$;
revoke all on function private.cleanup_tetris_rooms()from public,anon,authenticated,service_role;
select cron.schedule('tetris-room-cleanup','10 15 * * *','select private.cleanup_tetris_rooms();');
notify pgrst,'reload schema';commit;
