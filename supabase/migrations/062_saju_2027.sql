begin;
-- Only coarse analysis summaries are accepted. Never accept a birth date, time or pillars.
create function private.saju_2027_summary_valid(p jsonb) returns boolean language plpgsql immutable set search_path='' as $$
declare k text;a text;x jsonb;n numeric;total numeric;max_value integer;
begin
 if p is null or jsonb_typeof(p) is distinct from 'object' or octet_length(p::text)>2048 then return false;end if;
 if (select count(*) from jsonb_object_keys(p))<>9 or exists(select 1 from jsonb_object_keys(p)t(k) where t.k not in('version','yin','counts','power','dayElement','monthSupport','roots','stemSupport','links')) then return false;end if;
 if p->'version' is distinct from '1'::jsonb or jsonb_typeof(p->'monthSupport') is distinct from 'boolean' then return false;end if;
 foreach k in array array['yin','dayElement','roots','stemSupport'] loop
  if jsonb_typeof(p->k) is distinct from 'number' then return false;end if;n:=(p->>k)::numeric;max_value:=case k when 'yin' then 8 when 'stemSupport' then 3 else 4 end;if n<0 or n>max_value or n<>trunc(n) then return false;end if;
 end loop;
 foreach a in array array['counts','power'] loop
  if jsonb_typeof(p->a) is distinct from 'array' then return false;end if;if jsonb_array_length(p->a)<>5 then return false;end if;total:=0;max_value:=case when a='counts' then 8 else 1000 end;
  for x in select value from jsonb_array_elements(p->a) loop
   if jsonb_typeof(x) is distinct from 'number' then return false;end if;n:=x::text::numeric;if n<0 or n>max_value or n<>trunc(n) then return false;end if;total:=total+n;
  end loop;
  if total<>max_value then return false;end if;
 end loop;
 if jsonb_typeof(p->'links') is distinct from 'object' then return false;end if;
 if (select count(*) from jsonb_object_keys(p->'links'))<>8 or exists(select 1 from jsonb_object_keys(p->'links')t(k) where t.k not in('clash','combine','harm','punish','trine','meeting','stemCombine','stemClash')) then return false;end if;
 for k,x in select key,value from jsonb_each(p->'links') loop
  if jsonb_typeof(x) is distinct from 'number' then return false;end if;n:=x::text::numeric;if n<0 or n>6 or n<>trunc(n) then return false;end if;
 end loop;
 return true;
end;$$;
revoke all on function private.saju_2027_summary_valid(jsonb) from public,anon,authenticated,service_role;
create table private.saju_2027_summaries(
 user_id uuid primary key references public.profiles(id) on delete cascade,
 summary jsonb not null check(private.saju_2027_summary_valid(summary)),
 created_at timestamptz not null default now(),updated_at timestamptz not null default now()
);
alter table private.saju_2027_summaries enable row level security;
revoke all on private.saju_2027_summaries from public,anon,authenticated,service_role;
create function public.get_saju_2027_state() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());mine jsonb;members jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select summary into mine from private.saju_2027_summaries where user_id=actor;
 if mine is null then return jsonb_build_object('mine',null,'members','[]'::jsonb);end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',p.id,'nickname',p.nickname,'region',p.region,'team',p.team,'staff_role',p.staff_role,'is_yb_member',private.is_yb_member(p.id),'summary',s.summary) order by p.nickname,p.id),'[]'::jsonb) into members
 from private.saju_2027_summaries s join public.profiles p on p.id=s.user_id where s.user_id<>actor and private.member_approved(s.user_id);
 return jsonb_build_object('mine',mine,'members',members);
end;$$;
create function public.save_saju_2027_summary(p_summary jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 if not private.saju_2027_summary_valid(p_summary) then raise exception 'Invalid analysis summary';end if;
 insert into private.saju_2027_summaries as s(user_id,summary) values(actor,p_summary)
 on conflict(user_id) do update set summary=excluded.summary,updated_at=now() where s.summary is distinct from excluded.summary;
 return jsonb_build_object('summary',p_summary);
end;$$;
create function public.delete_saju_2027_summary() returns boolean language plpgsql security definer set search_path='' as $$
begin
 if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
 delete from private.saju_2027_summaries where user_id=(select auth.uid());return true;
end;$$;
revoke all on function public.get_saju_2027_state(),public.save_saju_2027_summary(jsonb),public.delete_saju_2027_summary() from public,anon,authenticated,service_role;
grant execute on function public.get_saju_2027_state(),public.save_saju_2027_summary(jsonb),public.delete_saju_2027_summary() to authenticated;
notify pgrst,'reload schema';
commit;
