-- Run once in a NEW Supabase project. Do not apply to an existing community database.
begin;
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
grant usage on schema private to authenticated;

create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  nickname text not null check (char_length(nickname) between 2 and 20),
  created_at timestamptz not null default now()
);
create table private.admins (user_id uuid primary key references auth.users(id) on delete cascade);
create function private.is_admin() returns boolean language sql stable security definer
set search_path = '' as $$ select exists(select 1 from private.admins where user_id = (select auth.uid())); $$;
revoke all on function private.is_admin() from public, anon;
grant execute on function private.is_admin() to authenticated;

create function private.new_profile() returns trigger language plpgsql security definer set search_path = '' as $$
declare chosen text;
begin
  chosen := trim(coalesce(new.raw_user_meta_data->>'nickname',''));
  if char_length(chosen) not between 2 and 20 then
    chosen := '회원_' || substring(new.id::text,1,8);
  end if;
  insert into public.profiles(id,nickname) values(new.id,chosen);
  return new;
end; $$;
revoke all on function private.new_profile() from public, anon, authenticated;
create trigger create_profile after insert on auth.users for each row execute function private.new_profile();

create table public.upload_tickets (
  public_id text primary key,
  owner_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  verified_at timestamptz,
  secure_url text unique
);
create index upload_tickets_owner_created on public.upload_tickets(owner_id,created_at);
alter table public.upload_tickets enable row level security;
revoke all on public.upload_tickets from public, anon, authenticated;
grant select, insert, update on public.upload_tickets to service_role;

create function public.reserve_upload(p_owner uuid, p_public_id text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform pg_advisory_xact_lock(hashtextextended(p_owner::text,0));
  if (select count(*) from public.upload_tickets where owner_id=p_owner and created_at>now()-interval '1 hour') >= 30
     or (select count(*) from public.upload_tickets where owner_id=p_owner and created_at>now()-interval '1 day') >= 100 then
    raise exception 'Upload quota exceeded';
  end if;
  insert into public.upload_tickets(public_id,owner_id) values(p_public_id,p_owner);
end; $$;
revoke all on function public.reserve_upload(uuid,text) from public, anon, authenticated;
grant execute on function public.reserve_upload(uuid,text) to service_role;

create table public.posts (
  id uuid primary key default gen_random_uuid(),
  author_id uuid not null references public.profiles(id) on delete cascade,
  board text not null check (board in ('free','info','gallery','question','notice')),
  title text not null check (char_length(trim(title)) between 1 and 120),
  body text not null check (char_length(trim(body)) between 1 and 10000),
  images text[] not null default '{}' check (cardinality(images)<=5),
  is_notice boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index posts_board_created on public.posts(board,created_at desc);
create table public.comments (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.posts(id) on delete cascade,
  author_id uuid not null references public.profiles(id) on delete cascade,
  body text not null check (char_length(trim(body)) between 1 and 2000),
  created_at timestamptz not null default now()
);
create index comments_post_created on public.comments(post_id,created_at);
create table public.likes (
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key(post_id,user_id)
);

create function private.validate_post_images() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if exists(select 1 from unnest(new.images) as image(url)
    where not exists(select 1 from public.upload_tickets t where t.owner_id=new.author_id
      and t.secure_url=image.url and t.verified_at is not null)) then
    raise exception 'Unverified attachment';
  end if;
  new.updated_at := now();
  return new;
end; $$;
revoke all on function private.validate_post_images() from public, anon, authenticated;
create trigger verify_post_images before insert or update of images,body,title,board on public.posts
for each row execute function private.validate_post_images();

alter table public.profiles enable row level security;
alter table public.posts enable row level security;
alter table public.comments enable row level security;
alter table public.likes enable row level security;
revoke all on public.profiles,public.posts,public.comments,public.likes from public,anon,authenticated;
grant select on public.profiles,public.posts,public.comments,public.likes to anon,authenticated;
grant insert(author_id,board,title,body,images) on public.posts to authenticated;
grant update(board,title,body,images) on public.posts to authenticated;
grant insert(post_id,author_id,body) on public.comments to authenticated;
grant insert(post_id,user_id) on public.likes to authenticated;
grant delete on public.likes to authenticated;
grant all on public.profiles,public.posts,public.comments,public.likes to service_role;

create policy profiles_read on public.profiles for select to anon,authenticated using(true);
create policy posts_read on public.posts for select to anon,authenticated using(true);
create policy posts_write on public.posts for insert to authenticated with check (
  author_id=(select auth.uid()) and ((board<>'notice' and not is_notice) or (select private.is_admin()))
);
create policy posts_edit on public.posts for update to authenticated
using(author_id=(select auth.uid())) with check (
  author_id=(select auth.uid()) and ((board<>'notice' and not is_notice) or (select private.is_admin()))
);
create policy comments_read on public.comments for select to anon,authenticated using(true);
create policy comments_write on public.comments for insert to authenticated with check(author_id=(select auth.uid()));
create policy likes_read on public.likes for select to anon,authenticated using(true);
create policy likes_write on public.likes for insert to authenticated with check(user_id=(select auth.uid()));
create policy likes_remove on public.likes for delete to authenticated using(user_id=(select auth.uid()));

create view public.post_feed with(security_invoker=true) as
select p.*,r.nickname,
  (select count(*) from public.likes l where l.post_id=p.id) as like_count,
  (select count(*) from public.comments c where c.post_id=p.id) as comment_count
from public.posts p join public.profiles r on r.id=p.author_id;
create view public.comment_feed with(security_invoker=true) as
select c.*,r.nickname from public.comments c join public.profiles r on r.id=c.author_id;
revoke all on public.post_feed,public.comment_feed from public,anon,authenticated;
grant select on public.post_feed,public.comment_feed to anon,authenticated;

-- For a project initialized with the original schema.sql, run this once instead
-- of rerunning schema.sql. Fresh projects already include these changes.

create table private.board_memberships (
  user_id uuid not null references auth.users(id) on delete cascade,
  board text not null check(board in ('staff','yb')),
  primary key(user_id,board)
);
alter table private.board_memberships enable row level security;
alter table private.admins enable row level security;
revoke all on private.board_memberships,private.admins from public,anon,authenticated;
grant usage on schema private to anon,authenticated;

create function private.member_can_access_board(p_user uuid,p_board text)
returns boolean language sql stable security definer set search_path='' as $$
  select case
    when p_board in ('free','info','gallery','question','notice') then true
    when p_board in ('staff','yb') then p_user is not null and (
      exists(select 1 from private.admins where user_id=p_user)
      or exists(select 1 from private.board_memberships where user_id=p_user and board=p_board)
    )
    else false end;
$$;
revoke all on function private.member_can_access_board(uuid,text) from public,anon,authenticated;

create function private.can_access_board(p_board text)
returns boolean language sql stable security definer set search_path='' as $$
  select private.member_can_access_board((select auth.uid()),p_board);
$$;
revoke all on function private.can_access_board(text) from public,anon,authenticated;
grant execute on function private.can_access_board(text) to anon,authenticated;

create function public.get_board_access() returns text[]
language sql stable security definer set search_path='' as $$
  select coalesce(array_agg(board),'{}'::text[])
  from unnest(array['free','info','gallery','question','notice','staff','yb']) board
  where private.can_access_board(board);
$$;
revoke all on function public.get_board_access() from public,anon,authenticated;
grant execute on function public.get_board_access() to anon,authenticated;

-- Only the trusted media service may query access for an explicitly verified user.
create function public.member_can_access_board(p_user uuid,p_board text)
returns boolean language sql stable security definer set search_path='' as $$
  select private.member_can_access_board(p_user,p_board);
$$;
revoke all on function public.member_can_access_board(uuid,text) from public,anon,authenticated;
grant execute on function public.member_can_access_board(uuid,text) to service_role;

alter table public.posts drop constraint posts_board_check;
alter table public.posts add constraint posts_board_check
check(board in ('free','info','gallery','question','notice','staff','yb'));
alter table public.posts add column category text;
alter table public.posts add constraint posts_category_check check (
  (board='gallery' and (category is null or category in ('meetup','flash','meme')))
  or (board<>'gallery' and category is null)
);
grant insert(category),update(category) on public.posts to authenticated;

drop policy posts_read on public.posts;
create policy posts_read on public.posts for select to anon,authenticated
using(private.can_access_board(board));
drop policy posts_write on public.posts;
create policy posts_write on public.posts for insert to authenticated with check (
  author_id=(select auth.uid()) and private.can_access_board(board)
  and ((board<>'notice' and not is_notice) or (select private.is_admin()))
);
drop policy posts_edit on public.posts;
create policy posts_edit on public.posts for update to authenticated
using(author_id=(select auth.uid()) and private.can_access_board(board)) with check (
  author_id=(select auth.uid()) and private.can_access_board(board)
  and ((board<>'notice' and not is_notice) or (select private.is_admin()))
);
drop policy comments_read on public.comments;
create policy comments_read on public.comments for select to anon,authenticated
using(exists(select 1 from public.posts p where p.id=post_id));
drop policy comments_write on public.comments;
create policy comments_write on public.comments for insert to authenticated with check (
  author_id=(select auth.uid()) and exists(select 1 from public.posts p where p.id=post_id)
);
drop policy likes_read on public.likes;
create policy likes_read on public.likes for select to anon,authenticated
using(exists(select 1 from public.posts p where p.id=post_id));
drop policy likes_write on public.likes;
create policy likes_write on public.likes for insert to authenticated with check (
  user_id=(select auth.uid()) and exists(select 1 from public.posts p where p.id=post_id)
);
drop policy likes_remove on public.likes;
create policy likes_remove on public.likes for delete to authenticated using (
  user_id=(select auth.uid()) and exists(select 1 from public.posts p where p.id=post_id)
);

alter table public.upload_tickets add column board text not null default 'free'
  check(board in ('free','info','gallery','question','notice','staff','yb'));
alter table public.upload_tickets add column delivery_type text not null default 'upload'
  check(delivery_type in ('upload','authenticated'));
alter table public.upload_tickets add column format text check(format in ('jpg','png','webp'));
alter table public.upload_tickets add constraint upload_delivery_check check (
  (board in ('staff','yb') and delivery_type='authenticated')
  or (board not in ('staff','yb') and delivery_type='upload')
);

drop function public.reserve_upload(uuid,text);
create function public.reserve_upload(p_owner uuid,p_public_id text,p_board text) returns void
language plpgsql security definer set search_path='' as $$
begin
  if not private.member_can_access_board(p_owner,p_board) then raise exception 'Board access denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_owner::text,0));
  if (select count(*) from public.upload_tickets where owner_id=p_owner and created_at>now()-interval '1 hour')>=30
     or (select count(*) from public.upload_tickets where owner_id=p_owner and created_at>now()-interval '1 day')>=100 then
    raise exception 'Upload quota exceeded';
  end if;
  insert into public.upload_tickets(public_id,owner_id,board,delivery_type)
  values(p_public_id,p_owner,p_board,case when p_board in ('staff','yb') then 'authenticated' else 'upload' end);
end; $$;
revoke all on function public.reserve_upload(uuid,text,text) from public,anon,authenticated;
grant execute on function public.reserve_upload(uuid,text,text) to service_role;

create or replace function private.validate_post_images() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if exists(select 1 from unnest(new.images) image(url) where not exists(
    select 1 from public.upload_tickets t where t.owner_id=new.author_id
    and t.secure_url=image.url and t.verified_at is not null and (
      (new.board in ('staff','yb') and t.board=new.board and t.delivery_type='authenticated')
      or (new.board not in ('staff','yb') and t.delivery_type='upload')
    )
  )) then raise exception 'Unverified or incorrectly protected attachment'; end if;
  new.updated_at:=now();
  return new;
end; $$;

-- Append the category column without changing the existing view's column order.
create or replace view public.post_feed with(security_invoker=true) as
select p.id,p.author_id,p.board,p.title,p.body,p.images,p.is_notice,p.created_at,p.updated_at,r.nickname,
  (select count(*) from public.likes l where l.post_id=p.id) as like_count,
  (select count(*) from public.comments c where c.post_id=p.id) as comment_count,p.category
from public.posts p join public.profiles r on r.id=p.author_id;
commit;


-- Apply after migration 002. Existing members remain approved.
begin;
alter table public.profiles add column team text check(team is null or team in ('kia','samsung','lg','doosan','kt','ssg','lotte','hanwha','nc','kiwoom'));
alter table public.profiles add column region text check(region is null or char_length(trim(region)) between 1 and 20);

create table private.member_accounts (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  username text unique not null check(username ~ '^[a-z0-9_]{3,40}$'),
  status text not null default 'pending' check(status in ('pending','approved')),
  approved_at timestamptz,
  approved_by uuid references auth.users(id) on delete set null
);
alter table private.member_accounts enable row level security;
revoke all on private.member_accounts from public,anon,authenticated;
grant select on private.member_accounts to service_role;
insert into private.member_accounts(user_id,username,status,approved_at)
select id,'legacy_'||replace(id::text,'-',''),'approved',created_at from public.profiles;

create or replace function private.new_profile() returns trigger language plpgsql security definer set search_path='' as $$
declare chosen text; login_id text; chosen_team text; chosen_region text;
begin
  chosen:=trim(coalesce(new.raw_user_meta_data->>'nickname',''));
  if char_length(chosen) not between 2 and 20 then chosen:='회원_'||substring(new.id::text,1,8); end if;
  login_id:=lower(trim(coalesce(new.raw_user_meta_data->>'username','')));
  if login_id !~ '^[a-z0-9_]{3,24}$' then login_id:='legacy_'||replace(new.id::text,'-',''); end if;
  chosen_team:=new.raw_user_meta_data->>'team';
  if chosen_team not in ('kia','samsung','lg','doosan','kt','ssg','lotte','hanwha','nc','kiwoom') then chosen_team:=null; end if;
  chosen_region:=trim(new.raw_user_meta_data->>'region');
  if char_length(chosen_region) not between 1 and 20 then chosen_region:=null; end if;
  insert into public.profiles(id,nickname,team,region) values(new.id,chosen,chosen_team,chosen_region);
  -- Approval is held in a private table, never in editable user metadata.
  insert into private.member_accounts(user_id,username) values(new.id,login_id);
  return new;
end; $$;

create function private.member_approved(p_user uuid) returns boolean language sql stable security definer set search_path='' as $$
  select exists(select 1 from private.member_accounts where user_id=p_user and status='approved')
    or exists(select 1 from private.admins where user_id=p_user);
$$;
revoke all on function private.member_approved(uuid) from public,anon,authenticated;
grant execute on function private.member_approved(uuid) to authenticated;

create or replace function private.member_can_access_board(p_user uuid,p_board text) returns boolean language sql stable security definer set search_path='' as $$
  select case
    when p_board in ('free','info','gallery','question','notice') then true
    when p_board in ('staff','yb') then private.member_approved(p_user) and (
      exists(select 1 from private.admins where user_id=p_user)
      or exists(select 1 from private.board_memberships where user_id=p_user and board=p_board)
    ) else false end;
$$;

create policy posts_approved_insert on public.posts as restrictive for insert to authenticated with check(private.member_approved((select auth.uid())));
create policy posts_approved_update on public.posts as restrictive for update to authenticated using(private.member_approved((select auth.uid()))) with check(private.member_approved((select auth.uid())));
create policy comments_approved_insert on public.comments as restrictive for insert to authenticated with check(private.member_approved((select auth.uid())));
create policy likes_approved_insert on public.likes as restrictive for insert to authenticated with check(private.member_approved((select auth.uid())));
create policy likes_approved_delete on public.likes as restrictive for delete to authenticated using(private.member_approved((select auth.uid())));

-- The trusted upload service must also require an approved account.
create or replace function public.member_can_access_board(p_user uuid,p_board text) returns boolean language sql stable security definer set search_path='' as $$
  select private.member_approved(p_user) and private.member_can_access_board(p_user,p_board);
$$;

create function public.get_my_membership() returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object('username',a.username,'nickname',p.nickname,'team',p.team,'region',p.region,
    'status',case when private.member_approved(p.id) then 'approved' else 'pending' end,'created_at',p.created_at)
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=(select auth.uid());
$$;
revoke all on function public.get_my_membership() from public,anon,authenticated;
grant execute on function public.get_my_membership() to authenticated;

create function public.member_is_approved(p_user uuid) returns boolean language sql stable security definer set search_path='' as $$
  select private.member_approved(p_user);
$$;
revoke all on function public.member_is_approved(uuid) from public,anon,authenticated;
grant execute on function public.member_is_approved(uuid) to service_role;

create function public.approve_member(p_user uuid) returns void language plpgsql security definer set search_path='' as $$
begin
  if not private.is_admin() then raise exception 'Administrator required'; end if;
  update private.member_accounts set status='approved',approved_at=now(),approved_by=(select auth.uid()) where user_id=p_user;
  if not found then raise exception 'Member not found'; end if;
end; $$;
revoke all on function public.approve_member(uuid) from public,anon,authenticated;
grant execute on function public.approve_member(uuid) to authenticated;

-- Bound anonymous signup/login attempts before using privileged Auth APIs.
create table private.membership_attempts(attempt_key text not null,created_at timestamptz not null default now());
create index membership_attempts_key_time on private.membership_attempts(attempt_key,created_at);
alter table private.membership_attempts enable row level security;
revoke all on private.membership_attempts from public,anon,authenticated;
create function public.membership_rate_limit(p_key text,p_limit integer,p_seconds integer) returns boolean language plpgsql security definer set search_path='' as $$
begin
  if p_limit<1 or p_seconds<1 or p_seconds>86400 then raise exception 'Invalid limit'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_key,1));
  delete from private.membership_attempts where created_at<now()-interval '1 day';
  if (select count(*) from private.membership_attempts where attempt_key=p_key and created_at>now()-make_interval(secs=>p_seconds))>=p_limit then return false; end if;
  insert into private.membership_attempts(attempt_key) values(p_key);
  return true;
end; $$;
revoke all on function public.membership_rate_limit(text,integer,integer) from public,anon,authenticated;
grant execute on function public.membership_rate_limit(text,integer,integer) to service_role;

create or replace view public.post_feed with(security_invoker=true) as
select p.id,p.author_id,p.board,p.title,p.body,p.images,p.is_notice,p.created_at,p.updated_at,r.nickname,
  (select count(*) from public.likes l where l.post_id=p.id) as like_count,
  (select count(*) from public.comments c where c.post_id=p.id) as comment_count,p.category,r.team,r.region
from public.posts p join public.profiles r on r.id=p.author_id;
create or replace view public.comment_feed with(security_invoker=true) as
select c.*,r.nickname,r.team,r.region from public.comments c join public.profiles r on r.id=c.author_id;
commit;

-- Apply after migration 003. Staff badges are server-managed presentation roles.
begin;
alter table public.profiles add column staff_role text not null default 'member'
  check(staff_role in ('member','staff','vice_staff'));
update public.profiles p set staff_role='staff'
where exists(select 1 from private.admins a where a.user_id=p.id);

-- The existing profile grants allow clients to read, but never write this field.
-- Editable Auth metadata is deliberately not used for staff roles.
create or replace function public.get_my_membership() returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object('username',a.username,'nickname',p.nickname,'team',p.team,'region',p.region,
    'status',case when private.member_approved(p.id) then 'approved' else 'pending' end,
    'created_at',p.created_at,'staff_role',p.staff_role)
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=(select auth.uid());
$$;

create or replace view public.post_feed with(security_invoker=true) as
select p.id,p.author_id,p.board,p.title,p.body,p.images,p.is_notice,p.created_at,p.updated_at,r.nickname,
  (select count(*) from public.likes l where l.post_id=p.id) as like_count,
  (select count(*) from public.comments c where c.post_id=p.id) as comment_count,p.category,r.team,r.region,r.staff_role
from public.posts p join public.profiles r on r.id=p.author_id;
create or replace view public.comment_feed with(security_invoker=true) as
select c.*,r.nickname,r.team,r.region,r.staff_role from public.comments c join public.profiles r on r.id=c.author_id;
commit;

-- Apply after migration 004. YB affiliation uses the existing trusted membership.
begin;
create function private.is_yb_member(p_user uuid) returns boolean
language sql stable security definer set search_path='' as $$
  select exists(select 1 from private.board_memberships where user_id=p_user and board='yb');
$$;
revoke all on function private.is_yb_member(uuid) from public,anon,authenticated;
grant execute on function private.is_yb_member(uuid) to anon,authenticated,service_role;

-- Administrators' general board access is not itself YB affiliation.
-- Client-editable Auth metadata is never used for this badge.
create or replace function public.get_my_membership() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('username',a.username,'nickname',p.nickname,'team',p.team,'region',p.region,
    'status',case when private.member_approved(p.id) then 'approved' else 'pending' end,
    'created_at',p.created_at,'staff_role',p.staff_role,'is_yb_member',private.is_yb_member(p.id))
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=(select auth.uid());
$$;
create or replace view public.post_feed with(security_invoker=true) as
select p.id,p.author_id,p.board,p.title,p.body,p.images,p.is_notice,p.created_at,p.updated_at,r.nickname,
  (select count(*) from public.likes l where l.post_id=p.id) as like_count,
  (select count(*) from public.comments c where c.post_id=p.id) as comment_count,
  p.category,r.team,r.region,r.staff_role,private.is_yb_member(r.id) as is_yb_member
from public.posts p join public.profiles r on r.id=p.author_id;
create or replace view public.comment_feed with(security_invoker=true) as
select c.*,r.nickname,r.team,r.region,r.staff_role,private.is_yb_member(r.id) as is_yb_member
from public.comments c join public.profiles r on r.id=c.author_id;
commit;

-- Apply after migration 005. Consolidate public discussions into free-board topics.
begin;
alter table public.posts drop constraint posts_category_check;

-- Keep post IDs, attached images, replies, likes and original timestamps.
create temporary table free_topic_timestamps on commit drop as
select id,updated_at from public.posts where board in ('info','question');
update public.posts set category=case board when 'info' then 'info' else 'question' end,board='free'
where board in ('info','question');
update public.posts set category='chat' where board='free' and category is null;
update public.posts p set updated_at=t.updated_at from free_topic_timestamps t where p.id=t.id;

alter table public.posts drop constraint posts_board_check;
alter table public.posts add constraint posts_board_check check(board in ('free','gallery','notice','staff','yb'));
alter table public.posts add constraint posts_category_check check (
  (board='free' and category is not null and category in ('humor','info','chat','question'))
  or (board='gallery' and (category is null or category in ('meetup','flash','meme')))
  or (board not in ('free','gallery') and category is null)
);

create function private.default_free_topic() returns trigger
language plpgsql set search_path='' as $$
begin
  if new.board='free' and new.category is null then new.category:='chat'; end if;
  return new;
end; $$;
revoke all on function private.default_free_topic() from public,anon,authenticated;
create trigger default_free_topic before insert or update of board,category on public.posts
for each row execute function private.default_free_topic();

update public.upload_tickets set board='free' where board in ('info','question');
alter table public.upload_tickets drop constraint upload_tickets_board_check;
alter table public.upload_tickets add constraint upload_tickets_board_check
check(board in ('free','gallery','notice','staff','yb'));

create or replace function private.member_can_access_board(p_user uuid,p_board text) returns boolean
language sql stable security definer set search_path='' as $$
  select case
    when p_board in ('free','gallery','notice') then true
    when p_board in ('staff','yb') then private.member_approved(p_user) and (
      exists(select 1 from private.admins where user_id=p_user)
      or exists(select 1 from private.board_memberships where user_id=p_user and board=p_board)
    ) else false end;
$$;
create or replace function public.get_board_access() returns text[]
language sql stable security definer set search_path='' as $$
  select coalesce(array_agg(board),'{}'::text[])
  from unnest(array['free','gallery','notice','staff','yb']) board
  where private.can_access_board(board);
$$;
commit;

-- Apply after migration 006. Add game attendance photos to the gallery.
begin;
alter table public.posts drop constraint posts_category_check;
alter table public.posts add constraint posts_category_check check (
  (board='free' and category is not null and category in ('humor','info','chat','question'))
  or (board='gallery' and (category is null or category in ('meetup','flash','meme','attendance')))
  or (board not in ('free','gallery') and category is null)
);
commit;

-- Apply after migration 007. Rich bodies reference verified post images by index.
begin;
alter table public.posts add column body_doc jsonb;
grant insert(body_doc),update(body_doc) on public.posts to authenticated;

create function private.rich_document_valid(p_doc jsonb,p_image_count integer) returns boolean
language plpgsql immutable set search_path='' as $$
declare item record; node jsonb; attrs jsonb; kind text; allowed text[]; child_types text[];
  mark jsonb; total_nodes integer:=0; total_text integer:=0;
begin
  if p_doc is null then return true; end if;
  if jsonb_typeof(p_doc)<>'object' or p_doc->>'type'<>'doc' or char_length(p_doc::text)>200000 then return false; end if;
  for item in
    with recursive walk(node,parent,depth) as (
      select p_doc,'ROOT'::text,0
      union all
      select child.value,w.node->>'type',w.depth+1 from walk w
      cross join lateral jsonb_array_elements(case when jsonb_typeof(w.node->'content')='array' then w.node->'content' else '[]'::jsonb end) child
      where w.depth<=10
    ) select * from walk
  loop
    node:=item.node; kind:=node->>'type'; total_nodes:=total_nodes+1;
    if total_nodes>2000 or item.depth>10 or jsonb_typeof(node)<>'object' or kind is null then return false; end if;
    child_types:=case item.parent
      when 'ROOT' then array['doc']
      when 'doc' then array['paragraph','heading','blockquote','bulletList','orderedList','codeBlock','horizontalRule','table','image']
      when 'paragraph' then array['text','hardBreak','yabolticon']
      when 'heading' then array['text','hardBreak','yabolticon']
      when 'codeBlock' then array['text']
      when 'blockquote' then array['paragraph','heading','blockquote','bulletList','orderedList','codeBlock','horizontalRule','table','image']
      when 'listItem' then array['paragraph','heading','blockquote','bulletList','orderedList','codeBlock','horizontalRule','table','image']
      when 'bulletList' then array['listItem']
      when 'orderedList' then array['listItem']
      when 'table' then array['tableRow']
      when 'tableRow' then array['tableCell','tableHeader']
      when 'tableCell' then array['paragraph','heading','blockquote','bulletList','orderedList','codeBlock','horizontalRule','image']
      when 'tableHeader' then array['paragraph','heading','blockquote','bulletList','orderedList','codeBlock','horizontalRule','image']
      else array[]::text[] end;
    if not(kind=any(child_types)) then return false; end if;
    allowed:=case
      when kind='text' then array['type','text','marks']
      when kind in ('image','yabolticon') then array['type','attrs']
      when kind in ('hardBreak','horizontalRule') then array['type']
      when kind in ('heading','orderedList','tableCell','tableHeader') then array['type','attrs','content']
      else array['type','content'] end;
    if exists(select 1 from jsonb_object_keys(node) key where not(key=any(allowed))) then return false; end if;
    if kind='text' then
      if jsonb_typeof(node->'text') is distinct from 'string' then return false; end if;
      total_text:=total_text+char_length(node->>'text'); if total_text>10000 then return false; end if;
      if node ? 'marks' then
        if jsonb_typeof(node->'marks')<>'array' or jsonb_array_length(node->'marks')>5 then return false; end if;
        for mark in select value from jsonb_array_elements(node->'marks') loop
          if jsonb_typeof(mark)<>'object' or (mark-'type')<>'{}'::jsonb or (mark->>'type') is null
            or not(mark->>'type'=any(array['bold','italic','underline','strike','code'])) then return false; end if;
        end loop;
      end if;
    elsif kind not in ('image','yabolticon','hardBreak','horizontalRule') then
      if jsonb_typeof(node->'content') is distinct from 'array' then return false; end if;
      if kind='table' and jsonb_array_length(node->'content') not between 1 and 20 then return false; end if;
      if kind='tableRow' and jsonb_array_length(node->'content') not between 1 and 10 then return false; end if;
    end if;
    if kind in ('image','yabolticon','heading','orderedList','tableCell','tableHeader') then
      attrs:=node->'attrs'; if jsonb_typeof(attrs) is distinct from 'object' then return false; end if;
      if kind='image' then
        if (attrs-array['index','alt'])<>'{}'::jsonb or jsonb_typeof(attrs->'index') is distinct from 'number'
          or coalesce(attrs->>'index','') !~ '^[0-4]$' or (attrs->>'index')::integer>=p_image_count
          or jsonb_typeof(attrs->'alt') is distinct from 'string' or char_length(attrs->>'alt')>200 then return false; end if;
      elsif kind='yabolticon' then
        if (attrs-'id')<>'{}'::jsonb or (attrs->>'id') is null
          or not(attrs->>'id'=any(array['hello','laugh','cheer','homerun','cry','angry','clap','thanks'])) then return false; end if;
      elsif kind='heading' then
        if (attrs-'level')<>'{}'::jsonb or jsonb_typeof(attrs->'level') is distinct from 'number' or coalesce(attrs->>'level','') !~ '^[23]$' then return false; end if;
      elsif kind='orderedList' then
        if (attrs-'start')<>'{}'::jsonb or jsonb_typeof(attrs->'start') is distinct from 'number'
          or coalesce(attrs->>'start','') !~ '^[1-9][0-9]{0,2}$' then return false; end if;
      else
        if (attrs-array['colspan','rowspan'])<>'{}'::jsonb or jsonb_typeof(attrs->'colspan') is distinct from 'number'
          or jsonb_typeof(attrs->'rowspan') is distinct from 'number' or coalesce(attrs->>'colspan','') !~ '^[1-9][0-9]?$'
          or coalesce(attrs->>'rowspan','') !~ '^[1-9][0-9]?$'
          or (attrs->>'colspan')::integer>10 or (attrs->>'rowspan')::integer>20 then return false; end if;
      end if;
    end if;
  end loop;
  return true;
exception when others then return false;
end; $$;
revoke all on function private.rich_document_valid(jsonb,integer) from public,anon,authenticated;

create function private.validate_rich_post() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  if not private.rich_document_valid(new.body_doc,cardinality(new.images)) then raise exception 'Invalid rich body document'; end if;
  return new;
end; $$;
revoke all on function private.validate_rich_post() from public,anon,authenticated;
create trigger validate_rich_post before insert or update of body_doc,images on public.posts
for each row execute function private.validate_rich_post();

create or replace view public.post_feed with(security_invoker=true) as
select p.id,p.author_id,p.board,p.title,p.body,p.images,p.is_notice,p.created_at,p.updated_at,r.nickname,
  (select count(*) from public.likes l where l.post_id=p.id) as like_count,
  (select count(*) from public.comments c where c.post_id=p.id) as comment_count,
  p.category,r.team,r.region,r.staff_role,private.is_yb_member(r.id) as is_yb_member,p.body_doc
from public.posts p join public.profiles r on r.id=p.author_id;
commit;

-- Apply after 008. Admin-only approval, grades and per-member board permissions.
begin;
alter table private.member_accounts drop constraint member_accounts_status_check;
alter table private.member_accounts add constraint member_accounts_status_check
  check(status in ('pending','approved','rejected','suspended'));
alter table private.member_accounts add column revision bigint not null default 0;
-- Preserve previously effective approval for existing bootstrap administrators.
update private.member_accounts a set status='approved',approved_at=coalesce(approved_at,now())
where exists(select 1 from private.admins d where d.user_id=a.user_id) and status='pending';

create table private.member_permissions (
  user_id uuid not null references public.profiles(id) on delete cascade,
  board text not null check(board in ('free','gallery','notice','staff','yb')),
  access text not null check(access in ('deny','read','write')),
  primary key(user_id,board)
);
create table private.admin_audit (
  id bigint generated always as identity primary key,
  actor_id uuid references auth.users(id) on delete set null,
  target_id uuid references public.profiles(id) on delete set null,
  detail jsonb not null,
  created_at timestamptz not null default now()
);
alter table private.member_permissions enable row level security;
alter table private.admin_audit enable row level security;
revoke all on private.member_permissions,private.admin_audit from public,anon,authenticated;
-- Preserve older manually granted staff access as a visible explicit override.
insert into private.member_permissions(user_id,board,access)
select user_id,'staff','write' from private.board_memberships where board='staff';

create or replace function private.member_approved(p_user uuid) returns boolean
language sql stable security definer set search_path='' as $$
  select exists(select 1 from private.member_accounts where user_id=p_user and status='approved');
$$;
create or replace function private.is_admin() returns boolean
language sql stable security definer set search_path='' as $$
  select private.member_approved((select auth.uid()))
    and exists(select 1 from private.admins where user_id=(select auth.uid()));
$$;

create function private.board_permission(p_user uuid,p_board text) returns text
language plpgsql stable security definer set search_path='' as $$
declare override_access text; member_role text;
begin
  if p_board is null or p_board not in ('free','gallery','notice','staff','yb') then return 'deny'; end if;
  if p_user is null then return case when p_board in ('free','gallery','notice') then 'read' else 'deny' end; end if;
  if not private.member_approved(p_user) then return 'deny'; end if;
  if exists(select 1 from private.admins where user_id=p_user) then return 'write'; end if;
  select access into override_access from private.member_permissions where user_id=p_user and board=p_board;
  if found then return override_access; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  if p_board in ('free','gallery') then return 'write'; end if;
  if p_board='notice' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_board='staff' and member_role in ('staff','vice_staff') then return 'write'; end if;
  if p_board='yb' and private.is_yb_member(p_user) then return 'write'; end if;
  return 'deny';
end; $$;
revoke all on function private.board_permission(uuid,text) from public,anon,authenticated;

create or replace function private.member_can_access_board(p_user uuid,p_board text) returns boolean
language sql stable security definer set search_path='' as $$
  select private.board_permission(p_user,p_board) in ('read','write');
$$;
create function private.can_write_board(p_board text) returns boolean
language sql stable security definer set search_path='' as $$
  select private.board_permission((select auth.uid()),p_board)='write';
$$;
revoke all on function private.can_write_board(text) from public,anon,authenticated;
grant execute on function private.can_write_board(text) to authenticated;

create or replace function public.member_can_access_board(p_user uuid,p_board text) returns boolean
language sql stable security definer set search_path='' as $$
  select private.member_approved(p_user) and private.member_can_access_board(p_user,p_board);
$$;
create function public.member_can_write_board(p_user uuid,p_board text) returns boolean
language sql stable security definer set search_path='' as $$
  select private.board_permission(p_user,p_board)='write';
$$;
revoke all on function public.member_can_write_board(uuid,text) from public,anon,authenticated;
grant execute on function public.member_can_write_board(uuid,text) to service_role;

create function public.get_member_status(p_user uuid) returns text
language sql stable security definer set search_path='' as $$
  select status from private.member_accounts where user_id=p_user;
$$;
revoke all on function public.get_member_status(uuid) from public,anon,authenticated;
grant execute on function public.get_member_status(uuid) to service_role;

create function public.get_board_permissions() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_object_agg(board,jsonb_build_object('read',access in ('read','write'),'write',access='write'))
  from (select board,private.board_permission((select auth.uid()),board) access
    from unnest(array['free','gallery','notice','staff','yb']) board) permissions;
$$;
revoke all on function public.get_board_permissions() from public,anon,authenticated;
grant execute on function public.get_board_permissions() to anon,authenticated;

create or replace function public.get_my_membership() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('username',a.username,'nickname',p.nickname,'team',p.team,'region',p.region,
    'status',a.status,'created_at',p.created_at,'staff_role',p.staff_role,
    'is_yb_member',private.is_yb_member(p.id),'is_admin',private.is_admin())
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=(select auth.uid());
$$;

drop policy posts_write on public.posts;
create policy posts_write on public.posts for insert to authenticated with check (
  author_id=(select auth.uid()) and private.can_write_board(board)
);
drop policy posts_edit on public.posts;
create policy posts_edit on public.posts for update to authenticated
using(author_id=(select auth.uid()) and private.can_write_board(board))
with check(author_id=(select auth.uid()) and private.can_write_board(board));
drop policy comments_write on public.comments;
create policy comments_write on public.comments for insert to authenticated with check (
  author_id=(select auth.uid()) and exists(select 1 from public.posts p where p.id=post_id and private.can_write_board(p.board))
);
-- Notice status is derived from its board, not a writable client role flag.
create function private.set_notice_flag() returns trigger
language plpgsql set search_path='' as $$ begin new.is_notice:=(new.board='notice'); return new; end; $$;
revoke all on function private.set_notice_flag() from public,anon,authenticated;
create trigger set_notice_flag before insert or update of board on public.posts
for each row execute function private.set_notice_flag();

create or replace function public.reserve_upload(p_owner uuid,p_public_id text,p_board text) returns void
language plpgsql security definer set search_path='' as $$
begin
  if private.board_permission(p_owner,p_board)<>'write' then raise exception 'Board write denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_owner::text,0));
  if (select count(*) from public.upload_tickets where owner_id=p_owner and created_at>now()-interval '1 hour')>=30
     or (select count(*) from public.upload_tickets where owner_id=p_owner and created_at>now()-interval '1 day')>=100 then raise exception 'Upload quota exceeded'; end if;
  insert into public.upload_tickets(public_id,owner_id,board,delivery_type)
  values(p_public_id,p_owner,p_board,case when p_board in ('staff','yb') then 'authenticated' else 'upload' end);
end; $$;

create function private.admin_member_snapshot(p_user uuid) returns jsonb
language sql stable set search_path='' as $$
  select jsonb_build_object('id',p.id,'username',a.username,'nickname',p.nickname,'region',p.region,'team',p.team,
    'staff_role',p.staff_role,'status',a.status,'revision',a.revision,'created_at',p.created_at,
    'is_admin',exists(select 1 from private.admins where user_id=p.id),'is_yb_member',private.is_yb_member(p.id),
    'permissions',coalesce((select jsonb_object_agg(board,access) from private.member_permissions where user_id=p.id),'{}'::jsonb),
    'effective', (select jsonb_object_agg(board,private.board_permission(p.id,board)) from unnest(array['free','gallery','notice','staff','yb']) board))
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=p_user;
$$;
revoke all on function private.admin_member_snapshot(uuid) from public,anon,authenticated;

create function public.admin_list_members(p_query text default '',p_status text default null,p_limit integer default 20,p_offset integer default 0) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare query_text text; result jsonb;
begin
  if not private.is_admin() then raise exception 'Administrator required'; end if;
  if p_query is null or char_length(p_query)>100 or p_limit is null or p_limit not between 1 and 50 or p_offset is null or p_offset not between 0 and 1000000
    or (p_status is not null and p_status not in ('pending','approved','rejected','suspended')) then raise exception 'Invalid filter'; end if;
  query_text:=lower(trim(p_query));
  with filtered as (
    select p.id,p.created_at,a.status from public.profiles p join private.member_accounts a on a.user_id=p.id
    where (p_status is null or a.status=p_status) and (query_text='' or strpos(lower(a.username||' '||p.nickname||' '||coalesce(p.region,'')),query_text)>0)
  ), page as (select * from filtered order by created_at desc,id limit p_limit offset p_offset)
  select jsonb_build_object('members',coalesce((select jsonb_agg(private.admin_member_snapshot(id) order by created_at desc,id) from page),'[]'::jsonb),
    'total',(select count(*) from filtered),'stats', (select jsonb_build_object('pending',count(*) filter(where status='pending'),'approved',count(*) filter(where status='approved'),
      'rejected',count(*) filter(where status='rejected'),'suspended',count(*) filter(where status='suspended')) from private.member_accounts)) into result;
  return result;
end; $$;
revoke all on function public.admin_list_members(text,text,integer,integer) from public,anon,authenticated;
grant execute on function public.admin_list_members(text,text,integer,integer) to authenticated;

create function public.admin_update_member(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_is_admin boolean,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.is_admin() then raise exception 'Administrator required'; end if;
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>5
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','gallery','notice','staff','yb') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (not p_is_admin or p_status<>'approved') then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;
revoke all on function public.admin_update_member(uuid,text,text,boolean,boolean,jsonb,bigint) from public,anon,authenticated;
grant execute on function public.admin_update_member(uuid,text,text,boolean,boolean,jsonb,bigint) to authenticated;

-- Compatibility approval RPC shares the same validation and audit path.
create or replace function public.approve_member(p_user uuid) returns void
language plpgsql security definer set search_path='' as $$
declare member_settings jsonb; full_permissions jsonb;
begin
  if not private.is_admin() then raise exception 'Administrator required'; end if;
  member_settings:=private.admin_member_snapshot(p_user);
  if member_settings is null then raise exception 'Member not found'; end if;
  select jsonb_object_agg(board,coalesce(member_settings->'permissions'->>board,'default')) into full_permissions
  from unnest(array['free','gallery','notice','staff','yb']) board;
  perform public.admin_update_member(p_user,'approved',member_settings->>'staff_role',(member_settings->>'is_yb_member')::boolean,
    (member_settings->>'is_admin')::boolean,full_permissions,(member_settings->>'revision')::bigint);
end; $$;

create function public.admin_list_audit() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if not private.is_admin() then raise exception 'Administrator required'; end if;
  select coalesce(jsonb_agg(entry order by id desc),'[]'::jsonb) into result from (
    select l.id,jsonb_build_object('id',l.id,'created_at',l.created_at,'actor',coalesce(p.nickname,'삭제된 회원'),'detail',l.detail) entry
    from private.admin_audit l left join public.profiles p on p.id=l.actor_id order by l.id desc limit 30
  ) recent;
  return result;
end; $$;
revoke all on function public.admin_list_audit() from public,anon,authenticated;
grant execute on function public.admin_list_audit() to authenticated;
commit;

-- Apply after 009. Approved staff and vice-staff can manage members; administrator accounts remain administrator-only.
begin;
create or replace function private.can_manage_members() returns boolean
language sql stable security definer set search_path='' as $$
  select private.member_approved((select auth.uid())) and (
    private.is_admin() or exists(select 1 from public.profiles where id=(select auth.uid()) and staff_role in ('staff','vice_staff'))
  );
$$;
revoke all on function private.can_manage_members() from public,anon,authenticated;

create or replace function public.get_my_membership() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('username',a.username,'nickname',p.nickname,'team',p.team,'region',p.region,
    'status',a.status,'created_at',p.created_at,'staff_role',p.staff_role,
    'is_yb_member',private.is_yb_member(p.id),'is_admin',private.is_admin(),'can_manage_members',private.can_manage_members())
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=(select auth.uid());
$$;

create or replace function public.admin_list_members(p_query text default '',p_status text default null,p_limit integer default 20,p_offset integer default 0) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare query_text text; result jsonb;
begin
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  if p_query is null or char_length(p_query)>100 or p_limit is null or p_limit not between 1 and 50 or p_offset is null or p_offset not between 0 and 1000000
    or (p_status is not null and p_status not in ('pending','approved','rejected','suspended')) then raise exception 'Invalid filter'; end if;
  query_text:=lower(trim(p_query));
  with filtered as (
    select p.id,p.created_at,a.status from public.profiles p join private.member_accounts a on a.user_id=p.id
    where (p_status is null or a.status=p_status) and (query_text='' or strpos(lower(a.username||' '||p.nickname||' '||coalesce(p.region,'')),query_text)>0)
  ), page as (select * from filtered order by created_at desc,id limit p_limit offset p_offset)
  select jsonb_build_object('members',coalesce((select jsonb_agg(private.admin_member_snapshot(id) order by created_at desc,id) from page),'[]'::jsonb),
    'total',(select count(*) from filtered),'stats', (select jsonb_build_object('pending',count(*) filter(where status='pending'),'approved',count(*) filter(where status='approved'),
      'rejected',count(*) filter(where status='rejected'),'suspended',count(*) filter(where status='suspended')) from private.member_accounts)) into result;
  return result;
end; $$;

create or replace function public.admin_update_member(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_is_admin boolean,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor_admin boolean; current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  actor_admin:=private.is_admin();
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>5
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','gallery','notice','staff','yb') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if not actor_admin and (p_is_admin or exists(select 1 from private.admins where user_id=p_user)) then
    raise exception 'Only administrators may manage administrator accounts';
  end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (p_status<>'approved' or (actor_admin and not p_is_admin) or (not actor_admin and p_staff_role not in ('staff','vice_staff'))) then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;

create or replace function public.approve_member(p_user uuid) returns void
language plpgsql security definer set search_path='' as $$
declare member_settings jsonb; full_permissions jsonb;
begin
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  member_settings:=private.admin_member_snapshot(p_user);
  if member_settings is null then raise exception 'Member not found'; end if;
  select jsonb_object_agg(board,coalesce(member_settings->'permissions'->>board,'default')) into full_permissions
  from unnest(array['free','gallery','notice','staff','yb']) board;
  perform public.admin_update_member(p_user,'approved',member_settings->>'staff_role',(member_settings->>'is_yb_member')::boolean,
    (member_settings->>'is_admin')::boolean,full_permissions,(member_settings->>'revision')::bigint);
end; $$;

create or replace function public.admin_list_audit() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  select coalesce(jsonb_agg(entry order by id desc),'[]'::jsonb) into result from (
    select l.id,jsonb_build_object('id',l.id,'created_at',l.created_at,'actor',coalesce(p.nickname,'삭제된 회원'),'detail',l.detail) entry
    from private.admin_audit l left join public.profiles p on p.id=l.actor_id order by l.id desc limit 30
  ) recent;
  return result;
end; $$;
commit;

-- Apply after 010. Staff subboards share staff permission; roster shares YB permission.
begin;
alter table public.posts drop constraint posts_category_check;
create temporary table staff_subboard_timestamps on commit drop as select id,updated_at from public.posts where board='staff' and category is null;
update public.posts set category='plot' where board='staff' and category is null;
update public.posts p set updated_at=t.updated_at from staff_subboard_timestamps t where p.id=t.id;
alter table public.posts add constraint posts_category_check check (
  (board='free' and category is not null and category in ('humor','info','chat','question'))
  or (board='gallery' and (category is null or category in ('meetup','flash','meme','attendance')))
  or (board='staff' and category is not null and category in ('plot','minutes'))
  or (board in ('notice','yb') and category is null)
);
create or replace function private.default_free_topic() returns trigger
language plpgsql set search_path='' as $$
begin
  if new.board='free' and new.category is null then new.category:='chat'; end if;
  if new.board='staff' and new.category is null then new.category:='plot'; end if;
  return new;
end; $$;

create table private.team_roster (
  id uuid primary key default gen_random_uuid(),
  role text not null check(role in ('manager','coach','team_manager','pitcher','catcher','infielder','outfielder')),
  name text not null check(char_length(trim(name)) between 1 and 50),
  jersey_number integer check(jersey_number between 0 and 999),
  sort_order integer not null default 0 check(sort_order>=0),
  photo_post_id uuid references public.posts(id) on delete set null,
  photo_index integer not null default 0 check(photo_index between 0 and 4)
);
alter table private.team_roster enable row level security;
revoke all on private.team_roster from public,anon,authenticated;
create function public.get_team_roster() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if not private.member_approved((select auth.uid())) or not private.can_access_board('yb') then raise exception 'YB membership required'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'role',r.role,'name',r.name,'jersey_number',r.jersey_number,
    'photo_post_id',p.id,'photo',p.images[r.photo_index+1]) order by array_position(array['manager','coach','team_manager','pitcher','catcher','infielder','outfielder'],r.role),r.sort_order,r.name,r.id),'[]'::jsonb)
  into result from private.team_roster r left join public.posts p on p.id=r.photo_post_id and p.board='yb';
  return result;
end; $$;
revoke all on function public.get_team_roster() from public,anon,authenticated;
grant execute on function public.get_team_roster() to authenticated;
commit;

-- Apply after 011. Public humor board and a permission-controlled YB calendar.
begin;
alter table public.posts drop constraint posts_board_check;
alter table public.posts add constraint posts_board_check check(board in ('free','humor','gallery','notice','staff','yb'));
alter table public.posts drop constraint posts_category_check;
alter table public.posts add constraint posts_category_check check (
  (board='free' and category is not null and category in ('humor','info','chat','question'))
  or (board='gallery' and (category is null or category in ('meetup','flash','meme','attendance')))
  or (board='staff' and category is not null and category in ('plot','minutes'))
  or (board in ('humor','notice','yb') and category is null)
);
alter table public.upload_tickets drop constraint upload_tickets_board_check;
alter table public.upload_tickets add constraint upload_tickets_board_check check(board in ('free','humor','gallery','notice','staff','yb'));
alter table private.member_permissions drop constraint member_permissions_board_check;
alter table private.member_permissions add constraint member_permissions_board_check check(board in ('free','humor','gallery','notice','staff','yb'));

create or replace function private.board_permission(p_user uuid,p_board text) returns text
language plpgsql stable security definer set search_path='' as $$
declare override_access text; member_role text;
begin
  if p_board is null or p_board not in ('free','humor','gallery','notice','staff','yb') then return 'deny'; end if;
  if p_user is null then return case when p_board in ('free','humor','gallery','notice') then 'read' else 'deny' end; end if;
  if not private.member_approved(p_user) then return 'deny'; end if;
  if exists(select 1 from private.admins where user_id=p_user) then return 'write'; end if;
  select access into override_access from private.member_permissions where user_id=p_user and board=p_board;
  if found then return override_access; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  if p_board in ('free','humor','gallery') then return 'write'; end if;
  if p_board='notice' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_board='staff' and member_role in ('staff','vice_staff') then return 'write'; end if;
  if p_board='yb' and private.is_yb_member(p_user) then return 'write'; end if;
  return 'deny';
end; $$;

create or replace function public.get_board_permissions() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_object_agg(board,jsonb_build_object('read',access in ('read','write'),'write',access='write'))
  from (select board,private.board_permission((select auth.uid()),board) access
    from unnest(array['free','humor','gallery','notice','staff','yb']) board) permissions;
$$;

create or replace function private.admin_member_snapshot(p_user uuid) returns jsonb
language sql stable set search_path='' as $$
  select jsonb_build_object('id',p.id,'username',a.username,'nickname',p.nickname,'region',p.region,'team',p.team,
    'staff_role',p.staff_role,'status',a.status,'revision',a.revision,'created_at',p.created_at,
    'is_admin',exists(select 1 from private.admins where user_id=p.id),'is_yb_member',private.is_yb_member(p.id),
    'permissions',coalesce((select jsonb_object_agg(board,access) from private.member_permissions where user_id=p.id),'{}'::jsonb),
    'effective', (select jsonb_object_agg(board,private.board_permission(p.id,board)) from unnest(array['free','humor','gallery','notice','staff','yb']) board))
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=p_user;
$$;

create or replace function public.admin_update_member(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_is_admin boolean,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor_admin boolean; current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  actor_admin:=private.is_admin();
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>6
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','humor','gallery','notice','staff','yb') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if not actor_admin and (p_is_admin or exists(select 1 from private.admins where user_id=p_user)) then
    raise exception 'Only administrators may manage administrator accounts';
  end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (p_status<>'approved' or (actor_admin and not p_is_admin) or (not actor_admin and p_staff_role not in ('staff','vice_staff'))) then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;

create or replace function public.approve_member(p_user uuid) returns void
language plpgsql security definer set search_path='' as $$
declare member_settings jsonb; full_permissions jsonb;
begin
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  member_settings:=private.admin_member_snapshot(p_user);
  if member_settings is null then raise exception 'Member not found'; end if;
  select jsonb_object_agg(board,coalesce(member_settings->'permissions'->>board,'default')) into full_permissions
  from unnest(array['free','humor','gallery','notice','staff','yb']) board;
  perform public.admin_update_member(p_user,'approved',member_settings->>'staff_role',(member_settings->>'is_yb_member')::boolean,
    (member_settings->>'is_admin')::boolean,full_permissions,(member_settings->>'revision')::bigint);
end; $$;

create or replace function public.get_board_access() returns text[]
language sql stable security definer set search_path='' as $$
  select coalesce(array_agg(board),'{}'::text[]) from unnest(array['free','humor','gallery','notice','staff','yb']) board where private.can_access_board(board);
$$;

create table private.team_events (
  id uuid primary key default gen_random_uuid(),
  title text not null check(char_length(trim(title)) between 1 and 80),
  event_date date not null,
  event_time time,
  opponent text not null default '' check(char_length(opponent)<=50),
  location text not null default '' check(char_length(location)<=100),
  memo text not null default '' check(char_length(memo)<=1000),
  revision bigint not null default 1,
  created_by uuid references auth.users(id) on delete set null,
  updated_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);
create index team_events_date on private.team_events(event_date) where deleted_at is null;
alter table private.team_events enable row level security;
revoke all on private.team_events from public,anon,authenticated;

create function public.get_team_events(p_from date,p_to date) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if not private.member_approved((select auth.uid())) or not private.can_access_board('yb') then raise exception 'YB membership required'; end if;
  if p_from is null or p_to is null or p_to<p_from or p_to-p_from>370 then raise exception 'Invalid date range'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',id,'title',title,'event_date',event_date,'event_time',event_time,
    'opponent',opponent,'location',location,'memo',memo,'revision',revision) order by event_date,event_time nulls last,id),'[]'::jsonb)
  into result from private.team_events where deleted_at is null and event_date between p_from and p_to;
  return result;
end; $$;
revoke all on function public.get_team_events(date,date) from public,anon,authenticated;
grant execute on function public.get_team_events(date,date) to authenticated;

create function public.save_team_event(p_id uuid,p_revision bigint,p_title text,p_date date,p_time time,p_opponent text,p_location text,p_memo text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare saved private.team_events; actor uuid:=(select auth.uid());
begin
  if not private.can_manage_members() or not private.can_write_board('yb') then raise exception 'Calendar management required'; end if;
  if p_date is null or p_title is null or char_length(trim(p_title)) not between 1 and 80
    or p_opponent is null or char_length(p_opponent)>50 or p_location is null or char_length(p_location)>100
    or p_memo is null or char_length(p_memo)>1000 or p_revision is null then raise exception 'Invalid event'; end if;
  if p_id is null then
    if p_revision<>0 then raise exception 'Invalid event revision'; end if;
    insert into private.team_events(title,event_date,event_time,opponent,location,memo,created_by,updated_by)
    values(trim(p_title),p_date,p_time,trim(p_opponent),trim(p_location),trim(p_memo),actor,actor) returning * into saved;
  else
    select * into saved from private.team_events where id=p_id and deleted_at is null for update;
    if not found then raise exception 'Event not found'; end if;
    if saved.revision<>p_revision then raise exception 'Event changed; reload required'; end if;
    update private.team_events set title=trim(p_title),event_date=p_date,event_time=p_time,opponent=trim(p_opponent),location=trim(p_location),memo=trim(p_memo),
      revision=revision+1,updated_at=now(),updated_by=actor where id=p_id returning * into saved;
  end if;
  return jsonb_build_object('id',saved.id,'title',saved.title,'event_date',saved.event_date,'event_time',saved.event_time,'opponent',saved.opponent,'location',saved.location,'memo',saved.memo,'revision',saved.revision);
end; $$;
revoke all on function public.save_team_event(uuid,bigint,text,date,time,text,text,text) from public,anon,authenticated;
grant execute on function public.save_team_event(uuid,bigint,text,date,time,text,text,text) to authenticated;

create function public.delete_team_event(p_id uuid,p_revision bigint) returns void
language plpgsql security definer set search_path='' as $$
declare current_revision bigint;
begin
  if not private.can_manage_members() or not private.can_write_board('yb') then raise exception 'Calendar management required'; end if;
  select revision into current_revision from private.team_events where id=p_id and deleted_at is null for update;
  if not found then raise exception 'Event not found'; end if;
  if p_revision is null or current_revision<>p_revision then raise exception 'Event changed; reload required'; end if;
  update private.team_events set deleted_at=now(),updated_at=now(),updated_by=(select auth.uid()),revision=revision+1 where id=p_id;
end; $$;
revoke all on function public.delete_team_event(uuid,bigint) from public,anon,authenticated;
grant execute on function public.delete_team_event(uuid,bigint) to authenticated;
commit;

-- Apply after 012. Each submenu has an independent permission; roster is publicly readable.
begin;
alter table private.member_permissions drop constraint member_permissions_board_check;
alter table private.member_permissions add constraint member_permissions_board_check check(board in ('free','humor','gallery','notice','staff','yb','gallery_flash','gallery_attendance','gallery_meetup','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics'));
insert into private.member_permissions(user_id,board,access)
select user_id,menu,access from private.member_permissions p cross join lateral unnest(case p.board when 'gallery' then array['gallery_flash','gallery_attendance','gallery_meetup'] when 'staff' then array['staff_plot','staff_minutes'] when 'yb' then array['yb_holics','yb_calendar'] else array[]::text[] end) menu on conflict do nothing;
delete from private.member_permissions where board in ('gallery','staff','yb');

create function private.post_menu(p_board text,p_category text) returns text
language sql immutable set search_path='' as $$
  select case when p_board='gallery' then case p_category when 'flash' then 'gallery_flash' when 'attendance' then 'gallery_attendance' when 'meme' then 'gallery_flash' when 'meetup' then 'gallery_meetup' else case when p_category is null then 'gallery_meetup' end end
    when p_board='staff' then case when p_category='minutes' then 'staff_minutes' when p_category='plot' or p_category is null then 'staff_plot' end
    when p_board='yb' then 'yb_holics' when p_board in ('free','humor','notice') then p_board end;
$$;
revoke all on function private.post_menu(text,text) from public,anon,authenticated;

create function private.menu_permission(p_user uuid,p_menu text) returns text
language plpgsql stable security definer set search_path='' as $$
declare override_access text; member_role text;
begin
  if p_menu is null or p_menu not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics') then return 'deny'; end if;
  if p_user is null then return case when p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','yb_roster') then 'read' else 'deny' end; end if;
  if not private.member_approved(p_user) then return 'deny'; end if;
  if exists(select 1 from private.admins where user_id=p_user) then return 'write'; end if;
  select access into override_access from private.member_permissions where user_id=p_user and board=p_menu;
  if found then return override_access; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  if p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup') then return 'write'; end if;
  if p_menu='notice' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu in ('staff_plot','staff_minutes') then return case when member_role in ('staff','vice_staff') then 'write' else 'deny' end; end if;
  if p_menu='yb_roster' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu='yb_calendar' then return case when private.is_yb_member(p_user) then case when member_role in ('staff','vice_staff') then 'write' else 'read' end else 'deny' end; end if;
  if private.is_yb_member(p_user) then return 'write'; end if;
  return 'deny';
end; $$;
revoke all on function private.menu_permission(uuid,text) from public,anon,authenticated;

create or replace function private.board_permission(p_user uuid,p_board text) returns text
language plpgsql stable security definer set search_path='' as $$
declare modes text[];
begin
  if p_board='gallery' then select array_agg(private.menu_permission(p_user,menu)) into modes from unnest(array['gallery_flash','gallery_attendance','gallery_meetup']) menu;
  elsif p_board='staff' then select array_agg(private.menu_permission(p_user,menu)) into modes from unnest(array['staff_plot','staff_minutes']) menu;
  else return private.menu_permission(p_user,case when p_board='yb' then 'yb_holics' else p_board end); end if;
  return case when 'write'=any(modes) then 'write' when 'read'=any(modes) then 'read' else 'deny' end;
end; $$;

create function private.can_read_post_menu(p_board text,p_category text) returns boolean
language sql stable security definer set search_path='' as $$ select private.menu_permission((select auth.uid()),private.post_menu(p_board,p_category)) in ('read','write'); $$;
create function private.can_write_post_menu(p_board text,p_category text) returns boolean
language sql stable security definer set search_path='' as $$ select private.menu_permission((select auth.uid()),private.post_menu(p_board,p_category))='write'; $$;
revoke all on function private.can_read_post_menu(text,text),private.can_write_post_menu(text,text) from public,anon,authenticated;
grant execute on function private.can_read_post_menu(text,text) to anon,authenticated;
grant execute on function private.can_write_post_menu(text,text) to authenticated;

create function public.get_menu_permissions() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_object_agg(menu,jsonb_build_object('read',mode in ('read','write'),'write',mode='write')) from
    (select menu,private.menu_permission((select auth.uid()),menu) mode from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics']) menu) permissions;
$$;
revoke all on function public.get_menu_permissions() from public,anon,authenticated;
grant execute on function public.get_menu_permissions() to anon,authenticated;

drop policy posts_read on public.posts;
create policy posts_read on public.posts for select to anon,authenticated using(private.can_read_post_menu(board,category));
drop policy posts_write on public.posts;
create policy posts_write on public.posts for insert to authenticated with check(author_id=(select auth.uid()) and private.can_write_post_menu(board,category));
drop policy posts_edit on public.posts;
create policy posts_edit on public.posts for update to authenticated using(author_id=(select auth.uid()) and private.can_write_post_menu(board,category)) with check(author_id=(select auth.uid()) and private.can_write_post_menu(board,category));
drop policy comments_write on public.comments;
create policy comments_write on public.comments for insert to authenticated with check(author_id=(select auth.uid()) and exists(select 1 from public.posts p where p.id=post_id and private.can_write_post_menu(p.board,p.category)));

create function public.member_can_read_post_menu(p_user uuid,p_board text,p_category text) returns boolean
language sql stable security definer set search_path='' as $$ select private.menu_permission(p_user,private.post_menu(p_board,p_category)) in ('read','write'); $$;
create function public.member_can_write_post_menu(p_user uuid,p_board text,p_category text) returns boolean
language sql stable security definer set search_path='' as $$ select private.menu_permission(p_user,private.post_menu(p_board,p_category))='write'; $$;
revoke all on function public.member_can_read_post_menu(uuid,text,text),public.member_can_write_post_menu(uuid,text,text) from public,anon,authenticated;
grant execute on function public.member_can_read_post_menu(uuid,text,text),public.member_can_write_post_menu(uuid,text,text) to service_role;

alter table public.upload_tickets add column category text;
create function public.reserve_menu_upload(p_owner uuid,p_public_id text,p_board text,p_category text) returns void
language plpgsql security definer set search_path='' as $$
begin
  if private.menu_permission(p_owner,private.post_menu(p_board,p_category))<>'write' then raise exception 'Board write denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_owner::text,0));
  if (select count(*) from public.upload_tickets where owner_id=p_owner and created_at>now()-interval '1 hour')>=30 or
    (select count(*) from public.upload_tickets where owner_id=p_owner and created_at>now()-interval '1 day')>=100 then raise exception 'Upload quota exceeded'; end if;
  insert into public.upload_tickets(public_id,owner_id,board,category,delivery_type) values(p_public_id,p_owner,p_board,p_category,case when p_board in ('staff','yb') then 'authenticated' else 'upload' end);
end; $$;
revoke all on function public.reserve_menu_upload(uuid,text,text,text) from public,anon,authenticated;
grant execute on function public.reserve_menu_upload(uuid,text,text,text) to service_role;

create or replace function public.get_team_roster() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if private.menu_permission((select auth.uid()),'yb_roster') not in ('read','write') then raise exception 'Roster access required'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'role',r.role,'name',r.name,'jersey_number',r.jersey_number,
    'photo_post_id',p.id,'photo_private',p.board in ('staff','yb'),'photo',p.images[r.photo_index+1]) order by array_position(array['manager','coach','team_manager','pitcher','catcher','infielder','outfielder'],r.role),r.sort_order,r.name,r.id),'[]'::jsonb)
  into result from private.team_roster r left join public.posts p on p.id=r.photo_post_id and private.can_read_post_menu(p.board,p.category);
  return result;
end; $$;
grant execute on function public.get_team_roster() to anon,authenticated;

create or replace function private.admin_member_snapshot(p_user uuid) returns jsonb
language sql stable set search_path='' as $$
  select jsonb_build_object('id',p.id,'username',a.username,'nickname',p.nickname,'region',p.region,'team',p.team,
    'staff_role',p.staff_role,'status',a.status,'revision',a.revision,'created_at',p.created_at,
    'is_admin',exists(select 1 from private.admins where user_id=p.id),'is_yb_member',private.is_yb_member(p.id),
    'permissions',coalesce((select jsonb_object_agg(board,access) from private.member_permissions where user_id=p.id),'{}'::jsonb),
    'effective', (select jsonb_object_agg(board,private.menu_permission(p.id,board)) from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics']) board))
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=p_user;
$$;

create or replace function public.admin_update_member(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_is_admin boolean,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor_admin boolean; current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  actor_admin:=private.is_admin();
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>11
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if not actor_admin and (p_is_admin or exists(select 1 from private.admins where user_id=p_user)) then
    raise exception 'Only administrators may manage administrator accounts';
  end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (p_status<>'approved' or (actor_admin and not p_is_admin) or (not actor_admin and p_staff_role not in ('staff','vice_staff'))) then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;

create or replace function public.approve_member(p_user uuid) returns void
language plpgsql security definer set search_path='' as $$
declare member_settings jsonb; full_permissions jsonb;
begin
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  member_settings:=private.admin_member_snapshot(p_user);
  if member_settings is null then raise exception 'Member not found'; end if;
  select jsonb_object_agg(board,coalesce(member_settings->'permissions'->>board,'default')) into full_permissions
  from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics']) board;
  perform public.admin_update_member(p_user,'approved',member_settings->>'staff_role',(member_settings->>'is_yb_member')::boolean,
    (member_settings->>'is_admin')::boolean,full_permissions,(member_settings->>'revision')::bigint);
end; $$;

create or replace function public.get_team_events(p_from date,p_to date) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if private.menu_permission((select auth.uid()),'yb_calendar') not in ('read','write') then raise exception 'YB membership required'; end if;
  if p_from is null or p_to is null or p_to<p_from or p_to-p_from>370 then raise exception 'Invalid date range'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',id,'title',title,'event_date',event_date,'event_time',event_time,
    'opponent',opponent,'location',location,'memo',memo,'revision',revision) order by event_date,event_time nulls last,id),'[]'::jsonb)
  into result from private.team_events where deleted_at is null and event_date between p_from and p_to;
  return result;
end; $$;

create or replace function public.save_team_event(p_id uuid,p_revision bigint,p_title text,p_date date,p_time time,p_opponent text,p_location text,p_memo text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare saved private.team_events; actor uuid:=(select auth.uid());
begin
  if private.menu_permission((select auth.uid()),'yb_calendar')<>'write' then raise exception 'Calendar management required'; end if;
  if p_date is null or p_title is null or char_length(trim(p_title)) not between 1 and 80
    or p_opponent is null or char_length(p_opponent)>50 or p_location is null or char_length(p_location)>100
    or p_memo is null or char_length(p_memo)>1000 or p_revision is null then raise exception 'Invalid event'; end if;
  if p_id is null then
    if p_revision<>0 then raise exception 'Invalid event revision'; end if;
    insert into private.team_events(title,event_date,event_time,opponent,location,memo,created_by,updated_by)
    values(trim(p_title),p_date,p_time,trim(p_opponent),trim(p_location),trim(p_memo),actor,actor) returning * into saved;
  else
    select * into saved from private.team_events where id=p_id and deleted_at is null for update;
    if not found then raise exception 'Event not found'; end if;
    if saved.revision<>p_revision then raise exception 'Event changed; reload required'; end if;
    update private.team_events set title=trim(p_title),event_date=p_date,event_time=p_time,opponent=trim(p_opponent),location=trim(p_location),memo=trim(p_memo),
      revision=revision+1,updated_at=now(),updated_by=actor where id=p_id returning * into saved;
  end if;
  return jsonb_build_object('id',saved.id,'title',saved.title,'event_date',saved.event_date,'event_time',saved.event_time,'opponent',saved.opponent,'location',saved.location,'memo',saved.memo,'revision',saved.revision);
end; $$;

create or replace function public.delete_team_event(p_id uuid,p_revision bigint) returns void
language plpgsql security definer set search_path='' as $$
declare current_revision bigint;
begin
  if private.menu_permission((select auth.uid()),'yb_calendar')<>'write' then raise exception 'Calendar management required'; end if;
  select revision into current_revision from private.team_events where id=p_id and deleted_at is null for update;
  if not found then raise exception 'Event not found'; end if;
  if p_revision is null or current_revision<>p_revision then raise exception 'Event changed; reload required'; end if;
  update private.team_events set deleted_at=now(),updated_at=now(),updated_by=(select auth.uid()),revision=revision+1 where id=p_id;
end; $$;
commit;

-- Apply after 013. Roster writing is controlled by the yb_roster submenu permission.
begin;
alter table private.team_roster
  add column photo_url text,
  add column revision bigint not null default 1 check(revision>0),
  add column updated_at timestamptz not null default now(),
  add column updated_by uuid references auth.users(id) on delete set null,
  add column deleted_at timestamptz;
alter table public.upload_tickets drop constraint upload_tickets_board_check;
alter table public.upload_tickets add constraint upload_tickets_board_check check(board in ('free','humor','gallery','notice','staff','yb','yb_roster'));

create function public.member_can_write_menu(p_user uuid,p_menu text) returns boolean
language sql stable security definer set search_path='' as $$ select private.menu_permission(p_user,p_menu)='write'; $$;
revoke all on function public.member_can_write_menu(uuid,text) from public,anon,authenticated;
grant execute on function public.member_can_write_menu(uuid,text) to service_role;

create function public.reserve_roster_upload(p_owner uuid,p_public_id text) returns void
language plpgsql security definer set search_path='' as $$
begin
  if private.menu_permission(p_owner,'yb_roster')<>'write' then raise exception 'Roster management required'; end if;
  if p_public_id is null or p_public_id not like 'community/'||p_owner::text||'/%' then raise exception 'Invalid asset'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_owner::text,0));
  if (select count(*) from public.upload_tickets where owner_id=p_owner and created_at>now()-interval '1 hour')>=30 or
    (select count(*) from public.upload_tickets where owner_id=p_owner and created_at>now()-interval '1 day')>=100 then raise exception 'Upload quota exceeded'; end if;
  insert into public.upload_tickets(public_id,owner_id,board,delivery_type) values(p_public_id,p_owner,'yb_roster','upload');
end; $$;
revoke all on function public.reserve_roster_upload(uuid,text) from public,anon,authenticated;
grant execute on function public.reserve_roster_upload(uuid,text) to service_role;

create function public.save_team_roster(p_id uuid,p_revision bigint,p_role text,p_name text,p_number integer,p_sort_order integer,p_photo_url text,p_remove_photo boolean) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); current_row private.team_roster; saved private.team_roster; next_photo text;
begin
  if private.menu_permission(actor,'yb_roster')<>'write' then raise exception 'Roster management required'; end if;
  if p_role is null or p_role not in ('manager','coach','team_manager','pitcher','catcher','infielder','outfielder') or
    p_name is null or char_length(trim(p_name)) not between 1 and 50 or
    (p_number is not null and p_number not between 0 and 999) or p_sort_order is null or p_sort_order<0 or
    p_remove_photo is null or p_revision is null then raise exception 'Invalid roster values'; end if;
  if p_id is not null then
    select * into current_row from private.team_roster where id=p_id and deleted_at is null for update;
    if not found or current_row.revision<>p_revision then raise exception 'Roster changed'; end if;
  elsif p_revision<>0 then raise exception 'Roster changed'; end if;
  next_photo:=case when p_remove_photo then null else coalesce(nullif(p_photo_url,''),current_row.photo_url) end;
  if next_photo is not null and next_photo is distinct from current_row.photo_url and not exists(
    select 1 from public.upload_tickets where owner_id=actor and board='yb_roster' and delivery_type='upload'
      and secure_url=next_photo and verified_at is not null and format in ('jpg','png','webp')
  ) then raise exception 'Verified roster photo required'; end if;
  if p_id is null then
    insert into private.team_roster(role,name,jersey_number,sort_order,photo_url,updated_by)
    values(p_role,trim(p_name),p_number,p_sort_order,next_photo,actor) returning * into saved;
  else
    update private.team_roster set role=p_role,name=trim(p_name),jersey_number=p_number,sort_order=p_sort_order,
      photo_url=next_photo,
      photo_post_id=case when p_remove_photo or next_photo is not null then null else photo_post_id end,
      photo_index=case when p_remove_photo or next_photo is not null then 0 else photo_index end,
      revision=revision+1,updated_at=now(),updated_by=actor where id=p_id returning * into saved;
  end if;
  return jsonb_build_object('id',saved.id,'revision',saved.revision);
end; $$;
revoke all on function public.save_team_roster(uuid,bigint,text,text,integer,integer,text,boolean) from public,anon,authenticated;
grant execute on function public.save_team_roster(uuid,bigint,text,text,integer,integer,text,boolean) to authenticated;

create function public.delete_team_roster(p_id uuid,p_revision bigint) returns void
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); current_revision bigint;
begin
  if private.menu_permission(actor,'yb_roster')<>'write' then raise exception 'Roster management required'; end if;
  select revision into current_revision from private.team_roster where id=p_id and deleted_at is null for update;
  if not found or p_revision is null or current_revision<>p_revision then raise exception 'Roster changed'; end if;
  update private.team_roster set deleted_at=now(),updated_at=now(),updated_by=actor,revision=revision+1 where id=p_id;
end; $$;
revoke all on function public.delete_team_roster(uuid,bigint) from public,anon,authenticated;
grant execute on function public.delete_team_roster(uuid,bigint) to authenticated;

create or replace function public.get_team_roster() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if private.menu_permission((select auth.uid()),'yb_roster') not in ('read','write') then raise exception 'Roster access required'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'role',r.role,'name',r.name,'jersey_number',r.jersey_number,
    'sort_order',r.sort_order,'revision',r.revision,'photo_url',r.photo_url,
    'photo_post_id',case when r.photo_url is null then p.id end,
    'photo_private',case when r.photo_url is not null then false else coalesce(p.board in ('staff','yb'),false) end,
    'photo',coalesce(r.photo_url,p.images[r.photo_index+1]))
    order by array_position(array['manager','coach','team_manager','pitcher','catcher','infielder','outfielder'],r.role),r.sort_order,r.name,r.id),'[]'::jsonb)
  into result from private.team_roster r left join public.posts p on p.id=r.photo_post_id and private.can_read_post_menu(p.board,p.category)
  where r.deleted_at is null;
  return result;
end; $$;
revoke all on function public.get_team_roster() from public,anon,authenticated;
grant execute on function public.get_team_roster() to anon,authenticated;
commit;

-- Apply after 014. Only administrators, staff, vice-staff and YB directors/managers may edit the roster.
begin;
alter table public.profiles add column yb_role text not null default 'member' check(yb_role in ('member','director','manager'));
-- Existing column-level update grants do not permit members to change yb_role.
create function private.roster_editor_role(p_user uuid) returns boolean
language sql stable security definer set search_path='' as $$
  select exists(select 1 from private.admins where user_id=p_user)
    or exists(select 1 from public.profiles where id=p_user and (
      staff_role in ('staff','vice_staff') or (private.is_yb_member(p_user) and yb_role in ('director','manager'))
    ));
$$;
revoke all on function private.roster_editor_role(uuid) from public,anon,authenticated;
update private.member_permissions set access='read' where board='yb_roster' and access='write' and not private.roster_editor_role(user_id);

create or replace function private.menu_permission(p_user uuid,p_menu text) returns text
language plpgsql stable security definer set search_path='' as $$
declare override_access text; member_role text;
begin
  if p_menu is null or p_menu not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics') then return 'deny'; end if;
  if p_user is null then return case when p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','yb_roster') then 'read' else 'deny' end; end if;
  if not private.member_approved(p_user) then return 'deny'; end if;
  if exists(select 1 from private.admins where user_id=p_user) then return 'write'; end if;
  select access into override_access from private.member_permissions where user_id=p_user and board=p_menu;
  if found then return case when p_menu='yb_roster' and override_access='write' and not private.roster_editor_role(p_user) then 'read' else override_access end; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  if p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup') then return 'write'; end if;
  if p_menu='notice' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu in ('staff_plot','staff_minutes') then return case when member_role in ('staff','vice_staff') then 'write' else 'deny' end; end if;
  if p_menu='yb_roster' then return case when private.roster_editor_role(p_user) then 'write' else 'read' end; end if;
  if p_menu='yb_calendar' then return case when private.is_yb_member(p_user) then case when member_role in ('staff','vice_staff') then 'write' else 'read' end else 'deny' end; end if;
  if private.is_yb_member(p_user) then return 'write'; end if;
  return 'deny';
end; $$;

create or replace function private.admin_member_snapshot(p_user uuid) returns jsonb
language sql stable set search_path='' as $$
  select jsonb_build_object('id',p.id,'username',a.username,'nickname',p.nickname,'region',p.region,'team',p.team,
    'staff_role',p.staff_role,'yb_role',case when private.is_yb_member(p.id) then p.yb_role else 'member' end,'status',a.status,'revision',a.revision,'created_at',p.created_at,
    'is_admin',exists(select 1 from private.admins where user_id=p.id),'is_yb_member',private.is_yb_member(p.id),
    'permissions',coalesce((select jsonb_object_agg(board,access) from private.member_permissions where user_id=p.id),'{}'::jsonb),
    'effective', (select jsonb_object_agg(board,private.menu_permission(p.id,board)) from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics']) board))
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=p_user;
$$;

create or replace function public.get_my_membership() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('username',a.username,'nickname',p.nickname,'team',p.team,'region',p.region,
    'status',a.status,'created_at',p.created_at,'staff_role',p.staff_role,
    'yb_role',case when private.is_yb_member(p.id) then p.yb_role else 'member' end,'is_yb_member',private.is_yb_member(p.id),'is_admin',private.is_admin(),'can_manage_members',private.can_manage_members())
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=(select auth.uid());
$$;

drop function public.admin_update_member(uuid,text,text,boolean,boolean,jsonb,bigint);
create or replace function public.admin_update_member(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_yb_role text,p_is_admin boolean,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor_admin boolean; current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  actor_admin:=private.is_admin();
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_yb_role is null or p_yb_role not in ('member','director','manager')
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>11
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  if not p_is_yb and p_yb_role<>'member' then raise exception 'YB role requires membership'; end if;
  if p_permissions->>'yb_roster'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff') or (p_is_yb and p_yb_role in ('director','manager'))) then raise exception 'Roster role required'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if not actor_admin and (p_is_admin or exists(select 1 from private.admins where user_id=p_user)) then
    raise exception 'Only administrators may manage administrator accounts';
  end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (p_status<>'approved' or (actor_admin and not p_is_admin) or (not actor_admin and p_staff_role not in ('staff','vice_staff'))) then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role,yb_role=p_yb_role where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;

revoke all on function public.admin_update_member(uuid,text,text,boolean,text,boolean,jsonb,bigint) from public,anon,authenticated;
grant execute on function public.admin_update_member(uuid,text,text,boolean,text,boolean,jsonb,bigint) to authenticated;

create or replace function public.approve_member(p_user uuid) returns void
language plpgsql security definer set search_path='' as $$
declare member_settings jsonb; full_permissions jsonb;
begin
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  member_settings:=private.admin_member_snapshot(p_user);
  if member_settings is null then raise exception 'Member not found'; end if;
  select jsonb_object_agg(board,coalesce(member_settings->'permissions'->>board,'default')) into full_permissions
  from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics']) board;
  perform public.admin_update_member(p_user,'approved',member_settings->>'staff_role',(member_settings->>'is_yb_member')::boolean,
    coalesce(member_settings->>'yb_role','member'),(member_settings->>'is_admin')::boolean,full_permissions,(member_settings->>'revision')::bigint);
end; $$;
commit;

-- Apply after 015. Timed account restrictions use [start, end) and expire without a background job.
begin;
alter table private.member_accounts add column restriction_start timestamptz,
  add column restriction_end timestamptz,
  add column restriction_reason text not null default '' check(char_length(restriction_reason)<=300),
  add constraint member_restriction_dates check(
    (restriction_start is null and restriction_end is null) or
    (restriction_start is not null and restriction_end is not null and isfinite(restriction_start) and isfinite(restriction_end) and restriction_end>restriction_start)
  );
create function private.restriction_active(p_user uuid) returns boolean
language sql stable security definer set search_path='' as $$
  select coalesce((select status='suspended' or (status='approved' and restriction_start<=now() and now()<restriction_end)
    from private.member_accounts where user_id=p_user),false);
$$;
revoke all on function private.restriction_active(uuid) from public,anon,authenticated;
create or replace function private.member_approved(p_user uuid) returns boolean
language sql stable security definer set search_path='' as $$
  select exists(select 1 from private.member_accounts where user_id=p_user and status='approved') and not private.restriction_active(p_user);
$$;

create or replace function private.admin_member_snapshot(p_user uuid) returns jsonb
language sql stable set search_path='' as $$
  select jsonb_build_object('id',p.id,'username',a.username,'nickname',p.nickname,'region',p.region,'team',p.team,
    'staff_role',p.staff_role,'yb_role',case when private.is_yb_member(p.id) then p.yb_role else 'member' end,'status',a.status,'revision',a.revision,'created_at',p.created_at,'restriction_start',a.restriction_start,'restriction_end',a.restriction_end,'restriction_reason',a.restriction_reason,'is_restricted',private.restriction_active(p.id),
    'is_admin',exists(select 1 from private.admins where user_id=p.id),'is_yb_member',private.is_yb_member(p.id),
    'permissions',coalesce((select jsonb_object_agg(board,access) from private.member_permissions where user_id=p.id),'{}'::jsonb),
    'effective', (select jsonb_object_agg(board,private.menu_permission(p.id,board)) from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics']) board))
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=p_user;
$$;

create or replace function public.get_my_membership() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('username',a.username,'nickname',p.nickname,'team',p.team,'region',p.region,
    'status',a.status,'revision',a.revision,'server_time',now(),'restriction_start',a.restriction_start,'restriction_end',a.restriction_end,'restriction_reason',a.restriction_reason,'is_restricted',private.restriction_active(p.id),'created_at',p.created_at,'staff_role',p.staff_role,
    'yb_role',case when private.is_yb_member(p.id) then p.yb_role else 'member' end,'is_yb_member',private.is_yb_member(p.id),'is_admin',private.is_admin(),'can_manage_members',private.can_manage_members())
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=(select auth.uid());
$$;

create or replace function public.admin_list_members(p_query text default '',p_status text default null,p_limit integer default 20,p_offset integer default 0) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare query_text text; result jsonb;
begin
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  if p_query is null or char_length(p_query)>100 or p_limit is null or p_limit not between 1 and 50 or p_offset is null or p_offset not between 0 and 1000000
    or (p_status is not null and p_status not in ('pending','approved','rejected','suspended')) then raise exception 'Invalid filter'; end if;
  query_text:=lower(trim(p_query));
  with filtered as (
    select p.id,p.created_at,a.status from public.profiles p join private.member_accounts a on a.user_id=p.id
    where (p_status is null or
      (p_status='approved' and a.status='approved' and not private.restriction_active(p.id)) or
      (p_status='suspended' and private.restriction_active(p.id)) or
      (p_status in ('pending','rejected') and a.status=p_status))
    and (query_text='' or strpos(lower(a.username||' '||p.nickname||' '||coalesce(p.region,'')),query_text)>0)
  ), page as (select * from filtered order by created_at desc,id limit p_limit offset p_offset)
  select jsonb_build_object('members',coalesce((select jsonb_agg(private.admin_member_snapshot(id) order by created_at desc,id) from page),'[]'::jsonb),
    'total',(select count(*) from filtered),'stats', (select jsonb_build_object('pending',count(*) filter(where status='pending'),
      'approved',count(*) filter(where status='approved' and not private.restriction_active(user_id)),
      'rejected',count(*) filter(where status='rejected'),'suspended',count(*) filter(where private.restriction_active(user_id))) from private.member_accounts)) into result;
  return result;
end; $$;

create function private.lock_restriction_target(p_user uuid,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare target private.member_accounts; actor uuid:=(select auth.uid());
begin
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  if p_user is null or p_revision is null then raise exception 'Invalid member settings'; end if;
  select * into target from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if target.revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if target.status not in ('approved','suspended') then raise exception 'Approved member required'; end if;
  if actor=p_user then raise exception 'Cannot restrict your own account'; end if;
  if not private.is_admin() and exists(select 1 from private.admins where user_id=p_user) then raise exception 'Only administrators may manage administrator accounts'; end if;
  return private.admin_member_snapshot(p_user);
end; $$;
revoke all on function private.lock_restriction_target(uuid,bigint) from public,anon,authenticated;

create function public.admin_set_restriction(p_user uuid,p_start timestamptz,p_end timestamptz,p_reason text,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare previous jsonb; updated jsonb;
begin
  previous:=private.lock_restriction_target(p_user,p_revision);
  if p_start is null or p_end is null or not isfinite(p_start) or not isfinite(p_end) or p_end<=p_start or p_end<=now()
    or p_reason is null or char_length(p_reason)>300 then raise exception 'Invalid restriction dates'; end if;
  if exists(select 1 from private.admins where user_id=p_user)
    and (select count(*) from private.admins where private.member_approved(user_id))<=1 then raise exception 'Cannot restrict final administrator'; end if;
  update private.member_accounts set status='approved',restriction_start=p_start,restriction_end=p_end,restriction_reason=trim(p_reason),revision=revision+1 where user_id=p_user;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values((select auth.uid()),p_user,jsonb_build_object('action','restriction_set','before',previous,'after',updated));
  return updated;
end; $$;
revoke all on function public.admin_set_restriction(uuid,timestamptz,timestamptz,text,bigint) from public,anon,authenticated;
grant execute on function public.admin_set_restriction(uuid,timestamptz,timestamptz,text,bigint) to authenticated;

create function public.admin_clear_restriction(p_user uuid,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare previous jsonb; updated jsonb;
begin
  previous:=private.lock_restriction_target(p_user,p_revision);
  update private.member_accounts set status='approved',restriction_start=null,restriction_end=null,restriction_reason='',revision=revision+1 where user_id=p_user;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values((select auth.uid()),p_user,jsonb_build_object('action','restriction_clear','before',previous,'after',updated));
  return updated;
end; $$;
revoke all on function public.admin_clear_restriction(uuid,bigint) from public,anon,authenticated;
grant execute on function public.admin_clear_restriction(uuid,bigint) to authenticated;
commit;

-- Apply after 016. Staff and vice-staff may use the Holics board without YB membership.
begin;
create or replace function private.menu_permission(p_user uuid,p_menu text) returns text
language plpgsql stable security definer set search_path='' as $$
declare override_access text; member_role text;
begin
  if p_menu is null or p_menu not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics') then return 'deny'; end if;
  if p_user is null then return case when p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','yb_roster') then 'read' else 'deny' end; end if;
  if not private.member_approved(p_user) then return 'deny'; end if;
  if exists(select 1 from private.admins where user_id=p_user) then return 'write'; end if;
  select access into override_access from private.member_permissions where user_id=p_user and board=p_menu;
  if found then return case when p_menu='yb_roster' and override_access='write' and not private.roster_editor_role(p_user) then 'read' else override_access end; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  if p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup') then return 'write'; end if;
  if p_menu='notice' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu in ('staff_plot','staff_minutes') then return case when member_role in ('staff','vice_staff') then 'write' else 'deny' end; end if;
  if p_menu='yb_roster' then return case when private.roster_editor_role(p_user) then 'write' else 'read' end; end if;
  if p_menu='yb_calendar' then return case when private.is_yb_member(p_user) then case when member_role in ('staff','vice_staff') then 'write' else 'read' end else 'deny' end; end if;
  if member_role in ('staff','vice_staff') or private.is_yb_member(p_user) then return 'write'; end if;
  return 'deny';
end; $$;
commit;

-- Apply after 017. Calendar reading is public; writing, restrictions and explicit overrides remain enforced.
begin;
create or replace function private.menu_permission(p_user uuid,p_menu text) returns text
language plpgsql stable security definer set search_path='' as $$
declare override_access text; member_role text;
begin
  if p_menu is null or p_menu not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics') then return 'deny'; end if;
  if p_user is null then return case when p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','yb_roster','yb_calendar') then 'read' else 'deny' end; end if;
  if not private.member_approved(p_user) then return 'deny'; end if;
  if exists(select 1 from private.admins where user_id=p_user) then return 'write'; end if;
  select access into override_access from private.member_permissions where user_id=p_user and board=p_menu;
  if found then return case when p_menu='yb_roster' and override_access='write' and not private.roster_editor_role(p_user) then 'read' else override_access end; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  if p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup') then return 'write'; end if;
  if p_menu='notice' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu in ('staff_plot','staff_minutes') then return case when member_role in ('staff','vice_staff') then 'write' else 'deny' end; end if;
  if p_menu='yb_roster' then return case when private.roster_editor_role(p_user) then 'write' else 'read' end; end if;
  if p_menu='yb_calendar' then return case when private.is_yb_member(p_user) and member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if member_role in ('staff','vice_staff') or private.is_yb_member(p_user) then return 'write'; end if;
  return 'deny';
end; $$;

create or replace function public.get_team_events(p_from date,p_to date) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if private.menu_permission((select auth.uid()),'yb_calendar') not in ('read','write') then raise exception 'Calendar access required'; end if;
  if p_from is null or p_to is null or p_to<p_from or p_to-p_from>370 then raise exception 'Invalid date range'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',id,'title',title,'event_date',event_date,'event_time',event_time,
    'opponent',opponent,'location',location,'memo',memo,'revision',revision) order by event_date,event_time nulls last,id),'[]'::jsonb)
  into result from private.team_events where deleted_at is null and event_date between p_from and p_to;
  return result;
end; $$;
revoke all on function public.get_team_events(date,date) from public,anon,authenticated;
grant execute on function public.get_team_events(date,date) to anon,authenticated;
commit;

-- Apply after 018. Member managers can change the supported KBO team in the same revision-protected transaction.
begin;
drop function public.admin_update_member(uuid,text,text,boolean,text,boolean,jsonb,bigint);
create or replace function public.admin_update_member(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_yb_role text,p_is_admin boolean,p_team text,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor_admin boolean; current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  actor_admin:=private.is_admin();
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_yb_role is null or p_yb_role not in ('member','director','manager')
    or (p_team is not null and p_team not in ('kia','samsung','lg','doosan','kt','ssg','lotte','hanwha','nc','kiwoom'))
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>11
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  if not p_is_yb and p_yb_role<>'member' then raise exception 'YB role requires membership'; end if;
  if p_permissions->>'yb_roster'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff') or (p_is_yb and p_yb_role in ('director','manager'))) then raise exception 'Roster role required'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if not actor_admin and (p_is_admin or exists(select 1 from private.admins where user_id=p_user)) then
    raise exception 'Only administrators may manage administrator accounts';
  end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (p_status<>'approved' or (actor_admin and not p_is_admin) or (not actor_admin and p_staff_role not in ('staff','vice_staff'))) then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role,yb_role=p_yb_role,team=p_team where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;

revoke all on function public.admin_update_member(uuid,text,text,boolean,text,boolean,text,jsonb,bigint) from public,anon,authenticated;
grant execute on function public.admin_update_member(uuid,text,text,boolean,text,boolean,text,jsonb,bigint) to authenticated;

create or replace function public.approve_member(p_user uuid) returns void
language plpgsql security definer set search_path='' as $$
declare member_settings jsonb; full_permissions jsonb;
begin
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  member_settings:=private.admin_member_snapshot(p_user);
  if member_settings is null then raise exception 'Member not found'; end if;
  select jsonb_object_agg(board,coalesce(member_settings->'permissions'->>board,'default')) into full_permissions
  from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics']) board;
  perform public.admin_update_member(p_user,'approved',member_settings->>'staff_role',(member_settings->>'is_yb_member')::boolean,
    coalesce(member_settings->>'yb_role','member'),(member_settings->>'is_admin')::boolean,member_settings->>'team',full_permissions,(member_settings->>'revision')::bigint);
end; $$;
commit;

-- Apply after 019. Moderator recruitment posts and one automatic RSVP comment per member.
begin;

alter table public.posts drop constraint posts_board_check;
alter table public.posts add constraint posts_board_check check(board in ('free','humor','gallery','notice','staff','yb','recruit'));

alter table public.upload_tickets drop constraint upload_tickets_board_check;
alter table public.upload_tickets add constraint upload_tickets_board_check check(board in ('free','humor','gallery','notice','staff','yb','yb_roster','recruit'));

alter table private.member_permissions drop constraint member_permissions_board_check;
alter table private.member_permissions add constraint member_permissions_board_check check(board in ('free','humor','gallery','notice','staff','yb','gallery_flash','gallery_attendance','gallery_meetup','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit'));

alter table public.posts drop constraint posts_category_check;
alter table public.posts add constraint posts_category_check check (
  (board='free' and category is not null and category in ('humor','info','chat','question'))
  or (board='gallery' and (category is null or category in ('meetup','flash','meme','attendance')))
  or (board='staff' and category is not null and category in ('plot','minutes'))
  or (board in ('humor','notice','yb','recruit') and category is null));

create or replace function private.post_menu(p_board text,p_category text) returns text
language sql immutable set search_path='' as $$
  select case when p_board='gallery' then case p_category when 'flash' then 'gallery_flash' when 'attendance' then 'gallery_attendance' when 'meme' then 'gallery_flash' when 'meetup' then 'gallery_meetup' else case when p_category is null then 'gallery_meetup' end end
    when p_board='staff' then case when p_category='minutes' then 'staff_minutes' when p_category='plot' or p_category is null then 'staff_plot' end
    when p_board='yb' then 'yb_holics' when p_board in ('free','humor','notice','recruit') then p_board end;
$$;

create or replace function private.menu_permission(p_user uuid,p_menu text) returns text
language plpgsql stable security definer set search_path='' as $$
declare override_access text; member_role text;
begin
  if p_menu is null or p_menu not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit') then return 'deny'; end if;
  if p_user is null then return case when p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','yb_roster','yb_calendar','recruit') then 'read' else 'deny' end; end if;
  if not private.member_approved(p_user) then return 'deny'; end if;
  if exists(select 1 from private.admins where user_id=p_user) then return 'write'; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  select access into override_access from private.member_permissions where user_id=p_user and board=p_menu;
  if found then return case when p_menu='yb_roster' and override_access='write' and not private.roster_editor_role(p_user) then 'read' when p_menu='recruit' and override_access='write' and member_role not in ('staff','vice_staff') then 'read' else override_access end; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  if p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup') then return 'write'; end if;
  if p_menu='recruit' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu='notice' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu in ('staff_plot','staff_minutes') then return case when member_role in ('staff','vice_staff') then 'write' else 'deny' end; end if;
  if p_menu='yb_roster' then return case when private.roster_editor_role(p_user) then 'write' else 'read' end; end if;
  if p_menu='yb_calendar' then return case when private.is_yb_member(p_user) and member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if member_role in ('staff','vice_staff') or private.is_yb_member(p_user) then return 'write'; end if;
  return 'deny';
end; $$;

create or replace function public.get_menu_permissions() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_object_agg(menu,jsonb_build_object('read',mode in ('read','write'),'write',mode='write')) from
    (select menu,private.menu_permission((select auth.uid()),menu) mode from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit']) menu) permissions;
$$;

create or replace function private.admin_member_snapshot(p_user uuid) returns jsonb
language sql stable set search_path='' as $$
  select jsonb_build_object('id',p.id,'username',a.username,'nickname',p.nickname,'region',p.region,'team',p.team,
    'staff_role',p.staff_role,'yb_role',case when private.is_yb_member(p.id) then p.yb_role else 'member' end,'status',a.status,'revision',a.revision,'created_at',p.created_at,'restriction_start',a.restriction_start,'restriction_end',a.restriction_end,'restriction_reason',a.restriction_reason,'is_restricted',private.restriction_active(p.id),
    'is_admin',exists(select 1 from private.admins where user_id=p.id),'is_yb_member',private.is_yb_member(p.id),
    'permissions',coalesce((select jsonb_object_agg(board,access) from private.member_permissions where user_id=p.id),'{}'::jsonb),
    'effective', (select jsonb_object_agg(board,private.menu_permission(p.id,board)) from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit']) board))
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=p_user;
$$;

create or replace function public.approve_member(p_user uuid) returns void
language plpgsql security definer set search_path='' as $$
declare member_settings jsonb; full_permissions jsonb;
begin
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  member_settings:=private.admin_member_snapshot(p_user);
  if member_settings is null then raise exception 'Member not found'; end if;
  select jsonb_object_agg(board,coalesce(member_settings->'permissions'->>board,'default')) into full_permissions
  from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit']) board;
  perform public.admin_update_member(p_user,'approved',member_settings->>'staff_role',(member_settings->>'is_yb_member')::boolean,
    coalesce(member_settings->>'yb_role','member'),(member_settings->>'is_admin')::boolean,member_settings->>'team',full_permissions,(member_settings->>'revision')::bigint);
end; $$;

create or replace function public.get_board_permissions() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_object_agg(board,jsonb_build_object('read',access in ('read','write'),'write',access='write'))
  from (select board,private.board_permission((select auth.uid()),board) access
    from unnest(array['free','humor','gallery','notice','staff','yb','recruit']) board) permissions;
$$;

create or replace function public.get_board_access() returns text[]
language sql stable security definer set search_path='' as $$
  select coalesce(array_agg(board),'{}'::text[]) from unnest(array['free','humor','gallery','notice','staff','yb','recruit']) board where private.can_access_board(board);
$$;

create or replace function public.admin_update_member(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_yb_role text,p_is_admin boolean,p_team text,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor_admin boolean; current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  actor_admin:=private.is_admin();
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_yb_role is null or p_yb_role not in ('member','director','manager')
    or (p_team is not null and p_team not in ('kia','samsung','lg','doosan','kt','ssg','lotte','hanwha','nc','kiwoom'))
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>12
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  if not p_is_yb and p_yb_role<>'member' then raise exception 'YB role requires membership'; end if;
  if p_permissions->>'yb_roster'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff') or (p_is_yb and p_yb_role in ('director','manager'))) then raise exception 'Roster role required'; end if;
  if p_permissions->>'recruit'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff')) then raise exception 'Recruitment moderator required'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if not actor_admin and (p_is_admin or exists(select 1 from private.admins where user_id=p_user)) then
    raise exception 'Only administrators may manage administrator accounts';
  end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (p_status<>'approved' or (actor_admin and not p_is_admin) or (not actor_admin and p_staff_role not in ('staff','vice_staff'))) then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role,yb_role=p_yb_role,team=p_team where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;

create table private.recruitment_responses (
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  comment_id uuid not null unique references public.comments(id) on delete cascade,
  response text not null check(response in ('attend','decline')),
  updated_at timestamptz not null default now(),
  primary key(post_id,user_id));
alter table private.recruitment_responses enable row level security;
revoke all on private.recruitment_responses from public,anon,authenticated;

create function public.get_recruitment_response(p_post uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if not exists(select 1 from public.posts where id=p_post and board='recruit') then raise exception 'Recruitment post required'; end if;
  if private.menu_permission((select auth.uid()),'recruit') not in ('read','write') then raise exception 'Recruitment access required'; end if;
  select jsonb_build_object('attend',count(*) filter(where response='attend'),'decline',count(*) filter(where response='decline'),
    'mine',max(response) filter(where user_id=(select auth.uid()))) into result from private.recruitment_responses where post_id=p_post;
  return result;
end; $$;
revoke all on function public.get_recruitment_response(uuid) from public,anon,authenticated;
grant execute on function public.get_recruitment_response(uuid) to anon,authenticated;

create function public.set_recruitment_response(p_post uuid,p_response text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); existing private.recruitment_responses; comment uuid; message text;
begin
  if actor is null or not private.member_approved(actor) or private.menu_permission(actor,'recruit') not in ('read','write') then raise exception 'Approved member required'; end if;
  if p_response is null or p_response not in ('attend','decline') then raise exception 'Invalid recruitment response'; end if;
  perform 1 from public.posts where id=p_post and board='recruit' for share;
  if not found then raise exception 'Recruitment post required'; end if;
  perform pg_advisory_xact_lock(hashtextextended('recruitment:'||p_post::text||':'||actor::text,0));
  select * into existing from private.recruitment_responses where post_id=p_post and user_id=actor for update;
  message:=case p_response when 'attend' then '참석합니다.' else '불참합니다.' end;
  if found then
    if existing.response<>p_response then
      update public.comments set body=message where id=existing.comment_id and author_id=actor and post_id=p_post;
      update private.recruitment_responses set response=p_response,updated_at=now() where post_id=p_post and user_id=actor;
    end if;
  else
    insert into public.comments(post_id,author_id,body) values(p_post,actor,message) returning id into comment;
    insert into private.recruitment_responses(post_id,user_id,comment_id,response) values(p_post,actor,comment,p_response);
  end if;
  return public.get_recruitment_response(p_post);
end; $$;
revoke all on function public.set_recruitment_response(uuid,text) from public,anon,authenticated;
grant execute on function public.set_recruitment_response(uuid,text) to authenticated;
commit;

-- Apply after 020. Preserve role groups; number ascending, unnumbered members last.
begin;
create or replace function public.get_team_roster() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if private.menu_permission((select auth.uid()),'yb_roster') not in ('read','write') then raise exception 'Roster access required'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'role',r.role,'name',r.name,'jersey_number',r.jersey_number,
    'sort_order',r.sort_order,'revision',r.revision,'photo_url',r.photo_url,
    'photo_post_id',case when r.photo_url is null then p.id end,
    'photo_private',case when r.photo_url is not null then false else coalesce(p.board in ('staff','yb'),false) end,
    'photo',coalesce(r.photo_url,p.images[r.photo_index+1]))
    order by array_position(array['manager','coach','team_manager','pitcher','catcher','infielder','outfielder'],r.role),r.jersey_number asc nulls last,r.name,r.id),'[]'::jsonb)
  into result from private.team_roster r left join public.posts p on p.id=r.photo_post_id and private.can_read_post_menu(p.board,p.category)
  where r.deleted_at is null;
  return result;
end; $$;
commit;

-- Apply after 021. Server-owned rooms, readiness, shared draw and server timestamps.
-- Ladder construction adapts Whozzie (MIT, copyright 2025 zeikar); see THIRD-PARTY-NOTICES.md.
begin;
create table private.ladder_rooms (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  host_id uuid not null references public.profiles(id) on delete cascade,
  title text not null check(char_length(title) between 1 and 60),
  capacity integer not null check(capacity between 2 and 12),
  outcomes jsonb not null,
  phase text not null default 'waiting' check(phase in ('waiting','countdown','closed')),
  round jsonb,
  start_at timestamptz,
  finish_at timestamptz,
  revision bigint not null default 1,
  created_at timestamptz not null default now());
create table private.ladder_players (
  room_id uuid not null references private.ladder_rooms(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  ready boolean not null default false,
  joined_at timestamptz not null default now(),
  last_seen timestamptz not null default now(),
  primary key(room_id,user_id));
alter table private.ladder_rooms enable row level security;
alter table private.ladder_players enable row level security;
revoke all on private.ladder_rooms,private.ladder_players from public,anon,authenticated;

create function private.ladder_random_index(p_max integer) returns integer
language plpgsql volatile set search_path='' as $$
declare number bigint; ceiling bigint;
begin
  if p_max<1 then raise exception 'Invalid random range'; end if;
  ceiling:=4294967296-mod(4294967296,p_max);
  loop
    number:=('x'||substr(replace(gen_random_uuid()::text,'-',''),1,8))::bit(32)::bigint;
    exit when number<ceiling;
  end loop;
  return mod(number,p_max)::integer;
end; $$;

create function private.ladder_draw(p_players jsonb,p_outcomes jsonb) returns jsonb
language plpgsql volatile set search_path='' as $$
declare n integer:=jsonb_array_length(p_players); rows integer; rungs boolean[][]; available integer[];
  seats integer[]; slots integer[]; row_id integer; gap integer; i integer; j integer; temp integer;
  rung_json jsonb:='[]'; lane_json jsonb:='[]';
begin
  rows:=greatest(8,n*2);rungs:=array_fill(false,array[rows,n-1]);
  for gap in 1..n-1 loop
    available:=array[]::integer[];
    for row_id in 1..rows loop
      if not coalesce(rungs[row_id][gap-1],false) and not coalesce(rungs[row_id][gap+1],false) then available:=array_append(available,row_id);end if;
    end loop;
    rungs[available[private.ladder_random_index(cardinality(available))+1]][gap]:=true;
  end loop;
  for row_id in 1..rows loop
    for gap in 1..n-1 loop
      if not rungs[row_id][gap] and not coalesce(rungs[row_id][gap-1],false) and not coalesce(rungs[row_id][gap+1],false)
        and not coalesce(rungs[row_id-1][gap],false) and not coalesce(rungs[row_id+1][gap],false)
        and private.ladder_random_index(1000)<least(550,5000/rows) then rungs[row_id][gap]:=true;end if;
    end loop;
    rung_json:=rung_json||jsonb_build_array(to_jsonb(rungs[row_id:row_id]));
  end loop;
  -- PostgreSQL multidimensional slices retain their outer dimension; flatten each row.
  rung_json:='[]';
  for row_id in 1..rows loop
    select rung_json||jsonb_build_array(jsonb_agg(to_jsonb(rungs[row_id][k]) order by k)) into rung_json from generate_series(1,n-1) k;
  end loop;
  seats:=array(select generate_series(0,n-1));slots:=seats;
  for i in reverse n..2 loop
    j:=private.ladder_random_index(i)+1;temp:=seats[i];seats[i]:=seats[j];seats[j]:=temp;
    j:=private.ladder_random_index(i)+1;temp:=slots[i];slots[i]:=slots[j];slots[j]:=temp;
  end loop;
  for i in 1..n loop lane_json:=lane_json||jsonb_build_array(jsonb_build_object('player',seats[i]));end loop;
  return jsonb_build_object('ladder',jsonb_build_object('columns',n,'rows',rows,'rungs',rung_json),'seats',to_jsonb(seats),'slots',to_jsonb(slots),'players',p_players,'outcomes',p_outcomes);
end; $$;

create function private.ladder_prune(p_room uuid) returns void
language plpgsql security definer set search_path='' as $$
declare room private.ladder_rooms; removed integer;
begin
  select * into room from private.ladder_rooms where id=p_room for update;
  if not found or room.phase='closed' or (room.start_at is not null and room.start_at<=now()) then return;end if;
  delete from private.ladder_players where room_id=p_room and (last_seen<now()-interval '45 seconds' or not private.member_approved(user_id));
  get diagnostics removed=row_count;
  if removed>0 then
    update private.ladder_players set ready=false where room_id=p_room;
    update private.ladder_rooms set phase=case when exists(select 1 from private.ladder_players where room_id=p_room and user_id=room.host_id) then 'waiting' else 'closed' end,
      start_at=null,finish_at=null,round=null,revision=revision+1 where id=p_room;
  end if;
end; $$;

create function private.ladder_snapshot(p_room uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('id',r.id,'code',r.code,'title',r.title,'capacity',r.capacity,'host_id',r.host_id,'revision',r.revision,'server_time',now(),
    'phase',case when r.phase='closed' then 'closed' when r.finish_at<=now() then 'finished' when r.start_at<=now() then 'running' else r.phase end,
    'start_at',r.start_at,'finish_at',r.finish_at,'round',case when r.phase<>'closed' and r.start_at<=now() then r.round end,
    'players',coalesce((select jsonb_agg(jsonb_build_object('id',p.user_id,'ready',p.ready,'nickname',u.nickname,'team',u.team,'region',u.region,'staff_role',u.staff_role) order by p.joined_at,p.user_id)
      from private.ladder_players p join public.profiles u on u.id=p.user_id where p.room_id=r.id),'[]'::jsonb))
  from private.ladder_rooms r where r.id=p_room;
$$;

create function public.list_ladder_rooms() returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
  if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
  select coalesce(jsonb_agg(jsonb_build_object('code',r.code,'title',r.title,'capacity',r.capacity,'host',u.nickname,'count',(select count(*) from private.ladder_players where room_id=r.id)) order by r.created_at desc),'[]'::jsonb)
    into result from (select * from private.ladder_rooms where phase='waiting' and created_at>now()-interval '24 hours' and exists(select 1 from private.ladder_players where room_id=id and user_id=host_id and last_seen>now()-interval '45 seconds') order by created_at desc limit 30) r
    join public.profiles u on u.id=r.host_id;
  return result;
end; $$;

create function public.create_ladder_room(p_title text,p_outcomes jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.ladder_rooms; n integer;
begin
  if not private.member_approved(actor) then raise exception 'Approved member required';end if;
  if p_title is null or char_length(trim(p_title)) not between 1 and 60 or jsonb_typeof(p_outcomes) is distinct from 'array' then raise exception 'Invalid room values';end if;
  n:=jsonb_array_length(p_outcomes);
  if n not between 2 and 12 or exists(select 1 from jsonb_array_elements(p_outcomes) e where jsonb_typeof(e)<>'string' or char_length(trim(e#>>'{}')) not between 1 and 30) then raise exception 'Invalid room values';end if;
  perform pg_advisory_xact_lock(hashtextextended('ladder-create:'||actor::text,0));
  if (select count(*) from private.ladder_rooms where host_id=actor and created_at>now()-interval '1 hour')>=10 then raise exception 'Room limit exceeded';end if;
  loop
    begin
      insert into private.ladder_rooms(code,host_id,title,capacity,outcomes) values(upper(substr(replace(gen_random_uuid()::text,'-',''),1,6)),actor,trim(p_title),n,p_outcomes) returning * into room;
      exit;
    exception when unique_violation then null;end;
  end loop;
  insert into private.ladder_players(room_id,user_id) values(room.id,actor);
  return private.ladder_snapshot(room.id);
end; $$;

create function public.join_ladder_room(p_code text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.ladder_rooms;
begin
  if not private.member_approved(actor) then raise exception 'Approved member required';end if;
  select * into room from private.ladder_rooms where code=upper(trim(p_code)) for update;
  if not found or room.created_at<now()-interval '24 hours' then raise exception 'Room not found';end if;
  perform private.ladder_prune(room.id);
  select * into room from private.ladder_rooms where id=room.id;
  if room.phase='closed' then raise exception 'Room closed';end if;
  if exists(select 1 from private.ladder_players where room_id=room.id and user_id=actor) then
    update private.ladder_players set last_seen=now() where room_id=room.id and user_id=actor;
    return private.ladder_snapshot(room.id);
  end if;
  if room.phase<>'waiting' then raise exception 'Game already starting';end if;
  if (select count(*) from private.ladder_players where room_id=room.id)>=room.capacity then raise exception 'Room full';end if;
  insert into private.ladder_players(room_id,user_id) values(room.id,actor);
  update private.ladder_rooms set revision=revision+1 where id=room.id;
  return private.ladder_snapshot(room.id);
end; $$;

create function public.get_ladder_room(p_room uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
  if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
  perform 1 from private.ladder_rooms where id=p_room for update;
  if not found then raise exception 'Room not found';end if;
  update private.ladder_players set last_seen=now() where room_id=p_room and user_id=(select auth.uid());
  if not found then raise exception 'Room membership required';end if;
  perform private.ladder_prune(p_room);
  return private.ladder_snapshot(p_room);
end; $$;

create function public.set_ladder_ready(p_room uuid,p_ready boolean) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.ladder_rooms; people jsonb;
begin
  if not private.member_approved(actor) then raise exception 'Approved member required';end if;
  if p_ready is null then raise exception 'Invalid readiness';end if;
  select * into room from private.ladder_rooms where id=p_room for update;
  if not found then raise exception 'Room not found';end if;
  update private.ladder_players set last_seen=now() where room_id=p_room and user_id=actor;
  if not found then raise exception 'Room membership required';end if;
  perform private.ladder_prune(p_room);
  select * into room from private.ladder_rooms where id=p_room;
  if room.phase='closed' or (room.start_at is not null and room.start_at<=now()) then raise exception 'Game already starting';end if;
  update private.ladder_players set ready=p_ready where room_id=p_room and user_id=actor;
  if not p_ready then
    update private.ladder_rooms set phase='waiting',round=null,start_at=null,finish_at=null,revision=revision+1 where id=p_room;
  elsif room.phase='waiting' and (select count(*) from private.ladder_players where room_id=p_room)=room.capacity
    and not exists(select 1 from private.ladder_players where room_id=p_room and not ready) then
    select jsonb_agg(jsonb_build_object('id',p.user_id,'name',u.nickname) order by p.joined_at,p.user_id) into people from private.ladder_players p join public.profiles u on u.id=p.user_id where p.room_id=p_room;
    update private.ladder_rooms set phase='countdown',round=private.ladder_draw(people,outcomes),start_at=now()+interval '5 seconds',finish_at=now()+interval '5 seconds'+room.capacity*interval '4 seconds',revision=revision+1 where id=p_room;
  else update private.ladder_rooms set revision=revision+1 where id=p_room;end if;
  return private.ladder_snapshot(p_room);
end; $$;

create function public.leave_ladder_room(p_room uuid) returns void
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.ladder_rooms;
begin
  if actor is null then raise exception 'Login required';end if;
  select * into room from private.ladder_rooms where id=p_room for update;
  if not found then return;end if;
  if not exists(select 1 from private.ladder_players where room_id=p_room and user_id=actor) then return;end if;
  delete from private.ladder_players where room_id=p_room and user_id=actor;
  if actor=room.host_id then update private.ladder_rooms set phase='closed',revision=revision+1 where id=p_room;
  elsif room.start_at is null or room.start_at>now() then
    update private.ladder_players set ready=false where room_id=p_room;
    update private.ladder_rooms set phase='waiting',round=null,start_at=null,finish_at=null,revision=revision+1 where id=p_room;
  end if;
end; $$;

revoke all on function private.ladder_random_index(integer),private.ladder_draw(jsonb,jsonb),private.ladder_prune(uuid),private.ladder_snapshot(uuid) from public,anon,authenticated;
revoke all on function public.list_ladder_rooms(),public.create_ladder_room(text,jsonb),public.join_ladder_room(text),public.get_ladder_room(uuid),public.set_ladder_ready(uuid,boolean),public.leave_ladder_room(uuid) from public,anon,authenticated;
grant execute on function public.list_ladder_rooms(),public.create_ladder_room(text,jsonb),public.join_ladder_room(text),public.get_ladder_room(uuid),public.set_ladder_ready(uuid,boolean),public.leave_ladder_room(uuid) to authenticated;
commit;

-- Apply after 022. One explicitly selected home notice; save content and selection atomically.
begin;
create function public.set_main_notice(p_post uuid,p_enabled boolean) returns void
language plpgsql security definer set search_path='' as $$
begin
  if not private.can_manage_members() or private.menu_permission((select auth.uid()),'notice')<>'write' then raise exception 'Notice management required';end if;
  if p_enabled is null then raise exception 'Invalid notice setting';end if;
  perform pg_advisory_xact_lock(hashtextextended('community-main-notice',0));
  perform 1 from public.posts where id=p_post and board='notice';
  if not found then raise exception 'Notice post required';end if;
  if p_enabled then update public.posts set is_notice=false where is_notice;end if;
  update public.posts set is_notice=p_enabled where id=p_post;
end; $$;
create function public.save_notice_post(p_id uuid,p_title text,p_body text,p_doc jsonb,p_images text[],p_main boolean) returns uuid
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); saved uuid; old_main boolean;
begin
  if not private.member_approved(actor) or private.menu_permission(actor,'notice')<>'write' then raise exception 'Notice write required';end if;
  if p_main is null then raise exception 'Invalid notice setting';end if;
  if p_main and not private.can_manage_members() then raise exception 'Notice management required';end if;
  -- Serialize post editing and main-notice selection in a consistent order.
  perform pg_advisory_xact_lock(hashtextextended('community-main-notice',0));
  if p_id is null then
    insert into public.posts(author_id,board,title,body,body_doc,images) values(actor,'notice',p_title,p_body,p_doc,p_images) returning id into saved;
  else
    select is_notice into old_main from public.posts where id=p_id and board='notice' and author_id=actor for update;
    if not found then raise exception 'Notice author required';end if;
    if old_main and not private.can_manage_members() then raise exception 'Notice management required';end if;
    update public.posts set title=p_title,body=p_body,body_doc=p_doc,images=p_images where id=p_id returning id into saved;
  end if;
  if private.can_manage_members() then perform public.set_main_notice(saved,p_main);end if;
  return saved;
end; $$;
revoke all on function public.set_main_notice(uuid,boolean),public.save_notice_post(uuid,text,text,jsonb,text[],boolean) from public,anon,authenticated;
grant execute on function public.set_main_notice(uuid,boolean),public.save_notice_post(uuid,text,text,jsonb,text[],boolean) to authenticated;
commit;

-- YB affiliation is an application request; only member managers grant membership.
begin;
alter table private.member_accounts add column yb_requested boolean not null default false;

create function private.capture_yb_request() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  select coalesce(u.raw_user_meta_data->'yb_requested'='true'::jsonb,false)
    into new.yb_requested from auth.users u where u.id=new.user_id;
  new.yb_requested:=coalesce(new.yb_requested,false);
  return new;
end; $$;
create trigger capture_yb_request before insert on private.member_accounts
for each row execute function private.capture_yb_request();
revoke all on function private.capture_yb_request() from public,anon,authenticated;

create or replace function private.admin_member_snapshot(p_user uuid) returns jsonb
language sql stable set search_path='' as $$
  select jsonb_build_object('id',p.id,'username',a.username,'nickname',p.nickname,'region',p.region,'team',p.team,
    'staff_role',p.staff_role,'yb_role',case when private.is_yb_member(p.id) then p.yb_role else 'member' end,'status',a.status,'yb_requested',a.yb_requested,'revision',a.revision,'created_at',p.created_at,'restriction_start',a.restriction_start,'restriction_end',a.restriction_end,'restriction_reason',a.restriction_reason,'is_restricted',private.restriction_active(p.id),
    'is_admin',exists(select 1 from private.admins where user_id=p.id),'is_yb_member',private.is_yb_member(p.id),
    'permissions',coalesce((select jsonb_object_agg(board,access) from private.member_permissions where user_id=p.id),'{}'::jsonb),
    'effective', (select jsonb_object_agg(board,private.menu_permission(p.id,board)) from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit']) board))
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=p_user;
$$;
commit;

-- Only the room creator configures participants and losers. Results are fixed labels.
begin;
drop function public.create_ladder_room(text,jsonb);
create function public.create_ladder_room(p_capacity integer,p_losers integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.ladder_rooms; n integer; p_outcomes jsonb;
begin
  if not private.member_approved(actor) then raise exception 'Approved member required';end if;
  if p_capacity is null or p_capacity not between 2 and 12 or p_losers is null or p_losers not between 1 and p_capacity-1 then raise exception 'Invalid room values';end if;
  n:=p_capacity;
  select jsonb_agg(case when i<=p_losers then '꽝' else '통과' end order by i) into p_outcomes from generate_series(1,n) i;
  perform pg_advisory_xact_lock(hashtextextended('ladder-create:'||actor::text,0));
  if (select count(*) from private.ladder_rooms where host_id=actor and created_at>now()-interval '1 hour')>=10 then raise exception 'Room limit exceeded';end if;
  loop
    begin
      insert into private.ladder_rooms(code,host_id,title,capacity,outcomes) values(upper(substr(replace(gen_random_uuid()::text,'-',''),1,6)),actor,'사다리 게임',n,p_outcomes) returning * into room;
      exit;
    exception when unique_violation then null;end;
  end loop;
  insert into private.ladder_players(room_id,user_id) values(room.id,actor);
  return private.ladder_snapshot(room.id);
end; $$;
create or replace function private.ladder_snapshot(p_room uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('id',r.id,'code',r.code,'title',r.title,'capacity',r.capacity,'losers',(select count(*) from jsonb_array_elements_text(r.outcomes) e where e='꽝'),'host_id',r.host_id,'revision',r.revision,'server_time',now(),
    'phase',case when r.phase='closed' then 'closed' when r.finish_at<=now() then 'finished' when r.start_at<=now() then 'running' else r.phase end,
    'start_at',r.start_at,'finish_at',r.finish_at,'round',case when r.phase<>'closed' and r.start_at<=now() then r.round end,
    'players',coalesce((select jsonb_agg(jsonb_build_object('id',p.user_id,'ready',p.ready,'nickname',u.nickname,'team',u.team,'region',u.region,'staff_role',u.staff_role) order by p.joined_at,p.user_id)
      from private.ladder_players p join public.profiles u on u.id=p.user_id where p.room_id=r.id),'[]'::jsonb))
  from private.ladder_rooms r where r.id=p_room;
$$;
create function public.update_ladder_settings(p_room uuid,p_capacity integer,p_losers integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.ladder_rooms; chosen_outcomes jsonb;
begin
  if not private.member_approved(actor) then raise exception 'Approved member required';end if;
  if p_capacity is null or p_capacity not between 2 and 12 or p_losers is null or p_losers not between 1 and p_capacity-1 then raise exception 'Invalid room values';end if;
  select * into room from private.ladder_rooms where id=p_room for update;
  if not found then raise exception 'Room not found';end if;
  if room.host_id<>actor then raise exception 'Host required';end if;
  perform private.ladder_prune(p_room);
  select * into room from private.ladder_rooms where id=p_room;
  if room.phase<>'waiting' then raise exception 'Room already starting';end if;
  if (select count(*) from private.ladder_players where room_id=p_room)>p_capacity then raise exception 'Capacity below participants';end if;
  select jsonb_agg(case when i<=p_losers then '꽝' else '통과' end order by i) into chosen_outcomes from generate_series(1,p_capacity) i;
  update private.ladder_rooms set capacity=p_capacity,outcomes=chosen_outcomes,round=null,start_at=null,finish_at=null,revision=revision+1 where id=p_room;
  update private.ladder_players set ready=false where room_id=p_room;
  return private.ladder_snapshot(p_room);
end; $$;
revoke all on function public.create_ladder_room(integer,integer),public.update_ladder_settings(uuid,integer,integer) from public,anon;
grant execute on function public.create_ladder_room(integer,integer),public.update_ladder_settings(uuid,integer,integer) to authenticated;
commit;

-- Humor has its own board. Existing free-board posts retain their IDs and content.
begin;
create temporary table old_humor_topic_times on commit drop as
select id,updated_at from public.posts where board='free' and category='humor';
update public.posts set category='chat' where board='free' and category='humor';
update public.posts p set updated_at=t.updated_at from old_humor_topic_times t where p.id=t.id;
alter table public.posts drop constraint posts_category_check;
alter table public.posts add constraint posts_category_check check (
  (board='free' and category is not null and category in ('chat','info','question'))
  or (board='gallery' and (category is null or category in ('meetup','flash','meme','attendance')))
  or (board='staff' and category is not null and category in ('plot','minutes'))
  or (board not in ('free','gallery','staff') and category is null)
);
commit;

-- Apply after 026. Approved member access, author/moderator editing and recoverable deletion.
begin;
grant execute on function private.can_manage_members() to authenticated;
alter table public.posts add column deleted_at timestamptz, add column deleted_by uuid references auth.users(id);
alter table public.comments add column updated_at timestamptz not null default now(), add column deleted_at timestamptz, add column deleted_by uuid references auth.users(id);
create or replace function private.menu_permission(p_user uuid,p_menu text) returns text
language plpgsql stable security definer set search_path='' as $$
declare override_access text; member_role text;
begin
  if p_menu is null or p_menu not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit') then return 'deny'; end if;
  if p_user is null then return 'deny'; end if;
  if not private.member_approved(p_user) then return 'deny'; end if;
  if exists(select 1 from private.admins where user_id=p_user) then return 'write'; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  select access into override_access from private.member_permissions where user_id=p_user and board=p_menu;
  if found then return case when p_menu='yb_roster' and override_access='write' and not private.roster_editor_role(p_user) then 'read' when p_menu='recruit' and override_access='write' and member_role not in ('staff','vice_staff') then 'read' else override_access end; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  if p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup') then return 'write'; end if;
  if p_menu='recruit' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu='notice' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu in ('staff_plot','staff_minutes') then return case when member_role in ('staff','vice_staff') then 'write' else 'deny' end; end if;
  if p_menu='yb_roster' then return case when private.roster_editor_role(p_user) then 'write' else 'read' end; end if;
  if p_menu='yb_calendar' then return case when private.is_yb_member(p_user) and member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if member_role in ('staff','vice_staff') or private.is_yb_member(p_user) then return 'write'; end if;
  return 'deny';
end; $$;
drop policy profiles_read on public.profiles;
create policy profiles_read on public.profiles for select to authenticated using(private.member_approved((select auth.uid())));
drop policy posts_read on public.posts;
create policy posts_read on public.posts for select to anon,authenticated using(deleted_at is null and private.can_read_post_menu(board,category));
drop policy posts_edit on public.posts;
create policy posts_edit on public.posts for update to authenticated
using(deleted_at is null and private.can_write_post_menu(board,category) and (author_id=(select auth.uid()) or private.can_manage_members()))
with check(deleted_at is null and private.can_write_post_menu(board,category) and (author_id=(select auth.uid()) or private.can_manage_members()));
drop policy comments_read on public.comments;
create policy comments_read on public.comments for select to anon,authenticated using(deleted_at is null and exists(select 1 from public.posts p where p.id=post_id));
grant update(body) on public.comments to authenticated;
create policy comments_edit on public.comments for update to authenticated
using(deleted_at is null and (author_id=(select auth.uid()) or private.can_manage_members()) and exists(select 1 from public.posts p where p.id=post_id and private.can_write_post_menu(p.board,p.category)))
with check(deleted_at is null and (author_id=(select auth.uid()) or private.can_manage_members()) and exists(select 1 from public.posts p where p.id=post_id and private.can_write_post_menu(p.board,p.category)));
create or replace view public.comment_feed with(security_invoker=true) as
select c.id,c.post_id,c.author_id,c.body,c.created_at,r.nickname,r.team,r.region,r.staff_role,private.is_yb_member(r.id) as is_yb_member,c.updated_at
from public.comments c join public.profiles r on r.id=c.author_id;

create or replace function private.validate_post_images() returns trigger
language plpgsql security definer set search_path='' as $$
declare retained text[]:='{}';
begin
  if tg_op='UPDATE' then retained:=old.images; end if;
  if exists(select 1 from unnest(new.images) image(url) where not exists(
    select 1 from public.upload_tickets t where t.secure_url=image.url and t.verified_at is not null
    and (t.owner_id=new.author_id or (tg_op='UPDATE' and image.url=any(retained)) or (private.can_manage_members() and t.owner_id=(select auth.uid())))
    and ((new.board in ('staff','yb') and t.board=new.board and t.delivery_type='authenticated') or (new.board not in ('staff','yb') and t.delivery_type='upload'))
  )) then raise exception 'Unverified or incorrectly protected attachment'; end if;
  new.updated_at:=now(); return new;
end; $$;
create function private.live_post_content() returns trigger language plpgsql security definer set search_path='' as $$
begin
  if not exists(select 1 from public.posts where id=new.post_id and deleted_at is null) then raise exception 'Post unavailable';end if;
  if tg_table_name='comments' then new.updated_at:=now();end if;
  return new;
end; $$;
revoke all on function private.live_post_content() from public,anon,authenticated;
create trigger comments_live_post before insert or update of body on public.comments for each row execute function private.live_post_content();
create trigger likes_live_post before insert on public.likes for each row execute function private.live_post_content();

create function public.manage_deleted_content(p_kind text,p_id uuid,p_restore boolean) returns void
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); item_owner uuid; parent_id uuid; item_deleted timestamptz; item_board text; item_category text;
begin
  if not private.member_approved(actor) or p_restore is null then raise exception 'Approved member required';end if;
  if p_kind='post' then
    select author_id,deleted_at,board,category into item_owner,item_deleted,item_board,item_category from public.posts where id=p_id for update;
  elsif p_kind='comment' then
    select post_id into parent_id from public.comments where id=p_id;
    select board,category into item_board,item_category from public.posts where id=parent_id and deleted_at is null for update;
    if not found then raise exception 'Post unavailable';end if;
    select author_id,deleted_at into item_owner,item_deleted from public.comments where id=p_id for update;
  else raise exception 'Invalid content type';end if;
  if item_owner is null or not private.can_write_post_menu(item_board,item_category) or not (item_owner=actor or private.can_manage_members()) then raise exception 'Content management permission required';end if;
  if p_restore then
    if p_kind='post' then update public.posts set deleted_at=null,deleted_by=null,updated_at=now() where id=p_id;
    else update public.comments set deleted_at=null,deleted_by=null,updated_at=now() where id=p_id;end if;
  else
    if p_kind='post' then update public.posts set deleted_at=coalesce(deleted_at,now()),deleted_by=coalesce(deleted_by,actor),is_notice=false,updated_at=now() where id=p_id;
    else update public.comments set deleted_at=coalesce(deleted_at,now()),deleted_by=coalesce(deleted_by,actor),updated_at=now() where id=p_id;end if;
  end if;
end; $$;
create function public.get_deleted_content() returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
  if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
  return coalesce((select jsonb_agg(to_jsonb(items)) from (
    select * from (
      select 'post'::text kind,p.id,p.title label,p.board,p.category,p.deleted_at from public.posts p where p.deleted_at is not null and private.can_write_post_menu(p.board,p.category) and (p.author_id=(select auth.uid()) or private.can_manage_members())
      union all
      select 'comment',c.id,c.body,p.board,p.category,c.deleted_at from public.comments c join public.posts p on p.id=c.post_id where c.deleted_at is not null and p.deleted_at is null and private.can_write_post_menu(p.board,p.category) and (c.author_id=(select auth.uid()) or private.can_manage_members())
    ) content order by deleted_at desc limit 100
  ) items),'[]'::jsonb);
end; $$;
revoke all on function public.manage_deleted_content(text,uuid,boolean),public.get_deleted_content() from public,anon,authenticated;
grant execute on function public.manage_deleted_content(text,uuid,boolean),public.get_deleted_content() to authenticated;
create or replace function public.save_notice_post(p_id uuid,p_title text,p_body text,p_doc jsonb,p_images text[],p_main boolean) returns uuid
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); saved uuid; old_main boolean;
begin
  if not private.member_approved(actor) or private.menu_permission(actor,'notice')<>'write' then raise exception 'Notice write required';end if;
  if p_main is null then raise exception 'Invalid notice setting';end if;
  if p_main and not private.can_manage_members() then raise exception 'Notice management required';end if;
  -- Serialize post editing and main-notice selection in a consistent order.
  perform pg_advisory_xact_lock(hashtextextended('community-main-notice',0));
  if p_id is null then
    insert into public.posts(author_id,board,title,body,body_doc,images) values(actor,'notice',p_title,p_body,p_doc,p_images) returning id into saved;
  else
    select is_notice into old_main from public.posts where id=p_id and board='notice' and deleted_at is null and (author_id=actor or private.can_manage_members()) for update;
    if not found then raise exception 'Notice edit permission required';end if;
    if old_main and not private.can_manage_members() then raise exception 'Notice management required';end if;
    update public.posts set title=p_title,body=p_body,body_doc=p_doc,images=p_images where id=p_id returning id into saved;
  end if;
  if private.can_manage_members() then perform public.set_main_notice(saved,p_main);end if;
  return saved;
end; $$;
create or replace function public.set_main_notice(p_post uuid,p_enabled boolean) returns void
language plpgsql security definer set search_path='' as $$
begin
  if not private.can_manage_members() or private.menu_permission((select auth.uid()),'notice')<>'write' then raise exception 'Notice management required';end if;
  if p_enabled is null then raise exception 'Invalid notice setting';end if;
  perform pg_advisory_xact_lock(hashtextextended('community-main-notice',0));
  perform 1 from public.posts where id=p_post and board='notice' and deleted_at is null;
  if not found then raise exception 'Notice post required';end if;
  if p_enabled then update public.posts set is_notice=false where is_notice;end if;
  update public.posts set is_notice=p_enabled where id=p_post;
end; $$;
create or replace function public.get_team_roster() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if private.menu_permission((select auth.uid()),'yb_roster') not in ('read','write') then raise exception 'Roster access required'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'role',r.role,'name',r.name,'jersey_number',r.jersey_number,
    'sort_order',r.sort_order,'revision',r.revision,'photo_url',r.photo_url,
    'photo_post_id',case when r.photo_url is null then p.id end,
    'photo_private',case when r.photo_url is not null then false else coalesce(p.board in ('staff','yb'),false) end,
    'photo',coalesce(r.photo_url,p.images[r.photo_index+1]))
    order by array_position(array['manager','coach','team_manager','pitcher','catcher','infielder','outfielder'],r.role),r.jersey_number asc nulls last,r.name,r.id),'[]'::jsonb)
  into result from private.team_roster r left join public.posts p on p.id=r.photo_post_id and p.deleted_at is null and private.can_read_post_menu(p.board,p.category)
  where r.deleted_at is null;
  return result;
end; $$;
commit;

-- Apply after 027. Preserve existing schedules and add validated game results.
begin;
alter table private.team_events
  add column game_status text not null default 'scheduled',
  add column holics_score integer,
  add column opponent_score integer;
alter table private.team_events add constraint team_events_result_check check (
  (game_status='scheduled' and holics_score is null and opponent_score is null)
  or (game_status in ('win','loss','draw') and holics_score is not null and opponent_score is not null
    and holics_score between 0 and 999 and opponent_score between 0 and 999
    and ((game_status='win' and holics_score>opponent_score)
      or (game_status='loss' and holics_score<opponent_score)
      or (game_status='draw' and holics_score=opponent_score)))
);

create or replace function public.get_team_events(p_from date,p_to date) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare result jsonb;
begin
  if private.menu_permission((select auth.uid()),'yb_calendar') not in ('read','write') then raise exception 'Calendar access required'; end if;
  if p_from is null or p_to is null or p_to<p_from or p_to-p_from>370 then raise exception 'Invalid date range'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id',id,'title',title,'event_date',event_date,'event_time',event_time,
    'opponent',opponent,'location',location,'memo',memo,'revision',revision,
    'game_status',game_status,'holics_score',holics_score,'opponent_score',opponent_score)
    order by event_date,event_time nulls last,id),'[]'::jsonb)
  into result from private.team_events where deleted_at is null and event_date between p_from and p_to;
  return result;
end; $$;
revoke all on function public.get_team_events(date,date) from public,anon,authenticated;
grant execute on function public.get_team_events(date,date) to authenticated;

-- Keep the old save RPC compatible; it leaves these new result columns intact.
create function public.save_team_event_with_result(p_id uuid,p_revision bigint,p_title text,p_date date,p_time time,p_opponent text,p_location text,p_memo text,p_game_status text,p_holics_score integer,p_opponent_score integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare saved private.team_events; actor uuid:=(select auth.uid());
begin
  if private.menu_permission(actor,'yb_calendar')<>'write' then raise exception 'Calendar management required'; end if;
  if p_date is null or p_title is null or char_length(trim(p_title)) not between 1 and 80
    or p_opponent is null or char_length(p_opponent)>50 or p_location is null or char_length(p_location)>100
    or p_memo is null or char_length(p_memo)>1000 or p_revision is null then raise exception 'Invalid event'; end if;
  if p_game_status is null or p_game_status not in ('scheduled','win','loss','draw') then raise exception 'Invalid game status'; end if;
  if p_game_status='scheduled' then
    if p_holics_score is not null or p_opponent_score is not null then raise exception 'Scheduled game has no score'; end if;
  elsif p_holics_score is null or p_opponent_score is null or p_holics_score not between 0 and 999 or p_opponent_score not between 0 and 999
    or (p_game_status='win' and p_holics_score<=p_opponent_score)
    or (p_game_status='loss' and p_holics_score>=p_opponent_score)
    or (p_game_status='draw' and p_holics_score<>p_opponent_score) then raise exception 'Game result does not match score'; end if;
  if p_id is null then
    if p_revision<>0 then raise exception 'Invalid event revision'; end if;
    insert into private.team_events(title,event_date,event_time,opponent,location,memo,game_status,holics_score,opponent_score,created_by,updated_by)
    values(trim(p_title),p_date,p_time,trim(p_opponent),trim(p_location),trim(p_memo),p_game_status,p_holics_score,p_opponent_score,actor,actor) returning * into saved;
  else
    select * into saved from private.team_events where id=p_id and deleted_at is null for update;
    if not found then raise exception 'Event not found'; end if;
    if saved.revision<>p_revision then raise exception 'Event changed; reload required'; end if;
    update private.team_events set title=trim(p_title),event_date=p_date,event_time=p_time,opponent=trim(p_opponent),location=trim(p_location),memo=trim(p_memo),
      game_status=p_game_status,holics_score=p_holics_score,opponent_score=p_opponent_score,
      revision=revision+1,updated_at=now(),updated_by=actor where id=p_id returning * into saved;
  end if;
  return jsonb_build_object('id',saved.id,'title',saved.title,'event_date',saved.event_date,'event_time',saved.event_time,'opponent',saved.opponent,'location',saved.location,'memo',saved.memo,'revision',saved.revision,
    'game_status',saved.game_status,'holics_score',saved.holics_score,'opponent_score',saved.opponent_score);
end; $$;
revoke all on function public.save_team_event_with_result(uuid,bigint,text,date,time,text,text,text,text,integer,integer) from public,anon,authenticated;
grant execute on function public.save_team_event_with_result(uuid,bigint,text,date,time,text,text,text,text,integer,integer) to authenticated;
commit;

-- Apply after 028. Accept only a YouTube video ID, never iframe HTML or external URLs.
begin;
create or replace function private.rich_document_valid(p_doc jsonb,p_image_count integer) returns boolean
language plpgsql immutable set search_path='' as $$
declare item record; node jsonb; attrs jsonb; kind text; allowed text[]; child_types text[];
  mark jsonb; total_nodes integer:=0; total_text integer:=0;
begin
  if p_doc is null then return true; end if;
  if jsonb_typeof(p_doc)<>'object' or p_doc->>'type'<>'doc' or char_length(p_doc::text)>200000 then return false; end if;
  for item in
    with recursive walk(node,parent,depth) as (
      select p_doc,'ROOT'::text,0
      union all
      select child.value,w.node->>'type',w.depth+1 from walk w
      cross join lateral jsonb_array_elements(case when jsonb_typeof(w.node->'content')='array' then w.node->'content' else '[]'::jsonb end) child
      where w.depth<=10
    ) select * from walk
  loop
    node:=item.node; kind:=node->>'type'; total_nodes:=total_nodes+1;
    if total_nodes>2000 or item.depth>10 or jsonb_typeof(node)<>'object' or kind is null then return false; end if;
    child_types:=case item.parent
      when 'ROOT' then array['doc']
      when 'doc' then array['paragraph','heading','blockquote','bulletList','orderedList','codeBlock','horizontalRule','table','image','youtube']
      when 'paragraph' then array['text','hardBreak','yabolticon']
      when 'heading' then array['text','hardBreak','yabolticon']
      when 'codeBlock' then array['text']
      when 'blockquote' then array['paragraph','heading','blockquote','bulletList','orderedList','codeBlock','horizontalRule','table','image','youtube']
      when 'listItem' then array['paragraph','heading','blockquote','bulletList','orderedList','codeBlock','horizontalRule','table','image','youtube']
      when 'bulletList' then array['listItem']
      when 'orderedList' then array['listItem']
      when 'table' then array['tableRow']
      when 'tableRow' then array['tableCell','tableHeader']
      when 'tableCell' then array['paragraph','heading','blockquote','bulletList','orderedList','codeBlock','horizontalRule','image','youtube']
      when 'tableHeader' then array['paragraph','heading','blockquote','bulletList','orderedList','codeBlock','horizontalRule','image','youtube']
      else array[]::text[] end;
    if not(kind=any(child_types)) then return false; end if;
    allowed:=case
      when kind='text' then array['type','text','marks']
      when kind in ('image','yabolticon','youtube') then array['type','attrs']
      when kind in ('hardBreak','horizontalRule') then array['type']
      when kind in ('heading','orderedList','tableCell','tableHeader') then array['type','attrs','content']
      else array['type','content'] end;
    if exists(select 1 from jsonb_object_keys(node) key where not(key=any(allowed))) then return false; end if;
    if kind='text' then
      if jsonb_typeof(node->'text') is distinct from 'string' then return false; end if;
      total_text:=total_text+char_length(node->>'text'); if total_text>10000 then return false; end if;
      if node ? 'marks' then
        if jsonb_typeof(node->'marks')<>'array' or jsonb_array_length(node->'marks')>5 then return false; end if;
        for mark in select value from jsonb_array_elements(node->'marks') loop
          if jsonb_typeof(mark)<>'object' or (mark-'type')<>'{}'::jsonb or (mark->>'type') is null
            or not(mark->>'type'=any(array['bold','italic','underline','strike','code'])) then return false; end if;
        end loop;
      end if;
    elsif kind not in ('image','yabolticon','youtube','hardBreak','horizontalRule') then
      if jsonb_typeof(node->'content') is distinct from 'array' then return false; end if;
      if kind='table' and jsonb_array_length(node->'content') not between 1 and 20 then return false; end if;
      if kind='tableRow' and jsonb_array_length(node->'content') not between 1 and 10 then return false; end if;
    end if;
    if kind in ('image','yabolticon','youtube','heading','orderedList','tableCell','tableHeader') then
      attrs:=node->'attrs'; if jsonb_typeof(attrs) is distinct from 'object' then return false; end if;
      if kind='image' then
        if (attrs-array['index','alt'])<>'{}'::jsonb or jsonb_typeof(attrs->'index') is distinct from 'number'
          or coalesce(attrs->>'index','') !~ '^[0-4]$' or (attrs->>'index')::integer>=p_image_count
          or jsonb_typeof(attrs->'alt') is distinct from 'string' or char_length(attrs->>'alt')>200 then return false; end if;
      elsif kind='youtube' then
        if (attrs-'videoId')<>'{}'::jsonb or jsonb_typeof(attrs->'videoId') is distinct from 'string'
          or coalesce(attrs->>'videoId','') !~ '^[A-Za-z0-9_-]{11}$' then return false; end if;
      elsif kind='yabolticon' then
        if (attrs-'id')<>'{}'::jsonb or (attrs->>'id') is null
          or not(attrs->>'id'=any(array['hello','laugh','cheer','homerun','cry','angry','clap','thanks'])) then return false; end if;
      elsif kind='heading' then
        if (attrs-'level')<>'{}'::jsonb or jsonb_typeof(attrs->'level') is distinct from 'number' or coalesce(attrs->>'level','') !~ '^[23]$' then return false; end if;
      elsif kind='orderedList' then
        if (attrs-'start')<>'{}'::jsonb or jsonb_typeof(attrs->'start') is distinct from 'number'
          or coalesce(attrs->>'start','') !~ '^[1-9][0-9]{0,2}$' then return false; end if;
      else
        if (attrs-array['colspan','rowspan'])<>'{}'::jsonb or jsonb_typeof(attrs->'colspan') is distinct from 'number'
          or jsonb_typeof(attrs->'rowspan') is distinct from 'number' or coalesce(attrs->>'colspan','') !~ '^[1-9][0-9]?$'
          or coalesce(attrs->>'rowspan','') !~ '^[1-9][0-9]?$'
          or (attrs->>'colspan')::integer>10 or (attrs->>'rowspan')::integer>20 then return false; end if;
      end if;
    end if;
  end loop;
  return true;
exception when others then return false;
end; $$;
revoke all on function private.rich_document_valid(jsonb,integer) from public,anon,authenticated;

commit;

-- Apply after 029. Add cancelled games without changing existing results or access.
begin;
alter table private.team_events drop constraint team_events_result_check;
alter table private.team_events add constraint team_events_result_check check (
  (game_status in ('scheduled','cancelled') and holics_score is null and opponent_score is null)
  or (game_status in ('win','loss','draw') and holics_score is not null and opponent_score is not null
    and holics_score between 0 and 999 and opponent_score between 0 and 999
    and ((game_status='win' and holics_score>opponent_score)
      or (game_status='loss' and holics_score<opponent_score)
      or (game_status='draw' and holics_score=opponent_score)))
);

create or replace function public.save_team_event_with_result(p_id uuid,p_revision bigint,p_title text,p_date date,p_time time,p_opponent text,p_location text,p_memo text,p_game_status text,p_holics_score integer,p_opponent_score integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare saved private.team_events; actor uuid:=(select auth.uid());
begin
  if private.menu_permission(actor,'yb_calendar')<>'write' then raise exception 'Calendar management required'; end if;
  if p_date is null or p_title is null or char_length(trim(p_title)) not between 1 and 80
    or p_opponent is null or char_length(p_opponent)>50 or p_location is null or char_length(p_location)>100
    or p_memo is null or char_length(p_memo)>1000 or p_revision is null then raise exception 'Invalid event'; end if;
  if p_game_status is null or p_game_status not in ('scheduled','win','loss','draw','cancelled') then raise exception 'Invalid game status'; end if;
  if p_game_status in ('scheduled','cancelled') then
    if p_holics_score is not null or p_opponent_score is not null then raise exception 'Unplayed game has no score'; end if;
  elsif p_holics_score is null or p_opponent_score is null or p_holics_score not between 0 and 999 or p_opponent_score not between 0 and 999
    or (p_game_status='win' and p_holics_score<=p_opponent_score)
    or (p_game_status='loss' and p_holics_score>=p_opponent_score)
    or (p_game_status='draw' and p_holics_score<>p_opponent_score) then raise exception 'Game result does not match score'; end if;
  if p_id is null then
    if p_revision<>0 then raise exception 'Invalid event revision'; end if;
    insert into private.team_events(title,event_date,event_time,opponent,location,memo,game_status,holics_score,opponent_score,created_by,updated_by)
    values(trim(p_title),p_date,p_time,trim(p_opponent),trim(p_location),trim(p_memo),p_game_status,p_holics_score,p_opponent_score,actor,actor) returning * into saved;
  else
    select * into saved from private.team_events where id=p_id and deleted_at is null for update;
    if not found then raise exception 'Event not found'; end if;
    if saved.revision<>p_revision then raise exception 'Event changed; reload required'; end if;
    update private.team_events set title=trim(p_title),event_date=p_date,event_time=p_time,opponent=trim(p_opponent),location=trim(p_location),memo=trim(p_memo),
      game_status=p_game_status,holics_score=p_holics_score,opponent_score=p_opponent_score,
      revision=revision+1,updated_at=now(),updated_by=actor where id=p_id returning * into saved;
  end if;
  return jsonb_build_object('id',saved.id,'title',saved.title,'event_date',saved.event_date,'event_time',saved.event_time,'opponent',saved.opponent,'location',saved.location,'memo',saved.memo,'revision',saved.revision,
    'game_status',saved.game_status,'holics_score',saved.holics_score,'opponent_score',saved.opponent_score);
end; $$;
revoke all on function public.save_team_event_with_result(uuid,bigint,text,date,time,text,text,text,text,integer,integer) from public,anon,authenticated;
grant execute on function public.save_team_event_with_result(uuid,bigint,text,date,time,text,text,text,text,integer,integer) to authenticated;
commit;

-- Apply after 030. Canonical profile editing and role-based calendar editing.
begin;
create or replace function private.menu_permission(p_user uuid,p_menu text) returns text
language plpgsql stable security definer set search_path='' as $$
declare override_access text; member_role text;
begin
  if p_menu is null or p_menu not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit') then return 'deny'; end if;
  if p_user is null then return 'deny'; end if;
  if not private.member_approved(p_user) then return 'deny'; end if;
  if exists(select 1 from private.admins where user_id=p_user) then return 'write'; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  select access into override_access from private.member_permissions where user_id=p_user and board=p_menu;
  if found then return case when p_menu in ('yb_roster','yb_calendar') and override_access='write' and not private.roster_editor_role(p_user) then 'read' when p_menu='recruit' and override_access='write' and member_role not in ('staff','vice_staff') then 'read' else override_access end; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  if p_menu in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup') then return 'write'; end if;
  if p_menu='recruit' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu='notice' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu in ('staff_plot','staff_minutes') then return case when member_role in ('staff','vice_staff') then 'write' else 'deny' end; end if;
  if p_menu='yb_roster' then return case when private.roster_editor_role(p_user) then 'write' else 'read' end; end if;
  if p_menu='yb_calendar' then return case when private.roster_editor_role(p_user) then 'write' else 'read' end; end if;
  if member_role in ('staff','vice_staff') or private.is_yb_member(p_user) then return 'write'; end if;
  return 'deny';
end; $$;

create function public.update_my_profile(p_nickname text,p_region text,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); current_revision bigint; previous jsonb; updated jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if actor is null or not private.member_approved(actor) then raise exception 'Approved member required';end if;
  p_nickname:=trim(p_nickname);p_region:=trim(p_region);
  if p_nickname is null or char_length(p_nickname) not between 2 and 20 or p_nickname ~ '[[:cntrl:]]' then raise exception 'Invalid profile nickname';end if;
  if p_region is null or char_length(p_region) not between 1 and 20 or p_region ~ '[[:cntrl:]]' then raise exception 'Invalid profile region';end if;
  select revision into current_revision from private.member_accounts where user_id=actor for update;
  if not found then raise exception 'Member not found';end if;
  if p_revision is null or current_revision<>p_revision then raise exception 'Member settings changed; reload required';end if;
  previous:=private.admin_member_snapshot(actor);
  update public.profiles set nickname=p_nickname,region=p_region where id=actor;
  update private.member_accounts set revision=revision+1 where user_id=actor;
  updated:=private.admin_member_snapshot(actor);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,actor,jsonb_build_object('before',previous,'after',updated,'source','self_profile'));
  return public.get_my_membership();
end; $$;
revoke all on function public.update_my_profile(text,text,bigint) from public,anon,authenticated;
grant execute on function public.update_my_profile(text,text,bigint) to authenticated;

create or replace function public.admin_update_member_with_profile(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_yb_role text,p_is_admin boolean,p_team text,p_nickname text,p_region text,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor_admin boolean; current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  actor_admin:=private.is_admin();
  p_nickname:=trim(p_nickname);p_region:=trim(p_region);
  if p_nickname is null or char_length(p_nickname) not between 2 and 20 or p_nickname ~ '[[:cntrl:]]' then raise exception 'Invalid profile nickname';end if;
  if p_region is null or char_length(p_region) not between 1 and 20 or p_region ~ '[[:cntrl:]]' then raise exception 'Invalid profile region';end if;
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_yb_role is null or p_yb_role not in ('member','director','manager')
    or (p_team is not null and p_team not in ('kia','samsung','lg','doosan','kt','ssg','lotte','hanwha','nc','kiwoom'))
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>12
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  if not p_is_yb and p_yb_role<>'member' then raise exception 'YB role requires membership'; end if;
  if p_permissions->>'yb_roster'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff') or (p_is_yb and p_yb_role in ('director','manager'))) then raise exception 'Roster role required'; end if;
  if p_permissions->>'yb_calendar'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff') or (p_is_yb and p_yb_role in ('director','manager'))) then raise exception 'Calendar role required'; end if;
  if p_permissions->>'recruit'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff')) then raise exception 'Recruitment moderator required'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if not actor_admin and (p_is_admin or exists(select 1 from private.admins where user_id=p_user)) then
    raise exception 'Only administrators may manage administrator accounts';
  end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (p_status<>'approved' or (actor_admin and not p_is_admin) or (not actor_admin and p_staff_role not in ('staff','vice_staff'))) then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role,yb_role=p_yb_role,team=p_team,nickname=p_nickname,region=p_region where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;

revoke all on function public.admin_update_member_with_profile(uuid,text,text,boolean,text,boolean,text,text,text,jsonb,bigint) from public,anon,authenticated;
grant execute on function public.admin_update_member_with_profile(uuid,text,text,boolean,text,boolean,text,text,text,jsonb,bigint) to authenticated;
commit;

-- Apply after 031. Approved members can read and write recruitment posts by default.
-- Explicit read/deny exceptions and approval/restriction checks remain in force.
begin;
create or replace function private.menu_permission(p_user uuid,p_menu text) returns text
language plpgsql stable security definer set search_path='' as $$
declare override_access text; member_role text;
begin
  if p_menu is null or p_menu not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit') then return 'deny'; end if;
  if p_user is null then return 'deny'; end if;
  if not private.member_approved(p_user) then return 'deny'; end if;
  if exists(select 1 from private.admins where user_id=p_user) then return 'write'; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  select access into override_access from private.member_permissions where user_id=p_user and board=p_menu;
  if found then return case when p_menu in ('yb_roster','yb_calendar') and override_access='write' and not private.roster_editor_role(p_user) then 'read' else override_access end; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  if p_menu in ('free','humor','recruit','gallery_flash','gallery_attendance','gallery_meetup') then return 'write'; end if;
  if p_menu='notice' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu in ('staff_plot','staff_minutes') then return case when member_role in ('staff','vice_staff') then 'write' else 'deny' end; end if;
  if p_menu='yb_roster' then return case when private.roster_editor_role(p_user) then 'write' else 'read' end; end if;
  if p_menu='yb_calendar' then return case when private.roster_editor_role(p_user) then 'write' else 'read' end; end if;
  if member_role in ('staff','vice_staff') or private.is_yb_member(p_user) then return 'write'; end if;
  return 'deny';
end; $$;

create or replace function public.admin_update_member(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_yb_role text,p_is_admin boolean,p_team text,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor_admin boolean; current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  actor_admin:=private.is_admin();
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_yb_role is null or p_yb_role not in ('member','director','manager')
    or (p_team is not null and p_team not in ('kia','samsung','lg','doosan','kt','ssg','lotte','hanwha','nc','kiwoom'))
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>12
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  if not p_is_yb and p_yb_role<>'member' then raise exception 'YB role requires membership'; end if;
  if p_permissions->>'yb_roster'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff') or (p_is_yb and p_yb_role in ('director','manager'))) then raise exception 'Roster role required'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if not actor_admin and (p_is_admin or exists(select 1 from private.admins where user_id=p_user)) then
    raise exception 'Only administrators may manage administrator accounts';
  end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (p_status<>'approved' or (actor_admin and not p_is_admin) or (not actor_admin and p_staff_role not in ('staff','vice_staff'))) then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role,yb_role=p_yb_role,team=p_team where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;

create or replace function public.admin_update_member_with_profile(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_yb_role text,p_is_admin boolean,p_team text,p_nickname text,p_region text,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor_admin boolean; current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  actor_admin:=private.is_admin();
  p_nickname:=trim(p_nickname);p_region:=trim(p_region);
  if p_nickname is null or char_length(p_nickname) not between 2 and 20 or p_nickname ~ '[[:cntrl:]]' then raise exception 'Invalid profile nickname';end if;
  if p_region is null or char_length(p_region) not between 1 and 20 or p_region ~ '[[:cntrl:]]' then raise exception 'Invalid profile region';end if;
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_yb_role is null or p_yb_role not in ('member','director','manager')
    or (p_team is not null and p_team not in ('kia','samsung','lg','doosan','kt','ssg','lotte','hanwha','nc','kiwoom'))
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>12
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  if not p_is_yb and p_yb_role<>'member' then raise exception 'YB role requires membership'; end if;
  if p_permissions->>'yb_roster'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff') or (p_is_yb and p_yb_role in ('director','manager'))) then raise exception 'Roster role required'; end if;
  if p_permissions->>'yb_calendar'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff') or (p_is_yb and p_yb_role in ('director','manager'))) then raise exception 'Calendar role required'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if not actor_admin and (p_is_admin or exists(select 1 from private.admins where user_id=p_user)) then
    raise exception 'Only administrators may manage administrator accounts';
  end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (p_status<>'approved' or (actor_admin and not p_is_admin) or (not actor_admin and p_staff_role not in ('staff','vice_staff'))) then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role,yb_role=p_yb_role,team=p_team,nickname=p_nickname,region=p_region where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;
commit;

-- Apply after 032. Only approved, unrestricted membership managers can read the pending count.
begin;
create function public.get_pending_member_count() returns bigint
language plpgsql stable security definer set search_path='' as $$
begin
  if not private.can_manage_members() then raise exception 'Administrator required' using errcode='42501';end if;
  return (select count(*) from private.member_accounts where status='pending');
end; $$;
revoke all on function public.get_pending_member_count() from public,anon,authenticated;
grant execute on function public.get_pending_member_count() to authenticated;
commit;

-- Apply after 033. Independent approved-member marble rooms with server-owned draws and a shared 30-second race.
-- Seeded original Box2D replay assigns anonymous trajectories to the canonical uniformly shuffled member ranking.
begin;
create table private.marble_rooms (
  id uuid primary key default gen_random_uuid(),
  code text not null unique,
  host_id uuid not null references public.profiles(id) on delete cascade,
  title text not null check(char_length(title) between 1 and 60),
  capacity integer not null check(capacity between 2 and 12),
  outcomes jsonb not null,
  phase text not null default 'waiting' check(phase in ('waiting','countdown','closed')),
  round jsonb,
  start_at timestamptz,
  finish_at timestamptz,
  revision bigint not null default 1,
  created_at timestamptz not null default now());
create table private.marble_players (
  room_id uuid not null references private.marble_rooms(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  ready boolean not null default false,
  joined_at timestamptz not null default now(),
  last_seen timestamptz not null default now(),
  primary key(room_id,user_id));
alter table private.marble_rooms enable row level security;
alter table private.marble_players enable row level security;
revoke all on private.marble_rooms,private.marble_players from public,anon,authenticated;

create function private.marble_random_index(p_max integer) returns integer
language plpgsql volatile set search_path='' as $$
declare number bigint; ceiling bigint;
begin
  if p_max<1 then raise exception 'Invalid random range'; end if;
  ceiling:=4294967296-mod(4294967296,p_max);
  loop
    number:=('x'||substr(replace(gen_random_uuid()::text,'-',''),1,8))::bit(32)::bigint;
    exit when number<ceiling;
  end loop;
  return mod(number,p_max)::integer;
end; $$;

create function private.marble_draw(p_players jsonb,p_outcomes jsonb) returns jsonb
language plpgsql volatile set search_path='' as $$
declare n integer:=jsonb_array_length(p_players); ranking integer[]; i integer; j integer; temp integer;
begin
  ranking:=array(select generate_series(0,n-1));
  for i in reverse n..2 loop
    j:=private.marble_random_index(i)+1;temp:=ranking[i];ranking[i]:=ranking[j];ranking[j]:=temp;
  end loop;
  return jsonb_build_object('seed',private.marble_random_index(2147483647),'ranking',to_jsonb(ranking),'players',p_players,'outcomes',p_outcomes);
end; $$;

create function private.marble_prune(p_room uuid) returns void
language plpgsql security definer set search_path='' as $$
declare room private.marble_rooms; removed integer;
begin
  select * into room from private.marble_rooms where id=p_room for update;
  if not found or room.phase='closed' or (room.start_at is not null and room.start_at<=now()) then return;end if;
  delete from private.marble_players where room_id=p_room and (last_seen<now()-interval '45 seconds' or not private.member_approved(user_id));
  get diagnostics removed=row_count;
  if removed>0 then
    update private.marble_players set ready=false where room_id=p_room;
    update private.marble_rooms set phase=case when exists(select 1 from private.marble_players where room_id=p_room and user_id=room.host_id) then 'waiting' else 'closed' end,
      start_at=null,finish_at=null,round=null,revision=revision+1 where id=p_room;
  end if;
end; $$;

create function private.marble_snapshot(p_room uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('id',r.id,'code',r.code,'title',r.title,'capacity',r.capacity,'host_id',r.host_id,'revision',r.revision,'server_time',now(),
    'phase',case when r.phase='closed' then 'closed' when r.finish_at<=now() then 'finished' when r.start_at<=now() then 'running' else r.phase end,
    'start_at',r.start_at,'finish_at',r.finish_at,'round',case when r.phase<>'closed' and r.start_at<=now() then r.round end,
    'players',coalesce((select jsonb_agg(jsonb_build_object('id',p.user_id,'ready',p.ready,'nickname',u.nickname,'team',u.team,'region',u.region,'staff_role',u.staff_role) order by p.joined_at,p.user_id)
      from private.marble_players p join public.profiles u on u.id=p.user_id where p.room_id=r.id),'[]'::jsonb))
  from private.marble_rooms r where r.id=p_room;
$$;

create function public.list_marble_rooms() returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
  if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
  select coalesce(jsonb_agg(jsonb_build_object('code',r.code,'title',r.title,'capacity',r.capacity,'host',u.nickname,'count',(select count(*) from private.marble_players where room_id=r.id)) order by r.created_at desc),'[]'::jsonb)
    into result from (select * from private.marble_rooms where phase='waiting' and created_at>now()-interval '24 hours' and exists(select 1 from private.marble_players where room_id=id and user_id=host_id and last_seen>now()-interval '45 seconds') order by created_at desc limit 30) r
    join public.profiles u on u.id=r.host_id;
  return result;
end; $$;

create function public.create_marble_room(p_title text,p_outcomes jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.marble_rooms; n integer;
begin
  if not private.member_approved(actor) then raise exception 'Approved member required';end if;
  if p_title is null or char_length(trim(p_title)) not between 1 and 60 or jsonb_typeof(p_outcomes) is distinct from 'array' then raise exception 'Invalid room values';end if;
  n:=jsonb_array_length(p_outcomes);
  if n not between 2 and 12 or exists(select 1 from jsonb_array_elements(p_outcomes) e where jsonb_typeof(e)<>'string' or char_length(trim(e#>>'{}')) not between 1 and 30) then raise exception 'Invalid room values';end if;
  perform pg_advisory_xact_lock(hashtextextended('marble-create:'||actor::text,0));
  if (select count(*) from private.marble_rooms where host_id=actor and created_at>now()-interval '1 hour')>=10 then raise exception 'Room limit exceeded';end if;
  loop
    begin
      insert into private.marble_rooms(code,host_id,title,capacity,outcomes) values(upper(substr(replace(gen_random_uuid()::text,'-',''),1,6)),actor,trim(p_title),n,p_outcomes) returning * into room;
      exit;
    exception when unique_violation then null;end;
  end loop;
  insert into private.marble_players(room_id,user_id) values(room.id,actor);
  return private.marble_snapshot(room.id);
end; $$;

create function public.join_marble_room(p_code text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.marble_rooms;
begin
  if not private.member_approved(actor) then raise exception 'Approved member required';end if;
  select * into room from private.marble_rooms where code=upper(trim(p_code)) for update;
  if not found or room.created_at<now()-interval '24 hours' then raise exception 'Room not found';end if;
  perform private.marble_prune(room.id);
  select * into room from private.marble_rooms where id=room.id;
  if room.phase='closed' then raise exception 'Room closed';end if;
  if exists(select 1 from private.marble_players where room_id=room.id and user_id=actor) then
    update private.marble_players set last_seen=now() where room_id=room.id and user_id=actor;
    return private.marble_snapshot(room.id);
  end if;
  if room.phase<>'waiting' then raise exception 'Game already starting';end if;
  if (select count(*) from private.marble_players where room_id=room.id)>=room.capacity then raise exception 'Room full';end if;
  insert into private.marble_players(room_id,user_id) values(room.id,actor);
  update private.marble_rooms set revision=revision+1 where id=room.id;
  return private.marble_snapshot(room.id);
end; $$;

create function public.get_marble_room(p_room uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
  if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
  perform 1 from private.marble_rooms where id=p_room for update;
  if not found then raise exception 'Room not found';end if;
  update private.marble_players set last_seen=now() where room_id=p_room and user_id=(select auth.uid());
  if not found then raise exception 'Room membership required';end if;
  perform private.marble_prune(p_room);
  return private.marble_snapshot(p_room);
end; $$;

create function public.set_marble_ready(p_room uuid,p_ready boolean) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.marble_rooms; people jsonb;
begin
  if not private.member_approved(actor) then raise exception 'Approved member required';end if;
  if p_ready is null then raise exception 'Invalid readiness';end if;
  select * into room from private.marble_rooms where id=p_room for update;
  if not found then raise exception 'Room not found';end if;
  update private.marble_players set last_seen=now() where room_id=p_room and user_id=actor;
  if not found then raise exception 'Room membership required';end if;
  perform private.marble_prune(p_room);
  select * into room from private.marble_rooms where id=p_room;
  if room.phase='closed' or (room.start_at is not null and room.start_at<=now()) then raise exception 'Game already starting';end if;
  update private.marble_players set ready=p_ready where room_id=p_room and user_id=actor;
  if not p_ready then
    update private.marble_rooms set phase='waiting',round=null,start_at=null,finish_at=null,revision=revision+1 where id=p_room;
  elsif room.phase='waiting' and (select count(*) from private.marble_players where room_id=p_room)=room.capacity
    and not exists(select 1 from private.marble_players where room_id=p_room and not ready) then
    select jsonb_agg(jsonb_build_object('id',p.user_id,'name',u.nickname) order by p.joined_at,p.user_id) into people from private.marble_players p join public.profiles u on u.id=p.user_id where p.room_id=p_room;
    update private.marble_rooms set phase='countdown',round=private.marble_draw(people,outcomes),start_at=now()+interval '5 seconds',finish_at=now()+interval '35 seconds',revision=revision+1 where id=p_room;
  else update private.marble_rooms set revision=revision+1 where id=p_room;end if;
  return private.marble_snapshot(p_room);
end; $$;

create function public.leave_marble_room(p_room uuid) returns void
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.marble_rooms;
begin
  if actor is null then raise exception 'Login required';end if;
  select * into room from private.marble_rooms where id=p_room for update;
  if not found then return;end if;
  if not exists(select 1 from private.marble_players where room_id=p_room and user_id=actor) then return;end if;
  delete from private.marble_players where room_id=p_room and user_id=actor;
  if actor=room.host_id then update private.marble_rooms set phase='closed',revision=revision+1 where id=p_room;
  elsif room.start_at is null or room.start_at>now() then
    update private.marble_players set ready=false where room_id=p_room;
    update private.marble_rooms set phase='waiting',round=null,start_at=null,finish_at=null,revision=revision+1 where id=p_room;
  end if;
end; $$;

revoke all on function private.marble_random_index(integer),private.marble_draw(jsonb,jsonb),private.marble_prune(uuid),private.marble_snapshot(uuid) from public,anon,authenticated;
revoke all on function public.list_marble_rooms(),public.create_marble_room(text,jsonb),public.join_marble_room(text),public.get_marble_room(uuid),public.set_marble_ready(uuid,boolean),public.leave_marble_room(uuid) from public,anon,authenticated;
grant execute on function public.list_marble_rooms(),public.create_marble_room(text,jsonb),public.join_marble_room(text),public.get_marble_room(uuid),public.set_marble_ready(uuid,boolean),public.leave_marble_room(uuid) to authenticated;

drop function public.create_marble_room(text,jsonb);
create function public.create_marble_room(p_capacity integer,p_losers integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.marble_rooms; n integer; p_outcomes jsonb;
begin
  if not private.member_approved(actor) then raise exception 'Approved member required';end if;
  if p_capacity is null or p_capacity not between 2 and 12 or p_losers is null or p_losers not between 1 and p_capacity-1 then raise exception 'Invalid room values';end if;
  n:=p_capacity;
  select jsonb_agg(case when i<=p_losers then '꽝' else '통과' end order by i) into p_outcomes from generate_series(1,n) i;
  perform pg_advisory_xact_lock(hashtextextended('marble-create:'||actor::text,0));
  if (select count(*) from private.marble_rooms where host_id=actor and created_at>now()-interval '1 hour')>=10 then raise exception 'Room limit exceeded';end if;
  loop
    begin
      insert into private.marble_rooms(code,host_id,title,capacity,outcomes) values(upper(substr(replace(gen_random_uuid()::text,'-',''),1,6)),actor,'마블룰렛',n,p_outcomes) returning * into room;
      exit;
    exception when unique_violation then null;end;
  end loop;
  insert into private.marble_players(room_id,user_id) values(room.id,actor);
  return private.marble_snapshot(room.id);
end; $$;
create or replace function private.marble_snapshot(p_room uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('id',r.id,'code',r.code,'title',r.title,'capacity',r.capacity,'losers',(select count(*) from jsonb_array_elements_text(r.outcomes) e where e='꽝'),'host_id',r.host_id,'revision',r.revision,'server_time',now(),
    'phase',case when r.phase='closed' then 'closed' when r.finish_at<=now() then 'finished' when r.start_at<=now() then 'running' else r.phase end,
    'start_at',r.start_at,'finish_at',r.finish_at,'simulation_seed',case when r.phase<>'closed' then r.round->'seed' end,'round',case when r.phase<>'closed' and r.start_at<=now() then r.round end,
    'players',coalesce((select jsonb_agg(jsonb_build_object('id',p.user_id,'ready',p.ready,'nickname',u.nickname,'team',u.team,'region',u.region,'staff_role',u.staff_role) order by p.joined_at,p.user_id)
      from private.marble_players p join public.profiles u on u.id=p.user_id where p.room_id=r.id),'[]'::jsonb))
  from private.marble_rooms r where r.id=p_room;
$$;
create function public.update_marble_settings(p_room uuid,p_capacity integer,p_losers integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.marble_rooms; chosen_outcomes jsonb;
begin
  if not private.member_approved(actor) then raise exception 'Approved member required';end if;
  if p_capacity is null or p_capacity not between 2 and 12 or p_losers is null or p_losers not between 1 and p_capacity-1 then raise exception 'Invalid room values';end if;
  select * into room from private.marble_rooms where id=p_room for update;
  if not found then raise exception 'Room not found';end if;
  if room.host_id<>actor then raise exception 'Host required';end if;
  perform private.marble_prune(p_room);
  select * into room from private.marble_rooms where id=p_room;
  if room.phase<>'waiting' then raise exception 'Room already starting';end if;
  if (select count(*) from private.marble_players where room_id=p_room)>p_capacity then raise exception 'Capacity below participants';end if;
  select jsonb_agg(case when i<=p_losers then '꽝' else '통과' end order by i) into chosen_outcomes from generate_series(1,p_capacity) i;
  update private.marble_rooms set capacity=p_capacity,outcomes=chosen_outcomes,round=null,start_at=null,finish_at=null,revision=revision+1 where id=p_room;
  update private.marble_players set ready=false where room_id=p_room;
  return private.marble_snapshot(p_room);
end; $$;
revoke all on function public.create_marble_room(integer,integer),public.update_marble_settings(uuid,integer,integer) from public,anon;
grant execute on function public.create_marble_room(integer,integer),public.update_marble_settings(uuid,integer,integer) to authenticated;

commit;

-- Apply after 034. Original maps and natural simulation timing; existing ladder rooms are unchanged.
begin;
alter table private.marble_rooms add column map_index integer not null default 0 check(map_index between 0 and 3);
create or replace function private.marble_snapshot(p_room uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('map_index',r.map_index,'map_name',(array['운명의 수레바퀴','BubblePop','Pot of greed','Yoru ni Kakeru'])[r.map_index+1],'playback_version',coalesce((r.round->>'playback_version')::integer,1),'playback_duration_ms',(r.round->>'duration_ms')::integer,'id',r.id,'code',r.code,'title',r.title,'capacity',r.capacity,'losers',(select count(*) from jsonb_array_elements_text(r.outcomes) e where e='꽝'),'host_id',r.host_id,'revision',r.revision,'server_time',now(),
    'phase',case when r.phase='closed' then 'closed' when r.finish_at<=now() then 'finished' when r.start_at<=now() then 'running' else r.phase end,
    'start_at',r.start_at,'finish_at',r.finish_at,'simulation_seed',case when r.phase<>'closed' then r.round->'seed' end,'round',case when r.phase<>'closed' and r.start_at<=now() then r.round end,
    'players',coalesce((select jsonb_agg(jsonb_build_object('id',p.user_id,'ready',p.ready,'nickname',u.nickname,'team',u.team,'region',u.region,'staff_role',u.staff_role) order by p.joined_at,p.user_id)
      from private.marble_players p join public.profiles u on u.id=p.user_id where p.room_id=r.id),'[]'::jsonb))
  from private.marble_rooms r where r.id=p_room;
$$;
create or replace function public.set_marble_ready(p_room uuid,p_ready boolean) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.marble_rooms; people jsonb;
begin
  if not private.member_approved(actor) then raise exception 'Approved member required';end if;
  if p_ready is null then raise exception 'Invalid readiness';end if;
  select * into room from private.marble_rooms where id=p_room for update;
  if not found then raise exception 'Room not found';end if;
  update private.marble_players set last_seen=now() where room_id=p_room and user_id=actor;
  if not found then raise exception 'Room membership required';end if;
  perform private.marble_prune(p_room);
  select * into room from private.marble_rooms where id=p_room;
  if room.phase='closed' or (room.start_at is not null and room.start_at<=now()) then raise exception 'Game already starting';end if;
  update private.marble_players set ready=p_ready where room_id=p_room and user_id=actor;
  if not p_ready then
    update private.marble_rooms set phase='waiting',round=null,start_at=null,finish_at=null,revision=revision+1 where id=p_room;
  elsif room.phase='waiting' and (select count(*) from private.marble_players where room_id=p_room)=room.capacity
    and not exists(select 1 from private.marble_players where room_id=p_room and not ready) then
    select jsonb_agg(jsonb_build_object('id',p.user_id,'name',u.nickname) order by p.joined_at,p.user_id) into people from private.marble_players p join public.profiles u on u.id=p.user_id where p.room_id=p_room;
    update private.marble_rooms set phase='countdown',round=private.marble_draw(people,outcomes)||jsonb_build_object('playback_version',2),start_at=now()+interval '5 seconds',finish_at=now()+interval '305 seconds',revision=revision+1 where id=p_room;
  else update private.marble_rooms set revision=revision+1 where id=p_room;end if;
  return private.marble_snapshot(p_room);
end; $$;


create function public.create_marble_room(p_capacity integer,p_losers integer,p_map integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare room jsonb;begin
 if p_map is null or p_map not between 0 and 3 then raise exception 'Invalid map';end if;
 room:=public.create_marble_room(p_capacity,p_losers);
 update private.marble_rooms set map_index=p_map where id=(room->>'id')::uuid;
 return private.marble_snapshot((room->>'id')::uuid);
end;$$;
create function public.update_marble_settings(p_room uuid,p_capacity integer,p_losers integer,p_map integer) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
 if p_map is null or p_map not between 0 and 3 then raise exception 'Invalid map';end if;
 perform public.update_marble_settings(p_room,p_capacity,p_losers);
 update private.marble_rooms set map_index=p_map where id=p_room;
 return private.marble_snapshot(p_room);
end;$$;
create function public.report_marble_duration(p_room uuid,p_seed integer,p_duration_ms integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare room private.marble_rooms; actor uuid:=(select auth.uid());begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into room from private.marble_rooms where id=p_room for update;
 if not found then raise exception 'Room not found';end if;
 if room.host_id<>actor then raise exception 'Host required';end if;
 if p_duration_ms is null or p_duration_ms not between 10000 and 300000 then raise exception 'Invalid playback duration';end if;
 if room.phase<>'countdown' or room.round->>'playback_version' is distinct from '2' or (room.round->>'seed')::integer is distinct from p_seed then raise exception 'Round changed';end if;
 if room.round->>'duration_ms' is null then
  update private.marble_rooms set round=jsonb_set(round,'{duration_ms}',to_jsonb(p_duration_ms)),finish_at=start_at+make_interval(secs=>p_duration_ms/1000.0),revision=revision+1 where id=p_room;
 end if;
 return private.marble_snapshot(p_room);
end;$$;
revoke all on function public.create_marble_room(integer,integer,integer),public.update_marble_settings(uuid,integer,integer,integer),public.report_marble_duration(uuid,integer,integer) from public,anon,authenticated;
grant execute on function public.create_marble_room(integer,integer,integer),public.update_marble_settings(uuid,integer,integer,integer),public.report_marble_duration(uuid,integer,integer) to authenticated;
commit;

-- Apply after 035. Button-only recruitment responses and ten-minute late-arrival choices.
begin;
alter table private.recruitment_responses drop constraint recruitment_responses_response_check;
alter table private.recruitment_responses add constraint recruitment_responses_response_check check(response in ('attend','late','decline'));
alter table private.recruitment_responses add column delay_minutes integer;
alter table private.recruitment_responses add constraint recruitment_responses_delay_check check(
 (response='late' and delay_minutes is not null and delay_minutes between 10 and 1430 and mod(delay_minutes,10)=0)
 or (response<>'late' and delay_minutes is null));

create or replace function public.get_recruitment_response(p_post uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb;begin
 if not exists(select 1 from public.posts where id=p_post and board='recruit' and deleted_at is null) then raise exception 'Recruitment post required';end if;
 if not private.member_approved((select auth.uid())) or private.menu_permission((select auth.uid()),'recruit') not in ('read','write') then raise exception 'Recruitment access required';end if;
 select jsonb_build_object('attend',count(*) filter(where r.response='attend'),'late',count(*) filter(where r.response='late'),'decline',count(*) filter(where r.response='decline'),
  'mine',max(r.response) filter(where r.user_id=(select auth.uid())), 'mine_delay_minutes',max(r.delay_minutes) filter(where r.user_id=(select auth.uid()))) into result
 from private.recruitment_responses r join public.comments c on c.id=r.comment_id where r.post_id=p_post and c.deleted_at is null;
 return result;
end;$$;

create function public.set_recruitment_response(p_post uuid,p_response text,p_delay_minutes integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());existing private.recruitment_responses;comment uuid;message text;duration text;
begin
 if actor is null or not private.member_approved(actor) or private.menu_permission(actor,'recruit') not in ('read','write') then raise exception 'Approved member required';end if;
 if p_response is null or p_response not in ('attend','late','decline') then raise exception 'Invalid recruitment response';end if;
 if (p_response='late' and (p_delay_minutes is null or p_delay_minutes not between 10 and 1430 or mod(p_delay_minutes,10)<>0))
  or (p_response<>'late' and p_delay_minutes is not null) then raise exception 'Invalid late duration';end if;
 perform 1 from public.posts where id=p_post and board='recruit' and deleted_at is null for share;
 if not found then raise exception 'Recruitment post required';end if;
 perform pg_advisory_xact_lock(hashtextextended('recruitment:'||p_post::text||':'||actor::text,0));
 select * into existing from private.recruitment_responses where post_id=p_post and user_id=actor for update;
 duration:=concat_ws(' ',case when p_delay_minutes/60>0 then (p_delay_minutes/60)::text||'시간' end,case when mod(p_delay_minutes,60)>0 then mod(p_delay_minutes,60)::text||'분' end);
 message:=case p_response when 'attend' then '참석합니다.' when 'decline' then '아쉽지만 이번에는 불참합니다. 마음만은 함께할게요!' else '참석합니다! 그런데 '||duration||'쯤 늦을 것 같아요.. ㅠ.ㅠ 조금만 기다려 주세요!' end;
 if existing.comment_id is not null then
  update public.comments set body=message,deleted_at=null where id=existing.comment_id and author_id=actor and post_id=p_post and (body is distinct from message or deleted_at is not null);
  update private.recruitment_responses set response=p_response,delay_minutes=p_delay_minutes,updated_at=now() where post_id=p_post and user_id=actor;
 else
  insert into public.comments(post_id,author_id,body) values(p_post,actor,message) returning id into comment;
  insert into private.recruitment_responses(post_id,user_id,comment_id,response,delay_minutes) values(p_post,actor,comment,p_response,p_delay_minutes);
 end if;
 return public.get_recruitment_response(p_post);
end;$$;

-- Older clients retain attend/decline; all writes use the same validation and message builder.
create or replace function public.set_recruitment_response(p_post uuid,p_response text) returns jsonb
language sql security definer set search_path='' as $$select public.set_recruitment_response(p_post,p_response,null);$$;
revoke all on function public.set_recruitment_response(uuid,text,integer),public.set_recruitment_response(uuid,text),public.get_recruitment_response(uuid) from public,anon,authenticated;
grant execute on function public.set_recruitment_response(uuid,text,integer),public.set_recruitment_response(uuid,text),public.get_recruitment_response(uuid) to authenticated;

-- The definer RPC above owns automatic comments; direct authenticated inserts/edits cannot bypass the buttons.
create policy recruitment_comments_automatic_insert on public.comments as restrictive for insert to authenticated
 with check(not exists(select 1 from public.posts p where p.id=post_id and p.board='recruit'));
create policy recruitment_comments_automatic_update on public.comments as restrictive for update to authenticated
 using(not exists(select 1 from public.posts p where p.id=post_id and p.board='recruit'))
 with check(not exists(select 1 from public.posts p where p.id=post_id and p.board='recruit'));
commit;

-- Apply after 036. Host removal, coffee stakes and ready-state exit protection.

begin;

alter table private.ladder_rooms add column bet_type text not null default 'none' check(bet_type in ('none','starbucks','mgc','compose'));

create or replace function private.ladder_snapshot(p_room uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('bet_type',r.bet_type,'id',r.id,'code',r.code,'title',r.title,'capacity',r.capacity,'losers',(select count(*) from jsonb_array_elements_text(r.outcomes) e where e='꽝'),'host_id',r.host_id,'revision',r.revision,'server_time',now(),
    'phase',case when r.phase='closed' then 'closed' when r.finish_at<=now() then 'finished' when r.start_at<=now() then 'running' else r.phase end,
    'start_at',r.start_at,'finish_at',r.finish_at,'round',case when r.phase<>'closed' and r.start_at<=now() then r.round end,
    'players',coalesce((select jsonb_agg(jsonb_build_object('id',p.user_id,'ready',p.ready,'nickname',u.nickname,'team',u.team,'region',u.region,'staff_role',u.staff_role) order by p.joined_at,p.user_id)
      from private.ladder_players p join public.profiles u on u.id=p.user_id where p.room_id=r.id),'[]'::jsonb))
  from private.ladder_rooms r where r.id=p_room;
$$;

create or replace function public.list_ladder_rooms() returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
  if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
  select coalesce(jsonb_agg(jsonb_build_object('bet_type',r.bet_type,'code',r.code,'title',r.title,'capacity',r.capacity,'host',u.nickname,'count',(select count(*) from private.ladder_players where room_id=r.id)) order by r.created_at desc),'[]'::jsonb)
    into result from (select * from private.ladder_rooms where phase='waiting' and created_at>now()-interval '24 hours' and exists(select 1 from private.ladder_players where room_id=id and user_id=host_id and last_seen>now()-interval '45 seconds') order by created_at desc limit 30) r
    join public.profiles u on u.id=r.host_id;
  return result;
end; $$;

create function public.create_ladder_room(p_capacity integer,p_losers integer,p_bet text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare room jsonb;begin
 if p_bet is null or p_bet not in ('none','starbucks','mgc','compose') then raise exception 'Invalid bet';end if;
 room:=public.create_ladder_room(p_capacity,p_losers);
 update private.ladder_rooms set bet_type=p_bet where id=(room->>'id')::uuid;
 return private.ladder_snapshot((room->>'id')::uuid);
end;$$;

create function public.update_ladder_settings(p_room uuid,p_capacity integer,p_losers integer,p_bet text) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
 if p_bet is null or p_bet not in ('none','starbucks','mgc','compose') then raise exception 'Invalid bet';end if;
 perform public.update_ladder_settings(p_room,p_capacity,p_losers);
 update private.ladder_rooms set bet_type=p_bet where id=p_room;
 return private.ladder_snapshot(p_room);
end;$$;

create function public.kick_ladder_player(p_room uuid,p_user uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.ladder_rooms;begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into room from private.ladder_rooms where id=p_room for update;
 if not found then raise exception 'Room not found';end if;
 if room.host_id<>actor or not exists(select 1 from private.ladder_players where room_id=p_room and user_id=actor) then raise exception 'Host required';end if;
 if p_user is null or p_user=actor then raise exception 'Invalid kick target';end if;
 if room.phase='closed' or (room.start_at is not null and room.start_at<=now()) then raise exception 'Game already starting';end if;
 delete from private.ladder_players where room_id=p_room and user_id=p_user;
 if not found then raise exception 'Player not found';end if;
 -- This removes one seat only. No blacklist or membership restriction is created.
 update private.ladder_players set ready=false where room_id=p_room;
 update private.ladder_rooms set phase='waiting',round=null,start_at=null,finish_at=null,revision=revision+1 where id=p_room;
 return private.ladder_snapshot(p_room);
end;$$;

create or replace function public.leave_ladder_room(p_room uuid) returns void
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.ladder_rooms;
begin
  if actor is null then raise exception 'Login required';end if;
  select * into room from private.ladder_rooms where id=p_room for update;
  if not found then return;end if;
  if not exists(select 1 from private.ladder_players where room_id=p_room and user_id=actor) then return;end if;
  if room.phase<>'closed' and (room.finish_at is null or room.finish_at>now()) then
    if room.start_at is not null and room.start_at<=now() then raise exception 'Game already starting';end if;
    if exists(select 1 from private.ladder_players where room_id=p_room and user_id=actor and ready) then raise exception 'Cancel readiness before leaving';end if;
  end if;
  delete from private.ladder_players where room_id=p_room and user_id=actor;
  if actor=room.host_id then update private.ladder_rooms set phase='closed',revision=revision+1 where id=p_room;
  elsif room.start_at is null or room.start_at>now() then
    update private.ladder_players set ready=false where room_id=p_room;
    update private.ladder_rooms set phase='waiting',round=null,start_at=null,finish_at=null,revision=revision+1 where id=p_room;
  end if;
end; $$;

alter table private.marble_rooms add column bet_type text not null default 'none' check(bet_type in ('none','starbucks','mgc','compose'));

create or replace function private.marble_snapshot(p_room uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('bet_type',r.bet_type,'map_index',r.map_index,'map_name',(array['운명의 수레바퀴','버블 팝','욕망의 항아리','밤을 달리다'])[r.map_index+1],'playback_version',coalesce((r.round->>'playback_version')::integer,1),'playback_duration_ms',(r.round->>'duration_ms')::integer,'id',r.id,'code',r.code,'title',r.title,'capacity',r.capacity,'losers',(select count(*) from jsonb_array_elements_text(r.outcomes) e where e='꽝'),'host_id',r.host_id,'revision',r.revision,'server_time',now(),
    'phase',case when r.phase='closed' then 'closed' when r.finish_at<=now() then 'finished' when r.start_at<=now() then 'running' else r.phase end,
    'start_at',r.start_at,'finish_at',r.finish_at,'simulation_seed',case when r.phase<>'closed' then r.round->'seed' end,'round',case when r.phase<>'closed' and r.start_at<=now() then r.round end,
    'players',coalesce((select jsonb_agg(jsonb_build_object('id',p.user_id,'ready',p.ready,'nickname',u.nickname,'team',u.team,'region',u.region,'staff_role',u.staff_role) order by p.joined_at,p.user_id)
      from private.marble_players p join public.profiles u on u.id=p.user_id where p.room_id=r.id),'[]'::jsonb))
  from private.marble_rooms r where r.id=p_room;
$$;

create or replace function public.list_marble_rooms() returns jsonb
language plpgsql security definer set search_path='' as $$
declare result jsonb;
begin
  if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
  select coalesce(jsonb_agg(jsonb_build_object('map_index',r.map_index,'map_name',(array['운명의 수레바퀴','버블 팝','욕망의 항아리','밤을 달리다'])[r.map_index+1],'bet_type',r.bet_type,'code',r.code,'title',r.title,'capacity',r.capacity,'host',u.nickname,'count',(select count(*) from private.marble_players where room_id=r.id)) order by r.created_at desc),'[]'::jsonb)
    into result from (select * from private.marble_rooms where phase='waiting' and created_at>now()-interval '24 hours' and exists(select 1 from private.marble_players where room_id=id and user_id=host_id and last_seen>now()-interval '45 seconds') order by created_at desc limit 30) r
    join public.profiles u on u.id=r.host_id;
  return result;
end; $$;

create function public.create_marble_room(p_capacity integer,p_losers integer,p_map integer,p_bet text) returns jsonb
language plpgsql security definer set search_path='' as $$
declare room jsonb;begin
 if p_bet is null or p_bet not in ('none','starbucks','mgc','compose') then raise exception 'Invalid bet';end if;
 room:=public.create_marble_room(p_capacity,p_losers,p_map);
 update private.marble_rooms set bet_type=p_bet where id=(room->>'id')::uuid;
 return private.marble_snapshot((room->>'id')::uuid);
end;$$;

create function public.update_marble_settings(p_room uuid,p_capacity integer,p_losers integer,p_map integer,p_bet text) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
 if p_bet is null or p_bet not in ('none','starbucks','mgc','compose') then raise exception 'Invalid bet';end if;
 perform public.update_marble_settings(p_room,p_capacity,p_losers,p_map);
 update private.marble_rooms set bet_type=p_bet where id=p_room;
 return private.marble_snapshot(p_room);
end;$$;

create function public.kick_marble_player(p_room uuid,p_user uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.marble_rooms;begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into room from private.marble_rooms where id=p_room for update;
 if not found then raise exception 'Room not found';end if;
 if room.host_id<>actor or not exists(select 1 from private.marble_players where room_id=p_room and user_id=actor) then raise exception 'Host required';end if;
 if p_user is null or p_user=actor then raise exception 'Invalid kick target';end if;
 if room.phase='closed' or (room.start_at is not null and room.start_at<=now()) then raise exception 'Game already starting';end if;
 delete from private.marble_players where room_id=p_room and user_id=p_user;
 if not found then raise exception 'Player not found';end if;
 -- This removes one seat only. No blacklist or membership restriction is created.
 update private.marble_players set ready=false where room_id=p_room;
 update private.marble_rooms set phase='waiting',round=null,start_at=null,finish_at=null,revision=revision+1 where id=p_room;
 return private.marble_snapshot(p_room);
end;$$;

create or replace function public.leave_marble_room(p_room uuid) returns void
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid()); room private.marble_rooms;
begin
  if actor is null then raise exception 'Login required';end if;
  select * into room from private.marble_rooms where id=p_room for update;
  if not found then return;end if;
  if not exists(select 1 from private.marble_players where room_id=p_room and user_id=actor) then return;end if;
  if room.phase<>'closed' and (room.finish_at is null or room.finish_at>now()) then
    if room.start_at is not null and room.start_at<=now() then raise exception 'Game already starting';end if;
    if exists(select 1 from private.marble_players where room_id=p_room and user_id=actor and ready) then raise exception 'Cancel readiness before leaving';end if;
  end if;
  delete from private.marble_players where room_id=p_room and user_id=actor;
  if actor=room.host_id then update private.marble_rooms set phase='closed',revision=revision+1 where id=p_room;
  elsif room.start_at is null or room.start_at>now() then
    update private.marble_players set ready=false where room_id=p_room;
    update private.marble_rooms set phase='waiting',round=null,start_at=null,finish_at=null,revision=revision+1 where id=p_room;
  end if;
end; $$;

revoke all on function public.create_ladder_room(integer,integer,text),public.update_ladder_settings(uuid,integer,integer,text),public.kick_ladder_player(uuid,uuid),public.create_marble_room(integer,integer,integer,text),public.update_marble_settings(uuid,integer,integer,integer,text),public.kick_marble_player(uuid,uuid) from public,anon,authenticated;

grant execute on function public.create_ladder_room(integer,integer,text),public.update_ladder_settings(uuid,integer,integer,text),public.kick_ladder_player(uuid,uuid),public.create_marble_room(integer,integer,integer,text),public.update_marble_settings(uuid,integer,integer,integer,text),public.kick_marble_player(uuid,uuid) to authenticated;

commit;

-- Apply after 037. Three separately permissioned Daejeon photo albums.

begin;

alter table private.member_permissions drop constraint member_permissions_board_check;
alter table private.member_permissions add constraint member_permissions_board_check check(board in ('free','humor','gallery','notice','staff','yb','gallery_flash','gallery_attendance','gallery_meetup','gallery_daejeon_flash','gallery_daejeon_attendance','gallery_daejeon_meetup','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit'));
alter table public.posts drop constraint posts_category_check;
alter table public.posts add constraint posts_category_check check (
 (board='free' and category is not null and category in ('info','chat','question'))
 or (board='gallery' and (category is null or category in ('meetup','flash','meme','attendance','daejeon_flash','daejeon_attendance','daejeon_meetup')))
 or (board='staff' and category is not null and category in ('plot','minutes'))
 or (board not in ('free','gallery','staff') and category is null));

create or replace function private.post_menu(p_board text,p_category text) returns text
language sql immutable set search_path='' as $$
  select case when p_board='gallery' then case p_category when 'daejeon_flash' then 'gallery_daejeon_flash' when 'daejeon_attendance' then 'gallery_daejeon_attendance' when 'daejeon_meetup' then 'gallery_daejeon_meetup' when 'flash' then 'gallery_flash' when 'attendance' then 'gallery_attendance' when 'meme' then 'gallery_flash' when 'meetup' then 'gallery_meetup' else case when p_category is null then 'gallery_meetup' end end
    when p_board='staff' then case when p_category='minutes' then 'staff_minutes' when p_category='plot' or p_category is null then 'staff_plot' end
    when p_board='yb' then 'yb_holics' when p_board in ('free','humor','notice','recruit') then p_board end;
$$;

create or replace function private.menu_permission(p_user uuid,p_menu text) returns text
language plpgsql stable security definer set search_path='' as $$
declare override_access text; member_role text;
begin
  if p_menu is null or p_menu not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','gallery_daejeon_flash','gallery_daejeon_attendance','gallery_daejeon_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit') then return 'deny'; end if;
  if p_user is null then return 'deny'; end if;
  if not private.member_approved(p_user) then return 'deny'; end if;
  if exists(select 1 from private.admins where user_id=p_user) then return 'write'; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  select access into override_access from private.member_permissions where user_id=p_user and board=p_menu;
  if found then return case when p_menu in ('yb_roster','yb_calendar') and override_access='write' and not private.roster_editor_role(p_user) then 'read' else override_access end; end if;
  select staff_role into member_role from public.profiles where id=p_user;
  if p_menu in ('free','humor','recruit','gallery_flash','gallery_attendance','gallery_meetup','gallery_daejeon_flash','gallery_daejeon_attendance','gallery_daejeon_meetup') then return 'write'; end if;
  if p_menu='notice' then return case when member_role in ('staff','vice_staff') then 'write' else 'read' end; end if;
  if p_menu in ('staff_plot','staff_minutes') then return case when member_role in ('staff','vice_staff') then 'write' else 'deny' end; end if;
  if p_menu='yb_roster' then return case when private.roster_editor_role(p_user) then 'write' else 'read' end; end if;
  if p_menu='yb_calendar' then return case when private.roster_editor_role(p_user) then 'write' else 'read' end; end if;
  if member_role in ('staff','vice_staff') or private.is_yb_member(p_user) then return 'write'; end if;
  return 'deny';
end; $$;

create or replace function private.board_permission(p_user uuid,p_board text) returns text
language plpgsql stable security definer set search_path='' as $$
declare modes text[];
begin
  if p_board='gallery' then select array_agg(private.menu_permission(p_user,menu)) into modes from unnest(array['gallery_flash','gallery_attendance','gallery_meetup','gallery_daejeon_flash','gallery_daejeon_attendance','gallery_daejeon_meetup']) menu;
  elsif p_board='staff' then select array_agg(private.menu_permission(p_user,menu)) into modes from unnest(array['staff_plot','staff_minutes']) menu;
  else return private.menu_permission(p_user,case when p_board='yb' then 'yb_holics' else p_board end); end if;
  return case when 'write'=any(modes) then 'write' when 'read'=any(modes) then 'read' else 'deny' end;
end; $$;

create or replace function public.get_menu_permissions() returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_object_agg(menu,jsonb_build_object('read',mode in ('read','write'),'write',mode='write')) from
    (select menu,private.menu_permission((select auth.uid()),menu) mode from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','gallery_daejeon_flash','gallery_daejeon_attendance','gallery_daejeon_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit']) menu) permissions;
$$;

create or replace function private.admin_member_snapshot(p_user uuid) returns jsonb
language sql stable set search_path='' as $$
  select jsonb_build_object('id',p.id,'username',a.username,'nickname',p.nickname,'region',p.region,'team',p.team,
    'staff_role',p.staff_role,'yb_role',case when private.is_yb_member(p.id) then p.yb_role else 'member' end,'status',a.status,'yb_requested',a.yb_requested,'revision',a.revision,'created_at',p.created_at,'restriction_start',a.restriction_start,'restriction_end',a.restriction_end,'restriction_reason',a.restriction_reason,'is_restricted',private.restriction_active(p.id),
    'is_admin',exists(select 1 from private.admins where user_id=p.id),'is_yb_member',private.is_yb_member(p.id),
    'permissions',coalesce((select jsonb_object_agg(board,access) from private.member_permissions where user_id=p.id),'{}'::jsonb),
    'effective', (select jsonb_object_agg(board,private.menu_permission(p.id,board)) from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','gallery_daejeon_flash','gallery_daejeon_attendance','gallery_daejeon_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit']) board))
  from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=p_user;
$$;

create or replace function public.approve_member(p_user uuid) returns void
language plpgsql security definer set search_path='' as $$
declare member_settings jsonb; full_permissions jsonb;
begin
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  member_settings:=private.admin_member_snapshot(p_user);
  if member_settings is null then raise exception 'Member not found'; end if;
  select jsonb_object_agg(board,coalesce(member_settings->'permissions'->>board,'default')) into full_permissions
  from unnest(array['free','humor','gallery_flash','gallery_attendance','gallery_meetup','gallery_daejeon_flash','gallery_daejeon_attendance','gallery_daejeon_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit']) board;
  perform public.admin_update_member(p_user,'approved',member_settings->>'staff_role',(member_settings->>'is_yb_member')::boolean,
    coalesce(member_settings->>'yb_role','member'),(member_settings->>'is_admin')::boolean,member_settings->>'team',full_permissions,(member_settings->>'revision')::bigint);
end; $$;

create or replace function public.admin_update_member(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_yb_role text,p_is_admin boolean,p_team text,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor_admin boolean; current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  actor_admin:=private.is_admin();
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_yb_role is null or p_yb_role not in ('member','director','manager')
    or (p_team is not null and p_team not in ('kia','samsung','lg','doosan','kt','ssg','lotte','hanwha','nc','kiwoom'))
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>15
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','gallery_daejeon_flash','gallery_daejeon_attendance','gallery_daejeon_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  if not p_is_yb and p_yb_role<>'member' then raise exception 'YB role requires membership'; end if;
  if p_permissions->>'yb_roster'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff') or (p_is_yb and p_yb_role in ('director','manager'))) then raise exception 'Roster role required'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if not actor_admin and (p_is_admin or exists(select 1 from private.admins where user_id=p_user)) then
    raise exception 'Only administrators may manage administrator accounts';
  end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (p_status<>'approved' or (actor_admin and not p_is_admin) or (not actor_admin and p_staff_role not in ('staff','vice_staff'))) then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role,yb_role=p_yb_role,team=p_team where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;

create or replace function public.admin_update_member_with_profile(p_user uuid,p_status text,p_staff_role text,p_is_yb boolean,p_yb_role text,p_is_admin boolean,p_team text,p_nickname text,p_region text,p_permissions jsonb,p_revision bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor_admin boolean; current_revision bigint; previous jsonb; updated jsonb; board_key text; mode text; actor uuid:=(select auth.uid());
begin
  -- Serialize administrator membership mutations and protect the final administrator.
  perform pg_advisory_xact_lock(hashtextextended('community-member-administration',0));
  if not private.can_manage_members() then raise exception 'Administrator required'; end if;
  actor_admin:=private.is_admin();
  p_nickname:=trim(p_nickname);p_region:=trim(p_region);
  if p_nickname is null or char_length(p_nickname) not between 2 and 20 or p_nickname ~ '[[:cntrl:]]' then raise exception 'Invalid profile nickname';end if;
  if p_region is null or char_length(p_region) not between 1 and 20 or p_region ~ '[[:cntrl:]]' then raise exception 'Invalid profile region';end if;
  if p_user is null or p_status is null or p_status not in ('pending','approved','rejected','suspended')
    or p_staff_role is null or p_staff_role not in ('member','staff','vice_staff') or p_is_yb is null or p_is_admin is null
    or p_yb_role is null or p_yb_role not in ('member','director','manager')
    or (p_team is not null and p_team not in ('kia','samsung','lg','doosan','kt','ssg','lotte','hanwha','nc','kiwoom'))
    or p_revision is null or jsonb_typeof(p_permissions) is distinct from 'object' then raise exception 'Invalid member settings'; end if;
  if (select count(*) from jsonb_object_keys(p_permissions))<>15
    or exists(select 1 from jsonb_each_text(p_permissions) entry where entry.key not in ('free','humor','gallery_flash','gallery_attendance','gallery_meetup','gallery_daejeon_flash','gallery_daejeon_attendance','gallery_daejeon_meetup','notice','staff_plot','staff_minutes','yb_roster','yb_calendar','yb_holics','recruit') or entry.value not in ('default','deny','read','write') or entry.value is null)
    then raise exception 'Invalid board permissions'; end if;
  if not p_is_yb and p_yb_role<>'member' then raise exception 'YB role requires membership'; end if;
  if p_permissions->>'yb_roster'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff') or (p_is_yb and p_yb_role in ('director','manager'))) then raise exception 'Roster role required'; end if;
  if p_permissions->>'yb_calendar'='write' and not (p_is_admin or p_staff_role in ('staff','vice_staff') or (p_is_yb and p_yb_role in ('director','manager'))) then raise exception 'Calendar role required'; end if;
  select revision into current_revision from private.member_accounts where user_id=p_user for update;
  if not found then raise exception 'Member not found'; end if;
  if current_revision<>p_revision then raise exception 'Member settings changed; reload required'; end if;
  if not actor_admin and (p_is_admin or exists(select 1 from private.admins where user_id=p_user)) then
    raise exception 'Only administrators may manage administrator accounts';
  end if;
  if p_is_admin and p_status<>'approved' then raise exception 'Administrator must remain approved'; end if;
  if p_user=actor and (p_status<>'approved' or (actor_admin and not p_is_admin) or (not actor_admin and p_staff_role not in ('staff','vice_staff'))) then raise exception 'Cannot remove your own administrator access'; end if;
  if exists(select 1 from private.admins where user_id=p_user) and not p_is_admin
    and (select count(*) from private.admins d join private.member_accounts a on a.user_id=d.user_id where a.status='approved')<=1
    then raise exception 'Cannot remove final administrator'; end if;
  previous:=private.admin_member_snapshot(p_user);
  update private.member_accounts set status=p_status,revision=revision+1,
    approved_at=case when p_status='approved' and status<>'approved' then now() else approved_at end,
    approved_by=case when p_status='approved' and status<>'approved' then actor else approved_by end where user_id=p_user;
  update public.profiles set staff_role=p_staff_role,yb_role=p_yb_role,team=p_team,nickname=p_nickname,region=p_region where id=p_user;
  if p_is_admin then insert into private.admins(user_id) values(p_user) on conflict do nothing;
  else delete from private.admins where user_id=p_user; end if;
  if p_is_yb then insert into private.board_memberships(user_id,board) values(p_user,'yb') on conflict do nothing;
  else delete from private.board_memberships where user_id=p_user and board='yb'; end if;
  delete from private.member_permissions where user_id=p_user;
  for board_key,mode in select key,value from jsonb_each_text(p_permissions) loop
    if mode<>'default' then insert into private.member_permissions(user_id,board,access) values(p_user,board_key,mode); end if;
  end loop;
  updated:=private.admin_member_snapshot(p_user);
  insert into private.admin_audit(actor_id,target_id,detail) values(actor,p_user,jsonb_build_object('before',previous,'after',updated));
  return updated;
end; $$;

commit;

-- Apply after 038. Exactly-once game records and host-controlled rematches.

begin;

create table private.game_results (
 game text not null check(game in ('ladder','marble')),
 room_id uuid not null,
 round_number bigint not null check(round_number>0),
 user_id uuid not null references auth.users(id) on delete cascade,
 is_loss boolean not null,
 finished_at timestamptz not null,
 primary key(game,room_id,round_number,user_id));
create index game_results_by_member on private.game_results(user_id,game,is_loss);
alter table private.game_results enable row level security;
revoke all on private.game_results from public,anon,authenticated;
-- Existing rounds are not presented as a complete historical record.
alter table private.ladder_rooms add column round_number bigint not null default 1 check(round_number>0),add column records_enabled boolean not null default false;
alter table private.marble_rooms add column round_number bigint not null default 1 check(round_number>0),add column records_enabled boolean not null default false;
alter table private.ladder_rooms alter column records_enabled set default true;
alter table private.marble_rooms alter column records_enabled set default true;

create function private.game_loss_indexes(p_game text,p_round jsonb) returns integer[]
language plpgsql immutable set search_path='' as $$
declare n integer:=jsonb_array_length(p_round->'players');losses integer[]:='{}';seat integer;lane integer;row_id integer;rung jsonb;player_index integer;losers integer;
begin
 if n<2 then return losses;end if;
 if p_game='ladder' then
  for seat in 0..n-1 loop
   lane:=seat;
   for row_id in 0..jsonb_array_length(p_round->'ladder'->'rungs')-1 loop
    rung:=p_round->'ladder'->'rungs'->row_id;
    if lane<n-1 and coalesce((rung->>lane)::boolean,false) then lane:=lane+1;
    elsif lane>0 and coalesce((rung->>(lane-1))::boolean,false) then lane:=lane-1;end if;
   end loop;
   if p_round->'outcomes'->>((p_round->'slots'->>lane)::integer)='꽝' then losses:=array_append(losses,(p_round->'seats'->>seat)::integer);end if;
  end loop;
 elsif p_game='marble' then
  select count(*) into losers from jsonb_array_elements_text(p_round->'outcomes') e where e='꽝';
  for seat in n-losers..n-1 loop losses:=array_append(losses,(p_round->'ranking'->>seat)::integer);end loop;
 else raise exception 'Invalid game';end if;
 return losses;
end;$$;

create function private.record_completed_game(p_game text,p_room uuid) returns void
language plpgsql security definer set search_path='' as $$
declare r record;losses integer[];i integer;person uuid;
begin
 if p_game not in ('ladder','marble') or p_game is null then raise exception 'Invalid game';end if;
 execute format('select phase,round,start_at,finish_at,round_number,records_enabled from private.%I where id=$1 for update',p_game||'_rooms') into r using p_room;
 if r is null or not r.records_enabled or r.phase<>'countdown' or r.round is null or r.start_at is null or r.finish_at is null or r.finish_at>now() or r.finish_at<=r.start_at then return;end if;
 losses:=private.game_loss_indexes(p_game,r.round);
 for i in 0..jsonb_array_length(r.round->'players')-1 loop
  person:=(r.round->'players'->i->>'id')::uuid;
  if exists(select 1 from auth.users where id=person) then
   insert into private.game_results(game,room_id,round_number,user_id,is_loss,finished_at)
   values(p_game,p_room,r.round_number,person,i=any(losses),r.finish_at) on conflict do nothing;
  end if;
 end loop;
end;$$;

create function private.preserve_game_round() returns trigger
language plpgsql security definer set search_path='' as $$
begin
 if old.records_enabled and old.phase='countdown' and old.round is not null and old.finish_at<=now() then
  perform private.record_completed_game(tg_argv[0],old.id);
 end if;
 if new.start_at is not null and new.start_at is distinct from old.start_at then new.records_enabled:=true;end if;
 return new;
end;$$;
create trigger ladder_round_records before update on private.ladder_rooms for each row execute function private.preserve_game_round('ladder');
create trigger marble_round_records before update on private.marble_rooms for each row execute function private.preserve_game_round('marble');

create function public.get_my_game_records() returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r record;result jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 -- Also settle completed rounds when every player has already closed the page.
 for r in select id from private.ladder_rooms g where records_enabled and phase='countdown' and finish_at<=now() and round->'players' @> jsonb_build_array(jsonb_build_object('id',actor))
  and not exists(select 1 from private.game_results s where s.game='ladder' and s.room_id=g.id and s.round_number=g.round_number and s.user_id=actor) order by id
 loop perform private.record_completed_game('ladder',r.id);end loop;
 for r in select id from private.marble_rooms g where records_enabled and phase='countdown' and finish_at<=now() and round->'players' @> jsonb_build_array(jsonb_build_object('id',actor))
  and not exists(select 1 from private.game_results s where s.game='marble' and s.room_id=g.id and s.round_number=g.round_number and s.user_id=actor) order by id
 loop perform private.record_completed_game('marble',r.id);end loop;
 select jsonb_build_object(
 'ladder',jsonb_build_object('wins',count(*) filter(where game='ladder' and not is_loss),'losses',count(*) filter(where game='ladder' and is_loss)),
 'marble',jsonb_build_object('wins',count(*) filter(where game='marble' and not is_loss),'losses',count(*) filter(where game='marble' and is_loss)))
 into result from private.game_results where user_id=actor;
 return result;
end;$$;

create or replace function private.ladder_snapshot(p_room uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('round_number',r.round_number,'bet_type',r.bet_type,'id',r.id,'code',r.code,'title',r.title,'capacity',r.capacity,'losers',(select count(*) from jsonb_array_elements_text(r.outcomes) e where e='꽝'),'host_id',r.host_id,'revision',r.revision,'server_time',now(),
    'phase',case when r.phase='closed' then 'closed' when r.finish_at<=now() then 'finished' when r.start_at<=now() then 'running' else r.phase end,
    'start_at',r.start_at,'finish_at',r.finish_at,'round',case when r.phase<>'closed' and r.start_at<=now() then r.round end,
    'players',coalesce((select jsonb_agg(jsonb_build_object('id',p.user_id,'ready',p.ready,'nickname',u.nickname,'team',u.team,'region',u.region,'staff_role',u.staff_role) order by p.joined_at,p.user_id)
      from private.ladder_players p join public.profiles u on u.id=p.user_id where p.room_id=r.id),'[]'::jsonb))
  from private.ladder_rooms r where r.id=p_room;
$$;

create or replace function public.get_ladder_room(p_room uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
  if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
  perform 1 from private.ladder_rooms where id=p_room for update;
  if not found then raise exception 'Room not found';end if;
  update private.ladder_players set last_seen=now() where room_id=p_room and user_id=(select auth.uid());
  if not found then raise exception 'Room membership required';end if;
  perform private.ladder_prune(p_room);
  perform private.record_completed_game('ladder',p_room);
  return private.ladder_snapshot(p_room);
end; $$;

create function public.replay_ladder_room(p_room uuid,p_round_number bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.ladder_rooms;people integer;losers integer;chosen jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into r from private.ladder_rooms where id=p_room for update;
 if not found then raise exception 'Room not found';end if;
 if r.host_id<>actor or not exists(select 1 from private.ladder_players where room_id=p_room and user_id=actor) then raise exception 'Host required';end if;
 if p_round_number is distinct from r.round_number then raise exception 'Round changed';end if;
 if r.phase<>'countdown' or r.finish_at is null or r.finish_at>now() or r.round is null then raise exception 'Game not finished';end if;
 select count(*) into people from private.ladder_players where room_id=p_room;
 if people<2 then raise exception 'Two players required';end if;
 perform private.record_completed_game('ladder',p_room);
 select least(count(*)::integer,people-1) into losers from jsonb_array_elements_text(r.outcomes) e where e='꽝';
 select jsonb_agg(case when n<=losers then '꽝' else '통과' end order by n) into chosen from generate_series(1,people) n;
 update private.ladder_players set ready=false where room_id=p_room;
 update private.ladder_rooms set phase='waiting',round=null,start_at=null,finish_at=null,round_number=round_number+1,
  records_enabled=true,capacity=people,outcomes=chosen,revision=revision+1,created_at=now() where id=p_room;
 return private.ladder_snapshot(p_room);
end;$$;

create or replace function private.marble_snapshot(p_room uuid) returns jsonb
language sql stable security definer set search_path='' as $$
  select jsonb_build_object('round_number',r.round_number,'bet_type',r.bet_type,'map_index',r.map_index,'map_name',(array['운명의 수레바퀴','버블 팝','욕망의 항아리','밤을 달리다'])[r.map_index+1],'playback_version',coalesce((r.round->>'playback_version')::integer,1),'playback_duration_ms',(r.round->>'duration_ms')::integer,'id',r.id,'code',r.code,'title',r.title,'capacity',r.capacity,'losers',(select count(*) from jsonb_array_elements_text(r.outcomes) e where e='꽝'),'host_id',r.host_id,'revision',r.revision,'server_time',now(),
    'phase',case when r.phase='closed' then 'closed' when r.finish_at<=now() then 'finished' when r.start_at<=now() then 'running' else r.phase end,
    'start_at',r.start_at,'finish_at',r.finish_at,'simulation_seed',case when r.phase<>'closed' then r.round->'seed' end,'round',case when r.phase<>'closed' and r.start_at<=now() then r.round end,
    'players',coalesce((select jsonb_agg(jsonb_build_object('id',p.user_id,'ready',p.ready,'nickname',u.nickname,'team',u.team,'region',u.region,'staff_role',u.staff_role) order by p.joined_at,p.user_id)
      from private.marble_players p join public.profiles u on u.id=p.user_id where p.room_id=r.id),'[]'::jsonb))
  from private.marble_rooms r where r.id=p_room;
$$;

create or replace function public.get_marble_room(p_room uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
  if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
  perform 1 from private.marble_rooms where id=p_room for update;
  if not found then raise exception 'Room not found';end if;
  update private.marble_players set last_seen=now() where room_id=p_room and user_id=(select auth.uid());
  if not found then raise exception 'Room membership required';end if;
  perform private.marble_prune(p_room);
  perform private.record_completed_game('marble',p_room);
  return private.marble_snapshot(p_room);
end; $$;

create function public.replay_marble_room(p_room uuid,p_round_number bigint) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.marble_rooms;people integer;losers integer;chosen jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into r from private.marble_rooms where id=p_room for update;
 if not found then raise exception 'Room not found';end if;
 if r.host_id<>actor or not exists(select 1 from private.marble_players where room_id=p_room and user_id=actor) then raise exception 'Host required';end if;
 if p_round_number is distinct from r.round_number then raise exception 'Round changed';end if;
 if r.phase<>'countdown' or r.finish_at is null or r.finish_at>now() or r.round is null then raise exception 'Game not finished';end if;
 select count(*) into people from private.marble_players where room_id=p_room;
 if people<2 then raise exception 'Two players required';end if;
 perform private.record_completed_game('marble',p_room);
 select least(count(*)::integer,people-1) into losers from jsonb_array_elements_text(r.outcomes) e where e='꽝';
 select jsonb_agg(case when n<=losers then '꽝' else '통과' end order by n) into chosen from generate_series(1,people) n;
 update private.marble_players set ready=false where room_id=p_room;
 update private.marble_rooms set phase='waiting',round=null,start_at=null,finish_at=null,round_number=round_number+1,
  records_enabled=true,capacity=people,outcomes=chosen,revision=revision+1,created_at=now() where id=p_room;
 return private.marble_snapshot(p_room);
end;$$;

revoke all on function private.game_loss_indexes(text,jsonb),private.record_completed_game(text,uuid),private.preserve_game_round() from public,anon,authenticated;

revoke all on function public.get_my_game_records(),public.replay_ladder_room(uuid,bigint),public.replay_marble_room(uuid,bigint) from public,anon,authenticated;

grant execute on function public.get_my_game_records(),public.replay_ladder_room(uuid,bigint),public.replay_marble_room(uuid,bigint) to authenticated;

commit;


-- Apply after 039. Snapshot bet details and coffee obligations per completed round.
begin;

alter table private.game_results
 add column bet_type text check(bet_type in ('none','starbucks','mgc','compose')),
 add column participant_count smallint check(participant_count between 2 and 12),
 add column loser_count smallint check(loser_count>=1 and loser_count<participant_count),
 add column gifts_received smallint check(gifts_received>=0),
 add column gifts_sent smallint check(gifts_sent>=0),
 add constraint game_result_bet_details_complete check(
  (bet_type is null and participant_count is null and loser_count is null and gifts_received is null and gifts_sent is null)
  or (bet_type is not null and participant_count is not null and loser_count is not null and gifts_received is not null and gifts_sent is not null
   and (bet_type<>'none' or (gifts_received=0 and gifts_sent=0))
   and (not is_loss or gifts_received=0) and (is_loss or gifts_sent=0)));

-- Every passing player receives one coffee. Losers share that many coffees.
-- The stable result order assigns any indivisible remainder one at a time.
create function private.game_gift_quantities(p_bet text,p_count integer,p_losses integer[],p_index integer)
returns integer[] language plpgsql immutable set search_path='' as $$
declare losers integer:=cardinality(p_losses);position integer:=array_position(p_losses,p_index);winners integer:=p_count-losers;
begin
 if p_bet='none' then return array[0,0];end if;
 if p_bet is null or p_bet not in ('starbucks','mgc','compose') or p_count<2 or p_count>12 or losers<1 or losers>=p_count or p_index<0 or p_index>=p_count then raise exception 'Invalid gift result';end if;
 if position is null then return array[1,0];end if;
 return array[0,winners/losers+case when position<=winners%losers then 1 else 0 end];
end;$$;

create or replace function private.record_completed_game(p_game text,p_room uuid) returns void
language plpgsql security definer set search_path='' as $$
declare r record;losses integer[];i integer;person uuid;people integer;gifts integer[];
begin
 if p_game not in ('ladder','marble') or p_game is null then raise exception 'Invalid game';end if;
 execute format('select phase,round,start_at,finish_at,round_number,records_enabled,bet_type from private.%I where id=$1 for update',p_game||'_rooms') into r using p_room;
 if r is null or not r.records_enabled or r.phase<>'countdown' or r.round is null or r.start_at is null or r.finish_at is null or r.finish_at>now() or r.finish_at<=r.start_at then return;end if;
 losses:=private.game_loss_indexes(p_game,r.round);people:=jsonb_array_length(r.round->'players');
 for i in 0..people-1 loop
  person:=(r.round->'players'->i->>'id')::uuid;
  if exists(select 1 from auth.users where id=person) then
   gifts:=private.game_gift_quantities(r.bet_type,people,losses,i);
   insert into private.game_results(game,room_id,round_number,user_id,is_loss,finished_at,bet_type,participant_count,loser_count,gifts_received,gifts_sent)
   values(p_game,p_room,r.round_number,person,i=any(losses),r.finish_at,r.bet_type,people,cardinality(losses),gifts[1],gifts[2]) on conflict do nothing;
  end if;
 end loop;
end;$$;

-- Recover 039 details only when its exact original round still exists unchanged.
-- Older overwritten rounds retain their total wins/losses as unclassified records.
do $$declare game_kind text;r record;p record;losses integer[];people integer;gifts integer[];begin
 foreach game_kind in array array['ladder','marble'] loop
  for r in execute format('select g.id,g.round,g.round_number,g.finish_at,g.bet_type from private.%I g where g.round is not null and exists(select 1 from private.game_results s where s.game=$1 and s.room_id=g.id and s.round_number=g.round_number and s.finished_at=g.finish_at and s.bet_type is null)',game_kind||'_rooms') using game_kind loop
   people:=jsonb_array_length(r.round->'players');losses:=private.game_loss_indexes(game_kind,r.round);
   for p in select value,ordinality::integer-1 as player_index from jsonb_array_elements(r.round->'players') with ordinality loop
    gifts:=private.game_gift_quantities(r.bet_type,people,losses,p.player_index);
    update private.game_results set bet_type=r.bet_type,participant_count=people,loser_count=cardinality(losses),gifts_received=gifts[1],gifts_sent=gifts[2]
     where game=game_kind and room_id=r.id and round_number=r.round_number and user_id=(p.value->>'id')::uuid and finished_at=r.finish_at and bet_type is null and is_loss=(p.player_index=any(losses));
   end loop;
  end loop;
 end loop;
end;$$;

create or replace function public.get_my_game_records() returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r record;result jsonb:='{}';game_kind text;totals jsonb;details jsonb;unclassified jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 for r in select id from private.ladder_rooms g where records_enabled and phase='countdown' and finish_at<=now() and round->'players' @> jsonb_build_array(jsonb_build_object('id',actor))
  and not exists(select 1 from private.game_results s where s.game='ladder' and s.room_id=g.id and s.round_number=g.round_number and s.user_id=actor) order by id
 loop perform private.record_completed_game('ladder',r.id);end loop;
 for r in select id from private.marble_rooms g where records_enabled and phase='countdown' and finish_at<=now() and round->'players' @> jsonb_build_array(jsonb_build_object('id',actor))
  and not exists(select 1 from private.game_results s where s.game='marble' and s.room_id=g.id and s.round_number=g.round_number and s.user_id=actor) order by id
 loop perform private.record_completed_game('marble',r.id);end loop;
 foreach game_kind in array array['ladder','marble'] loop
  select jsonb_build_object('wins',count(*) filter(where not is_loss),'losses',count(*) filter(where is_loss)),
   jsonb_build_object('wins',count(*) filter(where bet_type is null and not is_loss),'losses',count(*) filter(where bet_type is null and is_loss))
   into totals,unclassified from private.game_results where user_id=actor and game=game_kind;
  select jsonb_object_agg(bet,counts) into details from (
   select bet,jsonb_build_object('wins',count(s.user_id) filter(where not s.is_loss),'losses',count(s.user_id) filter(where s.is_loss),'received',coalesce(sum(s.gifts_received),0),'sent',coalesce(sum(s.gifts_sent),0)) counts
   from unnest(array['none','starbucks','mgc','compose']) bet
   left join private.game_results s on s.bet_type=bet and s.user_id=actor and s.game=game_kind group by bet
  ) groups;
  result:=result||jsonb_build_object(game_kind,totals||jsonb_build_object('bets',details,'unclassified',unclassified));
 end loop;
 return result;
end;$$;

revoke all on function private.game_gift_quantities(text,integer,integer[],integer) from public,anon,authenticated;
-- Existing own-account-only RPC grants and private ledger RLS remain unchanged.
commit;


-- Apply after 040. Any approved unrestricted member can read member game summaries.
begin;

create or replace function private.member_game_records(p_user uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=p_user;r record;result jsonb:='{}';game_kind text;totals jsonb;details jsonb;unclassified jsonb;
begin
 for r in select id from private.ladder_rooms g where records_enabled and phase='countdown' and finish_at<=now() and round->'players' @> jsonb_build_array(jsonb_build_object('id',actor))
  and not exists(select 1 from private.game_results s where s.game='ladder' and s.room_id=g.id and s.round_number=g.round_number and s.user_id=actor) order by id
 loop perform private.record_completed_game('ladder',r.id);end loop;
 for r in select id from private.marble_rooms g where records_enabled and phase='countdown' and finish_at<=now() and round->'players' @> jsonb_build_array(jsonb_build_object('id',actor))
  and not exists(select 1 from private.game_results s where s.game='marble' and s.room_id=g.id and s.round_number=g.round_number and s.user_id=actor) order by id
 loop perform private.record_completed_game('marble',r.id);end loop;
 foreach game_kind in array array['ladder','marble'] loop
  select jsonb_build_object('wins',count(*) filter(where not is_loss),'losses',count(*) filter(where is_loss)),
   jsonb_build_object('wins',count(*) filter(where bet_type is null and not is_loss),'losses',count(*) filter(where bet_type is null and is_loss))
   into totals,unclassified from private.game_results where user_id=actor and game=game_kind;
  select jsonb_object_agg(bet,counts) into details from (
   select bet,jsonb_build_object('wins',count(s.user_id) filter(where not s.is_loss),'losses',count(s.user_id) filter(where s.is_loss),'received',coalesce(sum(s.gifts_received),0),'sent',coalesce(sum(s.gifts_sent),0)) counts
   from unnest(array['none','starbucks','mgc','compose']) bet
   left join private.game_results s on s.bet_type=bet and s.user_id=actor and s.game=game_kind group by bet
  ) groups;
  result:=result||jsonb_build_object(game_kind,totals||jsonb_build_object('bets',details,'unclassified',unclassified));
 end loop;
 return result;
end;$$;

revoke all on function private.member_game_records(uuid) from public,anon,authenticated;

create or replace function public.get_my_game_records() returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 return private.member_game_records(actor);
end;$$;

create function public.get_member_game_records(p_user uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
 if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
 if p_user is null or not exists(select 1 from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=p_user and a.status in ('approved','suspended')) then raise exception 'Member not found';end if;
 return private.member_game_records(p_user);
end;$$;

revoke all on function public.get_member_game_records(uuid) from public,anon,authenticated;
grant execute on function public.get_member_game_records(uuid) to authenticated;
commit;
-- Apply after 041. Server-verified baseball merge runs and one best per member.
begin;

create table private.baseball_runs(
 id uuid primary key default gen_random_uuid(),
 user_id uuid not null references public.profiles(id) on delete cascade,
 seed bigint not null check(seed between 0 and 4294967295),
 started_at timestamptz not null default now(),
 finished_at timestamptz,
 score integer check(score between 0 and 2000000),
 max_level integer check(max_level between 0 and 10),
 frames integer check(frames between 0 and 216000),
 drops integer check(drops between 0 and 6000),
 merges integer check(merges between 0 and 12000)
);
create index baseball_runs_member_time on private.baseball_runs(user_id,started_at desc);
alter table private.baseball_runs enable row level security;
revoke all on private.baseball_runs from public,anon,authenticated;

create table private.baseball_bests(
 user_id uuid primary key references public.profiles(id) on delete cascade,
 run_id uuid not null references private.baseball_runs(id) on delete cascade,
 score integer not null check(score between 1 and 2000000),
 max_level integer not null check(max_level between 0 and 10),
 achieved_at timestamptz not null default now()
);
alter table private.baseball_bests enable row level security;
revoke all on private.baseball_bests from public,anon,authenticated;

create function public.begin_baseball_run(p_user uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r private.baseball_runs;
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 perform pg_advisory_xact_lock(hashtextextended('baseball:'||p_user::text,0));
 if (select count(*) from private.baseball_runs where user_id=p_user and started_at>now()-interval '1 minute')>=8 then raise exception 'Too many game starts';end if;
 insert into private.baseball_runs(user_id,seed) values(p_user,floor(random()*4294967296)::bigint) returning * into r;
 return jsonb_build_object('id',r.id,'seed',r.seed,'startedAt',r.started_at);
end;$$;

create function public.baseball_run_for_validation(p_user uuid,p_run uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r private.baseball_runs;
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 select * into r from private.baseball_runs where id=p_run and user_id=p_user;
 if not found then raise exception 'Game not found';end if;
 if r.started_at<now()-interval '24 hours' then raise exception 'Game expired';end if;
 return to_jsonb(r);
end;$$;

create function public.complete_baseball_run(p_user uuid,p_run uuid,p_score integer,p_level integer,p_frames integer,p_drops integer,p_merges integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r private.baseball_runs;
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 select * into r from private.baseball_runs where id=p_run and user_id=p_user for update;
 if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('score',r.score,'maxLevel',r.max_level,'drops',r.drops,'merges',r.merges);end if;
 if p_score is null or p_score not between 0 and 2000000 or p_level is null or p_level not between 0 and 10 or p_frames is null or p_frames not between 0 and 216000 or p_drops is null or p_drops not between 0 and 6000 or p_merges is null or p_merges not between 0 and 12000 then raise exception 'Invalid game result';end if;
 if r.started_at<now()-interval '24 hours' or (p_frames/60.0)>extract(epoch from now()-r.started_at)+2 then raise exception 'Invalid game duration';end if;
 update private.baseball_runs set finished_at=now(),score=p_score,max_level=p_level,frames=p_frames,drops=p_drops,merges=p_merges where id=r.id;
 if p_score>0 then
  insert into private.baseball_bests(user_id,run_id,score,max_level) values(p_user,p_run,p_score,p_level)
  on conflict(user_id) do update set run_id=excluded.run_id,score=excluded.score,max_level=excluded.max_level,achieved_at=now()
  where excluded.score>baseball_bests.score;
 end if;
 return jsonb_build_object('score',p_score,'maxLevel',p_level,'drops',p_drops,'merges',p_merges);
end;$$;

create function public.get_baseball_leaderboard() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());entries jsonb;best integer;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select jsonb_agg(jsonb_build_object('userId',t.user_id,'name',t.nickname,'score',t.score,'maxLevel',t.max_level,'at',floor(extract(epoch from t.achieved_at)*1000)) order by t.score desc,t.achieved_at,t.user_id) into entries
 from(select b.*,p.nickname from private.baseball_bests b join public.profiles p on p.id=b.user_id where private.member_approved(b.user_id) order by b.score desc,b.achieved_at,b.user_id limit 10)t;
 select score into best from private.baseball_bests where user_id=actor;
 return jsonb_build_object('entries',coalesce(entries,'[]'::jsonb),'personalBest',coalesce(best,0));
end;$$;

revoke all on function public.begin_baseball_run(uuid),public.baseball_run_for_validation(uuid,uuid),public.complete_baseball_run(uuid,uuid,integer,integer,integer,integer,integer) from public,anon,authenticated;
grant execute on function public.begin_baseball_run(uuid),public.baseball_run_for_validation(uuid,uuid),public.complete_baseball_run(uuid,uuid,integer,integer,integer,integer,integer) to service_role;
revoke all on function public.get_baseball_leaderboard() from public,anon,authenticated;
grant execute on function public.get_baseball_leaderboard() to authenticated;
commit;


-- Keep existing and older-client runs on v1; only a v2 start opts in to v2.
begin;
alter table private.baseball_runs add column physics_version smallint not null default 1 check(physics_version in (1,2));
create function public.begin_baseball_run_v2(p_user uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r private.baseball_runs;
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 perform pg_advisory_xact_lock(hashtextextended('baseball:'||p_user::text,0));
 if (select count(*) from private.baseball_runs where user_id=p_user and started_at>now()-interval '1 minute')>=8 then raise exception 'Too many game starts';end if;
 insert into private.baseball_runs(user_id,seed,physics_version) values(p_user,floor(random()*4294967296)::bigint,2) returning * into r;
 return jsonb_build_object('id',r.id,'seed',r.seed,'startedAt',r.started_at,'physicsVersion',r.physics_version);
end;$$;
revoke all on function public.begin_baseball_run_v2(uuid) from public,anon,authenticated;
grant execute on function public.begin_baseball_run_v2(uuid) to service_role;
commit;

begin;
alter table private.baseball_runs drop constraint baseball_runs_physics_version_check;
alter table private.baseball_runs add constraint baseball_runs_physics_version_check check(physics_version in (1,2,3));
alter table private.baseball_runs
 add column verification_target integer check(verification_target between 0 and 216000),
 add column verification_inputs jsonb,
 add column verification_state jsonb,
 add column verification_cursor integer not null default 0 check(verification_cursor between 0 and 216000),
 add column verification_revision integer not null default 0 check(verification_revision>=0);

create function public.begin_baseball_run_v3(p_user uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r private.baseball_runs;
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 perform pg_advisory_xact_lock(hashtextextended('baseball:'||p_user::text,0));
 if (select count(*) from private.baseball_runs where user_id=p_user and started_at>now()-interval '1 minute')>=8 then raise exception 'Too many game starts';end if;
 insert into private.baseball_runs(user_id,seed,physics_version) values(p_user,floor(random()*4294967296)::bigint,3) returning * into r;
 return jsonb_build_object('id',r.id,'seed',r.seed,'startedAt',r.started_at,'physicsVersion',r.physics_version);
end;$$;

create function public.save_baseball_verification(p_user uuid,p_run uuid,p_revision integer,p_inputs jsonb,p_frames integer,p_cursor integer,p_state jsonb) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r private.baseball_runs;
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 select * into r from private.baseball_runs where id=p_run and user_id=p_user for update;
 if not found or r.started_at<now()-interval '24 hours' then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('finished',true);end if;
 if p_revision is null then raise exception 'Invalid verification revision';end if;
 if r.verification_revision<>p_revision then return jsonb_build_object('accepted',false,'cursor',r.verification_cursor,'total',r.verification_target);end if;
 if p_frames is null or p_frames not between 0 and 216000 or p_cursor is null or p_cursor<=r.verification_cursor or p_cursor>p_frames then raise exception 'Invalid verification cursor';end if;
 if r.verification_target is not null and r.verification_target<>p_frames then raise exception 'Verification target changed';end if;
 if r.verification_inputs is null and (p_inputs is null or jsonb_typeof(p_inputs)<>'array' or jsonb_array_length(p_inputs)>6000) then raise exception 'Invalid verification inputs';end if;
 if p_state is null or jsonb_typeof(p_state)<>'object' or (p_state#>>'{fields,frame}')::integer is distinct from p_cursor or (p_state#>>'{fields,physicsVersion}')::integer is distinct from r.physics_version then raise exception 'Invalid verification state';end if;
 update private.baseball_runs set verification_target=coalesce(verification_target,p_frames),verification_inputs=coalesce(verification_inputs,p_inputs),verification_state=p_state,verification_cursor=p_cursor,verification_revision=verification_revision+1 where id=r.id;
 return jsonb_build_object('accepted',true,'cursor',p_cursor,'total',p_frames);
end;$$;

create function public.complete_baseball_verified_run(p_user uuid,p_run uuid,p_revision integer,p_score integer,p_level integer,p_frames integer,p_drops integer,p_merges integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r private.baseball_runs;result jsonb;
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 select * into r from private.baseball_runs where id=p_run and user_id=p_user for update;
 if not found then raise exception 'Game not found';end if;
 if p_revision is null then raise exception 'Invalid verification revision';end if;
 if r.finished_at is null and r.verification_revision<>p_revision then return jsonb_build_object('pending',true,'verifiedFrames',r.verification_cursor,'totalFrames',r.verification_target);end if;
 if r.finished_at is null and r.verification_target is not null and r.verification_target<>p_frames then raise exception 'Verification target changed';end if;
 result:=public.complete_baseball_run(p_user,p_run,p_score,p_level,p_frames,p_drops,p_merges);
 return jsonb_build_object('result',result);
end;$$;

create function public.pending_baseball_verifications(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 return(select coalesce(jsonb_agg(jsonb_build_object('runId',id,'verifiedFrames',verification_cursor,'totalFrames',verification_target)),'[]'::jsonb) from(select id,verification_cursor,verification_target from private.baseball_runs where user_id=p_user and finished_at is null and verification_target is not null and started_at>now()-interval '24 hours' order by started_at desc limit 5)t);
end;$$;

create function private.clear_baseball_verification() returns trigger language plpgsql set search_path='' as $$
begin
 if new.finished_at is not null then new.verification_inputs:=null;new.verification_state:=null;new.verification_target:=null;new.verification_cursor:=0;end if;
 return new;
end;$$;
create trigger clear_finished_baseball_verification before update of finished_at on private.baseball_runs for each row execute function private.clear_baseball_verification();
revoke all on function private.clear_baseball_verification() from public,anon,authenticated;

revoke all on function public.begin_baseball_run_v3(uuid),public.save_baseball_verification(uuid,uuid,integer,jsonb,integer,integer,jsonb),public.complete_baseball_verified_run(uuid,uuid,integer,integer,integer,integer,integer,integer),public.pending_baseball_verifications(uuid) from public,anon,authenticated;
grant execute on function public.begin_baseball_run_v3(uuid),public.save_baseball_verification(uuid,uuid,integer,jsonb,integer,integer,jsonb),public.complete_baseball_verified_run(uuid,uuid,integer,integer,integer,integer,integer,integer),public.pending_baseball_verifications(uuid) to service_role;
commit;

begin;
alter table private.baseball_runs drop constraint baseball_runs_physics_version_check;
alter table private.baseball_runs add constraint baseball_runs_physics_version_check check(physics_version in (1,2,3,4));
create function public.begin_baseball_run_v4(p_user uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r private.baseball_runs;
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 perform pg_advisory_xact_lock(hashtextextended('baseball:'||p_user::text,0));
 if (select count(*) from private.baseball_runs where user_id=p_user and started_at>now()-interval '1 minute')>=8 then raise exception 'Too many game starts';end if;
 insert into private.baseball_runs(user_id,seed,physics_version) values(p_user,floor(random()*4294967296)::bigint,4) returning * into r;
 return jsonb_build_object('id',r.id,'seed',r.seed,'startedAt',r.started_at,'physicsVersion',r.physics_version);
end;$$;
revoke all on function public.begin_baseball_run_v4(uuid) from public,anon,authenticated;
grant execute on function public.begin_baseball_run_v4(uuid) to service_role;
commit;

-- Retire obsolete replay caches without touching completed scores or leaderboards.
begin;
update private.baseball_runs
set verification_target=null,verification_inputs=null,verification_state=null,verification_cursor=0,verification_revision=verification_revision+1
where finished_at is null and (verification_target is not null or verification_inputs is not null or verification_state is not null or verification_cursor<>0);
revoke execute on function public.save_baseball_verification(uuid,uuid,integer,jsonb,integer,integer,jsonb),public.complete_baseball_verified_run(uuid,uuid,integer,integer,integer,integer,integer,integer),public.pending_baseball_verifications(uuid) from service_role;
commit;

-- Monthly TOP 30 in Asia/Seoul. Keep only the current month.
begin;
create function private.baseball_rank_month(p_at timestamptz) returns date
language sql immutable strict set search_path='' as $$
 select date_trunc('month',p_at at time zone 'Asia/Seoul')::date;
$$;
revoke all on function private.baseball_rank_month(timestamptz) from public,anon,authenticated;

alter table private.baseball_bests add column rank_month date;
update private.baseball_bests set rank_month=private.baseball_rank_month(achieved_at);
alter table private.baseball_bests alter column rank_month set not null;
alter table private.baseball_bests add constraint baseball_bests_month_start check(extract(day from rank_month)=1);
create index baseball_bests_month_score on private.baseball_bests(rank_month,score desc,achieved_at,user_id);

create or replace function public.complete_baseball_run(p_user uuid,p_run uuid,p_score integer,p_level integer,p_frames integer,p_drops integer,p_merges integer) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r private.baseball_runs;month_key date:=private.baseball_rank_month(now());
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 select * into r from private.baseball_runs where id=p_run and user_id=p_user for update;
 if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('score',r.score,'maxLevel',r.max_level,'drops',r.drops,'merges',r.merges);end if;
 if p_score is null or p_score not between 0 and 2000000 or p_level is null or p_level not between 0 and 10 or p_frames is null or p_frames not between 0 and 216000 or p_drops is null or p_drops not between 0 and 6000 or p_merges is null or p_merges not between 0 and 12000 then raise exception 'Invalid game result';end if;
 if r.started_at<now()-interval '24 hours' or (p_frames/60.0)>extract(epoch from now()-r.started_at)+2 then raise exception 'Invalid game duration';end if;
 update private.baseball_runs set finished_at=now(),score=p_score,max_level=p_level,frames=p_frames,drops=p_drops,merges=p_merges where id=r.id;
 if p_score>0 then
  insert into private.baseball_bests(user_id,rank_month,run_id,score,max_level) values(p_user,month_key,p_run,p_score,p_level)
  on conflict(user_id) do update set rank_month=excluded.rank_month,run_id=excluded.run_id,score=excluded.score,max_level=excluded.max_level,achieved_at=now()
  where excluded.rank_month<>baseball_bests.rank_month or excluded.score>baseball_bests.score;
 end if;
 return jsonb_build_object('score',p_score,'maxLevel',p_level,'drops',p_drops,'merges',p_merges);
end;$$;

create or replace function public.get_baseball_leaderboard() returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());entries jsonb;best integer;month_key date:=private.baseball_rank_month(now());
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select jsonb_agg(jsonb_build_object('userId',t.user_id,'name',t.nickname,'score',t.score,'maxLevel',t.max_level,'at',floor(extract(epoch from t.achieved_at)*1000)) order by t.score desc,t.achieved_at,t.user_id) into entries
 from(select b.*,p.nickname from private.baseball_bests b join public.profiles p on p.id=b.user_id where b.rank_month=month_key and private.member_approved(b.user_id) order by b.score desc,b.achieved_at,b.user_id limit 30)t;
 select score into best from private.baseball_bests where user_id=actor and rank_month=month_key;
 return jsonb_build_object('entries',coalesce(entries,'[]'::jsonb),'personalBest',coalesce(best,0),'month',month_key,'serverNow',floor(extract(epoch from now())*1000),'resetsAt',floor(extract(epoch from ((month_key+interval '1 month') at time zone 'Asia/Seoul'))*1000));
end;$$;

create function private.reset_baseball_monthly() returns jsonb
language plpgsql security definer set search_path='' as $$
declare month_key date:=private.baseball_rank_month(now());month_start timestamptz;removed_bests integer;removed_runs integer;
begin
 month_start:=month_key::timestamp at time zone 'Asia/Seoul';
 perform pg_advisory_xact_lock(hashtextextended('baseball-monthly-reset',0));
 delete from private.baseball_bests where rank_month<month_key;
 get diagnostics removed_bests=row_count;
 delete from private.baseball_runs r where ((r.finished_at is not null and r.finished_at<month_start) or (r.finished_at is null and r.started_at<now()-interval '24 hours')) and not exists(select 1 from private.baseball_bests b where b.run_id=r.id);
 get diagnostics removed_runs=row_count;
 return jsonb_build_object('month',month_key,'rankingsRemoved',removed_bests,'runsRemoved',removed_runs);
end;$$;
revoke all on function private.reset_baseball_monthly() from public,anon,authenticated,service_role;

create extension if not exists pg_cron;
do $$begin
 if coalesce(current_setting('cron.timezone',true),'GMT') not in ('GMT','UTC','Etc/UTC') then raise exception 'Expected UTC cron timezone';end if;
end$$;
-- 15:00 UTC is 00:00 Asia/Seoul. Daily maintenance expires idle runs;
-- old rankings and completed runs are removed at the first midnight of a month.
select cron.schedule('baseball-monthly-ranking-maintenance','0 15 * * *','select private.reset_baseball_monthly();');
select private.reset_baseball_monthly();
commit;

begin;
create table private.game2048_runs(
 id uuid primary key default gen_random_uuid(),user_id uuid not null references public.profiles(id) on delete cascade,
 seed bigint not null check(seed between 0 and 4294967295),started_at timestamptz not null default now(),saved_at timestamptz,finished_at timestamptz,
 score integer check(score between 0 and 2000000000),moves integer check(moves between 1 and 50000),max_tile integer check(max_tile between 2 and 131072 and (max_tile&(max_tile-1))=0),kind text check(kind in ('milestone','over'))
);
create index game2048_runs_user_time on private.game2048_runs(user_id,started_at desc);
alter table private.game2048_runs enable row level security;
revoke all on private.game2048_runs from public,anon,authenticated;
create table private.game2048_bests(
 user_id uuid primary key references public.profiles(id) on delete cascade,run_id uuid not null references private.game2048_runs(id) on delete cascade,
 score integer not null check(score between 1 and 2000000000),max_tile integer not null check(max_tile between 2 and 131072 and (max_tile&(max_tile-1))=0),rank_month date not null check(extract(day from rank_month)=1),achieved_at timestamptz not null default now()
);
create index game2048_bests_month_score on private.game2048_bests(rank_month,score desc,achieved_at,user_id);
alter table private.game2048_bests enable row level security;
revoke all on private.game2048_bests from public,anon,authenticated;
create function private.game2048_rank_month(p_at timestamptz) returns date language sql immutable strict set search_path='' as $$select date_trunc('month',p_at at time zone 'Asia/Seoul')::date$$;
revoke all on function private.game2048_rank_month(timestamptz) from public,anon,authenticated;
create function public.begin_game2048_run(p_user uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare r private.game2048_runs;
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 perform pg_advisory_xact_lock(hashtextextended('game2048:'||p_user::text,0));
 if(select count(*) from private.game2048_runs where user_id=p_user and started_at>now()-interval '1 minute')>=8 then raise exception 'Too many game starts';end if;
 insert into private.game2048_runs(user_id,seed) values(p_user,floor(random()*4294967296)::bigint) returning * into r;
 return jsonb_build_object('id',r.id,'seed',r.seed);
end;$$;
create function public.game2048_run_for_save(p_user uuid,p_run uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare r private.game2048_runs;
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 select * into r from private.game2048_runs where id=p_run and user_id=p_user;
 if not found or r.started_at<now()-interval '24 hours' then raise exception 'Game not found';end if;
 return to_jsonb(r);
end;$$;
create function public.complete_game2048_run(p_user uuid,p_run uuid,p_score integer,p_moves integer,p_tile integer,p_kind text) returns jsonb language plpgsql security definer set search_path='' as $$
declare r private.game2048_runs;month_key date:=private.game2048_rank_month(now());
begin
 if not private.member_approved(p_user) then raise exception 'Approved member required';end if;
 select * into r from private.game2048_runs where id=p_run and user_id=p_user for update;
 if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null or (r.moves is not null and p_moves<=r.moves) then return jsonb_build_object('score',r.score,'moves',r.moves,'maxTile',r.max_tile,'kind',r.kind);end if;
 if p_score is null or p_score not between 0 and 2000000000 or p_moves is null or p_moves not between 1 and 50000 or p_tile is null or p_tile not between 2 and 131072 or (p_tile&(p_tile-1))<>0 or p_kind is null or p_kind not in ('milestone','over') or (p_kind='milestone' and p_tile<2048) then raise exception 'Invalid result';end if;
 if r.started_at<now()-interval '24 hours' or p_moves>extract(epoch from now()-r.started_at)*20+8 then raise exception 'Invalid game duration';end if;
 if (r.score is not null and p_score<r.score) or (r.max_tile is not null and p_tile<r.max_tile) then raise exception 'Invalid progression';end if;
 update private.game2048_runs set score=p_score,moves=p_moves,max_tile=p_tile,kind=p_kind,saved_at=now(),finished_at=case when p_kind='over' then now() else null end where id=r.id;
 if p_score>0 then
  insert into private.game2048_bests(user_id,run_id,score,max_tile,rank_month) values(p_user,p_run,p_score,p_tile,month_key)
  on conflict(user_id) do update set run_id=excluded.run_id,score=excluded.score,max_tile=excluded.max_tile,rank_month=excluded.rank_month,achieved_at=now()
  where excluded.rank_month<>game2048_bests.rank_month or excluded.score>game2048_bests.score;
 end if;
 return jsonb_build_object('score',p_score,'moves',p_moves,'maxTile',p_tile,'kind',p_kind);
end;$$;
create function public.get_game2048_leaderboard() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());entries jsonb;best integer;month_key date:=private.game2048_rank_month(now());
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select jsonb_agg(jsonb_build_object('userId',t.user_id,'name',t.nickname,'score',t.score,'maxTile',t.max_tile,'at',floor(extract(epoch from t.achieved_at)*1000)) order by t.score desc,t.achieved_at,t.user_id) into entries
 from(select b.*,p.nickname from private.game2048_bests b join public.profiles p on p.id=b.user_id where b.rank_month=month_key and private.member_approved(b.user_id) order by b.score desc,b.achieved_at,b.user_id limit 30)t;
 select score into best from private.game2048_bests where user_id=actor and rank_month=month_key;
 return jsonb_build_object('entries',coalesce(entries,'[]'::jsonb),'personalBest',coalesce(best,0),'month',month_key,'serverNow',floor(extract(epoch from now())*1000),'resetsAt',floor(extract(epoch from ((month_key+interval '1 month') at time zone 'Asia/Seoul'))*1000));
end;$$;
revoke all on function public.begin_game2048_run(uuid),public.game2048_run_for_save(uuid,uuid),public.complete_game2048_run(uuid,uuid,integer,integer,integer,text) from public,anon,authenticated;
grant execute on function public.begin_game2048_run(uuid),public.game2048_run_for_save(uuid,uuid),public.complete_game2048_run(uuid,uuid,integer,integer,integer,text) to service_role;
revoke all on function public.get_game2048_leaderboard() from public,anon,authenticated;
grant execute on function public.get_game2048_leaderboard() to authenticated;
create function private.reset_game2048_monthly() returns jsonb language plpgsql security definer set search_path='' as $$
declare month_key date:=private.game2048_rank_month(now());removed_bests integer;removed_runs integer;
begin
 perform pg_advisory_xact_lock(hashtextextended('game2048-monthly-reset',0));
 delete from private.game2048_bests where rank_month<month_key;get diagnostics removed_bests=row_count;
 delete from private.game2048_runs r where ((r.finished_at is not null and r.finished_at<(month_key::timestamp at time zone 'Asia/Seoul')) or(r.finished_at is null and coalesce(r.saved_at,r.started_at)<now()-interval '24 hours')) and not exists(select 1 from private.game2048_bests b where b.run_id=r.id);get diagnostics removed_runs=row_count;
 return jsonb_build_object('month',month_key,'rankingsRemoved',removed_bests,'runsRemoved',removed_runs);
end;$$;
revoke all on function private.reset_game2048_monthly() from public,anon,authenticated,service_role;
do $$begin if coalesce(current_setting('cron.timezone',true),'GMT') not in ('GMT','UTC','Etc/UTC') then raise exception 'Expected UTC cron timezone';end if;end$$;
select cron.schedule('game2048-monthly-ranking-maintenance','0 15 * * *','select private.reset_game2048_monthly();');
commit;

-- Monthly draw-three Klondike leaderboard.
begin;
create table private.solitaire_runs(
 id uuid primary key default gen_random_uuid(),user_id uuid not null references public.profiles(id) on delete cascade,
 seed bigint not null check(seed between 0 and 4294967295),started_at timestamptz not null default now(),finished_at timestamptz,
 score integer check(score between 0 and 1245),elapsed_ms integer check(elapsed_ms between 1000 and 86400000),moves integer check(moves between 52 and 20000)
);
create index solitaire_runs_user_time on private.solitaire_runs(user_id,started_at desc);
alter table private.solitaire_runs enable row level security;
revoke all on private.solitaire_runs from public,anon,authenticated;
create table private.solitaire_bests(
 user_id uuid primary key references public.profiles(id) on delete cascade,run_id uuid not null references private.solitaire_runs(id) on delete cascade,
 score integer not null check(score between 0 and 1245),elapsed_ms integer not null check(elapsed_ms between 1000 and 86400000),
 rank_month date not null check(extract(day from rank_month)=1),achieved_at timestamptz not null default now()
);
create index solitaire_bests_month_score on private.solitaire_bests(rank_month,score desc,elapsed_ms,achieved_at,user_id);
alter table private.solitaire_bests enable row level security;
revoke all on private.solitaire_bests from public,anon,authenticated;
create function private.solitaire_rank_month(p_at timestamptz) returns date language sql immutable strict set search_path='' as $$select date_trunc('month',p_at at time zone 'Asia/Seoul')::date$$;
revoke all on function private.solitaire_rank_month(timestamptz) from public,anon,authenticated;
create function public.begin_solitaire_run() returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.solitaire_runs;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 perform pg_advisory_xact_lock(hashtextextended('solitaire:'||actor::text,0));
 if(select count(*) from private.solitaire_runs where user_id=actor and started_at>now()-interval '1 minute')>=8 then raise exception 'Too many game starts';end if;
 insert into private.solitaire_runs(user_id,seed) values(actor,floor(random()*4294967296)::bigint) returning * into r;
 return jsonb_build_object('id',r.id,'seed',r.seed);
end;$$;
create function public.complete_solitaire_run(p_run uuid,p_result jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.solitaire_runs;month_key date:=private.solitaire_rank_month(now());
 s jsonb:=p_result->'stats';k text;v numeric;f integer;w integer;fl integer;ret integer;re integer;u integer;sc integer;ms integer;mv integer;expected jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into r from private.solitaire_runs where id=p_run and user_id=actor for update;
 if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('score',r.score,'elapsedMs',r.elapsed_ms,'moves',r.moves);end if;
 if r.started_at<now()-interval '24 hours' or jsonb_typeof(p_result) is distinct from 'object' or jsonb_typeof(s) is distinct from 'object' then raise exception 'Invalid result';end if;
 foreach k in array array['foundation','waste','flips','returns','recycles','undos'] loop
  if jsonb_typeof(s->k) is distinct from 'number' then raise exception 'Invalid counters';end if;
  v:=(s->>k)::numeric;if v<0 or v>10000 or v<>trunc(v) then raise exception 'Invalid counters';end if;
 end loop;
 f:=(s->>'foundation')::integer;w:=(s->>'waste')::integer;fl:=(s->>'flips')::integer;ret:=(s->>'returns')::integer;re:=(s->>'recycles')::integer;u:=(s->>'undos')::integer;
 if fl<>21 or w>24 or f<>52+ret then raise exception 'Game not completed';end if;
 select jsonb_agg(t.pile order by t.suit) into expected from(select suit,jsonb_agg(suit*13+rank order by rank) as pile from generate_series(0,3)suit cross join generate_series(0,12)rank group by suit)t;
 if p_result->'foundations' is distinct from expected then raise exception 'Game not completed';end if;
 foreach k in array array['score','moves','elapsedMs'] loop
  if jsonb_typeof(p_result->k) is distinct from 'number' then raise exception 'Invalid result';end if;
  v:=(p_result->>k)::numeric;if v<0 or v>86400000 or v<>trunc(v) then raise exception 'Invalid result';end if;
 end loop;
 sc:=greatest(0,f*10+w*5+fl*5-ret*15-re*20-u*5+500);ms:=(p_result->>'elapsedMs')::integer;mv:=(p_result->>'moves')::integer;
 if (p_result->>'score')::integer<>sc or ms not between 1000 and 86400000 or mv not between 52+ret*2 and 20000 or mv<re+u or mv>ms/30.0+8 or ms>extract(epoch from now()-r.started_at)*1000+2000 then raise exception 'Invalid result';end if;
 update private.solitaire_runs set score=sc,elapsed_ms=ms,moves=mv,finished_at=now() where id=r.id;
 insert into private.solitaire_bests(user_id,run_id,score,elapsed_ms,rank_month) values(actor,p_run,sc,ms,month_key)
 on conflict(user_id) do update set run_id=excluded.run_id,score=excluded.score,elapsed_ms=excluded.elapsed_ms,rank_month=excluded.rank_month,achieved_at=now()
 where excluded.rank_month<>solitaire_bests.rank_month or excluded.score>solitaire_bests.score or(excluded.score=solitaire_bests.score and excluded.elapsed_ms<solitaire_bests.elapsed_ms);
 return jsonb_build_object('score',sc,'elapsedMs',ms,'moves',mv);
end;$$;
create function public.get_solitaire_leaderboard() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());entries jsonb;best jsonb;month_key date:=private.solitaire_rank_month(now());
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select jsonb_agg(jsonb_build_object('userId',t.user_id,'name',t.nickname,'score',t.score,'elapsedMs',t.elapsed_ms,'at',floor(extract(epoch from t.achieved_at)*1000)) order by t.score desc,t.elapsed_ms,t.achieved_at,t.user_id) into entries
 from(select b.*,p.nickname from private.solitaire_bests b join public.profiles p on p.id=b.user_id where b.rank_month=month_key and private.member_approved(b.user_id) order by b.score desc,b.elapsed_ms,b.achieved_at,b.user_id limit 30)t;
 select jsonb_build_object('score',score,'elapsedMs',elapsed_ms) into best from private.solitaire_bests where user_id=actor and rank_month=month_key;
 return jsonb_build_object('entries',coalesce(entries,'[]'::jsonb),'personalBest',best,'month',month_key,'serverNow',floor(extract(epoch from now())*1000),'resetsAt',floor(extract(epoch from ((month_key+interval '1 month') at time zone 'Asia/Seoul'))*1000));
end;$$;
revoke all on function public.begin_solitaire_run(),public.complete_solitaire_run(uuid,jsonb),public.get_solitaire_leaderboard() from public,anon,authenticated;
grant execute on function public.begin_solitaire_run(),public.complete_solitaire_run(uuid,jsonb),public.get_solitaire_leaderboard() to authenticated;
create function private.reset_solitaire_monthly() returns jsonb language plpgsql security definer set search_path='' as $$
declare month_key date:=private.solitaire_rank_month(now());removed_bests integer;removed_runs integer;
begin
 perform pg_advisory_xact_lock(hashtextextended('solitaire-monthly-reset',0));
 delete from private.solitaire_bests where rank_month<month_key;get diagnostics removed_bests=row_count;
 delete from private.solitaire_runs r where ((r.finished_at is not null and r.finished_at<(month_key::timestamp at time zone 'Asia/Seoul')) or(r.finished_at is null and r.started_at<now()-interval '24 hours')) and not exists(select 1 from private.solitaire_bests b where b.run_id=r.id);get diagnostics removed_runs=row_count;
 return jsonb_build_object('month',month_key,'rankingsRemoved',removed_bests,'runsRemoved',removed_runs);
end;$$;
revoke all on function private.reset_solitaire_monthly() from public,anon,authenticated,service_role;
do $$begin if coalesce(current_setting('cron.timezone',true),'GMT') not in ('GMT','UTC','Etc/UTC') then raise exception 'Expected UTC cron timezone';end if;end$$;
select cron.schedule('solitaire-monthly-ranking-maintenance','0 15 * * *','select private.reset_solitaire_monthly();');
commit;

-- Snake: monthly TOP 30, completed result snapshots.
begin;
create table private.snake_runs(
 id uuid primary key default gen_random_uuid(),user_id uuid not null references public.profiles(id) on delete cascade,
 seed bigint not null check(seed between 0 and 4294967295),started_at timestamptz not null default now(),finished_at timestamptz,
 score integer check(score between 0 and 3960),elapsed_ms integer check(elapsed_ms between 85 and 86400000),moves integer check(moves between 1 and 1100000)
);
create index snake_runs_user_time on private.snake_runs(user_id,started_at desc);
alter table private.snake_runs enable row level security;
revoke all on private.snake_runs from public,anon,authenticated;
create table private.snake_bests(
 user_id uuid primary key references public.profiles(id) on delete cascade,run_id uuid not null references private.snake_runs(id) on delete cascade,
 score integer not null check(score between 10 and 3960),elapsed_ms integer not null check(elapsed_ms between 85 and 86400000),
 rank_month date not null check(extract(day from rank_month)=1),achieved_at timestamptz not null default now()
);
create index snake_bests_month_score on private.snake_bests(rank_month,score desc,elapsed_ms,achieved_at,user_id);
alter table private.snake_bests enable row level security;
revoke all on private.snake_bests from public,anon,authenticated;
create function private.snake_rank_month(p_at timestamptz) returns date language sql immutable set search_path='' as $$select date_trunc('month',p_at at time zone 'Asia/Seoul')::date$$;
create function public.begin_snake_run() returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.snake_runs;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 perform pg_advisory_xact_lock(hashtextextended('snake:'||actor::text,0));
 if(select count(*) from private.snake_runs where user_id=actor and started_at>now()-interval '1 minute')>=20 then raise exception 'Too many game starts';end if;
 insert into private.snake_runs(user_id,seed) values(actor,floor(random()*4294967296)::bigint) returning * into r;
 return jsonb_build_object('id',r.id,'seed',r.seed);
end;$$;
create function public.complete_snake_run(p_run uuid,p_result jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.snake_runs;month_key date:=private.snake_rank_month(now());k text;v numeric;sc integer;ms integer;mv integer;food integer;len integer;reason text;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into r from private.snake_runs where id=p_run and user_id=actor for update;
 if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('score',r.score,'elapsedMs',r.elapsed_ms,'moves',r.moves);end if;
 if r.started_at<now()-interval '24 hours' or jsonb_typeof(p_result) is distinct from 'object' or p_result->'version' is distinct from '1'::jsonb then raise exception 'Invalid result';end if;
 foreach k in array array['score','eaten','length','moves','elapsedMs'] loop
  if jsonb_typeof(p_result->k) is distinct from 'number' then raise exception 'Invalid result';end if;
  v:=(p_result->>k)::numeric;if v<0 or v>100000000 or v<>trunc(v) then raise exception 'Invalid result';end if;
 end loop;
 sc:=(p_result->>'score')::integer;ms:=(p_result->>'elapsedMs')::integer;mv:=(p_result->>'moves')::integer;food:=(p_result->>'eaten')::integer;len:=(p_result->>'length')::integer;reason:=p_result->>'reason';
 if reason is null or reason not in ('wall','self','filled') or food not between 0 and 396 or sc<>food*10 or len<>4+food or mv not between 1 and 1100000 or food>mv or ms not between 85 and 86400000 or mv>ms/85.0+2 or ms>extract(epoch from now()-r.started_at)*1000+2000 or(reason='filled')<>(len=400) then raise exception 'Invalid result';end if;
 update private.snake_runs set score=sc,elapsed_ms=ms,moves=mv,finished_at=now() where id=r.id;
 if sc>0 then
  insert into private.snake_bests(user_id,run_id,score,elapsed_ms,rank_month) values(actor,p_run,sc,ms,month_key)
  on conflict(user_id) do update set run_id=excluded.run_id,score=excluded.score,elapsed_ms=excluded.elapsed_ms,rank_month=excluded.rank_month,achieved_at=now()
  where excluded.rank_month<>snake_bests.rank_month or excluded.score>snake_bests.score or(excluded.score=snake_bests.score and excluded.elapsed_ms<snake_bests.elapsed_ms);
 end if;
 return jsonb_build_object('score',sc,'elapsedMs',ms,'moves',mv);
end;$$;
create function public.get_snake_leaderboard() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());entries jsonb;best jsonb;month_key date:=private.snake_rank_month(now());
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select jsonb_agg(jsonb_build_object('userId',t.user_id,'name',t.nickname,'score',t.score,'elapsedMs',t.elapsed_ms,'at',floor(extract(epoch from t.achieved_at)*1000)) order by t.score desc,t.elapsed_ms,t.achieved_at,t.user_id) into entries
 from(select b.*,p.nickname from private.snake_bests b join public.profiles p on p.id=b.user_id where b.rank_month=month_key and private.member_approved(b.user_id) order by b.score desc,b.elapsed_ms,b.achieved_at,b.user_id limit 30)t;
 select jsonb_build_object('score',score,'elapsedMs',elapsed_ms) into best from private.snake_bests where user_id=actor and rank_month=month_key;
 return jsonb_build_object('entries',coalesce(entries,'[]'::jsonb),'personalBest',best,'month',month_key,'serverNow',floor(extract(epoch from now())*1000),'resetsAt',floor(extract(epoch from ((month_key+interval '1 month') at time zone 'Asia/Seoul'))*1000));
end;$$;
revoke all on function public.begin_snake_run(),public.complete_snake_run(uuid,jsonb),public.get_snake_leaderboard() from public,anon,authenticated;
grant execute on function public.begin_snake_run(),public.complete_snake_run(uuid,jsonb),public.get_snake_leaderboard() to authenticated;
create function private.reset_snake_monthly() returns jsonb language plpgsql security definer set search_path='' as $$
declare month_key date:=private.snake_rank_month(now());removed_bests integer;removed_runs integer;
begin
 perform pg_advisory_xact_lock(hashtextextended('snake-monthly-reset',0));
 delete from private.snake_bests where rank_month<month_key;get diagnostics removed_bests=row_count;
 delete from private.snake_runs r where ((r.finished_at is not null and r.finished_at<(month_key::timestamp at time zone 'Asia/Seoul')) or(r.finished_at is null and r.started_at<now()-interval '24 hours')) and not exists(select 1 from private.snake_bests b where b.run_id=r.id);get diagnostics removed_runs=row_count;
 return jsonb_build_object('month',month_key,'rankingsRemoved',removed_bests,'runsRemoved',removed_runs);
end;$$;
revoke all on function private.reset_snake_monthly() from public,anon,authenticated,service_role;
do $$begin if coalesce(current_setting('cron.timezone',true),'GMT') not in ('GMT','UTC','Etc/UTC') then raise exception 'Expected UTC cron timezone';end if;end$$;
select cron.schedule('snake-monthly-ranking-maintenance','0 15 * * *','select private.reset_snake_monthly();');
commit;

-- Solitaire actionable hints: five points, without retroactive ranking changes.
begin;
-- Preserve existing runs, rankings, grants and legacy snapshots with no hints field.
create or replace function public.complete_solitaire_run(p_run uuid,p_result jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.solitaire_runs;month_key date:=private.solitaire_rank_month(now());
 s jsonb:=p_result->'stats';k text;v numeric;f integer;w integer;fl integer;ret integer;re integer;u integer;h integer:=0;sc integer;ms integer;mv integer;expected jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into r from private.solitaire_runs where id=p_run and user_id=actor for update;
 if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('score',r.score,'elapsedMs',r.elapsed_ms,'moves',r.moves);end if;
 if r.started_at<now()-interval '24 hours' or jsonb_typeof(p_result) is distinct from 'object' or jsonb_typeof(s) is distinct from 'object' then raise exception 'Invalid result';end if;
 foreach k in array array['foundation','waste','flips','returns','recycles','undos'] loop
  if jsonb_typeof(s->k) is distinct from 'number' then raise exception 'Invalid counters';end if;
  v:=(s->>k)::numeric;if v<0 or v>10000 or v<>trunc(v) then raise exception 'Invalid counters';end if;
 end loop;
 if s ? 'hints' then
  if jsonb_typeof(s->'hints') is distinct from 'number' then raise exception 'Invalid hint count';end if;
  v:=(s->>'hints')::numeric;if v<0 or v>10000 or v<>trunc(v) then raise exception 'Invalid hint count';end if;h:=v::integer;
 end if;
 f:=(s->>'foundation')::integer;w:=(s->>'waste')::integer;fl:=(s->>'flips')::integer;ret:=(s->>'returns')::integer;re:=(s->>'recycles')::integer;u:=(s->>'undos')::integer;
 if fl<>21 or w>24 or f<>52+ret then raise exception 'Game not completed';end if;
 select jsonb_agg(t.pile order by t.suit) into expected from(select suit,jsonb_agg(suit*13+rank order by rank) as pile from generate_series(0,3)suit cross join generate_series(0,12)rank group by suit)t;
 if p_result->'foundations' is distinct from expected then raise exception 'Game not completed';end if;
 foreach k in array array['score','moves','elapsedMs'] loop
  if jsonb_typeof(p_result->k) is distinct from 'number' then raise exception 'Invalid result';end if;
  v:=(p_result->>k)::numeric;if v<0 or v>86400000 or v<>trunc(v) then raise exception 'Invalid result';end if;
 end loop;
 sc:=greatest(0,f*10+w*5+fl*5-ret*15-re*20-u*5-h*5+500);ms:=(p_result->>'elapsedMs')::integer;mv:=(p_result->>'moves')::integer;
 if (p_result->>'score')::integer<>sc or ms not between 1000 and 86400000 or mv not between 52+ret*2 and 20000 or mv<re+u or mv>ms/30.0+8 or ms>extract(epoch from now()-r.started_at)*1000+2000 then raise exception 'Invalid result';end if;
 update private.solitaire_runs set score=sc,elapsed_ms=ms,moves=mv,finished_at=now() where id=r.id;
 insert into private.solitaire_bests(user_id,run_id,score,elapsed_ms,rank_month) values(actor,p_run,sc,ms,month_key)
 on conflict(user_id) do update set run_id=excluded.run_id,score=excluded.score,elapsed_ms=excluded.elapsed_ms,rank_month=excluded.rank_month,achieved_at=now()
 where excluded.rank_month<>solitaire_bests.rank_month or excluded.score>solitaire_bests.score or(excluded.score=solitaire_bests.score and excluded.elapsed_ms<solitaire_bests.elapsed_ms);
 return jsonb_build_object('score',sc,'elapsedMs',ms,'moves',mv);
end;$$;
commit;

-- Permanent monthly podiums and all-time records for four solo games.
begin;
create table private.game_hall_months(
 month date primary key check(extract(day from month)=1 and month>=date '2026-10-01'),
 finalized_at timestamptz not null default now()
);
create table private.game_hall_podium(
 month date not null references private.game_hall_months(month),game text not null check(game in('baseball','2048','solitaire','snake')),
 place integer not null check(place between 1 and 3),user_id uuid not null,name text not null,score integer not null check(score>=0),
 elapsed_ms integer,achieved_at timestamptz not null,details jsonb not null default '{}',primary key(month,game,place),unique(month,game,user_id)
);
create table private.game_hall_records(
 game text primary key check(game in('baseball','2048','solitaire','snake')),user_id uuid not null,name text not null,
 score integer not null check(score>=0),elapsed_ms integer,achieved_at timestamptz not null,month date not null,details jsonb not null default '{}'
);
alter table private.game_hall_months enable row level security;
alter table private.game_hall_podium enable row level security;
alter table private.game_hall_records enable row level security;
revoke all on private.game_hall_months,private.game_hall_podium,private.game_hall_records from public,anon,authenticated,service_role;

create function private.game_hall_rows(p_month date) returns table(game text,user_id uuid,name text,score integer,elapsed_ms integer,achieved_at timestamptz,month date,details jsonb)
language sql stable security definer set search_path='' as $$
 select 'baseball'::text,b.user_id,p.nickname,b.score,null::integer,b.achieved_at,b.rank_month,jsonb_build_object('maxLevel',b.max_level)
 from private.baseball_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id)
 union all select '2048',b.user_id,p.nickname,b.score,null::integer,b.achieved_at,b.rank_month,jsonb_build_object('maxTile',b.max_tile)
 from private.game2048_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id)
 union all select 'solitaire',b.user_id,p.nickname,b.score,b.elapsed_ms,b.achieved_at,b.rank_month,'{}'::jsonb
 from private.solitaire_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id)
 union all select 'snake',b.user_id,p.nickname,b.score,b.elapsed_ms,b.achieved_at,b.rank_month,'{}'::jsonb
 from private.snake_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id);
$$;
revoke all on function private.game_hall_rows(date) from public,anon,authenticated,service_role;

create function private.remember_game_hall_record(p_game text,p_user uuid,p_name text,p_score integer,p_elapsed integer,p_at timestamptz,p_month date,p_details jsonb) returns void
language sql security definer set search_path='' as $$
 insert into private.game_hall_records as h(game,user_id,name,score,elapsed_ms,achieved_at,month,details)
 values(p_game,p_user,p_name,p_score,p_elapsed,p_at,p_month,p_details)
 on conflict(game) do update set user_id=excluded.user_id,name=excluded.name,score=excluded.score,elapsed_ms=excluded.elapsed_ms,achieved_at=excluded.achieved_at,month=excluded.month,details=excluded.details
 where excluded.score>h.score or(excluded.score=h.score and coalesce(excluded.elapsed_ms,2147483647)<coalesce(h.elapsed_ms,2147483647))
 or(excluded.score=h.score and coalesce(excluded.elapsed_ms,2147483647)=coalesce(h.elapsed_ms,2147483647) and(excluded.achieved_at,excluded.user_id)<(h.achieved_at,h.user_id));
$$;
revoke all on function private.remember_game_hall_record(text,uuid,text,integer,integer,timestamptz,date,jsonb) from public,anon,authenticated,service_role;

create function private.close_game_hall_months() returns void language plpgsql security definer set search_path='' as $$
declare current_month date:=date_trunc('month',now() at time zone 'Asia/Seoul')::date;last_month date;target_month date;
begin
 if current_month<=date '2026-10-01' then return;end if;
 select coalesce(max(month),date '2026-09-01') into last_month from private.game_hall_months;
 if last_month>=current_month-interval '1 month' then return;end if;
 perform pg_advisory_xact_lock(hashtextextended('game-hall-month-close',0));
 select coalesce(max(month),date '2026-09-01') into last_month from private.game_hall_months;
 for target_month in select generate_series(last_month+interval '1 month',current_month-interval '1 month',interval '1 month')::date loop
  insert into private.game_hall_months(month) values(target_month) on conflict do nothing;
  if found then
   insert into private.game_hall_podium(month,game,place,user_id,name,score,elapsed_ms,achieved_at,details)
   select target_month,game,place,user_id,name,score,elapsed_ms,achieved_at,details from(
    select r.*,row_number() over(partition by game order by score desc,elapsed_ms asc nulls last,achieved_at,user_id)::integer place from private.game_hall_rows(target_month) r
   ) ranked where place<=3;
  end if;
 end loop;
end;$$;
revoke all on function private.close_game_hall_months() from public,anon,authenticated,service_role;

create function private.game_hall_before_change() returns trigger language plpgsql security definer set search_path='' as $$
begin
 -- Close the old month before a new-month UPSERT replaces it or maintenance deletes it.
 perform pg_advisory_xact_lock(hashtextextended('game-hall-month-close',0));
 perform private.close_game_hall_months();
 if tg_op='DELETE' then return old;end if;return new;
end;$$;
create function private.game_hall_after_best() returns trigger language plpgsql security definer set search_path='' as $$
declare data jsonb:=to_jsonb(new);member_name text;
begin
 select nickname into member_name from public.profiles where id=new.user_id;
 if member_name is not null and private.member_approved(new.user_id) then
  perform private.remember_game_hall_record(tg_argv[0],new.user_id,member_name,new.score,(data->>'elapsed_ms')::integer,new.achieved_at,new.rank_month,
   jsonb_strip_nulls(jsonb_build_object('maxLevel',data->'max_level','maxTile',data->'max_tile')));
 end if;return new;
end;$$;
revoke all on function private.game_hall_before_change(),private.game_hall_after_best() from public,anon,authenticated,service_role;
create trigger game_hall_before_change before insert or update or delete on private.baseball_bests for each row execute function private.game_hall_before_change();
create trigger game_hall_before_change before insert or update or delete on private.game2048_bests for each row execute function private.game_hall_before_change();
create trigger game_hall_before_change before insert or update or delete on private.solitaire_bests for each row execute function private.game_hall_before_change();
create trigger game_hall_before_change before insert or update or delete on private.snake_bests for each row execute function private.game_hall_before_change();
create trigger game_hall_after_best after insert or update on private.baseball_bests for each row execute function private.game_hall_after_best('baseball');
create trigger game_hall_after_best after insert or update on private.game2048_bests for each row execute function private.game_hall_after_best('2048');
create trigger game_hall_after_best after insert or update on private.solitaire_bests for each row execute function private.game_hall_after_best('solitaire');
create trigger game_hall_after_best after insert or update on private.snake_bests for each row execute function private.game_hall_after_best('snake');

do $$declare r record;begin
 for r in select distinct on(game) * from private.game_hall_rows(null) order by game,score desc,elapsed_ms asc nulls last,achieved_at,user_id loop
  perform private.remember_game_hall_record(r.game,r.user_id,r.name,r.score,r.elapsed_ms,r.achieved_at,r.month,r.details);
 end loop;
end$$;
select private.close_game_hall_months();
do $$begin if coalesce(current_setting('cron.timezone',true),'GMT') not in('GMT','UTC','Etc/UTC') then raise exception 'Expected UTC cron timezone';end if;end$$;
select cron.schedule('game-hall-month-close','0 15 * * *','select private.close_game_hall_months();');

create function public.get_game_hall_of_fame() returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());current_month date:=date_trunc('month',now() at time zone 'Asia/Seoul')::date;months jsonb;current_entries jsonb;records jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 perform private.close_game_hall_months();
 select coalesce(jsonb_agg(to_jsonb(t) order by t.game,t.place),'[]') into current_entries from(
  select game,user_id as "userId",name,score,elapsed_ms as "elapsedMs",achieved_at as "achievedAt",details,place from(
   select r.*,row_number() over(partition by game order by score desc,elapsed_ms asc nulls last,achieved_at,user_id)::integer place from private.game_hall_rows(current_month) r
  ) ranked where place<=3
 ) t;
 select coalesce(jsonb_agg(jsonb_build_object('month',m.month,'finalized',true,'entries',coalesce((select jsonb_agg(jsonb_build_object('game',p.game,'place',p.place,'userId',p.user_id,'name',p.name,'score',p.score,'elapsedMs',p.elapsed_ms,'achievedAt',p.achieved_at,'details',p.details) order by p.game,p.place) from private.game_hall_podium p where p.month=m.month),'[]'::jsonb)) order by m.month desc),'[]'::jsonb) into months from private.game_hall_months m;
 select coalesce(jsonb_agg(jsonb_build_object('game',r.game,'name',r.name,'userId',r.user_id,'score',r.score,'elapsedMs',r.elapsed_ms,'achievedAt',r.achieved_at,'month',r.month,'details',r.details) order by r.game),'[]'::jsonb) into records from private.game_hall_records r;
 return jsonb_build_object('months',jsonb_build_array(jsonb_build_object('month',current_month,'finalized',false,'entries',current_entries))||months,'records',records,'serverNow',floor(extract(epoch from now())*1000),'resetsAt',floor(extract(epoch from ((current_month+interval '1 month') at time zone 'Asia/Seoul'))*1000));
end;$$;
revoke all on function public.get_game_hall_of_fame() from public,anon,authenticated,service_role;
grant execute on function public.get_game_hall_of_fame() to authenticated;
commit;

-- Approved-member directory.
begin;
-- Only display fields are shared; login identifiers and moderation details stay private.
create or replace function public.get_member_directory()
returns jsonb language plpgsql stable security definer set search_path='' as $$
begin
 if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
 return (select jsonb_build_object('total',count(*),'members',coalesce(jsonb_agg(
  jsonb_build_object('id',p.id,'nickname',p.nickname,'region',p.region,'team',p.team,'staff_role',p.staff_role,
   'is_yb_member',private.is_yb_member(p.id),'created_at',p.created_at) order by p.nickname,p.id),'[]'::jsonb))
  from public.profiles p join private.member_accounts a on a.user_id=p.id where a.status in ('approved','suspended'));
end;$$;
revoke all on function public.get_member_directory() from public,anon,authenticated;
grant execute on function public.get_member_directory() to authenticated;
commit;

-- Account activity and retained Rummikub totals.
begin;
-- Keep the initial totals snapshot consistent with rounds finishing during deployment.
lock table private.rummikub_rooms,private.rummikub_monthly in share row exclusive mode;
create table if not exists private.rummikub_totals(
 user_id uuid primary key references public.profiles(id) on delete cascade,
 games bigint not null check(games>=0),wins bigint not null check(wins>=0 and wins<=games),lasts bigint not null check(lasts>=0 and lasts<=games)
);
alter table private.rummikub_totals enable row level security;
revoke all on private.rummikub_totals from public,anon,authenticated,service_role;
-- Seed only records still retained by the existing monthly leaderboard.
insert into private.rummikub_totals(user_id,games,wins,lasts)
 select user_id,games,wins,lasts from private.rummikub_monthly on conflict(user_id) do nothing;
create or replace function private.rummikub_record_finished(p_state jsonb) returns void
language plpgsql security definer set search_path='' as $$
declare month_key date:=private.rummikub_rank_month(now());ended_at timestamptz;n integer;i integer;uid uuid;points integer;won integer;lasted integer;loser integer;total integer;
begin
 ended_at:=to_timestamp(coalesce((p_state->>'finishedAt')::numeric,extract(epoch from now())*1000)/1000);
 if private.rummikub_rank_month(ended_at)<>month_key then return;end if;
 n:=jsonb_array_length(p_state#>'{game,players}');
 if n not between 2 and 4 or jsonb_array_length(p_state#>'{game,result,scores}')<>n or jsonb_array_length(p_state#>'{game,result,winners}')<1 then raise exception 'Invalid result';end if;
 if (select count(distinct p->>'id') from jsonb_array_elements(p_state#>'{game,players}') p)<>n then raise exception 'Invalid players';end if;
 select sum((v#>>'{}')::integer) into total from jsonb_array_elements(p_state#>'{game,result,scores}') v;
 if total<>0 then raise exception 'Invalid score total';end if;
 loser:=(p_state#>>'{outcome,loserIndex}')::integer;
 if loser is null or loser not between 0 and n-1 then raise exception 'Invalid last place';end if;
 for i in 0..n-1 loop
  uid:=((p_state#>'{game,players}')->i->>'id')::uuid;points:=((p_state#>'{game,result,scores}')->>i)::integer;
  if points not between -1000 and 1000 then raise exception 'Invalid score';end if;
  won:=case when (p_state#>'{game,result,winners}') @> jsonb_build_array(i) then 1 else 0 end;lasted:=case when loser=i then 1 else 0 end;
  insert into private.rummikub_monthly as monthly(user_id,rank_month,games,wins,lasts,score) values(uid,month_key,1,won,lasted,points)
  on conflict(user_id) do update set rank_month=excluded.rank_month,
   games=case when monthly.rank_month=excluded.rank_month then monthly.games+1 else 1 end,
   wins=case when monthly.rank_month=excluded.rank_month then monthly.wins+excluded.wins else excluded.wins end,
   lasts=case when monthly.rank_month=excluded.rank_month then monthly.lasts+excluded.lasts else excluded.lasts end,
   score=case when monthly.rank_month=excluded.rank_month then monthly.score+excluded.score else excluded.score end,updated_at=now();
  insert into private.rummikub_totals as totals(user_id,games,wins,lasts) values(uid,1,won,lasted)
  on conflict(user_id) do update set games=totals.games+1,wins=totals.wins+excluded.wins,lasts=totals.lasts+excluded.lasts;
 end loop;
end; $$;

create or replace function private.member_rummikub_records(p_user uuid) returns jsonb
language sql stable security definer set search_path='' as $$
 select coalesce((select jsonb_build_object('games',games,'wins',wins,'losses',games-wins,'lasts',lasts)
 from private.rummikub_totals where user_id=p_user),jsonb_build_object('games',0,'wins',0,'losses',0,'lasts',0))
$$;
revoke all on function private.member_rummikub_records(uuid) from public,anon,authenticated,service_role;
create or replace function public.get_my_game_records() returns jsonb
language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 return private.member_game_records(actor)||jsonb_build_object('rummikub',private.member_rummikub_records(actor),
 'activity',jsonb_build_object('posts',(select count(*) from public.posts where author_id=actor and deleted_at is null),
 'comments',(select count(*) from public.comments c join public.posts p on p.id=c.post_id where c.author_id=actor and c.deleted_at is null and p.deleted_at is null)));
end;$$;
create or replace function public.get_member_game_records(p_user uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
 if not private.member_approved((select auth.uid())) then raise exception 'Approved member required';end if;
 if p_user is null or not exists(select 1 from public.profiles p join private.member_accounts a on a.user_id=p.id where p.id=p_user and a.status in ('approved','suspended')) then raise exception 'Member not found';end if;
 return private.member_game_records(p_user)||jsonb_build_object('rummikub',private.member_rummikub_records(p_user));
end;$$;
commit;

-- Public member information for approved viewers.
begin;
create or replace function public.get_member_info(p_user uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare records jsonb;profile jsonb;
begin
 -- Reuse the existing approved-viewer and accepted-target checks.
 records:=public.get_member_game_records(p_user);
 select jsonb_build_object('nickname',p.nickname,'region',p.region,'team',p.team,'staff_role',p.staff_role,
  'is_yb_member',private.is_yb_member(p.id),'created_at',p.created_at) into profile from public.profiles p where p.id=p_user;
 return records||jsonb_build_object('profile',profile,'activity',jsonb_build_object(
  'posts',(select count(*) from public.posts where author_id=p_user and deleted_at is null),
  'comments',(select count(*) from public.comments c join public.posts p on p.id=c.post_id where c.author_id=p_user and c.deleted_at is null and p.deleted_at is null)));
end;$$;
revoke all on function public.get_member_info(uuid) from public,anon,authenticated;
grant execute on function public.get_member_info(uuid) to authenticated;
commit;

-- Rummikub bet-specific lifetime records.
begin;
lock table private.rummikub_rooms,private.rummikub_totals in share row exclusive mode;
alter table private.rummikub_rooms add column if not exists bet_scored_round integer not null default 0 check(bet_scored_round>=0);
create table if not exists private.rummikub_bet_totals(
 user_id uuid not null references public.profiles(id) on delete cascade,
 bet_type text not null check(bet_type in ('none','starbucks','mgc','compose')),
 wins bigint not null default 0 check(wins>=0),losses bigint not null default 0 check(losses>=0),
 received bigint not null default 0 check(received>=0),sent bigint not null default 0 check(sent>=0),
 primary key(user_id,bet_type),check(bet_type<>'none' or(received=0 and sent=0))
);
alter table private.rummikub_bet_totals enable row level security;
revoke all on private.rummikub_bet_totals from public,anon,authenticated,service_role;

create or replace function private.record_rummikub_bet(p_state jsonb) returns void
language plpgsql security definer set search_path='' as $$
declare room_id uuid:=(p_state->>'id')::uuid;round_no integer:=(p_state->>'round')::integer;
 bet text:=coalesce(p_state->>'bet','none');n integer:=jsonb_array_length(p_state#>'{game,players}');
 loser integer:=(p_state#>>'{outcome,loserIndex}')::integer;changed integer;i integer;uid uuid;gifts integer[];
begin
 if room_id is null or round_no is null or round_no<1 or bet not in ('none','starbucks','mgc','compose')
  or n is null or n not between 2 and 4 or loser is null or loser not between 0 and n-1 then raise exception 'Invalid bet result';end if;
 if(select count(distinct p->>'id') from jsonb_array_elements(p_state#>'{game,players}')p)<>n then raise exception 'Invalid bet players';end if;
 update private.rummikub_rooms set bet_scored_round=round_no where id=room_id and bet_scored_round<round_no;
 get diagnostics changed=row_count;if changed=0 then return;end if;
 for i in 0..n-1 loop
  uid:=((p_state#>'{game,players}')->i->>'id')::uuid;
  if not exists(select 1 from public.profiles where id=uid) then continue;end if;
  gifts:=private.game_gift_quantities(bet,n,array[loser],i);
  insert into private.rummikub_bet_totals as totals(user_id,bet_type,wins,losses,received,sent)
  values(uid,bet,case when i<>loser then 1 else 0 end,case when i=loser then 1 else 0 end,gifts[1],gifts[2])
  on conflict(user_id,bet_type) do update set wins=totals.wins+excluded.wins,losses=totals.losses+excluded.losses,
   received=totals.received+excluded.received,sent=totals.sent+excluded.sent;
 end loop;
end;$$;
revoke all on function private.record_rummikub_bet(jsonb) from public,anon,authenticated,service_role;

-- Only an exact, already-scored round with retained bet settings can be classified.
-- Older overwritten rounds remain unclassified; aggregate wins are never invented.
do $$declare r record;begin
 for r in select state from private.rummikub_rooms where scored_round>0
  and scored_round=(state->>'round')::integer and state#>'{game,result}' is not null
  and state->>'finishedAt' is not null
  and private.rummikub_rank_month(to_timestamp((state->>'finishedAt')::numeric/1000))=private.rummikub_rank_month(now())
 loop perform private.record_rummikub_bet(r.state);end loop;
end;$$;

create or replace function private.member_rummikub_records(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path='' as $$
declare g bigint:=0;firsts bigint:=0;lasts bigint:=0;known_wins bigint;known_losses bigint;details jsonb;
begin
 select coalesce(t.games,0),coalesce(t.wins,0),coalesce(t.lasts,0) into g,firsts,lasts from private.rummikub_totals t where user_id=p_user;
 g:=coalesce(g,0);firsts:=coalesce(firsts,0);lasts:=coalesce(lasts,0);
 select coalesce(sum(wins),0),coalesce(sum(losses),0) into known_wins,known_losses from private.rummikub_bet_totals where user_id=p_user;
 if known_wins>g-lasts or known_losses>lasts then raise exception 'Inconsistent Rummikub records';end if;
 select jsonb_object_agg(bet,counts) into details from(
  select bet,jsonb_build_object('wins',coalesce(t.wins,0),'losses',coalesce(t.losses,0),'received',coalesce(t.received,0),'sent',coalesce(t.sent,0)) counts
  from unnest(array['none','starbucks','mgc','compose']) bet
  left join private.rummikub_bet_totals t on t.user_id=p_user and t.bet_type=bet
 ) rows;
 return jsonb_build_object('games',g,'wins',g-lasts,'losses',lasts,'firsts',firsts,'lasts',lasts,'bets',details,
  'unclassified',jsonb_build_object('wins',g-lasts-known_wins,'losses',lasts-known_losses));
end;$$;
revoke all on function private.member_rummikub_records(uuid) from public,anon,authenticated,service_role;
-- The existing monthly score and first-place ranking rules are preserved below.
create or replace function private.rummikub_record_finished(p_state jsonb) returns void
language plpgsql security definer set search_path='' as $$
declare month_key date:=private.rummikub_rank_month(now());ended_at timestamptz;n integer;i integer;uid uuid;points integer;won integer;lasted integer;loser integer;total integer;
begin
 ended_at:=to_timestamp(coalesce((p_state->>'finishedAt')::numeric,extract(epoch from now())*1000)/1000);
 if private.rummikub_rank_month(ended_at)<>month_key then return;end if;
 n:=jsonb_array_length(p_state#>'{game,players}');
 if n not between 2 and 4 or jsonb_array_length(p_state#>'{game,result,scores}')<>n or jsonb_array_length(p_state#>'{game,result,winners}')<1 then raise exception 'Invalid result';end if;
 if (select count(distinct p->>'id') from jsonb_array_elements(p_state#>'{game,players}') p)<>n then raise exception 'Invalid players';end if;
 select sum((v#>>'{}')::integer) into total from jsonb_array_elements(p_state#>'{game,result,scores}') v;
 if total<>0 then raise exception 'Invalid score total';end if;
 loser:=(p_state#>>'{outcome,loserIndex}')::integer;
 if loser is null or loser not between 0 and n-1 then raise exception 'Invalid last place';end if;
 for i in 0..n-1 loop
  uid:=((p_state#>'{game,players}')->i->>'id')::uuid;points:=((p_state#>'{game,result,scores}')->>i)::integer;
  if points not between -1000 and 1000 then raise exception 'Invalid score';end if;
  won:=case when (p_state#>'{game,result,winners}') @> jsonb_build_array(i) then 1 else 0 end;lasted:=case when loser=i then 1 else 0 end;
  insert into private.rummikub_monthly as monthly(user_id,rank_month,games,wins,lasts,score) values(uid,month_key,1,won,lasted,points)
  on conflict(user_id) do update set rank_month=excluded.rank_month,
   games=case when monthly.rank_month=excluded.rank_month then monthly.games+1 else 1 end,
   wins=case when monthly.rank_month=excluded.rank_month then monthly.wins+excluded.wins else excluded.wins end,
   lasts=case when monthly.rank_month=excluded.rank_month then monthly.lasts+excluded.lasts else excluded.lasts end,
   score=case when monthly.rank_month=excluded.rank_month then monthly.score+excluded.score else excluded.score end,updated_at=now();
  insert into private.rummikub_totals as totals(user_id,games,wins,lasts) values(uid,1,won,lasted)
  on conflict(user_id) do update set games=totals.games+1,wins=totals.wins+excluded.wins,lasts=totals.lasts+excluded.lasts;
 end loop;
 perform private.record_rummikub_bet(p_state);
end; $$;


commit;

-- Stack Tower: member-only monthly TOP 30, snapshot completion.
begin;
create table private.stack_runs(
 id uuid primary key default gen_random_uuid(),user_id uuid not null references public.profiles(id) on delete cascade,
 seed bigint not null check(seed between 0 and 4294967295),started_at timestamptz not null default now(),finished_at timestamptz,
 score integer check(score between 0 and 60000),floors integer check(floors between 0 and 10000),elapsed_ms integer check(elapsed_ms between 1 and 86400000),perfects integer,max_combo integer
);
create index stack_runs_user_time on private.stack_runs(user_id,started_at desc);
alter table private.stack_runs enable row level security;
revoke all on private.stack_runs from public,anon,authenticated,service_role;
create table private.stack_bests(
 user_id uuid primary key references public.profiles(id) on delete cascade,run_id uuid not null references private.stack_runs(id) on delete cascade,
 score integer not null check(score between 1 and 60000),floors integer not null check(floors between 1 and 10000),elapsed_ms integer not null check(elapsed_ms between 1 and 86400000),
 rank_month date not null check(extract(day from rank_month)=1),achieved_at timestamptz not null default now()
);
create index stack_bests_month_score on private.stack_bests(rank_month,score desc,elapsed_ms,achieved_at,user_id);
alter table private.stack_bests enable row level security;
revoke all on private.stack_bests from public,anon,authenticated,service_role;
create function private.stack_rank_month(p_at timestamptz) returns date language sql immutable set search_path='' as $$select date_trunc('month',p_at at time zone 'Asia/Seoul')::date$$;
create function public.begin_stack_run() returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.stack_runs;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 perform pg_advisory_xact_lock(hashtextextended('stack:'||actor::text,0));
 if(select count(*) from private.stack_runs where user_id=actor and started_at>now()-interval '1 minute')>=20 then raise exception 'Too many game starts';end if;
 insert into private.stack_runs(user_id,seed) values(actor,floor(random()*4294967296)::bigint) returning * into r;
 return jsonb_build_object('id',r.id,'seed',r.seed);
end;$$;
create function public.complete_stack_run(p_run uuid,p_result jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.stack_runs;month_key date:=private.stack_rank_month(now());k text;v numeric;sc integer;ms integer;fl integer;pf integer;mc integer;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into r from private.stack_runs where id=p_run and user_id=actor for update;
 if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('score',r.score,'floors',r.floors,'elapsedMs',r.elapsed_ms);end if;
 if r.started_at<now()-interval '24 hours' or jsonb_typeof(p_result) is distinct from 'object' or p_result->'version' is distinct from '1'::jsonb then raise exception 'Invalid result';end if;
 foreach k in array array['score','floors','perfects','maxCombo','elapsedMs'] loop
  if jsonb_typeof(p_result->k) is distinct from 'number' then raise exception 'Invalid result';end if;
  v:=(p_result->>k)::numeric;if v<0 or v>100000000 or v<>trunc(v) then raise exception 'Invalid result';end if;
 end loop;
 sc:=(p_result->>'score')::integer;ms:=(p_result->>'elapsedMs')::integer;fl:=(p_result->>'floors')::integer;pf:=(p_result->>'perfects')::integer;mc:=(p_result->>'maxCombo')::integer;
 if fl not between 0 and 10000 or pf not between 0 and fl or mc not between 0 and pf or (pf=0)<>(mc=0) or sc not between fl+pf and fl+5*pf or sc>60000 or ms not between 1 and 86400000 or fl>ms/140.0+1 or ms>extract(epoch from now()-r.started_at)*1000+2000 then raise exception 'Invalid result';end if;
 update private.stack_runs set score=sc,floors=fl,elapsed_ms=ms,perfects=pf,max_combo=mc,finished_at=now() where id=r.id;
 if sc>0 then
  insert into private.stack_bests(user_id,run_id,score,floors,elapsed_ms,rank_month) values(actor,p_run,sc,fl,ms,month_key)
  on conflict(user_id) do update set run_id=excluded.run_id,score=excluded.score,floors=excluded.floors,elapsed_ms=excluded.elapsed_ms,rank_month=excluded.rank_month,achieved_at=now()
  where excluded.rank_month<>stack_bests.rank_month or excluded.score>stack_bests.score or(excluded.score=stack_bests.score and excluded.elapsed_ms<stack_bests.elapsed_ms);
 end if;
 return jsonb_build_object('score',sc,'floors',fl,'elapsedMs',ms);
end;$$;
create function public.get_stack_leaderboard() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());entries jsonb;best jsonb;month_key date:=private.stack_rank_month(now());
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select jsonb_agg(jsonb_build_object('userId',t.user_id,'name',t.nickname,'score',t.score,'floors',t.floors,'elapsedMs',t.elapsed_ms,'at',floor(extract(epoch from t.achieved_at)*1000)) order by t.score desc,t.elapsed_ms,t.achieved_at,t.user_id) into entries
 from(select b.*,p.nickname from private.stack_bests b join public.profiles p on p.id=b.user_id where b.rank_month=month_key and private.member_approved(b.user_id) order by b.score desc,b.elapsed_ms,b.achieved_at,b.user_id limit 30)t;
 select jsonb_build_object('score',score,'floors',floors,'elapsedMs',elapsed_ms) into best from private.stack_bests where user_id=actor and rank_month=month_key;
 return jsonb_build_object('entries',coalesce(entries,'[]'::jsonb),'personalBest',best,'month',month_key,'serverNow',floor(extract(epoch from now())*1000),'resetsAt',floor(extract(epoch from ((month_key+interval '1 month') at time zone 'Asia/Seoul'))*1000));
end;$$;
revoke all on function public.begin_stack_run(),public.complete_stack_run(uuid,jsonb),public.get_stack_leaderboard() from public,anon,authenticated;
grant execute on function public.begin_stack_run(),public.complete_stack_run(uuid,jsonb),public.get_stack_leaderboard() to authenticated;
create function private.reset_stack_monthly() returns jsonb language plpgsql security definer set search_path='' as $$
declare month_key date:=private.stack_rank_month(now());removed_bests integer;removed_runs integer;
begin
 perform pg_advisory_xact_lock(hashtextextended('stack-monthly-reset',0));
 delete from private.stack_bests where rank_month<month_key;get diagnostics removed_bests=row_count;
 delete from private.stack_runs r where ((r.finished_at is not null and r.finished_at<(month_key::timestamp at time zone 'Asia/Seoul')) or(r.finished_at is null and r.started_at<now()-interval '24 hours')) and not exists(select 1 from private.stack_bests b where b.run_id=r.id);get diagnostics removed_runs=row_count;
 return jsonb_build_object('month',month_key,'rankingsRemoved',removed_bests,'runsRemoved',removed_runs);
end;$$;
revoke all on function private.reset_stack_monthly() from public,anon,authenticated,service_role;
do $$begin if coalesce(current_setting('cron.timezone',true),'GMT') not in ('GMT','UTC','Etc/UTC') then raise exception 'Expected UTC cron timezone';end if;end$$;
select cron.schedule('stack-monthly-ranking-maintenance','0 15 * * *','select private.reset_stack_monthly();');
notify pgrst,'reload schema';
commit;

-- Stack Tower monthly podium and all-time record integration.
begin;
-- Extend the existing archive without changing any finalized months or records.
alter table private.game_hall_podium drop constraint game_hall_podium_game_check;
alter table private.game_hall_podium add constraint game_hall_podium_game_check check(game in('baseball','2048','solitaire','snake','stack'));
alter table private.game_hall_records drop constraint game_hall_records_game_check;
alter table private.game_hall_records add constraint game_hall_records_game_check check(game in('baseball','2048','solitaire','snake','stack'));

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
 from private.stack_bests b join public.profiles p on p.id=b.user_id where(p_month is null or b.rank_month=p_month) and private.member_approved(b.user_id);
$$;

create or replace function private.game_hall_after_best() returns trigger language plpgsql security definer set search_path='' as $$
declare data jsonb:=to_jsonb(new);member_name text;
begin
 select nickname into member_name from public.profiles where id=new.user_id;
 if member_name is not null and private.member_approved(new.user_id) then
  perform private.remember_game_hall_record(tg_argv[0],new.user_id,member_name,new.score,(data->>'elapsed_ms')::integer,new.achieved_at,new.rank_month,
   jsonb_strip_nulls(jsonb_build_object('maxLevel',data->'max_level','maxTile',data->'max_tile','floors',data->'floors')));
 end if;return new;
end;$$;

create trigger game_hall_before_change before insert or update or delete on private.stack_bests for each row execute function private.game_hall_before_change();
create trigger game_hall_after_best after insert or update on private.stack_bests for each row execute function private.game_hall_after_best('stack');

-- Include scores played between the game's release and this archive integration.
do $$declare r record;begin
 for r in select * from private.game_hall_rows(null) where game='stack' order by score desc,elapsed_ms,achieved_at,user_id limit 1 loop
  perform private.remember_game_hall_record(r.game,r.user_id,r.name,r.score,r.elapsed_ms,r.achieved_at,r.month,r.details);
 end loop;
end$$;
notify pgrst,'reload schema';
commit;

-- Stack Tower floor tie-break and personal-best reconciliation.
begin;
-- One ranking order: score DESC, floors DESC, elapsed time ASC.
create function private.game_hall_floor(p_game text,p_details jsonb) returns integer language sql immutable set search_path='' as $$select case when p_game='stack' then coalesce((p_details->>'floors')::integer,0) else 0 end$$;
revoke all on function private.game_hall_floor(text,jsonb) from public,anon,authenticated,service_role;

create or replace function public.complete_stack_run(p_run uuid,p_result jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.stack_runs;month_key date:=private.stack_rank_month(now());k text;v numeric;sc integer;ms integer;fl integer;pf integer;mc integer;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into r from private.stack_runs where id=p_run and user_id=actor for update;
 if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('score',r.score,'floors',r.floors,'elapsedMs',r.elapsed_ms);end if;
 if r.started_at<now()-interval '24 hours' or jsonb_typeof(p_result) is distinct from 'object' or p_result->'version' is distinct from '1'::jsonb then raise exception 'Invalid result';end if;
 foreach k in array array['score','floors','perfects','maxCombo','elapsedMs'] loop
  if jsonb_typeof(p_result->k) is distinct from 'number' then raise exception 'Invalid result';end if;
  v:=(p_result->>k)::numeric;if v<0 or v>100000000 or v<>trunc(v) then raise exception 'Invalid result';end if;
 end loop;
 sc:=(p_result->>'score')::integer;ms:=(p_result->>'elapsedMs')::integer;fl:=(p_result->>'floors')::integer;pf:=(p_result->>'perfects')::integer;mc:=(p_result->>'maxCombo')::integer;
 if fl not between 0 and 10000 or pf not between 0 and fl or mc not between 0 and pf or (pf=0)<>(mc=0) or sc not between fl+pf and fl+5*pf or sc>60000 or ms not between 1 and 86400000 or fl>ms/140.0+1 or ms>extract(epoch from now()-r.started_at)*1000+2000 then raise exception 'Invalid result';end if;
 update private.stack_runs set score=sc,floors=fl,elapsed_ms=ms,perfects=pf,max_combo=mc,finished_at=now() where id=r.id;
 if sc>0 then
  insert into private.stack_bests(user_id,run_id,score,floors,elapsed_ms,rank_month) values(actor,p_run,sc,fl,ms,month_key)
  on conflict(user_id) do update set run_id=excluded.run_id,score=excluded.score,floors=excluded.floors,elapsed_ms=excluded.elapsed_ms,rank_month=excluded.rank_month,achieved_at=now()
  where excluded.rank_month<>stack_bests.rank_month or excluded.score>stack_bests.score or(excluded.score=stack_bests.score and (excluded.floors>stack_bests.floors or(excluded.floors=stack_bests.floors and excluded.elapsed_ms<stack_bests.elapsed_ms)));
 end if;
 return jsonb_build_object('score',sc,'floors',fl,'elapsedMs',ms);
end;$$;

create or replace function public.get_stack_leaderboard() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());entries jsonb;best jsonb;month_key date:=private.stack_rank_month(now());
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select jsonb_agg(jsonb_build_object('userId',t.user_id,'name',t.nickname,'score',t.score,'floors',t.floors,'elapsedMs',t.elapsed_ms,'at',floor(extract(epoch from t.achieved_at)*1000)) order by t.score desc,t.floors desc,t.elapsed_ms,t.achieved_at,t.user_id) into entries
 from(select b.*,p.nickname from private.stack_bests b join public.profiles p on p.id=b.user_id where b.rank_month=month_key and private.member_approved(b.user_id) order by b.score desc,b.floors desc,b.elapsed_ms,b.achieved_at,b.user_id limit 30)t;
 select jsonb_build_object('score',score,'floors',floors,'elapsedMs',elapsed_ms) into best from private.stack_bests where user_id=actor and rank_month=month_key;
 return jsonb_build_object('entries',coalesce(entries,'[]'::jsonb),'personalBest',best,'month',month_key,'serverNow',floor(extract(epoch from now())*1000),'resetsAt',floor(extract(epoch from ((month_key+interval '1 month') at time zone 'Asia/Seoul'))*1000));
end;$$;

create or replace function private.remember_game_hall_record(p_game text,p_user uuid,p_name text,p_score integer,p_elapsed integer,p_at timestamptz,p_month date,p_details jsonb) returns void
language sql security definer set search_path='' as $$
 insert into private.game_hall_records as h(game,user_id,name,score,elapsed_ms,achieved_at,month,details)
 values(p_game,p_user,p_name,p_score,p_elapsed,p_at,p_month,p_details)
 on conflict(game) do update set user_id=excluded.user_id,name=excluded.name,score=excluded.score,elapsed_ms=excluded.elapsed_ms,achieved_at=excluded.achieved_at,month=excluded.month,details=excluded.details
 where excluded.score>h.score or(excluded.score=h.score and (
  private.game_hall_floor(excluded.game,excluded.details)>private.game_hall_floor(h.game,h.details) or(
   private.game_hall_floor(excluded.game,excluded.details)=private.game_hall_floor(h.game,h.details) and(
    coalesce(excluded.elapsed_ms,2147483647)<coalesce(h.elapsed_ms,2147483647) or(
     coalesce(excluded.elapsed_ms,2147483647)=coalesce(h.elapsed_ms,2147483647) and(excluded.achieved_at,excluded.user_id)<(h.achieved_at,h.user_id)
    )
   )
  )
 ));
$$;

create or replace function private.close_game_hall_months() returns void language plpgsql security definer set search_path='' as $$
declare current_month date:=date_trunc('month',now() at time zone 'Asia/Seoul')::date;last_month date;target_month date;
begin
 if current_month<=date '2026-10-01' then return;end if;
 select coalesce(max(month),date '2026-09-01') into last_month from private.game_hall_months;
 if last_month>=current_month-interval '1 month' then return;end if;
 perform pg_advisory_xact_lock(hashtextextended('game-hall-month-close',0));
 select coalesce(max(month),date '2026-09-01') into last_month from private.game_hall_months;
 for target_month in select generate_series(last_month+interval '1 month',current_month-interval '1 month',interval '1 month')::date loop
  insert into private.game_hall_months(month) values(target_month) on conflict do nothing;
  if found then
   insert into private.game_hall_podium(month,game,place,user_id,name,score,elapsed_ms,achieved_at,details)
   select target_month,game,place,user_id,name,score,elapsed_ms,achieved_at,details from(
    select r.*,row_number() over(partition by game order by score desc,private.game_hall_floor(game,details) desc,elapsed_ms asc nulls last,achieved_at,user_id)::integer place from private.game_hall_rows(target_month) r
   ) ranked where place<=3;
  end if;
 end loop;
end;$$;

create or replace function public.get_game_hall_of_fame() returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());current_month date:=date_trunc('month',now() at time zone 'Asia/Seoul')::date;months jsonb;current_entries jsonb;records jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 perform private.close_game_hall_months();
 select coalesce(jsonb_agg(to_jsonb(t) order by t.game,t.place),'[]') into current_entries from(
  select game,user_id as "userId",name,score,elapsed_ms as "elapsedMs",achieved_at as "achievedAt",details,place from(
   select r.*,row_number() over(partition by game order by score desc,private.game_hall_floor(game,details) desc,elapsed_ms asc nulls last,achieved_at,user_id)::integer place from private.game_hall_rows(current_month) r
  ) ranked where place<=3
 ) t;
 select coalesce(jsonb_agg(jsonb_build_object('month',m.month,'finalized',true,'entries',coalesce((select jsonb_agg(jsonb_build_object('game',p.game,'place',p.place,'userId',p.user_id,'name',p.name,'score',p.score,'elapsedMs',p.elapsed_ms,'achievedAt',p.achieved_at,'details',p.details) order by p.game,p.place) from private.game_hall_podium p where p.month=m.month),'[]'::jsonb)) order by m.month desc),'[]'::jsonb) into months from private.game_hall_months m;
 select coalesce(jsonb_agg(jsonb_build_object('game',r.game,'name',r.name,'userId',r.user_id,'score',r.score,'elapsedMs',r.elapsed_ms,'achievedAt',r.achieved_at,'month',r.month,'details',r.details) order by r.game),'[]'::jsonb) into records from private.game_hall_records r;
 return jsonb_build_object('months',jsonb_build_array(jsonb_build_object('month',current_month,'finalized',false,'entries',current_entries))||months,'records',records,'serverNow',floor(extract(epoch from now())*1000),'resetsAt',floor(extract(epoch from ((current_month+interval '1 month') at time zone 'Asia/Seoul'))*1000));
end;$$;

-- Re-select existing current-month personal records from saved completed runs.
insert into private.stack_bests as b(user_id,run_id,score,floors,elapsed_ms,rank_month,achieved_at)
select distinct on(user_id) user_id,id,score,floors,elapsed_ms,private.stack_rank_month(finished_at),finished_at
from private.stack_runs where finished_at is not null and score>0 and floors>0 and elapsed_ms>0 and private.stack_rank_month(finished_at)=private.stack_rank_month(now())
order by user_id,score desc,floors desc,elapsed_ms,finished_at,id
on conflict(user_id) do update set run_id=excluded.run_id,score=excluded.score,floors=excluded.floors,elapsed_ms=excluded.elapsed_ms,rank_month=excluded.rank_month,achieved_at=excluded.achieved_at
where(b.rank_month,b.run_id) is distinct from(excluded.rank_month,excluded.run_id);

-- Reconcile the all-time winner using the new tie-break without clearing archives.
do $$declare r record;begin
 for r in select * from private.game_hall_rows(null) where game='stack' order by score desc,private.game_hall_floor(game,details) desc,elapsed_ms,achieved_at,user_id limit 1 loop
  perform private.remember_game_hall_record(r.game,r.user_id,r.name,r.score,r.elapsed_ms,r.achieved_at,r.month,r.details);
 end loop;
end$$;
create index stack_bests_month_floors on private.stack_bests(rank_month,score desc,floors desc,elapsed_ms,achieved_at,user_id);
drop index private.stack_bests_month_score;
notify pgrst,'reload schema';
commit;

-- Solitaire: free stock recycling with legacy in-flight snapshot compatibility.
begin;
-- Keep historical scores and archives unchanged. Old runs did not retain move counters.
-- Retain validated counters for future rule audits without storing an entire snapshot.
alter table private.solitaire_runs add column score_rules_version smallint not null default 1 check(score_rules_version in(1,2));
alter table private.solitaire_runs add column result_stats jsonb;
create or replace function public.complete_solitaire_run(p_run uuid,p_result jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare actor uuid:=(select auth.uid());r private.solitaire_runs;month_key date:=private.solitaire_rank_month(now());
 s jsonb:=p_result->'stats';k text;v numeric;f integer;w integer;fl integer;ret integer;re integer;u integer;h integer:=0;client_version integer:=1;legacy_sc integer;sc integer;ms integer;mv integer;expected jsonb;
begin
 if not private.member_approved(actor) then raise exception 'Approved member required';end if;
 select * into r from private.solitaire_runs where id=p_run and user_id=actor for update;
 if not found then raise exception 'Game not found';end if;
 if r.finished_at is not null then return jsonb_build_object('score',r.score,'elapsedMs',r.elapsed_ms,'moves',r.moves);end if;
 if r.started_at<now()-interval '24 hours' or jsonb_typeof(p_result) is distinct from 'object' or jsonb_typeof(s) is distinct from 'object' then raise exception 'Invalid result';end if;
 if p_result ? 'scoringVersion' then
  if p_result->'scoringVersion' not in ('1'::jsonb,'2'::jsonb) then raise exception 'Invalid scoring version';end if;
  client_version:=case when p_result->'scoringVersion'='2'::jsonb then 2 else 1 end;
 end if;
 foreach k in array array['foundation','waste','flips','returns','recycles','undos'] loop
  if jsonb_typeof(s->k) is distinct from 'number' then raise exception 'Invalid counters';end if;
  v:=(s->>k)::numeric;if v<0 or v>10000 or v<>trunc(v) then raise exception 'Invalid counters';end if;
 end loop;
 if s ? 'hints' then
  if jsonb_typeof(s->'hints') is distinct from 'number' then raise exception 'Invalid hint count';end if;
  v:=(s->>'hints')::numeric;if v<0 or v>10000 or v<>trunc(v) then raise exception 'Invalid hint count';end if;h:=v::integer;
 end if;
 f:=(s->>'foundation')::integer;w:=(s->>'waste')::integer;fl:=(s->>'flips')::integer;ret:=(s->>'returns')::integer;re:=(s->>'recycles')::integer;u:=(s->>'undos')::integer;
 if fl<>21 or w>24 or f<>52+ret then raise exception 'Game not completed';end if;
 select jsonb_agg(t.pile order by t.suit) into expected from(select suit,jsonb_agg(suit*13+rank order by rank) as pile from generate_series(0,3)suit cross join generate_series(0,12)rank group by suit)t;
 if p_result->'foundations' is distinct from expected then raise exception 'Game not completed';end if;
 foreach k in array array['score','moves','elapsedMs'] loop
  if jsonb_typeof(p_result->k) is distinct from 'number' then raise exception 'Invalid result';end if;
  v:=(p_result->>k)::numeric;if v<0 or v>86400000 or v<>trunc(v) then raise exception 'Invalid result';end if;
 end loop;
 sc:=greatest(0,f*10+w*5+fl*5-ret*15-u*5-h*5+500);legacy_sc:=greatest(0,f*10+w*5+fl*5-ret*15-re*20-u*5-h*5+500);ms:=(p_result->>'elapsedMs')::integer;mv:=(p_result->>'moves')::integer;
 if ((p_result->>'score')::integer<>sc and (client_version=2 or (p_result->>'score')::integer<>legacy_sc)) or ms not between 1000 and 86400000 or mv not between 52+ret*2 and 20000 or mv<re+u or mv>ms/30.0+8 or ms>extract(epoch from now()-r.started_at)*1000+2000 then raise exception 'Invalid result';end if;
 update private.solitaire_runs set score=sc,elapsed_ms=ms,moves=mv,finished_at=now(),score_rules_version=2,result_stats=jsonb_build_object('foundation',f,'waste',w,'flips',fl,'returns',ret,'recycles',re,'undos',u,'hints',h) where id=r.id;
 insert into private.solitaire_bests(user_id,run_id,score,elapsed_ms,rank_month) values(actor,p_run,sc,ms,month_key)
 on conflict(user_id) do update set run_id=excluded.run_id,score=excluded.score,elapsed_ms=excluded.elapsed_ms,rank_month=excluded.rank_month,achieved_at=now()
 where excluded.rank_month<>solitaire_bests.rank_month or excluded.score>solitaire_bests.score or(excluded.score=solitaire_bests.score and excluded.elapsed_ms<solitaire_bests.elapsed_ms);
 return jsonb_build_object('score',sc,'elapsedMs',ms,'moves',mv,'scoringVersion',2);
end;$$;
notify pgrst,'reload schema';
commit;

-- Privacy-first 2027 saju summaries; no birth dates, times or pillars.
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

begin;
-- Non-personal, prevalidated face patterns. Each game mixes six patterns,
-- eight square symmetries per face, and a fresh shuffle of all 180 arrow IDs.
create table private.arrow_cube_face_pool(id smallint primary key,pattern jsonb not null check(jsonb_typeof(pattern)='object' and jsonb_array_length(pattern->'arrows')=30 and jsonb_array_length(pattern->'blockers')=30));
alter table private.arrow_cube_face_pool enable row level security;
revoke all on private.arrow_cube_face_pool from public,anon,authenticated,service_role;
insert into private.arrow_cube_face_pool(id,pattern) values
(1,'{"arrows":[{"id":0,"cells":[118,133,148,149,164]},{"id":1,"cells":[144,129,128,143,142,157]},{"id":2,"cells":[46,31,32,47]},{"id":3,"cells":[161,176,175,160,159,174]},{"id":4,"cells":[77,76,91,106,105]},{"id":5,"cells":[224,209,194,193,208]},{"id":6,"cells":[125,126,141,140,139,154,169]},{"id":7,"cells":[18,17,2,1]},{"id":8,"cells":[152,167,166,151,150,165,180,195]},{"id":9,"cells":[218,217,202,201,186,185,170,155]},{"id":10,"cells":[111,110,109,94,79]},{"id":11,"cells":[127,112,97,98,113]},{"id":12,"cells":[80,65,50,49,48,33]},{"id":13,"cells":[172,187,188,189,204,219]},{"id":14,"cells":[68,69,70,71,86,87,102,101]},{"id":15,"cells":[206,221,222]},{"id":16,"cells":[62,63,78,93,92]},{"id":17,"cells":[58,73,88,103,104,119,134]},{"id":18,"cells":[177,178,163,162,147,132,117]},{"id":19,"cells":[13,28,29,44,43,42,41,26]},{"id":20,"cells":[205,190,191,192,207]},{"id":21,"cells":[135,136,121,122,107,108,123,124]},{"id":22,"cells":[30,45,60,75]},{"id":23,"cells":[72,57,56,55,54,39,40]},{"id":24,"cells":[82,81,96,95]},{"id":25,"cells":[211,212,213,214,199,198]},{"id":26,"cells":[19,20,21,36,37]},{"id":27,"cells":[27,12,11,10]},{"id":28,"cells":[84,85,100,115,116,131,146]},{"id":29,"cells":[52,53,38,23]}],"blockers":[32,8704,35717392,8192,0,0,33554432,0,0,83891264,67112960,8706,128,0,285281296,32,16,33,143147008,134217728,32768,268830787,2097424,524288,66576,256,545783808,128,1081352,0],"metrics":{"count":30,"cells":172,"free":6,"depth":14,"edges":59,"turns":75}}'::jsonb),
(2,'{"arrows":[{"id":0,"cells":[213,212,211,196,197]},{"id":1,"cells":[152,151,150,165,166,181,180,195]},{"id":2,"cells":[209,224,223,222,221,206,191,190]},{"id":3,"cells":[69,70,71,72,87,86,85,84]},{"id":4,"cells":[76,77,92,107]},{"id":5,"cells":[80,95,94,109,110]},{"id":6,"cells":[100,99,114,129,128,143,144]},{"id":7,"cells":[59,44,29]},{"id":8,"cells":[49,48,63,78,93,108,123,122]},{"id":9,"cells":[11,12,13]},{"id":10,"cells":[27,26,25,24,9,10]},{"id":11,"cells":[91,90,75,60,61,62,47]},{"id":12,"cells":[138,137,136,135,120,121,106,105]},{"id":13,"cells":[133,118,119,134,149,148,163,164]},{"id":14,"cells":[52,53,54]},{"id":15,"cells":[158,173,172,187,186,185,170,169]},{"id":16,"cells":[182,167,168,183,184,199]},{"id":17,"cells":[101,116,117,132,147,162]},{"id":18,"cells":[214,215,200,201,202,217]},{"id":19,"cells":[67,82,83,98,97,112,111,96]},{"id":20,"cells":[177,176,175,174,189,188,203]},{"id":21,"cells":[42,57,56,41]},{"id":22,"cells":[104,103,88,89,74,73,58,43]},{"id":23,"cells":[35,36,37,38,23]},{"id":24,"cells":[153,154,155,140,139]},{"id":25,"cells":[8,7,22,21,20,5,4,3]},{"id":26,"cells":[178,179,194,193,192,207,208]},{"id":27,"cells":[81,66,65,50,51]},{"id":28,"cells":[0,15,30,45,46,31]},{"id":29,"cells":[2,17,16,1]}],"blockers":[68485124,0,1146882,134744368,69891,663616,139264,0,4096,0,512,536870912,0,0,6291584,65538,262144,68157444,0,176160768,0,1536,512,33554432,4096,805306368,4,6307968,536870912,0],"metrics":{"count":30,"cells":184,"free":8,"depth":9,"edges":54,"turns":84}}'::jsonb),
(3,'{"arrows":[{"id":0,"cells":[184,185,170,155,154,139,138]},{"id":1,"cells":[14,13,12,11,10,9,24,25]},{"id":2,"cells":[130,131,116,115,100,85,84,99]},{"id":3,"cells":[97,112,111,96]},{"id":4,"cells":[57,58,59,44]},{"id":5,"cells":[217,218,203,202,201,186,171]},{"id":6,"cells":[224,209,194,179,164,163,178,193]},{"id":7,"cells":[42,43,28,29]},{"id":8,"cells":[149,148,147,132,133]},{"id":9,"cells":[23,38,53,54,55,70]},{"id":10,"cells":[192,207,206,205,204]},{"id":11,"cells":[134,119,104,103,118,117,102]},{"id":12,"cells":[169,168,167,182,183,198,197,196]},{"id":13,"cells":[3,2,1]},{"id":14,"cells":[190,191,176,175,160,159,144,145]},{"id":15,"cells":[92,93,78,79,80,65,50]},{"id":16,"cells":[153,152,151,166,181,180,165]},{"id":17,"cells":[101,86,87,72]},{"id":18,"cells":[124,109,110,125,140]},{"id":19,"cells":[4,19,20,35,34]},{"id":20,"cells":[142,143,158,173,174,189,188,187]},{"id":21,"cells":[21,22,37,52,51]},{"id":22,"cells":[71,56,41,26,27]},{"id":23,"cells":[129,114,113,128,127,126]},{"id":24,"cells":[90,105,120,121,122,137,136]},{"id":25,"cells":[219,220,221]},{"id":26,"cells":[45,60,61,62,77,76]},{"id":27,"cells":[146,161,162]},{"id":28,"cells":[200,199,214,213,212]},{"id":29,"cells":[18,17,32,47,46,31,16]}],"blockers":[16777216,4194432,43009024,2097152,130,10485768,0,0,2048,33571844,268439584,4325522,0,0,134217984,524288,83886080,4194450,268435457,536870912,69665,604012544,128,17039360,0,64,0,64,0,8192],"metrics":{"count":30,"cells":175,"free":7,"depth":10,"edges":52,"turns":75}}'::jsonb),
(4,'{"arrows":[{"id":0,"cells":[42,41,56,57]},{"id":1,"cells":[43,58,73,88,103,118]},{"id":2,"cells":[146,147,162,163,164,179,178]},{"id":3,"cells":[84,83,98,97,112]},{"id":4,"cells":[7,8,9,24,23,38,53,54]},{"id":5,"cells":[107,108,109,110]},{"id":6,"cells":[135,150,165,180,195,210]},{"id":7,"cells":[186,185,184,183,198,199,200,201]},{"id":8,"cells":[76,91,92,77]},{"id":9,"cells":[220,205,206,191,190,175,174,189]},{"id":10,"cells":[119,104,89,74,59]},{"id":11,"cells":[169,168,167,182]},{"id":12,"cells":[166,151,136,137,152]},{"id":13,"cells":[116,101,100,115,130,129,114,99]},{"id":14,"cells":[1,16,15,30,31,46]},{"id":15,"cells":[187,172,171,170,155,154,153]},{"id":16,"cells":[82,81,80]},{"id":17,"cells":[181,196,197,212]},{"id":18,"cells":[128,143,144,159,160,161,176]},{"id":19,"cells":[6,5,20,35,34,33]},{"id":20,"cells":[78,93,94,79,64,63]},{"id":21,"cells":[14,13,12,11,10,25,26]},{"id":22,"cells":[218,203,204,219]},{"id":23,"cells":[173,158,157,142,127,126,125,140]},{"id":24,"cells":[132,133,134,149]},{"id":25,"cells":[202,217,216,215]},{"id":26,"cells":[207,192,193,208,209,224,223,222]},{"id":27,"cells":[138,139,124,123]},{"id":28,"cells":[69,68,67,52,37,22,21]},{"id":29,"cells":[49,48,47,32]}],"blockers":[1026,83886084,8690240,41975808,1027,9226,0,104858112,536870912,4194304,2097152,131072,133120,268435480,135424,4160,1048832,0,512,536887296,0,0,0,33587328,67108868,131136,37880384,0,540672,0],"metrics":{"count":30,"cells":171,"free":7,"depth":12,"edges":59,"turns":68}}'::jsonb),
(5,'{"arrows":[{"id":0,"cells":[207,206,191,176,161,162,177,178]},{"id":1,"cells":[160,159,158,173]},{"id":2,"cells":[31,16,17,2,3,18]},{"id":3,"cells":[145,146,147,132,131,116,117]},{"id":4,"cells":[183,168,167,182,197,196]},{"id":5,"cells":[26,11,12,27,42,41,56]},{"id":6,"cells":[65,64,49,48,63]},{"id":7,"cells":[138,153,152,151,166,165,180]},{"id":8,"cells":[79,80,95,96,111,126,127,112]},{"id":9,"cells":[62,61,46,45,30]},{"id":10,"cells":[85,86,101,100]},{"id":11,"cells":[87,88,103,104,89]},{"id":12,"cells":[14,13,28,29]},{"id":13,"cells":[53,38,39,40,25,24]},{"id":14,"cells":[118,119,134,149,148,163]},{"id":15,"cells":[211,212,213,214,199,198]},{"id":16,"cells":[164,179,194]},{"id":17,"cells":[94,109,110,125]},{"id":18,"cells":[215,200,201,186,187,172]},{"id":19,"cells":[43,58,73,74,59,44]},{"id":20,"cells":[90,75,60]},{"id":21,"cells":[222,221,220,219,204,205,190]},{"id":22,"cells":[37,52,67,66,51]},{"id":23,"cells":[6,21,36,35,20]},{"id":24,"cells":[175,174,189,188,203]},{"id":25,"cells":[130,115,114,113,128,143]},{"id":26,"cells":[107,108,93,78,77,76,91]},{"id":27,"cells":[155,154,139,124,123,122]},{"id":28,"cells":[137,136,121,120,105]},{"id":29,"cells":[81,82,83,98,99,84,69,68]}],"blockers":[65536,16777216,201359568,16384,0,2098185,201359504,0,541065216,0,605159680,528384,0,8388612,1,16,0,134479872,541065472,4096,512,50340874,8388608,0,0,16777218,268468368,268435456,1049088,5243456],"metrics":{"count":30,"cells":170,"free":7,"depth":12,"edges":58,"turns":82}}'::jsonb),
(6,'{"arrows":[{"id":0,"cells":[85,100,101,86]},{"id":1,"cells":[158,159,160,175,176,177]},{"id":2,"cells":[202,217,218,219]},{"id":3,"cells":[103,88,87,72,57]},{"id":4,"cells":[134,149,148,133,118,119]},{"id":5,"cells":[1,16,17,2]},{"id":6,"cells":[168,153,138,123,108,107]},{"id":7,"cells":[220,205,190,191,192,207]},{"id":8,"cells":[35,50,65,66,81,96,97,98]},{"id":9,"cells":[77,76,75,60]},{"id":10,"cells":[197,198,199,214,215,216]},{"id":11,"cells":[125,110,109,124,139,154]},{"id":12,"cells":[55,70,71,56]},{"id":13,"cells":[0,15,30,45,46,47,32]},{"id":14,"cells":[209,194,193,178,179,164]},{"id":15,"cells":[7,6,21,20,5,4]},{"id":16,"cells":[163,162,161,146,145,144,143,142]},{"id":17,"cells":[111,112,127,128,113,114,99,84]},{"id":18,"cells":[121,122,137,152,167,182]},{"id":19,"cells":[183,184,185,200,201,186]},{"id":20,"cells":[78,79,94,93,92,91]},{"id":21,"cells":[40,25,24,9,8,23,22]},{"id":22,"cells":[147,132,117,116,131]},{"id":23,"cells":[41,26,11]},{"id":24,"cells":[141,140,155,156,157,172,171]},{"id":25,"cells":[51,36,37,52,53,54,39]},{"id":26,"cells":[18,33,48,63,64,49]},{"id":27,"cells":[14,13,28,43,42,27,12]},{"id":28,"cells":[165,180,195,210,211,196]},{"id":29,"cells":[104,89,74,73,58,59]}],"blockers":[8392704,16384,128,134217728,0,0,0,0,537001993,8192,132,525312,8388608,32,671088656,8224,17041472,35651584,1024,50495744,0,67149856,65666,0,268697664,2097152,32768,0,1319456,0],"metrics":{"count":30,"cells":176,"free":8,"depth":12,"edges":50,"turns":73}}'::jsonb),
(7,'{"arrows":[{"id":0,"cells":[192,207,208,223,224]},{"id":1,"cells":[165,150,135]},{"id":2,"cells":[7,6,5,4]},{"id":3,"cells":[73,74,89,104,103,88,87]},{"id":4,"cells":[3,2,1,0,15,16]},{"id":5,"cells":[180,195,196,197,212,213,198]},{"id":6,"cells":[41,26,25,10]},{"id":7,"cells":[72,71,56,57]},{"id":8,"cells":[17,18,19,20,21,36,51,52]},{"id":9,"cells":[59,58,43,44]},{"id":10,"cells":[189,188,203,218,217,216,215]},{"id":11,"cells":[214,199,184,183,182,167,166]},{"id":12,"cells":[79,80,81,82,83,84,69,68]},{"id":13,"cells":[29,14,13,12,27,42]},{"id":14,"cells":[176,161,160,175]},{"id":15,"cells":[132,117,102,101,86,85]},{"id":16,"cells":[45,30,31,46,47,62,61]},{"id":17,"cells":[205,204,219,220]},{"id":18,"cells":[95,110,111,126]},{"id":19,"cells":[190,191,206,221,222]},{"id":20,"cells":[8,23,22,37,38,39,24]},{"id":21,"cells":[186,187,172,173,158,159]},{"id":22,"cells":[138,123,122,121,106]},{"id":23,"cells":[32,33,48,49,50,35]},{"id":24,"cells":[60,75,76,91,90]},{"id":25,"cells":[108,109,124,125,140,141,142]},{"id":26,"cells":[70,55,40]},{"id":27,"cells":[145,146,147,148,133,134,149,164]},{"id":28,"cells":[200,185,170,155]},{"id":29,"cells":[177,162,163,178,179,194,209]}],"blockers":[0,16842768,16,16814080,1057088,46139664,0,512,67109504,0,2080,2,16842752,671645833,655360,16781312,16777216,524289,35652608,1,0,671105024,16842768,260,0,134217728,64,536870913,42209540,1],"metrics":{"count":30,"cells":168,"free":5,"depth":13,"edges":63,"turns":73}}'::jsonb),
(8,'{"arrows":[{"id":0,"cells":[87,88,73,58,59]},{"id":1,"cells":[124,109,108,123,122,121,136]},{"id":2,"cells":[67,52,37,22,7,8,9]},{"id":3,"cells":[185,184,183,198,197]},{"id":4,"cells":[15,0,1,2,3,4]},{"id":5,"cells":[75,76,77,92,107,106]},{"id":6,"cells":[44,43,28,27]},{"id":7,"cells":[10,11,12]},{"id":8,"cells":[113,114,99,84,69,68,53,54]},{"id":9,"cells":[172,173,188,187,186,201]},{"id":10,"cells":[190,175,174,159,158,157]},{"id":11,"cells":[143,142,141,156,171]},{"id":12,"cells":[164,179,194,193,192,191,206,207]},{"id":13,"cells":[221,220,219,218,217,202,203]},{"id":14,"cells":[149,134,119,118,117,102,103]},{"id":15,"cells":[162,177,176,161,146,131,116,115]},{"id":16,"cells":[166,165,180,195]},{"id":17,"cells":[212,211,210]},{"id":18,"cells":[38,39,40,25,26,41]},{"id":19,"cells":[213,214,215,200,199]},{"id":20,"cells":[6,5,20,35,50,51]},{"id":21,"cells":[140,155,170,169,154,153,168]},{"id":22,"cells":[135,150,151,152,167,182,181,196]},{"id":23,"cells":[125,110,95,94,93]},{"id":24,"cells":[111,112,127,128,129,144,145,160]},{"id":25,"cells":[96,97,98,83]},{"id":26,"cells":[32,17,18,33,48,49,64,63]},{"id":27,"cells":[70,55,56,57]},{"id":28,"cells":[72,71,86,85,100,101]},{"id":29,"cells":[16,31,46,47,62,61]}],"blockers":[0,4390912,128,4259840,1048708,0,605290516,0,134217729,0,6293504,512,0,4096,0,25166114,131072,0,402698240,4259848,134217989,524296,131072,32,9216,262404,536870912,1,16384,0],"metrics":{"count":30,"cells":178,"free":8,"depth":10,"edges":52,"turns":72}}'::jsonb),
(9,'{"arrows":[{"id":0,"cells":[99,84,85,70]},{"id":1,"cells":[157,142,127,126,125,140,155]},{"id":2,"cells":[110,111,112,113,128,129,130,131]},{"id":3,"cells":[212,211,210]},{"id":4,"cells":[87,86,71,56]},{"id":5,"cells":[30,15,0,1,16,31,46]},{"id":6,"cells":[51,36,35,50]},{"id":7,"cells":[171,170,185,200,215]},{"id":8,"cells":[93,78,77,62,47,48,33,32]},{"id":9,"cells":[7,8,9,24,25,10]},{"id":10,"cells":[146,147,132,133]},{"id":11,"cells":[100,101,102,117,118]},{"id":12,"cells":[203,202,217,216,201]},{"id":13,"cells":[145,160,175,190,191]},{"id":14,"cells":[149,148,163,164,179]},{"id":15,"cells":[81,66,67,52]},{"id":16,"cells":[14,29,28,43,44,59,58]},{"id":17,"cells":[214,213,198,197,182,167,152]},{"id":18,"cells":[22,37,38,53,54,39]},{"id":19,"cells":[34,19,18,17,2,3]},{"id":20,"cells":[114,115,116]},{"id":21,"cells":[176,161,162,177,178,193]},{"id":22,"cells":[92,107,122,123,124,139,138]},{"id":23,"cells":[27,42,57,72,73,74,89,104]},{"id":24,"cells":[136,121,106,105,120]},{"id":25,"cells":[55,40,41,26]},{"id":26,"cells":[49,64,79,94,95,96]},{"id":27,"cells":[135,150,165,180,181,196]},{"id":28,"cells":[194,209,208,223,224]},{"id":29,"cells":[204,205,206,207,222,221]}],"blockers":[33554944,128,1024,0,33554432,150994952,67108998,0,32,0,0,0,67141830,270532608,268435456,262656,109347184,4718848,512,66048,2048,268435456,150994944,268451840,134217736,0,8390657,8,0,135304],"metrics":{"count":30,"cells":166,"free":7,"depth":9,"edges":55,"turns":69}}'::jsonb),
(10,'{"arrows":[{"id":0,"cells":[109,124,123,122]},{"id":1,"cells":[25,24,39,54,53,68]},{"id":2,"cells":[201,216,215,200]},{"id":3,"cells":[59,74,73,58]},{"id":4,"cells":[37,38,23,22,7,6,5,4]},{"id":5,"cells":[160,161,146,147,148,149,164,179]},{"id":6,"cells":[114,99,100,101,86,71,72]},{"id":7,"cells":[85,70,69,84,83,98,113,128]},{"id":8,"cells":[121,136,137,152,151]},{"id":9,"cells":[115,130,145,144,143,158,173]},{"id":10,"cells":[193,178,177,192,191,176]},{"id":11,"cells":[138,139,154,153,168]},{"id":12,"cells":[198,183,184,199]},{"id":13,"cells":[30,45,60,75]},{"id":14,"cells":[219,218,217,202,203]},{"id":15,"cells":[194,209,208,207,206,221,222]},{"id":16,"cells":[43,42,41,56,55,40]},{"id":17,"cells":[77,76,91,90]},{"id":18,"cells":[97,112,127,142,141,126,125]},{"id":19,"cells":[165,180,181,166,167,182,197,196]},{"id":20,"cells":[28,27,12,13]},{"id":21,"cells":[214,213,212]},{"id":22,"cells":[157,156,155,140]},{"id":23,"cells":[62,61,46,31,16,1,0,15]},{"id":24,"cells":[119,134,133,118,103,102,117,132]},{"id":25,"cells":[190,189,174,159]},{"id":26,"cells":[50,35,20,19,18,3,2]},{"id":27,"cells":[110,95,94,79,64]},{"id":28,"cells":[34,33,48,47,32,17]},{"id":29,"cells":[120,105,106,107,108,93,92]}],"blockers":[536871168,17024,205783056,1114112,75497472,32768,8,16896,0,16384,65632,2101248,2097152,537526272,32768,0,2,0,536871169,0,0,0,201588752,537534464,33824,706,8388608,335544336,67108864,131072],"metrics":{"count":30,"cells":173,"free":6,"depth":10,"edges":54,"turns":76}}'::jsonb),
(11,'{"arrows":[{"id":0,"cells":[194,193,192,207,208]},{"id":1,"cells":[57,58,59,74,89]},{"id":2,"cells":[156,141,140,125]},{"id":3,"cells":[168,183,198,197]},{"id":4,"cells":[174,189,190,191]},{"id":5,"cells":[135,136,137,152,151]},{"id":6,"cells":[48,63,64,65,50,51,52]},{"id":7,"cells":[224,223,222,221,220,205,206]},{"id":8,"cells":[115,114,113,128]},{"id":9,"cells":[187,186,201]},{"id":10,"cells":[32,31,16,1,0]},{"id":11,"cells":[12,13,14,29,28,43,42,41]},{"id":12,"cells":[182,167,166,165,180,181,196]},{"id":13,"cells":[188,203,204,219,218,217,202]},{"id":14,"cells":[36,37,22,23,8,7]},{"id":15,"cells":[172,171,170,185,184]},{"id":16,"cells":[93,78,77,62,47,46,45,30]},{"id":17,"cells":[17,18,33,34,49]},{"id":18,"cells":[73,72,71,86,87,102,101,116]},{"id":19,"cells":[95,96,111,110,109]},{"id":20,"cells":[9,24,39,54,69,70,55,56]},{"id":21,"cells":[148,147,146,145,144,159,158]},{"id":22,"cells":[83,82,97,98]},{"id":23,"cells":[164,163,178,177,162,161,176]},{"id":24,"cells":[90,91,76,61]},{"id":25,"cells":[79,80,81,66,67,68,53,38]},{"id":26,"cells":[214,213,212,211]},{"id":27,"cells":[129,130,131,132,133]},{"id":28,"cells":[105,120,121,106]},{"id":29,"cells":[19,20,21,6,5]}],"blockers":[0,8388737,570949696,4096,1,0,34603010,1,2105344,0,0,34817024,67108864,37798464,536871936,4104,1024,101220416,144703632,268435456,2,36,262144,144,66560,16384,0,0,16843776,1024],"metrics":{"count":30,"cells":168,"free":6,"depth":12,"edges":57,"turns":70}}'::jsonb),
(12,'{"arrows":[{"id":0,"cells":[33,48,47,62,77,78,93]},{"id":1,"cells":[135,120,105,90,75,76,91]},{"id":2,"cells":[60,61,46,45]},{"id":3,"cells":[180,181,182,197,212]},{"id":4,"cells":[82,81,80,79,94,95]},{"id":5,"cells":[38,53,52,51,50]},{"id":6,"cells":[96,97,112,113,98]},{"id":7,"cells":[117,102,103,88,87,72]},{"id":8,"cells":[176,177,178,193,194,209]},{"id":9,"cells":[124,109,108,123,138,153]},{"id":10,"cells":[44,29,28,43,42,57,58]},{"id":11,"cells":[162,147,146,145,130,115,114,129]},{"id":12,"cells":[31,30,15,16,17,2,1]},{"id":13,"cells":[11,12,13]},{"id":14,"cells":[126,141,156,157,142]},{"id":15,"cells":[3,4,5,6,21,22,37,36]},{"id":16,"cells":[163,148,149,164,179]},{"id":17,"cells":[40,25,10,9,24,23,8,7]},{"id":18,"cells":[202,217,216,215,214]},{"id":19,"cells":[35,20,19,18]},{"id":20,"cells":[54,55,56,41,26,27]},{"id":21,"cells":[139,140,125,110,111]},{"id":22,"cells":[155,170,185,200,199,184,169,168]},{"id":23,"cells":[85,70,71,86]},{"id":24,"cells":[104,119,118,133]},{"id":25,"cells":[207,192,191,206,221,220]},{"id":26,"cells":[188,189,190,175,160,159]},{"id":27,"cells":[150,151,166,165]},{"id":28,"cells":[222,223,224]},{"id":29,"cells":[211,196,195,210]}],"blockers":[4194816,671088648,0,0,16777408,5,131104,1057792,268435456,4194304,0,67108864,0,0,163952,528385,268435712,36864,536870920,4096,1024,16779456,134217728,33556736,268501248,537133064,138428928,0,0,0],"metrics":{"count":30,"cells":167,"free":8,"depth":12,"edges":52,"turns":72}}'::jsonb),
(13,'{"arrows":[{"id":0,"cells":[20,35,50,51,66,65]},{"id":1,"cells":[178,177,162,147,146,161]},{"id":2,"cells":[54,69,84,83,82,81,96]},{"id":3,"cells":[89,88,87,72]},{"id":4,"cells":[205,206,207,192,193,208]},{"id":5,"cells":[182,183,184,199,214,213]},{"id":6,"cells":[198,197,196,195,180,181]},{"id":7,"cells":[187,186,201,200,215,216,217]},{"id":8,"cells":[45,46,47,48,33,34,19,4]},{"id":9,"cells":[137,122,123,108,107,106,91,76]},{"id":10,"cells":[67,52,53,38]},{"id":11,"cells":[14,13,12,27,28]},{"id":12,"cells":[224,209,194,179,164,149,148,163]},{"id":13,"cells":[152,151,136,121,120,105]},{"id":14,"cells":[41,26,11,10,25]},{"id":15,"cells":[133,132,117,102]},{"id":16,"cells":[73,58,57,42]},{"id":17,"cells":[212,211,210]},{"id":18,"cells":[90,75,60,61,62,63,64,49]},{"id":19,"cells":[221,220,219,204,189,188,203]},{"id":20,"cells":[15,0,1,16,17,18]},{"id":21,"cells":[169,168,167,166,165,150]},{"id":22,"cells":[191,176,175,190]},{"id":23,"cells":[40,39,24,23,8]},{"id":24,"cells":[6,7,22,37,36]},{"id":25,"cells":[32,31,30]},{"id":26,"cells":[100,85,70,55,56,71,86]},{"id":27,"cells":[125,110,109,94,79,78,77,92]},{"id":28,"cells":[131,130,145,144,129,128,113,114]},{"id":29,"cells":[98,97,112,127,142,157,156,155]}],"blockers":[262144,4718608,536871040,67584,0,131072,4722864,528384,0,34865408,8388608,0,18,34865408,348651536,67592,2048,0,256,0,25184513,34873600,524304,0,33554689,0,273154066,2237024,32768,2105344],"metrics":{"count":30,"cells":178,"free":7,"depth":12,"edges":69,"turns":71}}'::jsonb),
(14,'{"arrows":[{"id":0,"cells":[102,87,86,85,70,71,56,55]},{"id":1,"cells":[149,164,179,178,163]},{"id":2,"cells":[76,61,46,31,16,17]},{"id":3,"cells":[101,100,99,98,113,114]},{"id":4,"cells":[212,211,210]},{"id":5,"cells":[132,131,130,129,128,143,144]},{"id":6,"cells":[193,194,209,208,207,222,223]},{"id":7,"cells":[147,146,145,160,159,158,173,188]},{"id":8,"cells":[64,49,50,51,66]},{"id":9,"cells":[88,103,104,89]},{"id":10,"cells":[137,122,123,124,139,154,155]},{"id":11,"cells":[60,45,30,15,0]},{"id":12,"cells":[197,196,181,166,151,136,135,150]},{"id":13,"cells":[148,133,134,119]},{"id":14,"cells":[185,200,199,198,213,214]},{"id":15,"cells":[74,59,44,29]},{"id":16,"cells":[170,171,172,187,186]},{"id":17,"cells":[108,109,94,93,78,77,62]},{"id":18,"cells":[63,48,47,32,33,18]},{"id":19,"cells":[20,19,34,35,36,37,22]},{"id":20,"cells":[43,28,13,12,11]},{"id":21,"cells":[10,9,8]},{"id":22,"cells":[220,221,206,191,176,177,192]},{"id":23,"cells":[216,201,202,217,218,203,204,219]},{"id":24,"cells":[75,90,91,106,107,92]},{"id":25,"cells":[42,57,72,73,58]},{"id":26,"cells":[84,83,82,67,52]},{"id":27,"cells":[40,25,24,23,38,53]},{"id":28,"cells":[112,127,126,125]},{"id":29,"cells":[4,3,2,1]}],"blockers":[201591044,34611712,136085504,8192,0,8322,0,8388608,276889600,32768,130,0,16,33280,12582976,0,20480,537133060,536870912,0,538970112,536872960,64,0,537264132,1048576,524288,75497640,1024,2048],"metrics":{"count":30,"cells":171,"free":6,"depth":11,"edges":57,"turns":68}}'::jsonb),
(15,'{"arrows":[{"id":0,"cells":[41,42,57,72,71,86,101,102]},{"id":1,"cells":[40,25,26,27,12,11]},{"id":2,"cells":[61,60,45,30]},{"id":3,"cells":[176,177,192,207,222,223,224]},{"id":4,"cells":[126,127,128,143,142,157,158]},{"id":5,"cells":[122,107,108,109,124,123,138,139]},{"id":6,"cells":[70,69,68,83,98,99]},{"id":7,"cells":[173,172,171,156,141,140,155]},{"id":8,"cells":[162,147,148,149,164]},{"id":9,"cells":[43,28,29,44,59,74,73]},{"id":10,"cells":[56,55,54,53,38]},{"id":11,"cells":[1,0,15,16,31,32,17]},{"id":12,"cells":[88,89,104,119,134,133,132]},{"id":13,"cells":[161,160,159,174,189,190,205,206]},{"id":14,"cells":[221,220,219,218,203,204]},{"id":15,"cells":[210,211,196,181,180,165,150,151]},{"id":16,"cells":[170,185,186,201]},{"id":17,"cells":[2,3,18,33,34,19]},{"id":18,"cells":[78,77,92,91,76,75,90,105]},{"id":19,"cells":[215,200,199,214]},{"id":20,"cells":[183,198,213]},{"id":21,"cells":[112,113,114,129,144]},{"id":22,"cells":[97,96,81,82,67,52]},{"id":23,"cells":[66,65,50,49]},{"id":24,"cells":[135,136,137,152,153,168,169,184]},{"id":25,"cells":[166,167,182]},{"id":26,"cells":[37,22,23,8]},{"id":27,"cells":[36,35,20,21]},{"id":28,"cells":[46,47,48,63,62]},{"id":29,"cells":[163,178,179,194]}],"blockers":[4096,67241984,2048,0,536879360,2097552,4097,589824,536870920,281018437,67108864,131072,2097200,8,8200,553656720,0,0,16809984,0,0,24576,67108864,268435460,524288,0,0,67109378,4,8],"metrics":{"count":30,"cells":174,"free":7,"depth":10,"edges":51,"turns":79}}'::jsonb),
(16,'{"arrows":[{"id":0,"cells":[149,148,147,162,163]},{"id":1,"cells":[176,191,206,207,208,223]},{"id":2,"cells":[195,196,197,198,199,214,213]},{"id":3,"cells":[150,151,152,153,154,169,168]},{"id":4,"cells":[35,20,21,36,51,66,81,82]},{"id":5,"cells":[102,101,116,115]},{"id":6,"cells":[65,80,95,96,97,98]},{"id":7,"cells":[144,129,114,113,128,143,158,159]},{"id":8,"cells":[94,109,124,139,138,123,122]},{"id":9,"cells":[137,136,121,120]},{"id":10,"cells":[23,38,53,52,37]},{"id":11,"cells":[174,189,190,175,160,145,146,161]},{"id":12,"cells":[165,180,181,166,167,182]},{"id":13,"cells":[108,107,106,91]},{"id":14,"cells":[193,178,177,192]},{"id":15,"cells":[40,41,26,11,10,25,24]},{"id":16,"cells":[224,209,194,179]},{"id":17,"cells":[188,203,218,219,204,205]},{"id":18,"cells":[18,3,2]},{"id":19,"cells":[0,1,16,15]},{"id":20,"cells":[44,43,42,57,58]},{"id":21,"cells":[17,32,31,30,45,46]},{"id":22,"cells":[142,127,112,111]},{"id":23,"cells":[110,125,126,141,140]},{"id":24,"cells":[74,73,72,87,88,103]},{"id":25,"cells":[77,76,61,60,75,90,105]},{"id":26,"cells":[39,54,55,70,69,84,83,68]},{"id":27,"cells":[4,19,34,49,64,63,48,33]},{"id":28,"cells":[14,29,28,27]},{"id":29,"cells":[133,132,117,118]}],"blockers":[0,0,0,4096,83886080,46145920,16777248,2049,512,0,0,2,4,36175872,2,137102352,286261249,65538,524288,0,0,202376208,41951488,768,536887299,4620,1024,262144,137135120,0],"metrics":{"count":30,"cells":170,"free":8,"depth":9,"edges":61,"turns":71}}'::jsonb),
(17,'{"arrows":[{"id":0,"cells":[1,16,15,30,31,32]},{"id":1,"cells":[224,209,208,207,222]},{"id":2,"cells":[105,106,107,122,121]},{"id":3,"cells":[145,146,147,132]},{"id":4,"cells":[187,202,217]},{"id":5,"cells":[179,164,163,178,177,176]},{"id":6,"cells":[200,185,186,201,216,215]},{"id":7,"cells":[9,8,23,24,25,26]},{"id":8,"cells":[81,80,95,94,109,108]},{"id":9,"cells":[41,42,27,12,13]},{"id":10,"cells":[66,65,50,51,52,37]},{"id":11,"cells":[45,46,47,62,77,92,91]},{"id":12,"cells":[129,144,159,174,173,188,189]},{"id":13,"cells":[220,219,204,203]},{"id":14,"cells":[194,193,192,191,190,205,206]},{"id":15,"cells":[210,211,212,197,182]},{"id":16,"cells":[57,58,43,28,29,14]},{"id":17,"cells":[19,34,49,64,63,48]},{"id":18,"cells":[184,183,168,167]},{"id":19,"cells":[102,103,104,119]},{"id":20,"cells":[18,3,4,5,6,7]},{"id":21,"cells":[60,61,76,75]},{"id":22,"cells":[198,199,214,213]},{"id":23,"cells":[152,153,138,139,124,125,110]},{"id":24,"cells":[40,39,54,53,68,67]},{"id":25,"cells":[195,196,181,180]},{"id":26,"cells":[56,55,70,85,84,99,114,115]},{"id":27,"cells":[59,74,89,88,73,72]},{"id":28,"cells":[169,170,171,172,157,156]},{"id":29,"cells":[120,135,150,151,166,165]}],"blockers":[16975360,0,536870912,134808064,0,805572608,4227072,66048,4,65536,1048576,0,16384,37781584,2,8652805,0,1048576,536870912,16418,66176,0,32768,1049856,2231296,0,524288,86117376,545259520,0],"metrics":{"count":30,"cells":165,"free":7,"depth":12,"edges":58,"turns":71}}'::jsonb),
(18,'{"arrows":[{"id":0,"cells":[76,61,46,47,32,31]},{"id":1,"cells":[194,209,208,207,206,205,220,221]},{"id":2,"cells":[163,178,179,164]},{"id":3,"cells":[15,0,1,2]},{"id":4,"cells":[150,165,180,181,166]},{"id":5,"cells":[190,191,176,175]},{"id":6,"cells":[171,172,157,158,159,160,161,162]},{"id":7,"cells":[125,126,141,142,127,128]},{"id":8,"cells":[81,66,51,50,35,36,37,52]},{"id":9,"cells":[67,82,97,112,113]},{"id":10,"cells":[214,199,184,185,200]},{"id":11,"cells":[222,223,224]},{"id":12,"cells":[38,53,68,83]},{"id":13,"cells":[183,198,213,212]},{"id":14,"cells":[149,148,147,132,133]},{"id":15,"cells":[104,89,74,59]},{"id":16,"cells":[58,57,72,73,88,87,86,85]},{"id":17,"cells":[13,12,27,42,43,44,29]},{"id":18,"cells":[130,129,114,115]},{"id":19,"cells":[8,9,24,23,22,7]},{"id":20,"cells":[26,11,10,25,40,55,54,39]},{"id":21,"cells":[96,111,110,95,94,109]},{"id":22,"cells":[174,173,188,189,204,203,218,219]},{"id":23,"cells":[98,99,100,101,116,117]},{"id":24,"cells":[123,138,137,136,151,152,167]},{"id":25,"cells":[16,17,18,33,48,49]},{"id":26,"cells":[182,197,196,211]},{"id":27,"cells":[124,139,154,169]},{"id":28,"cells":[121,106,91,90,75,60,45]},{"id":29,"cells":[64,79,78,77,92,107,108]}],"blockers":[0,2048,180224,1703936,318767113,155189328,4,278528,704,8650752,0,0,12583616,67108864,0,131072,805311233,0,8388608,0,524288,134218752,2050,0,67117056,1151232,0,1024,8,10748416],"metrics":{"count":30,"cells":171,"free":8,"depth":9,"edges":57,"turns":70}}'::jsonb),
(19,'{"arrows":[{"id":0,"cells":[168,167,166]},{"id":1,"cells":[119,118,103,102,101,116]},{"id":2,"cells":[217,216,215,214,199,184,183]},{"id":3,"cells":[140,141,126,127,112,111,110,109]},{"id":4,"cells":[44,29,14]},{"id":5,"cells":[186,185,170,155,154,169]},{"id":6,"cells":[130,129,128,143,158,157,156,171]},{"id":7,"cells":[195,196,181,180]},{"id":8,"cells":[15,0,1,16,31,32,17,18]},{"id":9,"cells":[94,79,80,95,96,81,66,51]},{"id":10,"cells":[19,34,49,50,35,36,21]},{"id":11,"cells":[113,114,99,100]},{"id":12,"cells":[59,74,73,58,43,28]},{"id":13,"cells":[125,124,139]},{"id":14,"cells":[223,224,209,208,193,192,207]},{"id":15,"cells":[87,72,71,86,85,70,69,84]},{"id":16,"cells":[5,6,7,8,9,10]},{"id":17,"cells":[144,145,146,161,162,147,132,131]},{"id":18,"cells":[135,120,105,90,75]},{"id":19,"cells":[42,27,12,13]},{"id":20,"cells":[219,220,221,206,191,190,205,204]},{"id":21,"cells":[107,106,91,92,77,62,47,46]},{"id":22,"cells":[210,211,212,213,198,197]},{"id":23,"cells":[203,188,189,174,159,160]},{"id":24,"cells":[176,177,178,163,148,133,134,149]},{"id":25,"cells":[33,48,63,64]},{"id":26,"cells":[108,123,138,153,152]},{"id":27,"cells":[137,122,121,136]},{"id":28,"cells":[25,40,41,56,57]},{"id":29,"cells":[164,179,194]}],"blockers":[0,17956864,128,69468160,0,4,36,0,268964880,66560,65536,2,524288,36,0,9570368,524304,201597000,256,16,12583044,0,128,553779200,536887296,37376,0,4194433,4096,16384],"metrics":{"count":30,"cells":176,"free":6,"depth":14,"edges":55,"turns":74}}'::jsonb),
(20,'{"arrows":[{"id":0,"cells":[91,90,75,60]},{"id":1,"cells":[198,183,182,167,166]},{"id":2,"cells":[214,213,212]},{"id":3,"cells":[154,169,184,199,200,201,202]},{"id":4,"cells":[135,150,165,180]},{"id":5,"cells":[181,196,211,210]},{"id":6,"cells":[81,82,97,112,113,114,129,128]},{"id":7,"cells":[66,65,64,49]},{"id":8,"cells":[120,121,122,107,106]},{"id":9,"cells":[115,116,117,118,119]},{"id":10,"cells":[177,178,163,148,133,132,131,130]},{"id":11,"cells":[125,124,109,108,123]},{"id":12,"cells":[38,53,54,69,70,85,100,101]},{"id":13,"cells":[142,141,156,171,186,185,170]},{"id":14,"cells":[92,77,62,63,48]},{"id":15,"cells":[207,206,191,176]},{"id":16,"cells":[56,41,40,25,10,11,12]},{"id":17,"cells":[83,98,99,84]},{"id":18,"cells":[205,204,219,218,217,216,215]},{"id":19,"cells":[134,149,164,179,194,209,208,193]},{"id":20,"cells":[8,7,22,37,52,67]},{"id":21,"cells":[157,172,187,188,173,174,175]},{"id":22,"cells":[126,111,110,95,80]},{"id":23,"cells":[0,15,16,17,32,31]},{"id":24,"cells":[18,33,34,19]},{"id":25,"cells":[43,44,59,74,73,72,57,42]},{"id":26,"cells":[6,21,20,35,36,51,50]},{"id":27,"cells":[26,27,28,13]},{"id":28,"cells":[139,138,137,152,153,168]},{"id":29,"cells":[89,88,87,102,103]}],"blockers":[8388608,16,32,819200,32,0,4196608,16777216,0,0,4196672,268435462,536870912,71305344,16777216,134288896,134217728,4096,36,704644608,2367560,558080,67108992,0,0,134283264,16512,0,6,0],"metrics":{"count":30,"cells":170,"free":7,"depth":10,"edges":54,"turns":63}}'::jsonb),
(21,'{"arrows":[{"id":0,"cells":[12,13,14,29,28,43]},{"id":1,"cells":[123,124,109,94,79,80,95,110]},{"id":2,"cells":[31,16,17,32,33,48,47,46]},{"id":3,"cells":[224,223,222,207,208]},{"id":4,"cells":[103,118,117,116,101,86,87]},{"id":5,"cells":[96,81,82,97,112,127,126]},{"id":6,"cells":[135,150,151,152,167,166]},{"id":7,"cells":[143,142,141,156]},{"id":8,"cells":[0,1,2,3,4,19,18]},{"id":9,"cells":[200,199,198,197,212,211,210]},{"id":10,"cells":[120,121,122,137,136]},{"id":11,"cells":[85,70,55,40,41]},{"id":12,"cells":[191,206,205,220,221]},{"id":13,"cells":[174,175,176,177,178,179,194,193]},{"id":14,"cells":[60,61,62,63,64,65,50,49]},{"id":15,"cells":[72,73,88,89,104,119,134,133]},{"id":16,"cells":[105,106,107,92,93,78]},{"id":17,"cells":[22,37,38,39,24]},{"id":18,"cells":[34,35,36,51,52,67,66]},{"id":19,"cells":[25,26,27,42,57,58,59]},{"id":20,"cells":[164,163,148,149]},{"id":21,"cells":[125,140,155,154,139,138]},{"id":22,"cells":[129,130,115,100,99,98,83]},{"id":23,"cells":[160,159,158,173,172,157]},{"id":24,"cells":[162,147,132,131]},{"id":25,"cells":[184,169,170,185]},{"id":26,"cells":[168,183,182,181,180,195]},{"id":27,"cells":[21,20,5,6,7]},{"id":28,"cells":[204,203,188,187,202,201]},{"id":29,"cells":[219,218,217,216,215,214,213]}],"blockers":[1613848,572523008,0,0,32768,2098178,0,805306368,4,0,64,524289,8,369102848,4,23069730,16644,0,16384,0,0,1088,131072,134611104,6292514,536871424,512,1,67109376,512],"metrics":{"count":30,"cells":184,"free":7,"depth":11,"edges":56,"turns":74}}'::jsonb),
(22,'{"arrows":[{"id":0,"cells":[201,186,185,184,199]},{"id":1,"cells":[65,80,95]},{"id":2,"cells":[194,179,164,149,134,133,148]},{"id":3,"cells":[106,91,90,75]},{"id":4,"cells":[70,71,56,57]},{"id":5,"cells":[132,147,162,177,192]},{"id":6,"cells":[34,35,50,51,66,67,82]},{"id":7,"cells":[0,15,16,1,2,3]},{"id":8,"cells":[137,122,107,108,93,78,63,64]},{"id":9,"cells":[12,13,14]},{"id":10,"cells":[124,125,140,155,170]},{"id":11,"cells":[55,40,25,10,11]},{"id":12,"cells":[86,87,72,73,74,89,104]},{"id":13,"cells":[220,221,222]},{"id":14,"cells":[60,61,76,77,62,47,46]},{"id":15,"cells":[20,5,6,7]},{"id":16,"cells":[156,171,172,187,202,217,216]},{"id":17,"cells":[54,69,84,99,98,83,68]},{"id":18,"cells":[8,23,24,9]},{"id":19,"cells":[97,112,113,114,129,130,145]},{"id":20,"cells":[26,27,28,29,44]},{"id":21,"cells":[139,154,169,168,183,198,197,182]},{"id":22,"cells":[163,178,193,208]},{"id":23,"cells":[85,100,101,102,117]},{"id":24,"cells":[175,174,189,204,219,218]},{"id":25,"cells":[22,21,36,37,52,53,38]},{"id":26,"cells":[190,205,206,191,176]},{"id":27,"cells":[49,48,33,32,31]},{"id":28,"cells":[151,166,181,196,211,210,195]},{"id":29,"cells":[127,126,141,142,157,158,173]}],"blockers":[0,1025,4194304,16512,0,8192,537460736,297472,135250,0,1,512,4,0,0,264704,268435456,33816576,0,83894272,4100,134234496,0,8224,268500992,262144,9443344,0,16520,16777216],"metrics":{"count":30,"cells":167,"free":8,"depth":12,"edges":50,"turns":65}}'::jsonb),
(23,'{"arrows":[{"id":0,"cells":[85,86,87,102,117,118]},{"id":1,"cells":[188,203,218,219,220]},{"id":2,"cells":[17,2,3,18,19,4,5,20]},{"id":3,"cells":[37,52,51,36,35,34,33]},{"id":4,"cells":[88,89,74,59,58,73,72]},{"id":5,"cells":[192,207,222,223,224]},{"id":6,"cells":[213,212,211]},{"id":7,"cells":[60,75,76,91,92,77]},{"id":8,"cells":[208,193,194,209]},{"id":9,"cells":[170,155,156,171]},{"id":10,"cells":[21,6,7,22,23,8,9]},{"id":11,"cells":[112,97,82,67]},{"id":12,"cells":[0,15,16,1]},{"id":13,"cells":[10,11,12]},{"id":14,"cells":[191,176,177,178,163,162]},{"id":15,"cells":[68,53,38,39,24,25,26,41]},{"id":16,"cells":[48,63,62,47,46,45,30]},{"id":17,"cells":[125,126,141,142,143,128,129,130]},{"id":18,"cells":[116,131,146,161,160,159,158,173]},{"id":19,"cells":[148,133,134,149]},{"id":20,"cells":[189,204,205,206]},{"id":21,"cells":[152,137,122,121]},{"id":22,"cells":[216,201,186,187,172]},{"id":23,"cells":[79,94,93,108,107]},{"id":24,"cells":[123,138,139,154,153]},{"id":25,"cells":[43,42,57,56,55,70]},{"id":26,"cells":[150,135,136,151,166,167,168,183]},{"id":27,"cells":[54,69,84,99,100,101]},{"id":28,"cells":[65,80,95,110,109]},{"id":29,"cells":[197,198,199,184,185,200,215,214]}],"blockers":[0,32,805437960,65536,436308096,0,0,65540,32,4194304,8192,1032,0,0,86245888,169099265,4096,786432,2,288,288,0,134152,0,69206016,135659523,536870976,1,8388608,64],"metrics":{"count":30,"cells":170,"free":7,"depth":9,"edges":57,"turns":74}}'::jsonb),
(24,'{"arrows":[{"id":0,"cells":[53,38,39,40,41]},{"id":1,"cells":[155,140,139,124,109,108,93,78]},{"id":2,"cells":[112,113,114,115]},{"id":3,"cells":[209,208,223,222,221,206,205]},{"id":4,"cells":[174,159,158,173,172,187,202,201]},{"id":5,"cells":[121,106,105,90,75,60]},{"id":6,"cells":[102,103,88,87,86,101,116,117]},{"id":7,"cells":[31,30,45,46,61,62,47]},{"id":8,"cells":[122,123,138,153,168,169,154]},{"id":9,"cells":[148,149,134,133,118,119,104,89]},{"id":10,"cells":[58,73,74,59,44]},{"id":11,"cells":[210,195,180]},{"id":12,"cells":[34,19,18,17]},{"id":13,"cells":[12,13,14]},{"id":14,"cells":[151,166,181,182,197]},{"id":15,"cells":[111,110,95,94]},{"id":16,"cells":[35,20,5,4,3]},{"id":17,"cells":[160,175,176,191,190,189,204]},{"id":18,"cells":[157,156,171,170,185]},{"id":19,"cells":[68,83,82,97,96,81]},{"id":20,"cells":[48,49,64,79,80,65,50]},{"id":21,"cells":[142,143,128,129,144,145,130]},{"id":22,"cells":[6,21,36,51,66,67,52,37]},{"id":23,"cells":[100,85,70,55,56,71]},{"id":24,"cells":[207,192,177,162,147,146,161]},{"id":25,"cells":[199,184,183,198,213,212,211]},{"id":26,"cells":[2,1,0]},{"id":27,"cells":[24,9,10,11,26]},{"id":28,"cells":[7,22,23,8]},{"id":29,"cells":[28,27,42,43]}],"blockers":[536871936,1118208,576,33703952,33572864,67108992,512,67112960,1150978,9216,8192,67109024,0,0,33554432,34,67108864,0,0,4194304,65536,142606341,268435456,16908360,131080,2048,0,25296969,0,1024],"metrics":{"count":30,"cells":173,"free":6,"depth":12,"edges":56,"turns":75}}'::jsonb),
(25,'{"arrows":[{"id":0,"cells":[125,110,95,94,79,64]},{"id":1,"cells":[80,81,96,97,98,113,114,129]},{"id":2,"cells":[51,52,53,38,23,8,9,10]},{"id":3,"cells":[116,101,86,87,88,103]},{"id":4,"cells":[69,70,55,56]},{"id":5,"cells":[121,120,105,90,75,60,45]},{"id":6,"cells":[85,84,83,82,67,68]},{"id":7,"cells":[213,212,211]},{"id":8,"cells":[172,171,170,169]},{"id":9,"cells":[191,190,205,204,189,174,175]},{"id":10,"cells":[185,186,201,216,217,202]},{"id":11,"cells":[148,147,162,161,176,177,178]},{"id":12,"cells":[193,194,209,208,207,222,221]},{"id":13,"cells":[35,34,33,18,19,20]},{"id":14,"cells":[126,141,142,157,158,173]},{"id":15,"cells":[43,44,29,28,27,26,11,12]},{"id":16,"cells":[37,22,7,6]},{"id":17,"cells":[17,16,31,30,15,0]},{"id":18,"cells":[66,65,50,49]},{"id":19,"cells":[198,199,200,215,214]},{"id":20,"cells":[152,137,122,107,108,109]},{"id":21,"cells":[140,139,124,123,138,153,168]},{"id":22,"cells":[187,188,203]},{"id":23,"cells":[210,195,196,197,182,181]},{"id":24,"cells":[165,150,135,136,151,166]},{"id":25,"cells":[145,146,131,132]},{"id":26,"cells":[111,112,127,128,143]},{"id":27,"cells":[42,57,72,73]},{"id":28,"cells":[5,4,3,2,1]},{"id":29,"cells":[179,164,149,134,133,118,119]}],"blockers":[268705792,512,32768,536877056,134217728,131072,134217744,8388608,18874368,536872960,71385414,536870912,8914048,98308,4194304,0,268566528,0,32,8388736,603979787,524416,0,0,8388736,536870912,4210688,0,131072,0],"metrics":{"count":30,"cells":171,"free":6,"depth":9,"edges":52,"turns":68}}'::jsonb),
(26,'{"arrows":[{"id":0,"cells":[80,79,94,93]},{"id":1,"cells":[177,162,163,178,179,194]},{"id":2,"cells":[201,200,185,170,155,140]},{"id":3,"cells":[141,156,171,172,187]},{"id":4,"cells":[73,72,57,56,41,40,25,26]},{"id":5,"cells":[193,208,209]},{"id":6,"cells":[97,96,95]},{"id":7,"cells":[151,136,137,152,153]},{"id":8,"cells":[199,198,197,212,211,210,195]},{"id":9,"cells":[43,28,29,44,59,74]},{"id":10,"cells":[148,147,132,131,146,161,176]},{"id":11,"cells":[109,110,111,126,127,142]},{"id":12,"cells":[10,11,12]},{"id":13,"cells":[20,21,6,7,8,9]},{"id":14,"cells":[90,91,92,107,106]},{"id":15,"cells":[66,67,68,53,38,23,22]},{"id":16,"cells":[24,39,54,69,70,55]},{"id":17,"cells":[168,169,154,139,124,123]},{"id":18,"cells":[64,65,50,51,52,37]},{"id":19,"cells":[61,62,63,48,49,34,35,36]},{"id":20,"cells":[101,102,103,118,133,134,149,164]},{"id":21,"cells":[205,206,191,192,207,222,221,220]},{"id":22,"cells":[128,143,158,173,188,189]},{"id":23,"cells":[5,4,19,18]},{"id":24,"cells":[218,219,204,203]},{"id":25,"cells":[46,47,32,17,2,1]},{"id":26,"cells":[145,130,115,100,99,84,85]},{"id":27,"cells":[81,82,83,98,113,112]},{"id":28,"cells":[16,31,30,15]},{"id":29,"cells":[45,60,75,76,77,78]}],"blockers":[16384,32,9185345,0,512,0,16385,5374990,805322752,1048610,2097152,8,0,4096,0,310386688,4112,0,40960,360976,34,16777472,2097186,301989888,260,0,0,18432,0,201326593],"metrics":{"count":30,"cells":172,"free":8,"depth":12,"edges":57,"turns":69}}'::jsonb),
(27,'{"arrows":[{"id":0,"cells":[99,100,101,102,117]},{"id":1,"cells":[199,198,197,212,213,214,215]},{"id":2,"cells":[111,112,127,126,125,124,123]},{"id":3,"cells":[179,194,209,208,193]},{"id":4,"cells":[38,37,52,67,68,83,98,97]},{"id":5,"cells":[32,31,46,47,48,63,78]},{"id":6,"cells":[57,56,71,70,69,84,85]},{"id":7,"cells":[74,59,44,29,28,43,42,41]},{"id":8,"cells":[152,167,168,169,170,171,156]},{"id":9,"cells":[201,186,187,202]},{"id":10,"cells":[220,219,204,203,188]},{"id":11,"cells":[86,87,88]},{"id":12,"cells":[45,30,15]},{"id":13,"cells":[22,23,24,39,54,55,40]},{"id":14,"cells":[192,177,176,161,162]},{"id":15,"cells":[139,140,155,154]},{"id":16,"cells":[66,51,36,21,6,7,8,9]},{"id":17,"cells":[207,206,191,190,189,174,175]},{"id":18,"cells":[153,138,137,136,135,150,151,166]},{"id":19,"cells":[16,1,0]},{"id":20,"cells":[141,142,143,128,113]},{"id":21,"cells":[80,81,96,95,110,109,108]},{"id":22,"cells":[27,26,25,10,11]},{"id":23,"cells":[178,163,164]},{"id":24,"cells":[93,92,77,62,61,76,75,60]},{"id":25,"cells":[146,131,132,133]},{"id":26,"cells":[184,183,182,181,196,195,210,211]},{"id":27,"cells":[17,18,33,34,35,20,5,4]},{"id":28,"cells":[105,90,91,106,107,122,121]},{"id":29,"cells":[159,144,145,130,129,114,115,116]}],"blockers":[33701888,1024,268435456,41945216,287309824,86245638,2048,134295600,3211268,0,1122320,0,524288,4194304,8388608,262400,4194304,8405000,67108864,0,73744,268435456,0,0,528384,0,1026,524288,0,1],"metrics":{"count":30,"cells":181,"free":7,"depth":15,"edges":54,"turns":78}}'::jsonb),
(28,'{"arrows":[{"id":0,"cells":[60,45,46,31,30]},{"id":1,"cells":[170,155,140,141,126,127]},{"id":2,"cells":[199,198,213,212]},{"id":3,"cells":[135,136,151,150,165,166,167,168]},{"id":4,"cells":[158,143,142,157,156]},{"id":5,"cells":[97,98,99,100,101]},{"id":6,"cells":[20,5,4,3,18,33,32]},{"id":7,"cells":[82,67,52,37,36,51]},{"id":8,"cells":[66,81,80,65,50,49]},{"id":9,"cells":[133,132,131,130,145,146]},{"id":10,"cells":[210,195,180,181,196]},{"id":11,"cells":[22,21,6,7,8,23,38,39]},{"id":12,"cells":[186,185,184,169,154]},{"id":13,"cells":[12,11,26]},{"id":14,"cells":[108,109,110,95,96]},{"id":15,"cells":[139,138,153,152,137,122,123]},{"id":16,"cells":[117,116,115,114,113,112,111]},{"id":17,"cells":[15,16,17,2,1]},{"id":18,"cells":[224,223,222,221,220,219,204,205]},{"id":19,"cells":[202,201,200,215,216]},{"id":20,"cells":[27,28,29,14,13]},{"id":21,"cells":[209,194,193,178,163,164]},{"id":22,"cells":[94,79,78,93,92,77,62,47]},{"id":23,"cells":[189,190,175,176]},{"id":24,"cells":[171,172,173,188]},{"id":25,"cells":[91,90,75,76,61]},{"id":26,"cells":[59,58,43,42,57,72,87,88]},{"id":27,"cells":[162,177,192,207,208]},{"id":28,"cells":[56,55,54,53,68,69]},{"id":29,"cells":[107,106,121,120,105]}],"blockers":[0,512,1024,161484802,36874,0,1,17387794,4194305,0,0,67108864,4243776,277152288,32,514,536887296,0,136314880,262144,141376,0,131136,136314880,0,131073,0,2097152,67108864,33685505],"metrics":{"count":30,"cells":172,"free":8,"depth":8,"edges":58,"turns":70}}'::jsonb),
(29,'{"arrows":[{"id":0,"cells":[222,223,208,209,194,193,192,177]},{"id":1,"cells":[45,30,15]},{"id":2,"cells":[5,6,21,22]},{"id":3,"cells":[91,106,121,136,135,150,165]},{"id":4,"cells":[180,195,210]},{"id":5,"cells":[10,9,8,7]},{"id":6,"cells":[197,196,181,166,167,168,153,152]},{"id":7,"cells":[4,19,20,35,50,49,48]},{"id":8,"cells":[201,186,185,200]},{"id":9,"cells":[70,85,84,99,114,115,116]},{"id":10,"cells":[159,174,189]},{"id":11,"cells":[145,160,161,146,147,132]},{"id":12,"cells":[126,141,156,171]},{"id":13,"cells":[125,110,111,112,97,96]},{"id":14,"cells":[11,12,13]},{"id":15,"cells":[42,57,56,71,72,73,58]},{"id":16,"cells":[81,66,51,52,53]},{"id":17,"cells":[175,190,191,206]},{"id":18,"cells":[169,154,155,170]},{"id":19,"cells":[69,68,83,98,113,128,129,144]},{"id":20,"cells":[215,216,217,218,203,204,219]},{"id":21,"cells":[107,92,93,78,79,94]},{"id":22,"cells":[28,43,44,29]},{"id":23,"cells":[158,173,172,157,142,127]},{"id":24,"cells":[214,213,212,211]},{"id":25,"cells":[1,16,31,46,61,76,75,60]},{"id":26,"cells":[162,163,148,133,118,117,102,87]},{"id":27,"cells":[40,25,26,27]},{"id":28,"cells":[59,74,89,104,119,134]},{"id":29,"cells":[2,3,18,33,32,47,62,77]}],"blockers":[201377792,0,138412032,16,0,570425476,8,570425346,1048576,335544320,1048576,201375744,1048832,2097160,0,4210688,268468224,0,1048832,1049600,0,17039360,0,73764,16,2,134266880,4194304,1,18874432],"metrics":{"count":30,"cells":166,"free":6,"depth":8,"edges":52,"turns":60}}'::jsonb),
(30,'{"arrows":[{"id":0,"cells":[4,19,20,5]},{"id":1,"cells":[90,75,60,45,30]},{"id":2,"cells":[198,197,196,211,210,195]},{"id":3,"cells":[193,194,209,208,223]},{"id":4,"cells":[80,79,78,63,64,49]},{"id":5,"cells":[7,22,23,38,37,36,21]},{"id":6,"cells":[65,50,35]},{"id":7,"cells":[33,48,47,62,61,76,91]},{"id":8,"cells":[140,155,156,171]},{"id":9,"cells":[150,151,136,135]},{"id":10,"cells":[137,122,121,120,105]},{"id":11,"cells":[175,174,173,188]},{"id":12,"cells":[180,181,182,183,168,153,152]},{"id":13,"cells":[158,159,160,145,146,147]},{"id":14,"cells":[202,217,216,215]},{"id":15,"cells":[54,55,40,41,42,43,44,29]},{"id":16,"cells":[163,148,149,164,179]},{"id":17,"cells":[3,2,1,16,17,32,31,46]},{"id":18,"cells":[212,213,214,199,184]},{"id":19,"cells":[88,103,102,117,118,119,134,133]},{"id":20,"cells":[53,52,67,66,51]},{"id":21,"cells":[200,201,186,185]},{"id":22,"cells":[109,110,95,96,97,82,83,68]},{"id":23,"cells":[192,177,176,161,162]},{"id":24,"cells":[127,128,129,144]},{"id":25,"cells":[56,57,72,73,74,59]},{"id":26,"cells":[100,101,86,71]},{"id":27,"cells":[98,99,114,113,112,111,126,141]},{"id":28,"cells":[39,24,25,10,11,12,27]},{"id":29,"cells":[190,205,206,221,222]}],"blockers":[0,0,5634,0,1,0,1,5636,2113536,0,2,0,512,65536,262148,0,8,5764,4194321,150995968,32,266240,1048608,65536,10240,32768,302022656,2113792,579379200,8],"metrics":{"count":30,"cells":167,"free":7,"depth":10,"edges":51,"turns":75}}'::jsonb),
(31,'{"arrows":[{"id":0,"cells":[92,93,108,107]},{"id":1,"cells":[65,80,95,110,109]},{"id":2,"cells":[12,13,14]},{"id":3,"cells":[21,36,35,50,49]},{"id":4,"cells":[24,25,26,11,10,9]},{"id":5,"cells":[15,30,45,46,31]},{"id":6,"cells":[143,158,157,142,127,112,111]},{"id":7,"cells":[208,193,178,177]},{"id":8,"cells":[171,186,187,172]},{"id":9,"cells":[90,91,76,75,60]},{"id":10,"cells":[128,113,98,99,100,101,102,87]},{"id":11,"cells":[192,207,222,223]},{"id":12,"cells":[62,77,78,63,64]},{"id":13,"cells":[170,155,154,139,138]},{"id":14,"cells":[116,131,132,147,162]},{"id":15,"cells":[52,67,66,51]},{"id":16,"cells":[32,17,2,3,4,19]},{"id":17,"cells":[159,174,173,188,189,190,175]},{"id":18,"cells":[81,82,83,68,53,38]},{"id":19,"cells":[8,23,22,7]},{"id":20,"cells":[152,167,166,181,196,211,210]},{"id":21,"cells":[191,206,205,204,219,220]},{"id":22,"cells":[125,124,123,122,121,120,135]},{"id":23,"cells":[56,57,42,27,28]},{"id":24,"cells":[114,129,130,145,160,161,176]},{"id":25,"cells":[40,55,70,69,84,85,86]},{"id":26,"cells":[148,163,164,179,194,209,224]},{"id":27,"cells":[199,184,169,168]},{"id":28,"cells":[89,104,119,118,103,88,73]},{"id":29,"cells":[74,59,58,43,44,29]}],"blockers":[0,1,0,32,589824,0,3,152183040,819264,32,8388612,67108864,839155714,4194304,2176,8,138424330,50332688,524288,0,0,67110912,1048576,536870912,2097152,268436480,0,1048576,545259524,4],"metrics":{"count":30,"cells":165,"free":6,"depth":11,"edges":53,"turns":66}}'::jsonb),
(32,'{"arrows":[{"id":0,"cells":[73,72,57,56,55,40,39]},{"id":1,"cells":[37,36,35,20,5,4]},{"id":2,"cells":[191,206,205,204,219,220]},{"id":3,"cells":[148,163,178,193,194,179,164,149]},{"id":4,"cells":[128,113,114,129,130,145,144]},{"id":5,"cells":[221,222,223]},{"id":6,"cells":[188,203,218,217]},{"id":7,"cells":[158,173,174,189,190]},{"id":8,"cells":[181,196,211,210]},{"id":9,"cells":[89,74,59,58,43,44,29]},{"id":10,"cells":[168,183,184,185,170,171,186,187]},{"id":11,"cells":[34,33,18,19]},{"id":12,"cells":[94,79,80,95,110,111,112,127]},{"id":13,"cells":[30,45,46,47,62,61]},{"id":14,"cells":[151,166,167,182,197]},{"id":15,"cells":[27,28,13,14]},{"id":16,"cells":[123,122,121,136,137,152]},{"id":17,"cells":[66,67,82,97,98,83,68]},{"id":18,"cells":[85,100,115,116,101,102]},{"id":19,"cells":[200,201,216,215,214,199,198]},{"id":20,"cells":[26,25,10,11,12]},{"id":21,"cells":[65,50,49,64,63]},{"id":22,"cells":[131,146,147,132,117,118]},{"id":23,"cells":[207,192,177,162]},{"id":24,"cells":[69,54,53,52,51]},{"id":25,"cells":[208,209,224]},{"id":26,"cells":[120,135,150,165]},{"id":27,"cells":[107,106,91,90,75,76,77,78]},{"id":28,"cells":[38,23,22,7,8]},{"id":29,"cells":[15,0,1,2,17,32,31]}],"blockers":[805316610,536870912,33554464,33280,67174400,33554432,524544,8388620,0,32768,8388812,269517314,1088,0,0,0,16384,285212672,0,16640,32768,8192,0,5537793,2105344,0,256,397824,1081344,8192],"metrics":{"count":30,"cells":170,"free":7,"depth":10,"edges":53,"turns":76}}'::jsonb),
(33,'{"arrows":[{"id":0,"cells":[119,118,117,116,115,100,101]},{"id":1,"cells":[50,65,64,63,48,47,46]},{"id":2,"cells":[138,123,122,107,106,91,92,77]},{"id":3,"cells":[60,61,76,75,90,105,120]},{"id":4,"cells":[95,96,97,98,99,114]},{"id":5,"cells":[73,72,71,86,87,102,103]},{"id":6,"cells":[40,39,38,23,22]},{"id":7,"cells":[5,6,7,8,9,10,25,24]},{"id":8,"cells":[189,188,203,218]},{"id":9,"cells":[153,154,139,140,155,156,157]},{"id":10,"cells":[190,191,192,193,178,179,194,209]},{"id":11,"cells":[49,34,33,32,31,16,15,30]},{"id":12,"cells":[56,41,42,27,26,11,12,13]},{"id":13,"cells":[201,202,217,216]},{"id":14,"cells":[0,1,2,3,18,17]},{"id":15,"cells":[196,181,180,195]},{"id":16,"cells":[215,200,199,198,183,182,197]},{"id":17,"cells":[184,169,170,185,186,171]},{"id":18,"cells":[104,89,74,59,58,43]},{"id":19,"cells":[220,219,204,205,206,207,208]},{"id":20,"cells":[134,133,148,147,132]},{"id":21,"cells":[214,213,212]},{"id":22,"cells":[129,130,145,160,175,176,177,162]},{"id":23,"cells":[111,112,127,142,143,158]},{"id":24,"cells":[21,20,19,4]},{"id":25,"cells":[121,136,151,150,165]},{"id":26,"cells":[137,152,167,168]},{"id":27,"cells":[80,81,82,67,66,51]},{"id":28,"cells":[174,173,172,187]},{"id":29,"cells":[141,126,125,110,109,108]}],"blockers":[262176,0,18434,33587200,273154304,262144,16795648,16795712,0,12582912,0,33587208,0,2162688,2048,0,2097152,696255120,4096,1024,4129,0,1052705,268435712,0,32768,272761856,16777344,8192,12],"metrics":{"count":30,"cells":181,"free":7,"depth":10,"edges":56,"turns":78}}'::jsonb),
(34,'{"arrows":[{"id":0,"cells":[189,174,175,160,145,146,147]},{"id":1,"cells":[115,114,99,98,113,112]},{"id":2,"cells":[85,84,83,68,69,70]},{"id":3,"cells":[20,5,4,19,34,49,48,33]},{"id":4,"cells":[154,155,170,185,200,215,214,213]},{"id":5,"cells":[218,219,220,221,222]},{"id":6,"cells":[82,97,96,95,80,81,66]},{"id":7,"cells":[204,203,188,187,202,201,216,217]},{"id":8,"cells":[88,87,86,71,72,57,42,43]},{"id":9,"cells":[3,18,17,2]},{"id":10,"cells":[196,181,182,167,152,153,168]},{"id":11,"cells":[209,194,179,178]},{"id":12,"cells":[176,191,206,205,190]},{"id":13,"cells":[37,38,23,22,21,6]},{"id":14,"cells":[56,55,40,39,24,9,8,7]},{"id":15,"cells":[161,162,177,192,207,208,223,224]},{"id":16,"cells":[74,73,58,59,44]},{"id":17,"cells":[45,60,61,62,47,32]},{"id":18,"cells":[121,120,105,90,91,76,75]},{"id":19,"cells":[149,134,133,132,131,116,101,102]},{"id":20,"cells":[0,15,30,31,46]},{"id":21,"cells":[106,107,108,123,122]},{"id":22,"cells":[35,50,65,64,63]},{"id":23,"cells":[111,126,127,142,157,156,171,186]},{"id":24,"cells":[136,135,150,165]},{"id":25,"cells":[198,197,212,211]},{"id":26,"cells":[13,12,11,10]},{"id":27,"cells":[67,52,51,36]},{"id":28,"cells":[172,173,158,143,144]},{"id":29,"cells":[77,92,93,94,79]}],"blockers":[524288,10747904,65792,512,33554432,32768,134225920,32800,65536,0,33554448,293639185,67125255,0,1057288,0,0,512,0,0,52823040,262144,131072,128,0,0,1073672,8192,524289,4194312],"metrics":{"count":30,"cells":180,"free":8,"depth":8,"edges":53,"turns":79}}'::jsonb),
(35,'{"arrows":[{"id":0,"cells":[73,88,103,118,117,102,101,100]},{"id":1,"cells":[174,189,190,191,206,221,222]},{"id":2,"cells":[214,215,200,185,186]},{"id":3,"cells":[114,99,84,69,54]},{"id":4,"cells":[150,151,152,137,136]},{"id":5,"cells":[25,24,39,38,23]},{"id":6,"cells":[94,95,96,81,66,65]},{"id":7,"cells":[169,154,153]},{"id":8,"cells":[204,205,220,219,218]},{"id":9,"cells":[76,77,92,93,108,107]},{"id":10,"cells":[142,157,156,171,172,187,188,173]},{"id":11,"cells":[20,5,4]},{"id":12,"cells":[91,90,75,60]},{"id":13,"cells":[110,125,140,155,170]},{"id":14,"cells":[62,47,32,33,48,49,50,35]},{"id":15,"cells":[211,210,195,196,181,180,165]},{"id":16,"cells":[199,184,183,182,167,168]},{"id":17,"cells":[46,31,16,17,18,19,34]},{"id":18,"cells":[224,209,194,193,208]},{"id":19,"cells":[163,162,147,132]},{"id":20,"cells":[144,159,160,175]},{"id":21,"cells":[3,2,1,0]},{"id":22,"cells":[22,21,36,37,52,53]},{"id":23,"cells":[128,129,130,145,146,161,176]},{"id":24,"cells":[112,113,98,83,82]},{"id":25,"cells":[45,30,15]},{"id":26,"cells":[207,192,177,178,179]},{"id":27,"cells":[14,29,44,43,42,41,40]},{"id":28,"cells":[109,124,139,138,123,122,121]},{"id":29,"cells":[87,72,57,56,71]}],"blockers":[16781896,262144,67372034,32,0,0,20480,16,32772,0,29360160,2097152,35651584,4,2048,35655696,76555394,268517572,0,671088641,258,0,536870920,2,4672,2097152,0,37896224,0,8388611],"metrics":{"count":30,"cells":165,"free":7,"depth":16,"edges":62,"turns":65}}'::jsonb),
(36,'{"arrows":[{"id":0,"cells":[135,150,165,180,195]},{"id":1,"cells":[191,192,193]},{"id":2,"cells":[170,185,200,215,214,213]},{"id":3,"cells":[91,92,77,76,61,60,45]},{"id":4,"cells":[199,184,169,168,153,154]},{"id":5,"cells":[37,52,67,82,81,66,65]},{"id":6,"cells":[212,197,182,181,166,167,152,151]},{"id":7,"cells":[162,163,178,179]},{"id":8,"cells":[100,101,102,87,72,73,58,59]},{"id":9,"cells":[97,96,111,112,113,98,99]},{"id":10,"cells":[122,137,138,139,140,155,156,171]},{"id":11,"cells":[196,211,210]},{"id":12,"cells":[69,70,55,56]},{"id":13,"cells":[86,85,84,83,68,53,54]},{"id":14,"cells":[105,106,107,108,109,124,123]},{"id":15,"cells":[27,42,41,40]},{"id":16,"cells":[147,132,117,118,119,134]},{"id":17,"cells":[62,47,48,63]},{"id":18,"cells":[6,5,4,19,18]},{"id":19,"cells":[13,28,43,44,29]},{"id":20,"cells":[209,208,207,206,221,222]},{"id":21,"cells":[116,131,130,145,144,159]},{"id":22,"cells":[160,175,190,205,220,219,218]},{"id":23,"cells":[1,0,15,30,31,32,17]},{"id":24,"cells":[104,103,88,89,74]},{"id":25,"cells":[133,148,149,164]},{"id":26,"cells":[24,39,38,23,22]},{"id":27,"cells":[189,188,203,202,217,216]},{"id":28,"cells":[146,161,176,177]},{"id":29,"cells":[142,157,158,173,172,187,186,201]}],"blockers":[2048,0,2112,8388608,845153408,131080,1,0,0,16777472,671088640,0,256,4352,1024,75497504,34603136,17428,8388608,0,0,138412032,134219844,0,524544,1048704,8650752,2116,128,134217728],"metrics":{"count":30,"cells":172,"free":7,"depth":11,"edges":50,"turns":76}}'::jsonb),
(37,'{"arrows":[{"id":0,"cells":[122,121,106,105,90,75,76,61]},{"id":1,"cells":[35,20,5,6,21]},{"id":2,"cells":[123,124,139,138]},{"id":3,"cells":[56,55,54,39,40]},{"id":4,"cells":[53,52,51,50,65,64,49]},{"id":5,"cells":[99,100,85,86,87,72]},{"id":6,"cells":[11,26,25,24]},{"id":7,"cells":[102,117,132,133,148,147,162]},{"id":8,"cells":[159,174,175,176,177]},{"id":9,"cells":[89,104,119,134,149,164,179,194]},{"id":10,"cells":[80,95,110,125,140,155,170,169]},{"id":11,"cells":[16,31,32,33,48,47]},{"id":12,"cells":[120,135,136,137,152,151]},{"id":13,"cells":[114,113,112,127,142,157]},{"id":14,"cells":[41,42,27]},{"id":15,"cells":[184,185,186,201,202,217]},{"id":16,"cells":[37,38,23,8,7]},{"id":17,"cells":[165,166,167,182,197]},{"id":18,"cells":[183,198,213,212]},{"id":19,"cells":[126,141,156]},{"id":20,"cells":[0,1,2,3,18,17]},{"id":21,"cells":[101,116,131,146,161,160,145]},{"id":22,"cells":[193,208,223,222,221,220,219,204]},{"id":23,"cells":[111,96,81,82]},{"id":24,"cells":[12,13,14]},{"id":25,"cells":[91,92,107,108]},{"id":26,"cells":[218,203,188,187,172,173]},{"id":27,"cells":[158,143,144,129,130,115]},{"id":28,"cells":[210,195,180,181,196]},{"id":29,"cells":[73,58,43,44,29,28]}],"blockers":[1050624,8945680,4096,536887296,0,16793600,1116162,4194560,512,0,131072,0,0,67141632,16777216,0,1048578,262144,268435456,32768,2048,134217832,134226280,544,0,144713344,768,104,0,1132610],"metrics":{"count":30,"cells":166,"free":7,"depth":13,"edges":58,"turns":60}}'::jsonb),
(38,'{"arrows":[{"id":0,"cells":[41,40,39,24,9,8,23]},{"id":1,"cells":[126,111,96,81,66,67,82]},{"id":2,"cells":[20,19,4,3,2,1]},{"id":3,"cells":[213,214,215,216]},{"id":4,"cells":[74,89,88,87,102,103]},{"id":5,"cells":[113,114,115,116]},{"id":6,"cells":[47,32,17,16]},{"id":7,"cells":[117,132,131,146,147]},{"id":8,"cells":[12,13,28,43,44,29]},{"id":9,"cells":[153,138,137,136,151]},{"id":10,"cells":[172,157,156,141,140,139]},{"id":11,"cells":[34,49,48,63,78]},{"id":12,"cells":[223,222,207,206,205,190,189,174]},{"id":13,"cells":[177,192,191,176,161,162]},{"id":14,"cells":[224,209,208,193,178]},{"id":15,"cells":[38,53,54,55,56,57,58]},{"id":16,"cells":[60,75,90,105,106,91]},{"id":17,"cells":[173,188,203]},{"id":18,"cells":[79,64,65,50,35]},{"id":19,"cells":[42,27,26,25,10,11]},{"id":20,"cells":[104,119,118,133,134]},{"id":21,"cells":[181,166,165,150,135]},{"id":22,"cells":[125,110,109,108,107,92,77,62]},{"id":23,"cells":[202,201,200,199,184,169,170,171]},{"id":24,"cells":[93,94,95,80]},{"id":25,"cells":[129,130,145,144,159,160]},{"id":26,"cells":[98,83,68,69,70,71]},{"id":27,"cells":[7,22,21,6,5]},{"id":28,"cells":[31,46,45,30,15]},{"id":29,"cells":[112,127,128,143,158]}],"blockers":[604143648,545260544,0,20480,1048576,1048704,268435456,0,0,2097152,2097664,20972040,100696097,0,1081616,0,268435524,0,134217732,256,0,268500992,68,160768,134479876,8192,16,4,0,131072],"metrics":{"count":30,"cells":168,"free":8,"depth":8,"edges":52,"turns":64}}'::jsonb),
(39,'{"arrows":[{"id":0,"cells":[142,127,126,125,110,109,108,123]},{"id":1,"cells":[172,187,186,171,156,141,140,139]},{"id":2,"cells":[205,206,191,192]},{"id":3,"cells":[180,195,210]},{"id":4,"cells":[17,32,47,46]},{"id":5,"cells":[215,214,199,198,197]},{"id":6,"cells":[72,87,102,117,118,103]},{"id":7,"cells":[39,40,41,42,57,58]},{"id":8,"cells":[137,138,153,154,155,170]},{"id":9,"cells":[59,74,73,88,89]},{"id":10,"cells":[2,1,0,15,16]},{"id":11,"cells":[77,62,63,78,93,94,79]},{"id":12,"cells":[179,194,209,208,193]},{"id":13,"cells":[37,38,23,24,25,10,11]},{"id":14,"cells":[101,86,85,70,55,56]},{"id":15,"cells":[182,167,166,181,196]},{"id":16,"cells":[157,158,159,174]},{"id":17,"cells":[213,212,211]},{"id":18,"cells":[183,168,169,184,185,200,201,202]},{"id":19,"cells":[218,203,204,219,220,221]},{"id":20,"cells":[115,116,131,132]},{"id":21,"cells":[190,175,160,161,162,147,146]},{"id":22,"cells":[76,91,106,121,120,105,90]},{"id":23,"cells":[152,151,136,135,150,165]},{"id":24,"cells":[50,49,64,65,66,51,52]},{"id":25,"cells":[128,129,130,145,144]},{"id":26,"cells":[27,12,13,28,43,44,29]},{"id":27,"cells":[19,18,3,4]},{"id":28,"cells":[35,36,21,6,7,8]},{"id":29,"cells":[112,111,96,95]}],"blockers":[393504,8388864,4096,0,0,32776,67109504,512,262176,0,469770256,150994944,67109568,67108864,640,131072,524288,8,528388,0,0,41943299,1024,8,17024,8388867,0,335552512,67117056,4196352],"metrics":{"count":30,"cells":168,"free":6,"depth":10,"edges":56,"turns":74}}'::jsonb),
(40,'{"arrows":[{"id":0,"cells":[39,40,55,56]},{"id":1,"cells":[165,180,195,210]},{"id":2,"cells":[99,84,69,70]},{"id":3,"cells":[167,166,181,182,197,212,211]},{"id":4,"cells":[126,127,128,143,144,129]},{"id":5,"cells":[160,159,158,173,172,171,186,185]},{"id":6,"cells":[0,1,2,3,4]},{"id":7,"cells":[74,73,72,87,102,101,86]},{"id":8,"cells":[137,138,139,154,153]},{"id":9,"cells":[217,216,201,202,187,188,203]},{"id":10,"cells":[218,219,204,189,190,205]},{"id":11,"cells":[42,27,28,13,14,29,44]},{"id":12,"cells":[109,108,107,122,121,136,151,150]},{"id":13,"cells":[123,124,125,110,95]},{"id":14,"cells":[57,58,59]},{"id":15,"cells":[15,16,31,32,17]},{"id":16,"cells":[178,193,194,209,208,207,206]},{"id":17,"cells":[50,65,66,67,68,53]},{"id":18,"cells":[155,156,157,142,141,140]},{"id":19,"cells":[183,198,199,214,215]},{"id":20,"cells":[130,145,146,147,162,163]},{"id":21,"cells":[220,221,222,223]},{"id":22,"cells":[94,93,78,79,80,81,96]},{"id":23,"cells":[111,112,97,98,83]},{"id":24,"cells":[21,6,5,20,35,36,51]},{"id":25,"cells":[90,75,60,45]},{"id":26,"cells":[92,91,106,105,120,135]},{"id":27,"cells":[113,114,115,116,117,132,133]},{"id":28,"cells":[89,104,103,118]},{"id":29,"cells":[26,11,10,9,8,23,22,7]}],"blockers":[16384,0,128,2,671088645,524298,553650176,536870913,4096,1024,2097152,268517504,0,21102592,0,64,525834,536870912,67113216,2098688,0,0,8651312,537001984,12976688,32832,4098,0,137428992,0],"metrics":{"count":30,"cells":173,"free":7,"depth":10,"edges":60,"turns":73}}'::jsonb),
(41,'{"arrows":[{"id":0,"cells":[73,58,59,44]},{"id":1,"cells":[56,57,72,87,88,89,74]},{"id":2,"cells":[53,68,83,82,67]},{"id":3,"cells":[142,143,128,113]},{"id":4,"cells":[205,190,191,192,193]},{"id":5,"cells":[152,137,138,123,124,139]},{"id":6,"cells":[32,17,18,3,2,1]},{"id":7,"cells":[80,81,66,65,64,49]},{"id":8,"cells":[164,179,194,209]},{"id":9,"cells":[47,46,45,60,75]},{"id":10,"cells":[189,174,159,160,175]},{"id":11,"cells":[197,198,213,212,211]},{"id":12,"cells":[218,203,204,219,220]},{"id":13,"cells":[98,99,114,115]},{"id":14,"cells":[22,23,24,39,40,41,42]},{"id":15,"cells":[130,129,144,145,146,161,162,147]},{"id":16,"cells":[38,37,52,51]},{"id":17,"cells":[221,206,207,222,223]},{"id":18,"cells":[196,181,182,167,166]},{"id":19,"cells":[127,112,97,96,111]},{"id":20,"cells":[34,19,4,5,20,35,36,21]},{"id":21,"cells":[155,140,141,156,171,172,157,158]},{"id":22,"cells":[214,199,184,169,154,153,168,183]},{"id":23,"cells":[0,15,30]},{"id":24,"cells":[150,165,180]},{"id":25,"cells":[33,48,63,62]},{"id":26,"cells":[13,12,27,26]},{"id":27,"cells":[105,106,121,120,135,136,151]},{"id":28,"cells":[118,119,134,149,148,163,178]},{"id":29,"cells":[200,201,216,217,202,187,188,173]}],"blockers":[0,1,81920,90116,256,4194304,8388608,1048576,0,150994944,4112,0,131072,268435456,1,67125250,33555072,0,16777216,538968064,0,268469504,2048,150995456,0,512,9453632,264192,131088,2187276],"metrics":{"count":30,"cells":165,"free":6,"depth":11,"edges":50,"turns":73}}'::jsonb),
(42,'{"arrows":[{"id":0,"cells":[181,196,195,180]},{"id":1,"cells":[14,29,44,59,58,43]},{"id":2,"cells":[178,177,162,161,146,131]},{"id":3,"cells":[153,154,139,138]},{"id":4,"cells":[63,78,79,94,109,108]},{"id":5,"cells":[132,147,148,163,164,179]},{"id":6,"cells":[213,198,199,184,183]},{"id":7,"cells":[55,40,25,26]},{"id":8,"cells":[182,197,212,211]},{"id":9,"cells":[115,114,99,84]},{"id":10,"cells":[185,186,171,172,173,174]},{"id":11,"cells":[37,22,7,6,21,20,35]},{"id":12,"cells":[91,76,77,62,61,60,45]},{"id":13,"cells":[90,105,120,121,122,137,136]},{"id":14,"cells":[149,134,133,118,119,104,103]},{"id":15,"cells":[110,111,126,127,128,129,130]},{"id":16,"cells":[165,166,151,150]},{"id":17,"cells":[123,124,125,140]},{"id":18,"cells":[224,209,194,193,208]},{"id":19,"cells":[0,15,30,31,16]},{"id":20,"cells":[47,48,49,50,65]},{"id":21,"cells":[57,56,71,72,87,88,73]},{"id":22,"cells":[152,167,168,169,170,155,156]},{"id":23,"cells":[176,191,192,207,206,221,222]},{"id":24,"cells":[11,12,27,28,13]},{"id":25,"cells":[38,39,24,23,8,9,10]},{"id":26,"cells":[3,18,33,32,17]},{"id":27,"cells":[93,92,107,106]},{"id":28,"cells":[144,159,160,145]},{"id":29,"cells":[220,205,204,203,202,201,200]}],"blockers":[602112,16777216,18874496,8192,134225920,262144,257,16777218,0,33554432,8388644,542278656,524288,0,134230544,16420,0,541066240,0,0,541230080,16777218,268435492,262144,0,16777218,0,8192,33587840,321],"metrics":{"count":30,"cells":166,"free":7,"depth":11,"edges":59,"turns":77}}'::jsonb),
(43,'{"arrows":[{"id":0,"cells":[5,6,21,36,35,34]},{"id":1,"cells":[215,216,201,202,217,218,203]},{"id":2,"cells":[27,12,13,14]},{"id":3,"cells":[55,70,85,84,69,68,67,52]},{"id":4,"cells":[172,187,186,171]},{"id":5,"cells":[180,195,210,211]},{"id":6,"cells":[135,150,151,136,137,152]},{"id":7,"cells":[156,157,142,143,128,129,130,131]},{"id":8,"cells":[25,40,41,26]},{"id":9,"cells":[155,170,169,184]},{"id":10,"cells":[158,173,188,189,204]},{"id":11,"cells":[193,208,207,222,223]},{"id":12,"cells":[209,194,179,164,163,178]},{"id":13,"cells":[221,206,191,192]},{"id":14,"cells":[8,9,10,11]},{"id":15,"cells":[177,176,161,160,145,144,159,174]},{"id":16,"cells":[167,168,183,198]},{"id":17,"cells":[146,147,132,133,118,103,88,73]},{"id":18,"cells":[39,54,53,38,37,22,7]},{"id":19,"cells":[110,111,112,113,98,97,82]},{"id":20,"cells":[117,102,101,86,71,56]},{"id":21,"cells":[62,77,92,107,106,121]},{"id":22,"cells":[66,65,80,95,94,93]},{"id":23,"cells":[1,0,15,30,45]},{"id":24,"cells":[119,104,89,74,59,58,43,28]},{"id":25,"cells":[122,123,138,139,154]},{"id":26,"cells":[90,75,76,61,46,47,48]},{"id":27,"cells":[42,57,72,87]},{"id":28,"cells":[196,181,182,197]},{"id":29,"cells":[141,140,125,124,109,108]}],"blockers":[8388608,803976,0,262144,541589633,10242,268500992,131072,16384,0,0,0,2048,6144,4,1024,0,16777220,0,262152,16640,268435552,69206016,67108960,4,512,152305672,1222656,0,2097152],"metrics":{"count":30,"cells":170,"free":7,"depth":9,"edges":52,"turns":72}}'::jsonb),
(44,'{"arrows":[{"id":0,"cells":[18,3,4,19,34,33,32]},{"id":1,"cells":[109,94,93,92,91,76,61]},{"id":2,"cells":[200,201,186,171,170]},{"id":3,"cells":[30,31,46,45]},{"id":4,"cells":[53,68,83,84,69,54]},{"id":5,"cells":[152,137,122,123,108,107]},{"id":6,"cells":[10,11,26,41,56,57,58,73]},{"id":7,"cells":[70,71,86,85,100,115,116]},{"id":8,"cells":[207,192,191,206,205,204,219,220]},{"id":9,"cells":[7,8,23,38,37]},{"id":10,"cells":[65,80,81,96]},{"id":11,"cells":[155,156,157]},{"id":12,"cells":[148,133,134,149,164,179]},{"id":13,"cells":[59,44,29,28,27,12,13]},{"id":14,"cells":[224,209,208,193,194]},{"id":15,"cells":[221,222,223]},{"id":16,"cells":[150,135,136,151]},{"id":17,"cells":[128,143,158,159,144,129]},{"id":18,"cells":[183,184,169,168,167]},{"id":19,"cells":[15,0,1,2]},{"id":20,"cells":[181,180,195,210,211,212]},{"id":21,"cells":[217,218,203,188,173,174,189]},{"id":22,"cells":[111,110,125,124,139,154]},{"id":23,"cells":[72,87,88,103,104,89,74]},{"id":24,"cells":[213,198,199,214]},{"id":25,"cells":[142,127,126,141,140]},{"id":26,"cells":[25,40,39,24]},{"id":27,"cells":[35,20,21,36]},{"id":28,"cells":[52,51,50,49,48,47]},{"id":29,"cells":[177,162,147,132,117,118]}],"blockers":[8,524296,262144,0,67108864,0,545312768,536870912,49152,134217737,37750788,537006080,16384,0,0,16384,1048576,67108880,0,8769,18923776,256,17039360,8192,0,4259872,0,306187268,8,0],"metrics":{"count":30,"cells":165,"free":8,"depth":12,"edges":51,"turns":67}}'::jsonb),
(45,'{"arrows":[{"id":0,"cells":[35,50,51,52,67,82,81,80]},{"id":1,"cells":[194,179,164,149,134,119]},{"id":2,"cells":[21,36,37,22,7,6,5]},{"id":3,"cells":[214,199,184,185,200]},{"id":4,"cells":[181,196,211,212]},{"id":5,"cells":[25,26,27,42,43]},{"id":6,"cells":[151,152,167,168,183,182,197]},{"id":7,"cells":[20,19,4]},{"id":8,"cells":[104,89,88,73]},{"id":9,"cells":[71,72,57,58]},{"id":10,"cells":[105,120,121,136,135,150,165]},{"id":11,"cells":[29,28,13,12,11]},{"id":12,"cells":[107,122,137,138,153,154,155,170]},{"id":13,"cells":[141,140,139,124,123,108,93,78]},{"id":14,"cells":[75,90,91,92,77,62]},{"id":15,"cells":[69,54,53,38]},{"id":16,"cells":[101,86,87,102,103]},{"id":17,"cells":[222,223,208,207,192,193,178]},{"id":18,"cells":[156,157,158,159,160,161,146,145]},{"id":19,"cells":[85,70,55,56]},{"id":20,"cells":[10,9,24,39,40,41]},{"id":21,"cells":[66,65,64,79,94,109,110,125]},{"id":22,"cells":[0,1,16,31,32,47,46]},{"id":23,"cells":[63,48,49,34]},{"id":24,"cells":[2,17,18,3]},{"id":25,"cells":[180,195,210]},{"id":26,"cells":[206,205,204,203]},{"id":27,"cells":[83,84,99,100,115,116]},{"id":28,"cells":[126,111,112,113,128,143,142]},{"id":29,"cells":[215,216,201,186,187,202]}],"blockers":[2121728,2304,20971648,536870912,537001992,0,16,0,2592,0,33554432,22020228,536870920,25165824,20971520,0,256,68384,268448768,512,32,536883208,0,128,0,0,570425432,2,13312,0],"metrics":{"count":30,"cells":170,"free":8,"depth":9,"edges":54,"turns":72}}'::jsonb),
(46,'{"arrows":[{"id":0,"cells":[14,13,12,11]},{"id":1,"cells":[122,121,106,105,120,135,150]},{"id":2,"cells":[216,201,186,185,170,155,154,139]},{"id":3,"cells":[74,59,58,43,44]},{"id":4,"cells":[128,129,114,99,100,115,116,101]},{"id":5,"cells":[194,209,224]},{"id":6,"cells":[10,9,8]},{"id":7,"cells":[87,88,73,72,57]},{"id":8,"cells":[181,196,197,198,183,184,169]},{"id":9,"cells":[119,118,133,134,149,164,179]},{"id":10,"cells":[61,62,77,92,91]},{"id":11,"cells":[60,45,46,31,16,17,32]},{"id":12,"cells":[64,63,78,93,108,107]},{"id":13,"cells":[6,21,22,23,24,39,38]},{"id":14,"cells":[171,172,157,158,159,144]},{"id":15,"cells":[151,166,165]},{"id":16,"cells":[67,68,53,54,55,70]},{"id":17,"cells":[136,137,152,167]},{"id":18,"cells":[110,111,96,95,94]},{"id":19,"cells":[18,3,2,1]},{"id":20,"cells":[174,175,176,177,178,193]},{"id":21,"cells":[217,202,187,188]},{"id":22,"cells":[160,161,162,163,148]},{"id":23,"cells":[199,214,213,212,211]},{"id":24,"cells":[4,19,34,33,48,49,50,35]},{"id":25,"cells":[147,146,145,130,131]},{"id":26,"cells":[29,28,27,26,25,40,41]},{"id":27,"cells":[112,97,82,83,98,113]},{"id":28,"cells":[205,190,191,206]},{"id":29,"cells":[204,203,218,219,220,221,222,223]}],"blockers":[17309760,32768,17043456,0,67108865,0,17309696,67108865,17043460,32,0,8525058,2,16779264,73808,0,844103696,8388864,5120,0,536870912,269484064,67109513,0,0,512,8,538984464,536870912,32],"metrics":{"count":30,"cells":168,"free":7,"depth":16,"edges":60,"turns":65}}'::jsonb),
(47,'{"arrows":[{"id":0,"cells":[8,23,38,39,40,25]},{"id":1,"cells":[5,6,21,20,19]},{"id":2,"cells":[148,133,118,119]},{"id":3,"cells":[15,16,17,2,1]},{"id":4,"cells":[140,125,110,109,124,123,108,107]},{"id":5,"cells":[218,217,216,215,200,185,184,199]},{"id":6,"cells":[79,94,95,96,81,80,65]},{"id":7,"cells":[209,208,193,194]},{"id":8,"cells":[14,13,28,29]},{"id":9,"cells":[37,36,35,50,51]},{"id":10,"cells":[57,58,43,42,27,12,11]},{"id":11,"cells":[48,47,46,45,30]},{"id":12,"cells":[136,151,150,165,166,181,182]},{"id":13,"cells":[60,75,76,77,92,93]},{"id":14,"cells":[18,33,32,31]},{"id":15,"cells":[134,149,164,163,178]},{"id":16,"cells":[214,213,198,197]},{"id":17,"cells":[128,113,98,83,84,99]},{"id":18,"cells":[59,74,89,104,103,88,73]},{"id":19,"cells":[212,211,196,195,210]},{"id":20,"cells":[190,175,174,189,204]},{"id":21,"cells":[219,220,205,206,207]},{"id":22,"cells":[147,162,177,176,191,192]},{"id":23,"cells":[146,161,160,159]},{"id":24,"cells":[115,100,85,70,69,68,53]},{"id":25,"cells":[139,138,137,122]},{"id":26,"cells":[187,188,203,202,201,186,171,172]},{"id":27,"cells":[155,154,169,168,183]},{"id":28,"cells":[224,223,222,221]},{"id":29,"cells":[145,144,129,130,131,116,117]}],"blockers":[0,16392,0,0,0,65536,514,0,0,17040384,11,8,206569632,17170496,2048,268435584,524288,548405248,1280,0,2097152,128,128,134221824,1,26648,5275648,65536,2687008,4],"metrics":{"count":30,"cells":167,"free":7,"depth":11,"edges":52,"turns":72}}'::jsonb),
(48,'{"arrows":[{"id":0,"cells":[107,106,121,136,137,122,123]},{"id":1,"cells":[54,53,52,67,66,51,50]},{"id":2,"cells":[202,187,188,173,172,157,156]},{"id":3,"cells":[61,62,77,76]},{"id":4,"cells":[108,93,92,91]},{"id":5,"cells":[189,190,191,206,207,222,221]},{"id":6,"cells":[210,211,212,197,196]},{"id":7,"cells":[116,115,100,85]},{"id":8,"cells":[19,34,49,64,63,78,79]},{"id":9,"cells":[133,134,119,118,103,104]},{"id":10,"cells":[140,125,110,109,94]},{"id":11,"cells":[146,131,132]},{"id":12,"cells":[200,199,214,213]},{"id":13,"cells":[11,12,27,26,41,56,55,40]},{"id":14,"cells":[145,144,129,130]},{"id":15,"cells":[80,81,82,83,84,69,70]},{"id":16,"cells":[192,193,208,209,224,223]},{"id":17,"cells":[20,21,6,5,4,3,2,1]},{"id":18,"cells":[30,45,46,47,48,33]},{"id":19,"cells":[114,99,98,113,112,111,96]},{"id":20,"cells":[22,23,8,7]},{"id":21,"cells":[59,58,73,88,87,86,101,102]},{"id":22,"cells":[165,180,181,182,167,166,151]},{"id":23,"cells":[203,204,219,218]},{"id":24,"cells":[35,36,37,38,39,24]},{"id":25,"cells":[175,176,161,160,159]},{"id":26,"cells":[183,168,153,154,139,138]},{"id":27,"cells":[32,31,16,17]},{"id":28,"cells":[163,162,147,148,149,164,179]},{"id":29,"cells":[57,42,43,28,13,14,29]}],"blockers":[19968,262400,71303168,0,0,8392768,0,40960,2130048,0,131328,512,64,0,2560,2097152,8392800,0,131072,16941058,131072,512,134610969,4160,0,71303172,1,554836224,65536,270598656],"metrics":{"count":30,"cells":174,"free":7,"depth":11,"edges":57,"turns":83}}'::jsonb),
(49,'{"arrows":[{"id":0,"cells":[167,182,181,180,195]},{"id":1,"cells":[148,149,164,163,162,177]},{"id":2,"cells":[23,22,7]},{"id":3,"cells":[176,161,146,145,144,159,174,173]},{"id":4,"cells":[60,45,30,15,0,1]},{"id":5,"cells":[39,38,53,52,37]},{"id":6,"cells":[93,94,95,80]},{"id":7,"cells":[170,171,186,201,202,217,218,219]},{"id":8,"cells":[138,123,108,107]},{"id":9,"cells":[75,76,77,92,91,106,121,120]},{"id":10,"cells":[213,212,211,210]},{"id":11,"cells":[13,12,27,42]},{"id":12,"cells":[134,119,104,89,88]},{"id":13,"cells":[139,140,125,126,111,110,109]},{"id":14,"cells":[8,9,24,25,40,41,26]},{"id":15,"cells":[206,221,222,223]},{"id":16,"cells":[190,191,192,207,208,209,224]},{"id":17,"cells":[33,32,31,16,17,2,3]},{"id":18,"cells":[112,127,128,143,142,141]},{"id":19,"cells":[54,69,84,83,82]},{"id":20,"cells":[61,62,47,48,63,64,79,78]},{"id":21,"cells":[203,188,187,172]},{"id":22,"cells":[114,99,98,97,96,81,66,51]},{"id":23,"cells":[168,183,184,185,200,215,214]},{"id":24,"cells":[18,19,4,5,20,35,36,21]},{"id":25,"cells":[189,204,205,220]},{"id":26,"cells":[137,136,135,150,165]},{"id":27,"cells":[193,194,179,178]},{"id":28,"cells":[118,133,132,147]},{"id":29,"cells":[28,29,44,59,74]}],"blockers":[1024,98304,0,77594753,16926724,4,16777216,33652736,512,0,0,268533762,5767744,768,0,65536,0,16795652,67117312,5243456,512,4980772,16777216,1024,0,0,1025,77594763,98306,134287362],"metrics":{"count":30,"cells":170,"free":7,"depth":8,"edges":66,"turns":72}}'::jsonb),
(50,'{"arrows":[{"id":0,"cells":[108,109,124,123]},{"id":1,"cells":[213,212,211]},{"id":2,"cells":[33,32,17,16,31,46,45,60]},{"id":3,"cells":[136,151,150,165,166,181]},{"id":4,"cells":[169,170,171,172,187]},{"id":5,"cells":[178,193,194,179]},{"id":6,"cells":[216,215,214,199,184,183,198]},{"id":7,"cells":[38,53,54,69,68,83,82,67]},{"id":8,"cells":[89,104,103,102,117,116]},{"id":9,"cells":[149,148,133,132,147,162,163]},{"id":10,"cells":[182,197,196]},{"id":11,"cells":[176,177,192,207,222,223]},{"id":12,"cells":[188,189,174,175,190,191,206,205]},{"id":13,"cells":[18,3,2]},{"id":14,"cells":[180,195,210]},{"id":15,"cells":[7,8,9,10,25,24]},{"id":16,"cells":[142,141,126,111,110]},{"id":17,"cells":[129,114,113,112,127,128,143]},{"id":18,"cells":[11,26,41,42,43,44,29]},{"id":19,"cells":[130,115,100,99,84,85,70,71]},{"id":20,"cells":[204,203,218,219]},{"id":21,"cells":[86,87,72,57]},{"id":22,"cells":[23,22,21,6,5,4,19]},{"id":23,"cells":[30,15,0]},{"id":24,"cells":[122,121,106,105]},{"id":25,"cells":[156,157,158,159,144,145,160]},{"id":26,"cells":[78,79,94,93,92,107]},{"id":27,"cells":[14,13,28,27,12]},{"id":28,"cells":[167,152,137,138,139,154]},{"id":29,"cells":[49,64,63,62,47]}],"blockers":[16777216,16384,16793608,1026,0,134480640,2,4227072,84606977,0,16384,0,1066048,8388608,0,12591108,83886081,34607104,134217728,2097152,2048,134479872,872415313,0,0,4096,285213698,0,80,8196],"metrics":{"count":30,"cells":165,"free":7,"depth":8,"edges":56,"turns":76}}'::jsonb),
(51,'{"arrows":[{"id":0,"cells":[154,169,170,185]},{"id":1,"cells":[18,33,48,63]},{"id":2,"cells":[175,176,161,146]},{"id":3,"cells":[123,138,153,168,167,166,181]},{"id":4,"cells":[5,20,19,4]},{"id":5,"cells":[198,213,214,215,200,201,216]},{"id":6,"cells":[117,116,101,86,87]},{"id":7,"cells":[145,130,115,100,99,84,85]},{"id":8,"cells":[163,148,149,164,179,194]},{"id":9,"cells":[219,218,203,188,173,158,157,142]},{"id":10,"cells":[78,77,76]},{"id":11,"cells":[178,193,208,209,224]},{"id":12,"cells":[67,68,69,54]},{"id":13,"cells":[46,45,30,15,0,1,2]},{"id":14,"cells":[14,29,44,43,28]},{"id":15,"cells":[106,121,136,137]},{"id":16,"cells":[34,49,64,79,94,93]},{"id":17,"cells":[118,133,132,147,162,177,192]},{"id":18,"cells":[195,210,211,212]},{"id":19,"cells":[72,71,56,55]},{"id":20,"cells":[114,113,112,127,126,141,156,171]},{"id":21,"cells":[53,52,51,66,65,80,81]},{"id":22,"cells":[16,17,32,47,62,61]},{"id":23,"cells":[220,205,206,221,222]},{"id":24,"cells":[128,129,144,159,160]},{"id":25,"cells":[13,12,11,26,41,40,25]},{"id":26,"cells":[89,74,59,58,57,42,27]},{"id":27,"cells":[10,9,24,39,38,23,8]},{"id":28,"cells":[6,21,36,37,22]},{"id":29,"cells":[111,110,125,140,155]}],"blockers":[32,66600,34078784,262144,0,0,67108864,67108928,2048,271585280,0,0,134217728,436224016,33554432,554828684,0,8388608,8391200,6369282,32,67109056,0,2048,131332,134217728,33554432,0,0,33],"metrics":{"count":30,"cells":167,"free":8,"depth":14,"edges":56,"turns":60}}'::jsonb),
(52,'{"arrows":[{"id":0,"cells":[68,69,70,55,56,71]},{"id":1,"cells":[14,29,28,43,44]},{"id":2,"cells":[59,74,89,88,73]},{"id":3,"cells":[169,168,167,182,197,196]},{"id":4,"cells":[60,45,30]},{"id":5,"cells":[135,150,165,166,181]},{"id":6,"cells":[133,134,119,104]},{"id":7,"cells":[180,195,210]},{"id":8,"cells":[78,79,64,63,62,47]},{"id":9,"cells":[21,22,7,6,5,4,3]},{"id":10,"cells":[164,179,194]},{"id":11,"cells":[32,17,2,1]},{"id":12,"cells":[123,122,137,136,151]},{"id":13,"cells":[87,72,57,42,27,26,41]},{"id":14,"cells":[130,115,116,131,132]},{"id":15,"cells":[202,201,216,215,214,213,212,211]},{"id":16,"cells":[46,31,16,15,0]},{"id":17,"cells":[110,125,124,139,138,153,152]},{"id":18,"cells":[111,126,127,128,143,144,145,146]},{"id":19,"cells":[100,101,102,103,118,117]},{"id":20,"cells":[223,222,207,206,205,204,189,190]},{"id":21,"cells":[177,176,175,174,173,172,157,158]},{"id":22,"cells":[191,192,193,208,209,224]},{"id":23,"cells":[36,51,66,65,80,95,94,109]},{"id":24,"cells":[23,8,9,10,11,12,13]},{"id":25,"cells":[155,170,185,186,187,188,203]},{"id":26,"cells":[61,76,75,90]},{"id":27,"cells":[159,160,161,162,163,148,149]},{"id":28,"cells":[142,141,156,171]},{"id":29,"cells":[107,108,93,92,91,106,105,120]}],"blockers":[142360576,0,16777218,128,65536,32776,6,0,2048,67584,4194304,65536,32808,142360577,64,128,0,4128,134217728,545669120,4195328,134218752,0,163848,2,0,536871072,0,33587200,160],"metrics":{"count":30,"cells":175,"free":6,"depth":9,"edges":56,"turns":67}}'::jsonb),
(53,'{"arrows":[{"id":0,"cells":[73,88,103,118,119,104,89]},{"id":1,"cells":[32,33,18,19,34,35,50,49]},{"id":2,"cells":[206,191,190,189,174,159]},{"id":3,"cells":[138,153,154,139]},{"id":4,"cells":[162,161,146,147]},{"id":5,"cells":[113,128,127,142,141,156]},{"id":6,"cells":[166,181,196,197,212]},{"id":7,"cells":[98,99,114,115,100,85]},{"id":8,"cells":[134,149,148,163,164]},{"id":9,"cells":[20,5,4,3,2,17,16,1]},{"id":10,"cells":[79,80,65,66,81,82,83]},{"id":11,"cells":[140,125,124,123,108,93,92,107]},{"id":12,"cells":[177,176,175,160,145,144,129]},{"id":13,"cells":[94,109,110,111,126]},{"id":14,"cells":[214,213,198,183,168,167,182]},{"id":15,"cells":[67,68,53]},{"id":16,"cells":[220,219,204,203,188]},{"id":17,"cells":[151,150,165,180,195,210,211]},{"id":18,"cells":[84,69,70,55,40,25,10,9]},{"id":19,"cells":[45,60,75,76,91,90,105,120]},{"id":20,"cells":[52,51,36,21,22,7,6]},{"id":21,"cells":[179,194,209,208,207,192]},{"id":22,"cells":[44,29,28,27,26,41,56,71]},{"id":23,"cells":[43,42,57,58]},{"id":24,"cells":[87,102,101,116,117,132,133]},{"id":25,"cells":[77,62,61,46]},{"id":26,"cells":[54,39,38,23]},{"id":27,"cells":[155,170,171,172,187,202]},{"id":28,"cells":[14,13,12,11]},{"id":29,"cells":[216,201,186,185,200]}],"blockers":[272629760,34078720,67375232,11778,256,671088640,0,262144,0,0,17039489,16448,67371136,671088672,64,67108864,67142816,536952896,1049088,131072,512,297799696,16781332,0,256,512,0,0,1311232,0],"metrics":{"count":30,"cells":179,"free":7,"depth":14,"edges":59,"turns":82}}'::jsonb),
(54,'{"arrows":[{"id":0,"cells":[224,223,222,207,208]},{"id":1,"cells":[123,138,153,154,169,184]},{"id":2,"cells":[44,29,14]},{"id":3,"cells":[196,181,166,167,152,137,122]},{"id":4,"cells":[139,124,109,110,125,126,111,96]},{"id":5,"cells":[28,43,58,73,74,59]},{"id":6,"cells":[49,50,51,66,67,52]},{"id":7,"cells":[57,56,55,40,39,38,53,68]},{"id":8,"cells":[132,117,118,119,104,103,88]},{"id":9,"cells":[21,22,23,24,9]},{"id":10,"cells":[193,192,177,176,191]},{"id":11,"cells":[6,5,4,19,18,3,2]},{"id":12,"cells":[197,182,183,198,213,212,211]},{"id":13,"cells":[65,64,63,78,77]},{"id":14,"cells":[173,174,159,160,161,162]},{"id":15,"cells":[163,178,179,194]},{"id":16,"cells":[26,41,42,27,12,13]},{"id":17,"cells":[170,185,200,199,214]},{"id":18,"cells":[15,30,31,46,61,62,47]},{"id":19,"cells":[81,82,97,112,113,98,99,100]},{"id":20,"cells":[92,91,76,75]},{"id":21,"cells":[133,134,149,164]},{"id":22,"cells":[180,195,210]},{"id":23,"cells":[93,108,107,106,105,120]},{"id":24,"cells":[121,136,151,150,165]},{"id":25,"cells":[190,189,188,187]},{"id":26,"cells":[127,142,143,158]},{"id":27,"cells":[148,147,146,145,130,129,128]},{"id":28,"cells":[34,33,32,17,16,1]},{"id":29,"cells":[186,201,202,203,218,217,216,215]}],"blockers":[0,131072,0,278145024,526912,4,512,772292608,65568,0,0,268435456,4194304,1048576,2129920,1,4,0,268437504,256,0,32769,0,20971520,4194304,541200394,570441728,92274714,0,4329472],"metrics":{"count":30,"cells":172,"free":8,"depth":8,"edges":54,"turns":69}}'::jsonb),
(55,'{"arrows":[{"id":0,"cells":[169,184,185,170,171]},{"id":1,"cells":[43,44,29,28,27,12,13]},{"id":2,"cells":[113,112,127,126,141,142,157,156]},{"id":3,"cells":[167,182,197,198,183,168,153,152]},{"id":4,"cells":[210,211,212,213,214,215]},{"id":5,"cells":[56,55,40,39,38,23]},{"id":6,"cells":[188,173,158,143,144,159]},{"id":7,"cells":[151,136,137,122,121,106,105]},{"id":8,"cells":[61,62,63,64,65,80,81,66]},{"id":9,"cells":[46,45,30,15]},{"id":10,"cells":[220,219,218,203,202,217]},{"id":11,"cells":[100,99,98,83]},{"id":12,"cells":[132,131,116,117]},{"id":13,"cells":[172,187,186,201]},{"id":14,"cells":[140,155,154,139,138,123]},{"id":15,"cells":[101,102,103,104,89,74,59]},{"id":16,"cells":[120,135,150,165,166,181,180,195]},{"id":17,"cells":[96,95,94,93,78,79]},{"id":18,"cells":[2,1,0]},{"id":19,"cells":[35,34,19,20,5,4,3]},{"id":20,"cells":[60,75,76,77,92,107]},{"id":21,"cells":[24,25,10,11]},{"id":22,"cells":[51,36,21,6]},{"id":23,"cells":[223,224,209,194,193,178,177,192]},{"id":24,"cells":[70,85,84,69,68,53]},{"id":25,"cells":[222,207,206,191,190,175,174,189]},{"id":26,"cells":[9,8,7]},{"id":27,"cells":[179,164,163,162,147,148]},{"id":28,"cells":[176,161,160,145,130,115]},{"id":29,"cells":[47,32,33,18,17,16,31]}],"blockers":[444604480,0,82056,65664,41944064,67108864,33555456,0,4194304,262144,0,83886112,0,0,537526528,2,16,16812288,0,262144,152,2,0,33554432,67108896,1024,4980736,0,18876448,1115024],"metrics":{"count":30,"cells":178,"free":8,"depth":10,"edges":55,"turns":81}}'::jsonb),
(56,'{"arrows":[{"id":0,"cells":[213,212,197,198,183,184]},{"id":1,"cells":[165,150,135,120]},{"id":2,"cells":[92,77,76,61,46,45]},{"id":3,"cells":[59,58,43,28,13,12,11]},{"id":4,"cells":[96,97,98,83]},{"id":5,"cells":[57,56,55,54,69,68,53,38]},{"id":6,"cells":[119,118,103,104]},{"id":7,"cells":[74,73,72,87,88]},{"id":8,"cells":[161,176,175,190,205,220,221]},{"id":9,"cells":[162,163,148,133,134,149]},{"id":10,"cells":[170,169,154,139]},{"id":11,"cells":[70,85,100,115,116,117,132,147]},{"id":12,"cells":[24,9,10,25,26,41]},{"id":13,"cells":[142,143,144,159,160]},{"id":14,"cells":[65,66,81,80,95,94,93,78]},{"id":15,"cells":[15,30,31,32,47,48,33]},{"id":16,"cells":[164,179,194,209]},{"id":17,"cells":[3,18,19,34,35,20]},{"id":18,"cells":[71,86,101,102]},{"id":19,"cells":[204,219,218,217]},{"id":20,"cells":[4,5,6,21,36,37,22]},{"id":21,"cells":[145,130,129,114,113,112,127]},{"id":22,"cells":[151,152,153,138,137]},{"id":23,"cells":[0,1,2,17,16]},{"id":24,"cells":[79,64,49]},{"id":25,"cells":[211,196,195,180,181,182,167,166]},{"id":26,"cells":[191,206,207,192,177,178,193,208]},{"id":27,"cells":[107,122,121,106,105,90,75,60]},{"id":28,"cells":[202,203,188,187,186,171,156,155]},{"id":29,"cells":[222,223,224]}],"blockers":[335610112,142639108,0,9572352,32,0,0,0,536870912,536936448,17973248,603980288,67373344,66304,163840,131072,536870912,1048576,64,33554433,0,268967936,2,32768,1179648,2,536870912,8421380,4195330,0],"metrics":{"count":30,"cells":175,"free":6,"depth":11,"edges":54,"turns":75}}'::jsonb),
(57,'{"arrows":[{"id":0,"cells":[47,46,31,16]},{"id":1,"cells":[207,206,221,222]},{"id":2,"cells":[224,209,194,193,178,179,164]},{"id":3,"cells":[14,29,44,43,28]},{"id":4,"cells":[9,24,23,22,21]},{"id":5,"cells":[190,189,174,159,158,157,172]},{"id":6,"cells":[177,192,191,176]},{"id":7,"cells":[12,27,42,57,72]},{"id":8,"cells":[105,120,135,150,151,136]},{"id":9,"cells":[215,216,217,218,219,204,205,220]},{"id":10,"cells":[4,3,2,1]},{"id":11,"cells":[112,97,82,81,96,95,94,109]},{"id":12,"cells":[119,134,133,118,103,104]},{"id":13,"cells":[141,156,171,186,187,202]},{"id":14,"cells":[153,168,183,182,167,166]},{"id":15,"cells":[36,35,20,19,18,17]},{"id":16,"cells":[10,25,26,11]},{"id":17,"cells":[173,188,203]},{"id":18,"cells":[163,148,147,132,117,116]},{"id":19,"cells":[45,30,15,0]},{"id":20,"cells":[121,106,91,92,93,78,77]},{"id":21,"cells":[169,184,199,198,197,212,213]},{"id":22,"cells":[154,139,140,155,170]},{"id":23,"cells":[127,126,111,110,125,124]},{"id":24,"cells":[60,75,76,61,62,63,48]},{"id":25,"cells":[162,161,160,175]},{"id":26,"cells":[59,74,89,88,73]},{"id":27,"cells":[85,100,101,102,87,86,71,56]},{"id":28,"cells":[131,130,115,114,99,98,83]},{"id":29,"cells":[165,180,181,196]}],"blockers":[1024,4,67112968,0,557057,8704,436535296,168034370,17826817,0,524288,14680064,0,512,536870912,524289,0,512,277874944,0,16777216,518,512,1048832,33792,544,8,65536,16,0],"metrics":{"count":30,"cells":168,"free":6,"depth":12,"edges":52,"turns":69}}'::jsonb),
(58,'{"arrows":[{"id":0,"cells":[207,192,177,162,163,164,179,194]},{"id":1,"cells":[134,119,104,89]},{"id":2,"cells":[203,218,217,216,201,202,187]},{"id":3,"cells":[100,85,84,83,68,53,52]},{"id":4,"cells":[167,168,169,154,155,170,171]},{"id":5,"cells":[1,16,15,30,45,60]},{"id":6,"cells":[142,127,128,129,130]},{"id":7,"cells":[160,159,174,189,204,205]},{"id":8,"cells":[149,148,147,132,133,118,103,88]},{"id":9,"cells":[197,182,183,198]},{"id":10,"cells":[113,114,115,116,131]},{"id":11,"cells":[139,138,137]},{"id":12,"cells":[11,26,25,10]},{"id":13,"cells":[178,193,208,209,224]},{"id":14,"cells":[92,107,108,123,122]},{"id":15,"cells":[212,211,196,181,166,151,150,165]},{"id":16,"cells":[36,35,34,19]},{"id":17,"cells":[37,38,23,24,39]},{"id":18,"cells":[180,195,210]},{"id":19,"cells":[98,97,82,81,66]},{"id":20,"cells":[140,125,124,109,94,79,78,93]},{"id":21,"cells":[5,4,3,18,33,32,17]},{"id":22,"cells":[74,73,72,71,70,55]},{"id":23,"cells":[105,106,121,120]},{"id":24,"cells":[213,214,199,184,185,200]},{"id":25,"cells":[28,43,58,59,44]},{"id":26,"cells":[9,8,7,6,21,20]},{"id":27,"cells":[13,12,27,42,57,56,41]},{"id":28,"cells":[219,220,221,222]},{"id":29,"cells":[61,76,77,62,47,48,63]}],"blockers":[8192,37748736,67764296,536870944,8321,8683520,1282,8193,171966464,16777216,268435456,0,0,0,8388608,262144,2097152,268436680,0,67174400,16796176,0,4096,0,0,0,2162720,4096,8192,17844752],"metrics":{"count":30,"cells":169,"free":8,"depth":9,"edges":53,"turns":65}}'::jsonb),
(59,'{"arrows":[{"id":0,"cells":[154,153,152,137]},{"id":1,"cells":[140,141,156,155,170]},{"id":2,"cells":[91,76,77,78,79,80,95,110]},{"id":3,"cells":[33,18,3,2,1]},{"id":4,"cells":[31,46,61,60,75,90]},{"id":5,"cells":[62,63,64,49,48]},{"id":6,"cells":[216,215,214,199,198,213]},{"id":7,"cells":[210,211,212,197,196]},{"id":8,"cells":[92,93,94,109,108]},{"id":9,"cells":[53,68,67,82,83,98,113,112]},{"id":10,"cells":[43,28,29,44,59,74,73]},{"id":11,"cells":[208,207,222,223]},{"id":12,"cells":[11,12,13]},{"id":13,"cells":[50,35,34,19,20,5,6,7]},{"id":14,"cells":[138,139,124,123,122,107,106]},{"id":15,"cells":[55,70,85,84,69]},{"id":16,"cells":[111,126,127,142,143,144]},{"id":17,"cells":[160,161,146,131,132]},{"id":18,"cells":[183,184,185,200]},{"id":19,"cells":[206,205,220,221]},{"id":20,"cells":[188,203,202,187,172,173]},{"id":21,"cells":[27,26,25,40,39,24,9,10]},{"id":22,"cells":[89,104,103,88,87,72,71]},{"id":23,"cells":[117,116,101,100,99,114]},{"id":24,"cells":[121,120,135,150,165,180]},{"id":25,"cells":[162,177,178,193,194,209]},{"id":26,"cells":[219,204,189,190,175,176,191]},{"id":27,"cells":[174,159,158,157]},{"id":28,"cells":[47,32,17]},{"id":29,"cells":[128,129,130,145]}],"blockers":[268452140,262208,262210,0,16777344,268435472,0,0,16384,82180,4227632,0,0,2101248,0,2097152,537001984,0,64,2048,234881024,4096,33328,738263040,128,0,524288,16777219,8,67764224],"metrics":{"count":30,"cells":167,"free":8,"depth":8,"edges":53,"turns":73}}'::jsonb),
(60,'{"arrows":[{"id":0,"cells":[94,109,124,125,126]},{"id":1,"cells":[15,16,1,0]},{"id":2,"cells":[168,183,182,197,212,211]},{"id":3,"cells":[4,5,6,21,22,23,8]},{"id":4,"cells":[169,184,199]},{"id":5,"cells":[149,148,147,132,117,102,101,116]},{"id":6,"cells":[76,91,90,105,106,107,122]},{"id":7,"cells":[190,205,220,219,218,217,216]},{"id":8,"cells":[53,38,39,40,25,24]},{"id":9,"cells":[145,144,129,130,131,146]},{"id":10,"cells":[172,173,158,157,142,141,156]},{"id":11,"cells":[152,151,166,165]},{"id":12,"cells":[75,60,45,30,31,46]},{"id":13,"cells":[196,195,180,181]},{"id":14,"cells":[140,139,138]},{"id":15,"cells":[208,207,192,177,176,191]},{"id":16,"cells":[20,35,36,51,52,37]},{"id":17,"cells":[186,171,170,155,154]},{"id":18,"cells":[209,194,179,164,163,178]},{"id":19,"cells":[63,78,79,80,65]},{"id":20,"cells":[99,100,85,86]},{"id":21,"cells":[59,58,73,88,103,104,119]},{"id":22,"cells":[128,127,112,111,110,95,96]},{"id":23,"cells":[202,203,204,189,174,175,160,161]},{"id":24,"cells":[206,221,222,223]},{"id":25,"cells":[150,135,136,121,120]},{"id":26,"cells":[34,33,48,47]},{"id":27,"cells":[87,72,57,42,43,28]},{"id":28,"cells":[3,18,17,32]},{"id":29,"cells":[12,27,26,41,56,71,70,55]}],"blockers":[4194848,0,0,0,0,25199104,2052,4,268501002,25198592,131200,0,33564740,8814740,33554432,16777216,8,33556480,16809984,65544,136314880,262176,3145760,262144,0,0,4096,0,67110980,256],"metrics":{"count":30,"cells":168,"free":8,"depth":10,"edges":54,"turns":75}}'::jsonb),
(61,'{"arrows":[{"id":0,"cells":[32,17,18,3,4,19]},{"id":1,"cells":[31,16,1]},{"id":2,"cells":[133,148,147,162,177,192]},{"id":3,"cells":[169,170,171,156,157,142,141]},{"id":4,"cells":[67,82,97,98,113]},{"id":5,"cells":[195,180,165,166,181]},{"id":6,"cells":[96,81,80,65,66,51]},{"id":7,"cells":[152,151,150,135,120,105,106,107]},{"id":8,"cells":[158,159,160,175]},{"id":9,"cells":[5,6,21,22,7,8]},{"id":10,"cells":[53,38,37,36]},{"id":11,"cells":[79,78,93,108,123,138]},{"id":12,"cells":[224,223,208,209,194,193,178,179]},{"id":13,"cells":[185,200,201,186,187,172,173,188]},{"id":14,"cells":[54,55,70,69,84,83]},{"id":15,"cells":[219,220,221,206,207,222]},{"id":16,"cells":[15,30,45,60,61,46]},{"id":17,"cells":[212,213,198,183,184,199]},{"id":18,"cells":[119,134,149,164]},{"id":19,"cells":[197,196,211,210]},{"id":20,"cells":[132,117,102,101,100,99,114]},{"id":21,"cells":[189,190,205,204,203,202,217]},{"id":22,"cells":[214,215,216]},{"id":23,"cells":[10,25,26,11,12,13]},{"id":24,"cells":[14,29,28,27,42,41,56,57]},{"id":25,"cells":[153,168,167]},{"id":26,"cells":[116,131,130,145,146]},{"id":27,"cells":[77,92,91,76]},{"id":28,"cells":[125,140,155,154]},{"id":29,"cells":[127,126,111,110,95,94]}],"blockers":[809633800,0,32768,268437632,2105600,524288,1536,605292560,2129920,25165824,65539,33685504,0,2097152,134219856,0,2,4194304,4096,0,2130176,0,2134016,16777216,0,32,262148,65538,33554560,134219776],"metrics":{"count":30,"cells":167,"free":6,"depth":12,"edges":55,"turns":77}}'::jsonb),
(62,'{"arrows":[{"id":0,"cells":[88,87,72,73,58]},{"id":1,"cells":[119,118,117,102]},{"id":2,"cells":[76,77,62,47,48,49,50]},{"id":3,"cells":[35,20,5,4]},{"id":4,"cells":[204,189,188,203]},{"id":5,"cells":[68,69,70,85,84]},{"id":6,"cells":[103,104,89,74,59,44]},{"id":7,"cells":[78,93,94,79]},{"id":8,"cells":[194,193,178,179,164,149,134]},{"id":9,"cells":[36,37,22,7]},{"id":10,"cells":[127,126,125,124,139]},{"id":11,"cells":[112,113,128,143,158,173]},{"id":12,"cells":[0,15,16,1]},{"id":13,"cells":[108,109,110,95,80,81,82,97]},{"id":14,"cells":[92,91,106,121,120]},{"id":15,"cells":[51,52,53,38]},{"id":16,"cells":[141,142,157,156,171,186,185,200]},{"id":17,"cells":[34,19,18,3,2]},{"id":18,"cells":[182,181,166,167]},{"id":19,"cells":[14,29,28,27,12,11,10,9]},{"id":20,"cells":[66,65,64,63]},{"id":21,"cells":[33,32,31,30,45,60]},{"id":22,"cells":[107,122,123,138,153,154,155,170]},{"id":23,"cells":[214,199,184,169,168,183]},{"id":24,"cells":[24,39,40,55,56,57,42,43]},{"id":25,"cells":[172,187,202]},{"id":26,"cells":[159,174,175,190,205,206]},{"id":27,"cells":[208,209,224,223,222,221,220,219]},{"id":28,"cells":[198,213,212,197,196,195]},{"id":29,"cells":[137,136,135,150]}],"blockers":[17301504,17301505,16810049,135168,0,8324,524288,1179660,524354,0,12582912,16,0,33623040,0,0,0,4096,113314048,135688,2097156,805322752,65536,268435456,64,0,134217728,276824064,0,268435456],"metrics":{"count":30,"cells":166,"free":8,"depth":11,"edges":53,"turns":62}}'::jsonb),
(63,'{"arrows":[{"id":0,"cells":[42,43,58,73,72]},{"id":1,"cells":[17,16,1,0]},{"id":2,"cells":[6,21,36,51,50,35]},{"id":3,"cells":[178,193,208,209,224,223,222,221]},{"id":4,"cells":[52,37,38,39,40,25,24]},{"id":5,"cells":[97,96,95,80,65]},{"id":6,"cells":[119,104,103,102,87,88]},{"id":7,"cells":[89,74,59,44,29]},{"id":8,"cells":[7,22,23,8,9,10,11,12]},{"id":9,"cells":[55,56,41,26,27,28,13,14]},{"id":10,"cells":[118,133,132,117]},{"id":11,"cells":[168,169,154,155,140,141,156]},{"id":12,"cells":[98,99,84,69]},{"id":13,"cells":[197,182,183,184,199,214,213]},{"id":14,"cells":[195,180,165,150,135,136,151]},{"id":15,"cells":[194,179,164,149,134]},{"id":16,"cells":[145,160,161,176,175,190,205]},{"id":17,"cells":[204,203,218,217,202,201,200]},{"id":18,"cells":[71,86,85,100,101]},{"id":19,"cells":[158,157,142,127,112,113,114,115]},{"id":20,"cells":[46,31,30,15]},{"id":21,"cells":[126,111,110,125]},{"id":22,"cells":[19,18,3,2]},{"id":23,"cells":[34,49,64,63,78,77,76]},{"id":24,"cells":[185,170,171,172,173,188,189]},{"id":25,"cells":[68,83,82,81]},{"id":26,"cells":[92,91,106,107,122,123]},{"id":27,"cells":[121,120,105,90,75,60]},{"id":28,"cells":[207,192,191,206]},{"id":29,"cells":[147,146,131,130,129,144,143,128]}],"blockers":[176427040,0,0,139264,5243142,4,128,512,512,0,833,16908288,272,0,0,704,0,24576,64,1088,2,16910336,2,134217728,268533768,142606368,539526144,1048578,8,34083088],"metrics":{"count":30,"cells":177,"free":6,"depth":10,"edges":59,"turns":74}}'::jsonb),
(64,'{"arrows":[{"id":0,"cells":[75,60,61,46,45,30]},{"id":1,"cells":[208,223,222,221,206,191,192]},{"id":2,"cells":[185,200,201,202,203,218,217]},{"id":3,"cells":[140,141,126,111,96,97]},{"id":4,"cells":[187,172,157,156,171]},{"id":5,"cells":[115,116,131,146,147]},{"id":6,"cells":[127,128,113,98,83,84]},{"id":7,"cells":[213,212,197,198,199,184,183]},{"id":8,"cells":[6,21,36,51,66,65,50]},{"id":9,"cells":[44,43,42,57,72,73,74,89]},{"id":10,"cells":[94,95,80,79,64,63,62]},{"id":11,"cells":[101,100,85,86]},{"id":12,"cells":[106,105,90,91,76]},{"id":13,"cells":[182,167,168,153,154,139,138]},{"id":14,"cells":[104,103,88,87,102]},{"id":15,"cells":[134,149,148,133,132,117,118]},{"id":16,"cells":[31,16,15,0]},{"id":17,"cells":[38,23,8,7,22]},{"id":18,"cells":[3,4,19,18,17,2,1]},{"id":19,"cells":[37,52,53,54,55,56,71,70]},{"id":20,"cells":[193,178,163,164,179,194]},{"id":21,"cells":[34,33,32,47,48]},{"id":22,"cells":[41,26,11,12]},{"id":23,"cells":[158,173,174,189,204,219,220]},{"id":24,"cells":[92,93,108,109,124,123]},{"id":25,"cells":[211,196,181,166,165,180]},{"id":26,"cells":[142,143,144,145]},{"id":27,"cells":[10,9,24,25]},{"id":28,"cells":[13,28,29,14]},{"id":29,"cells":[69,68,67,82,81]}],"blockers":[65536,1048576,33554560,18496,4,32768,18944,33562624,0,1097728,1,16896,327681,0,32802,0,0,604504156,65536,536872193,0,525056,268435456,2,0,0,32800,272629760,0,5121],"metrics":{"count":30,"cells":174,"free":8,"depth":8,"edges":50,"turns":80}}'::jsonb),
(65,'{"arrows":[{"id":0,"cells":[25,10,11,12,13]},{"id":1,"cells":[190,175,176,177]},{"id":2,"cells":[156,141,126,125,124,123,122]},{"id":3,"cells":[47,48,63,78,77,92]},{"id":4,"cells":[179,164,149,134,119,104,103,102]},{"id":5,"cells":[81,66,65,50,51]},{"id":6,"cells":[187,172,157,158,173]},{"id":7,"cells":[139,138,137,136,121,120,135,150]},{"id":8,"cells":[28,43,58,57,42]},{"id":9,"cells":[174,189,188,203]},{"id":10,"cells":[7,6,21,36,35,20]},{"id":11,"cells":[219,204,205,220,221]},{"id":12,"cells":[133,132,117,116,131,146]},{"id":13,"cells":[167,152,151,166,165,180]},{"id":14,"cells":[105,106,91,76,75,60,45]},{"id":15,"cells":[56,71,72,87,86,101,100,85]},{"id":16,"cells":[147,148,163,178]},{"id":17,"cells":[202,201,186,171,170,155]},{"id":18,"cells":[181,182,197,198,213,214,215,200]},{"id":19,"cells":[208,207,222,223]},{"id":20,"cells":[9,24,23,8]},{"id":21,"cells":[15,30,31,46,61,62]},{"id":22,"cells":[69,70,55,54,39]},{"id":23,"cells":[5,4,19,34,33,18]},{"id":24,"cells":[84,99,114,113]},{"id":25,"cells":[82,67,68,53,38]},{"id":26,"cells":[212,211,196,195]},{"id":27,"cells":[44,59,74,89,88,73]},{"id":28,"cells":[209,194,193,192,191,206]},{"id":29,"cells":[95,96,111,112,97,98,83]}],"blockers":[0,65552,128,67379332,553697288,171999488,512,67117056,1,0,8388608,524288,268437506,67108864,2097152,4194305,268959744,545260580,545391652,0,0,171999272,1048576,0,536887296,1048576,0,257,2048,34603008],"metrics":{"count":30,"cells":170,"free":6,"depth":13,"edges":59,"turns":77}}'::jsonb),
(66,'{"arrows":[{"id":0,"cells":[104,103,102,101,116]},{"id":1,"cells":[196,181,166,151,150,165,180,195]},{"id":2,"cells":[219,220,221,222,223,224,209,208]},{"id":3,"cells":[27,12,13,28,43,44,29]},{"id":4,"cells":[22,37,36,35,34,49,50]},{"id":5,"cells":[24,9,8,7,6]},{"id":6,"cells":[107,106,121,120,135]},{"id":7,"cells":[188,173,172,187]},{"id":8,"cells":[53,52,51,66,67,82,83]},{"id":9,"cells":[145,146,131,132]},{"id":10,"cells":[100,99,84,85]},{"id":11,"cells":[186,201,216,215]},{"id":12,"cells":[158,157,156,141,126,111,96]},{"id":13,"cells":[210,211,212,197,198,213]},{"id":14,"cells":[117,118,133,148,149]},{"id":15,"cells":[122,137,138,153,154,139]},{"id":16,"cells":[81,80,65,64,79,78]},{"id":17,"cells":[11,26,41,42,57,58,59,74]},{"id":18,"cells":[190,189,204,203]},{"id":19,"cells":[207,206,191,192]},{"id":20,"cells":[0,1,16,17,2]},{"id":21,"cells":[140,125,110,109,124,123,108]},{"id":22,"cells":[63,62,47,46,45,30,15]},{"id":23,"cells":[177,178,179,164,163,162,161,176]},{"id":24,"cells":[55,54,69,70]},{"id":25,"cells":[199,184,185,170,169,168,183]},{"id":26,"cells":[73,72,71,86,87]},{"id":27,"cells":[77,92,91,90,75,60]},{"id":28,"cells":[21,20,5,4,3,18,33,32]},{"id":29,"cells":[23,38,39,40,25]}],"blockers":[8913412,8192,34351106,0,16908544,269484032,8194,0,67109888,16384,67108864,8192,268501296,0,0,270598160,134217728,8404997,33564674,0,0,272695296,1048576,524292,67239936,8192,0,5242880,4194304,0],"metrics":{"count":30,"cells":176,"free":8,"depth":10,"edges":53,"turns":78}}'::jsonb),
(67,'{"arrows":[{"id":0,"cells":[210,211,196,195,180,165]},{"id":1,"cells":[104,103,88,89,74,73,58]},{"id":2,"cells":[179,194,209,224,223,222]},{"id":3,"cells":[32,47,46,45,30,15]},{"id":4,"cells":[127,128,129,114,115]},{"id":5,"cells":[136,151,166,167,182,181]},{"id":6,"cells":[199,214,213,212,197]},{"id":7,"cells":[144,143,158,157,142,141,156]},{"id":8,"cells":[107,92,91,106,121]},{"id":9,"cells":[55,54,39,38,23,22,7,6]},{"id":10,"cells":[190,189,204,219]},{"id":11,"cells":[123,124,125,126,111,96,97,112]},{"id":12,"cells":[202,203,188,173,174,159]},{"id":13,"cells":[59,44,43,28,13]},{"id":14,"cells":[81,66,65,50]},{"id":15,"cells":[42,41,26,25,24,9,10]},{"id":16,"cells":[48,49,64,63,62,77,78]},{"id":17,"cells":[116,131,130,145,146]},{"id":18,"cells":[2,1,0]},{"id":19,"cells":[220,221,206,207,208,193]},{"id":20,"cells":[192,177,176,175,160,161]},{"id":21,"cells":[101,102,117,118]},{"id":22,"cells":[149,164,163,162,147,132,133]},{"id":23,"cells":[69,70,71,86]},{"id":24,"cells":[113,98,99,100,85]},{"id":25,"cells":[16,17,18,3,4,19,34,33]},{"id":26,"cells":[84,83,68,53]},{"id":27,"cells":[21,36,35,20]},{"id":28,"cells":[110,109,108,93,94,95,80]},{"id":29,"cells":[172,171,170,185,186,201]}],"blockers":[262152,8192,525377,262144,2228224,1,33882408,536870912,33,33816576,0,536875152,92308112,0,134217728,8192,360726530,4194304,0,6299650,4194304,0,0,3801088,8421888,8,512,0,134234112,0],"metrics":{"count":30,"cells":171,"free":7,"depth":8,"edges":58,"turns":80}}'::jsonb),
(68,'{"arrows":[{"id":0,"cells":[207,192,193,208,223,222,221,220]},{"id":1,"cells":[42,57,58]},{"id":2,"cells":[205,206,191,190,175,174,189]},{"id":3,"cells":[197,196,211,212,213,214,199]},{"id":4,"cells":[219,204,203,218]},{"id":5,"cells":[79,64,65,50,49,34]},{"id":6,"cells":[11,10,25,26]},{"id":7,"cells":[145,130,115,100,85,70]},{"id":8,"cells":[176,161,146,147]},{"id":9,"cells":[78,63,48,33,32,47,62,77]},{"id":10,"cells":[139,138,123,122]},{"id":11,"cells":[24,23,8,7,22,37,36,35]},{"id":12,"cells":[157,158,159,144,129,128,127]},{"id":13,"cells":[86,87,72,73,88]},{"id":14,"cells":[91,76,75,60]},{"id":15,"cells":[89,104,103,102,101,116,131]},{"id":16,"cells":[156,171,172,173,188]},{"id":17,"cells":[61,46,45,30,15]},{"id":18,"cells":[180,165,150,135]},{"id":19,"cells":[29,44,43,28,27,12,13]},{"id":20,"cells":[31,16,17,18,19,4,3,2]},{"id":21,"cells":[119,118,117,132,133]},{"id":22,"cells":[6,5,20,21]},{"id":23,"cells":[166,167,168,153,154,169,184,183]},{"id":24,"cells":[114,113,112,111,110,125,124,109]},{"id":25,"cells":[137,152,151,136,121,120]},{"id":26,"cells":[187,186,185,170,155,140,141,126]},{"id":27,"cells":[108,93,92,107,106,105,90]},{"id":28,"cells":[179,164,149,148,163,178]},{"id":29,"cells":[41,40,55,56,71]}],"blockers":[24,0,16,26215456,0,1048576,524288,536870976,268435456,176161800,33554432,1180192,117441536,270565377,131072,261,16,0,167919616,0,0,0,526400,262144,1048608,0,20973568,147456,1,41221],"metrics":{"count":30,"cells":178,"free":7,"depth":13,"edges":57,"turns":76}}'::jsonb),
(69,'{"arrows":[{"id":0,"cells":[177,176,191,206]},{"id":1,"cells":[221,222,223,224]},{"id":2,"cells":[152,167,166,181]},{"id":3,"cells":[157,142,127,128,113,112]},{"id":4,"cells":[165,180,195]},{"id":5,"cells":[168,153,154,169]},{"id":6,"cells":[12,11,26,25,40,55,54]},{"id":7,"cells":[139,124,123,108,107,92,93]},{"id":8,"cells":[96,111,126,125,140,141,156]},{"id":9,"cells":[74,73,72,57,58,43,42,41]},{"id":10,"cells":[216,217,202,201,186,187,172,171]},{"id":11,"cells":[7,6,5,4,3]},{"id":12,"cells":[62,63,48,47,46,31,30,15]},{"id":13,"cells":[36,37,52,51]},{"id":14,"cells":[212,197,198,199,184,183,182]},{"id":15,"cells":[120,121,106,91,90,75,60,45]},{"id":16,"cells":[1,16,17,18,33,32]},{"id":17,"cells":[97,98,83,68]},{"id":18,"cells":[162,163,164,179,194,209,208,207]},{"id":19,"cells":[200,215,214,213]},{"id":20,"cells":[8,23,38,39,24]},{"id":21,"cells":[204,205,220,219,218]},{"id":22,"cells":[85,100,101,116,131]},{"id":23,"cells":[109,110,95,80,81,82]},{"id":24,"cells":[79,64,49,50,35,20]},{"id":25,"cells":[174,189,188,173,158,143,144,145]},{"id":26,"cells":[59,44,29]},{"id":27,"cells":[138,137,136,135,150,151]},{"id":28,"cells":[149,148,147,132,133]},{"id":29,"cells":[117,118,119,104,103,88,89]}],"blockers":[2,0,0,8421760,0,540672,16822272,549585152,1024,17903680,52,65536,0,16814080,20,4096,4096,1048576,2638865,16384,0,541696,3,541196288,2048,268435456,0,33816876,0,0],"metrics":{"count":30,"cells":172,"free":8,"depth":9,"edges":58,"turns":72}}'::jsonb),
(70,'{"arrows":[{"id":0,"cells":[108,93,94,79,78,63,62,77]},{"id":1,"cells":[187,172,173,188]},{"id":2,"cells":[184,169,170,155,140,141,142,157]},{"id":3,"cells":[152,167,166,181,180,195]},{"id":4,"cells":[163,178,193,192,177]},{"id":5,"cells":[33,18,19,20,21,6,5]},{"id":6,"cells":[113,128,127,112]},{"id":7,"cells":[220,205,190,189,204]},{"id":8,"cells":[37,22,23,24,39]},{"id":9,"cells":[36,51,52,53,68,67]},{"id":10,"cells":[137,136,121,120,135,150,165]},{"id":11,"cells":[105,90,75,76,61,60]},{"id":12,"cells":[168,183,182,197,212,211]},{"id":13,"cells":[174,175,176,191,206,207,222,221]},{"id":14,"cells":[73,58,59,44]},{"id":15,"cells":[81,80,95,110]},{"id":16,"cells":[126,125,124,123,138,139,154]},{"id":17,"cells":[119,104,89,74]},{"id":18,"cells":[213,214,215,200,185,186,201]},{"id":19,"cells":[43,28,29,14]},{"id":20,"cells":[34,35,50,65]},{"id":21,"cells":[209,208,223,224]},{"id":22,"cells":[102,103,118,117,132,133,134,149]},{"id":23,"cells":[40,41,42,57,72,87,88]},{"id":24,"cells":[164,179,194]},{"id":25,"cells":[122,107,92,91,106]},{"id":26,"cells":[13,12,27,26,25,10,9,8]},{"id":27,"cells":[0,15,30,31,32,47,46]},{"id":28,"cells":[96,97,98,83]},{"id":29,"cells":[219,218,203,202,217]}],"blockers":[33559560,536870912,536870914,0,79691776,134217728,268436224,536870912,536879232,1050625,8,0,0,537137280,524288,327684,262148,540672,0,0,360452,0,18874368,131072,2097152,5128,134217760,0,67109632,0],"metrics":{"count":30,"cells":170,"free":8,"depth":9,"edges":50,"turns":77}}'::jsonb),
(71,'{"arrows":[{"id":0,"cells":[4,5,6,7,8,9,24,23]},{"id":1,"cells":[104,89,74,59]},{"id":2,"cells":[137,138,139,154,153]},{"id":3,"cells":[98,83,84,85,100,115,114]},{"id":4,"cells":[150,135,136,121,120]},{"id":5,"cells":[14,13,12,11,10,25,26]},{"id":6,"cells":[102,101,86,71,72]},{"id":7,"cells":[162,161,146,147,148]},{"id":8,"cells":[110,109,124]},{"id":9,"cells":[117,116,131,130,145]},{"id":10,"cells":[125,126,141,142,143,144,159,160]},{"id":11,"cells":[73,58,57,56,55,40,41,42]},{"id":12,"cells":[173,174,189,190,175,176]},{"id":13,"cells":[76,77,62,63,78,79,64]},{"id":14,"cells":[207,222,223,224,209,194,193]},{"id":15,"cells":[16,15,0]},{"id":16,"cells":[50,51,66,67]},{"id":17,"cells":[68,69,54,39,38,37,22,21]},{"id":18,"cells":[92,107,108,123,122]},{"id":19,"cells":[185,170,171,156,155,140]},{"id":20,"cells":[220,221,206,191,192,177,178]},{"id":21,"cells":[213,212,197,198,183,168,169,184]},{"id":22,"cells":[33,34,35,20,19]},{"id":23,"cells":[181,166,167,152,151]},{"id":24,"cells":[165,180,195,210,211,196]},{"id":25,"cells":[111,112,127,128,129]},{"id":26,"cells":[48,47,32,31,46,45,60,61]},{"id":27,"cells":[44,43,28,29]},{"id":28,"cells":[1,2,3,18,17]},{"id":29,"cells":[93,94,95,96,97]}],"blockers":[272793600,134217760,8388624,33816832,0,134217728,2050,0,2097156,1053696,128,134217728,1048576,4194305,28839936,0,133186,272662528,16,541132033,0,0,268468224,16,343973904,512,206914,0,32768,74],"metrics":{"count":30,"cells":174,"free":6,"depth":9,"edges":64,"turns":81}}'::jsonb),
(72,'{"arrows":[{"id":0,"cells":[84,69,70,71,72,73]},{"id":1,"cells":[183,184,185,200]},{"id":2,"cells":[218,217,202,187,172,171,186]},{"id":3,"cells":[108,93,78,77,62,63,64,79]},{"id":4,"cells":[89,88,87,86,101,102]},{"id":5,"cells":[51,36,21,6,5]},{"id":6,"cells":[157,156,141,142,143]},{"id":7,"cells":[38,37,22,7,8]},{"id":8,"cells":[2,17,32,31,16]},{"id":9,"cells":[178,177,192,193,208,207,206]},{"id":10,"cells":[162,163,148,149]},{"id":11,"cells":[40,41,42,43,58,59,74]},{"id":12,"cells":[164,179,194,209,224]},{"id":13,"cells":[115,100,99,98,97,82,83]},{"id":14,"cells":[30,45,46,61,60,75,76]},{"id":15,"cells":[12,13,14,29,44]},{"id":16,"cells":[57,56,55,54,39,24]},{"id":17,"cells":[34,35,20,19,4,3]},{"id":18,"cells":[199,198,213,212]},{"id":19,"cells":[175,160,145,130]},{"id":20,"cells":[150,151,136,137,122,107,106]},{"id":21,"cells":[50,65,66,67,68]},{"id":22,"cells":[195,210,211,196,197,182,181]},{"id":23,"cells":[203,204,219,220,221]},{"id":24,"cells":[118,133,132,147,146,161]},{"id":25,"cells":[125,110,109,94,95,80]},{"id":26,"cells":[170,169,154,139,140]},{"id":27,"cells":[124,123,138]},{"id":28,"cells":[180,165,166,167,168,153,152]},{"id":29,"cells":[81,96,111,112,113,128,127,126]}],"blockers":[2048,0,0,235143170,0,131328,17302528,32768,0,12845062,0,5136,0,17,570433561,7184,0,256,4194304,75777,0,2049,268435456,4096,8389120,2228256,17302592,268697602,1048576,168820736],"metrics":{"count":30,"cells":172,"free":8,"depth":10,"edges":58,"turns":72}}'::jsonb),
(73,'{"arrows":[{"id":0,"cells":[150,165,166,167,168,183,182]},{"id":1,"cells":[169,184,185,170]},{"id":2,"cells":[53,68,69,70,85,86]},{"id":3,"cells":[118,117,116,131,146,161]},{"id":4,"cells":[22,37,38,39,24,25,10,11]},{"id":5,"cells":[81,96,95,94,93,108]},{"id":6,"cells":[129,130,145,144]},{"id":7,"cells":[204,219,220,205,206,221]},{"id":8,"cells":[2,17,16,1,0,15]},{"id":9,"cells":[190,175,174,159,160]},{"id":10,"cells":[158,143,142,127]},{"id":11,"cells":[28,29,14]},{"id":12,"cells":[26,27,12,13]},{"id":13,"cells":[91,92,77,76]},{"id":14,"cells":[222,223,224,209,208,193,178]},{"id":15,"cells":[58,59,74,89,88,87,102,103]},{"id":16,"cells":[44,43,42,57,56,71,72,73]},{"id":17,"cells":[98,99,114,115,100]},{"id":18,"cells":[210,195,196,197,198]},{"id":19,"cells":[173,172,187,202,203,188,189]},{"id":20,"cells":[33,32,31,30,45,46,61,62]},{"id":21,"cells":[147,148,163,162,177,176,191]},{"id":22,"cells":[5,20,19,4,3]},{"id":23,"cells":[90,105,106,121,136,151]},{"id":24,"cells":[111,110,109,124,125,126,141]},{"id":25,"cells":[140,155,156,171]},{"id":26,"cells":[65,66,67,82,83]},{"id":27,"cells":[52,51,36,35,50,49]},{"id":28,"cells":[80,79,78]},{"id":29,"cells":[217,216,215,200,199,214]}],"blockers":[0,524288032,32768,2097280,6144,262145,58721280,0,9699329,2097160,201326608,0,2048,0,2201608,0,32768,20,537411712,2114048,67207172,128,256,262145,570425344,536870912,32772,1048576,8192,0],"metrics":{"count":30,"cells":170,"free":6,"depth":10,"edges":59,"turns":83}}'::jsonb),
(74,'{"arrows":[{"id":0,"cells":[202,187,188,173,172,171,170,185]},{"id":1,"cells":[127,142,157,158,159,174]},{"id":2,"cells":[8,23,24,9,10,11,26]},{"id":3,"cells":[160,161,176,191,206,221,222,207]},{"id":4,"cells":[66,51,50,65]},{"id":5,"cells":[162,147,148,149,164,179,194]},{"id":6,"cells":[87,88,89,104]},{"id":7,"cells":[192,177,178,193]},{"id":8,"cells":[81,80,95,94]},{"id":9,"cells":[96,111,110,109]},{"id":10,"cells":[64,63,78,93,92]},{"id":11,"cells":[82,83,68,67,52,37,38]},{"id":12,"cells":[57,56,41,42]},{"id":13,"cells":[49,34,33,32,31,30,15]},{"id":14,"cells":[201,200,199,184,169,154,153,168]},{"id":15,"cells":[36,21,20,19,4,5,6]},{"id":16,"cells":[126,125,124,123]},{"id":17,"cells":[223,208,209,224]},{"id":18,"cells":[46,45,60,61,76,77,62,47]},{"id":19,"cells":[101,86,71,72,73,74,59,58]},{"id":20,"cells":[156,155,140,139,138]},{"id":21,"cells":[116,117,118]},{"id":22,"cells":[132,131,130,129,128,113,114]},{"id":23,"cells":[14,29,44,43,28]},{"id":24,"cells":[197,182,183,198]},{"id":25,"cells":[135,120,105,106,91,90]},{"id":26,"cells":[167,152,137,136,151,150,165]},{"id":27,"cells":[212,211,196,181,180,195]},{"id":28,"cells":[108,107,122,121]},{"id":29,"cells":[115,100,99,98,97,112]}],"blockers":[16384,0,6819848,6820064,1131265,131072,131104,131072,33555456,301989888,33554432,8392704,8388608,0,16777216,8388612,301989888,0,8192,276496,100663296,0,538968064,0,0,0,134217728,0,33554432,3],"metrics":{"count":30,"cells":171,"free":8,"depth":8,"edges":50,"turns":71}}'::jsonb),
(75,'{"arrows":[{"id":0,"cells":[90,105,120,121,106]},{"id":1,"cells":[130,145,160,175,176]},{"id":2,"cells":[127,112,97,96,81,82]},{"id":3,"cells":[65,80,79,78,77,76,75,60]},{"id":4,"cells":[3,4,5,6,7,22,21]},{"id":5,"cells":[161,146,147,162,163,164,179]},{"id":6,"cells":[57,56,71,86,101]},{"id":7,"cells":[168,153,138,123,108,93]},{"id":8,"cells":[69,54,55,40,41,42]},{"id":9,"cells":[188,189,204,205]},{"id":10,"cells":[165,180,195]},{"id":11,"cells":[167,182,183,198,213,212]},{"id":12,"cells":[29,28,27,26,25,24,9,8]},{"id":13,"cells":[94,95,110,111,126,141,156]},{"id":14,"cells":[208,223,224]},{"id":15,"cells":[157,158,173,174,159,144,143]},{"id":16,"cells":[209,194,193,178,177,192,207]},{"id":17,"cells":[118,117,116,115,100,85,84,99]},{"id":18,"cells":[191,206,221,222]},{"id":19,"cells":[214,199,184,169,170]},{"id":20,"cells":[52,51,36,37,38,39]},{"id":21,"cells":[10,11,12]},{"id":22,"cells":[131,132,133,148,149,134,119]},{"id":23,"cells":[197,196,211,210]},{"id":24,"cells":[48,49,50,35,20,19]},{"id":25,"cells":[200,215,216,217]},{"id":26,"cells":[59,58,73,72,87,102,103]},{"id":27,"cells":[31,32,33,18,17,16,1,0]},{"id":28,"cells":[61,62,47,46,45,30]},{"id":29,"cells":[181,166,151,150,135,136,137,152]}],"blockers":[402653192,65568,67240000,402653184,150994944,81920,4587554,150994968,0,344064,8388608,8388608,134217744,33554432,0,536879232,262144,33280,16384,98338,256,0,67112960,0,134217728,278528,0,0,134217728,8390656],"metrics":{"count":30,"cells":176,"free":6,"depth":8,"edges":51,"turns":67}}'::jsonb),
(76,'{"arrows":[{"id":0,"cells":[139,154,153,152,151,150,135,120]},{"id":1,"cells":[199,198,213,212,211]},{"id":2,"cells":[21,6,5,20]},{"id":3,"cells":[66,67,82,97,112,111]},{"id":4,"cells":[133,148,163,164]},{"id":5,"cells":[100,85,70,71]},{"id":6,"cells":[155,170,171,186,187,172,157,158]},{"id":7,"cells":[207,192,193,194]},{"id":8,"cells":[113,98,83]},{"id":9,"cells":[32,47,62,61,46,31]},{"id":10,"cells":[159,174,173,188,189,190]},{"id":11,"cells":[15,16,17,2,1]},{"id":12,"cells":[64,65,80,81,96]},{"id":13,"cells":[56,55,54,69,68,53,38]},{"id":14,"cells":[138,137,122,107,106,121,136]},{"id":15,"cells":[57,72,73,74,59,44]},{"id":16,"cells":[99,114,129,130,115,116,101]},{"id":17,"cells":[185,200,201,202,203,204]},{"id":18,"cells":[182,197,196,181,180,195,210]},{"id":19,"cells":[131,132,147,146,161,162]},{"id":20,"cells":[224,209,208,223,222]},{"id":21,"cells":[178,177,176,175,160]},{"id":22,"cells":[11,26,41,40,39]},{"id":23,"cells":[145,144,143,142,141,126,127,128]},{"id":24,"cells":[87,88,89,104,119,134,149]},{"id":25,"cells":[220,219,218,217,216,215,214]},{"id":26,"cells":[36,35,50,49,34,33]},{"id":27,"cells":[165,166,167,168,169,184,183]},{"id":28,"cells":[105,90,91,76,75,60,45,30]},{"id":29,"cells":[14,13,12,27,28]}],"blockers":[268437504,262144,100798528,268451840,0,32768,2622480,0,8192,2048,128,0,42074184,0,134479875,536870912,4202528,1048704,0,16,33816578,12656672,335553024,17367056,1048720,262146,268435968,262144,2048,0],"metrics":{"count":30,"cells":177,"free":6,"depth":10,"edges":59,"turns":67}}'::jsonb),
(77,'{"arrows":[{"id":0,"cells":[93,94,95,80,81]},{"id":1,"cells":[43,28,13,14]},{"id":2,"cells":[221,220,205,190,189,204]},{"id":3,"cells":[82,67,52]},{"id":4,"cells":[207,192,193]},{"id":5,"cells":[198,213,212]},{"id":6,"cells":[12,11,26,27,42]},{"id":7,"cells":[72,71,86,101]},{"id":8,"cells":[16,15,0]},{"id":9,"cells":[54,55,56,57,58,59,44,29]},{"id":10,"cells":[70,85,84,69,68]},{"id":11,"cells":[133,148,163,178,177,176,191,206]},{"id":12,"cells":[53,38,23,24,39,40,41]},{"id":13,"cells":[138,153,154,169,168,167,182,197]},{"id":14,"cells":[66,65,50,35,20,19]},{"id":15,"cells":[196,181,180,195]},{"id":16,"cells":[48,33,18,17,2,1]},{"id":17,"cells":[131,116,117,102,103,104,89,74]},{"id":18,"cells":[10,9,8,7,6,5]},{"id":19,"cells":[164,149,134,119]},{"id":20,"cells":[91,92,107,106]},{"id":21,"cells":[127,128,113,112,97,98,83]},{"id":22,"cells":[200,199,184,183]},{"id":23,"cells":[222,223,224,209,208]},{"id":24,"cells":[31,32,47,62,77,76,75,90]},{"id":25,"cells":[156,155,140,141,126,111,110]},{"id":26,"cells":[187,172,173,188,203,202,201]},{"id":27,"cells":[129,144,159,160,145,146]},{"id":28,"cells":[135,120,121,122,123,124,109,108]},{"id":29,"cells":[165,166,151,152]}],"blockers":[2229384,0,0,262144,0,0,8522384,134350852,0,2,16793608,4,578,32,65792,0,256,514,65792,131586,0,267264,40960,71346228,805339136,269484032,4235296,526336,1048576,168306688],"metrics":{"count":30,"cells":166,"free":7,"depth":10,"edges":65,"turns":66}}'::jsonb),
(78,'{"arrows":[{"id":0,"cells":[125,126,141,142,157]},{"id":1,"cells":[108,93,92,77,76,91,90,105]},{"id":2,"cells":[35,20,21,22,23,24,9,8]},{"id":3,"cells":[74,89,104,119,134,133,148,149]},{"id":4,"cells":[42,27,26,11,10,25,40,39]},{"id":5,"cells":[190,175,176,177]},{"id":6,"cells":[174,173,172,187]},{"id":7,"cells":[189,204,205,220,221,222,223]},{"id":8,"cells":[115,130,131,116,101,86,71,72]},{"id":9,"cells":[59,44,43,28,29,14,13]},{"id":10,"cells":[140,155,154,139,124,123,122]},{"id":11,"cells":[117,118,103,88,87]},{"id":12,"cells":[185,184,183,198,213,212,211,210]},{"id":13,"cells":[200,199,214,215,216,201,202,203]},{"id":14,"cells":[4,19,34,49,64,79,78,63]},{"id":15,"cells":[163,162,147,146,161]},{"id":16,"cells":[33,32,31,16,1,0,15]},{"id":17,"cells":[207,208,209,224]},{"id":18,"cells":[96,81,82,67,52,37]},{"id":19,"cells":[160,145,144,129,114,99,100]},{"id":20,"cells":[196,181,180,195]},{"id":21,"cells":[135,136,121,120]},{"id":22,"cells":[54,53,68,69,84,83,98]},{"id":23,"cells":[197,182,167,168,153,152,137,138]},{"id":24,"cells":[186,171,170,169]},{"id":25,"cells":[30,45,60,75]},{"id":26,"cells":[179,178,193,192,191,206]},{"id":27,"cells":[217,218,219]},{"id":28,"cells":[66,51,50,65,80,95,94]},{"id":29,"cells":[165,166,151,150]}],"blockers":[134225984,540020736,81920,0,33898500,67108864,134225920,131072,8,81940,2097152,306462978,0,67240064,65536,67109024,573575170,0,4,2312,4096,0,134225984,558089,545259520,540020738,128,131200,2,0],"metrics":{"count":30,"cells":183,"free":5,"depth":12,"edges":68,"turns":81}}'::jsonb),
(79,'{"arrows":[{"id":0,"cells":[66,51,50,49,48,33,34]},{"id":1,"cells":[147,146,131,130,115,100,99,98]},{"id":2,"cells":[194,209,224]},{"id":3,"cells":[36,37,38,39,40,25,24,23]},{"id":4,"cells":[214,213,212,211,210]},{"id":5,"cells":[79,80,95,96,111,126,141,156]},{"id":6,"cells":[72,73,58,59,44]},{"id":7,"cells":[93,78,77,92,107]},{"id":8,"cells":[55,70,71,56,57,42]},{"id":9,"cells":[160,159,158,143,142,157]},{"id":10,"cells":[148,149,164,179]},{"id":11,"cells":[186,171,172,187]},{"id":12,"cells":[6,5,4,3]},{"id":13,"cells":[173,174,175,190,189]},{"id":14,"cells":[132,133,118,119,134]},{"id":15,"cells":[206,191,192,207]},{"id":16,"cells":[52,53,54,69,84,85,86]},{"id":17,"cells":[217,202,203,218]},{"id":18,"cells":[223,208,193,178,163,162,161,176]},{"id":19,"cells":[216,201,200,199,184,183,198,197]},{"id":20,"cells":[8,7,22,21,20,19,18,17]},{"id":21,"cells":[94,109,124,125,110]},{"id":22,"cells":[122,137,136,151,166,165,180]},{"id":23,"cells":[28,29,14,13,12,11,10,9]},{"id":24,"cells":[30,31,46,47,62,63,64]},{"id":25,"cells":[152,167,182,181,196]},{"id":26,"cells":[185,170,169,168,153,138,123,108]},{"id":27,"cells":[15,16,1,0]},{"id":28,"cells":[74,89,88,87,102,117]},{"id":29,"cells":[83,68,67,82]}],"blockers":[328,2097312,0,135266304,0,526336,8388608,38273040,8388608,133120,4,131072,134217728,105383936,1028,0,268435456,0,32768,33554432,134217728,1052705,16,135270400,805372225,16,17830017,0,311298,133632],"metrics":{"count":30,"cells":176,"free":5,"depth":12,"edges":59,"turns":69}}'::jsonb),
(80,'{"arrows":[{"id":0,"cells":[59,74,89,104,119]},{"id":1,"cells":[93,78,63,62]},{"id":2,"cells":[177,178,179,164,163,148]},{"id":3,"cells":[224,209,208,207,206,191,192]},{"id":4,"cells":[33,34,35,50,49,64,65,66]},{"id":5,"cells":[0,1,2,3,4,5,20,19]},{"id":6,"cells":[198,183,168,167]},{"id":7,"cells":[68,53,54,39,24]},{"id":8,"cells":[81,96,97,98,113]},{"id":9,"cells":[15,16,17,32,47,46]},{"id":10,"cells":[58,43,42,57,72,87,86,101]},{"id":11,"cells":[212,213,214,215,216,201]},{"id":12,"cells":[176,175,160,159,174,189,190]},{"id":13,"cells":[67,52,51,36,21,22,37,38]},{"id":14,"cells":[199,184,185,170,169]},{"id":15,"cells":[204,205,220,221,222,223]},{"id":16,"cells":[75,76,61,60]},{"id":17,"cells":[102,117,132,131,146]},{"id":18,"cells":[108,107,106,105,90,91,92,77]},{"id":19,"cells":[116,115,130,129,128,143,158]},{"id":20,"cells":[140,125,126,111,110,95]},{"id":21,"cells":[181,180,195,210,211,196,197,182]},{"id":22,"cells":[13,12,27,28]},{"id":23,"cells":[154,155,156,157,172,171]},{"id":24,"cells":[79,94,109,124,139]},{"id":25,"cells":[153,138,137,136,151,150,135]},{"id":26,"cells":[123,122,121,120]},{"id":27,"cells":[173,188,203]},{"id":28,"cells":[82,83,84,69,70,55]},{"id":29,"cells":[71,56,41,40,25,26]}],"blockers":[12,65536,4195328,0,805315713,512,0,0,134742016,0,692232,9445648,8,536872064,64,8,0,36872,546,134217728,48,100926050,0,16448,8407040,67437088,0,0,536870912,4194304],"metrics":{"count":30,"cells":177,"free":8,"depth":10,"edges":58,"turns":72}}'::jsonb),
(81,'{"arrows":[{"id":0,"cells":[113,128,127,142,141]},{"id":1,"cells":[221,220,205,190,175,160,145]},{"id":2,"cells":[13,28,29,14]},{"id":3,"cells":[80,79,64,49,34,19]},{"id":4,"cells":[110,95,94,93,92,77,78]},{"id":5,"cells":[210,211,196,195,180,181]},{"id":6,"cells":[31,46,45,60,61,62,63,48]},{"id":7,"cells":[103,88,73,74,59,44]},{"id":8,"cells":[216,217,218,203,204,219]},{"id":9,"cells":[22,23,8,9,10]},{"id":10,"cells":[151,152,167,182,183,198]},{"id":11,"cells":[112,111,96,81,82,97,98]},{"id":12,"cells":[164,179,178,193,194]},{"id":13,"cells":[0,1,2,17]},{"id":14,"cells":[171,170,169,184]},{"id":15,"cells":[119,118,133,132,131,146,161,176]},{"id":16,"cells":[200,201,202,187,188]},{"id":17,"cells":[137,138,139,154]},{"id":18,"cells":[47,32,33,18]},{"id":19,"cells":[69,84,99,114,129,130,115]},{"id":20,"cells":[27,42,41,56,71,86,85,70]},{"id":21,"cells":[107,108,109,124,125,126]},{"id":22,"cells":[222,223,224,209,208,207,206]},{"id":23,"cells":[100,101,102,87,72,57,58]},{"id":24,"cells":[192,177,162,163]},{"id":25,"cells":[39,24,25,26,11,12]},{"id":26,"cells":[50,35,36,51,52,67,66,65]},{"id":27,"cells":[143,158,157,172,173,174,189]},{"id":28,"cells":[40,55,54,53,38,37]},{"id":29,"cells":[136,121,106,105,90,91,76,75]}],"blockers":[537001984,311951872,0,0,9963656,151081986,262144,4,0,33554436,0,8913024,0,2491472,0,4194306,150999042,16384,0,311427584,301990400,557057,66850,128,4096,4,72,256,67371080,0],"metrics":{"count":30,"cells":181,"free":8,"depth":13,"edges":67,"turns":78}}'::jsonb),
(82,'{"arrows":[{"id":0,"cells":[0,15,30,45,46,47]},{"id":1,"cells":[88,87,86,71,56,57,42]},{"id":2,"cells":[25,24,39,54]},{"id":3,"cells":[44,59,74,89]},{"id":4,"cells":[123,108,109,110,111,96]},{"id":5,"cells":[153,152,167,182,183,168,169,184]},{"id":6,"cells":[128,143,142,141,156,171,170,185]},{"id":7,"cells":[29,28,27,12,13]},{"id":8,"cells":[41,26,11,10,9,8]},{"id":9,"cells":[173,158,159,174]},{"id":10,"cells":[149,164,163,162,161,160,175,176]},{"id":11,"cells":[33,34,35,50,65,64,79,94]},{"id":12,"cells":[1,16,31,32,17]},{"id":13,"cells":[194,193,192,191,206,221,222]},{"id":14,"cells":[177,178,179]},{"id":15,"cells":[53,38,37,36,21]},{"id":16,"cells":[7,6,5,20,19,4]},{"id":17,"cells":[209,208,223,224]},{"id":18,"cells":[84,69,70,85]},{"id":19,"cells":[212,211,196,181]},{"id":20,"cells":[125,124,139,140,155]},{"id":21,"cells":[200,199,198,213]},{"id":22,"cells":[98,99,100,101,116,117,132,133]},{"id":23,"cells":[217,218,203,188,189,204]},{"id":24,"cells":[68,67,66,51]},{"id":25,"cells":[195,180,165,166,151,136,121,106]},{"id":26,"cells":[145,144,129,130]},{"id":27,"cells":[91,76,75,60,61,62,63,78]},{"id":28,"cells":[214,215,216,201,186,187,202]},{"id":29,"cells":[104,119,118,103]}],"blockers":[16812046,128,79954432,537027584,16875520,270532608,270532608,0,69633,8388608,16384,271581232,0,131072,0,65536,0,0,71304192,167776257,270532672,0,0,0,98304,134221825,4194304,2097200,8388608,130],"metrics":{"count":30,"cells":170,"free":8,"depth":8,"edges":58,"turns":66}}'::jsonb),
(83,'{"arrows":[{"id":0,"cells":[223,208,209,224]},{"id":1,"cells":[63,48,49]},{"id":2,"cells":[154,153,152,137,136,121,120,105]},{"id":3,"cells":[72,87,86,85,84,83,98,97]},{"id":4,"cells":[9,10,11,26,41,42,57,58]},{"id":5,"cells":[200,185,186,171,156,157]},{"id":6,"cells":[128,129,114,99,100,101,102]},{"id":7,"cells":[62,77,78,79,64,65,80]},{"id":8,"cells":[14,29,28,13,12,27]},{"id":9,"cells":[195,180,165,150,135]},{"id":10,"cells":[76,75,60,45,46,47,32,31]},{"id":11,"cells":[218,219,204,205,206,221]},{"id":12,"cells":[96,95,110,111,112]},{"id":13,"cells":[71,70,55,56]},{"id":14,"cells":[131,130,115,116]},{"id":15,"cells":[118,103,88,73,74]},{"id":16,"cells":[181,182,167,168,183,198,213,212]},{"id":17,"cells":[123,108,93,92,91]},{"id":18,"cells":[201,202,217,216,215,214]},{"id":19,"cells":[158,143,142,141]},{"id":20,"cells":[222,207,192,177,176,191,190,189]},{"id":21,"cells":[50,51,52,53,54]},{"id":22,"cells":[197,196,211]},{"id":23,"cells":[30,15,0]},{"id":24,"cells":[164,179,194]},{"id":25,"cells":[163,148,133,134,149]},{"id":26,"cells":[203,188,187,172]},{"id":27,"cells":[40,39,38,37,36,35,34]},{"id":28,"cells":[33,18,19,20,21,22,7,6]},{"id":29,"cells":[4,3,2,17,16]}],"blockers":[0,2105360,8389632,135168,0,50855936,32768,266272,1048664,8389636,8388608,0,49216,16,32768,0,4194304,0,4259840,516,67174944,8208,0,0,1,16777217,405278760,276825088,545259520,8388608],"metrics":{"count":30,"cells":168,"free":7,"depth":9,"edges":54,"turns":63}}'::jsonb),
(84,'{"arrows":[{"id":0,"cells":[128,143,142,141,156,171]},{"id":1,"cells":[52,37,22,7,8]},{"id":2,"cells":[204,203,202,217,218]},{"id":3,"cells":[152,153,168,183,198,213,214,215]},{"id":4,"cells":[30,15,16,1]},{"id":5,"cells":[17,18,33,48,63,64,49,50]},{"id":6,"cells":[10,25,40,39,24]},{"id":7,"cells":[38,53,68,69,54]},{"id":8,"cells":[86,71,56,57,58,59,44]},{"id":9,"cells":[35,36,21,20,5,4]},{"id":10,"cells":[125,124,123,108,93,92,107,106]},{"id":11,"cells":[121,122,137,138,139,154,155,140]},{"id":12,"cells":[47,62,61,60,45,46,31]},{"id":13,"cells":[90,91,76,75]},{"id":14,"cells":[145,144,159,158]},{"id":15,"cells":[116,115,100,85,70,55]},{"id":16,"cells":[94,79,78,77]},{"id":17,"cells":[182,167,166,151,136,135,120,105]},{"id":18,"cells":[193,178,163,164,179]},{"id":19,"cells":[222,223,208,209]},{"id":20,"cells":[199,200,185,186,201]},{"id":21,"cells":[83,84,99,114,129,130,131]},{"id":22,"cells":[102,87,72,73]},{"id":23,"cells":[95,96,111,110,109]},{"id":24,"cells":[98,97,82,81,80,65]},{"id":25,"cells":[147,148,133,132,117,118]},{"id":26,"cells":[12,11,26,41,42,27,28,43]},{"id":27,"cells":[150,165,180,181,196,211,212]},{"id":28,"cells":[219,220,205,190,175,160,161,176]},{"id":29,"cells":[221,206,191,192,207]}],"blockers":[1048576,67108928,805830656,805830660,0,33154,0,64,0,16,131072,25167392,16,0,134350857,64,8192,12304,524288,0,0,33554432,0,132096,544,0,38535424,805830668,536870912,524288],"metrics":{"count":30,"cells":178,"free":8,"depth":8,"edges":51,"turns":78}}'::jsonb),
(85,'{"arrows":[{"id":0,"cells":[72,87,88,73,58,43,44]},{"id":1,"cells":[69,84,85,100,99,114,115]},{"id":2,"cells":[188,203,218]},{"id":3,"cells":[62,77,76,61]},{"id":4,"cells":[207,206,205,204,219,220,221]},{"id":5,"cells":[33,48,63,78,79,94,93,92]},{"id":6,"cells":[195,180,165,150,135,136,137,122]},{"id":7,"cells":[89,104,103,102,117,132,131,146]},{"id":8,"cells":[197,182,181,196]},{"id":9,"cells":[138,123,124,109,110,125]},{"id":10,"cells":[192,191,190,189]},{"id":11,"cells":[153,152,151,166]},{"id":12,"cells":[177,178,163,164,179,194,193,208]},{"id":13,"cells":[17,2,3,4,5,20]},{"id":14,"cells":[173,172,187,186,201,200,215,216]},{"id":15,"cells":[155,170,185,184,199]},{"id":16,"cells":[13,14,29,28,27,26,41,42]},{"id":17,"cells":[30,15,16,1]},{"id":18,"cells":[212,213,198,183,168,167]},{"id":19,"cells":[162,161,160,145,130,129,128,127]},{"id":20,"cells":[60,75,90,105,120,121,106]},{"id":21,"cells":[24,25,10,11]},{"id":22,"cells":[45,46,47,32,31]},{"id":23,"cells":[97,98,83,68,53,38]},{"id":24,"cells":[222,223,224]},{"id":25,"cells":[96,111,126,141,140,139,154]},{"id":26,"cells":[34,49,64,65,66,51,52]},{"id":27,"cells":[148,133,118,119,134]},{"id":28,"cells":[8,7,22,37,36,21]},{"id":29,"cells":[57,56,71,70,55]}],"blockers":[0,134217856,0,4325376,16777216,1048576,4202536,525328,0,33603584,311620,256,16777216,100712960,16777236,0,1,0,2112,34603584,4325384,65536,131072,268435456,0,32768,545259521,16781312,0,2097152],"metrics":{"count":30,"cells":178,"free":7,"depth":11,"edges":52,"turns":73}}'::jsonb),
(86,'{"arrows":[{"id":0,"cells":[53,54,39,38,23,22,21]},{"id":1,"cells":[147,146,131,132]},{"id":2,"cells":[143,128,129,130]},{"id":3,"cells":[81,66,67,68,83,84,85,100]},{"id":4,"cells":[196,181,166,165]},{"id":5,"cells":[172,157,156,155,154,169]},{"id":6,"cells":[45,60,61,62,77,76]},{"id":7,"cells":[7,8,9,24,25,26]},{"id":8,"cells":[221,220,205,204,189,174,175]},{"id":9,"cells":[140,139,138,153,152]},{"id":10,"cells":[6,5,4,3,2]},{"id":11,"cells":[173,188,203,202,201,216,217]},{"id":12,"cells":[150,151,136,121,120]},{"id":13,"cells":[164,149,148,163,162,161,160]},{"id":14,"cells":[195,210,211,212,197,182,167]},{"id":15,"cells":[191,176,177,178]},{"id":16,"cells":[72,73,74,59,58,43,42,27]},{"id":17,"cells":[145,144,159,158]},{"id":18,"cells":[50,49,64,63]},{"id":19,"cells":[33,48,47,46]},{"id":20,"cells":[224,209,208,193]},{"id":21,"cells":[44,29,14]},{"id":22,"cells":[124,125,126,141,142,127]},{"id":23,"cells":[118,103,104,89]},{"id":24,"cells":[94,95,80,65]},{"id":25,"cells":[32,17,16,31,30,15]},{"id":26,"cells":[10,11,12,13]},{"id":27,"cells":[198,199,184,185,200,215,214,213]},{"id":28,"cells":[18,19,20,35,36,37,52,51]},{"id":29,"cells":[96,111,110,109,108,93,78,79]}],"blockers":[301989888,0,2,139524,0,134217728,0,2162688,32768,4096,0,1048832,0,135712,34080320,0,67108864,4640,64,64,75603968,0,268435593,2162688,268698624,0,2097152,16384,786496,25165832],"metrics":{"count":30,"cells":167,"free":8,"depth":9,"edges":51,"turns":69}}'::jsonb),
(87,'{"arrows":[{"id":0,"cells":[147,148,133,118,119,104]},{"id":1,"cells":[29,28,13,14]},{"id":2,"cells":[112,97,98,113,128,129,114]},{"id":3,"cells":[89,74,73,58,59,44]},{"id":4,"cells":[191,190,175,176,177]},{"id":5,"cells":[189,188,173,158]},{"id":6,"cells":[172,187,202,203,218,219]},{"id":7,"cells":[100,115,130,145,144,159]},{"id":8,"cells":[51,36,35,34,19,20,5,6]},{"id":9,"cells":[116,117,102,103,88]},{"id":10,"cells":[54,69,70,85,84,83,68,53]},{"id":11,"cells":[25,24,39,38,23]},{"id":12,"cells":[204,205,220,221]},{"id":13,"cells":[207,192,193,194,179,164]},{"id":14,"cells":[160,161,146,131]},{"id":15,"cells":[2,1,0,15,30]},{"id":16,"cells":[153,168,167,182,197,212,213]},{"id":17,"cells":[56,55,40,41,26,11,12,27]},{"id":18,"cells":[184,185,170,171,156,141,126,111]},{"id":19,"cells":[71,72,57,42,43]},{"id":20,"cells":[222,223,208,209,224]},{"id":21,"cells":[125,140,139,138]},{"id":22,"cells":[52,37,22]},{"id":23,"cells":[211,210,195,180,181]},{"id":24,"cells":[17,16,31,32,33,18,3,4]},{"id":25,"cells":[49,48,63,78,93,92,77,62]},{"id":26,"cells":[95,110,109,108,123,124]},{"id":27,"cells":[80,81,82,67]},{"id":28,"cells":[198,199,214,215]},{"id":29,"cells":[135,150,151,136,121,120]}],"blockers":[10,0,3072,2,8192,3076,1052672,4192,131074,524298,2048,0,1048576,11,655872,545259520,269488192,1581585,134217984,8,0,536870912,0,335984,131330,16809984,2375813,4194304,1052736,0],"metrics":{"count":30,"cells":170,"free":5,"depth":11,"edges":64,"turns":77}}'::jsonb),
(88,'{"arrows":[{"id":0,"cells":[67,68,69,70,55,40,41]},{"id":1,"cells":[127,128,113,112,97,96,81]},{"id":2,"cells":[93,78,79,94,109,108]},{"id":3,"cells":[168,169,170,171,186]},{"id":4,"cells":[180,195,210]},{"id":5,"cells":[27,42,43,44,29]},{"id":6,"cells":[12,13,14]},{"id":7,"cells":[165,166,181,196]},{"id":8,"cells":[200,185,184,183,198,213,212]},{"id":9,"cells":[205,206,221]},{"id":10,"cells":[16,31,46,45,60]},{"id":11,"cells":[100,85,84,83,82]},{"id":12,"cells":[220,219,218,203,204]},{"id":13,"cells":[47,62,63,64,65,66,51,36]},{"id":14,"cells":[224,223,208,193,178,177,192,207]},{"id":15,"cells":[164,149,148,133,132,147,162]},{"id":16,"cells":[120,135,150,151,136,137,152]},{"id":17,"cells":[102,103,88,89]},{"id":18,"cells":[121,106,107,122,123,124]},{"id":19,"cells":[176,191,190,189,174,159,158,173]},{"id":20,"cells":[22,23,8,9,24,39,54]},{"id":21,"cells":[117,118,119,104]},{"id":22,"cells":[114,129,144,143,142]},{"id":23,"cells":[187,172,157,156,141,126]},{"id":24,"cells":[17,2,3,18,33,34,49]},{"id":25,"cells":[125,140,155,154]},{"id":26,"cells":[26,25,10,11]},{"id":27,"cells":[92,77,76,61]},{"id":28,"cells":[7,6,5,20,19,4]},{"id":29,"cells":[87,72,73,74,59,58,57]}],"blockers":[32,268443648,262144,0,0,64,0,0,16,0,65680,134217734,16896,268435456,0,16384,256,0,46170114,4096,4724737,537002080,42008576,268443650,33825036,65536,64,1024,0,17835009],"metrics":{"count":30,"cells":167,"free":8,"depth":11,"edges":52,"turns":67}}'::jsonb),
(89,'{"arrows":[{"id":0,"cells":[172,171,186,187,202,217,218]},{"id":1,"cells":[33,18,17,16,15,30]},{"id":2,"cells":[210,211,196,195]},{"id":3,"cells":[143,128,129,144,145,146,161,160]},{"id":4,"cells":[167,168,153,138,139,124,109,108]},{"id":5,"cells":[221,220,205,204,219]},{"id":6,"cells":[224,209,194,179,164,163]},{"id":7,"cells":[76,91,106,105]},{"id":8,"cells":[118,117,102,101,86,71]},{"id":9,"cells":[48,47,46]},{"id":10,"cells":[169,184,183,182,197]},{"id":11,"cells":[120,135,150,151,166,181]},{"id":12,"cells":[119,134,149,148,147,162,177]},{"id":13,"cells":[127,126,125,140,141,142,157,156]},{"id":14,"cells":[222,207,192,191,176,175,190]},{"id":15,"cells":[69,68,53,54,55,56,41]},{"id":16,"cells":[0,1,2,3]},{"id":17,"cells":[107,92,93,94,95,110,111,96]},{"id":18,"cells":[188,173,158,159,174]},{"id":19,"cells":[12,27,28,13,14,29]},{"id":20,"cells":[77,78,79,80,81,66,51]},{"id":21,"cells":[178,193,208,223]},{"id":22,"cells":[49,50,35,34]},{"id":23,"cells":[83,84,99,98,113]},{"id":24,"cells":[75,60,61,62,63,64]},{"id":25,"cells":[112,97,82,67,52]},{"id":26,"cells":[42,43,44,59,58,57,72,87]},{"id":27,"cells":[6,7,8,23,24,39,40,25]},{"id":28,"cells":[123,122,137,152]},{"id":29,"cells":[154,155,170,185,200,199,198]}],"blockers":[2113632,16779396,0,805578768,131200,0,805582872,0,32768,0,0,4,16384,805308432,32,0,134742016,135266304,32,67113024,134217728,0,2,262153,101744896,134217728,20736,0,1040,1028],"metrics":{"count":30,"cells":178,"free":8,"depth":10,"edges":58,"turns":70}}'::jsonb),
(90,'{"arrows":[{"id":0,"cells":[42,27,28,13,14]},{"id":1,"cells":[10,25,40,41]},{"id":2,"cells":[187,172,171,170,185,186,201]},{"id":3,"cells":[61,60,75,90,105,120]},{"id":4,"cells":[152,167,168,183,184,169]},{"id":5,"cells":[216,217,202,203,218]},{"id":6,"cells":[165,180,195]},{"id":7,"cells":[30,45,46,47]},{"id":8,"cells":[62,77,92,91]},{"id":9,"cells":[4,19,34,49,64,65,50]},{"id":10,"cells":[96,81,66,67,52,37]},{"id":11,"cells":[144,145,130,115,116]},{"id":12,"cells":[164,179,178,177,176]},{"id":13,"cells":[219,220,221,206,205,190,191]},{"id":14,"cells":[15,0,1,16,17]},{"id":15,"cells":[21,22,7,8,23,24,39]},{"id":16,"cells":[140,139,124,123,108,93]},{"id":17,"cells":[103,118,119,104,89,74,59]},{"id":18,"cells":[134,133,148,149]},{"id":19,"cells":[110,109,94,79,78,63,48]},{"id":20,"cells":[88,87,102,117,132,131,146,147]},{"id":21,"cells":[151,150,135,136,121,122]},{"id":22,"cells":[129,128,127,112,111,126]},{"id":23,"cells":[215,214,213,198,197,182,181,166]},{"id":24,"cells":[204,189,188,173,174,175,160,159]},{"id":25,"cells":[31,32,33,18]},{"id":26,"cells":[71,72,57,58,43]},{"id":27,"cells":[194,193,192,207,208]},{"id":28,"cells":[51,36,35,20,5]},{"id":29,"cells":[157,158,143,142,141,156]}],"blockers":[0,67108865,32,2097216,590336,0,0,336201216,8,268435456,32768,1179648,25165908,134217728,302023171,20981760,34078720,1,0,33554432,262144,5572608,536870948,35668360,538968080,0,1,0,0,36],"metrics":{"count":30,"cells":171,"free":7,"depth":11,"edges":60,"turns":79}}'::jsonb),
(91,'{"arrows":[{"id":0,"cells":[29,28,43,42,41]},{"id":1,"cells":[159,174,189]},{"id":2,"cells":[140,141,126,127,112,113,128,129]},{"id":3,"cells":[181,166,151,136]},{"id":4,"cells":[147,148,133,134]},{"id":5,"cells":[156,155,170,185,184,169,154,153]},{"id":6,"cells":[46,45,60,61,62]},{"id":7,"cells":[7,8,23,24,9,10]},{"id":8,"cells":[167,152,137,122,107,108,93,78]},{"id":9,"cells":[220,221,222,223]},{"id":10,"cells":[94,95,110,125,124,123,138,139]},{"id":11,"cells":[205,206,191,176,161,162,177]},{"id":12,"cells":[193,194,179,178,163,164,149]},{"id":13,"cells":[119,104,89,88,87,86,71,72]},{"id":14,"cells":[22,21,36,51]},{"id":15,"cells":[70,85,84,83,82,81,96,97]},{"id":16,"cells":[54,53,52,67,68,69]},{"id":17,"cells":[40,55,56,57,58,73,74]},{"id":18,"cells":[16,31,30,15,0]},{"id":19,"cells":[5,20,35,34,19,4,3]},{"id":20,"cells":[144,143,158,157,172,171,186]},{"id":21,"cells":[135,150,165]},{"id":22,"cells":[66,65,64,49,48,33]},{"id":23,"cells":[32,17,2,1]},{"id":24,"cells":[98,99,114,115,130,131,132]},{"id":25,"cells":[213,198,197,182,183,168]},{"id":26,"cells":[27,26,11,12,13]},{"id":27,"cells":[146,145,160,175]},{"id":28,"cells":[75,76,91,90,105,120]},{"id":29,"cells":[188,203,202,201,216,217]}],"blockers":[13516800,0,16777232,277086272,0,2097416,4431872,67108864,4718592,0,135270420,512,139281,131072,542146596,16785408,172032,0,0,8650752,536870912,0,524288,262144,16,4719904,0,2560,2097152,512],"metrics":{"count":30,"cells":176,"free":7,"depth":12,"edges":60,"turns":77}}'::jsonb),
(92,'{"arrows":[{"id":0,"cells":[89,74,73,72,57,58]},{"id":1,"cells":[65,64,79,78]},{"id":2,"cells":[39,38,37,36,51,52]},{"id":3,"cells":[113,98,99,100,85,86,71,56]},{"id":4,"cells":[27,42,43,44,29,14,13]},{"id":5,"cells":[46,45,30,31,16,15]},{"id":6,"cells":[131,116,117,118]},{"id":7,"cells":[119,104,103,102,87,88]},{"id":8,"cells":[94,93,92,107,106]},{"id":9,"cells":[201,216,217,218]},{"id":10,"cells":[130,145,144,159,174,173]},{"id":11,"cells":[0,1,2,3,18]},{"id":12,"cells":[53,54,69,84,83,68,67]},{"id":13,"cells":[219,220,205,204,203,188]},{"id":14,"cells":[198,183,184,199,200,215,214]},{"id":15,"cells":[132,133,134]},{"id":16,"cells":[91,76,77,62,63,48,47]},{"id":17,"cells":[8,23,24,25,40,41,26]},{"id":18,"cells":[149,164,179,194,193,178,163]},{"id":19,"cells":[192,191,190,189]},{"id":20,"cells":[197,212,211,196,181,166,165,180]},{"id":21,"cells":[95,110,125,124,109,108]},{"id":22,"cells":[150,135,136,151,152,137,122,123]},{"id":23,"cells":[22,7,6,5,4]},{"id":24,"cells":[19,34,33,32]},{"id":25,"cells":[157,156,155,154,153]},{"id":26,"cells":[143,128,129,114,115]},{"id":27,"cells":[175,176,161,146,147,162]},{"id":28,"cells":[222,221,206,207,208]},{"id":29,"cells":[169,168,167,182]}],"blockers":[0,65536,4105,131072,8521728,0,128,1,0,268443648,537919488,593576194,65538,67245068,1048576,0,32,0,32977,537944064,0,256,69239872,2048,32,4194304,192,268959744,0,1048576],"metrics":{"count":30,"cells":171,"free":7,"depth":10,"edges":56,"turns":75}}'::jsonb),
(93,'{"arrows":[{"id":0,"cells":[205,190,189,204,219,220,221]},{"id":1,"cells":[78,63,48,47,32]},{"id":2,"cells":[84,83,98,113,112,111]},{"id":3,"cells":[72,71,86,85,100,115,130]},{"id":4,"cells":[179,178,177,192]},{"id":5,"cells":[0,1,2,17,16]},{"id":6,"cells":[132,131,116,101,102]},{"id":7,"cells":[82,97,96,95,110,109]},{"id":8,"cells":[153,154,155,156,171]},{"id":9,"cells":[210,211,212,213,198,197,196]},{"id":10,"cells":[90,91,92,77]},{"id":11,"cells":[122,123,108,107]},{"id":12,"cells":[167,152,137,136,135,120]},{"id":13,"cells":[69,70,55,56,41,26,11,10]},{"id":14,"cells":[121,106,105]},{"id":15,"cells":[188,203,218,217,216]},{"id":16,"cells":[7,6,21,36,51,50,35]},{"id":17,"cells":[29,28,27,12,13]},{"id":18,"cells":[20,19,4,3,18,33]},{"id":19,"cells":[194,209,208,207,206]},{"id":20,"cells":[172,187,202,201,186,185,200]},{"id":21,"cells":[141,142,143,128,129,114,99]},{"id":22,"cells":[182,183,168,169,184,199]},{"id":23,"cells":[22,37,38,23]},{"id":24,"cells":[195,180,181,166,165,150]},{"id":25,"cells":[163,148,133,134,149]},{"id":26,"cells":[222,223,224]},{"id":27,"cells":[157,158,173,174,159,160,145,146]},{"id":28,"cells":[89,74,59,44,43,58,57,42]},{"id":29,"cells":[68,53,54,39,40]}],"blockers":[67108864,32,18560,134217729,67633152,0,0,18432,1081344,16777216,34,16384,17440,327712,0,512,262144,0,4197122,22053377,0,536879108,0,0,21536,67633168,0,33554432,131072,268443648],"metrics":{"count":30,"cells":169,"free":8,"depth":13,"edges":50,"turns":72}}'::jsonb),
(94,'{"arrows":[{"id":0,"cells":[9,8,7,22,21,6]},{"id":1,"cells":[56,57,42]},{"id":2,"cells":[173,158,157,142,141,126]},{"id":3,"cells":[148,147,162,161,160,159,174]},{"id":4,"cells":[58,73,72,71,70]},{"id":5,"cells":[99,98,113,112,111,96]},{"id":6,"cells":[31,30,15,16,17,2,1]},{"id":7,"cells":[181,182,197,198,213,212]},{"id":8,"cells":[44,29,28,27,26,25,10,11]},{"id":9,"cells":[163,164,149,134,133,132,117,118]},{"id":10,"cells":[136,151,152,153,138,123,108]},{"id":11,"cells":[5,4,3,18,19,20,35,34]},{"id":12,"cells":[165,166,167,168,169,184,183]},{"id":13,"cells":[69,68,53,54,55,40,41]},{"id":14,"cells":[185,200,201,202,217,218,219,220]},{"id":15,"cells":[209,208,207,206,221,222]},{"id":16,"cells":[86,87,88]},{"id":17,"cells":[82,83,84,85]},{"id":18,"cells":[12,13,14]},{"id":19,"cells":[37,52,67,66,65,50,51,36]},{"id":20,"cells":[180,195,196,211,210]},{"id":21,"cells":[150,135,120,105,106,121]},{"id":22,"cells":[194,179,178,193,192,177,176]},{"id":23,"cells":[190,205,204,203,188]},{"id":24,"cells":[91,76,61,60,45]},{"id":25,"cells":[77,62,47,32]},{"id":26,"cells":[170,171,156,155,154]},{"id":27,"cells":[104,103,102,101,116,131,146]},{"id":28,"cells":[80,95,94,79,64,49,48]},{"id":29,"cells":[23,38,39,24]}],"blockers":[0,262400,524321,8404992,319299584,524289,0,1048576,262144,0,268437504,33554496,1048704,258,32768,0,0,65536,0,1,0,1053824,67112972,537010213,64,64,2098176,4227080,50331648,1],"metrics":{"count":30,"cells":178,"free":7,"depth":8,"edges":51,"turns":73}}'::jsonb),
(95,'{"arrows":[{"id":0,"cells":[216,201,186,171,156,155,140]},{"id":1,"cells":[218,217,202,187,188,189]},{"id":2,"cells":[44,29,14,13]},{"id":3,"cells":[148,147,146,161,162,177,192,193]},{"id":4,"cells":[196,197,212,211,210]},{"id":5,"cells":[96,97,82,83,98,113,114,115]},{"id":6,"cells":[170,185,200,215,214]},{"id":7,"cells":[133,134,149,164,163,178]},{"id":8,"cells":[61,46,31,30]},{"id":9,"cells":[110,95,80,81,66,67,52]},{"id":10,"cells":[7,6,5,20,19,4]},{"id":11,"cells":[143,128,129,130,131,132]},{"id":12,"cells":[15,0,1,2,3,18,33,32]},{"id":13,"cells":[179,194,209]},{"id":14,"cells":[48,63,78,93,108,109,94]},{"id":15,"cells":[136,151,166,181,180,195]},{"id":16,"cells":[135,120,105,90]},{"id":17,"cells":[121,106,107,92,91]},{"id":18,"cells":[122,137,138,153,152]},{"id":19,"cells":[9,24,39,54,53,68]},{"id":20,"cells":[206,221,220,219,204,203]},{"id":21,"cells":[182,183,184,199,198,213]},{"id":22,"cells":[167,168,169,154,139,124,123]},{"id":23,"cells":[62,77,76,75,60]},{"id":24,"cells":[85,86,101,116]},{"id":25,"cells":[73,58,57,42,27,28]},{"id":26,"cells":[37,36,51,50]},{"id":27,"cells":[26,25,40,55,56]},{"id":28,"cells":[175,174,173,158,159,160,145,144]},{"id":29,"cells":[79,64,49,34]}],"blockers":[67110400,8200,529408,8192,0,16777216,2097168,8,0,67109888,0,128,256,0,536871936,16,8392960,65536,32768,269486114,2130003,0,458752,4352,1050632,4,536887552,33554432,4556801,1024],"metrics":{"count":30,"cells":171,"free":5,"depth":13,"edges":56,"turns":65}}'::jsonb),
(96,'{"arrows":[{"id":0,"cells":[151,136,135,150]},{"id":1,"cells":[25,26,41,42,57,56,71]},{"id":2,"cells":[149,164,179,178]},{"id":3,"cells":[60,61,46,45]},{"id":4,"cells":[43,44,29,14,13,12]},{"id":5,"cells":[163,148,133,134]},{"id":6,"cells":[92,91,106,105]},{"id":7,"cells":[197,212,213,214,215,216]},{"id":8,"cells":[1,2,17,32,33,34,49,48]},{"id":9,"cells":[132,147,162,177,192,207]},{"id":10,"cells":[50,35,36,37,22]},{"id":11,"cells":[165,180,195]},{"id":12,"cells":[6,21,20,5]},{"id":13,"cells":[23,38,53,52,67]},{"id":14,"cells":[161,176,191,206,221,222]},{"id":15,"cells":[220,219,218,203,204]},{"id":16,"cells":[189,190,175,160,145,130]},{"id":17,"cells":[40,55,54,39]},{"id":18,"cells":[0,15,30,31,16]},{"id":19,"cells":[107,108,93,78,77,76,75,90]},{"id":20,"cells":[125,140,141,156,157,158,143,144]},{"id":21,"cells":[223,208,193,194,209]},{"id":22,"cells":[119,104,89,74,59]},{"id":23,"cells":[88,87,102,101,116,117,118]},{"id":24,"cells":[127,128,129,114,99,84]},{"id":25,"cells":[51,66,81,96,111,112,97,98]},{"id":26,"cells":[171,172,173,188,187,186,201]},{"id":27,"cells":[80,95,94,79,64,65]},{"id":28,"cells":[122,137,152,167,182,181,166]},{"id":29,"cells":[153,154,155,170,169,184,185]}],"blockers":[2048,8404992,872499712,0,266496,0,0,2146304,8,16384,0,0,0,118489088,2097152,2114048,131074,0,256,2113,66084,0,16,4194304,131072,29360128,128,37756930,786761,69288448],"metrics":{"count":30,"cells":170,"free":8,"depth":13,"edges":58,"turns":64}}'::jsonb),
(97,'{"arrows":[{"id":0,"cells":[140,141,156,157,142]},{"id":1,"cells":[152,137,138,153]},{"id":2,"cells":[133,148,149,164,179,194]},{"id":3,"cells":[213,198,199,184,183]},{"id":4,"cells":[209,208,207,206,221,222]},{"id":5,"cells":[55,40,39,38,37,52,51]},{"id":6,"cells":[197,182,181,180]},{"id":7,"cells":[63,62,47,32,31,46]},{"id":8,"cells":[14,13,28,27,12]},{"id":9,"cells":[151,136,135]},{"id":10,"cells":[191,190,189,188,187,186,171,172]},{"id":11,"cells":[79,80,95,96,111,126]},{"id":12,"cells":[69,54,53,68,67,82,83]},{"id":13,"cells":[155,170,185,200]},{"id":14,"cells":[139,154,169,168,167,166,165,150]},{"id":15,"cells":[17,2,3,18,19,4]},{"id":16,"cells":[33,34,49,64,65,50]},{"id":17,"cells":[210,195,196,211,212]},{"id":18,"cells":[84,99,98,97,112,113]},{"id":19,"cells":[120,121,122,123,124,125,110,109]},{"id":20,"cells":[41,26,25,24,23,22,7,8]},{"id":21,"cells":[1,0,15,16]},{"id":22,"cells":[215,216,201,202,217]},{"id":23,"cells":[106,107,108,93,92]},{"id":24,"cells":[6,21,20,5]},{"id":25,"cells":[105,90,91,76,75]},{"id":26,"cells":[134,119,104]},{"id":27,"cells":[205,204,219,220]},{"id":28,"cells":[71,56,57,58,43,44,29]},{"id":29,"cells":[101,86,87,88,89,74,59]}],"blockers":[1314848,16392,16,64,0,65664,0,42615360,0,0,4,4195329,537133056,4194304,36176384,0,16777216,138412056,67108864,41943040,256,286294272,0,33554432,0,0,805306624,16,256,268435712],"metrics":{"count":30,"cells":167,"free":8,"depth":8,"edges":50,"turns":73}}'::jsonb),
(98,'{"arrows":[{"id":0,"cells":[80,79,78,77,62,47]},{"id":1,"cells":[56,41,26,25,24,9,10]},{"id":2,"cells":[148,133,132,147]},{"id":3,"cells":[8,23,38,37,22,7,6]},{"id":4,"cells":[214,199,184,183,168,153,152]},{"id":5,"cells":[35,50,51,52,53,68,67]},{"id":6,"cells":[124,123,122,107,92,93,94,95]},{"id":7,"cells":[146,145,144,143,158,159,160]},{"id":8,"cells":[177,162,163,178]},{"id":9,"cells":[219,218,203,188]},{"id":10,"cells":[11,12,27,42,43,28]},{"id":11,"cells":[44,59,74,89,104,103,88]},{"id":12,"cells":[84,69,70,71,72,73,58,57]},{"id":13,"cells":[187,202,201,216,215]},{"id":14,"cells":[154,169,170,155,140,141]},{"id":15,"cells":[165,180,181,196]},{"id":16,"cells":[173,174,189,204,205,190,175]},{"id":17,"cells":[86,101,100,115,116]},{"id":18,"cells":[63,48,49,34,19,20,21]},{"id":19,"cells":[222,223,224]},{"id":20,"cells":[5,4,3,18,33,32,17]},{"id":21,"cells":[82,97,112,113]},{"id":22,"cells":[87,102,117,118]},{"id":23,"cells":[166,151,136,135,150]},{"id":24,"cells":[131,130,129,128,127,126]},{"id":25,"cells":[134,149,164,179,194,209]},{"id":26,"cells":[61,76,91,106,121,120,105]},{"id":27,"cells":[220,221,206,207]},{"id":28,"cells":[65,66,81,96,111,110,125]},{"id":29,"cells":[0,15,30,31,16]}],"blockers":[1048576,1024,134742272,537919488,8388608,335806465,274860032,33554688,524288,18940072,0,5120,262179,16,33554564,0,16912514,4194304,1034,0,0,4325376,0,32768,335544384,524288,536870912,33554432,24576,0],"metrics":{"count":30,"cells":174,"free":6,"depth":13,"edges":56,"turns":63}}'::jsonb),
(99,'{"arrows":[{"id":0,"cells":[121,106,105,90,75]},{"id":1,"cells":[207,222,221,206,191,176,161,146]},{"id":2,"cells":[101,102,87,88]},{"id":3,"cells":[120,135,136,137,122,107]},{"id":4,"cells":[123,138,153,152,151,150,165]},{"id":5,"cells":[76,77,92,93,78,63,62,47]},{"id":6,"cells":[82,97,112,127,142]},{"id":7,"cells":[18,3,2,1]},{"id":8,"cells":[212,197,198,183,182,167,166,181]},{"id":9,"cells":[177,192,193,208]},{"id":10,"cells":[174,175,160,145,130,131,116,115]},{"id":11,"cells":[210,195,196,211]},{"id":12,"cells":[173,188,187,202]},{"id":13,"cells":[41,40,55,56,57]},{"id":14,"cells":[147,162,163,148,149,164,179,178]},{"id":15,"cells":[53,54,39,24,25,26]},{"id":16,"cells":[216,217,218,203,204,189,190,205]},{"id":17,"cells":[194,209,224]},{"id":18,"cells":[119,118,103,104,89,74,59,44]},{"id":19,"cells":[30,15,0]},{"id":20,"cells":[156,141,126,111,96,81,80,79]},{"id":21,"cells":[9,8,7,6,5,4,19,20]},{"id":22,"cells":[172,171,186,185]},{"id":23,"cells":[128,143,158]},{"id":24,"cells":[159,144,129,114,99,98,113]},{"id":25,"cells":[22,21,36,35,34,49,48,33]},{"id":26,"cells":[13,12,27,28]},{"id":27,"cells":[155,170,169,154,139,124,125,110]},{"id":28,"cells":[72,71,70,69,84,85,86]},{"id":29,"cells":[16,31,46,61,60,45]}],"blockers":[537395200,268477444,262144,160,2048,128,4263936,524288,2048,0,152043593,0,65536,262144,138417938,67108864,0,0,0,0,33,100696064,256,69632,8458240,128,0,36700160,262148,524288],"metrics":{"count":30,"cells":179,"free":7,"depth":8,"edges":52,"turns":71}}'::jsonb),
(100,'{"arrows":[{"id":0,"cells":[24,9,10,25,40,55]},{"id":1,"cells":[108,93,94,109,124]},{"id":2,"cells":[132,117,118,133,134,149,164]},{"id":3,"cells":[61,46,47,32]},{"id":4,"cells":[139,138,153,168]},{"id":5,"cells":[184,185,200,199]},{"id":6,"cells":[171,186,187,172,173]},{"id":7,"cells":[58,57,72,73,74,59,44]},{"id":8,"cells":[197,212,211,210]},{"id":9,"cells":[148,147,162,163,178,179]},{"id":10,"cells":[78,77,76,75,90,91,92]},{"id":11,"cells":[157,158,159,144,145,146]},{"id":12,"cells":[208,193,194,209]},{"id":13,"cells":[88,87,102,103,104,119]},{"id":14,"cells":[204,219,220,221,222,223]},{"id":15,"cells":[39,38,23,22,21,20]},{"id":16,"cells":[60,45,30,31,16,15,0,1]},{"id":17,"cells":[13,12,27,26,41,42,43]},{"id":18,"cells":[205,190,191,192,207]},{"id":19,"cells":[81,82,97,96,111,126,127,142]},{"id":20,"cells":[213,214,215,216]},{"id":21,"cells":[136,121,106,105,120,135,150,165]},{"id":22,"cells":[84,99,98,83,68,67,66,65]},{"id":23,"cells":[95,110,125,140,155,154]},{"id":24,"cells":[115,116,101,86]},{"id":25,"cells":[28,29,14]},{"id":26,"cells":[6,5,4,19,18,3]},{"id":27,"cells":[183,182,181,196]},{"id":28,"cells":[80,79,64,63,48]},{"id":29,"cells":[175,160,161,176,177]}],"blockers":[553928704,9437232,4608,0,135266304,134217984,536871424,33554432,0,0,29892610,516,0,4612,0,67174400,100794369,128,16384,2112,16384,256,268501000,2097168,131072,0,0,256,67108864,512],"metrics":{"count":30,"cells":168,"free":7,"depth":8,"edges":50,"turns":70}}'::jsonb),
(101,'{"arrows":[{"id":0,"cells":[61,62,77,76]},{"id":1,"cells":[205,206,207,222]},{"id":2,"cells":[88,89,104,119,118,133,134]},{"id":3,"cells":[60,45,30,15]},{"id":4,"cells":[191,176,161,162,177,178,163]},{"id":5,"cells":[216,217,218,203,204,219,220,221]},{"id":6,"cells":[8,9,24,25,10]},{"id":7,"cells":[92,107,122,123,108,93]},{"id":8,"cells":[59,58,57,56,55,40,41]},{"id":9,"cells":[31,16,1,0]},{"id":10,"cells":[75,90,91,106,105]},{"id":11,"cells":[147,146,131,116,101,86,85]},{"id":12,"cells":[113,128,127,126,125,124]},{"id":13,"cells":[215,200,199,214,213]},{"id":14,"cells":[111,110,109,94,95,80,79,78]},{"id":15,"cells":[3,18,33,32,17]},{"id":16,"cells":[50,65,64,63,48,47,46]},{"id":17,"cells":[44,43,42,27,26,11,12,13]},{"id":18,"cells":[155,154,153,152,167,166,181,182]},{"id":19,"cells":[21,6,7,22,37,38,23]},{"id":20,"cells":[201,186,187,172,173,188]},{"id":21,"cells":[136,137,138,139]},{"id":22,"cells":[185,170,169,184]},{"id":23,"cells":[36,51,52,67,68,53]},{"id":24,"cells":[5,4,19,34,49]},{"id":25,"cells":[115,100,99,84,83,82,81,66]},{"id":26,"cells":[198,197,196,211,210,195,180]},{"id":27,"cells":[117,102,87,72,71,70,69,54]},{"id":28,"cells":[164,179,194,209,208,193]},{"id":29,"cells":[159,174,189,190,175,160,145,130]}],"blockers":[1024,0,0,512,131332,2,0,114688,131072,0,0,33571841,128,67108864,1025,0,8,0,810549264,64,32,536872960,8192,524352,6647808,8912896,1544,64,131348,167774528],"metrics":{"count":30,"cells":184,"free":7,"depth":8,"edges":53,"turns":77}}'::jsonb),
(102,'{"arrows":[{"id":0,"cells":[174,159,158,173]},{"id":1,"cells":[147,162,177,178,163,148,149,164]},{"id":2,"cells":[168,169,170,171,156,155]},{"id":3,"cells":[41,56,55,70,71,72,87]},{"id":4,"cells":[44,59,74,73,58]},{"id":5,"cells":[154,139,140,141,142,157]},{"id":6,"cells":[6,21,22,23,24,25,40]},{"id":7,"cells":[2,1,0]},{"id":8,"cells":[138,137,122,107,108,93,92,91]},{"id":9,"cells":[197,198,213,212]},{"id":10,"cells":[18,19,4,3]},{"id":11,"cells":[153,152,167,166,151,150,135,136]},{"id":12,"cells":[64,63,62,77,76]},{"id":13,"cells":[199,200,215,214]},{"id":14,"cells":[185,186,187,202]},{"id":15,"cells":[96,95,80,79,78]},{"id":16,"cells":[220,205,206,191,190,189,204]},{"id":17,"cells":[82,81,66,51,50,65]},{"id":18,"cells":[94,109,110,125]},{"id":19,"cells":[75,90,105,106,121,120]},{"id":20,"cells":[130,129,128,143,144]},{"id":21,"cells":[49,48,47,46,45,60,61]},{"id":22,"cells":[86,101,102]},{"id":23,"cells":[42,43,28,29,14,13,12,11]},{"id":24,"cells":[17,16,31,30,15]},{"id":25,"cells":[175,160,161,176]},{"id":26,"cells":[196,195,180,165]},{"id":27,"cells":[68,67,52,37,36,35,34,33]},{"id":28,"cells":[209,224,223,208,193,192,207]},{"id":29,"cells":[132,131,116,115,100,85,84,99]}],"blockers":[0,268435456,2080,809500674,8388608,16384,571539464,0,524288,0,128,1048866,524288,512,0,528384,0,319524,24612,0,2,134352920,0,1216,128,65536,19400832,16777216,0,1114113],"metrics":{"count":30,"cells":170,"free":8,"depth":10,"edges":54,"turns":77}}'::jsonb),
(103,'{"arrows":[{"id":0,"cells":[216,201,186,171,156,157,172,187]},{"id":1,"cells":[43,42,41,56,57]},{"id":2,"cells":[217,202,203,188,173,158,159,174]},{"id":3,"cells":[75,60,61,76,77,78,63]},{"id":4,"cells":[27,26,25,24,23,8,9,10]},{"id":5,"cells":[177,192,191,206,221,222]},{"id":6,"cells":[197,182,167,166,165,180,195]},{"id":7,"cells":[46,45,30]},{"id":8,"cells":[38,39,40]},{"id":9,"cells":[111,112,113,128]},{"id":10,"cells":[117,102,101,86,71,70,55,54]},{"id":11,"cells":[153,154,155,170,185,200,199]},{"id":12,"cells":[95,94,109,108]},{"id":13,"cells":[163,162,161,146,131,116]},{"id":14,"cells":[11,12,13]},{"id":15,"cells":[150,135,120,121,106]},{"id":16,"cells":[224,209,194,193,208]},{"id":17,"cells":[88,87,72,73]},{"id":18,"cells":[59,44,29,14]},{"id":19,"cells":[218,219,220]},{"id":20,"cells":[33,48,47,32,31]},{"id":21,"cells":[178,179,164,149,134,119,118]},{"id":22,"cells":[68,53,52,37,22,21,6,7]},{"id":23,"cells":[69,84,83]},{"id":24,"cells":[92,107,122,123,124,139,138]},{"id":25,"cells":[98,99,100,115,114]},{"id":26,"cells":[0,15,16,1]},{"id":27,"cells":[215,214,213,198,183,184,169,168]},{"id":28,"cells":[17,18,3,4,5,20,35,34]},{"id":29,"cells":[181,196,211,212]}],"blockers":[4,262144,524288,269484032,278528,65536,0,67108864,262146,524292,5243008,671088704,16809984,17426,262144,68157576,0,0,0,65568,128,50378240,278544,8,32768,16814592,0,64,1048704,134807589],"metrics":{"count":30,"cells":167,"free":5,"depth":10,"edges":58,"turns":64}}'::jsonb),
(104,'{"arrows":[{"id":0,"cells":[59,44,43,42,41,26,27]},{"id":1,"cells":[191,192,193]},{"id":2,"cells":[216,217,202,203,218]},{"id":3,"cells":[15,16,17,18,33,48,63,62]},{"id":4,"cells":[69,68,67,66,81,96,97]},{"id":5,"cells":[219,220,221,222,223,208,207,206]},{"id":6,"cells":[155,170,185,186,201]},{"id":7,"cells":[176,177,162,147,148,149,134,119]},{"id":8,"cells":[166,167,168,153,152]},{"id":9,"cells":[58,73,88,89,104,103,102,87]},{"id":10,"cells":[140,141,156,171]},{"id":11,"cells":[95,80,65,64,49]},{"id":12,"cells":[187,188,173,174,159,160]},{"id":13,"cells":[200,215,214,199,198]},{"id":14,"cells":[38,37,52,51]},{"id":15,"cells":[154,169,184,183,182,197]},{"id":16,"cells":[143,158,157,142,127,112,111,126]},{"id":17,"cells":[2,1,0]},{"id":18,"cells":[7,6,5,4,3]},{"id":19,"cells":[109,108,123,124,139,138,137]},{"id":20,"cells":[12,11,10,9,8,23,24,25]},{"id":21,"cells":[151,136,121,120]},{"id":22,"cells":[205,204,189,190]},{"id":23,"cells":[60,75,76,77,92,107,122]},{"id":24,"cells":[210,211,196,181,180,165]},{"id":25,"cells":[132,117,116,115,130]},{"id":26,"cells":[161,146,145,144,129]},{"id":27,"cells":[164,179,194,209]},{"id":28,"cells":[30,31,32,47,46]},{"id":29,"cells":[14,13,28,29]}],"blockers":[536870912,134217728,0,8388608,512,21012548,4,536871425,2097152,1048577,68,262144,201326720,16809984,268437512,0,1092,0,131072,2097152,536870913,0,134217730,557312,279052296,71307296,1048592,0,0,0],"metrics":{"count":30,"cells":169,"free":7,"depth":8,"edges":51,"turns":63}}'::jsonb),
(105,'{"arrows":[{"id":0,"cells":[169,184,199,198]},{"id":1,"cells":[159,174,175,190,191,192,207,208]},{"id":2,"cells":[21,20,35,34,49,50,51,52]},{"id":3,"cells":[116,101,102,117,118,119,104,89]},{"id":4,"cells":[37,22,7,8,23,38]},{"id":5,"cells":[135,150,165,166,167,182,181,196]},{"id":6,"cells":[91,106,105,120,121,136,151,152]},{"id":7,"cells":[144,129,130,131]},{"id":8,"cells":[124,123,122,137,138,153,168]},{"id":9,"cells":[216,217,202,201,200]},{"id":10,"cells":[58,59,44,29]},{"id":11,"cells":[197,212,211]},{"id":12,"cells":[103,88,87,86,71,72]},{"id":13,"cells":[26,41,40,55,56]},{"id":14,"cells":[154,155,170,185]},{"id":15,"cells":[45,30,15,16,17]},{"id":16,"cells":[6,5,4,3,18,19]},{"id":17,"cells":[178,177,176,161,146,145,160]},{"id":18,"cells":[39,54,53,68,83,84,85,100]},{"id":19,"cells":[25,10,11,12,13,28]},{"id":20,"cells":[139,140,141,126,125]},{"id":21,"cells":[99,114,113,112,97,96,111]},{"id":22,"cells":[65,66,67,82,81]},{"id":23,"cells":[148,163,164,179]},{"id":24,"cells":[31,32,33,48,47,62,61]},{"id":25,"cells":[218,203,188,173,172]},{"id":26,"cells":[134,133,132,147,162]},{"id":27,"cells":[206,205,204,219,220,221]},{"id":28,"cells":[63,64,79,78]},{"id":29,"cells":[193,194,209,224]}],"blockers":[2080,536870912,271360,1024,35913728,2048,75645186,67108864,1,2081,0,0,0,1024,512,599060,533524,134217730,134348930,612504586,320,1049088,268435456,536870912,0,16673,131074,536870912,0,0],"metrics":{"count":30,"cells":172,"free":6,"depth":11,"edges":62,"turns":73}}'::jsonb),
(106,'{"arrows":[{"id":0,"cells":[112,113,128,129,114,115,116]},{"id":1,"cells":[31,16,15,0]},{"id":2,"cells":[200,199,184,169,168,183]},{"id":3,"cells":[74,59,58,57,42,27,26,41]},{"id":4,"cells":[93,78,63,48,49,50,51,52]},{"id":5,"cells":[29,44,43,28]},{"id":6,"cells":[11,12,13,14]},{"id":7,"cells":[56,71,70,55,54,69]},{"id":8,"cells":[222,221,220,219,218,217,202,203]},{"id":9,"cells":[4,5,6,21,36,35,20,19]},{"id":10,"cells":[108,109,94,95,110,125,124,123]},{"id":11,"cells":[68,83,84,99,100]},{"id":12,"cells":[205,204,189,188]},{"id":13,"cells":[133,148,149,164,163,162,177]},{"id":14,"cells":[165,150,151,136,121,122,107,106]},{"id":15,"cells":[64,65,80,79]},{"id":16,"cells":[197,196,195,180]},{"id":17,"cells":[9,10,25,40,39,38,53]},{"id":18,"cells":[145,146,161,176,191,192]},{"id":19,"cells":[201,216,215,214,213]},{"id":20,"cells":[137,138,139,140,141]},{"id":21,"cells":[223,208,193,194,209]},{"id":22,"cells":[61,76,91,90,75]},{"id":23,"cells":[132,117,102,103,118,119]},{"id":24,"cells":[73,72,87,88]},{"id":25,"cells":[60,45,30]},{"id":26,"cells":[142,127,126,111,96,97,98]},{"id":27,"cells":[34,33,18]},{"id":28,"cells":[143,158,159,174]},{"id":29,"cells":[92,77,62,47,32,17,2,1]}],"blockers":[8388608,0,524288,262529,131208,64,0,268441857,2101248,671088642,16384,8388608,65540,262400,0,541065232,37765122,335550721,2097152,0,335814656,0,33554434,0,0,2,8390656,0,4352,2],"metrics":{"count":30,"cells":171,"free":8,"depth":11,"edges":52,"turns":69}}'::jsonb),
(107,'{"arrows":[{"id":0,"cells":[51,52,37,22]},{"id":1,"cells":[113,128,127,112,111,126,125,140]},{"id":2,"cells":[122,107,106,121,120,135]},{"id":3,"cells":[183,184,169,154,155,170,185]},{"id":4,"cells":[174,173,188,187,202]},{"id":5,"cells":[197,198,199,200,215,214,213]},{"id":6,"cells":[123,108,109,94,79,80]},{"id":7,"cells":[42,27,12,11,10,25,24,23]},{"id":8,"cells":[85,70,55,56,41]},{"id":9,"cells":[103,102,117,116,115,130,131,132]},{"id":10,"cells":[33,32,47,48,49,50,65,64]},{"id":11,"cells":[88,73,58,43]},{"id":12,"cells":[153,152,167,182,181,196,211]},{"id":13,"cells":[193,178,163,164,179]},{"id":14,"cells":[45,30,15,0]},{"id":15,"cells":[192,191,206,207,208]},{"id":16,"cells":[90,91,92,77]},{"id":17,"cells":[78,63,62,61,76,75,60]},{"id":18,"cells":[134,149,148,147,146,161,162,177]},{"id":19,"cells":[129,144,143,158,159,160,175]},{"id":20,"cells":[40,39,54,69,84,99,114]},{"id":21,"cells":[36,35,20,19]},{"id":22,"cells":[210,195,180,165,150,151,166]},{"id":23,"cells":[72,71,86,101]},{"id":24,"cells":[98,97,96,81,66,67,82,83]},{"id":25,"cells":[216,201,186,171,156,157,172]},{"id":26,"cells":[220,221,222,223,224]},{"id":27,"cells":[46,31,16,17,18,3,2]},{"id":28,"cells":[28,13,14,29,44,59,74]},{"id":29,"cells":[190,205,204,219,218]}],"blockers":[0,40,4194304,32,0,4198400,26216704,136331265,128,262144,131072,268435456,0,67108864,0,0,134349824,16384,67141632,603979776,537395216,134234112,4096,67404288,9439488,16,0,16384,67379200,37752864],"metrics":{"count":30,"cells":184,"free":6,"depth":8,"edges":51,"turns":75}}'::jsonb),
(108,'{"arrows":[{"id":0,"cells":[53,54,69,84,99,100,101,116]},{"id":1,"cells":[0,15,30,45,46,31]},{"id":2,"cells":[134,133,132,131,146]},{"id":3,"cells":[40,25,10,11]},{"id":4,"cells":[191,176,161,162]},{"id":5,"cells":[19,18,3,2]},{"id":6,"cells":[66,51,52,67,82,83,68]},{"id":7,"cells":[14,13,28,43,58,73,72,57]},{"id":8,"cells":[142,141,140,139]},{"id":9,"cells":[169,170,171,156,157,158]},{"id":10,"cells":[38,37,22,23]},{"id":11,"cells":[206,205,190,175,174,173]},{"id":12,"cells":[143,128,127,112,113]},{"id":13,"cells":[167,166,165]},{"id":14,"cells":[199,184,183,168,153,152]},{"id":15,"cells":[178,179,194,209,224,223,208,207]},{"id":16,"cells":[147,148,163,164]},{"id":17,"cells":[105,106,91,90,75]},{"id":18,"cells":[44,59,74,89,104,119]},{"id":19,"cells":[17,32,33,34,35,20]},{"id":20,"cells":[39,24,9,8,7,6,5,4]},{"id":21,"cells":[60,61,62,47]},{"id":22,"cells":[182,181,196,211,210,195]},{"id":23,"cells":[102,117,118,103,88,87,86]},{"id":24,"cells":[197,198,213,214,215,200]},{"id":25,"cells":[151,136,137,138,123,122]},{"id":26,"cells":[50,49,64,63]},{"id":27,"cells":[26,41,42,27]},{"id":28,"cells":[189,204,203,202,201]},{"id":29,"cells":[109,124,125,110,111,96,95,80]}],"blockers":[2068,0,2064,128,65536,2,1049601,134217728,33554432,65552,135266440,25088,8650753,0,33554432,289425408,0,2097154,98308,1048576,34,524320,2236418,537002049,605553408,0,2097152,0,20987904,68681728],"metrics":{"count":30,"cells":167,"free":5,"depth":12,"edges":62,"turns":65}}'::jsonb),
(109,'{"arrows":[{"id":0,"cells":[131,116,115,100,85,70,69,68]},{"id":1,"cells":[217,216,201,202,187,188,189,174]},{"id":2,"cells":[215,200,199,214]},{"id":3,"cells":[55,56,71,86,101,102]},{"id":4,"cells":[184,183,182,167,166,181,196]},{"id":5,"cells":[75,90,91,92,107,106]},{"id":6,"cells":[197,212,211,210,195,180]},{"id":7,"cells":[171,156,141,140,155,170]},{"id":8,"cells":[25,24,9,10]},{"id":9,"cells":[59,44,29]},{"id":10,"cells":[96,95,110,125,126,127,128,129]},{"id":11,"cells":[7,6,21,20,5]},{"id":12,"cells":[41,40,39,38,53,54]},{"id":13,"cells":[42,27,26,11,12]},{"id":14,"cells":[148,147,162,177]},{"id":15,"cells":[168,153,152,137,122,121]},{"id":16,"cells":[132,117,118,119,134,149,164,179]},{"id":17,"cells":[1,0,15,16,17,2]},{"id":18,"cells":[60,61,46,45,30]},{"id":19,"cells":[28,13,14]},{"id":20,"cells":[165,150,151,136]},{"id":21,"cells":[48,63,78,77,62]},{"id":22,"cells":[93,94,109,108,123,124,139]},{"id":23,"cells":[51,36,37,22]},{"id":24,"cells":[43,58,57,72,73,88,89,74]},{"id":25,"cells":[80,65,50,35]},{"id":26,"cells":[194,209,208,207,206,221,222]},{"id":27,"cells":[193,192,191,190,205,220,219,204]},{"id":28,"cells":[111,112,97,82,67]},{"id":29,"cells":[47,32,33,34,19,18,3,4]}],"blockers":[304349184,5377,0,0,64,0,1441824,4,532480,524288,65537,0,16777736,524288,201326592,0,67108864,0,131072,0,426016,537001984,20,2048,524800,2048,0,5379,8390656,534784],"metrics":{"count":30,"cells":174,"free":8,"depth":10,"edges":50,"turns":76}}'::jsonb),
(110,'{"arrows":[{"id":0,"cells":[26,27,42,43]},{"id":1,"cells":[145,144,143,128,127,126,111,110]},{"id":2,"cells":[13,12,11,10]},{"id":3,"cells":[59,74,73,88,89,104,119]},{"id":4,"cells":[1,2,17,16]},{"id":5,"cells":[46,31,32,33,34,19,18]},{"id":6,"cells":[168,183,184,169,154,155]},{"id":7,"cells":[45,30,15]},{"id":8,"cells":[66,67,52,37]},{"id":9,"cells":[129,130,131]},{"id":10,"cells":[210,195,180,165,150,135,136,151]},{"id":11,"cells":[216,215,214,213,212,197,198]},{"id":12,"cells":[51,36,35,50,49,48,47]},{"id":13,"cells":[201,202,187,186,185]},{"id":14,"cells":[60,75,76,77]},{"id":15,"cells":[69,54,53,38,23]},{"id":16,"cells":[193,178,163,164,179,194]},{"id":17,"cells":[190,205,220,221]},{"id":18,"cells":[24,9,8,7,22,21,6]},{"id":19,"cells":[224,223,222,207,208]},{"id":20,"cells":[94,79,64,65,80,95]},{"id":21,"cells":[218,219,204,189,174,159,160,175]},{"id":22,"cells":[56,71,72,87,102,117,118,103]},{"id":23,"cells":[162,177,176,161,146,147]},{"id":24,"cells":[97,82,83,68]},{"id":25,"cells":[182,167,166,181]},{"id":26,"cells":[138,139,124,123,108,93]},{"id":27,"cells":[107,106,91,90,105]},{"id":28,"cells":[114,115,100,101,86]},{"id":29,"cells":[141,156,157,172,173,188,203]}],"blockers":[0,201326592,262160,589824,128,144,547422208,0,262144,0,33554432,539631616,160,33555520,290455560,262144,524288,524288,0,0,10306,131072,13,0,294912,0,4128,1024,4194309,2097152],"metrics":{"count":30,"cells":167,"free":7,"depth":9,"edges":50,"turns":69}}'::jsonb),
(111,'{"arrows":[{"id":0,"cells":[206,221,222]},{"id":1,"cells":[63,64,49,48,47]},{"id":2,"cells":[103,102,87,86,71,56,55,40]},{"id":3,"cells":[3,2,1]},{"id":4,"cells":[207,208,193,192,191,190,205]},{"id":5,"cells":[16,31,46,45,30]},{"id":6,"cells":[198,199,200,215,216]},{"id":7,"cells":[43,58,57,72,73,74,59,44]},{"id":8,"cells":[84,85,70,69,54]},{"id":9,"cells":[176,177,162,163,178]},{"id":10,"cells":[62,61,60,75]},{"id":11,"cells":[14,13,12,27,28]},{"id":12,"cells":[150,165,180]},{"id":13,"cells":[203,204,219,220]},{"id":14,"cells":[195,210,211,196,181,182,197]},{"id":15,"cells":[80,65,66,67]},{"id":16,"cells":[53,68,83,82,97,98,113,114]},{"id":17,"cells":[9,8,23,38,37,52,51,50]},{"id":18,"cells":[189,174,159,144,145,130,129,128]},{"id":19,"cells":[90,105,106,107,122,121,120,135]},{"id":20,"cells":[42,41,26]},{"id":21,"cells":[17,18,19,20,5,4]},{"id":22,"cells":[175,160,161,146,147,132,117]},{"id":23,"cells":[209,194,179,164,149,134,133]},{"id":24,"cells":[154,153,152,151,166,167]},{"id":25,"cells":[157,142,141,140,125,110]},{"id":26,"cells":[170,155,156,171]},{"id":27,"cells":[131,116,101]},{"id":28,"cells":[123,108,93,92,77]},{"id":29,"cells":[34,35,36,21,22,7,6]}],"blockers":[0,32,0,0,8192,0,8193,2048,131072,16,544768,0,16384,1,0,65924,138412032,34,302514176,20480,0,8,1050756,441188352,79954432,539131904,64,1048580,2098186,2097160],"metrics":{"count":30,"cells":167,"free":7,"depth":9,"edges":54,"turns":71}}'::jsonb),
(112,'{"arrows":[{"id":0,"cells":[196,197,198,183,184]},{"id":1,"cells":[92,93,94,95,80,81,96]},{"id":2,"cells":[149,148,133,134,119]},{"id":3,"cells":[135,120,105,90,75,60]},{"id":4,"cells":[23,38,39,54,55,40]},{"id":5,"cells":[41,26,11,12,27,42,43]},{"id":6,"cells":[138,153,168,167,182,181]},{"id":7,"cells":[218,217,216,201,202,203]},{"id":8,"cells":[67,52,37]},{"id":9,"cells":[190,205,206,221,222]},{"id":10,"cells":[224,209,194,193,208]},{"id":11,"cells":[173,174,189,204,219,220]},{"id":12,"cells":[158,159,160,175,176,191,192,207]},{"id":13,"cells":[150,165,166,151,136,137,152]},{"id":14,"cells":[215,214,213,212]},{"id":15,"cells":[74,59,44,29]},{"id":16,"cells":[46,45,30,15]},{"id":17,"cells":[0,1,16,17,2]},{"id":18,"cells":[28,13,14]},{"id":19,"cells":[31,32,33,48,49,64,65,66]},{"id":20,"cells":[199,200,185,170,171,186]},{"id":21,"cells":[109,110,111,126,125]},{"id":22,"cells":[155,156,157,142,127,128,129]},{"id":23,"cells":[86,85,84,69,68,83,82]},{"id":24,"cells":[79,78,63,62,77]},{"id":25,"cells":[118,117,102,87,88,73]},{"id":26,"cells":[147,162,163,164,179,178]},{"id":27,"cells":[103,104,89]},{"id":28,"cells":[106,107,108,123,122]},{"id":29,"cells":[6,5,4,3,18]}],"blockers":[1056256,7340160,134512640,196608,0,32768,0,7680,0,1024,0,1536,512,16449,0,262144,131072,0,0,41976064,128,268435464,4,16777226,268460099,262176,1062976,294912,8,285753411],"metrics":{"count":30,"cells":165,"free":7,"depth":11,"edges":62,"turns":69}}'::jsonb),
(113,'{"arrows":[{"id":0,"cells":[106,91,90,75,60,61,46,31]},{"id":1,"cells":[36,37,52,67,66,51,50,35]},{"id":2,"cells":[139,124,123,138,137,122]},{"id":3,"cells":[71,72,87,88,73,58,57]},{"id":4,"cells":[8,7,22,21,6]},{"id":5,"cells":[9,10,11,12,27,42,43]},{"id":6,"cells":[53,38,23]},{"id":7,"cells":[158,159,160,175,176,161,146,131]},{"id":8,"cells":[5,4,19,20]},{"id":9,"cells":[45,30,15]},{"id":10,"cells":[105,120,135,150]},{"id":11,"cells":[16,17,18,3,2]},{"id":12,"cells":[152,167,166,165,180]},{"id":13,"cells":[171,156,155,154]},{"id":14,"cells":[54,39,40,41,26]},{"id":15,"cells":[210,211,212,213,198]},{"id":16,"cells":[196,181,182,183,168,169,170,185]},{"id":17,"cells":[134,149,148,133,132,147]},{"id":18,"cells":[119,118,117,102,103]},{"id":19,"cells":[220,205,204,203,202,201,186]},{"id":20,"cells":[95,94,79,78,93,92,77]},{"id":21,"cells":[208,193,194,179,164]},{"id":22,"cells":[144,129,114,99,98,83,68]},{"id":23,"cells":[55,70,69,84,85,86,101,100]},{"id":24,"cells":[145,130,115,116]},{"id":25,"cells":[104,89,74,59,44]},{"id":26,"cells":[178,163,162,177,192,191,206]},{"id":27,"cells":[14,13,28,29]},{"id":28,"cells":[221,222,223]},{"id":29,"cells":[49,64,63,62,47]}],"blockers":[2048,256,537921536,545276483,0,33554432,16,25182248,134234224,0,36864,0,32768,5120,32,537987076,0,335544320,33554432,8210,536872960,168165376,80,5242881,262144,134217728,268435456,0,0,2048],"metrics":{"count":30,"cells":168,"free":6,"depth":9,"edges":56,"turns":70}}'::jsonb),
(114,'{"arrows":[{"id":0,"cells":[58,73,88,103,104,89,74,59]},{"id":1,"cells":[159,160,175,176,191,190,189]},{"id":2,"cells":[79,80,65,64,49,50]},{"id":3,"cells":[25,24,9,10]},{"id":4,"cells":[216,215,214,213]},{"id":5,"cells":[118,119,134,149]},{"id":6,"cells":[115,116,101,86,87,72,71]},{"id":7,"cells":[41,42,43,28,27,26,11,12]},{"id":8,"cells":[201,200,185,170]},{"id":9,"cells":[186,171,156,141,140]},{"id":10,"cells":[77,76,61,46,45,30,15]},{"id":11,"cells":[0,1,16,17]},{"id":12,"cells":[105,106,91,92,107,108,93]},{"id":13,"cells":[192,193,194,209,208,223,222]},{"id":14,"cells":[173,188,187,202]},{"id":15,"cells":[110,95,96,81,82,97]},{"id":16,"cells":[133,148,147,132,117,102]},{"id":17,"cells":[154,153,138,123,122,121]},{"id":18,"cells":[181,166,151,136,137,152]},{"id":19,"cells":[217,218,203,204,219]},{"id":20,"cells":[44,29,14]},{"id":21,"cells":[167,182,197,198,183]},{"id":22,"cells":[66,51,36,35,34,19]},{"id":23,"cells":[85,84,83,68,67,52]},{"id":24,"cells":[178,163,164,179]},{"id":25,"cells":[111,112,113,98,99]},{"id":26,"cells":[125,126,127,142,157,172]},{"id":27,"cells":[48,63,62,47,32,33,18]},{"id":28,"cells":[20,21,6,7,22,37,38,23]},{"id":29,"cells":[150,165,180,195,210,211,196]}],"blockers":[1048576,539247360,12582913,1048704,536870912,16785408,146801668,1048576,339771908,393216,2048,407896200,134217728,537395216,524288,101203968,192,0,2097152,0,0,134352896,0,268435456,8192,65601,540672,0,0,400384],"metrics":{"count":30,"cells":172,"free":6,"depth":11,"edges":63,"turns":75}}'::jsonb),
(115,'{"arrows":[{"id":0,"cells":[24,39,54,55]},{"id":1,"cells":[188,173,158,143,128,129,130]},{"id":2,"cells":[62,63,64,49,50,51,36,37]},{"id":3,"cells":[213,212,211]},{"id":4,"cells":[103,104,119,134]},{"id":5,"cells":[174,175,160,159,144,145]},{"id":6,"cells":[109,110,125,124,123,138]},{"id":7,"cells":[113,114,99,98,83]},{"id":8,"cells":[199,198,197,196,195,180,181,166]},{"id":9,"cells":[85,86,87,102]},{"id":10,"cells":[14,13,12,11,26,27]},{"id":11,"cells":[161,176,191,206,221,220]},{"id":12,"cells":[163,164,179,194,209]},{"id":13,"cells":[45,46,47,48,33,34,19,18]},{"id":14,"cells":[187,186,171,156,157,142,127,112]},{"id":15,"cells":[15,16,1,2,3,4,5,6]},{"id":16,"cells":[72,71,70,69,68,53,38]},{"id":17,"cells":[89,88,73,74]},{"id":18,"cells":[183,182,167,152,137,136]},{"id":19,"cells":[52,67,82,97,96,81,66]},{"id":20,"cells":[224,223,208,193,178,177,192]},{"id":21,"cells":[185,200,215,214]},{"id":22,"cells":[216,217,218,219,204,205,190,189]},{"id":23,"cells":[106,107,122,121,120]},{"id":24,"cells":[25,10,9,8,23,22,7]},{"id":25,"cells":[57,56,41,42]},{"id":26,"cells":[118,133,132,131,146,147,148]},{"id":27,"cells":[105,90,91,76,77,78]},{"id":28,"cells":[126,141,140,139,154,153,168,169]},{"id":29,"cells":[44,59,58,43,28,29]}],"blockers":[570425344,67108880,570490881,0,1052672,67108864,268697864,16842752,142909440,68157440,536870912,6291464,1048576,32768,17301508,16778240,16777216,0,0,32772,0,8,2375938,0,0,536870912,0,656000,1071138,0],"metrics":{"count":30,"cells":182,"free":8,"depth":11,"edges":55,"turns":71}}'::jsonb),
(116,'{"arrows":[{"id":0,"cells":[87,86,101,100,99,114,115]},{"id":1,"cells":[50,51,52,53,68,67,82,83]},{"id":2,"cells":[116,117,118]},{"id":3,"cells":[206,207,192,177,178]},{"id":4,"cells":[140,155,170,185,200,215,216,201]},{"id":5,"cells":[21,36,37,22,23,8,9]},{"id":6,"cells":[10,11,12]},{"id":7,"cells":[150,151,152,153,138,137]},{"id":8,"cells":[121,120,105,90]},{"id":9,"cells":[220,221,222,223,224,209,194]},{"id":10,"cells":[61,60,45,46,31,16]},{"id":11,"cells":[154,169,184,183,168]},{"id":12,"cells":[139,124,109,108,123,122]},{"id":13,"cells":[14,13,28,29]},{"id":14,"cells":[38,39,54,55,56,57]},{"id":15,"cells":[66,81,80,79,94]},{"id":16,"cells":[98,97,96,111,110,95]},{"id":17,"cells":[6,5,4,19,18,3,2,17]},{"id":18,"cells":[189,188,187,172,173]},{"id":19,"cells":[131,132,133,148]},{"id":20,"cells":[130,145,146,147,162,163,164]},{"id":21,"cells":[174,175,160,161]},{"id":22,"cells":[113,128,129,144,159]},{"id":23,"cells":[166,167,182,197,198,199,214,213]},{"id":24,"cells":[126,127,142,157,158,143]},{"id":25,"cells":[210,195,180,181,196]},{"id":26,"cells":[72,73,74,59]},{"id":27,"cells":[25,40,41,26,27,42,43,58]},{"id":28,"cells":[71,70,69,84,85]},{"id":29,"cells":[75,76,91,92,77,78,63,62]}],"blockers":[4,268435457,0,0,17006626,8256,8192,0,536871936,68165632,0,537006208,256,0,201326592,8394752,163842,545263744,2097160,1049096,0,1048576,2359296,33554432,4276258,0,8192,68682252,1,1024],"metrics":{"count":30,"cells":173,"free":7,"depth":10,"edges":57,"turns":77}}'::jsonb),
(117,'{"arrows":[{"id":0,"cells":[159,158,143,142,157]},{"id":1,"cells":[102,117,118,119,134,149,164]},{"id":2,"cells":[59,58,57,56,71,72]},{"id":3,"cells":[82,81,66,65,64,63]},{"id":4,"cells":[207,222,223,224]},{"id":5,"cells":[154,169,184,199,214,213,198]},{"id":6,"cells":[33,32,31,30,15,16]},{"id":7,"cells":[221,220,205,206,191,192]},{"id":8,"cells":[17,18,19,4,3]},{"id":9,"cells":[83,68,69,54,55]},{"id":10,"cells":[160,175,190,189,204,203,218,219]},{"id":11,"cells":[120,135,150,151,166]},{"id":12,"cells":[97,112,127,126,125,124,139]},{"id":13,"cells":[22,7,6,21,36,51,50,35]},{"id":14,"cells":[179,194,209]},{"id":15,"cells":[98,99,114,115]},{"id":16,"cells":[105,90,91,76,75]},{"id":17,"cells":[28,43,44,29,14,13]},{"id":18,"cells":[187,186,185,200]},{"id":19,"cells":[146,161,176,177,162,163,178,193]},{"id":20,"cells":[132,131,116,101,86,87]},{"id":21,"cells":[168,183,182,181,196]},{"id":22,"cells":[170,155,140,141,156]},{"id":23,"cells":[74,73,88,89]},{"id":24,"cells":[49,48,47,46,61]},{"id":25,"cells":[8,23,38,53,52,37]},{"id":26,"cells":[62,77,78,79,94,109,108]},{"id":27,"cells":[93,92,107,106]},{"id":28,"cells":[197,212,211]},{"id":29,"cells":[27,12,11,10,9,24]}],"blockers":[262144,16400,8388608,83886080,0,220201288,570564864,540672,0,4,144,270532608,32,0,16,1048578,0,570433792,0,16,8388608,268435456,262144,0,404817920,8192,134283264,65536,0,34305],"metrics":{"count":30,"cells":166,"free":7,"depth":9,"edges":50,"turns":68}}'::jsonb),
(118,'{"arrows":[{"id":0,"cells":[104,89,74,59]},{"id":1,"cells":[95,110,109,94,93,78,77,76]},{"id":2,"cells":[102,101,116,131,130,145,160]},{"id":3,"cells":[211,212,197,182,167,168,183]},{"id":4,"cells":[200,215,214,199,198,213]},{"id":5,"cells":[37,36,51,50,35,34,33]},{"id":6,"cells":[18,3,2,1,0]},{"id":7,"cells":[45,60,61,46,47,48]},{"id":8,"cells":[150,165,180,195,196,181,166]},{"id":9,"cells":[20,21,22,7,8]},{"id":10,"cells":[111,112,97,82,83,98,113,128]},{"id":11,"cells":[224,209,194,193,208]},{"id":12,"cells":[189,174,175,190]},{"id":13,"cells":[121,136,151,152,137,138,153]},{"id":14,"cells":[154,155,170,169,184]},{"id":15,"cells":[188,173,172,171,156,157]},{"id":16,"cells":[52,53,68,69,54,39,40,25]},{"id":17,"cells":[41,56,71]},{"id":18,"cells":[204,203,202,201,186,185]},{"id":19,"cells":[32,17,16,31,30,15]},{"id":20,"cells":[43,42,27,26]},{"id":21,"cells":[38,23,24,9,10,11,12,13]},{"id":22,"cells":[115,100,85,86]},{"id":23,"cells":[223,222,207,206,205,220]},{"id":24,"cells":[122,123,108,107,106]},{"id":25,"cells":[117,118,103,88,87,72,73]},{"id":26,"cells":[124,139,140,141,142,127]},{"id":27,"cells":[149,164,179,178,177,162,147]},{"id":28,"cells":[119,134,133,148,163]},{"id":29,"cells":[62,63,64,65,80,79]}],"blockers":[0,0,8392704,16,0,524288,0,196641,17309890,2097152,294912,8388608,8388608,24,16,402653188,2097152,12582916,16648,64,2687552,0,33554433,0,0,1,67104,36700164,142608384,2],"metrics":{"count":30,"cells":178,"free":7,"depth":9,"edges":53,"turns":78}}'::jsonb),
(119,'{"arrows":[{"id":0,"cells":[30,31,32,33,34,19,18]},{"id":1,"cells":[195,196,197,198,199,214,213]},{"id":2,"cells":[21,36,51,50,49]},{"id":3,"cells":[4,5,6,7,8,23]},{"id":4,"cells":[209,194,179,164,163,148,149,134]},{"id":5,"cells":[60,61,76,75,90,91,92,77]},{"id":6,"cells":[83,82,81,80,95,94]},{"id":7,"cells":[191,192,193,208,207,222,223]},{"id":8,"cells":[24,25,26,41,56,71,86,87]},{"id":9,"cells":[122,107,108,93,78]},{"id":10,"cells":[139,154,155,170,185,200]},{"id":11,"cells":[3,2,1,16,15,0]},{"id":12,"cells":[102,103,88,89]},{"id":13,"cells":[216,217,218,219]},{"id":14,"cells":[59,44,29,28]},{"id":15,"cells":[64,63,48,47]},{"id":16,"cells":[101,116,117,118,119,104]},{"id":17,"cells":[40,39,38,37]},{"id":18,"cells":[9,10,11,12]},{"id":19,"cells":[180,165,150,135,136]},{"id":20,"cells":[183,168,167,182]},{"id":21,"cells":[128,113,114,99,98]},{"id":22,"cells":[115,130,131,146,147,162,177]},{"id":23,"cells":[109,124,123,138]},{"id":24,"cells":[74,73,72,57]},{"id":25,"cells":[120,121,106,105]},{"id":26,"cells":[175,176,161,160,145,144,129]},{"id":27,"cells":[143,158,157,156,141,126,111,110]},{"id":28,"cells":[53,68,69,54]},{"id":29,"cells":[221,206,205,204]}],"blockers":[2048,0,32768,404889664,16863232,34817,544,0,4096,34817,0,0,0,536871040,2317,0,16797696,5,0,213910544,2,608,128,1048578,262144,0,270926080,41943552,393472,1026],"metrics":{"count":30,"cells":165,"free":8,"depth":10,"edges":60,"turns":63}}'::jsonb),
(120,'{"arrows":[{"id":0,"cells":[79,80,65,50]},{"id":1,"cells":[176,177,162,161,160,145,146,147]},{"id":2,"cells":[35,34,19,18,17,16,31]},{"id":3,"cells":[196,181,182,183,198]},{"id":4,"cells":[125,126,141,142,143,144,159,158]},{"id":5,"cells":[149,148,133,134]},{"id":6,"cells":[215,214,213,212]},{"id":7,"cells":[102,101,100,99,98,113,114]},{"id":8,"cells":[7,6,5,4,3,2]},{"id":9,"cells":[203,218,217,216,201,200,199]},{"id":10,"cells":[9,10,11,12,27,26,41]},{"id":11,"cells":[83,82,81,66]},{"id":12,"cells":[93,78,63,64,49,48]},{"id":13,"cells":[193,194,209,208,207,192]},{"id":14,"cells":[28,13,14]},{"id":15,"cells":[56,57,58,43,44,29]},{"id":16,"cells":[115,130,131,116,117,118,103]},{"id":17,"cells":[73,72,71,86,85,84]},{"id":18,"cells":[178,163,164,179]},{"id":19,"cells":[169,170,171,186]},{"id":20,"cells":[47,46,45,30,15]},{"id":21,"cells":[97,112,127,128,129]},{"id":22,"cells":[88,89,74,59]},{"id":23,"cells":[168,167,152,137,138,139,140,155]},{"id":24,"cells":[36,21,22,37,38,23]},{"id":25,"cells":[204,219,220,221]},{"id":26,"cells":[25,24,39,54,53,68]},{"id":27,"cells":[90,105,120,135]},{"id":28,"cells":[151,166,165,180,195]},{"id":29,"cells":[92,91,76,61,60,75]}],"blockers":[260,32,806354952,64,276824064,0,0,65536,0,268435464,33783938,16777472,1048576,230530,0,16384,4374528,536877057,8192,512,0,65568,49152,524864,0,0,2099856,268435456,0,402653184],"metrics":{"count":30,"cells":166,"free":8,"depth":11,"edges":54,"turns":63}}'::jsonb),
(121,'{"arrows":[{"id":0,"cells":[151,136,135]},{"id":1,"cells":[198,199,200,201,202,203,218,217]},{"id":2,"cells":[158,159,160,161,146,147]},{"id":3,"cells":[152,137,122,107]},{"id":4,"cells":[40,55,54,53,38]},{"id":5,"cells":[88,103,118,117,102]},{"id":6,"cells":[190,205,204,219]},{"id":7,"cells":[56,57,42,43,44,29,28,27]},{"id":8,"cells":[76,91,90,75,60,45,30,15]},{"id":9,"cells":[5,4,3,18,17,2]},{"id":10,"cells":[216,215,214,213]},{"id":11,"cells":[132,133,148,149]},{"id":12,"cells":[187,186,185,184]},{"id":13,"cells":[13,12,11,10,25,24]},{"id":14,"cells":[182,197,196,181,166,165,150]},{"id":15,"cells":[16,1,0]},{"id":16,"cells":[23,8,7,22,21,6]},{"id":17,"cells":[125,110,109,108,93,94,79]},{"id":18,"cells":[120,121,106,105]},{"id":19,"cells":[206,207,208,193,178,163,164,179]},{"id":20,"cells":[72,87,86,85,100,99,98]},{"id":21,"cells":[31,46,61,62,77,78]},{"id":22,"cells":[69,84,83,68]},{"id":23,"cells":[194,209,224,223,222,221]},{"id":24,"cells":[180,195,210]},{"id":25,"cells":[95,80,81,66,51,36,35,20]},{"id":26,"cells":[116,131,130,145]},{"id":27,"cells":[82,97,96,111,126,141,140,155]},{"id":28,"cells":[32,33,34,19]},{"id":29,"cells":[162,177,192,191,176,175,174,189]}],"blockers":[0,16778240,2048,270533120,65536,1056896,0,302097152,32768,0,16777216,0,16793600,302088960,295169,0,0,268435968,0,8388608,167903488,173146144,65552,16778306,0,512,536870980,5122,512,64],"metrics":{"count":30,"cells":168,"free":8,"depth":9,"edges":59,"turns":66}}'::jsonb),
(122,'{"arrows":[{"id":0,"cells":[106,105,120,121,136,135,150]},{"id":1,"cells":[83,68,53,52,51,50,35]},{"id":2,"cells":[199,214,213,212]},{"id":3,"cells":[179,194,209,224,223]},{"id":4,"cells":[85,100,99,98,113,114]},{"id":5,"cells":[62,47,32,31,16,1,2]},{"id":6,"cells":[219,218,217,216,201,186,185,200]},{"id":7,"cells":[76,91,90,75,60]},{"id":8,"cells":[164,163,178,177,176,191]},{"id":9,"cells":[202,203,188,189,190,175]},{"id":10,"cells":[222,207,206,221]},{"id":11,"cells":[64,49,48,63,78]},{"id":12,"cells":[174,159,160,161,162]},{"id":13,"cells":[20,19,34,33,18]},{"id":14,"cells":[182,183,198,197,196,211,210]},{"id":15,"cells":[92,93,94,95,96,81,82,67]},{"id":16,"cells":[89,88,103,104]},{"id":17,"cells":[61,46,45,30]},{"id":18,"cells":[125,140,139,138,137,152,151]},{"id":19,"cells":[166,167,168,169]},{"id":20,"cells":[6,7,22,37,38,39,24]},{"id":21,"cells":[84,69,70,71,86,101,102,87]},{"id":22,"cells":[156,171,170,155,154,153]},{"id":23,"cells":[117,116,131,130,129,144,145]},{"id":24,"cells":[149,148,147,132,133]},{"id":25,"cells":[128,127,142,143,158,173,172,187]},{"id":26,"cells":[165,180,195]},{"id":27,"cells":[27,26,25,10,11]},{"id":28,"cells":[12,13,14,29,44,59,74]},{"id":29,"cells":[28,43,42,41]}],"blockers":[67125248,8192,16384,17476,8388608,403701760,0,131072,1024,144707600,0,5029892,256,0,0,1048578,0,0,1,37753608,0,939524096,262145,16777216,0,576,16384,268435456,16843016,1187874],"metrics":{"count":30,"cells":174,"free":8,"depth":12,"edges":54,"turns":73}}'::jsonb),
(123,'{"arrows":[{"id":0,"cells":[206,221,220,205,204,219,218,203]},{"id":1,"cells":[169,168,167,182,197,212,213]},{"id":2,"cells":[151,152,153,154,155,140,139]},{"id":3,"cells":[17,16,15,30]},{"id":4,"cells":[196,195,210,211]},{"id":5,"cells":[208,223,224,209,194,179,164]},{"id":6,"cells":[199,200,185,186,201,216,217]},{"id":7,"cells":[190,189,174,159,158,143,128,113]},{"id":8,"cells":[87,72,71,70,55,40]},{"id":9,"cells":[0,1,2,3,4,5,20,19]},{"id":10,"cells":[175,160,161,176,191,192,207,222]},{"id":11,"cells":[33,34,35,50,49]},{"id":12,"cells":[141,126,125,124,109,110,95]},{"id":13,"cells":[74,59,44,43,28,29,14]},{"id":14,"cells":[91,90,105,120,121,122,137,136]},{"id":15,"cells":[51,66,67,68,69,54,53,38]},{"id":16,"cells":[65,80,81,82,97,98,83]},{"id":17,"cells":[101,116,117,132,147]},{"id":18,"cells":[100,99,84,85,86]},{"id":19,"cells":[188,173,172,171,156,157]},{"id":20,"cells":[92,107,108,93,78,77]},{"id":21,"cells":[193,178,163,162,177]},{"id":22,"cells":[32,31,46,45]},{"id":23,"cells":[180,181,166,165]},{"id":24,"cells":[23,24,9,10,11,12,13]},{"id":25,"cells":[52,37,22,7,8]},{"id":26,"cells":[58,73,88,103,118,119,104]},{"id":27,"cells":[79,64,63,48,47]},{"id":28,"cells":[115,114,129,130,145,146,131]},{"id":29,"cells":[41,42,27,26]}],"blockers":[50954368,1121,16384,12599312,1123,67117056,1057,50429952,16777216,8,0,138412032,68096,0,0,50331648,50364416,2098176,67109120,2098336,0,1024,0,0,8192,16785408,8192,4194304,554041600,50332168],"metrics":{"count":30,"cells":186,"free":6,"depth":15,"edges":64,"turns":83}}'::jsonb),
(124,'{"arrows":[{"id":0,"cells":[56,41,40,39,24,9,8,23]},{"id":1,"cells":[144,145,160,175,190,191,206]},{"id":2,"cells":[31,16,17,2,1]},{"id":3,"cells":[27,26,25,10,11]},{"id":4,"cells":[107,106,91,76,75,60]},{"id":5,"cells":[88,73,58,59,44,43]},{"id":6,"cells":[47,62,61,46,45,30,15]},{"id":7,"cells":[34,33,18]},{"id":8,"cells":[123,122,121,120,105,90]},{"id":9,"cells":[98,97,96,111,112]},{"id":10,"cells":[114,115,100,101]},{"id":11,"cells":[214,213,212]},{"id":12,"cells":[223,208,207,192,177,162,161,176]},{"id":13,"cells":[197,196,211,210]},{"id":14,"cells":[138,137,136,151,166,165,150,135]},{"id":15,"cells":[14,29,28,13]},{"id":16,"cells":[218,219,220,205,204]},{"id":17,"cells":[7,6,5,4,3]},{"id":18,"cells":[184,199,200,201,216,215]},{"id":19,"cells":[178,163,148,133,118,103,102,117]},{"id":20,"cells":[86,71,72,57]},{"id":21,"cells":[74,89,104,119,134,149]},{"id":22,"cells":[193,194,209]},{"id":23,"cells":[198,183,168,153,154,169]},{"id":24,"cells":[217,202,203,188,187]},{"id":25,"cells":[50,51,36,35,20,19]},{"id":26,"cells":[82,67,66,65,64,63,48,49]},{"id":27,"cells":[52,53,38,37,22,21]},{"id":28,"cells":[189,174,159,158,157,156,171,170]},{"id":29,"cells":[182,181,180,195]}],"blockers":[419496448,0,0,32768,64,167772357,0,131072,80,2622464,2621440,8192,2,0,336,0,562307072,4,10240,4096,8,4194304,0,264192,545521664,196,168820769,33554628,8404992,8192],"metrics":{"count":30,"cells":169,"free":6,"depth":9,"edges":57,"turns":69}}'::jsonb),
(125,'{"arrows":[{"id":0,"cells":[25,10,11,26,27]},{"id":1,"cells":[86,101,116,131,146,145,160,161]},{"id":2,"cells":[58,57,42,41,56,55,70,71]},{"id":3,"cells":[75,76,77,78,79,80,65,64]},{"id":4,"cells":[124,123,122,107,106]},{"id":5,"cells":[153,154,169,168,183,198,197]},{"id":6,"cells":[23,24,9,8,7,6]},{"id":7,"cells":[40,39,54,69,68,83,84]},{"id":8,"cells":[21,20,5]},{"id":9,"cells":[155,170,185,200,199]},{"id":10,"cells":[49,50,51,36,35,34]},{"id":11,"cells":[173,188,203,218,217,216,215,214]},{"id":12,"cells":[121,136,151,166,181,180,165]},{"id":13,"cells":[222,221,220,219]},{"id":14,"cells":[12,13,28,43,44,29]},{"id":15,"cells":[88,89,104,103,118,117,102]},{"id":16,"cells":[72,73,74,59]},{"id":17,"cells":[147,162,177,176,191,206,207]},{"id":18,"cells":[92,93,94,109,108]},{"id":19,"cells":[18,33,32]},{"id":20,"cells":[193,178,179,194,209,224,223]},{"id":21,"cells":[22,37,52,53,38]},{"id":22,"cells":[167,152,137,138,139,140,125]},{"id":23,"cells":[174,159,158,157,156]},{"id":24,"cells":[132,133,148,149]},{"id":25,"cells":[60,61,62,63,48,47,46]},{"id":26,"cells":[213,212,211]},{"id":27,"cells":[196,195,210]},{"id":28,"cells":[0,15,16,17,2,3,4,19]},{"id":29,"cells":[66,81,96,97,82]}],"blockers":[16384,131072,65536,33554432,0,134217728,268435712,32770,0,134217760,524288,201326592,301989896,201328640,0,81925,16384,1048576,16,0,201336832,64,1288,4198944,0,0,134217728,0,4460088,2097216],"metrics":{"count":30,"cells":173,"free":7,"depth":8,"edges":50,"turns":67}}'::jsonb),
(126,'{"arrows":[{"id":0,"cells":[17,16,31,30,15]},{"id":1,"cells":[220,219,218,217,216,215,214,213]},{"id":2,"cells":[98,97,96,95,110,109]},{"id":3,"cells":[111,112,113,114,115,100,101]},{"id":4,"cells":[108,93,92,91]},{"id":5,"cells":[21,20,19,34,33]},{"id":6,"cells":[64,63,48,47,32]},{"id":7,"cells":[39,54,53,38,37]},{"id":8,"cells":[65,66,51,52,67,82,81,80]},{"id":9,"cells":[116,131,130,145,146]},{"id":10,"cells":[149,164,163,178,177,176,191]},{"id":11,"cells":[10,11,12]},{"id":12,"cells":[183,184,185,186,187,172,171]},{"id":13,"cells":[68,83,84,99]},{"id":14,"cells":[200,199,198,197,212,211]},{"id":15,"cells":[135,120,121,122,137,136,151,152]},{"id":16,"cells":[153,138,123,124,125,140]},{"id":17,"cells":[1,2,3,4,5,6]},{"id":18,"cells":[150,165,180,181,196]},{"id":19,"cells":[104,89,74]},{"id":20,"cells":[86,71,72,73,58]},{"id":21,"cells":[202,203,188,173,158,143]},{"id":22,"cells":[40,25,24,23,22,7,8,9]},{"id":23,"cells":[224,223,222,221,206,207]},{"id":24,"cells":[94,79,78,77,76]},{"id":25,"cells":[128,129,144,159,174,175,160]},{"id":26,"cells":[62,61,46,45]},{"id":27,"cells":[42,27,28,13]},{"id":28,"cells":[148,133,134,119,118,103,88]},{"id":29,"cells":[59,44,29,14]}],"blockers":[0,16384,16,268959744,0,65,131073,97,16777216,268436480,8388608,671088640,262144,33554442,0,35718144,20482,675284992,16384,536870912,134217728,37757068,671090688,0,0,4196872,0,0,135266304,0],"metrics":{"count":30,"cells":169,"free":8,"depth":9,"edges":50,"turns":62}}'::jsonb),
(127,'{"arrows":[{"id":0,"cells":[125,140,155,170]},{"id":1,"cells":[105,120,121,106,91,90,75,60]},{"id":2,"cells":[55,70,71,56]},{"id":3,"cells":[9,8,23,24,39,40]},{"id":4,"cells":[31,16,15,0]},{"id":5,"cells":[49,48,47]},{"id":6,"cells":[51,50,65,64,63]},{"id":7,"cells":[148,149,134,119,104]},{"id":8,"cells":[129,130,131,116,117]},{"id":9,"cells":[162,177,178,163,164,179]},{"id":10,"cells":[67,82,97,96,111,126,127]},{"id":11,"cells":[77,76,61,46,45,30]},{"id":12,"cells":[205,220,219,218,217,202,201,200]},{"id":13,"cells":[197,212,211]},{"id":14,"cells":[109,124,139,138]},{"id":15,"cells":[36,35,34,33,32,17,18,19]},{"id":16,"cells":[206,221,222]},{"id":17,"cells":[66,81,80,95,94,79]},{"id":18,"cells":[14,29,44,59,74,73,88,89]},{"id":19,"cells":[21,20,5,4,3,2,1]},{"id":20,"cells":[87,72,57,58,43,42,27,28]},{"id":21,"cells":[216,215,214,213]},{"id":22,"cells":[150,165,166,151,136,135]},{"id":23,"cells":[143,128,113,114,99,100,101,86]},{"id":24,"cells":[52,37,22,7,6]},{"id":25,"cells":[152,167,168,183,198,199,184,169]},{"id":26,"cells":[10,25,26,11]},{"id":27,"cells":[208,207,192,191,190,175,176,161]},{"id":28,"cells":[180,195,196,181,182]},{"id":29,"cells":[193,194,209]}],"blockers":[2101248,2064,67108864,1310720,0,2048,2050,262144,128,536870912,8388992,16,301998080,0,4194304,85721096,0,557152,0,16,262144,8192,0,67108868,524304,704608,0,75497732,704643072,0],"metrics":{"count":30,"cells":169,"free":7,"depth":9,"edges":51,"turns":72}}'::jsonb),
(128,'{"arrows":[{"id":0,"cells":[141,126,127,128,113,98,83,84]},{"id":1,"cells":[219,220,205,190,191]},{"id":2,"cells":[185,186,171,170,169,154,139,138]},{"id":3,"cells":[156,155,140,125]},{"id":4,"cells":[196,197,212,213]},{"id":5,"cells":[62,47,32,31]},{"id":6,"cells":[17,18,19,4,3]},{"id":7,"cells":[180,181,166,165]},{"id":8,"cells":[172,157,142,143,144,145,130,129]},{"id":9,"cells":[193,178,163,162,177,192,207]},{"id":10,"cells":[164,149,148,147]},{"id":11,"cells":[122,121,136,151,150]},{"id":12,"cells":[174,189,188,173,158,159,160]},{"id":13,"cells":[184,199,198,183,182]},{"id":14,"cells":[133,134,119,118,117,102,103]},{"id":15,"cells":[187,202,201,216]},{"id":16,"cells":[135,120,105]},{"id":17,"cells":[54,53,52,37,36,51]},{"id":18,"cells":[2,1,0]},{"id":19,"cells":[29,14,13,28,43,42,27]},{"id":20,"cells":[70,55,40,41,26,11,10,9]},{"id":21,"cells":[86,101,100,115,116,131,132]},{"id":22,"cells":[23,22,7,6,5]},{"id":23,"cells":[109,110,111,96,95]},{"id":24,"cells":[71,56,57,72,73,58,59,44]},{"id":25,"cells":[223,208,209,194,179]},{"id":26,"cells":[137,152,153,168,167]},{"id":27,"cells":[63,64,49,48,33,34]},{"id":28,"cells":[92,107,106,91,90,75,60]},{"id":29,"cells":[68,67,66,65,50,35,20,21]}],"blockers":[2097152,33554944,67176448,549453824,33587202,0,262144,0,67593,0,67176717,0,1536,128,0,0,268697600,545292301,0,0,4456512,16384,262208,268435456,524288,17318912,128,555352064,262144,5767168],"metrics":{"count":30,"cells":172,"free":8,"depth":11,"edges":57,"turns":77}}'::jsonb),
(129,'{"arrows":[{"id":0,"cells":[204,219,220,221]},{"id":1,"cells":[103,102,87,86,101,100,85]},{"id":2,"cells":[23,24,25,26,11,12,13]},{"id":3,"cells":[180,195,210,211,212,213,214,215]},{"id":4,"cells":[52,67,66,51,50,35]},{"id":5,"cells":[131,130,145,160,175,176]},{"id":6,"cells":[186,201,216]},{"id":7,"cells":[70,55,54,39,40,41]},{"id":8,"cells":[222,223,224]},{"id":9,"cells":[128,129,144,159,158,173,172,187]},{"id":10,"cells":[196,181,166,165]},{"id":11,"cells":[56,57,72,73,88]},{"id":12,"cells":[116,117,118,133,148,149,134]},{"id":13,"cells":[80,65,64,63,48]},{"id":14,"cells":[115,114,99,98,113,112,97]},{"id":15,"cells":[106,91,92,93,94,109,124,123]},{"id":16,"cells":[188,203,202,217,218]},{"id":17,"cells":[27,42,43,28,29]},{"id":18,"cells":[157,156,171]},{"id":19,"cells":[4,5,6,7,8,9]},{"id":20,"cells":[37,36,21,20]},{"id":21,"cells":[194,193,192,177,178]},{"id":22,"cells":[170,169,168,167]},{"id":23,"cells":[136,137,122,121,120,135,150]},{"id":24,"cells":[84,83,82,81,96]},{"id":25,"cells":[140,141,126,127,142]},{"id":26,"cells":[16,31,30,45,60,61,62,77]},{"id":27,"cells":[32,17,18,3,2]},{"id":28,"cells":[184,185,200,199,198,197]},{"id":29,"cells":[209,208,207,206,205,190,189,174]}],"blockers":[256,132,0,65857,1572864,2097152,0,131072,0,65536,0,538972418,131072,134217728,18350096,8388608,257,0,64,4,201326592,0,1024,1032,33816640,328192,281051144,0,1032,17318532],"metrics":{"count":30,"cells":170,"free":7,"depth":12,"edges":52,"turns":70}}'::jsonb),
(130,'{"arrows":[{"id":0,"cells":[86,101,100,99,84]},{"id":1,"cells":[144,143,158,157,172,187]},{"id":2,"cells":[35,34,49,48]},{"id":3,"cells":[116,131,132,133,134,119]},{"id":4,"cells":[149,148,147,162,177]},{"id":5,"cells":[173,174,159,160,175,190,189]},{"id":6,"cells":[88,103,102,117,118]},{"id":7,"cells":[224,209,208,193,192]},{"id":8,"cells":[0,15,30,31,16]},{"id":9,"cells":[80,81,82,83,68,69]},{"id":10,"cells":[223,222,221,206,205,220]},{"id":11,"cells":[97,98,113,114,115]},{"id":12,"cells":[71,70,55,54,39,24]},{"id":13,"cells":[122,121,120,105,90,75,60,45]},{"id":14,"cells":[5,6,7,8]},{"id":15,"cells":[44,43,42,57,58]},{"id":16,"cells":[1,2,17,32,33,18]},{"id":17,"cells":[200,215,216,217,202,203,218]},{"id":18,"cells":[151,150,135,136,137,152,167,166]},{"id":19,"cells":[94,79,64,65,50,51,52,67]},{"id":20,"cells":[153,168,183,182]},{"id":21,"cells":[12,11,26,25,40,41,56]},{"id":22,"cells":[107,108,109,124,125,140,139,138]},{"id":23,"cells":[165,180,181,196,195,210]},{"id":24,"cells":[14,29,28,13]},{"id":25,"cells":[214,199,184,185,170,155]},{"id":26,"cells":[127,142,141,156]},{"id":27,"cells":[146,161,176,191]},{"id":28,"cells":[87,72,73]},{"id":29,"cells":[171,186,201]}],"blockers":[4608,131072,8192,16809984,1152,579862530,8,714080290,65536,268439552,0,72,0,256,18874368,0,0,0,8388608,67242498,8388608,134222857,262144,0,0,4735492,537001984,1024,0,131072],"metrics":{"count":30,"cells":166,"free":8,"depth":9,"edges":51,"turns":71}}'::jsonb),
(131,'{"arrows":[{"id":0,"cells":[133,118,119,134,149,164,179,194]},{"id":1,"cells":[211,196,195,210]},{"id":2,"cells":[54,69,70,85,86]},{"id":3,"cells":[16,17,32,47,62,77,78,63]},{"id":4,"cells":[208,209,224,223,222]},{"id":5,"cells":[141,142,127,112,113]},{"id":6,"cells":[178,163,162,161,146,145,160,175]},{"id":7,"cells":[183,198,213]},{"id":8,"cells":[100,101,116,131,132,147,148]},{"id":9,"cells":[34,33,18,19,4,3,2]},{"id":10,"cells":[25,10,11,26,41,42,43]},{"id":11,"cells":[31,46,61,76,91,106,105,90]},{"id":12,"cells":[111,96,95,80,79]},{"id":13,"cells":[107,92,93,94,109,110]},{"id":14,"cells":[49,64,65,50]},{"id":15,"cells":[99,84,83,98,97,82]},{"id":16,"cells":[205,204,189,174,159,144]},{"id":17,"cells":[75,60,45]},{"id":18,"cells":[30,15,0]},{"id":19,"cells":[20,35,36,51,52,37]},{"id":20,"cells":[212,197,182,167,166,181]},{"id":21,"cells":[199,214,215,200,185,184,169,168]},{"id":22,"cells":[218,203,202,201]},{"id":23,"cells":[188,173,158,143,128,129,130,115]},{"id":24,"cells":[104,89,88,73,74,59]},{"id":25,"cells":[192,177,176,191,206]},{"id":26,"cells":[120,135,136,151,152]},{"id":27,"cells":[22,21,6,7,8,23,24,9]},{"id":28,"cells":[44,29,14]},{"id":29,"cells":[67,68,53,38,39]}],"blockers":[16,0,16777216,512,7340162,8388865,65536,0,1,262144,268435456,393216,133128,8392993,524288,671612928,679510020,262144,0,134217728,2,1048576,3145858,1284,268435456,0,8454209,0,0,268436480],"metrics":{"count":30,"cells":172,"free":6,"depth":11,"edges":52,"turns":74}}'::jsonb),
(132,'{"arrows":[{"id":0,"cells":[209,208,193,192,177,178]},{"id":1,"cells":[113,114,129,130,131]},{"id":2,"cells":[62,47,32]},{"id":3,"cells":[175,176,191,206,207]},{"id":4,"cells":[212,197,182,183,184]},{"id":5,"cells":[158,173,188]},{"id":6,"cells":[31,30,15]},{"id":7,"cells":[180,165,166,167,168,169,154,153]},{"id":8,"cells":[68,69,84,83,98,99,100,85]},{"id":9,"cells":[181,196,195,210]},{"id":10,"cells":[224,223,222,221,220,219,204,205]},{"id":11,"cells":[148,149,164,163,162,161,160,145]},{"id":12,"cells":[65,80,79,94,109,124,139]},{"id":13,"cells":[57,56,55,40]},{"id":14,"cells":[111,110,95,96,97]},{"id":15,"cells":[18,33,48,49,64,63]},{"id":16,"cells":[36,37,22,23,8,7]},{"id":17,"cells":[156,171,172,157,142,141,126,125]},{"id":18,"cells":[90,105,106,121,120,135]},{"id":19,"cells":[146,147,132,117,118]},{"id":20,"cells":[9,10,11,12,13,28,29,14]},{"id":21,"cells":[3,2,17,16]},{"id":22,"cells":[34,35,50,51,66,81,82,67]},{"id":23,"cells":[108,93,78,77,76,61]},{"id":24,"cells":[46,45,60,75]},{"id":25,"cells":[87,88,103,104,89,74,59]},{"id":26,"cells":[25,24,39,38]},{"id":27,"cells":[140,155,170,185]},{"id":28,"cells":[143,144,159,174,189]},{"id":29,"cells":[137,136,151,150]}],"blockers":[0,524288,2097152,1,402653225,0,0,536870912,68165632,0,9,68165890,144,68157440,33554688,25165828,2097152,266240,536871552,0,0,64,65536,18874432,537133696,1048576,4292676,0,1024,0],"metrics":{"count":30,"cells":167,"free":8,"depth":10,"edges":50,"turns":69}}'::jsonb),
(133,'{"arrows":[{"id":0,"cells":[54,53,52,51,66,67]},{"id":1,"cells":[111,110,125,140,155]},{"id":2,"cells":[68,69,84,99,100,115,114,129]},{"id":3,"cells":[134,119,118,103,104,89,74]},{"id":4,"cells":[6,7,8,9,10]},{"id":5,"cells":[137,122,121,106,105,90]},{"id":6,"cells":[18,33,34,49,64,79,94]},{"id":7,"cells":[60,61,76,91,92,107,108,93]},{"id":8,"cells":[192,207,222,223]},{"id":9,"cells":[165,150,135,120]},{"id":10,"cells":[153,138,123,124,139]},{"id":11,"cells":[24,23,22,21,20,5,4]},{"id":12,"cells":[154,169,170,185,200]},{"id":13,"cells":[152,151,166,181,180]},{"id":14,"cells":[201,186,187,172,171,156]},{"id":15,"cells":[183,182,197,196,195,210,211]},{"id":16,"cells":[17,16,31,46,45,30]},{"id":17,"cells":[3,2,1]},{"id":18,"cells":[80,81,82,97,98,83]},{"id":19,"cells":[177,162,163,178,193,194,179,164]},{"id":20,"cells":[72,57,58,59,44,43,42,27]},{"id":21,"cells":[204,189,174,159,158,173]},{"id":22,"cells":[217,202,203,218]},{"id":23,"cells":[220,205,190,191]},{"id":24,"cells":[141,142,143,144]},{"id":25,"cells":[41,26,11,12]},{"id":26,"cells":[38,39,40,55,70,71]},{"id":27,"cells":[216,215,214,199,198,213]},{"id":28,"cells":[126,127,128,113]},{"id":29,"cells":[13,28,29,14]}],"blockers":[68157452,134221824,18874368,537919488,570425344,65664,134222848,131136,0,65696,134221824,131072,134217728,0,285476883,146800896,0,0,67110933,537919496,33554432,4194304,0,524544,0,536870912,1048584,0,67373077,0],"metrics":{"count":30,"cells":168,"free":8,"depth":9,"edges":58,"turns":68}}'::jsonb),
(134,'{"arrows":[{"id":0,"cells":[51,36,21,6]},{"id":1,"cells":[60,45,30,31,32]},{"id":2,"cells":[171,186,201,216,217,218,219,220]},{"id":3,"cells":[117,102,87,72,71]},{"id":4,"cells":[1,0,15,16,17,2]},{"id":5,"cells":[12,27,42,43]},{"id":6,"cells":[100,99,98,113]},{"id":7,"cells":[91,92,77,78,79,94]},{"id":8,"cells":[134,119,104,89]},{"id":9,"cells":[154,169,184,185,200,199,214,215]},{"id":10,"cells":[63,64,49,34,19,18]},{"id":11,"cells":[146,131,132,133,148,149,164,163]},{"id":12,"cells":[73,74,59,58,57]},{"id":13,"cells":[112,97,96,111,126,125]},{"id":14,"cells":[212,213,198,197,196,211]},{"id":15,"cells":[165,180,195,210]},{"id":16,"cells":[122,107,106,105,90,75,76]},{"id":17,"cells":[124,123,138,153,168]},{"id":18,"cells":[192,191,176,175,174,189,188,203]},{"id":19,"cells":[120,121,136,151,166,167,182,183]},{"id":20,"cells":[8,9,24,23,22,37,38,39]},{"id":21,"cells":[50,35,20,5,4]},{"id":22,"cells":[86,101,116,115,114,129]},{"id":23,"cells":[83,82,67,66,65]},{"id":24,"cells":[56,41,26,25,10,11]},{"id":25,"cells":[157,158,173,172]},{"id":26,"cells":[141,142,143,128,127]},{"id":27,"cells":[208,207,206,221]},{"id":28,"cells":[55,70,85,84,69,68,53,52]},{"id":29,"cells":[224,209,194,179,178,193]}],"blockers":[0,19924001,671088640,276825090,0,0,100925444,131584,4096,671088644,16,34210304,287310851,720896,0,0,281018760,540672,4,537133572,16777248,16,262148,1026,32,688644,729088,0,2098179,134217728],"metrics":{"count":30,"cells":174,"free":6,"depth":11,"edges":71,"turns":68}}'::jsonb),
(135,'{"arrows":[{"id":0,"cells":[143,142,127,112,113]},{"id":1,"cells":[87,102,101,116,117]},{"id":2,"cells":[168,167,166,165,180,195,210]},{"id":3,"cells":[71,72,73]},{"id":4,"cells":[191,176,175,174,173,158,159]},{"id":5,"cells":[20,5,6,7,8,9]},{"id":6,"cells":[201,216,215,200,199,214,213]},{"id":7,"cells":[177,192,207]},{"id":8,"cells":[126,125,110,111]},{"id":9,"cells":[104,119,134,149,148,163,164]},{"id":10,"cells":[96,81,66,67,68]},{"id":11,"cells":[69,54,39,38,37,52,51]},{"id":12,"cells":[70,55,40,25,10,11]},{"id":13,"cells":[145,144,129,128]},{"id":14,"cells":[80,65,64,49,34,19]},{"id":15,"cells":[162,147,146,131,130]},{"id":16,"cells":[151,136,137,152]},{"id":17,"cells":[178,193,208,223,224,209]},{"id":18,"cells":[92,107,108,123,122]},{"id":19,"cells":[106,91,90,105,120,135,150]},{"id":20,"cells":[79,78,63,48,33,18,17]},{"id":21,"cells":[32,47,62,77,76]},{"id":22,"cells":[44,43,28,27,42,57,56,41]},{"id":23,"cells":[12,13,14]},{"id":24,"cells":[202,217,218,219,204,189,190]},{"id":25,"cells":[31,46,45,30,15,0,1]},{"id":26,"cells":[154,169,184,183,182,197]},{"id":27,"cells":[222,221,206,205,220]},{"id":28,"cells":[109,124,139,138,153]},{"id":29,"cells":[114,115,100,85,86]}],"blockers":[536871426,512,0,0,33280,8392704,4,134217728,536871427,0,6152,36716544,8388608,269222145,0,269230337,67108868,12583424,524288,4,33554432,0,4096,0,131216,8392736,0,0,67108932,2],"metrics":{"count":30,"cells":167,"free":8,"depth":9,"edges":52,"turns":64}}'::jsonb),
(136,'{"arrows":[{"id":0,"cells":[215,200,201,216]},{"id":1,"cells":[105,90,75,60,45,30,15]},{"id":2,"cells":[160,159,158,157,172,173]},{"id":3,"cells":[16,1,2,3,4]},{"id":4,"cells":[212,197,182,167,168,183]},{"id":5,"cells":[211,196,181,166,165,180]},{"id":6,"cells":[169,184,199,198,213,214]},{"id":7,"cells":[48,47,62,63,78,79]},{"id":8,"cells":[23,38,53,54]},{"id":9,"cells":[77,76,91,106,107]},{"id":10,"cells":[81,80,65,64,49]},{"id":11,"cells":[96,97,82,83,98]},{"id":12,"cells":[218,217,202,187,186,171,170,185]},{"id":13,"cells":[95,110,109,94,93,108,123,124]},{"id":14,"cells":[179,194,209,224]},{"id":15,"cells":[104,89,88,103,118,117,116,131]},{"id":16,"cells":[71,70,55,56]},{"id":17,"cells":[208,193,192,191,176,177]},{"id":18,"cells":[151,150,135,120,121,122,137]},{"id":19,"cells":[67,52,37,36,35,34,19]},{"id":20,"cells":[219,220,205,206,207]},{"id":21,"cells":[6,7,8,9]},{"id":22,"cells":[142,143,144,129,130,145,146,161]},{"id":23,"cells":[14,29,28,13]},{"id":24,"cells":[174,175,190,189,188]},{"id":25,"cells":[178,163,148,149,164]},{"id":26,"cells":[58,57,72,87,86,101,100]},{"id":27,"cells":[24,39,40,25,10,11]},{"id":28,"cells":[59,44,43,42,41,26,27]},{"id":29,"cells":[113,128,127,112,111,126]}],"blockers":[0,0,50479104,144703488,64,0,1069057,67144704,335609856,536911872,524296,557846532,1,541097984,0,5373952,335544320,33570816,16,8,147456,142606336,1179648,0,4208,16384,10754,8388608,8388608,4097],"metrics":{"count":30,"cells":174,"free":5,"depth":12,"edges":61,"turns":76}}'::jsonb),
(137,'{"arrows":[{"id":0,"cells":[86,87,88,89,74]},{"id":1,"cells":[115,116,117,132]},{"id":2,"cells":[188,203,204,219,220]},{"id":3,"cells":[66,81,82,97,112,127,126]},{"id":4,"cells":[200,201,216]},{"id":5,"cells":[111,96,95,80,79,64]},{"id":6,"cells":[179,194,209,224]},{"id":7,"cells":[146,147,148,133,134,149,164]},{"id":8,"cells":[101,102,103,104,119,118]},{"id":9,"cells":[210,211,212,213]},{"id":10,"cells":[12,27,42,41,56,55,70,71]},{"id":11,"cells":[40,25,26,11]},{"id":12,"cells":[160,145,130,129,114]},{"id":13,"cells":[163,178,177,192,191,176,175,174]},{"id":14,"cells":[151,150,135,136,137,122,121]},{"id":15,"cells":[197,198,199,214,215]},{"id":16,"cells":[100,85,84,69,54,53,68,67]},{"id":17,"cells":[113,128,143,142,157,172]},{"id":18,"cells":[30,15,0,1,2]},{"id":19,"cells":[21,22,7,8,9,10]},{"id":20,"cells":[14,29,44,59,58,43]},{"id":21,"cells":[45,60,75,76,77,78,93,92]},{"id":22,"cells":[31,16,17,18,19,4]},{"id":23,"cells":[63,48,49,50,35,34]},{"id":24,"cells":[208,207,206,221,222]},{"id":25,"cells":[180,165,166,167,168,153,152]},{"id":26,"cells":[156,155,140,141]},{"id":27,"cells":[107,108,109,110,125,124]},{"id":28,"cells":[61,62,47,46]},{"id":29,"cells":[184,185,170,171,186,187,202]}],"blockers":[1048576,16785536,16777280,134234112,0,12582912,0,64,134352938,16810068,1,0,589824,570556416,0,16777300,278921256,536870912,5770240,1051648,0,0,0,4456448,64,16384,135296,16384,2097152,0],"metrics":{"count":30,"cells":172,"free":8,"depth":10,"edges":55,"turns":74}}'::jsonb),
(138,'{"arrows":[{"id":0,"cells":[151,150,165,166]},{"id":1,"cells":[31,16,17,2,1]},{"id":2,"cells":[85,86,101,102,103]},{"id":3,"cells":[4,3,18,33,48,47,32]},{"id":4,"cells":[129,114,115,130,131,146,147,148]},{"id":5,"cells":[25,24,23,8,7,6]},{"id":6,"cells":[110,95,96,97,112,127,126]},{"id":7,"cells":[53,52,51,36,35,50,65,64]},{"id":8,"cells":[105,120,121,136,135]},{"id":9,"cells":[160,159,144,145]},{"id":10,"cells":[123,108,93,94,79,80]},{"id":11,"cells":[134,133,132,117,116]},{"id":12,"cells":[219,204,205,206]},{"id":13,"cells":[200,185,186,171,156,141,142,157]},{"id":14,"cells":[78,77,62,61,60,75,90]},{"id":15,"cells":[196,197,198,183,184,199,214,213]},{"id":16,"cells":[192,177,162,163,178,179,164]},{"id":17,"cells":[193,194,209]},{"id":18,"cells":[181,180,195,210]},{"id":19,"cells":[59,58,73,72,87,88]},{"id":20,"cells":[81,82,83,84,69,70,71]},{"id":21,"cells":[113,98,99,100]},{"id":22,"cells":[201,202,203,218,217,216]},{"id":23,"cells":[182,167,168,153,154,155]},{"id":24,"cells":[128,143,158,173,172,187]},{"id":25,"cells":[125,140,139,138,137,122,107,106]},{"id":26,"cells":[161,176,175,174,189,190]},{"id":27,"cells":[220,221,222,207,208]},{"id":28,"cells":[9,10,11,12,13]},{"id":29,"cells":[41,42,43,44,29,28,27,26]}],"blockers":[92348416,0,0,2,0,10,33555712,16384,0,16,1572868,35652944,134348800,20971520,262401,262144,537397248,0,0,0,524288,4,294912,83960320,4194304,256,196608,131072,0,42],"metrics":{"count":30,"cells":178,"free":8,"depth":11,"edges":50,"turns":76}}'::jsonb),
(139,'{"arrows":[{"id":0,"cells":[168,153,154,155,140,139,138]},{"id":1,"cells":[43,58,57,72]},{"id":2,"cells":[208,209,224]},{"id":3,"cells":[181,182,197,212,213,198,183]},{"id":4,"cells":[105,90,75,76,61,62,47,46]},{"id":5,"cells":[204,219,218,217]},{"id":6,"cells":[216,201,200,185,184,199]},{"id":7,"cells":[18,3,2,1]},{"id":8,"cells":[25,26,11,12,13,28,27,42]},{"id":9,"cells":[149,148,133,118]},{"id":10,"cells":[53,52,51,36,37,22]},{"id":11,"cells":[15,30,31,16,17]},{"id":12,"cells":[151,136,135,150]},{"id":13,"cells":[87,86,71,56,55]},{"id":14,"cells":[32,33,34,19,20,5,4]},{"id":15,"cells":[14,29,44,59,74]},{"id":16,"cells":[166,165,180,195]},{"id":17,"cells":[157,172,187,202,203,188]},{"id":18,"cells":[50,49,48,63,78,77,92,91]},{"id":19,"cells":[161,146,145,144,129,114,99,84]},{"id":20,"cells":[85,70,69,54,39,38,23]},{"id":21,"cells":[88,103,102,101,100,115,130]},{"id":22,"cells":[147,162,163,178]},{"id":23,"cells":[159,174,189,190,205]},{"id":24,"cells":[141,126,111,96,81,66,67,82]},{"id":25,"cells":[220,221,222,223]},{"id":26,"cells":[160,175,176,191,206,207,192,193]},{"id":27,"cells":[65,80,95,94,109,124,125]},{"id":28,"cells":[143,142,127,112,97,98]},{"id":29,"cells":[164,179,194]}],"blockers":[4096,106962944,0,278657,0,72,0,0,106962946,2097410,0,1099136,65536,1311760,128,536871428,0,269485056,16,1048576,0,109576192,100663300,33554432,268566560,4,536870912,287834624,2621440,4],"metrics":{"count":30,"cells":172,"free":7,"depth":9,"edges":62,"turns":71}}'::jsonb),
(140,'{"arrows":[{"id":0,"cells":[59,44,29]},{"id":1,"cells":[210,195,180,181,196]},{"id":2,"cells":[218,203,202,201,186,187]},{"id":3,"cells":[119,118,103,88,89,74]},{"id":4,"cells":[43,28,13,14]},{"id":5,"cells":[154,169,184,199,200]},{"id":6,"cells":[25,24,39,38,23]},{"id":7,"cells":[8,7,22,37,36,21]},{"id":8,"cells":[9,10,11,12]},{"id":9,"cells":[216,215,214,213,212,197,198]},{"id":10,"cells":[107,122,137,136,151]},{"id":11,"cells":[193,208,209,224]},{"id":12,"cells":[143,144,129,114,99]},{"id":13,"cells":[145,146,147,148,149,134]},{"id":14,"cells":[135,150,165,166,167,168,183,182]},{"id":15,"cells":[62,77,78,79,94,109,124,125]},{"id":16,"cells":[42,57,56,55,40,41,26]},{"id":17,"cells":[66,67,82,83,68]},{"id":18,"cells":[64,65,80,95,96,81]},{"id":19,"cells":[92,91,106,121,120]},{"id":20,"cells":[152,153,138,139,140,155,170]},{"id":21,"cells":[176,175,190,205,220,219,204,189]},{"id":22,"cells":[48,49,50,51,52]},{"id":23,"cells":[58,73,72,87,86,71]},{"id":24,"cells":[194,179,178,163,162,177]},{"id":25,"cells":[223,222,207,192,191,206]},{"id":26,"cells":[20,5,4,19,34]},{"id":27,"cells":[188,173,174,159]},{"id":28,"cells":[84,85,70,69,54]},{"id":29,"cells":[60,45,30,15,0,1,16,31]}],"blockers":[16,0,186648576,17,0,35653636,128,0,16,35653668,16386,0,268435776,25,2,12288,256,192,4325504,0,544,402657600,276889601,65792,33554432,0,5538336,268439872,320,541698],"metrics":{"count":30,"cells":170,"free":6,"depth":11,"edges":66,"turns":68}}'::jsonb),
(141,'{"arrows":[{"id":0,"cells":[219,204,189,190,205]},{"id":1,"cells":[212,197,196,181,182]},{"id":2,"cells":[145,146,161,176]},{"id":3,"cells":[10,11,12,13,14]},{"id":4,"cells":[158,173,188,203,202,217,218]},{"id":5,"cells":[151,166,167,152,137,138,153]},{"id":6,"cells":[178,177,162,147,132]},{"id":7,"cells":[185,186,171,172,157,142]},{"id":8,"cells":[224,223,208,193]},{"id":9,"cells":[91,106,107,108,123,124,139]},{"id":10,"cells":[25,26,41,42,27,28]},{"id":11,"cells":[98,83,68,67,52,53]},{"id":12,"cells":[74,73,72,71,56,57]},{"id":13,"cells":[118,117,116,131]},{"id":14,"cells":[63,64,49,34,33]},{"id":15,"cells":[125,140,141,156,155,170,169]},{"id":16,"cells":[135,150,165]},{"id":17,"cells":[35,20,19,4,5,6,21,22]},{"id":18,"cells":[220,221,206,191,192,207]},{"id":19,"cells":[112,111,96,95,94,93]},{"id":20,"cells":[39,38,37,36]},{"id":21,"cells":[7,8,9]},{"id":22,"cells":[133,134,119,104,103,88,87]},{"id":23,"cells":[75,60,61,46,47,48]},{"id":24,"cells":[136,121,120,105,90]},{"id":25,"cells":[0,1,16,31,32,17]},{"id":26,"cells":[213,198,183,184,199,214]},{"id":27,"cells":[43,58,59,44]},{"id":28,"cells":[54,55,70,69,84,99]},{"id":29,"cells":[115,114,113,128,129,144,159,174]}],"blockers":[262144,67371409,262144,0,262401,67108864,4207624,3803136,138425416,67141632,0,402657280,134217728,262148,33554432,65568,0,1024,0,16777728,33701888,8,276826112,402675712,41943040,0,0,8,536870913,1],"metrics":{"count":30,"cells":167,"free":6,"depth":11,"edges":61,"turns":71}}'::jsonb),
(142,'{"arrows":[{"id":0,"cells":[12,11,10,25,26]},{"id":1,"cells":[179,178,193,192,207,222]},{"id":2,"cells":[31,46,61,60,75,90,105]},{"id":3,"cells":[23,22,37,52,53,54,55,56]},{"id":4,"cells":[28,13,14,29]},{"id":5,"cells":[127,128,113,114,115,116]},{"id":6,"cells":[162,147,146,131,132]},{"id":7,"cells":[92,93,108,123,122]},{"id":8,"cells":[185,170,171,172,187,202,217,218]},{"id":9,"cells":[85,86,101,100,99,84]},{"id":10,"cells":[16,1,0]},{"id":11,"cells":[45,30,15]},{"id":12,"cells":[48,47,32,33,18,17]},{"id":13,"cells":[134,119,104,103,88,89]},{"id":14,"cells":[180,181,166,167]},{"id":15,"cells":[165,150,151,152,137,136]},{"id":16,"cells":[191,176,175,160]},{"id":17,"cells":[159,174,189]},{"id":18,"cells":[6,21,20,19]},{"id":19,"cells":[38,39,40,41,42]},{"id":20,"cells":[112,97,96,95,80,81,66,65]},{"id":21,"cells":[220,219,204,205,206,221]},{"id":22,"cells":[203,188,173,158,143,144,145,130]},{"id":23,"cells":[224,223,208,209]},{"id":24,"cells":[107,106,121,120]},{"id":25,"cells":[197,196,211,212,213,214]},{"id":26,"cells":[182,183,168,153,138,139,154,169]},{"id":27,"cells":[198,199,200,215,216]},{"id":28,"cells":[44,43,58,59,74]},{"id":29,"cells":[49,64,63,78,79,94,109,124]}],"blockers":[16,0,16826368,268435456,276832258,8192,8192,16777216,10485762,524296,0,1024,3072,0,71500034,0,4719145,2097152,7168,268435456,536870916,0,524841,0,0,144703746,167772160,10486018,8396802,234881024],"metrics":{"count":30,"cells":166,"free":7,"depth":9,"edges":61,"turns":68}}'::jsonb),
(143,'{"arrows":[{"id":0,"cells":[159,174,175,176,161,162,147,146]},{"id":1,"cells":[42,41,56,71,72,87]},{"id":2,"cells":[44,29,14]},{"id":3,"cells":[104,89,88,103,102]},{"id":4,"cells":[182,167,168,169,170,155,154,153]},{"id":5,"cells":[122,123,138,137,152,151]},{"id":6,"cells":[75,60,45,30,15]},{"id":7,"cells":[82,83,68,67,66,65,80,79]},{"id":8,"cells":[63,62,61,46,47,48,33,18]},{"id":9,"cells":[200,215,214,213,212,211]},{"id":10,"cells":[35,36,37,38,23,22,21]},{"id":11,"cells":[210,195,196,197,198,199,184,183]},{"id":12,"cells":[28,43,58,59]},{"id":13,"cells":[188,187,172,157,142,141]},{"id":14,"cells":[129,128,113,112,127]},{"id":15,"cells":[31,32,17,16]},{"id":16,"cells":[3,2,1,0]},{"id":17,"cells":[135,120,121,136]},{"id":18,"cells":[105,106,107,108,109,94,93]},{"id":19,"cells":[160,145,130,131,132,133]},{"id":20,"cells":[189,204,205,220,221,222,223]},{"id":21,"cells":[190,191,206,207]},{"id":22,"cells":[49,34,19,4,5]},{"id":23,"cells":[115,116,117,118]},{"id":24,"cells":[100,99,98,97,96,81]},{"id":25,"cells":[55,54,39,24,9,10,11]},{"id":26,"cells":[90,91,92,77]},{"id":27,"cells":[26,27,12,13]},{"id":28,"cells":[219,218,217,202,203]},{"id":29,"cells":[193,192,177,178,179,164,163,148]}],"blockers":[663584,548929545,0,84148224,32,0,65536,67108928,65536,2048,4227392,16,0,131104,268443648,64,0,2592,67108864,0,0,0,167772164,0,1152,134217732,98560,4,3145728,143134728],"metrics":{"count":30,"cells":172,"free":8,"depth":9,"edges":52,"turns":63}}'::jsonb),
(144,'{"arrows":[{"id":0,"cells":[62,47,46,45,30]},{"id":1,"cells":[71,86,85,84,83,98,113]},{"id":2,"cells":[212,211,196,195]},{"id":3,"cells":[151,152,153,138,139,140]},{"id":4,"cells":[37,52,51,50,35]},{"id":5,"cells":[43,58,73,88,89,74,59]},{"id":6,"cells":[202,203,188,173,172]},{"id":7,"cells":[224,209,208,223]},{"id":8,"cells":[171,156,141,126,111,110]},{"id":9,"cells":[101,102,87,72,57]},{"id":10,"cells":[189,174,159,158,143,128,129,130]},{"id":11,"cells":[31,32,33,34,19]},{"id":12,"cells":[216,217,218,219]},{"id":13,"cells":[168,169,184,185,170,155,154]},{"id":14,"cells":[76,77,78,79,80,95,94,93]},{"id":15,"cells":[167,166,165,180]},{"id":16,"cells":[20,5,6,21,22,7]},{"id":17,"cells":[49,48,63,64]},{"id":18,"cells":[91,92,107,106,105]},{"id":19,"cells":[15,16,1,2,3,18]},{"id":20,"cells":[147,162,163,164,179,194]},{"id":21,"cells":[161,176,175,190,191,206,205,204]},{"id":22,"cells":[66,67,68,69]},{"id":23,"cells":[103,118,119,134,149]},{"id":24,"cells":[54,53,38,39,24]},{"id":25,"cells":[183,198,199,200,215,214,213]},{"id":26,"cells":[120,135,136,121]},{"id":27,"cells":[221,222,207,192,193,178,177]},{"id":28,"cells":[11,26,41,42,27]},{"id":29,"cells":[12,13,28,29,14]}],"blockers":[524288,5184,0,9438464,65536,536870912,41216,0,262144,805306368,8388608,0,134217856,8,262144,4,0,4194850,0,33712136,128,33554500,546,1048704,0,4,804865,2139456,536870912,0],"metrics":{"count":30,"cells":167,"free":7,"depth":16,"edges":54,"turns":66}}'::jsonb),
(145,'{"arrows":[{"id":0,"cells":[151,166,181,196,211,210,195]},{"id":1,"cells":[97,98,113,128,129,130,115,116]},{"id":2,"cells":[19,18,17,32]},{"id":3,"cells":[10,25,26,11,12,27,28]},{"id":4,"cells":[96,81,80,95,94,79,64]},{"id":5,"cells":[172,171,156,157]},{"id":6,"cells":[69,54,55,70,71,72]},{"id":7,"cells":[23,22,7,6,5,4]},{"id":8,"cells":[123,122,107,108]},{"id":9,"cells":[121,136,137,152,167,168,183]},{"id":10,"cells":[165,150,135,120,105,106,91,76]},{"id":11,"cells":[67,52,37,38,39,24]},{"id":12,"cells":[213,214,199,184,185,200]},{"id":13,"cells":[3,2,1]},{"id":14,"cells":[56,41,42,43,44,29]},{"id":15,"cells":[179,178,177,192,191,190,175,174]},{"id":16,"cells":[173,188,187,186,201]},{"id":17,"cells":[87,102,117,132,147,148]},{"id":18,"cells":[169,170,155,154,139,124]},{"id":19,"cells":[146,145,160,161]},{"id":20,"cells":[21,36,51,50,49,48,33]},{"id":21,"cells":[0,15,16,31,30]},{"id":22,"cells":[90,75,60,45]},{"id":23,"cells":[149,134,119,118,103,104]},{"id":24,"cells":[223,208,209,194,193]},{"id":25,"cells":[89,88,73,74]},{"id":26,"cells":[140,125,110,111,126,141]},{"id":27,"cells":[53,68,83,84,85,100,101,86]},{"id":28,"cells":[162,163,164]},{"id":29,"cells":[204,203,202,217,218]}],"blockers":[6292480,8519680,768,16384,1048708,268959744,33554432,2105344,75628546,4096,2105344,0,0,2097152,0,329249,0,8388608,1048724,268435456,8196,0,2097152,0,102913,0,65568,16456,0,16777216],"metrics":{"count":30,"cells":171,"free":8,"depth":12,"edges":50,"turns":71}}'::jsonb),
(146,'{"arrows":[{"id":0,"cells":[217,202,187,172,157,158,173]},{"id":1,"cells":[215,200,199,198,183,182]},{"id":2,"cells":[219,220,221,206,191]},{"id":3,"cells":[12,11,10,9,24,39,38,23]},{"id":4,"cells":[8,7,22,21]},{"id":5,"cells":[13,28,29,14]},{"id":6,"cells":[214,213,212,211,210,195,196,197]},{"id":7,"cells":[37,36,35,20]},{"id":8,"cells":[88,73,74,59]},{"id":9,"cells":[52,67,66,51]},{"id":10,"cells":[109,108,93,92,107,122,123]},{"id":11,"cells":[105,90,75,60]},{"id":12,"cells":[144,143,128,113,112,111,96,81]},{"id":13,"cells":[204,205,190,189,188,203]},{"id":14,"cells":[137,136,151,150,135]},{"id":15,"cells":[18,19,34,49,64,65,50]},{"id":16,"cells":[97,82,83,84,99,114,129]},{"id":17,"cells":[148,163,164,149,134,133,118]},{"id":18,"cells":[0,15,16,1]},{"id":19,"cells":[80,79,94,95,110,125,126,127]},{"id":20,"cells":[132,147,146,145,130,131,116,101]},{"id":21,"cells":[179,178,193,192,177,176,161,160]},{"id":22,"cells":[86,71,70,55,40,25]},{"id":23,"cells":[184,169,168]},{"id":24,"cells":[27,26,41,56,57,58,43]},{"id":25,"cells":[216,201,186,171,156,155,170,185]},{"id":26,"cells":[165,166,181,180]},{"id":27,"cells":[76,61,46,31,32,47]},{"id":28,"cells":[117,102,103,104]},{"id":29,"cells":[207,208,223,224,209,194]}],"blockers":[8192,67108864,24117256,16,295040,0,570433543,0,32,144,1773568,262144,656,0,264192,128,12292,285212960,0,1249280,20971528,33570817,8,67108864,32,2,0,17474,0,270663968],"metrics":{"count":30,"cells":177,"free":6,"depth":11,"edges":62,"turns":74}}'::jsonb),
(147,'{"arrows":[{"id":0,"cells":[133,118,117,116,101,86]},{"id":1,"cells":[19,20,21,22,37,36,51,66]},{"id":2,"cells":[148,147,162,177,192,191,176]},{"id":3,"cells":[43,44,29,14,13,28,27]},{"id":4,"cells":[61,60,75,90]},{"id":5,"cells":[178,193,208,207,222,221]},{"id":6,"cells":[163,164,179,194]},{"id":7,"cells":[0,15,30,45,46,31]},{"id":8,"cells":[120,121,122,123,124,125,110,109]},{"id":9,"cells":[183,198,197,212]},{"id":10,"cells":[41,26,11,10]},{"id":11,"cells":[9,24,39,38,23]},{"id":12,"cells":[154,169,168,167,182]},{"id":13,"cells":[203,202,201,186,185,184]},{"id":14,"cells":[56,57,58]},{"id":15,"cells":[33,48,63,78,79,94,93]},{"id":16,"cells":[220,219,218,217,216,215,214]},{"id":17,"cells":[170,171,172,187,188]},{"id":18,"cells":[127,126,141,142]},{"id":19,"cells":[54,69,68,53]},{"id":20,"cells":[108,107,106]},{"id":21,"cells":[103,104,119,134,149]},{"id":22,"cells":[155,156,157,158,173,174,189,190]},{"id":23,"cells":[144,159,160,161,146,131]},{"id":24,"cells":[76,91,92,77,62]},{"id":25,"cells":[47,32,17,16,1]},{"id":26,"cells":[150,165,166,151,152,137]},{"id":27,"cells":[211,196,181,180,195]},{"id":28,"cells":[102,87,72,71,70,55,40,25]},{"id":29,"cells":[81,82,83,98,97]}],"blockers":[268452864,541532160,276841473,301993090,201326848,134283776,0,33554432,1048576,0,33556608,0,512,134222336,0,16777232,134218240,4194404,10485764,2048,0,64,100,268452865,33554432,0,51380480,0,1024,16810000],"metrics":{"count":30,"cells":166,"free":7,"depth":11,"edges":64,"turns":60}}'::jsonb),
(148,'{"arrows":[{"id":0,"cells":[80,81,96,97,82,67,52]},{"id":1,"cells":[195,196,181,182,197]},{"id":2,"cells":[12,27,42,43,58,59,44,29]},{"id":3,"cells":[169,170,155,154]},{"id":4,"cells":[37,36,51,66,65,50]},{"id":5,"cells":[9,24,39,54,53,38]},{"id":6,"cells":[148,147,146,131,130,145,160]},{"id":7,"cells":[219,204,205,220]},{"id":8,"cells":[132,133,134,149]},{"id":9,"cells":[84,99,100,101,102,117,116,115]},{"id":10,"cells":[208,209,224]},{"id":11,"cells":[7,8,23,22,21,6]},{"id":12,"cells":[125,126,111,110,95,94,93]},{"id":13,"cells":[138,123,122,107,92,91,90,75]},{"id":14,"cells":[104,119,118]},{"id":15,"cells":[162,161,176,175,190]},{"id":16,"cells":[127,112,113,128,129,144,159,158]},{"id":17,"cells":[191,206,207,222,223]},{"id":18,"cells":[89,74,73,72,87,88,103]},{"id":19,"cells":[193,178,179,194]},{"id":20,"cells":[215,200,199,214,213,212,211]},{"id":21,"cells":[16,17,32,47,48]},{"id":22,"cells":[152,137,136,135,120,121,106]},{"id":23,"cells":[156,157,172,187,188,189]},{"id":24,"cells":[70,55,40,25,26,11,10]},{"id":25,"cells":[31,30,45,46,61,60]},{"id":26,"cells":[49,64,63]},{"id":27,"cells":[19,34,35,20]},{"id":28,"cells":[4,3,2,1,0]},{"id":29,"cells":[180,165,150,151,166]}],"blockers":[2064,1048576,0,541065216,134217728,2048,32896,0,525312,4272128,0,0,8192,301989888,4272640,128,549453832,1024,673088,1024,0,83886133,304095232,688128,268437536,0,33554432,0,0,1048578],"metrics":{"count":30,"cells":170,"free":8,"depth":10,"edges":55,"turns":79}}'::jsonb),
(149,'{"arrows":[{"id":0,"cells":[179,178,193,192,177,176,191]},{"id":1,"cells":[112,113,128,129]},{"id":2,"cells":[151,152,153,168]},{"id":3,"cells":[98,97,82,67,66,65,64,49]},{"id":4,"cells":[90,75,60,61,62,63,48,33]},{"id":5,"cells":[1,16,31,46]},{"id":6,"cells":[139,140,155,170,169,184]},{"id":7,"cells":[20,21,36,51,50,35,34]},{"id":8,"cells":[26,11,12]},{"id":9,"cells":[102,117,132,133]},{"id":10,"cells":[120,121,106,105]},{"id":11,"cells":[17,18,19,4]},{"id":12,"cells":[43,44,59,58,57,42,27,28]},{"id":13,"cells":[147,146,161,160,175]},{"id":14,"cells":[87,72,71,56,55]},{"id":15,"cells":[215,214,213,198,183,182]},{"id":16,"cells":[108,123,122,107,92,93,78,79]},{"id":17,"cells":[22,23,38,37,52,53,68,83]},{"id":18,"cells":[159,174,189,190]},{"id":19,"cells":[210,195,196,197]},{"id":20,"cells":[0,15,30,45]},{"id":21,"cells":[127,126,141,156,171,186,185]},{"id":22,"cells":[41,40,25,10,9,8,7,6]},{"id":23,"cells":[145,130,131]},{"id":24,"cells":[200,201,216,217,202,203,188,187]},{"id":25,"cells":[118,103,104,89,88,73]},{"id":26,"cells":[207,206,205,220,221]},{"id":27,"cells":[115,114,99,84,69,54,39,24]},{"id":28,"cells":[95,80,81,96,111]},{"id":29,"cells":[172,173,158,157,142,143,144]}],"blockers":[67108864,8389120,32768,2176,2048,525332,32768,1048624,0,0,0,0,0,67371008,135397560,0,436355080,553648138,1,83918848,525328,32832,1050656,512,2129984,4096,0,4194304,18874368,8396800],"metrics":{"count":30,"cells":172,"free":7,"depth":11,"edges":56,"turns":73}}'::jsonb),
(150,'{"arrows":[{"id":0,"cells":[160,145,130,115,116,101,102]},{"id":1,"cells":[62,63,48,47,46,31,16,15]},{"id":2,"cells":[17,2,1]},{"id":3,"cells":[125,124,123,138,153,168]},{"id":4,"cells":[193,208,223,224]},{"id":5,"cells":[209,194,179,178,177,192]},{"id":6,"cells":[89,104,103,118,119]},{"id":7,"cells":[198,183,182,167,152,151,136,121]},{"id":8,"cells":[83,82,97,98,99,100]},{"id":9,"cells":[36,35,34,19,20,5,6,7]},{"id":10,"cells":[66,81,80,79,64]},{"id":11,"cells":[197,212,211,210]},{"id":12,"cells":[44,43,42,41,26,27]},{"id":13,"cells":[140,141,126,127,142,157,172,171]},{"id":14,"cells":[40,55,56,57,58,59,74,73]},{"id":15,"cells":[165,150,135,120,105,90,91]},{"id":16,"cells":[139,154,169]},{"id":17,"cells":[53,54,69,84,85]},{"id":18,"cells":[218,219,220,221,222]},{"id":19,"cells":[86,71,72,87,88]},{"id":20,"cells":[134,133,148,163,162,147,146,131]},{"id":21,"cells":[14,13,28,29]},{"id":22,"cells":[12,11,10,9,8,23,24,25]},{"id":23,"cells":[61,60,45,30]},{"id":24,"cells":[213,214,199,184,185,186]},{"id":25,"cells":[166,181,196]},{"id":26,"cells":[112,111,110,95,96]},{"id":27,"cells":[188,187,202,203,204,205,206]},{"id":28,"cells":[4,3,18,33,32]},{"id":29,"cells":[93,78,77,76]}],"blockers":[64,0,0,16777344,0,262144,0,545292294,65,6291456,268435968,0,2097152,33652872,9044994,603980097,16777216,524352,16,64,4739073,0,2101248,2,134217776,2048,321,48,8388610,0],"metrics":{"count":30,"cells":171,"free":7,"depth":8,"edges":55,"turns":62}}'::jsonb),
(151,'{"arrows":[{"id":0,"cells":[107,108,93,78]},{"id":1,"cells":[163,162,177,178]},{"id":2,"cells":[137,122,121,120,105,106,91,92]},{"id":3,"cells":[62,77,76,61,60,75,90]},{"id":4,"cells":[64,63,48,47,46,45,30]},{"id":5,"cells":[224,209,208,207,192,191,206,205]},{"id":6,"cells":[55,40,25,26]},{"id":7,"cells":[132,147,148,133,134,149,164]},{"id":8,"cells":[42,27,28,13,14,29]},{"id":9,"cells":[217,202,203,188,173,174]},{"id":10,"cells":[175,176,161,160,145,144,143,128]},{"id":11,"cells":[125,124,139,138,123]},{"id":12,"cells":[4,19,20,5]},{"id":13,"cells":[167,182,181]},{"id":14,"cells":[116,101,100,85,86]},{"id":15,"cells":[0,1,2,3,18,17]},{"id":16,"cells":[190,189,204]},{"id":17,"cells":[210,211,196,195]},{"id":18,"cells":[24,39,38,23]},{"id":19,"cells":[169,154,155,170,171,156,157,158]},{"id":20,"cells":[6,21,22,7]},{"id":21,"cells":[54,53,52,37]},{"id":22,"cells":[32,33,34,49,50,51,36]},{"id":23,"cells":[216,215,214,213,212,197]},{"id":24,"cells":[31,16,15]},{"id":25,"cells":[59,58,73,88,103,102,117,118]},{"id":26,"cells":[83,98,99,84,69]},{"id":27,"cells":[109,94,95,110,111]},{"id":28,"cells":[199,184,183,168,153,152,151,166]},{"id":29,"cells":[136,135,150,165,180]}],"blockers":[4227088,0,234897409,537001988,16809984,277021184,256,32,33554592,1026,69468160,4227089,0,536870912,33554432,16777216,0,0,0,1154,0,1048576,1048576,272670749,0,0,2359296,33570816,139264,131072],"metrics":{"count":30,"cells":166,"free":8,"depth":11,"edges":55,"turns":80}}'::jsonb),
(152,'{"arrows":[{"id":0,"cells":[98,113,114,129,144,143]},{"id":1,"cells":[185,200,199,214]},{"id":2,"cells":[90,75,60,45,46,31,30]},{"id":3,"cells":[82,97,112,111,96]},{"id":4,"cells":[67,52,51,50]},{"id":5,"cells":[55,40,41,26,27,28]},{"id":6,"cells":[152,167,182,183]},{"id":7,"cells":[103,104,89,88,87,72,57]},{"id":8,"cells":[53,68,83,84,69]},{"id":9,"cells":[124,139,140,155,154]},{"id":10,"cells":[153,138,123,108,109,94,93]},{"id":11,"cells":[161,176,175,190,189,188,203,218]},{"id":12,"cells":[130,131,132,117,116,115]},{"id":13,"cells":[170,171,172,157,158,173]},{"id":14,"cells":[163,178,179,164,149,134,133]},{"id":15,"cells":[168,169,184]},{"id":16,"cells":[19,4,5,20,21,6]},{"id":17,"cells":[128,127,142]},{"id":18,"cells":[59,74,73,58,43,44,29,14]},{"id":19,"cells":[137,122,107,106,121,120,135]},{"id":20,"cells":[48,63,62,77,76,61]},{"id":21,"cells":[102,101,100,85,86]},{"id":22,"cells":[180,195,196,211,210]},{"id":23,"cells":[35,34,49,64,79,78]},{"id":24,"cells":[54,39,24]},{"id":25,"cells":[193,192,207,206,221,220,219]},{"id":26,"cells":[187,202,217,216,201,186]},{"id":27,"cells":[38,37,22,7,8]},{"id":28,"cells":[15,0,1,16,17,18]},{"id":29,"cells":[150,151,166,181]}],"blockers":[656896,0,0,65552,9437188,262144,100698114,32,16777216,536872000,4,0,525321,2048,660993,2,0,67117056,0,541065216,268435460,128,0,1048580,0,71305218,73752,262144,151322656,4194304],"metrics":{"count":30,"cells":167,"free":7,"depth":14,"edges":57,"turns":75}}'::jsonb),
(153,'{"arrows":[{"id":0,"cells":[23,22,21,6]},{"id":1,"cells":[223,222,221,206,205]},{"id":2,"cells":[94,93,78,77,92]},{"id":3,"cells":[208,193,194,209]},{"id":4,"cells":[149,148,163,164,179]},{"id":5,"cells":[129,130,131,132,147,162,177,178]},{"id":6,"cells":[7,8,9,10,11]},{"id":7,"cells":[0,1,16,15,30,45]},{"id":8,"cells":[215,214,199,184,169,168,167]},{"id":9,"cells":[66,51,36,37,38,39,40]},{"id":10,"cells":[68,83,82,81,80,79]},{"id":11,"cells":[110,95,96,111,126,127,112]},{"id":12,"cells":[146,145,160,175,190]},{"id":13,"cells":[12,13,28,43,58,73,74,59]},{"id":14,"cells":[60,61,76,75]},{"id":15,"cells":[183,182,181,180]},{"id":16,"cells":[46,31,32,17]},{"id":17,"cells":[44,29,14]},{"id":18,"cells":[135,150,151,166,165]},{"id":19,"cells":[56,71,86,85,84,99]},{"id":20,"cells":[189,204,203,188,187,186]},{"id":21,"cells":[49,64,65,50,35,34]},{"id":22,"cells":[220,219,218,217,202]},{"id":23,"cells":[207,192,191,176]},{"id":24,"cells":[19,4,3,2]},{"id":25,"cells":[24,25,26,41,42]},{"id":26,"cells":[153,154,155,170,185,200,201,216]},{"id":27,"cells":[212,213,198,197,196,211,210]},{"id":28,"cells":[134,133,118,103,102,101,100,115]},{"id":29,"cells":[136,121,106,105,120]}],"blockers":[0,206569728,134250752,0,8,16,139264,671399936,262144,33693696,16388,1601,4194306,131072,0,0,16777216,0,0,5242912,67141888,65664,1052225,302518368,128,139264,0,0,4198434,134512640],"metrics":{"count":30,"cells":166,"free":8,"depth":10,"edges":61,"turns":61}}'::jsonb),
(154,'{"arrows":[{"id":0,"cells":[159,158,173,188,187,172,157,156]},{"id":1,"cells":[90,105,106,107,122,137,138]},{"id":2,"cells":[42,57,58,43,28,13,12,11]},{"id":3,"cells":[140,155,170,169,184,183,182]},{"id":4,"cells":[109,94,93,78,63,64,79,80]},{"id":5,"cells":[4,19,18,33,34,35,50,49]},{"id":6,"cells":[142,143,144,129,130,131]},{"id":7,"cells":[220,221,206,191,192]},{"id":8,"cells":[74,59,44]},{"id":9,"cells":[32,31,16,17,2]},{"id":10,"cells":[193,208,207,222,223]},{"id":11,"cells":[45,30,15]},{"id":12,"cells":[56,71,72,87,88,73]},{"id":13,"cells":[117,102,103,118,119,104,89]},{"id":14,"cells":[194,209,224]},{"id":15,"cells":[9,24,25,10]},{"id":16,"cells":[120,135,150,165,166,151]},{"id":17,"cells":[36,51,66,81,96,95,110]},{"id":18,"cells":[218,219,204,189,190,205]},{"id":19,"cells":[162,147,132,133]},{"id":20,"cells":[48,47,46]},{"id":21,"cells":[197,198,199,200,215,216,217]},{"id":22,"cells":[23,8,7,6]},{"id":23,"cells":[40,39,54,55,70,85,86,101]},{"id":24,"cells":[75,60,61,76,91,92,77]},{"id":25,"cells":[214,213,212]},{"id":26,"cells":[176,177,178,179,164]},{"id":27,"cells":[141,126,125,124,139,154]},{"id":28,"cells":[195,196,181,180]},{"id":29,"cells":[68,83,84,99,114,115,100]}],"blockers":[134283272,134742088,4227616,268435456,545402880,1050624,524288,17408,0,0,16384,0,4,256,0,0,17826306,136314888,128,0,2048,279680,544,67109056,1049088,0,8448,35651592,0,8421376],"metrics":{"count":30,"cells":170,"free":8,"depth":9,"edges":52,"turns":72}}'::jsonb),
(155,'{"arrows":[{"id":0,"cells":[162,161,176,191]},{"id":1,"cells":[169,154,155,140,139,138]},{"id":2,"cells":[62,77,76,61,60,45]},{"id":3,"cells":[25,10,11]},{"id":4,"cells":[57,72,73,74,89,104,119]},{"id":5,"cells":[99,98,113,128]},{"id":6,"cells":[150,135,120,105,90,91,106]},{"id":7,"cells":[189,188,203,202]},{"id":8,"cells":[136,137,122,123,108]},{"id":9,"cells":[2,3,4,19,34,35,20]},{"id":10,"cells":[118,117,116,101,86,87,88]},{"id":11,"cells":[133,134,149,164,179,194]},{"id":12,"cells":[17,16,1,0]},{"id":13,"cells":[27,26,41,40,55,56,71]},{"id":14,"cells":[190,205,206,221]},{"id":15,"cells":[129,114,115,100,85,84,83,82]},{"id":16,"cells":[151,152,153,168,167]},{"id":17,"cells":[12,13,28,43,44,29]},{"id":18,"cells":[80,81,96,95,94,109]},{"id":19,"cells":[145,144,143,142,141,156,171,170]},{"id":20,"cells":[200,185,184,183,182,181]},{"id":21,"cells":[198,197,212,213,214,215,216]},{"id":22,"cells":[8,9,24,39,38,53]},{"id":23,"cells":[166,165,180]},{"id":24,"cells":[63,64,65,66,51]},{"id":25,"cells":[210,195,196,211]},{"id":26,"cells":[23,22,7,6]},{"id":27,"cells":[173,172,157,158,159,174,175]},{"id":28,"cells":[148,163,178,193,208,223,222,207]},{"id":29,"cells":[46,31,30,15]}],"blockers":[16384,320,536875008,131072,2048,134742144,43057408,36700160,16777728,0,16,0,0,17409,0,262148,8388608,0,3145730,8454146,8388608,268451840,134774944,33554432,67108864,0,4608,268437505,140305,4096],"metrics":{"count":30,"cells":168,"free":6,"depth":9,"edges":54,"turns":67}}'::jsonb),
(156,'{"arrows":[{"id":0,"cells":[26,11,12,13]},{"id":1,"cells":[224,223,222,207,206,221,220,219]},{"id":2,"cells":[72,57,56,71,70,55,40,41]},{"id":3,"cells":[54,53,38,37]},{"id":4,"cells":[69,84,85,86,87,102,103]},{"id":5,"cells":[47,46,45,30]},{"id":6,"cells":[135,136,151,150,165]},{"id":7,"cells":[122,123,124,109,108]},{"id":8,"cells":[199,184,185,200,201,216,215]},{"id":9,"cells":[16,17,32,33,48,63,78]},{"id":10,"cells":[197,198,213,212]},{"id":11,"cells":[107,92,91,76,75]},{"id":12,"cells":[157,172,173,158,143,142,141]},{"id":13,"cells":[74,89,88,73,58,59,44]},{"id":14,"cells":[154,169,170,155,156]},{"id":15,"cells":[167,166,181,180,195]},{"id":16,"cells":[164,179,178,193,194,209]},{"id":17,"cells":[0,1,2,3,4,19,18]},{"id":18,"cells":[159,160,145,146]},{"id":19,"cells":[42,27,28,29,14]},{"id":20,"cells":[79,80,95,96,97,98]},{"id":21,"cells":[140,139,138,137]},{"id":22,"cells":[34,49,50,65,66]},{"id":23,"cells":[117,132,147,162,163,148,133]},{"id":24,"cells":[35,20,5,6,7,8,9,10]},{"id":25,"cells":[129,114,99,100,101,116]},{"id":26,"cells":[128,127,126,125,110]},{"id":27,"cells":[120,121,106,105]},{"id":28,"cells":[177,176,175,174,189,204,205]},{"id":29,"cells":[188,203,202,187,186,171]}],"blockers":[524288,1280,532480,20972064,0,131072,32768,134219776,1024,2098304,0,0,2097216,524288,8720384,0,2,512,8388608,0,33554448,64,8212,532497,524289,268697602,22020096,0,65538,89149440],"metrics":{"count":30,"cells":172,"free":6,"depth":9,"edges":53,"turns":76}}'::jsonb),
(157,'{"arrows":[{"id":0,"cells":[37,52,67,82,81,66,65,50]},{"id":1,"cells":[110,109,124,125,140]},{"id":2,"cells":[54,55,70,71,56]},{"id":3,"cells":[14,13,28,27,12]},{"id":4,"cells":[190,175,160,145,146,161]},{"id":5,"cells":[208,193,194,209]},{"id":6,"cells":[220,219,218,217,216,201,202,187]},{"id":7,"cells":[142,143,144,159,158,157,172,173]},{"id":8,"cells":[86,87,72,57,42,43,44,29]},{"id":9,"cells":[6,5,4,3,2,1]},{"id":10,"cells":[152,167,182,183,198]},{"id":11,"cells":[210,195,196,211,212,197]},{"id":12,"cells":[97,112,127,126]},{"id":13,"cells":[148,163,164,179]},{"id":14,"cells":[77,92,107,108,123]},{"id":15,"cells":[121,120,135,150,165,166,181]},{"id":16,"cells":[141,156,171,186,185,200]},{"id":17,"cells":[214,199,184,169,154,155,170]},{"id":18,"cells":[113,98,99,100,85,84,69]},{"id":19,"cells":[134,133,132,131,116,115,114]},{"id":20,"cells":[117,102,103,88]},{"id":21,"cells":[73,58,59,74,89]},{"id":22,"cells":[174,189,188,203,204,205,206,221]},{"id":23,"cells":[61,62,63,48,47,32]},{"id":24,"cells":[23,24,9,10]},{"id":25,"cells":[7,22,21,36,35,20,19,18]},{"id":26,"cells":[15,30,45,60,75,90,91,106]},{"id":27,"cells":[122,137,138,153,168]},{"id":28,"cells":[38,39,40,41,26]},{"id":29,"cells":[223,222,207,192,177,162]}],"blockers":[33554944,196608,268435456,0,4194304,0,33558657,541073424,8,0,0,142624256,134266882,32,134218752,2048,0,65536,285212676,67391490,2097416,532512,0,512,8,67108864,34816,1024,0,1573128],"metrics":{"count":30,"cells":180,"free":7,"depth":12,"edges":53,"turns":75}}'::jsonb),
(158,'{"arrows":[{"id":0,"cells":[150,165,180,195,196,197,212,211]},{"id":1,"cells":[19,20,21,36,37,38,23]},{"id":2,"cells":[194,179,178,163,164]},{"id":3,"cells":[135,136,137,122,121]},{"id":4,"cells":[1,16,17,2]},{"id":5,"cells":[114,113,128,143,158]},{"id":6,"cells":[77,78,93,92]},{"id":7,"cells":[86,85,84,83,98]},{"id":8,"cells":[213,198,199,200,185,184]},{"id":9,"cells":[73,88,89,104,119,118,103,102]},{"id":10,"cells":[56,71,72,87]},{"id":11,"cells":[57,58,59,44]},{"id":12,"cells":[96,81,66,67,52]},{"id":13,"cells":[99,100,115,116,131,132]},{"id":14,"cells":[149,148,147,146,161,162]},{"id":15,"cells":[47,46,45]},{"id":16,"cells":[94,109,124,123,108,107]},{"id":17,"cells":[34,49,64,65,50,51]},{"id":18,"cells":[61,62,63,48]},{"id":19,"cells":[8,9,24,39,54,53,68]},{"id":20,"cells":[186,187,172,173,188]},{"id":21,"cells":[203,204,205,206,191,176,177]},{"id":22,"cells":[129,144,159,174,189,190,175,160]},{"id":23,"cells":[120,105,106,91,76,75]},{"id":24,"cells":[0,15,30,31,32,33,18]},{"id":25,"cells":[220,219,218,217,216,215,214]},{"id":26,"cells":[12,13,14]},{"id":27,"cells":[169,168,153,138,139,140,155,156]},{"id":28,"cells":[40,25,10,11,26,27,42,43]},{"id":29,"cells":[221,222,223,224,209,208,193]}],"blockers":[0,524288,0,8388608,0,36700160,8388608,36700192,1,8466624,538993152,67108864,2,0,4,0,8388608,531456,16777216,36700320,35651584,4,268443776,0,0,257,0,4210724,2048,335563268],"metrics":{"count":30,"cells":174,"free":8,"depth":13,"edges":55,"turns":70}}'::jsonb),
(159,'{"arrows":[{"id":0,"cells":[53,52,51,36,35,50,49]},{"id":1,"cells":[141,140,139,154,169]},{"id":2,"cells":[203,204,205,220,221,206,207]},{"id":3,"cells":[54,69,68,83,82,81]},{"id":4,"cells":[105,120,135,136,151,150,165,180]},{"id":5,"cells":[62,77,92,91]},{"id":6,"cells":[193,208,209,194]},{"id":7,"cells":[47,48,63,64,65,66,67]},{"id":8,"cells":[58,57,72,73,74,59]},{"id":9,"cells":[185,170,155,156,171,186]},{"id":10,"cells":[37,38,39]},{"id":11,"cells":[184,183,182,197,198,213]},{"id":12,"cells":[89,88,103,118,133,148,149]},{"id":13,"cells":[97,96,95,80,79,94,93]},{"id":14,"cells":[76,61,46,31]},{"id":15,"cells":[112,111,110,125]},{"id":16,"cells":[29,28,43,42,27]},{"id":17,"cells":[100,99,114,113,128,143,142,127]},{"id":18,"cells":[84,85,70,71,86,87]},{"id":19,"cells":[132,131,116,101,102]},{"id":20,"cells":[15,16,1,2,17,32,33,18]},{"id":21,"cells":[216,201,200,199,214]},{"id":22,"cells":[7,8,9,24,23,22,21,20]},{"id":23,"cells":[181,196,195,210,211,212]},{"id":24,"cells":[189,190,175,160,161,146,145]},{"id":25,"cells":[174,173,158,159,144,129]},{"id":26,"cells":[162,163,178,179]},{"id":27,"cells":[168,153,152,137,122,121]},{"id":28,"cells":[192,191,176,177]},{"id":29,"cells":[13,12,11,26,41,56,55,40]}],"blockers":[16512,2099200,64,24608,8388608,0,67178752,262408,65536,2097152,536936448,0,0,32,1048576,2097666,536870912,4236425,4096,4096,0,0,1048576,2099204,167903250,4588552,0,16,67108864,0],"metrics":{"count":30,"cells":177,"free":7,"depth":9,"edges":51,"turns":79}}'::jsonb),
(160,'{"arrows":[{"id":0,"cells":[15,30,45,46,61,60]},{"id":1,"cells":[0,1,2,17,16]},{"id":2,"cells":[68,69,84,83,82,81,80]},{"id":3,"cells":[51,66,67,52]},{"id":4,"cells":[117,116,115,130]},{"id":5,"cells":[221,222,223,208,193]},{"id":6,"cells":[220,219,218,217]},{"id":7,"cells":[126,141,156,157,158,173,174,159]},{"id":8,"cells":[91,106,107,108,123,122,121]},{"id":9,"cells":[29,28,27,12,13]},{"id":10,"cells":[154,155,170,169,168,153,152]},{"id":11,"cells":[75,90,105,120,135]},{"id":12,"cells":[183,198,197,212,211]},{"id":13,"cells":[37,22,7,6,5]},{"id":14,"cells":[161,162,177,176]},{"id":15,"cells":[93,92,77,62,47]},{"id":16,"cells":[140,139,138,137,136,151,150]},{"id":17,"cells":[216,215,214,213]},{"id":18,"cells":[102,87,72,73,74,59,44]},{"id":19,"cells":[127,112,113,114,129,144,145,160]},{"id":20,"cells":[85,100,99,98,97]},{"id":21,"cells":[9,8,23,24,39,40,55,70]},{"id":22,"cells":[175,190,191,192,207]},{"id":23,"cells":[196,181,180,195]},{"id":24,"cells":[165,166,167,182]},{"id":25,"cells":[19,18,33,32,31]},{"id":26,"cells":[185,184,199,200,201,186,171]},{"id":27,"cells":[134,119,118,133,148,149,164]},{"id":28,"cells":[163,178,179,194]},{"id":29,"cells":[101,86,71,56]}],"blockers":[0,1,34816,8192,4718656,402915840,135168,3670020,2048,0,65536,25231360,0,2,88081536,33554434,0,4096,512,4194368,35072,5767248,32,0,4096,1,8332,268435456,0,0],"metrics":{"count":30,"cells":165,"free":7,"depth":10,"edges":50,"turns":61}}'::jsonb),
(161,'{"arrows":[{"id":0,"cells":[111,110,95,80,79,64,49]},{"id":1,"cells":[37,52,53,68,67]},{"id":2,"cells":[146,147,132,133]},{"id":3,"cells":[150,151,152,153,154,169,168]},{"id":4,"cells":[217,202,201,216]},{"id":5,"cells":[26,11,12,13,28,29,44]},{"id":6,"cells":[171,170,185,184,199,214,215]},{"id":7,"cells":[62,61,76,91,106]},{"id":8,"cells":[155,156,157,142,143,128,127]},{"id":9,"cells":[60,75,90,105,120]},{"id":10,"cells":[183,182,167,166,165]},{"id":11,"cells":[54,39,40,25]},{"id":12,"cells":[158,173,172,187]},{"id":13,"cells":[32,17,2,3]},{"id":14,"cells":[104,89,88,103,102,117,118]},{"id":15,"cells":[148,163,162,161,160,175,176]},{"id":16,"cells":[65,66,51,50]},{"id":17,"cells":[10,9,24,23,8]},{"id":18,"cells":[85,100,101,86,87]},{"id":19,"cells":[181,196,195,210,211,212,213]},{"id":20,"cells":[56,57,58,59,74,73]},{"id":21,"cells":[116,131,130,145,144,159,174]},{"id":22,"cells":[92,77,78,63,48,33,34,19]},{"id":23,"cells":[191,190,189,188,203,204,205]},{"id":24,"cells":[136,137,138,139,140,141]},{"id":25,"cells":[124,109,108,93,94]},{"id":26,"cells":[209,224,223,222,207,192,193]},{"id":27,"cells":[81,82,97,98]},{"id":28,"cells":[84,69,70,55]},{"id":29,"cells":[47,46,31,16,1,0,15]}],"blockers":[4194304,4260481,0,1024,0,68173824,67108880,17302536,33554944,525320,0,131072,16,131104,0,0,541065217,0,16384,67108944,272695939,8388608,0,67108864,2130180,134496257,0,278528,133120,525832],"metrics":{"count":30,"cells":171,"free":8,"depth":11,"edges":57,"turns":76}}'::jsonb),
(162,'{"arrows":[{"id":0,"cells":[70,69,54,53]},{"id":1,"cells":[133,132,147,148]},{"id":2,"cells":[195,196,211,210]},{"id":3,"cells":[2,1,0]},{"id":4,"cells":[11,12,13]},{"id":5,"cells":[126,141,156,171,170,169,168]},{"id":6,"cells":[164,163,162,161,176]},{"id":7,"cells":[19,34,33,32,17,16]},{"id":8,"cells":[48,49,64,63]},{"id":9,"cells":[21,20,5,4,3]},{"id":10,"cells":[120,121,136,135]},{"id":11,"cells":[143,158,157,172,187,186,185,200]},{"id":12,"cells":[151,152,153,154,155]},{"id":13,"cells":[68,67,52,51]},{"id":14,"cells":[183,184,199,214,213]},{"id":15,"cells":[125,124,139,138]},{"id":16,"cells":[105,90,75,60,45]},{"id":17,"cells":[106,91,76,77,62,61,46]},{"id":18,"cells":[24,25,40,41]},{"id":19,"cells":[39,38,23,8,9,10]},{"id":20,"cells":[55,56,71,72]},{"id":21,"cells":[224,223,222,221,206,207]},{"id":22,"cells":[94,93,92,107,108,123,122]},{"id":23,"cells":[208,209,194,179,178,177,192,191]},{"id":24,"cells":[205,190,175,160,145,146]},{"id":25,"cells":[26,27,28,29,44,59,58,57]},{"id":26,"cells":[65,50,35,36,37,22,7,6]},{"id":27,"cells":[198,197,182,181,166,165,180]},{"id":28,"cells":[220,219,218,217,216,201,202]},{"id":29,"cells":[104,89,88,87,102,117,116,101]}],"blockers":[67313920,0,0,0,0,134217728,10485760,0,196608,8,0,0,16779360,67305728,4,1024,8,136,33554432,16,0,8388608,1024,151013376,2,68362497,520,4,27262976,34865168],"metrics":{"count":30,"cells":166,"free":8,"depth":8,"edges":50,"turns":64}}'::jsonb),
(163,'{"arrows":[{"id":0,"cells":[2,1,16,15]},{"id":1,"cells":[72,71,86,101,102,117,116,131]},{"id":2,"cells":[167,152,153,154,155,140,139,138]},{"id":3,"cells":[137,122,121]},{"id":4,"cells":[52,37,22,21,6]},{"id":5,"cells":[28,29,44,43,58,59]},{"id":6,"cells":[177,176,191,190,205]},{"id":7,"cells":[49,34,35,20,5,4,3]},{"id":8,"cells":[25,10,9]},{"id":9,"cells":[75,60,45,30]},{"id":10,"cells":[195,180,165,150,135,136,151,166]},{"id":11,"cells":[178,179,164,163,162,161,146,147]},{"id":12,"cells":[222,221,220]},{"id":13,"cells":[89,104,119,118,103,88,73]},{"id":14,"cells":[63,48,33,32,17,18,19]},{"id":15,"cells":[38,53,68,67,66,51,36]},{"id":16,"cells":[31,46,61,76,91,106,105,90]},{"id":17,"cells":[200,201,202,203,188,189,204]},{"id":18,"cells":[196,181,182,183,198,213,212]},{"id":19,"cells":[141,142,157,158,143,128,113,114]},{"id":20,"cells":[218,217,216,215]},{"id":21,"cells":[14,13,12,11,26,27]},{"id":22,"cells":[56,55,40,41,42,57]},{"id":23,"cells":[206,207,208,193,194,209,224,223]},{"id":24,"cells":[107,92,77,62]},{"id":25,"cells":[124,123,108,109,110,125]},{"id":26,"cells":[170,171,172,173,174,175,160,159]},{"id":27,"cells":[24,39,54,69,84,85,70]},{"id":28,"cells":[98,97,112,111]},{"id":29,"cells":[168,169,184]}],"blockers":[0,8394816,1032,0,0,0,4096,1,145,1,262144,0,1310720,2097184,136315312,16,513,0,0,8194,262144,32,8394818,1314816,16385,68288516,525316,4194560,50397184,0],"metrics":{"count":30,"cells":179,"free":8,"depth":10,"edges":52,"turns":68}}'::jsonb),
(164,'{"arrows":[{"id":0,"cells":[85,70,71,86,87,102]},{"id":1,"cells":[108,93,94,95,80]},{"id":2,"cells":[58,43,28,27,12,11,10]},{"id":3,"cells":[215,200,199,214]},{"id":4,"cells":[73,72,57,56,41,42]},{"id":5,"cells":[59,44,29,14,13]},{"id":6,"cells":[192,191,190,189,188,187,186,201]},{"id":7,"cells":[206,221,222,223,208,193,178]},{"id":8,"cells":[163,148,133,134,149,164]},{"id":9,"cells":[84,83,98,113,128,129,144,143]},{"id":10,"cells":[65,64,49,48,33,34]},{"id":11,"cells":[114,115,130,145,160,161,162,177]},{"id":12,"cells":[166,151,136,121,120,135]},{"id":13,"cells":[103,104,89,74]},{"id":14,"cells":[37,22,7,6]},{"id":15,"cells":[63,62,47,32,17,16]},{"id":16,"cells":[119,118,117,116,131,132]},{"id":17,"cells":[81,96,111,126,127,142]},{"id":18,"cells":[139,124,125,140]},{"id":19,"cells":[79,78,77,76,91,92]},{"id":20,"cells":[35,50,51,52]},{"id":21,"cells":[26,25,24,23,38,53]},{"id":22,"cells":[45,46,61,60]},{"id":23,"cells":[210,211,196,197,212]},{"id":24,"cells":[184,169,168,183]},{"id":25,"cells":[122,137,138,153,152]},{"id":26,"cells":[167,182,181,180,195]},{"id":27,"cells":[174,159,158,173,172,171,170,185]},{"id":28,"cells":[219,218,203,202,217,216]},{"id":29,"cells":[0,1,2,3,4,5,20,19]}],"blockers":[67776,537920512,536887296,0,36,536887300,268435456,74036,0,33951744,3162164,192,75497472,32,536870912,0,256,402653248,134217736,139779,2097204,402653760,0,0,0,4096,8388608,8,8388616,32768],"metrics":{"count":30,"cells":173,"free":6,"depth":10,"edges":62,"turns":70}}'::jsonb),
(165,'{"arrows":[{"id":0,"cells":[221,222,207,206,205,220]},{"id":1,"cells":[17,2,3,4]},{"id":2,"cells":[200,215,214,213,198,183,182,197]},{"id":3,"cells":[158,143,128,129,130,145,144,159]},{"id":4,"cells":[154,139,140,125,124,109,108,123]},{"id":5,"cells":[147,148,163,162,161,160]},{"id":6,"cells":[155,156,141,142,157]},{"id":7,"cells":[27,26,25,10,11]},{"id":8,"cells":[127,112,113,114,99]},{"id":9,"cells":[5,20,21,6]},{"id":10,"cells":[75,90,105,106,107,92,93,94]},{"id":11,"cells":[1,0,15,30,31,32,33,18]},{"id":12,"cells":[176,191,192,193]},{"id":13,"cells":[168,169,170,185,184,199]},{"id":14,"cells":[65,50,51,36,35,34,49,64]},{"id":15,"cells":[76,61,62,63,48,47]},{"id":16,"cells":[211,210,195,196,181,166]},{"id":17,"cells":[42,41,40,39,24]},{"id":18,"cells":[87,102,117,132,131,146]},{"id":19,"cells":[101,86,71,70,69,54]},{"id":20,"cells":[57,72,73,88]},{"id":21,"cells":[103,104,89,74,59,44,43,28]},{"id":22,"cells":[53,38,23,8,9]},{"id":23,"cells":[224,223,208,209,194,179]},{"id":24,"cells":[187,202,201,186,171,172,173,188]},{"id":25,"cells":[151,152,153,138,137]},{"id":26,"cells":[78,79,80,81,66,67,52,37]},{"id":27,"cells":[203,204,189,174,175,190]},{"id":28,"cells":[95,96,97,82,83,84]},{"id":29,"cells":[12,13,14]}],"blockers":[0,541065856,0,134217728,33562628,33554520,16777216,536870912,273285120,0,271319296,2,8388608,4,67118100,0,33590272,4194304,4129,4325376,10489888,536870912,536871040,538968064,134217728,0,0,1,3932160,0],"metrics":{"count":30,"cells":181,"free":7,"depth":10,"edges":56,"turns":77}}'::jsonb),
(166,'{"arrows":[{"id":0,"cells":[174,175,190,191,192,207,208]},{"id":1,"cells":[148,147,146,161]},{"id":2,"cells":[140,141,142,143,144,129,114,99]},{"id":3,"cells":[18,3,4,19,20,35,34]},{"id":4,"cells":[205,204,219,218]},{"id":5,"cells":[212,213,198,183,168,169,184]},{"id":6,"cells":[206,221,222,223,224,209]},{"id":7,"cells":[185,200,199,214]},{"id":8,"cells":[107,108,109,94,95,96,111]},{"id":9,"cells":[181,166,167,152,151]},{"id":10,"cells":[87,72,73,58]},{"id":11,"cells":[37,38,39,24,9,8]},{"id":12,"cells":[153,154,155,156]},{"id":13,"cells":[2,1,0]},{"id":14,"cells":[48,47,32,17]},{"id":15,"cells":[159,160,145,130,131]},{"id":16,"cells":[105,90,91,76,61,46,31]},{"id":17,"cells":[113,128,127,126]},{"id":18,"cells":[21,36,51,66,67,82]},{"id":19,"cells":[53,68,69,54,55]},{"id":20,"cells":[62,77,78,63,64]},{"id":21,"cells":[14,13,28,43,42,27]},{"id":22,"cells":[163,164,149,134,133,132,117,118]},{"id":23,"cells":[98,83,84,85,70,71]},{"id":24,"cells":[122,121,136,135,120]},{"id":25,"cells":[180,195,210,211,196,197,182]},{"id":26,"cells":[172,187,188,173,158]},{"id":27,"cells":[215,216,201,186,171,170]},{"id":28,"cells":[12,11,26,41,40,25]},{"id":29,"cells":[104,103,88,89,74,59,44,29]}],"blockers":[64,65,8914944,81920,167772320,128,543162368,0,134352900,0,2097152,8200,71335938,0,8192,4194304,8192,16777216,67239940,536871936,546046976,268435456,0,536871936,73728,17851136,9046020,544,0,2097152],"metrics":{"count":30,"cells":169,"free":5,"depth":10,"edges":60,"turns":71}}'::jsonb),
(167,'{"arrows":[{"id":0,"cells":[138,139,124,109,94,93,78,77]},{"id":1,"cells":[26,41,42,57,58,59,44]},{"id":2,"cells":[179,178,193,208,223,222]},{"id":3,"cells":[216,217,202,203,218]},{"id":4,"cells":[69,54,39,40,55,56]},{"id":5,"cells":[113,114,129,128,143]},{"id":6,"cells":[62,61,46,31,30]},{"id":7,"cells":[49,64,65,50]},{"id":8,"cells":[38,23,8,9,24,25]},{"id":9,"cells":[70,71,72]},{"id":10,"cells":[189,204,205,206]},{"id":11,"cells":[151,152,153,154,155,156,141,140]},{"id":12,"cells":[123,108,107,122,137,136,135,150]},{"id":13,"cells":[168,169,184,185,200,201]},{"id":14,"cells":[174,159,158,173]},{"id":15,"cells":[121,120,105,106,91,92]},{"id":16,"cells":[96,81,66,67,68,53,52]},{"id":17,"cells":[163,164,149,134,133,132,117,118]},{"id":18,"cells":[86,85,84,83,98]},{"id":19,"cells":[194,209,224]},{"id":20,"cells":[162,177,176,175,160,145,130]},{"id":21,"cells":[198,213,212,211,196,181]},{"id":22,"cells":[90,75,60]},{"id":23,"cells":[87,102,101,100,115,116]},{"id":24,"cells":[14,13,12,27,28]},{"id":25,"cells":[0,1,16,17,18,33,32]},{"id":26,"cells":[82,97,112,111,110,95,80,79]},{"id":27,"cells":[5,6,21,36,37,22]},{"id":28,"cells":[103,104,89,88]},{"id":29,"cells":[167,166,165,180,195]}],"blockers":[4194304,16777216,2097160,0,2,16392,0,134217728,16777218,0,524292,4097,536870912,525324,8,344260609,192,0,16424,0,8651536,570464320,33554496,131072,0,64,4194305,0,80019457,0],"metrics":{"count":30,"cells":171,"free":8,"depth":11,"edges":54,"turns":73}}'::jsonb),
(168,'{"arrows":[{"id":0,"cells":[156,157,172,173,174]},{"id":1,"cells":[181,180,195,210]},{"id":2,"cells":[24,23,38,37,22]},{"id":3,"cells":[85,100,115,130,145,146,131]},{"id":4,"cells":[153,152,151]},{"id":5,"cells":[28,29,14,13,12,11,10]},{"id":6,"cells":[166,167,182,197,196]},{"id":7,"cells":[51,66,81,96,95,110,125,124]},{"id":8,"cells":[2,1,16,31,30,15]},{"id":9,"cells":[141,142,127,128,129,114,113]},{"id":10,"cells":[224,223,222,207,192,177,178,163]},{"id":11,"cells":[49,64,65,80]},{"id":12,"cells":[56,41,40,39,54,53,68]},{"id":13,"cells":[86,71,70,69,84,83,82]},{"id":14,"cells":[147,132,117,118]},{"id":15,"cells":[175,190,189,188,203,204]},{"id":16,"cells":[137,138,139,154]},{"id":17,"cells":[217,202,187,186,201]},{"id":18,"cells":[158,159,144,143]},{"id":19,"cells":[20,5,4,3,18,33,32,17]},{"id":20,"cells":[74,89,104,119,134,133,148,149]},{"id":21,"cells":[213,212,211]},{"id":22,"cells":[25,26,27,42,43]},{"id":23,"cells":[62,63,78,93]},{"id":24,"cells":[216,215,214]},{"id":25,"cells":[200,199,198,183,184,169,168]},{"id":26,"cells":[161,176,191,206,221,220,219,218]},{"id":27,"cells":[105,106,91,92,77,76,61,46]},{"id":28,"cells":[58,57,72,87,88]},{"id":29,"cells":[120,121,122,107]}],"blockers":[67142656,0,0,4206624,0,524544,2,536870912,0,671088768,273694752,50331776,67412481,142608512,1048576,67109888,50331648,16777216,66048,256,0,2,0,35717136,2097154,64,19005442,256,1048576,143130880],"metrics":{"count":30,"cells":169,"free":6,"depth":11,"edges":59,"turns":66}}'::jsonb),
(169,'{"arrows":[{"id":0,"cells":[132,133,148,163,178,193,194,179]},{"id":1,"cells":[128,113,114,115,116,101,102]},{"id":2,"cells":[221,222,223]},{"id":3,"cells":[54,53,52,37,22]},{"id":4,"cells":[215,214,199,198,183,184,185]},{"id":5,"cells":[188,203,218,219,220]},{"id":6,"cells":[140,139,154,153,138,137,122,123]},{"id":7,"cells":[41,56,55,40,39,38,23]},{"id":8,"cells":[91,90,105,120,135,150,165]},{"id":9,"cells":[11,12,27,42,57,58,43]},{"id":10,"cells":[33,18,3]},{"id":11,"cells":[6,5,20,35,34]},{"id":12,"cells":[100,99,98,97,112,111,126,141]},{"id":13,"cells":[76,75,60,45]},{"id":14,"cells":[207,206,191,176,161]},{"id":15,"cells":[21,36,51,66,81,82,67]},{"id":16,"cells":[71,70,85,84,69,68,83]},{"id":17,"cells":[92,77,62,47,32,31,46]},{"id":18,"cells":[44,29,28,13]},{"id":19,"cells":[204,205,190,175,174,159,158,157]},{"id":20,"cells":[186,201,216,217]},{"id":21,"cells":[195,196,211,212,197,182,181]},{"id":22,"cells":[106,121,136,151,152,167]},{"id":23,"cells":[30,15,16,17,2,1]},{"id":24,"cells":[156,155,170,171,172,187]},{"id":25,"cells":[64,79,78,63,48]},{"id":26,"cells":[59,74,73,72,87,88]},{"id":27,"cells":[208,209,224]},{"id":28,"cells":[149,134,119,104]},{"id":29,"cells":[192,177,162,147]}],"blockers":[335806464,268435456,134217728,0,555237409,134217732,268439555,0,2097152,262144,0,8520704,17825792,8388608,66178,8,528418,6299904,0,20971840,134217764,0,2097152,0,1048576,1024,0,0,67371008,67109379],"metrics":{"count":30,"cells":173,"free":8,"depth":11,"edges":55,"turns":67}}'::jsonb),
(170,'{"arrows":[{"id":0,"cells":[149,134,133,118,119]},{"id":1,"cells":[137,138,123,108,109,124,125,110]},{"id":2,"cells":[99,84,69,70]},{"id":3,"cells":[59,44,43,42,27,26,25]},{"id":4,"cells":[32,17,16,15,30]},{"id":5,"cells":[173,174,189,204,205,190]},{"id":6,"cells":[45,46,61,62,63,64]},{"id":7,"cells":[2,1,0]},{"id":8,"cells":[3,18,19,34,33,48,47]},{"id":9,"cells":[212,197,182,181,196]},{"id":10,"cells":[74,89,88,87,102,103,104]},{"id":11,"cells":[175,176,191,206]},{"id":12,"cells":[90,91,92,93,94,79,78]},{"id":13,"cells":[54,39,38,23,22,7,8,9]},{"id":14,"cells":[13,28,29,14]},{"id":15,"cells":[77,76,75]},{"id":16,"cells":[10,11,12]},{"id":17,"cells":[210,195,180,165,150,151,152,167]},{"id":18,"cells":[127,112,97,98,83,68]},{"id":19,"cells":[221,222,207,208,223]},{"id":20,"cells":[114,115,116,117,132]},{"id":21,"cells":[209,194,193,192,177,162,161]},{"id":22,"cells":[159,160,145,146]},{"id":23,"cells":[120,135,136,121,106,107,122]},{"id":24,"cells":[100,85,86,101]},{"id":25,"cells":[215,216,217,218,219,220]},{"id":26,"cells":[40,55,56,71,72]},{"id":27,"cells":[198,213,214,199,200,201]},{"id":28,"cells":[49,50,35,20,21,6,5,4]},{"id":29,"cells":[53,52,37,36,51,66,81,80]}],"blockers":[0,805306368,67109888,268443920,8556608,89196556,604242948,0,64,0,0,524288,32768,81920,0,0,16384,512,536879104,0,2621440,4325376,1,131586,7866368,524288,1024,2623520,384,36864],"metrics":{"count":30,"cells":171,"free":7,"depth":13,"edges":58,"turns":72}}'::jsonb),
(171,'{"arrows":[{"id":0,"cells":[7,8,9,10,11,12]},{"id":1,"cells":[90,105,106,121,136,135,150]},{"id":2,"cells":[87,102,103,88,73]},{"id":3,"cells":[52,37,36,51]},{"id":4,"cells":[92,93,108,109,94,79,78]},{"id":5,"cells":[25,24,39,38,53]},{"id":6,"cells":[91,76,75]},{"id":7,"cells":[206,221,220,205,190]},{"id":8,"cells":[119,134,133,148,163,162,177,178]},{"id":9,"cells":[186,187,202,203,204,219]},{"id":10,"cells":[167,168,169,154,155,170]},{"id":11,"cells":[86,85,84,69,70,55,54]},{"id":12,"cells":[0,1,16,17,18,19,34,33]},{"id":13,"cells":[171,172,173,188]},{"id":14,"cells":[50,35,20,5,6,21,22]},{"id":15,"cells":[113,114,99,100,101]},{"id":16,"cells":[201,200,185,184,199]},{"id":17,"cells":[112,127,142,141,140,139]},{"id":18,"cells":[27,28,13,14]},{"id":19,"cells":[67,68,83,82,97,98]},{"id":20,"cells":[208,209,224,223,222]},{"id":21,"cells":[161,160,175,174,159,158,157]},{"id":22,"cells":[210,195,180,165,166,181]},{"id":23,"cells":[64,65,66,81,80,95,110,125]},{"id":24,"cells":[47,62,61,60,45]},{"id":25,"cells":[176,191,192]},{"id":26,"cells":[58,57,42,41,26]},{"id":27,"cells":[128,143,144,129,130,131]},{"id":28,"cells":[217,216,215,214,213,198,197,212]},{"id":29,"cells":[104,89,74,59,44]}],"blockers":[262144,4194304,67371008,277029376,64,136880640,0,136349729,0,0,268500992,16793640,0,512,67371040,536870916,268435456,2,0,536903684,272630400,1026,0,268633088,4096,0,1,256,0,262144],"metrics":{"count":30,"cells":172,"free":8,"depth":11,"edges":54,"turns":76}}'::jsonb),
(172,'{"arrows":[{"id":0,"cells":[193,194,209,224]},{"id":1,"cells":[89,104,103,118,119]},{"id":2,"cells":[2,3,18,19,4]},{"id":3,"cells":[162,163,178,179,164,149,134]},{"id":4,"cells":[206,205,220,221,222,223]},{"id":5,"cells":[23,22,21,20,5,6]},{"id":6,"cells":[84,99,114,115]},{"id":7,"cells":[59,74,73,72,87,88]},{"id":8,"cells":[200,199,214,213,212]},{"id":9,"cells":[1,16,17,32,31,46,47]},{"id":10,"cells":[100,101,102]},{"id":11,"cells":[147,132,133,148]},{"id":12,"cells":[60,61,62,63,48,33,34]},{"id":13,"cells":[157,158,143,144,129,130]},{"id":14,"cells":[55,70,71,86,85]},{"id":15,"cells":[160,145,146,131,116,117]},{"id":16,"cells":[120,105,106,121,122,107,92,91]},{"id":17,"cells":[66,81,96,111,110]},{"id":18,"cells":[49,64,79,94,95,80]},{"id":19,"cells":[45,30,15]},{"id":20,"cells":[44,29,28,27,12,13]},{"id":21,"cells":[137,152,153,168,183,198]},{"id":22,"cells":[186,187,202,203,188,173,174,175]},{"id":23,"cells":[216,217,218,219,204,189,190]},{"id":24,"cells":[77,78,93,108,109,124,123,138]},{"id":25,"cells":[10,11,26,41,56,57,58,43]},{"id":26,"cells":[52,37,36,51]},{"id":27,"cells":[67,68,53,38,39,24,25,40]},{"id":28,"cells":[150,165,180,195,196,181,166,151]},{"id":29,"cells":[191,176,177,192,207,208]}],"blockers":[0,0,0,1048706,1,34603008,32770,2,0,235163776,2,536870937,235929600,34824,17170496,2,0,16842752,32,0,0,256,536870920,536870913,2097408,1048576,12713984,12641360,70144,1],"metrics":{"count":30,"cells":177,"free":7,"depth":9,"edges":59,"turns":78}}'::jsonb),
(173,'{"arrows":[{"id":0,"cells":[164,179,194]},{"id":1,"cells":[84,69,54,53,38,37,52]},{"id":2,"cells":[119,104,89,88,73,74,59]},{"id":3,"cells":[30,45,60,61,46]},{"id":4,"cells":[17,32,31,16]},{"id":5,"cells":[147,148,163,162,177,178]},{"id":6,"cells":[193,208,209]},{"id":7,"cells":[216,215,214,199,198,213]},{"id":8,"cells":[123,138,139,154,153,168,167]},{"id":9,"cells":[12,13,14,29,28,43,44]},{"id":10,"cells":[176,175,174,189,204,203,202,201]},{"id":11,"cells":[187,188,173,158,157,156,155]},{"id":12,"cells":[24,25,40,41,56,55]},{"id":13,"cells":[146,131,132,117,118,133,134,149]},{"id":14,"cells":[210,195,180,181,196]},{"id":15,"cells":[107,106,121,120,135,150]},{"id":16,"cells":[82,81,80,95]},{"id":17,"cells":[23,22,21,36,35]},{"id":18,"cells":[62,63,48,33,18,3,2,1]},{"id":19,"cells":[20,19,4,5,6,7,8,9]},{"id":20,"cells":[57,42,27,26]},{"id":21,"cells":[191,190,205,220]},{"id":22,"cells":[182,183,184,169,170]},{"id":23,"cells":[223,222,221,206,207,192]},{"id":24,"cells":[172,171,186,185,200]},{"id":25,"cells":[130,115,116,101,102,103]},{"id":26,"cells":[79,78,93,92]},{"id":27,"cells":[159,144,143,142,141,140,125,126]},{"id":28,"cells":[99,98,83,68,67,66,51]},{"id":29,"cells":[136,137,152,151,166,165]}],"blockers":[64,419499008,512,262160,262144,1,0,0,536870912,0,16793728,536903936,268697610,65,0,536887296,155191424,262168,0,512,921616,0,16780321,34611744,128,4,0,33562624,655360,0],"metrics":{"count":30,"cells":175,"free":8,"depth":9,"edges":57,"turns":80}}'::jsonb),
(174,'{"arrows":[{"id":0,"cells":[196,211,210]},{"id":1,"cells":[26,41,42,43]},{"id":2,"cells":[39,24,25,10,11]},{"id":3,"cells":[142,143,144,145,146,131,116]},{"id":4,"cells":[7,8,23,38,53,68,83]},{"id":5,"cells":[174,189,190,205]},{"id":6,"cells":[89,74,59]},{"id":7,"cells":[80,95,96,111,112,113]},{"id":8,"cells":[85,84,99,98,97,82,67,66]},{"id":9,"cells":[221,206,207,192,193]},{"id":10,"cells":[171,156,157,172,173,188]},{"id":11,"cells":[60,45,46,31]},{"id":12,"cells":[115,100,101,86,71]},{"id":13,"cells":[120,135,136,137,152,151,150]},{"id":14,"cells":[50,65,64,63]},{"id":15,"cells":[47,48,33,18,3,4,5]},{"id":16,"cells":[212,197,182,181,166,165,180,195]},{"id":17,"cells":[102,117,118,133,148]},{"id":18,"cells":[114,129,128,127]},{"id":19,"cells":[158,159,160,161,176,175]},{"id":20,"cells":[76,75,90,105,106]},{"id":21,"cells":[0,1,2,17,16]},{"id":22,"cells":[109,124,139,154,153,168,183]},{"id":23,"cells":[213,214,199,184,169,170,185,186]},{"id":24,"cells":[201,202,203,204,219]},{"id":25,"cells":[94,79,78,77,62,61]},{"id":26,"cells":[14,13,12,27,28,29]},{"id":27,"cells":[224,209,208,223,222]},{"id":28,"cells":[134,119,104,103,88,87,72,73]},{"id":29,"cells":[138,123,108,93,92,107,122,121]}],"blockers":[0,0,67108864,4102,17565064,0,67108864,268832776,33572864,0,16777216,2097152,6,0,33556480,67108884,1,134218240,541073408,12649504,809898120,0,8388608,1568,0,2048,0,25231873,64,8192],"metrics":{"count":30,"cells":171,"free":8,"depth":8,"edges":60,"turns":69}}'::jsonb),
(175,'{"arrows":[{"id":0,"cells":[101,86,85,70]},{"id":1,"cells":[49,50,51,66,67,52]},{"id":2,"cells":[111,110,125,126,127,142,157]},{"id":3,"cells":[179,194,209]},{"id":4,"cells":[124,109,108,93,78,63]},{"id":5,"cells":[81,80,79,94,95,96,97,112]},{"id":6,"cells":[213,198,183,184,169,168]},{"id":7,"cells":[178,193,208,207]},{"id":8,"cells":[113,128,129,144,145]},{"id":9,"cells":[6,21,36,35,20]},{"id":10,"cells":[188,189,190,205,220,221]},{"id":11,"cells":[7,22,37,38,39,24]},{"id":12,"cells":[181,166,151,150,165]},{"id":13,"cells":[182,197,212,211,196,195]},{"id":14,"cells":[121,136,137,138,139]},{"id":15,"cells":[140,155,154,153,152,167]},{"id":16,"cells":[147,146,161,160,159,174]},{"id":17,"cells":[135,120,105,106,91,76]},{"id":18,"cells":[27,12,13,14,29,28,43]},{"id":19,"cells":[201,216,217,218,203,204,219]},{"id":20,"cells":[3,18,33,34,19]},{"id":21,"cells":[186,171,170,185,200,215,214,199]},{"id":22,"cells":[56,55,40,41,42,57,58]},{"id":23,"cells":[133,148,149,164]},{"id":24,"cells":[90,75,60,45]},{"id":25,"cells":[72,87,102,103,88,89,104,119]},{"id":26,"cells":[123,122,107,92,77,62,61]},{"id":27,"cells":[143,158,173,172,187,202]},{"id":28,"cells":[222,223,224]},{"id":29,"cells":[17,16,1,2]}],"blockers":[4194304,2048,134742016,268435456,1048576,134742020,36864,136848448,8454144,0,268435456,0,8192,0,142704900,8192,525312,603979776,314572928,0,0,1097842,0,268435464,0,276824072,16777216,524288,0,1313280],"metrics":{"count":30,"cells":170,"free":8,"depth":10,"edges":55,"turns":69}}'::jsonb),
(176,'{"arrows":[{"id":0,"cells":[57,58,43,44,29]},{"id":1,"cells":[114,99,98,83,82,67,52]},{"id":2,"cells":[9,8,7,6]},{"id":3,"cells":[62,61,76,75,60,45,30]},{"id":4,"cells":[59,74,73,72]},{"id":5,"cells":[185,200,199,198]},{"id":6,"cells":[194,179,178,193]},{"id":7,"cells":[34,35,20,19,18,3,2]},{"id":8,"cells":[216,215,214,213,212,211]},{"id":9,"cells":[203,204,189,190,191]},{"id":10,"cells":[192,207,206,205,220,221]},{"id":11,"cells":[183,182,197,196,195,210]},{"id":12,"cells":[106,105,120,135,150,165,180,181]},{"id":13,"cells":[49,50,51,66,81,96,111]},{"id":14,"cells":[1,16,17,32,33,48,47,46]},{"id":15,"cells":[78,79,94,93]},{"id":16,"cells":[87,88,103,118,119]},{"id":17,"cells":[177,176,161,146,131,116,115,130]},{"id":18,"cells":[217,202,201,186,187]},{"id":19,"cells":[21,36,37,22]},{"id":20,"cells":[110,125,126,141]},{"id":21,"cells":[145,144,143,142]},{"id":22,"cells":[149,134,133,148,147,132]},{"id":23,"cells":[151,152,137,138,153,168,169,184]},{"id":24,"cells":[71,86,101,102]},{"id":25,"cells":[171,170,155,154,139,124,123]},{"id":26,"cells":[107,122,121,136]},{"id":27,"cells":[222,223,224]},{"id":28,"cells":[28,27,12,11,10,25]},{"id":29,"cells":[54,39,40,55,56,41,42]}],"blockers":[0,524292,16512,0,16785418,2048,134217728,16384,2048,1088,134217728,0,8654432,34865408,8,0,0,2098688,1600,4,33816832,110104576,822149137,288,65536,67112960,8395008,0,539100672,1],"metrics":{"count":30,"cells":167,"free":6,"depth":12,"edges":63,"turns":72}}'::jsonb),
(177,'{"arrows":[{"id":0,"cells":[168,153,152,151,136,135,150,165]},{"id":1,"cells":[75,76,77,92,91]},{"id":2,"cells":[54,53,38]},{"id":3,"cells":[163,162,161,176,175,174,189]},{"id":4,"cells":[159,160,145,130]},{"id":5,"cells":[60,61,62,47,46,31,16]},{"id":6,"cells":[199,214,213,198,197,212]},{"id":7,"cells":[13,28,29,14]},{"id":8,"cells":[57,56,55,40,39]},{"id":9,"cells":[211,210,195,180,181,166,167,182]},{"id":10,"cells":[107,108,93,78,63]},{"id":11,"cells":[115,116,131,132]},{"id":12,"cells":[114,99,84,69,68,83,98,97]},{"id":13,"cells":[146,147,148,133,118,119]},{"id":14,"cells":[117,102,103,104,89,74,73]},{"id":15,"cells":[2,1,0]},{"id":16,"cells":[72,87,86,101,100,85,70]},{"id":17,"cells":[41,26,11,12,27]},{"id":18,"cells":[42,43,58,59,44]},{"id":19,"cells":[10,9,24,23,8]},{"id":20,"cells":[111,112,113,128,129,144]},{"id":21,"cells":[51,66,67,82,81,80,79,94]},{"id":22,"cells":[127,142,143,158]},{"id":23,"cells":[96,95,110,109,124,125,126]},{"id":24,"cells":[33,32,17,18,19,4,3]},{"id":25,"cells":[201,200,185,170,169,184]},{"id":26,"cells":[209,224,223,208,207,206,191,190]},{"id":27,"cells":[193,192,177,178,179,164,149]},{"id":28,"cells":[49,50,35,36,21,20]},{"id":29,"cells":[202,187,188,203,204,219]}],"blockers":[512,0,524288,536870912,592128,32768,0,0,285212708,64,16777216,8192,10486786,0,2167840,0,524544,201681160,128,0,536870936,41943104,536870912,5253136,32768,64,570425864,286848,16777248,0],"metrics":{"count":30,"cells":177,"free":7,"depth":13,"edges":60,"turns":86}}'::jsonb),
(178,'{"arrows":[{"id":0,"cells":[179,178,163,164]},{"id":1,"cells":[204,189,174,159,158,173]},{"id":2,"cells":[58,59,44,29]},{"id":3,"cells":[63,78,79,80,65,66,51]},{"id":4,"cells":[186,185,200,199,198]},{"id":5,"cells":[152,137,138,139]},{"id":6,"cells":[27,26,25,24,9,10]},{"id":7,"cells":[104,103,102,101,116,117]},{"id":8,"cells":[210,211,196,197,212]},{"id":9,"cells":[84,99,114,115]},{"id":10,"cells":[7,8,23,22,21,6,5]},{"id":11,"cells":[134,149,148,147,146,161,162]},{"id":12,"cells":[122,121,136,151]},{"id":13,"cells":[182,181,180,195]},{"id":14,"cells":[55,40,41,42,43]},{"id":15,"cells":[127,128,143,144,129,130]},{"id":16,"cells":[11,12,13]},{"id":17,"cells":[165,150,135,120,105,90,91,106]},{"id":18,"cells":[218,219,220,205]},{"id":19,"cells":[100,85,70,71,56]},{"id":20,"cells":[75,60,45,30]},{"id":21,"cells":[1,2,3,4,19,18,17]},{"id":22,"cells":[76,61,46,47,48,33,34,49]},{"id":23,"cells":[193,208,207,222,223,224,209]},{"id":24,"cells":[126,111,96,95,94]},{"id":25,"cells":[156,171,172,187,188,203,202,201]},{"id":26,"cells":[57,72,73,74,89,88,87,86]},{"id":27,"cells":[145,160,175,190,191,176,177]},{"id":28,"cells":[166,167,168,153,154,155]},{"id":29,"cells":[31,16,15,0]}],"blockers":[0,33816576,0,1024,8448,134252544,65536,0,0,128,538968064,1,268443904,256,4,2048,0,268448000,134791744,81984,536870912,536870912,285212728,67111045,131072,8464,5767688,1,167774211,0],"metrics":{"count":30,"cells":168,"free":6,"depth":12,"edges":59,"turns":65}}'::jsonb),
(179,'{"arrows":[{"id":0,"cells":[198,197,196,195,210,211]},{"id":1,"cells":[2,1,0,15,16]},{"id":2,"cells":[163,148,147,162]},{"id":3,"cells":[178,179,164,149,134,133]},{"id":4,"cells":[138,153,154,139,124,125,110]},{"id":5,"cells":[20,35,36,21]},{"id":6,"cells":[19,34,49,64,79,94,93,78]},{"id":7,"cells":[90,105,120]},{"id":8,"cells":[104,103,88,89,74,73,58,59]},{"id":9,"cells":[145,146,131,132,117,118]},{"id":10,"cells":[192,207,222,223,224]},{"id":11,"cells":[101,86,71,72,57,42]},{"id":12,"cells":[156,171,186,185,170,169,184,183]},{"id":13,"cells":[38,23,8,9,10]},{"id":14,"cells":[3,18,33,32]},{"id":15,"cells":[109,108,123,122,121,106,107,92]},{"id":16,"cells":[189,204,219,220,221]},{"id":17,"cells":[81,96,111,112,113,128,127]},{"id":18,"cells":[6,7,22,37,52,53,54]},{"id":19,"cells":[212,213,214]},{"id":20,"cells":[114,129,130,115,116]},{"id":21,"cells":[218,217,216,201,202,203]},{"id":22,"cells":[77,62,63,48]},{"id":23,"cells":[75,60,61,76,91]},{"id":24,"cells":[27,28,43,44,29]},{"id":25,"cells":[70,55,56,41,26,11,12,13]},{"id":26,"cells":[136,151,166,165,180]},{"id":27,"cells":[95,80,65,66,51]},{"id":28,"cells":[152,167,182,181]},{"id":29,"cells":[159,174,175,160,161]}],"blockers":[2688000,50618464,1024,1213072,134217760,262144,4210688,67108865,0,0,0,50331648,335544320,33554432,0,4210690,1024,32912,33556736,2163712,512,66560,16384,335577089,0,0,1,262176,67108864,12],"metrics":{"count":30,"cells":167,"free":6,"depth":10,"edges":57,"turns":70}}'::jsonb),
(180,'{"arrows":[{"id":0,"cells":[66,81,82,67,52]},{"id":1,"cells":[6,7,22,23,8]},{"id":2,"cells":[64,49,34,19,4,3]},{"id":3,"cells":[1,16,17,18,33,48,47,62]},{"id":4,"cells":[68,83,84,99,98,97,112,111]},{"id":5,"cells":[61,76,75,60,45]},{"id":6,"cells":[170,171,172,157,158,159]},{"id":7,"cells":[9,10,25,24,39,40]},{"id":8,"cells":[92,107,122,121]},{"id":9,"cells":[139,140,155,154,169]},{"id":10,"cells":[43,58,73,74,59,44,29]},{"id":11,"cells":[27,28,13,14]},{"id":12,"cells":[136,137,138,123,124,125]},{"id":13,"cells":[144,143,142,141,126,127]},{"id":14,"cells":[193,178,163,148,147,146,161]},{"id":15,"cells":[102,87,86,85,70,69]},{"id":16,"cells":[165,166,181,180]},{"id":17,"cells":[151,150,135,120,105,106,91,90]},{"id":18,"cells":[152,167,182,197,212,211,210,195]},{"id":19,"cells":[199,184,183,198]},{"id":20,"cells":[35,20,5]},{"id":21,"cells":[116,117,132,133,118,103,88,89]},{"id":22,"cells":[185,200,201,202,187,188,189,174]},{"id":23,"cells":[179,194,209,224,223,222,221,220]},{"id":24,"cells":[149,134,119,104]},{"id":25,"cells":[176,175,160,145,130,131]},{"id":26,"cells":[46,31,30,15]},{"id":27,"cells":[51,50,65,80,95,94]},{"id":28,"cells":[56,41,26,11,12]},{"id":29,"cells":[55,54,53,38,37,36,21]}],"blockers":[536870914,0,8,266496,131328,67108864,33570816,268436480,131072,524288,2048,0,52436992,52428800,41943040,134217789,0,0,67305504,0,0,0,536912080,262144,2100224,18874368,0,131328,2048,2],"metrics":{"count":30,"cells":177,"free":8,"depth":10,"edges":51,"turns":69}}'::jsonb),
(181,'{"arrows":[{"id":0,"cells":[74,59,44,43,28]},{"id":1,"cells":[192,191,206,221]},{"id":2,"cells":[100,101,102,117,116,115,114,113]},{"id":3,"cells":[179,178,193,208,207]},{"id":4,"cells":[104,89,88,73,58]},{"id":5,"cells":[130,145,144,159,158,157,172]},{"id":6,"cells":[183,184,185,186,187,202]},{"id":7,"cells":[205,190,189,174,173]},{"id":8,"cells":[171,156,155,154,153,138,137]},{"id":9,"cells":[31,16,17,32,33,48,47]},{"id":10,"cells":[6,7,8,9,24,25,26]},{"id":11,"cells":[129,128,143,142,127,126]},{"id":12,"cells":[133,148,147,146,131]},{"id":13,"cells":[0,1,2,3,4,19,18]},{"id":14,"cells":[120,121,136,135]},{"id":15,"cells":[223,224,209,194]},{"id":16,"cells":[27,42,57,72,71]},{"id":17,"cells":[141,140,139,124,123,122]},{"id":18,"cells":[162,163,164,149,134,119,118,103]},{"id":19,"cells":[80,95,110,109,108]},{"id":20,"cells":[200,199,198,197]},{"id":21,"cells":[34,35,20,5]},{"id":22,"cells":[107,106,91,76,61,46,45]},{"id":23,"cells":[50,65,64,79,78,77,92,93]},{"id":24,"cells":[151,166,181,182,167]},{"id":25,"cells":[150,165,180,195,210,211,196]},{"id":26,"cells":[37,52,67,82,83,98,97,112]},{"id":27,"cells":[10,11,12,13]},{"id":28,"cells":[175,160,161,176]},{"id":29,"cells":[21,36,51,66,81,96,111]}],"blockers":[134217728,0,608698368,34603202,134217729,64,0,50331936,16384,4194304,65537,147456,134284292,512,0,262169,616562688,16384,134217745,4194304,33554432,0,0,604766228,12722944,20996608,2144,0,2,133440],"metrics":{"count":30,"cells":174,"free":6,"depth":11,"edges":67,"turns":63}}'::jsonb),
(182,'{"arrows":[{"id":0,"cells":[31,32,33,18,17]},{"id":1,"cells":[154,169,168,183,198,199,200]},{"id":2,"cells":[122,107,108,109,124,123,138]},{"id":3,"cells":[2,3,4,5,6,7,22,21]},{"id":4,"cells":[74,59,44,29]},{"id":5,"cells":[37,52,53,38,23]},{"id":6,"cells":[137,136,151,150]},{"id":7,"cells":[127,112,111,96,81,82,67]},{"id":8,"cells":[15,16,1,0]},{"id":9,"cells":[85,84,83,68]},{"id":10,"cells":[156,155,170,185,184]},{"id":11,"cells":[132,147,146,131,116]},{"id":12,"cells":[194,209,224]},{"id":13,"cells":[51,50,49,34,35,20,19]},{"id":14,"cells":[217,218,203,204,219,220,221,222]},{"id":15,"cells":[106,91,90,75]},{"id":16,"cells":[57,42,41,56,55,70]},{"id":17,"cells":[43,58,73,88,87,72]},{"id":18,"cells":[157,158,143,128,113]},{"id":19,"cells":[48,47,46,61,60,45,30]},{"id":20,"cells":[27,28,13,14]},{"id":21,"cells":[86,101,102,117,118,103,104,89]},{"id":22,"cells":[159,160,161,162,163,164,149,134]},{"id":23,"cells":[100,99,114,115,130,145]},{"id":24,"cells":[197,196,195,180,181,182,167,152]},{"id":25,"cells":[142,141,140,125,126]},{"id":26,"cells":[171,172,173,174,189,190]},{"id":27,"cells":[69,54,39,24,25,26,11,12]},{"id":28,"cells":[179,178,193,192,207,208]},{"id":29,"cells":[95,94,93,92,77,76]}],"blockers":[256,268455936,2,8449,1048576,0,0,40,0,32,16777218,136380416,0,257,4096,524544,79708672,135331840,544,256,0,1048592,3145744,71319552,537395277,12847232,268439552,1048576,4096,32768],"metrics":{"count":30,"cells":176,"free":5,"depth":8,"edges":57,"turns":74}}'::jsonb),
(183,'{"arrows":[{"id":0,"cells":[203,202,217,216]},{"id":1,"cells":[147,146,145,160,175,176]},{"id":2,"cells":[212,211,196,195]},{"id":3,"cells":[165,150,135,136,151,166,181]},{"id":4,"cells":[22,7,8,9,10]},{"id":5,"cells":[79,78,93,108,123,138,137,122]},{"id":6,"cells":[25,26,41,42,43,58,59]},{"id":7,"cells":[153,168,183,198,197,182]},{"id":8,"cells":[121,106,107,92]},{"id":9,"cells":[88,103,102,117,118]},{"id":10,"cells":[27,28,29,14]},{"id":11,"cells":[222,223,224,209,208,193,178]},{"id":12,"cells":[63,48,33,18,19,20,21,6]},{"id":13,"cells":[56,71,70,55,54,53,38,39]},{"id":14,"cells":[220,205,190,191,206]},{"id":15,"cells":[30,31,32]},{"id":16,"cells":[74,89,104,119,134,133,148,149]},{"id":17,"cells":[65,80,81,82,83,98,113]},{"id":18,"cells":[4,3,2,1,0,15,16]},{"id":19,"cells":[94,109,124,125,126,111,96,97]},{"id":20,"cells":[161,162,163]},{"id":21,"cells":[140,141,142,157,156]},{"id":22,"cells":[194,179,164]},{"id":23,"cells":[184,169,154,155,170]},{"id":24,"cells":[100,115,114,129,144,143,158]},{"id":25,"cells":[159,174,173,188,189,204,219,218]},{"id":26,"cells":[91,76,77,62,47,46,45,60]},{"id":27,"cells":[69,84,85,86,101,116]},{"id":28,"cells":[130,131,132]},{"id":29,"cells":[49,34,35,36]}],"blockers":[4,4196352,0,4,1024,67404032,0,67404064,67403776,65536,0,1115712,0,64,0,536883264,0,50331649,5200,151192064,4194304,8388744,66624,0,33554433,5,12,269500418,65536,8256],"metrics":{"count":30,"cells":173,"free":7,"depth":8,"edges":60,"turns":66}}'::jsonb),
(184,'{"arrows":[{"id":0,"cells":[103,102,101,100,85]},{"id":1,"cells":[133,148,149,164]},{"id":2,"cells":[72,73,58,43]},{"id":3,"cells":[116,131,130,129,128,113,112,111]},{"id":4,"cells":[214,213,198,197,212]},{"id":5,"cells":[75,60,45,30,31]},{"id":6,"cells":[32,47,48,49,34]},{"id":7,"cells":[96,81,80,95,110,125,126,141]},{"id":8,"cells":[195,210,211,196,181,180,165]},{"id":9,"cells":[107,106,105,120,121,122,137,152]},{"id":10,"cells":[221,222,207,206,205,220,219]},{"id":11,"cells":[87,88,89,74,59]},{"id":12,"cells":[63,64,65,50,51]},{"id":13,"cells":[193,208,223,224,209,194,179,178]},{"id":14,"cells":[18,17,16,15,0,1]},{"id":15,"cells":[24,39,40,25]},{"id":16,"cells":[41,42,57,56,71,70,55]},{"id":17,"cells":[26,11,12,13]},{"id":18,"cells":[66,67,52,37,36,35,20]},{"id":19,"cells":[184,185,170,171,186]},{"id":20,"cells":[160,161,146,147,132,117,118]},{"id":21,"cells":[139,138,123,108]},{"id":22,"cells":[172,173,174,189,204]},{"id":23,"cells":[54,53,68,83,98,99]},{"id":24,"cells":[27,28,29,14]},{"id":25,"cells":[79,94,93,78]},{"id":26,"cells":[201,216,217,202,187,188,203]},{"id":27,"cells":[90,91,76,61,46]},{"id":28,"cells":[38,23,22,21,6,7,8,9]},{"id":29,"cells":[182,167,168,183]}],"blockers":[98304,8192,16908288,2097792,0,268795972,0,67633152,134234656,536870928,67109136,16777216,8718340,541589760,285343744,0,32768,16777216,0,67108864,0,33574976,1024,1,0,20544,0,16416,16908288,16],"metrics":{"count":30,"cells":171,"free":7,"depth":10,"edges":55,"turns":71}}'::jsonb),
(185,'{"arrows":[{"id":0,"cells":[60,75,90,105,120,121]},{"id":1,"cells":[158,173,174,189,204,205,190,175]},{"id":2,"cells":[133,148,149,164,179]},{"id":3,"cells":[176,161,162,177,192,193]},{"id":4,"cells":[113,114,115,130,131,132,147,146]},{"id":5,"cells":[152,153,138,123]},{"id":6,"cells":[128,129,144,159,160]},{"id":7,"cells":[23,38,53,54,55,56]},{"id":8,"cells":[20,35,50,49,34]},{"id":9,"cells":[66,65,80,81,96,97,82,67]},{"id":10,"cells":[150,151,166,167,168,183,182]},{"id":11,"cells":[39,24,25,40,41,42,57]},{"id":12,"cells":[199,214,215,216,217]},{"id":13,"cells":[197,212,211,210,195]},{"id":14,"cells":[112,127,142,157,172]},{"id":15,"cells":[122,137,136]},{"id":16,"cells":[95,110,111,126,141,156,171,170]},{"id":17,"cells":[155,154,169]},{"id":18,"cells":[69,84,85,100,99]},{"id":19,"cells":[37,52,51,36]},{"id":20,"cells":[186,201,202,203,218,219,220,221]},{"id":21,"cells":[4,5,6,21,22,7]},{"id":22,"cells":[71,72,73,88,89,74,59]},{"id":23,"cells":[140,125,124,109,108,93]},{"id":24,"cells":[3,2,1,16,31,30,15]},{"id":25,"cells":[63,62,61,46,47,48,33,32]},{"id":26,"cells":[76,91,92,107]},{"id":27,"cells":[207,222,223,208]},{"id":28,"cells":[77,78,79,64]},{"id":29,"cells":[14,29,44,43,28]}],"blockers":[8503412,264400,0,0,8503392,327155712,12,4196352,2097152,2621440,0,138412056,135266304,16778241,1052672,0,132096,4096,75563521,2097152,134217728,0,536870912,318767104,0,16777216,42016,541065228,2097408,0],"metrics":{"count":30,"cells":172,"free":7,"depth":13,"edges":66,"turns":73}}'::jsonb),
(186,'{"arrows":[{"id":0,"cells":[194,193,192,191,206,207,222,223]},{"id":1,"cells":[77,78,79,80]},{"id":2,"cells":[12,11,26,27,28,29,44]},{"id":3,"cells":[158,173,188,203,218,217,202]},{"id":4,"cells":[195,210,211,212,213,214]},{"id":5,"cells":[54,39,24,25,40,55,56]},{"id":6,"cells":[121,120,105,90,91,76,75]},{"id":7,"cells":[142,127,112,97,82,67]},{"id":8,"cells":[71,70,85,86]},{"id":9,"cells":[41,42,57,58]},{"id":10,"cells":[119,104,89,88,87,72,73]},{"id":11,"cells":[47,46,61,60]},{"id":12,"cells":[122,137,138,153,152]},{"id":13,"cells":[1,0,15,16,17,32]},{"id":14,"cells":[116,101,100,99]},{"id":15,"cells":[176,177,162,147,146,131,132]},{"id":16,"cells":[103,102,117,118,133,134]},{"id":17,"cells":[170,185,186,201,200,215,216]},{"id":18,"cells":[81,96,95,110,111,126,125]},{"id":19,"cells":[10,9,8,23,38,53,52,51]},{"id":20,"cells":[37,36,35,50,65,64,63,62]},{"id":21,"cells":[221,220,219,204]},{"id":22,"cells":[21,20,19,4,5,6]},{"id":23,"cells":[93,92,107,108,109,94]},{"id":24,"cells":[165,180,181,166,151,150]},{"id":25,"cells":[198,199,184,169,168,183,182,197]},{"id":26,"cells":[190,189,174,159,160,145,130]},{"id":27,"cells":[69,84,83,98,113]},{"id":28,"cells":[148,149,164,179]},{"id":29,"cells":[2,3,18,33,34,49,48]}],"blockers":[0,134481280,268502017,1572992,2228233,512,0,1572864,1024,0,0,0,16777216,42997778,142868672,65536,0,2097161,4160,537921536,2048,201867296,524292,542113794,0,16,540960,8,1,2048],"metrics":{"count":30,"cells":182,"free":7,"depth":15,"edges":62,"turns":79}}'::jsonb),
(187,'{"arrows":[{"id":0,"cells":[94,93,92,107,108,123,122]},{"id":1,"cells":[56,71,72,87,86,101,100]},{"id":2,"cells":[167,166,181,180,195,210]},{"id":3,"cells":[30,45,46,31]},{"id":4,"cells":[110,111,96,81,80,79,78]},{"id":5,"cells":[9,10,25,26,41,42,27]},{"id":6,"cells":[20,35,50,51,66,65,64,49]},{"id":7,"cells":[201,186,185,184]},{"id":8,"cells":[152,153,138,139,140]},{"id":9,"cells":[115,116,117]},{"id":10,"cells":[32,17,16,15,0]},{"id":11,"cells":[6,5,4,3,2,1]},{"id":12,"cells":[222,223,208,209,224]},{"id":13,"cells":[53,68,83,84,69,70]},{"id":14,"cells":[155,156,157,172]},{"id":15,"cells":[143,144,159,158,173,174,175,176]},{"id":16,"cells":[7,22,21,36,37]},{"id":17,"cells":[44,59,58,57]},{"id":18,"cells":[207,206,221,220]},{"id":19,"cells":[11,12,13]},{"id":20,"cells":[147,162,177,192,193,178,179,194]},{"id":21,"cells":[218,219,204,203]},{"id":22,"cells":[99,114,129,130,145]},{"id":23,"cells":[8,23,38,39,54,55,40]},{"id":24,"cells":[160,161,146,131,132,133,148]},{"id":25,"cells":[105,90,91,76,75,60]},{"id":26,"cells":[183,198,197,196]},{"id":27,"cells":[187,188,189,190,205]},{"id":28,"cells":[212,213,214,215,200,199]},{"id":29,"cells":[52,67,82,97,112,113,128,127]}],"blockers":[0,574619665,0,3072,33554432,524288,2048,67108868,22052864,0,0,1024,0,2,134217728,1048576,8519712,545267786,270532612,0,4096,335544452,151289856,32,1052672,1032,4,262144,67108868,1],"metrics":{"count":30,"cells":168,"free":6,"depth":11,"edges":51,"turns":73}}'::jsonb),
(188,'{"arrows":[{"id":0,"cells":[219,218,203,188,187,202]},{"id":1,"cells":[88,103,104]},{"id":2,"cells":[86,87,102,117,118,119,134]},{"id":3,"cells":[51,36,35,34,33,18,19,20]},{"id":4,"cells":[224,209,194,179,164,163,178]},{"id":5,"cells":[210,211,212,213,214,215,200,199]},{"id":6,"cells":[58,59,44,29]},{"id":7,"cells":[133,132,147,148]},{"id":8,"cells":[195,180,165,166,151,136,121,120]},{"id":9,"cells":[62,47,32,17,16,1]},{"id":10,"cells":[141,126,127,142]},{"id":11,"cells":[52,53,38,37,22,21,6,5]},{"id":12,"cells":[128,129,114,113,98,97,112,111]},{"id":13,"cells":[13,12,27,28]},{"id":14,"cells":[90,91,92,107,108,93]},{"id":15,"cells":[0,15,30,45,60,61,46]},{"id":16,"cells":[4,3,2]},{"id":17,"cells":[140,139,138,153,152,137,122,123]},{"id":18,"cells":[172,157,158,173]},{"id":19,"cells":[71,72,73,74,89]},{"id":20,"cells":[184,185,170,155,156]},{"id":21,"cells":[160,159,144,145]},{"id":22,"cells":[171,186,201,216]},{"id":23,"cells":[77,76,75]},{"id":24,"cells":[63,78,79,94,95,96,81]},{"id":25,"cells":[55,54,39,24,23,8,7]},{"id":26,"cells":[198,197,182,181]},{"id":27,"cells":[220,221,222,223,208,207,206,205]},{"id":28,"cells":[64,65,50,49,48]},{"id":29,"cells":[57,56,41,40,25,26]}],"blockers":[0,0,16,570435648,134217728,67109120,0,0,0,0,262145,98816,16384,64,285278216,512,33280,5252,1,22,2359312,128,0,0,2056,100864,256,71303457,33280,8256],"metrics":{"count":30,"cells":171,"free":8,"depth":10,"edges":51,"turns":72}}'::jsonb),
(189,'{"arrows":[{"id":0,"cells":[194,193,192,207,208]},{"id":1,"cells":[60,45,30,15]},{"id":2,"cells":[211,210,195,196,197,182]},{"id":3,"cells":[63,78,77,62,61,46,47]},{"id":4,"cells":[14,13,28,29]},{"id":5,"cells":[176,175,190,191]},{"id":6,"cells":[51,50,35,20]},{"id":7,"cells":[222,221,220,205,204,203,188,189]},{"id":8,"cells":[24,39,40,41]},{"id":9,"cells":[116,101,102,87,72]},{"id":10,"cells":[181,166,167]},{"id":11,"cells":[1,2,3,18,33,48,49,34]},{"id":12,"cells":[17,32,31,16]},{"id":13,"cells":[174,173,172,157,158]},{"id":14,"cells":[69,54,53,38,23,22]},{"id":15,"cells":[180,165,150,151,136,135,120,105]},{"id":16,"cells":[126,141,140,155,156,171]},{"id":17,"cells":[159,144,129,130,145,146]},{"id":18,"cells":[132,133,134,119,118]},{"id":19,"cells":[56,57,42,43]},{"id":20,"cells":[148,147,162,177,178]},{"id":21,"cells":[200,199,184,183]},{"id":22,"cells":[122,123,108,109,94,95,80,65]},{"id":23,"cells":[97,96,111,112,127,128,143,142]},{"id":24,"cells":[9,10,11,12,27,26,25]},{"id":25,"cells":[89,74,73,58,59,44]},{"id":26,"cells":[55,70,71,86,85,100,99,84]},{"id":27,"cells":[93,92,91,90,75]},{"id":28,"cells":[187,186,201,216,217,218,219]},{"id":29,"cells":[125,124,139,138]}],"blockers":[0,0,138419208,101206080,0,1,0,33,34078720,17301504,1122336,0,2048,1179648,6210,134217730,268435456,1048576,12616192,33554432,0,33796,64,536969216,22850,16,16793856,2,128,32768],"metrics":{"count":30,"cells":168,"free":6,"depth":9,"edges":59,"turns":80}}'::jsonb),
(190,'{"arrows":[{"id":0,"cells":[185,200,199,198,183,168]},{"id":1,"cells":[95,96,81,66]},{"id":2,"cells":[3,18,33,34,35,36,21]},{"id":3,"cells":[141,140,139,154,153,138]},{"id":4,"cells":[137,152,167,166,151]},{"id":5,"cells":[46,45,30,15]},{"id":6,"cells":[165,180,195]},{"id":7,"cells":[117,116,131,130,115,100,85]},{"id":8,"cells":[214,213,212]},{"id":9,"cells":[101,102,87,88,73,58]},{"id":10,"cells":[23,38,53,54,39]},{"id":11,"cells":[191,190,189,204,203,218]},{"id":12,"cells":[12,13,28,29,44,59,74]},{"id":13,"cells":[150,135,136,121]},{"id":14,"cells":[89,104,103,118]},{"id":15,"cells":[105,90,91,76,61,62,47]},{"id":16,"cells":[142,127,126,111,110,109,108,93]},{"id":17,"cells":[207,208,193,178,179,194]},{"id":18,"cells":[7,8,9,24,25,10]},{"id":19,"cells":[132,133,148,149,164,163,162,177]},{"id":20,"cells":[57,72,71,70,55]},{"id":21,"cells":[211,196,197,182,181]},{"id":22,"cells":[123,122,107,92,77,78]},{"id":23,"cells":[202,217,216,215]},{"id":24,"cells":[143,158,173,174,175,160,161,176]},{"id":25,"cells":[184,169,170,171,172,157,156]},{"id":26,"cells":[51,52,67,68,69,84,99,114]},{"id":27,"cells":[2,17,32,31]},{"id":28,"cells":[219,220,205,206,221,222,223]},{"id":29,"cells":[82,97,112,113,98,83]}],"blockers":[4259852,67108868,0,4259844,134258720,0,0,1310720,2097152,4096,262144,0,671744,134250528,269090816,134217728,4194308,0,0,268566528,262144,64,603996802,2097408,268437504,8216,285214720,32,0,67372032],"metrics":{"count":30,"cells":172,"free":7,"depth":9,"edges":54,"turns":73}}'::jsonb),
(191,'{"arrows":[{"id":0,"cells":[50,65,66,67,68,83,98,99]},{"id":1,"cells":[174,173,172,157,158,143,142,127]},{"id":2,"cells":[96,97,82,81,80]},{"id":3,"cells":[39,24,9,10,11,12]},{"id":4,"cells":[42,57,58,73,74,89,104,119]},{"id":5,"cells":[90,75,76,91,92,107]},{"id":6,"cells":[79,64,49,34,33]},{"id":7,"cells":[165,180,195]},{"id":8,"cells":[53,38,23]},{"id":9,"cells":[134,149,164,179,194]},{"id":10,"cells":[77,62,47,46]},{"id":11,"cells":[35,36,51,52,37,22,7,6]},{"id":12,"cells":[95,94,93,78,63]},{"id":13,"cells":[223,208,209,224]},{"id":14,"cells":[203,218,219,220]},{"id":15,"cells":[19,18,3,2]},{"id":16,"cells":[109,110,111,126,125,124,123,122]},{"id":17,"cells":[176,175,160,145,130,129,128,113]},{"id":18,"cells":[140,141,156,171,170,155,154,139]},{"id":19,"cells":[0,1,16,17,32,31]},{"id":20,"cells":[182,167,152,151]},{"id":21,"cells":[207,206,221,222]},{"id":22,"cells":[121,106,105,120]},{"id":23,"cells":[166,181,196,197,212,213]},{"id":24,"cells":[29,28,27,26]},{"id":25,"cells":[189,188,187,202]},{"id":26,"cells":[71,56,55,54,69,84]},{"id":27,"cells":[153,138,137,136,135,150]},{"id":28,"cells":[185,184,199,198,183,168,169]},{"id":29,"cells":[177,178,163,148,147,132]}],"blockers":[16,2053,5216,0,8704,143720448,524288,0,0,8192,0,557056,32832,0,2105344,524288,4194304,257,102464,0,134217728,8192,134217856,2121728,559368,0,33701891,128,537264642,16777240],"metrics":{"count":30,"cells":167,"free":7,"depth":8,"edges":56,"turns":65}}'::jsonb),
(192,'{"arrows":[{"id":0,"cells":[177,176,175,190,191]},{"id":1,"cells":[83,82,97,112,127,142]},{"id":2,"cells":[58,73,88,103,104,89]},{"id":3,"cells":[42,41,26,11,10]},{"id":4,"cells":[220,219,218,217,216,201,202,203]},{"id":5,"cells":[151,166,165,180,181,196]},{"id":6,"cells":[119,118,117,102]},{"id":7,"cells":[4,5,6,21,36,51,52,37]},{"id":8,"cells":[138,123,124,139,154,169]},{"id":9,"cells":[186,171,170,185]},{"id":10,"cells":[182,197,212,211,210]},{"id":11,"cells":[106,107,108,93,78,79,64,49]},{"id":12,"cells":[115,116,131,130,129,128,143,144]},{"id":13,"cells":[188,187,172,173,174,159,160,161]},{"id":14,"cells":[208,207,222,223]},{"id":15,"cells":[74,59,44,29]},{"id":16,"cells":[2,17,32,31]},{"id":17,"cells":[24,25,40,55,56,57]},{"id":18,"cells":[85,86,87,72]},{"id":19,"cells":[184,183,168,167,152]},{"id":20,"cells":[33,18,19,34,35,20]},{"id":21,"cells":[158,157,156,141,140,155]},{"id":22,"cells":[200,215,214,199,198]},{"id":23,"cells":[47,62,63,48]},{"id":24,"cells":[54,39,38,23,8]},{"id":25,"cells":[179,164,149,148,147,132,133]},{"id":26,"cells":[109,94,95,110,111]},{"id":27,"cells":[0,1,16,15,30,45,46]},{"id":28,"cells":[71,70,69,68,53]},{"id":29,"cells":[221,206,205,204,189]}],"blockers":[0,2105360,32768,151060608,536887296,1024,393224,0,4718592,4194304,0,1048704,33554432,33554432,0,0,134217728,32772,131080,8456192,128,4194816,1056,1048576,0,0,4162,293767300,16777216,285356032],"metrics":{"count":30,"cells":169,"free":7,"depth":9,"edges":52,"turns":69}}'::jsonb),
(193,'{"arrows":[{"id":0,"cells":[137,122,107]},{"id":1,"cells":[4,19,20,35,34,33,32,31]},{"id":2,"cells":[128,129,114,115]},{"id":3,"cells":[131,116,101,86,87]},{"id":4,"cells":[143,142,141,156,155,140,125,110]},{"id":5,"cells":[203,202,217]},{"id":6,"cells":[71,70,55,40,39,38,23,24]},{"id":7,"cells":[132,133,118,117,102,103]},{"id":8,"cells":[213,212,211]},{"id":9,"cells":[120,105,90,75]},{"id":10,"cells":[76,91,106,121,136,135,150,151]},{"id":11,"cells":[16,15,0]},{"id":12,"cells":[201,186,187,188,189,174,175]},{"id":13,"cells":[59,58,57,72]},{"id":14,"cells":[185,200,215,214]},{"id":15,"cells":[209,224,223,208,193,178,177,192]},{"id":16,"cells":[62,47,46,61,60,45,30]},{"id":17,"cells":[138,139,154,153,152,167,182]},{"id":18,"cells":[161,176,191,206,205,204,219,218]},{"id":19,"cells":[100,85,84,69,54]},{"id":20,"cells":[25,10,11]},{"id":21,"cells":[29,44,43,42,41,26]},{"id":22,"cells":[7,8,9]},{"id":23,"cells":[80,95,96,111,126,127,112,113]},{"id":24,"cells":[195,196,197,198,183,184]},{"id":25,"cells":[94,93,108,109,124,123]},{"id":26,"cells":[164,163,148,149,134]},{"id":27,"cells":[5,6,21,22,37,52,53]},{"id":28,"cells":[1,2,3,18,17]},{"id":29,"cells":[119,104,89,88,73,74]}],"blockers":[268500994,65536,536871048,536870912,142606338,0,3145728,536870912,0,67584,67502096,0,294912,32904,256,0,2048,16777472,16672,4194368,0,1048576,1048576,536871052,315392,1537,538976256,532544,2048,0],"metrics":{"count":30,"cells":168,"free":6,"depth":8,"edges":54,"turns":69}}'::jsonb),
(194,'{"arrows":[{"id":0,"cells":[25,26,27,12,11,10]},{"id":1,"cells":[49,48,33,32,47,46]},{"id":2,"cells":[175,190,191,206,207]},{"id":3,"cells":[105,106,107,92,93,78,77]},{"id":4,"cells":[39,54,69,70,85,100,101]},{"id":5,"cells":[151,152,167,168]},{"id":6,"cells":[8,7,6,5]},{"id":7,"cells":[218,217,216,215,214,199,198]},{"id":8,"cells":[132,117,102,103,104,89]},{"id":9,"cells":[169,154,139,124,123]},{"id":10,"cells":[53,68,83,82,67,52,37,36]},{"id":11,"cells":[119,134,149,148,133,118]},{"id":12,"cells":[120,135,150,165,180]},{"id":13,"cells":[17,18,3,2]},{"id":14,"cells":[188,203,202]},{"id":15,"cells":[205,220,221]},{"id":16,"cells":[147,162,163,178,193,208]},{"id":17,"cells":[219,204,189,174,173,158,159]},{"id":18,"cells":[43,44,29,14,13]},{"id":19,"cells":[60,45,30,15]},{"id":20,"cells":[144,145,146,161,176]},{"id":21,"cells":[34,35,20,19,4]},{"id":22,"cells":[21,22,23,24,9]},{"id":23,"cells":[31,16,1,0]},{"id":24,"cells":[140,155,170,185,186,171,172,187]},{"id":25,"cells":[96,81,66,51,50,65,80,79]},{"id":26,"cells":[56,41,42,57,58,73,72]},{"id":27,"cells":[164,179,194,209]},{"id":28,"cells":[183,182,197,212,211,196,195,210]},{"id":29,"cells":[222,223,224]}],"blockers":[14688320,524288,134283264,0,256,152240644,10493952,268435456,262144,4096,11010050,67371264,268435456,8388608,268435584,536870912,536870912,135331840,14688321,8388608,32772,0,0,0,16512,8,34079760,536870912,0,0],"metrics":{"count":30,"cells":165,"free":6,"depth":9,"edges":55,"turns":62}}'::jsonb),
(195,'{"arrows":[{"id":0,"cells":[151,152,153,154,155,170,171]},{"id":1,"cells":[218,219,204,205,220,221]},{"id":2,"cells":[94,95,80,79,64,49,48]},{"id":3,"cells":[135,150,165,180,181,166]},{"id":4,"cells":[16,1,2,17,18]},{"id":5,"cells":[55,54,69,68,67,52,51]},{"id":6,"cells":[175,190,191,176,177]},{"id":7,"cells":[200,185,184,199,198,213,212]},{"id":8,"cells":[123,122,121,106,107]},{"id":9,"cells":[59,44,43,42,27]},{"id":10,"cells":[82,81,66,65,50,35,34,19]},{"id":11,"cells":[31,46,61,60,45]},{"id":12,"cells":[210,195,196,197,182,167,168,169]},{"id":13,"cells":[7,22,37,36,21]},{"id":14,"cells":[92,91,90]},{"id":15,"cells":[87,102,101,100,85,86,71,70]},{"id":16,"cells":[113,128,127,142]},{"id":17,"cells":[13,28,29,14]},{"id":18,"cells":[53,38,23,8,9,10,11,12]},{"id":19,"cells":[224,209,208,223]},{"id":20,"cells":[78,93,108,109,124]},{"id":21,"cells":[32,47,62,77,76]},{"id":22,"cells":[161,162,147,148,149,134,119]},{"id":23,"cells":[130,145,146,131,116,117]},{"id":24,"cells":[112,111,110,125]},{"id":25,"cells":[24,39,40,41,56]},{"id":26,"cells":[160,159,174]},{"id":27,"cells":[58,73,88,103,104,89,74]},{"id":28,"cells":[173,188,187,186,201]},{"id":29,"cells":[194,179,164,163,178]}],"blockers":[872415296,524288,2099200,2115857,33957376,2100228,536870912,4096,30474240,262144,0,0,872415297,0,0,2100260,268435456,0,131072,0,4225,0,134349312,4194304,129,12615746,2,131584,0,524288],"metrics":{"count":30,"cells":169,"free":8,"depth":9,"edges":61,"turns":74}}'::jsonb),
(196,'{"arrows":[{"id":0,"cells":[132,131,130,129,144,145,146]},{"id":1,"cells":[108,109,94,95]},{"id":2,"cells":[93,92,107,122,123,124,139,154]},{"id":3,"cells":[177,178,163,162,147,148]},{"id":4,"cells":[20,35,36,21,6,7,22,23]},{"id":5,"cells":[85,86,87]},{"id":6,"cells":[61,62,77,78,79,80,81,66]},{"id":7,"cells":[150,135,136,121,120]},{"id":8,"cells":[30,45,60,75]},{"id":9,"cells":[203,218,217,202,201,216]},{"id":10,"cells":[212,211,196,197,182,183,184]},{"id":11,"cells":[72,73,58,59,44]},{"id":12,"cells":[174,159,160,161]},{"id":13,"cells":[116,101,100,99,84]},{"id":14,"cells":[151,166,165,180]},{"id":15,"cells":[199,214,215,200,185,170,171,186]},{"id":16,"cells":[10,25,24,9]},{"id":17,"cells":[175,190,205,204,219,220,221]},{"id":18,"cells":[168,167,152,153,138]},{"id":19,"cells":[48,47,46,31,16,1,0,15]},{"id":20,"cells":[110,125,126,111,112,127]},{"id":21,"cells":[33,34,19,18,17,2,3]},{"id":22,"cells":[128,113,98,83,82,97]},{"id":23,"cells":[43,28,27,26,11,12]},{"id":24,"cells":[194,179,164]},{"id":25,"cells":[40,39,54,69,70]},{"id":26,"cells":[89,104,103,102,117,118]},{"id":27,"cells":[189,188,173,158,143,142,157,172]},{"id":28,"cells":[224,209,208,193,192,191,176]},{"id":29,"cells":[53,52,51,50,49]}],"blockers":[8,71311360,33792,0,8454144,67108864,536870928,0,16512,0,419594240,0,16777224,33619968,0,512,0,268435456,2621510,16768,134218240,8454160,135266816,0,67110912,2048,0,512,8400929,524544],"metrics":{"count":30,"cells":175,"free":8,"depth":8,"edges":51,"turns":78}}'::jsonb),
(197,'{"arrows":[{"id":0,"cells":[66,51,36,21]},{"id":1,"cells":[159,144,129,128,127,142,141]},{"id":2,"cells":[87,88,103,104,89,74]},{"id":3,"cells":[64,49,50,65,80,81,96]},{"id":4,"cells":[34,35,20]},{"id":5,"cells":[118,117,116,115,114,113,98,97]},{"id":6,"cells":[19,4,3,18,33,32,17]},{"id":7,"cells":[169,154,139,138]},{"id":8,"cells":[165,166,181,182,183,198,197]},{"id":9,"cells":[208,223,224,209]},{"id":10,"cells":[90,75,60,61,62,63,48,47]},{"id":11,"cells":[190,191,206,207,222,221]},{"id":12,"cells":[184,199,214,213]},{"id":13,"cells":[212,211,196,195,210]},{"id":14,"cells":[28,29,14,13]},{"id":15,"cells":[150,151,152,167]},{"id":16,"cells":[149,164,179,194,193,192]},{"id":17,"cells":[31,46,45,30,15]},{"id":18,"cells":[186,171,156,157,172,187]},{"id":19,"cells":[41,42,43,44,59,58,73,72]},{"id":20,"cells":[120,121,122,137,136]},{"id":21,"cells":[215,200,201,216]},{"id":22,"cells":[134,133,132,131,130,145,146,161]},{"id":23,"cells":[76,91,92,107,108,123,124,109]},{"id":24,"cells":[112,111,110,125,140,155,170,185]},{"id":25,"cells":[205,220,219,218]},{"id":26,"cells":[2,1,0]},{"id":27,"cells":[10,25,40,39,38,53,54]},{"id":28,"cells":[68,69,84,83,82,67,52,37]},{"id":29,"cells":[99,100,85,70,55,56,71]}],"blockers":[0,17825920,540672,19136514,0,8389640,67108864,1048576,8192,4800516,131072,35663872,8192,0,201326656,8448,17045760,67108864,0,805307401,0,0,2048,88,2097152,2109440,0,537395200,0,4196384],"metrics":{"count":30,"cells":175,"free":8,"depth":12,"edges":55,"turns":71}}'::jsonb),
(198,'{"arrows":[{"id":0,"cells":[32,33,48,47]},{"id":1,"cells":[0,15,30,31]},{"id":2,"cells":[179,164,163,148,149]},{"id":3,"cells":[78,77,76,75,90]},{"id":4,"cells":[26,25,24,23,38,39,40,41]},{"id":5,"cells":[134,119,104,89,88,73,74]},{"id":6,"cells":[45,46,61,60]},{"id":7,"cells":[126,125,124,139,154,153,168,183]},{"id":8,"cells":[96,95,94,93,108,123,138]},{"id":9,"cells":[223,222,221,206,207,208]},{"id":10,"cells":[37,52,53,54,69,68,83]},{"id":11,"cells":[50,65,64,63]},{"id":12,"cells":[181,180,195,210,211]},{"id":13,"cells":[105,106,91,92]},{"id":14,"cells":[143,142,157,156,171]},{"id":15,"cells":[43,58,59,44,29]},{"id":16,"cells":[147,162,161,160,175,176,191]},{"id":17,"cells":[200,215,214,213,198,197,212]},{"id":18,"cells":[49,34,35,36,51,66,67]},{"id":19,"cells":[6,5,4,3,2,17,18,19]},{"id":20,"cells":[151,152,137,122,107]},{"id":21,"cells":[136,121,120,135,150]},{"id":22,"cells":[97,112,113,114]},{"id":23,"cells":[98,99,84,85,70,71,72]},{"id":24,"cells":[209,194,193,192,177,178]},{"id":25,"cells":[201,186,185,184,199]},{"id":26,"cells":[174,159,144,145,130,129,128]},{"id":27,"cells":[158,173,188,203,204,189,190]},{"id":28,"cells":[57,42,27,12,13]},{"id":29,"cells":[182,167,166]}],"blockers":[64,268731409,0,2109440,268468224,0,0,131072,131200,16777216,213925888,64,131584,12583200,33554432,0,512,0,8389664,268468240,532489,4096,32,32,4,131072,3146112,16842752,0,0],"metrics":{"count":30,"cells":171,"free":7,"depth":11,"edges":51,"turns":68}}'::jsonb),
(199,'{"arrows":[{"id":0,"cells":[170,171,186,187,172,157,156]},{"id":1,"cells":[190,205,204,189,188,203,218,219]},{"id":2,"cells":[208,207,192,191,206,221,222]},{"id":3,"cells":[45,60,61,46,31]},{"id":4,"cells":[108,109,94,95,80,81,82,83]},{"id":5,"cells":[140,125,124,139,154,153]},{"id":6,"cells":[7,6,21,36,35,50,65]},{"id":7,"cells":[97,98,99,84]},{"id":8,"cells":[55,54,39]},{"id":9,"cells":[52,37,38,23]},{"id":10,"cells":[89,104,119,134,149,164,179]},{"id":11,"cells":[2,1,16,15]},{"id":12,"cells":[34,33,32,17,18,19,4,3]},{"id":13,"cells":[148,163,178,193,194]},{"id":14,"cells":[122,137,152,151]},{"id":15,"cells":[114,113,112,127,142,143,158,173]},{"id":16,"cells":[43,58,57,72,73]},{"id":17,"cells":[105,90,75,76,91,106,121]},{"id":18,"cells":[69,68,53]},{"id":19,"cells":[93,78,77,62,63]},{"id":20,"cells":[160,175,174,159]},{"id":21,"cells":[197,212,211,196,195,180,165,166]},{"id":22,"cells":[79,64,49,48]},{"id":23,"cells":[181,182,167,168,183,198]},{"id":24,"cells":[217,202,201,200,185,184,169]},{"id":25,"cells":[70,71,56,41,40]},{"id":26,"cells":[85,86,87]},{"id":27,"cells":[13,14,29,28,27,26,11,10]},{"id":28,"cells":[103,118,133,132,117,116,101,100]},{"id":29,"cells":[162,147,146,131]}],"blockers":[16416,4,0,2048,67110016,16384,16777265,262400,0,0,8192,0,2048,0,0,2,0,10502144,512,38076480,295296,26256385,8,0,4198448,4936,1024,6208,655504,503316480],"metrics":{"count":30,"cells":172,"free":8,"depth":10,"edges":59,"turns":77}}'::jsonb),
(200,'{"arrows":[{"id":0,"cells":[44,43,42,41,26,27]},{"id":1,"cells":[50,35,20,21,22,7,6,5]},{"id":2,"cells":[162,147,148,149]},{"id":3,"cells":[126,111,96,81,82,67,66]},{"id":4,"cells":[25,40,55,70,69,68,53]},{"id":5,"cells":[77,78,63,62]},{"id":6,"cells":[75,76,61,60]},{"id":7,"cells":[189,204,219,218,217,216,215]},{"id":8,"cells":[12,13,28,29,14]},{"id":9,"cells":[98,83,84,85,100,101,116,115]},{"id":10,"cells":[130,145,146,161,160,159,144]},{"id":11,"cells":[80,95,110,109,108]},{"id":12,"cells":[198,197,196,211]},{"id":13,"cells":[210,195,180,165,166,181]},{"id":14,"cells":[34,19,4,3,2]},{"id":15,"cells":[8,9,10,11]},{"id":16,"cells":[47,46,45]},{"id":17,"cells":[169,170,185,200,201]},{"id":18,"cells":[120,135,136,151,152,153]},{"id":19,"cells":[93,94,79,64,49,48]},{"id":20,"cells":[222,223,224,209,208,193]},{"id":21,"cells":[92,107,106,105,90]},{"id":22,"cells":[0,15,16,17,18,33,32]},{"id":23,"cells":[168,183,184,199,214,213,212]},{"id":24,"cells":[143,158,157,172,173,174,175,190]},{"id":25,"cells":[39,24,23,38,37,52,51,36]},{"id":26,"cells":[117,118,103,102]},{"id":27,"cells":[131,132,133]},{"id":28,"cells":[176,177,178,163]},{"id":29,"cells":[59,74,73,88,87,72,57]}],"blockers":[256,4210688,0,524384,33587200,64,0,8400896,0,2099208,33587728,2097152,0,4096,4194304,256,0,1048704,285213700,65536,1006633221,4259904,0,12288,0,2,2624008,0,738197765,257],"metrics":{"count":30,"cells":170,"free":8,"depth":8,"edges":56,"turns":68}}'::jsonb),
(201,'{"arrows":[{"id":0,"cells":[26,11,12,13]},{"id":1,"cells":[106,105,90,75]},{"id":2,"cells":[22,7,8,9,10,25]},{"id":3,"cells":[178,177,176,175,190,191]},{"id":4,"cells":[173,174,159,158,157,156]},{"id":5,"cells":[202,201,216]},{"id":6,"cells":[205,220,219,218,217]},{"id":7,"cells":[44,29,14]},{"id":8,"cells":[31,46,47,48,49,64,63]},{"id":9,"cells":[30,15,0]},{"id":10,"cells":[167,152,151,136,135]},{"id":11,"cells":[180,195,210]},{"id":12,"cells":[85,100,99,98,113,128,129]},{"id":13,"cells":[109,108,123,122]},{"id":14,"cells":[212,211,196,181,166,165,150]},{"id":15,"cells":[97,96,81,80,65,50,35,34]},{"id":16,"cells":[213,198,197,182,183]},{"id":17,"cells":[206,221,222,207,192,193]},{"id":18,"cells":[73,58,43,28,27,42,41]},{"id":19,"cells":[21,36,37,52,51,66,67,82]},{"id":20,"cells":[148,149,134,133,118,119,104]},{"id":21,"cells":[16,1,2,3,4,5]},{"id":22,"cells":[130,145,146,161]},{"id":23,"cells":[77,62,61,60,45]},{"id":24,"cells":[179,194,209,224]},{"id":25,"cells":[117,102,103,88,89,74,59]},{"id":26,"cells":[214,199,184,169,168,153,138,137]},{"id":27,"cells":[203,188,187,186,185,200]},{"id":28,"cells":[164,163,162,147,132,131,116]},{"id":29,"cells":[94,95,110,111,112,127,126]}],"blockers":[128,8389120,4198472,16908288,67126272,0,67192864,0,8388608,0,0,0,273678336,0,8390146,768,218234888,16777216,557824,671121520,33554560,133,131080,512,0,128,1024,0,262145,8192],"metrics":{"count":30,"cells":168,"free":8,"depth":11,"edges":56,"turns":69}}'::jsonb),
(202,'{"arrows":[{"id":0,"cells":[9,10,11,26,27]},{"id":1,"cells":[79,78,77,76,61,46,31]},{"id":2,"cells":[5,4,3]},{"id":3,"cells":[125,124,123,108]},{"id":4,"cells":[197,198,199,184,183,168,169]},{"id":5,"cells":[56,71,72]},{"id":6,"cells":[201,200,215,216,217,218,219]},{"id":7,"cells":[126,127,128,129,130,145,146]},{"id":8,"cells":[116,115,100,85,86]},{"id":9,"cells":[41,40,25,24,39,54,53]},{"id":10,"cells":[203,188,187,172,171,186]},{"id":11,"cells":[20,21,6,7,8]},{"id":12,"cells":[105,106,91,92,107,122,137,152]},{"id":13,"cells":[214,213,212]},{"id":14,"cells":[13,14,29,44,43,42,57,58]},{"id":15,"cells":[157,142,143,158,173]},{"id":16,"cells":[140,139,154,153]},{"id":17,"cells":[149,164,179,194,209,224]},{"id":18,"cells":[52,67,82,97,96,95,80]},{"id":19,"cells":[120,135,136,151,150,165,166,167]},{"id":20,"cells":[90,75,60,45,30]},{"id":21,"cells":[83,98,113,112]},{"id":22,"cells":[16,15,0]},{"id":23,"cells":[18,33,32,17,2,1]},{"id":24,"cells":[118,119,134,133,148,163,178]},{"id":25,"cells":[37,36,51,66,81]},{"id":26,"cells":[208,207,206,205,190,191,192,193]},{"id":27,"cells":[62,63,64,65,50,49,48]},{"id":28,"cells":[89,88,87,102,103]},{"id":29,"cells":[99,84,69,70,55]}],"blockers":[16384,12582912,12582912,142606342,16942080,0,131072,16908288,268435456,169082882,64,16385,532496,0,0,1088,528384,0,134219780,16942096,4194304,4104,0,4194304,67108864,263360,131072,1048578,0,513],"metrics":{"count":30,"cells":170,"free":6,"depth":8,"edges":54,"turns":60}}'::jsonb),
(203,'{"arrows":[{"id":0,"cells":[208,207,192,177,176,175,190]},{"id":1,"cells":[199,184,183,168,167,166]},{"id":2,"cells":[151,150,165]},{"id":3,"cells":[6,7,8,23,24,9]},{"id":4,"cells":[31,32,17,18,19,4,3]},{"id":5,"cells":[39,38,53,68,67]},{"id":6,"cells":[89,88,73,74]},{"id":7,"cells":[149,148,147,146,131,130]},{"id":8,"cells":[160,161,162,163,178]},{"id":9,"cells":[33,34,35,50,65,66,51]},{"id":10,"cells":[187,172,173,188]},{"id":11,"cells":[121,120,105,106,107,108,109]},{"id":12,"cells":[213,198,197,212,211,196]},{"id":13,"cells":[41,40,55,56,71,86,87,72]},{"id":14,"cells":[22,37,36,21]},{"id":15,"cells":[126,111,110,125,140,139]},{"id":16,"cells":[119,104,103,118,133,132,117]},{"id":17,"cells":[129,144,143,142,141,156,171,170]},{"id":18,"cells":[95,80,81,82,83,84,69,54]},{"id":19,"cells":[61,62,63,64,49,48]},{"id":20,"cells":[214,215,200,185,186,201,216]},{"id":21,"cells":[91,90,75,60,45]},{"id":22,"cells":[127,112,113,114,99,98,97,96]},{"id":23,"cells":[27,12,11,26,25]},{"id":24,"cells":[30,15,0]},{"id":25,"cells":[182,181,180,195,210]},{"id":26,"cells":[222,223,224]},{"id":27,"cells":[13,14,29,44,59,58,57,42]},{"id":28,"cells":[136,137,152,153,154,169]},{"id":29,"cells":[204,219,220,221]}],"blockers":[536870912,4,33554432,0,16777216,2621952,0,4360192,67108865,16392,0,4292608,304613398,142606336,8,268435456,142614528,268435462,40,2097152,0,16777216,2359296,16793624,0,0,0,8388608,1048578,67108864],"metrics":{"count":30,"cells":174,"free":7,"depth":8,"edges":50,"turns":71}}'::jsonb),
(204,'{"arrows":[{"id":0,"cells":[183,184,199]},{"id":1,"cells":[5,4,3,2,17,18]},{"id":2,"cells":[81,80,65,50,51,52,37,22]},{"id":3,"cells":[8,23,24,25,10]},{"id":4,"cells":[61,60,75]},{"id":5,"cells":[71,56,57,72,73,74,59]},{"id":6,"cells":[35,36,21,6,7]},{"id":7,"cells":[41,42,27,12,13]},{"id":8,"cells":[102,101,86,87]},{"id":9,"cells":[152,151,136,135,150,165,180,195]},{"id":10,"cells":[141,126,125,110]},{"id":11,"cells":[107,92,93,108,109,124,139]},{"id":12,"cells":[20,19,34,33,32,31,16]},{"id":13,"cells":[173,172,171,170,155,140]},{"id":14,"cells":[192,191,206,207,208]},{"id":15,"cells":[84,69,54,55,40,39,38,53]},{"id":16,"cells":[147,132,133,134,119,104]},{"id":17,"cells":[190,205,220,221]},{"id":18,"cells":[213,214,215,200,185,186,201]},{"id":19,"cells":[30,45,46,47]},{"id":20,"cells":[77,76,91,106,121]},{"id":21,"cells":[182,167,168,153,154,169]},{"id":22,"cells":[131,146,161,176,177]},{"id":23,"cells":[29,44,43,28]},{"id":24,"cells":[181,196,211,212,197,198]},{"id":25,"cells":[123,138,137,122]},{"id":26,"cells":[164,149,148,163,178,193,194,209]},{"id":27,"cells":[219,204,203,188,189,174,175]},{"id":28,"cells":[49,48,63,62]},{"id":29,"cells":[129,128,113,98,99]}],"blockers":[262144,8392908,64,0,512,8388608,136,0,0,0,4166,2359297,0,5190,67108864,671096832,8388640,0,0,268468260,16777728,262145,67108864,128,201736193,270014466,0,71303168,16,65792],"metrics":{"count":30,"cells":166,"free":8,"depth":9,"edges":57,"turns":71}}'::jsonb),
(205,'{"arrows":[{"id":0,"cells":[57,72,73,74,89,88]},{"id":1,"cells":[42,43,44]},{"id":2,"cells":[141,140,125,110,109,108]},{"id":3,"cells":[6,21,36,37,22]},{"id":4,"cells":[184,183,198,197,196,195,180]},{"id":5,"cells":[181,182,167,166,165]},{"id":6,"cells":[80,79,94,93,78,63,62]},{"id":7,"cells":[51,52,53,68,69,70]},{"id":8,"cells":[162,147,132,131,116,117,102]},{"id":9,"cells":[95,96,97,112,111]},{"id":10,"cells":[148,133,134,149,164]},{"id":11,"cells":[14,13,28,27]},{"id":12,"cells":[121,120,135,150,151,136,137]},{"id":13,"cells":[186,185,200,201,202,217,216,215]},{"id":14,"cells":[84,85,86,71,56,41]},{"id":15,"cells":[47,46,31,32,17,16]},{"id":16,"cells":[113,128,129,144,143,158]},{"id":17,"cells":[7,8,23,24,9]},{"id":18,"cells":[0,1,2,3,4,5,20]},{"id":19,"cells":[11,26,25,40,55,54,39]},{"id":20,"cells":[35,34,19,18,33,48,49]},{"id":21,"cells":[209,224,223,222,221]},{"id":22,"cells":[199,214,213,212,211]},{"id":23,"cells":[205,220,219,204,189,188,203]},{"id":24,"cells":[159,174,175,190]},{"id":25,"cells":[179,178,193,192,191,206,207]},{"id":26,"cells":[152,153,138,123,122,107,106]},{"id":27,"cells":[168,169,170,171,172,157,142,127]},{"id":28,"cells":[45,60,61,76,77,92,91]},{"id":29,"cells":[98,99,114,115,130,145,160,161]}],"blockers":[268451904,0,67108864,131072,268701728,0,268435456,16385,2051,67108868,35651584,1998856,738264324,4194304,524288,0,8388608,0,135275076,131072,540801,12591104,0,0,8388608,2097152,0,131720,0,1280],"metrics":{"count":30,"cells":183,"free":8,"depth":12,"edges":57,"turns":83}}'::jsonb),
(206,'{"arrows":[{"id":0,"cells":[89,74,73,72,57,58]},{"id":1,"cells":[185,200,215]},{"id":2,"cells":[188,189,174,173]},{"id":3,"cells":[56,55,40,39,38,23]},{"id":4,"cells":[59,44,29]},{"id":5,"cells":[213,198,199,184,183,182,167,152]},{"id":6,"cells":[8,7,22,37,36,21]},{"id":7,"cells":[219,218,217,202,187,186,201]},{"id":8,"cells":[33,34,35,20,19,4,3,2]},{"id":9,"cells":[224,209,194,179,178,163]},{"id":10,"cells":[62,63,64,65,66,81]},{"id":11,"cells":[0,15,30,45,46,31]},{"id":12,"cells":[121,106,107,92]},{"id":13,"cells":[47,48,49,50,51,52,53,54]},{"id":14,"cells":[223,222,207,206,205,220]},{"id":15,"cells":[108,123,122,137,136,135]},{"id":16,"cells":[196,197,212,211]},{"id":17,"cells":[168,169,154,155,170]},{"id":18,"cells":[171,172,157,158,143,128]},{"id":19,"cells":[77,76,61,60,75,90,105]},{"id":20,"cells":[130,145,144,159,160,161,162,177]},{"id":21,"cells":[117,102,87,86,71,70,85]},{"id":22,"cells":[109,110,125,124,139,138]},{"id":23,"cells":[69,68,83,82,67]},{"id":24,"cells":[28,27,42,41,26,11,10,25]},{"id":25,"cells":[127,112,111,126,141,156]},{"id":26,"cells":[176,175,190,191,192,193,208]},{"id":27,"cells":[18,17,16,1]},{"id":28,"cells":[100,115,116,131]},{"id":29,"cells":[180,165,150,151,166]}],"blockers":[16,0,537264160,64,0,134788352,0,0,134219776,16777217,33816704,134217728,134751488,25,0,0,0,2,8396872,536903680,67125248,336609280,32768,8256,338706440,262272,16384,0,68173824,65536],"metrics":{"count":30,"cells":175,"free":8,"depth":10,"edges":58,"turns":76}}'::jsonb),
(207,'{"arrows":[{"id":0,"cells":[173,174,175,190,189,188]},{"id":1,"cells":[221,222,223]},{"id":2,"cells":[10,9,24,25,26,27,28]},{"id":3,"cells":[171,186,201,202,217,216]},{"id":4,"cells":[203,218,219,220]},{"id":5,"cells":[121,136,151,152,137]},{"id":6,"cells":[131,146,145,144,159,160,161,176]},{"id":7,"cells":[199,200,215,214,213]},{"id":8,"cells":[60,45,46,47,32]},{"id":9,"cells":[156,141,142,157,158,143,128,127]},{"id":10,"cells":[16,1,2,3]},{"id":11,"cells":[77,76,75,90,105,120,135]},{"id":12,"cells":[183,182,181,196]},{"id":13,"cells":[193,208,209,224]},{"id":14,"cells":[48,49,64,65,50]},{"id":15,"cells":[155,154,153,138,139,124,109,110]},{"id":16,"cells":[197,212,211,210]},{"id":17,"cells":[123,108,107,92,93,94,79,78]},{"id":18,"cells":[98,99,84,69,70,71]},{"id":19,"cells":[40,55,56,57,42,43,44,29]},{"id":20,"cells":[165,166,167,168,169,170,185,184]},{"id":21,"cells":[113,112,97,96,81]},{"id":22,"cells":[132,147,162,177,192,191,206,205]},{"id":23,"cells":[116,101,86,85,100]},{"id":24,"cells":[87,88,89,104,119]},{"id":25,"cells":[66,51,52,53,68,67,82,83]},{"id":26,"cells":[148,163,178,179,194]},{"id":27,"cells":[23,8,7,22,37,36,21]},{"id":28,"cells":[17,18,19,4]},{"id":29,"cells":[31,30,15]}],"blockers":[1052680,8192,524288,65664,8194,268569856,4194306,65536,268436480,165920,402653188,1114112,65536,0,0,27262976,0,2048,0,0,4096,167772160,69784,4194385,67117056,25427968,8192,0,0,0],"metrics":{"count":30,"cells":173,"free":8,"depth":10,"edges":51,"turns":71}}'::jsonb),
(208,'{"arrows":[{"id":0,"cells":[58,43,42,57,56,71,72,73]},{"id":1,"cells":[191,176,175,174,159,158,173]},{"id":2,"cells":[69,68,83,98,113,112,127]},{"id":3,"cells":[11,12,13,28,29,44]},{"id":4,"cells":[153,154,155,140,125,124]},{"id":5,"cells":[23,24,25,10,9]},{"id":6,"cells":[108,109,110,111,96]},{"id":7,"cells":[201,200,185,170,169]},{"id":8,"cells":[21,36,51,50,35]},{"id":9,"cells":[101,100,115,114,99]},{"id":10,"cells":[194,179,164,149,148,163]},{"id":11,"cells":[63,62,77,92,91]},{"id":12,"cells":[192,193,208,209,224,223]},{"id":13,"cells":[60,45,30,15]},{"id":14,"cells":[182,183,184,199,198]},{"id":15,"cells":[188,189,190,205]},{"id":16,"cells":[215,214,213,212,197,196]},{"id":17,"cells":[144,129,128,143]},{"id":18,"cells":[221,220,219,204,203,202,217]},{"id":19,"cells":[17,18,3,4,19,34,49,64]},{"id":20,"cells":[67,66,65,80,95,94,93]},{"id":21,"cells":[75,76,61,46,31,32,47]},{"id":22,"cells":[107,122,123,138,137,136]},{"id":23,"cells":[54,53,52,37,38,39]},{"id":24,"cells":[186,171,172,187]},{"id":25,"cells":[166,181,180,165]},{"id":26,"cells":[84,85,70,55,40,41]},{"id":27,"cells":[90,105,106,121,120]},{"id":28,"cells":[87,102,117,118,119,134,133,132]},{"id":29,"cells":[168,167,152,151]}],"blockers":[0,294912,17039360,268440576,138412032,524288,1048832,570425344,0,75497508,4096,134217728,327680,0,65536,262144,0,294914,0,1130704,134219776,541149184,0,67108873,262144,136323072,9,0,138543124,0],"metrics":{"count":30,"cells":171,"free":8,"depth":9,"edges":54,"turns":72}}'::jsonb),
(209,'{"arrows":[{"id":0,"cells":[14,13,12,11,10,25,26]},{"id":1,"cells":[69,68,53,38,37,36,35]},{"id":2,"cells":[184,199,214,213]},{"id":3,"cells":[172,187,202,203,204]},{"id":4,"cells":[41,42,43,58,59,44]},{"id":5,"cells":[174,173,188,189,190,205,220,221]},{"id":6,"cells":[175,176,191,206,207]},{"id":7,"cells":[56,57,72,73]},{"id":8,"cells":[108,93,92,107,106,91]},{"id":9,"cells":[94,79,64,65,66,67,52,51]},{"id":10,"cells":[222,223,224,209,194]},{"id":11,"cells":[195,196,181,182,197,212,211]},{"id":12,"cells":[27,28,29]},{"id":13,"cells":[157,156,155,170]},{"id":14,"cells":[100,85,84,83,82,81,80]},{"id":15,"cells":[76,77,62,47,32]},{"id":16,"cells":[8,7,6,21,20,5,4]},{"id":17,"cells":[135,120,121,122,137,152]},{"id":18,"cells":[167,168,153,138,139,154,169]},{"id":19,"cells":[46,45,60,75,90,105]},{"id":20,"cells":[141,126,125,110]},{"id":21,"cells":[17,18,3,2]},{"id":22,"cells":[0,15,30,31,16]},{"id":23,"cells":[50,49,34,33,48,63]},{"id":24,"cells":[54,55,70,71]},{"id":25,"cells":[171,186,185,200]},{"id":26,"cells":[208,193,192,177,178]},{"id":27,"cells":[145,130,129,128,143,158]},{"id":28,"cells":[96,97,112,113,114,99]},{"id":29,"cells":[149,134,119,104]}],"blockers":[4096,12615680,2048,67109984,4097,1024,67109888,0,4751360,8945664,536875025,0,0,33554432,557568,2097152,6291456,264192,4,133120,8471042,4194304,0,262404,128,0,0,40,16793602,4113],"metrics":{"count":30,"cells":165,"free":6,"depth":10,"edges":54,"turns":63}}'::jsonb),
(210,'{"arrows":[{"id":0,"cells":[168,183,184,169,170,171,156,157]},{"id":1,"cells":[224,223,222,221,220,205,206]},{"id":2,"cells":[84,69,70,55,56,57]},{"id":3,"cells":[111,96,95,80,65,64,49]},{"id":4,"cells":[60,45,30,15]},{"id":5,"cells":[100,85,86,87,72,71]},{"id":6,"cells":[162,163,164,179]},{"id":7,"cells":[154,139,124,109,94]},{"id":8,"cells":[213,214,215]},{"id":9,"cells":[197,196,211,212]},{"id":10,"cells":[219,204,189,190,175,174,173,188]},{"id":11,"cells":[88,103,102,101]},{"id":12,"cells":[129,128,143,158,159,160,161]},{"id":13,"cells":[149,134,133,148,147,132]},{"id":14,"cells":[144,145,130,131,116,117]},{"id":15,"cells":[33,48,63,78,93,108,123]},{"id":16,"cells":[39,40,25,26,11,12]},{"id":17,"cells":[61,76,77,92,91,90,105,120]},{"id":18,"cells":[37,36,21,22,7,8,9,10]},{"id":19,"cells":[216,201,202,203,218]},{"id":20,"cells":[51,50,35,34,19,18]},{"id":21,"cells":[67,82,97,112,113]},{"id":22,"cells":[152,151,166,167,182,181,180,195]},{"id":23,"cells":[38,53,68,83,98,99,114,115]},{"id":24,"cells":[176,191,192,177]},{"id":25,"cells":[3,2,17,32,47,46,31]},{"id":26,"cells":[186,185,200,199,198]},{"id":27,"cells":[136,137,138,153]},{"id":28,"cells":[14,29,44,43,28]},{"id":29,"cells":[135,150,165]}],"blockers":[4160,0,0,1048576,0,10649628,2,1048584,525314,525570,524288,10649768,64,84004,0,201326849,268435456,541065216,268500992,0,33554448,8404992,0,16384,92260,0,4194816,67109121,0,4194304],"metrics":{"count":30,"cells":174,"free":8,"depth":11,"edges":61,"turns":72}}'::jsonb),
(211,'{"arrows":[{"id":0,"cells":[164,179,194,209,224]},{"id":1,"cells":[127,126,111,96,97,98,99,100]},{"id":2,"cells":[122,123,138,137,152,151,166]},{"id":3,"cells":[208,207,206,191,190,175,174]},{"id":4,"cells":[10,25,24,9]},{"id":5,"cells":[62,63,64,49,48,33,18]},{"id":6,"cells":[185,200,215,216]},{"id":7,"cells":[29,28,27,26,11,12,13]},{"id":8,"cells":[75,90,91,92,107,106,105,120]},{"id":9,"cells":[201,202,203,218,219]},{"id":10,"cells":[95,110,109,94,93,108]},{"id":11,"cells":[124,139,154,153,168,167,182]},{"id":12,"cells":[89,104,119,118,103,88,73]},{"id":13,"cells":[149,134,133,148,147,162,163]},{"id":14,"cells":[85,84,83,68,53]},{"id":15,"cells":[16,15,0,1,2,17,32,47]},{"id":16,"cells":[77,76,61,46,45,60]},{"id":17,"cells":[121,136,135,150,165,180]},{"id":18,"cells":[8,23,22,21,20]},{"id":19,"cells":[102,87,72,71,56,41,42,43]},{"id":20,"cells":[214,199,184,169,170,155,140,125]},{"id":21,"cells":[181,196,195]},{"id":22,"cells":[172,187,186,171,156,141,142,143]},{"id":23,"cells":[189,204,205,220,221,222]},{"id":24,"cells":[57,58,59,44]},{"id":25,"cells":[211,212,197,198,213]},{"id":26,"cells":[39,54,69,70,55]},{"id":27,"cells":[50,65,80,81,82]},{"id":28,"cells":[131,146,145,160,159,158,173,188]},{"id":29,"cells":[51,36,35,34,19]}],"blockers":[0,528384,35651584,273811460,0,0,8389121,0,2228224,8388609,33556484,33554432,17301632,1,262144,33622308,2228480,2097152,536903712,16777216,671351808,0,268443648,1,128,0,16,544768,512,0],"metrics":{"count":30,"cells":184,"free":7,"depth":10,"edges":53,"turns":75}}'::jsonb),
(212,'{"arrows":[{"id":0,"cells":[42,43,58,59]},{"id":1,"cells":[30,15,0,1]},{"id":2,"cells":[175,176,177,192,191,206]},{"id":3,"cells":[74,73,72,87]},{"id":4,"cells":[51,66,65,64,49,48]},{"id":5,"cells":[9,8,23,24,39,40,41]},{"id":6,"cells":[96,97,112,127,128,113,98,99]},{"id":7,"cells":[12,13,14]},{"id":8,"cells":[80,95,110,111,126,125,140,155]},{"id":9,"cells":[200,215,214]},{"id":10,"cells":[201,186,171,170,185,184,199,198]},{"id":11,"cells":[5,20,21,6,7]},{"id":12,"cells":[121,106,107,108,93,78]},{"id":13,"cells":[114,115,116,101,102,103]},{"id":14,"cells":[210,211,196,197,212]},{"id":15,"cells":[61,62,77,76,91,90,75]},{"id":16,"cells":[135,150,165,180,195]},{"id":17,"cells":[94,109,124,139,138,123,122,137]},{"id":18,"cells":[204,189,190,205]},{"id":19,"cells":[224,209,208,193,178,163]},{"id":20,"cells":[86,71,70,55,56,57]},{"id":21,"cells":[16,31,46,47,32]},{"id":22,"cells":[129,130,145,146,147]},{"id":23,"cells":[118,117,132,131]},{"id":24,"cells":[29,28,27,26,25,10,11]},{"id":25,"cells":[174,173,172,187,202,203,218,219]},{"id":26,"cells":[36,37,38,53,52,67,68]},{"id":27,"cells":[153,168,167,182,181,166]},{"id":28,"cells":[81,82,83,84,69]},{"id":29,"cells":[4,3,18,33,34,35,50]}],"blockers":[0,553650336,0,12591108,2097152,1,8192,0,1536,16384,81920,16777376,536870928,0,0,2,16384,134234112,0,25174153,1,0,0,4329792,128,524288,269484040,2134018,32,1808],"metrics":{"count":30,"cells":173,"free":8,"depth":13,"edges":52,"turns":78}}'::jsonb),
(213,'{"arrows":[{"id":0,"cells":[141,126,127,142,157]},{"id":1,"cells":[217,216,215,214,213,212]},{"id":2,"cells":[78,77,76]},{"id":3,"cells":[223,222,207,192,177,162]},{"id":4,"cells":[62,47,32,33,48,63,64,49]},{"id":5,"cells":[15,0,1,16,17,2,3,18]},{"id":6,"cells":[203,188,173,158,159,144,143]},{"id":7,"cells":[25,26,11,12]},{"id":8,"cells":[65,80,79,94,93,92]},{"id":9,"cells":[108,107,122,137,136]},{"id":10,"cells":[44,29,28,13,14]},{"id":11,"cells":[40,41,42,27]},{"id":12,"cells":[197,182,167,166,151,150,165]},{"id":13,"cells":[10,9,24,23,8,7]},{"id":14,"cells":[176,175,190,205,220,219,204]},{"id":15,"cells":[202,187,172,171,170,185,200]},{"id":16,"cells":[51,36,21,6,5]},{"id":17,"cells":[98,99,100,101,102,103,88,87]},{"id":18,"cells":[109,110,111,112,113,114,129,128]},{"id":19,"cells":[138,139,154,169]},{"id":20,"cells":[81,66,67,52,53,38,39]},{"id":21,"cells":[120,105,106,91,90]},{"id":22,"cells":[194,179,164,163,178,193]},{"id":23,"cells":[85,84,83,82,97,96]},{"id":24,"cells":[156,155,140,125,124,123]},{"id":25,"cells":[71,72,57,58,43]},{"id":26,"cells":[59,74,89,104,119,134]},{"id":27,"cells":[50,35,34,19]},{"id":28,"cells":[210,195,180,181,196]},{"id":29,"cells":[191,206,221]}],"blockers":[32770,268435456,0,33687680,134217728,17302294,17302017,1024,2097152,0,0,128,268435456,65568,9838656,2,32,9437444,18874881,2,33557504,0,8,2097408,2097664,1024,4194304,0,0,0],"metrics":{"count":30,"cells":172,"free":7,"depth":8,"edges":52,"turns":67}}'::jsonb),
(214,'{"arrows":[{"id":0,"cells":[36,51,66,67,82]},{"id":1,"cells":[217,216,215,200,201,202]},{"id":2,"cells":[42,57,56,55,70,69,68,53]},{"id":3,"cells":[138,137,136,151,152,153]},{"id":4,"cells":[160,145,146,131,130]},{"id":5,"cells":[60,75,90,91,76,61,62,63]},{"id":6,"cells":[172,187,186,185,170,155,154,169]},{"id":7,"cells":[111,110,125,124,139,140,141,156]},{"id":8,"cells":[126,127,112,97,98,99,100]},{"id":9,"cells":[95,80,65,64,49,34,19]},{"id":10,"cells":[10,9,8,7,6,21,22]},{"id":11,"cells":[12,11,26,27]},{"id":12,"cells":[45,30,15,0]},{"id":13,"cells":[163,164,179,194]},{"id":14,"cells":[13,28,43,44,29]},{"id":15,"cells":[46,47,48,33,18,17]},{"id":16,"cells":[184,199,214]},{"id":17,"cells":[218,203,188,189,204]},{"id":18,"cells":[50,35,20,5,4,3,2,1]},{"id":19,"cells":[178,193,192,207]},{"id":20,"cells":[210,211,196,195]},{"id":21,"cells":[166,167,182,197,212,213,198,183]},{"id":22,"cells":[162,147,132,117,116,115,114,129]},{"id":23,"cells":[224,209,208,223]},{"id":24,"cells":[73,74,89,104,119,134,133,148]},{"id":25,"cells":[108,107,92,77,78,93,94,79]},{"id":26,"cells":[205,220,221,222]},{"id":27,"cells":[174,159,158,173]},{"id":28,"cells":[157,142,143,128,113]},{"id":29,"cells":[123,122,121,120,135,150,165,180]}],"blockers":[268435778,76152832,1024,406855888,809501056,16777733,65536,66,16777216,262144,18432,16384,0,8388608,0,4096,0,0,4096,67108864,0,570720296,134348800,0,8921088,262656,8388608,131072,1284,1048576],"metrics":{"count":30,"cells":179,"free":6,"depth":9,"edges":56,"turns":66}}'::jsonb),
(215,'{"arrows":[{"id":0,"cells":[13,12,27,42,57,56,41,26]},{"id":1,"cells":[3,2,1,0,15]},{"id":2,"cells":[84,99,100,115,114]},{"id":3,"cells":[112,113,128,143]},{"id":4,"cells":[169,184,185,200,215,216,217]},{"id":5,"cells":[88,89,104,103,102]},{"id":6,"cells":[31,16,17,18,19,20,5,4]},{"id":7,"cells":[101,116,117,118,133]},{"id":8,"cells":[201,186,171,172,157,158,159]},{"id":9,"cells":[65,50,51,66,67,82,83]},{"id":10,"cells":[14,29,44,43,28]},{"id":11,"cells":[224,223,208,209]},{"id":12,"cells":[210,195,196,211,212]},{"id":13,"cells":[123,124,139,140,125,126]},{"id":14,"cells":[136,121,122,107,106,91,90,105]},{"id":15,"cells":[97,96,111,110,109,108,93,78]},{"id":16,"cells":[182,197,198,213]},{"id":17,"cells":[76,61,62,63,64,49,48]},{"id":18,"cells":[181,180,165,166,167,168,183]},{"id":19,"cells":[191,206,205,220]},{"id":20,"cells":[138,153,154,155,156,141]},{"id":21,"cells":[130,129,144,145,160,175,190]},{"id":22,"cells":[33,34,35,36,37,22,21]},{"id":23,"cells":[69,70,85,86,87,72,73,58]},{"id":24,"cells":[32,47,46,45]},{"id":25,"cells":[147,148,163,178,193]},{"id":26,"cells":[174,173,188,187]},{"id":27,"cells":[192,177,176,161,146,131,132]},{"id":28,"cells":[119,134,149,164]},{"id":29,"cells":[10,25,40,55,54,53,38]}],"blockers":[0,17059840,49160,67109120,526336,49284,2,33556480,438304768,8388644,1,0,591888,404750472,266240,4325442,0,16777216,65536,0,4235776,524288,66,1025,0,2048,327952,268435584,2048,0],"metrics":{"count":30,"cells":178,"free":6,"depth":12,"edges":60,"turns":77}}'::jsonb),
(216,'{"arrows":[{"id":0,"cells":[164,149,134,119,118,133]},{"id":1,"cells":[190,189,174,173]},{"id":2,"cells":[216,215,214,199,198,213]},{"id":3,"cells":[143,142,127,128,113]},{"id":4,"cells":[208,207,206,221,220,219]},{"id":5,"cells":[3,2,1]},{"id":6,"cells":[28,27,42,57,72,71,70]},{"id":7,"cells":[16,15,0]},{"id":8,"cells":[117,132,147,148,163]},{"id":9,"cells":[211,212,197,182,183,184,185,200]},{"id":10,"cells":[86,87,88]},{"id":11,"cells":[210,195,180,181,196]},{"id":12,"cells":[168,167,152,137,138]},{"id":13,"cells":[136,151,150,165]},{"id":14,"cells":[170,171,172,157,156,155,154]},{"id":15,"cells":[141,126,125,124,123,108,107,106]},{"id":16,"cells":[222,223,224]},{"id":17,"cells":[91,76,61,60,45,30]},{"id":18,"cells":[102,101,116,115,130,131]},{"id":19,"cells":[33,18,19,20,21,6,5,4]},{"id":20,"cells":[51,52,53,68,67,66,81,82]},{"id":21,"cells":[188,187,186,201]},{"id":22,"cells":[17,32,31,46,47,62,63,48]},{"id":23,"cells":[69,54,55,56,41]},{"id":24,"cells":[34,35,50,65,64,79,80]},{"id":25,"cells":[92,77,78,93,94,95,110,109]},{"id":26,"cells":[100,99,84,85]},{"id":27,"cells":[10,9,8,7,22,23]},{"id":28,"cells":[12,13,14,29,44,43]},{"id":29,"cells":[191,176,177,178,193,194,209]}],"blockers":[536936720,28672,0,135266304,2564,128,30539776,0,536936464,4,0,512,33033,2048,12288,0,0,128,257,160,67109888,4,524320,0,68158464,32768,1024,268435520,30015552,65536],"metrics":{"count":30,"cells":171,"free":6,"depth":11,"edges":54,"turns":72}}'::jsonb),
(217,'{"arrows":[{"id":0,"cells":[75,76,91,90]},{"id":1,"cells":[34,49,50,35,36,37]},{"id":2,"cells":[89,74,59,44,29,14,13,28]},{"id":3,"cells":[95,80,65,64,63]},{"id":4,"cells":[20,19,4,5]},{"id":5,"cells":[178,193,208,207,206,221,222]},{"id":6,"cells":[83,82,81,66,51]},{"id":7,"cells":[145,146,161,160,175]},{"id":8,"cells":[2,17,16,15,30]},{"id":9,"cells":[158,143,128,127,142]},{"id":10,"cells":[123,108,93,78]},{"id":11,"cells":[135,136,121,122,137,152,151]},{"id":12,"cells":[56,41,26,27,12]},{"id":13,"cells":[194,209,224]},{"id":14,"cells":[116,115,130]},{"id":15,"cells":[217,218,203,188,173,172,157,156]},{"id":16,"cells":[25,24,9,10,11]},{"id":17,"cells":[219,204,189,190,205]},{"id":18,"cells":[118,103,88,73,58,57,42]},{"id":19,"cells":[45,46,61,60]},{"id":20,"cells":[144,129,114,99,98]},{"id":21,"cells":[168,183,198,197,196,195,210,211]},{"id":22,"cells":[150,165,166,167,182,181]},{"id":23,"cells":[110,109,124,139,138]},{"id":24,"cells":[149,164,179]},{"id":25,"cells":[67,52,53,38,23,22,21]},{"id":26,"cells":[31,32,47,62,77,92,107,106]},{"id":27,"cells":[200,201,186,185,184,169,154,153]},{"id":28,"cells":[100,101,102,117,132,131]},{"id":29,"cells":[134,133,148,163,162,147]}],"blockers":[0,33820676,537133088,67633152,69636,8192,33554434,131072,6817793,32768,8,4194304,0,0,131200,138414080,4100,0,4096,0,67109897,172064,0,2048,8192,272,0,4196352,9457152,268701696],"metrics":{"count":30,"cells":167,"free":7,"depth":13,"edges":55,"turns":63}}'::jsonb),
(218,'{"arrows":[{"id":0,"cells":[89,74,73,72,87,102,103]},{"id":1,"cells":[204,205,206,207,222]},{"id":2,"cells":[14,13,12,27,28]},{"id":3,"cells":[3,18,33,32,47,46,31]},{"id":4,"cells":[48,49,64,65,50]},{"id":5,"cells":[16,17,2,1]},{"id":6,"cells":[63,78,93,108,123,124,109]},{"id":7,"cells":[201,200,215,214]},{"id":8,"cells":[92,77,62,61,76,75,60]},{"id":9,"cells":[44,59,58,43]},{"id":10,"cells":[154,139,140,141,142,127,112]},{"id":11,"cells":[119,134,133,148,147,162,177,192]},{"id":12,"cells":[4,19,34,35,20]},{"id":13,"cells":[190,189,188,203,202,187,172,173]},{"id":14,"cells":[145,144,159,174,175,160,161,176]},{"id":15,"cells":[97,82,81,66]},{"id":16,"cells":[153,168,183,198,213,212,211]},{"id":17,"cells":[197,182,181,166,167,152,137,138]},{"id":18,"cells":[216,217,218,219,220,221]},{"id":19,"cells":[39,54,53,68,83,84]},{"id":20,"cells":[100,115,116,117,132,131,130,129]},{"id":21,"cells":[120,135,136,151]},{"id":22,"cells":[122,121,106,91]},{"id":23,"cells":[113,128,143,158,157,156,155,170]},{"id":24,"cells":[57,42,41,26,11,10]},{"id":25,"cells":[37,36,51,52]},{"id":26,"cells":[69,70,85,86]},{"id":27,"cells":[45,30,15]},{"id":28,"cells":[5,6,21,22,7]},{"id":29,"cells":[163,178,193,208,223,224,209,194]}],"blockers":[0,0,0,32,268439552,0,4112,65536,134217728,4,302022656,2,268435456,536889344,262146,301989888,0,8408064,536870914,67108865,14681152,196608,296,128,268439592,17302016,1,0,0,2565],"metrics":{"count":30,"cells":176,"free":7,"depth":9,"edges":51,"turns":73}}'::jsonb),
(219,'{"arrows":[{"id":0,"cells":[116,115,130,131]},{"id":1,"cells":[218,203,204,219]},{"id":2,"cells":[81,96,95,94,79,64]},{"id":3,"cells":[129,144,143,128]},{"id":4,"cells":[11,26,41,56,57,42]},{"id":5,"cells":[59,44,29,28,27,12,13]},{"id":6,"cells":[188,187,202,201,186]},{"id":7,"cells":[210,195,180,181,196]},{"id":8,"cells":[170,155,156,157,158,159,174,189]},{"id":9,"cells":[53,54,39,24,9,10]},{"id":10,"cells":[2,3,18,33]},{"id":11,"cells":[166,165,150,135,120,105]},{"id":12,"cells":[7,22,23,8]},{"id":13,"cells":[127,126,141,142]},{"id":14,"cells":[43,58,73,88,89]},{"id":15,"cells":[111,110,125,140,139,138]},{"id":16,"cells":[154,153,168,167,152,137,136,151]},{"id":17,"cells":[118,103,102,87,86,85,70,71]},{"id":18,"cells":[66,65,50,51,52,67,68]},{"id":19,"cells":[4,5,6,21,20]},{"id":20,"cells":[148,163,178,193,208,223,224,209]},{"id":21,"cells":[77,62,47,32,31,16]},{"id":22,"cells":[117,132,133,134]},{"id":23,"cells":[69,84,99,98,113,112]},{"id":24,"cells":[217,216,215,214,199,184,183]},{"id":25,"cells":[205,206,221,222]},{"id":26,"cells":[91,92,107,108,109,124,123]},{"id":27,"cells":[90,75,60,61,46,45,30]},{"id":28,"cells":[146,147,162,177]},{"id":29,"cells":[34,35,36,37,38]}],"blockers":[4194304,0,537395200,545526272,32,0,537698564,0,2,48,83984384,134217728,0,269484040,0,67584,2176,16384,8536064,2098176,4210720,0,0,67143680,128,1048576,2048,0,33554432,16944],"metrics":{"count":30,"cells":170,"free":8,"depth":9,"edges":51,"turns":68}}'::jsonb),
(220,'{"arrows":[{"id":0,"cells":[48,63,62,77,76,75,90,105]},{"id":1,"cells":[191,206,221,222,223,224]},{"id":2,"cells":[119,104,103,118,133]},{"id":3,"cells":[102,87,88]},{"id":4,"cells":[20,5,6,21]},{"id":5,"cells":[161,162,163,178,177,192,193,208]},{"id":6,"cells":[71,72,73,74]},{"id":7,"cells":[0,15,30,45,60]},{"id":8,"cells":[210,211,196,197,212]},{"id":9,"cells":[27,28,29,14,13]},{"id":10,"cells":[111,96,95,110,109,94,79,64]},{"id":11,"cells":[165,180,195]},{"id":12,"cells":[7,22,37,52,67,68]},{"id":13,"cells":[4,3,18,17,2,1]},{"id":14,"cells":[42,43,58,59]},{"id":15,"cells":[85,84,69,70]},{"id":16,"cells":[40,41,56,57]},{"id":17,"cells":[26,11,10,9,24,39,54,55]},{"id":18,"cells":[129,144,143,142,157,158]},{"id":19,"cells":[168,183,182,181]},{"id":20,"cells":[139,140,141,126,127,128]},{"id":21,"cells":[215,200,201,216,217,218,219,220]},{"id":22,"cells":[134,149,164,179,194,209]},{"id":23,"cells":[171,172,187,202,203,204,205]},{"id":24,"cells":[131,146,145,130,115,114,99,100]},{"id":25,"cells":[81,66,51,36,35,50,65,80]},{"id":26,"cells":[136,135,150,151,166]},{"id":27,"cells":[132,117,116,101,86]},{"id":28,"cells":[125,124,123,108,93,78]},{"id":29,"cells":[198,199,184,185,186]}],"blockers":[67111168,0,34,0,581960704,2,0,67111169,0,143504,8192,256,32832,128,0,64,16384,81920,4194336,2048,155451396,2,2,4194338,134217740,808453120,524544,196672,8193,12582946],"metrics":{"count":30,"cells":170,"free":5,"depth":11,"edges":62,"turns":64}}'::jsonb),
(221,'{"arrows":[{"id":0,"cells":[185,186,201]},{"id":1,"cells":[24,25,26,27]},{"id":2,"cells":[87,72,71,70,69,68,53,54]},{"id":3,"cells":[46,31,32,33,48]},{"id":4,"cells":[212,197,182,181,196,195,180]},{"id":5,"cells":[192,177,178,163,162,147,146,161]},{"id":6,"cells":[63,62,77,76,61,60,45]},{"id":7,"cells":[42,43,58,73,88,89,74,59]},{"id":8,"cells":[7,22,21,6,5]},{"id":9,"cells":[154,153,168,169,170,155,156,171]},{"id":10,"cells":[4,3,2]},{"id":11,"cells":[131,132,117,118,133]},{"id":12,"cells":[152,137,136,135]},{"id":13,"cells":[165,150,151,166,167]},{"id":14,"cells":[96,81,80,79,64,65]},{"id":15,"cells":[194,209,208,207,222,223]},{"id":16,"cells":[159,158,157,172,173]},{"id":17,"cells":[15,16,17,18,19]},{"id":18,"cells":[143,142,127,126,111,110,95,94]},{"id":19,"cells":[29,14,13,12,11,10,9,8]},{"id":20,"cells":[119,104,103,102]},{"id":21,"cells":[115,100,99,84,85,86]},{"id":22,"cells":[148,149,164,179]},{"id":23,"cells":[141,140,139]},{"id":24,"cells":[114,129,144,145,160,175,176,191]},{"id":25,"cells":[78,93,92,91,90]},{"id":26,"cells":[200,215,214,199,184,183]},{"id":27,"cells":[122,121,120,105,106,107]},{"id":28,"cells":[97,98,83,82]},{"id":29,"cells":[216,217,202,187,188,203]}],"blockers":[536870912,524288,128,100663872,167915584,16777216,131072,524288,1024,536870913,0,4227104,0,21037600,132,0,20971552,524546,33554432,1280,304365568,132,32768,4096,0,0,16,20187136,33570880,0],"metrics":{"count":30,"cells":170,"free":6,"depth":12,"edges":56,"turns":74}}'::jsonb),
(222,'{"arrows":[{"id":0,"cells":[195,180,181,182,183,168,167]},{"id":1,"cells":[161,176,191,206,207]},{"id":2,"cells":[214,213,198,199,184,169]},{"id":3,"cells":[124,125,126,127]},{"id":4,"cells":[210,211,212,197,196]},{"id":5,"cells":[88,89,74]},{"id":6,"cells":[218,219,220,221,222]},{"id":7,"cells":[38,53,68,69,54,39,40,41]},{"id":8,"cells":[159,160,175,174,189,190]},{"id":9,"cells":[135,136,151,150]},{"id":10,"cells":[18,33,34,19,20,35,50,49]},{"id":11,"cells":[42,27,26,25,24,9,8]},{"id":12,"cells":[100,85,70,55,56]},{"id":13,"cells":[118,117,102,87,86,71,72,73]},{"id":14,"cells":[139,140,155,154,153,152]},{"id":15,"cells":[77,78,93,92,91,90,105,120]},{"id":16,"cells":[178,177,192,193,208]},{"id":17,"cells":[145,146,147,148,163,164,179,194]},{"id":18,"cells":[43,58,59,44]},{"id":19,"cells":[143,142,141,156,171,172,173]},{"id":20,"cells":[186,187,188,203]},{"id":21,"cells":[2,3,4,5,6,7,22,21]},{"id":22,"cells":[48,47,62,61]},{"id":23,"cells":[63,64,65,66,51,52,67]},{"id":24,"cells":[106,121,122,123,138,137]},{"id":25,"cells":[217,216,215,200,201]},{"id":26,"cells":[149,134,119,104,103]},{"id":27,"cells":[132,131,130,129,128,113,114]},{"id":28,"cells":[30,15,0,1,16,17,32]},{"id":29,"cells":[97,98,99,84]}],"blockers":[0,65536,10503176,201326592,1,262144,0,264192,196610,0,4194304,270532608,262144,32,512,529,0,0,0,196866,64,268436480,0,571998216,512,1114114,536915968,67117056,21020689,2176],"metrics":{"count":30,"cells":176,"free":7,"depth":13,"edges":54,"turns":68}}'::jsonb),
(223,'{"arrows":[{"id":0,"cells":[151,136,137,152]},{"id":1,"cells":[206,205,190,175,174,189]},{"id":2,"cells":[210,211,212,197,196]},{"id":3,"cells":[169,154,139,138,123]},{"id":4,"cells":[45,60,75,90,91,106,121,122]},{"id":5,"cells":[115,114,113,98]},{"id":6,"cells":[97,82,67,52,51,36,21,22]},{"id":7,"cells":[24,25,40,39,38,23,8]},{"id":8,"cells":[131,116,101,86,85,70,69,54]},{"id":9,"cells":[213,198,183,184,185,186]},{"id":10,"cells":[63,62,61,46,31]},{"id":11,"cells":[71,72,57,56]},{"id":12,"cells":[133,134,149,148,147,146,161]},{"id":13,"cells":[179,194,209]},{"id":14,"cells":[30,15,16,1]},{"id":15,"cells":[119,118,103,104]},{"id":16,"cells":[153,168,167,182]},{"id":17,"cells":[110,109,108,93,92,77]},{"id":18,"cells":[124,125,140,155,156,141]},{"id":19,"cells":[145,130,129,144,143]},{"id":20,"cells":[220,219,204,203,218]},{"id":21,"cells":[164,163,178,193,208,223,222,207]},{"id":22,"cells":[162,177,176,191]},{"id":23,"cells":[13,28,43,58,59,44,29]},{"id":24,"cells":[160,159,158,157,172,173,188]},{"id":25,"cells":[105,120,135,150,165,166,181]},{"id":26,"cells":[100,99,84,83,68]},{"id":27,"cells":[6,5,4,3,18,17]},{"id":28,"cells":[142,127,126,111]},{"id":29,"cells":[9,10,11,26,27]}],"blockers":[65540,1048576,0,134349824,269226248,67108992,545259648,0,536871040,23076866,16384,1360,4194306,0,0,0,4,134218752,402653248,302252041,0,541071360,2,0,1048576,4,128,16384,134217792,8388608],"metrics":{"count":30,"cells":167,"free":7,"depth":10,"edges":54,"turns":69}}'::jsonb),
(224,'{"arrows":[{"id":0,"cells":[22,21,36,51,52]},{"id":1,"cells":[104,89,74,59,44,29,28,13]},{"id":2,"cells":[208,209,224]},{"id":3,"cells":[186,187,172,157,142,127]},{"id":4,"cells":[108,107,106,91,90]},{"id":5,"cells":[12,27,26,11]},{"id":6,"cells":[188,203,202,201,216,217]},{"id":7,"cells":[72,73,88,103]},{"id":8,"cells":[136,137,152,167,166,165,150]},{"id":9,"cells":[205,190,191,176,175]},{"id":10,"cells":[212,197,196,211,210,195,180,181]},{"id":11,"cells":[94,95,110,109]},{"id":12,"cells":[81,82,97,98,99,84,85]},{"id":13,"cells":[116,117,118,119,134,149]},{"id":14,"cells":[19,34,33,18,3,2]},{"id":15,"cells":[112,113,128,129,130,115]},{"id":16,"cells":[37,38,23,24,25]},{"id":17,"cells":[146,161,162,147,132,133]},{"id":18,"cells":[177,178,179,194]},{"id":19,"cells":[123,138,139,154,153]},{"id":20,"cells":[148,163,164]},{"id":21,"cells":[215,200,185,184,199]},{"id":22,"cells":[193,192,207,222,223]},{"id":23,"cells":[173,174,189,204]},{"id":24,"cells":[4,5,6,7,8]},{"id":25,"cells":[61,62,63,78,79,64,49]},{"id":26,"cells":[58,43,42,41,56,71,70]},{"id":27,"cells":[15,30,31,32,17,16,1,0]},{"id":28,"cells":[93,92,77,76,75,60,45]},{"id":29,"cells":[183,168,169,170,171,156,155]}],"blockers":[67108866,0,0,16879617,0,0,4194308,5644292,402653200,545259784,551813704,16,130,1310724,134217728,67178496,34,8192,4,256,0,0,4,0,34,16793600,301989888,0,134217728,524544],"metrics":{"count":30,"cells":168,"free":8,"depth":10,"edges":55,"turns":70}}'::jsonb),
(225,'{"arrows":[{"id":0,"cells":[53,38,23]},{"id":1,"cells":[152,167,168,183]},{"id":2,"cells":[173,172,171,156,155,170]},{"id":3,"cells":[135,136,121,106,105,90,91,76]},{"id":4,"cells":[56,55,40]},{"id":5,"cells":[190,205,204,203,202,187,186,201]},{"id":6,"cells":[69,54,39]},{"id":7,"cells":[52,51,36,21,22]},{"id":8,"cells":[70,85,84,99,98,113,112,127]},{"id":9,"cells":[158,157,142,143,128,129,144]},{"id":10,"cells":[82,81,80,95,110,109,108,93]},{"id":11,"cells":[74,73,72,71,86,87]},{"id":12,"cells":[116,115,100,101]},{"id":13,"cells":[34,35,50,49,48,63,64]},{"id":14,"cells":[212,211,210,195,180]},{"id":15,"cells":[134,133,118,117,132,147,148,163]},{"id":16,"cells":[19,18,3,2]},{"id":17,"cells":[174,159,160,175]},{"id":18,"cells":[206,207,222,223,208,193,194,209]},{"id":19,"cells":[57,58,43,42,41]},{"id":20,"cells":[166,165,150,151]},{"id":21,"cells":[169,184,185,200]},{"id":22,"cells":[31,46,45,30]},{"id":23,"cells":[102,103,88,89]},{"id":24,"cells":[28,27,26,11,12,13,14,29]},{"id":25,"cells":[1,16,15,0]},{"id":26,"cells":[177,162,161,146,131,130]},{"id":27,"cells":[218,217,216,215,214,199,198,213]},{"id":28,"cells":[65,66,67,68,83]},{"id":29,"cells":[154,153,138,139,124]}],"blockers":[0,134217728,136314880,37748736,0,134217728,0,16777217,134218276,131104,73728,8388608,8388608,268437824,38797320,262144,33554432,32,0,4202705,604144134,134217728,33554432,0,8685568,0,536871688,0,134218532,74752],"metrics":{"count":30,"cells":166,"free":7,"depth":12,"edges":60,"turns":79}}'::jsonb),
(226,'{"arrows":[{"id":0,"cells":[122,107,106,105]},{"id":1,"cells":[121,136,135,150]},{"id":2,"cells":[79,80,95,94]},{"id":3,"cells":[62,61,60,75,76,91,90]},{"id":4,"cells":[189,204,219,220,221]},{"id":5,"cells":[5,6,21]},{"id":6,"cells":[198,199,214,213,212]},{"id":7,"cells":[127,112,97,82]},{"id":8,"cells":[51,52,53,68,69]},{"id":9,"cells":[39,40,41,26]},{"id":10,"cells":[114,113,98,83,84,99,100,101]},{"id":11,"cells":[218,217,202,203]},{"id":12,"cells":[55,70,71,72,57,42]},{"id":13,"cells":[134,149,164,163,162,177,178]},{"id":14,"cells":[140,139,154,155,156,157]},{"id":15,"cells":[195,180,181,182,197]},{"id":16,"cells":[110,125,126,141,142,143,158,173]},{"id":17,"cells":[86,87,102,117,118]},{"id":18,"cells":[205,206,207,222,223]},{"id":19,"cells":[7,22,37,36,35,34,49,64]},{"id":20,"cells":[215,216,201,200,185,184,183]},{"id":21,"cells":[59,58,73,74,89]},{"id":22,"cells":[148,133,132,131,116]},{"id":23,"cells":[33,18,17,32]},{"id":24,"cells":[14,29,44,43]},{"id":25,"cells":[2,3,4,19,20]},{"id":26,"cells":[1,16,15,30,45]},{"id":27,"cells":[167,168,169,170,171,172,187]},{"id":28,"cells":[137,138,123,124,109,108,93,92]},{"id":29,"cells":[161,176,191,192,193,208,209,224]}],"blockers":[0,32768,268435464,0,537133056,135872768,0,524544,2101248,0,131072,537133072,0,0,536944640,64,2048,0,536870912,403718212,32768,536879104,136704,402686025,76026368,17302048,32779,2048,8,0],"metrics":{"count":30,"cells":165,"free":8,"depth":9,"edges":59,"turns":68}}'::jsonb),
(227,'{"arrows":[{"id":0,"cells":[216,217,202,201,200]},{"id":1,"cells":[215,214,213]},{"id":2,"cells":[207,208,193,194]},{"id":3,"cells":[116,101,100,115]},{"id":4,"cells":[192,191,176,161,162,163,148,133]},{"id":5,"cells":[25,40,55,56]},{"id":6,"cells":[1,16,17,2]},{"id":7,"cells":[77,92,107,108,93,94,95,110]},{"id":8,"cells":[186,185,184,199,198]},{"id":9,"cells":[0,15,30,45,60,75,76,61]},{"id":10,"cells":[19,20,21,22,7,8,23]},{"id":11,"cells":[9,24,39,38,37,52,53,54]},{"id":12,"cells":[222,221,220,219,218,203,204]},{"id":13,"cells":[130,129,114,99,84,83,68,69]},{"id":14,"cells":[180,165,150,135,136,121,120]},{"id":15,"cells":[74,73,72,71,70,85,86,87]},{"id":16,"cells":[153,152,151]},{"id":17,"cells":[62,47,46,31]},{"id":18,"cells":[105,106,91,90]},{"id":19,"cells":[158,159,174,189,190,205,206]},{"id":20,"cells":[41,26,27,42,57,58]},{"id":21,"cells":[168,183,182,167]},{"id":22,"cells":[195,196,181,166]},{"id":23,"cells":[102,117,118,103,104,119,134]},{"id":24,"cells":[197,212,211]},{"id":25,"cells":[145,146,147,132]},{"id":26,"cells":[64,49,50,35,34,33,48,63]},{"id":27,"cells":[122,137,138,139,154]},{"id":28,"cells":[78,79,80]},{"id":29,"cells":[44,43,28,29,14,13,12,11]}],"blockers":[20971776,16777216,0,34091008,546340864,1048576,0,259,20971520,131136,538624,1048608,524292,32768,0,0,16384,64,0,4,0,134414528,475712,4,0,546340864,404816258,258,40960,3648],"metrics":{"count":30,"cells":168,"free":7,"depth":9,"edges":63,"turns":67}}'::jsonb),
(228,'{"arrows":[{"id":0,"cells":[219,218,217,216,215,214,199,200]},{"id":1,"cells":[171,170,185,184,169,154,153]},{"id":2,"cells":[190,175,174,173,158,157]},{"id":3,"cells":[56,55,54,53]},{"id":4,"cells":[8,9,24,23,38,37,36,21]},{"id":5,"cells":[107,108,123,122,137,152,151]},{"id":6,"cells":[202,203,188,189]},{"id":7,"cells":[182,181,180,165,166,167,168,183]},{"id":8,"cells":[18,33,32,47,62,61,46]},{"id":9,"cells":[113,112,97,82,67,52]},{"id":10,"cells":[136,121,120,135]},{"id":11,"cells":[138,139,124,109,110,111,126]},{"id":12,"cells":[114,129,130,131,116,101]},{"id":13,"cells":[204,205,206,191,176,177,192]},{"id":14,"cells":[208,209,194,179,164]},{"id":15,"cells":[71,86,87,102,117,132,147,148]},{"id":16,"cells":[83,98,99,84,85]},{"id":17,"cells":[14,13,12,27,28]},{"id":18,"cells":[0,1,2,17,16]},{"id":19,"cells":[39,40,25]},{"id":20,"cells":[161,162,163,178,193]},{"id":21,"cells":[210,211,212,213,198,197]},{"id":22,"cells":[22,7,6,5]},{"id":23,"cells":[125,140,141,156,155]},{"id":24,"cells":[220,221,222,223]},{"id":25,"cells":[29,44,43,58,57,72,73]},{"id":26,"cells":[20,35,34,49,48]},{"id":27,"cells":[31,30,45,60,75,90,105]},{"id":28,"cells":[51,66,81,80,65,50]},{"id":29,"cells":[79,64,63,78,77,92,93]}],"blockers":[24640,32,8388642,469762816,4194304,0,1073156,2097152,134479872,4194320,2097280,8388611,32776,16777216,33685504,0,32768,33554432,0,0,16793600,0,262144,34,0,0,134217984,2098304,71303168,102912],"metrics":{"count":30,"cells":176,"free":7,"depth":10,"edges":50,"turns":73}}'::jsonb),
(229,'{"arrows":[{"id":0,"cells":[195,196,197,212,211]},{"id":1,"cells":[107,92,93,94,79,64]},{"id":2,"cells":[158,157,172,171,170,185,186]},{"id":3,"cells":[169,154,139,124,125,140,155]},{"id":4,"cells":[44,59,74,73,88,89]},{"id":5,"cells":[68,53,38,37,52,67]},{"id":6,"cells":[97,96,95,110,109,108,123]},{"id":7,"cells":[201,202,187,188]},{"id":8,"cells":[153,168,167,166,181,182,183,198]},{"id":9,"cells":[13,14,29,28,27,42,43]},{"id":10,"cells":[142,141,126,111]},{"id":11,"cells":[106,91,90,75]},{"id":12,"cells":[58,57,56,55,40,41]},{"id":13,"cells":[18,33,48,63,78,77,62,47]},{"id":14,"cells":[112,113,114,115,100,99,84]},{"id":15,"cells":[129,130,145,160,159,174,173]},{"id":16,"cells":[70,69,54,39]},{"id":17,"cells":[50,51,66,81,80]},{"id":18,"cells":[152,151,136,135,150,165,180]},{"id":19,"cells":[223,224,209,194,179,164,149]},{"id":20,"cells":[22,23,24,9,10,25,26,11]},{"id":21,"cells":[133,148,163,178,193,208,207,222]},{"id":22,"cells":[102,103,118,119,104]},{"id":23,"cells":[0,1,2,17,16]},{"id":24,"cells":[34,35,36,21,20,5,4,3]},{"id":25,"cells":[200,215,216,217,218]},{"id":26,"cells":[204,189,190,191,192]},{"id":27,"cells":[132,131,116,101]},{"id":28,"cells":[72,87,86,71]},{"id":29,"cells":[76,61,60]}],"blockers":[0,16777216,69730432,33554436,0,33572036,256,69730304,0,16,16908352,545259520,528,8388608,1114112,262412,1048576,536881154,1,4194832,0,0,528,0,8388608,2621440,2621440,269488128,1052672,0],"metrics":{"count":30,"cells":177,"free":7,"depth":9,"edges":53,"turns":71}}'::jsonb),
(230,'{"arrows":[{"id":0,"cells":[105,106,107,92,77,76,61]},{"id":1,"cells":[213,212,211,210]},{"id":2,"cells":[24,25,40,41]},{"id":3,"cells":[44,29,28,13,14]},{"id":4,"cells":[113,128,127,126,141,156]},{"id":5,"cells":[133,134,119,104,103,118,117]},{"id":6,"cells":[57,56,55,54,53,52,51,36]},{"id":7,"cells":[8,23,22,37,38,39]},{"id":8,"cells":[138,139,124,109]},{"id":9,"cells":[9,10,11,12]},{"id":10,"cells":[74,59,58,43,42,27]},{"id":11,"cells":[72,87,86,101,116,131,130,115]},{"id":12,"cells":[95,110,125,140,155,154,153,168]},{"id":13,"cells":[151,166,181,182,183,198,197]},{"id":14,"cells":[150,165,180,195]},{"id":15,"cells":[0,1,2,3,18,17]},{"id":16,"cells":[177,162,161,160,145,144,129,114]},{"id":17,"cells":[78,63,64,79,80,65]},{"id":18,"cells":[15,30,31,46,45]},{"id":19,"cells":[179,194,209]},{"id":20,"cells":[176,191,192,207,206,221,222]},{"id":21,"cells":[216,215,214,199,184]},{"id":22,"cells":[217,218,219,220]},{"id":23,"cells":[94,93,108,123,122,121]},{"id":24,"cells":[157,158,159,174]},{"id":25,"cells":[208,193,178,163,148,149,164]},{"id":26,"cells":[96,97,98,99,84,85,70]},{"id":27,"cells":[188,203,202,187,186,171,172,173]},{"id":28,"cells":[49,34,33,32]},{"id":29,"cells":[21,20,19,4]}],"blockers":[294912,0,1032,0,136314880,8460561,536870912,1036,813826048,8,512,67109444,8194,16384,2,262144,67109572,536870912,0,0,0,813830400,1048576,0,4194304,524288,580,51970048,262144,0],"metrics":{"count":30,"cells":172,"free":7,"depth":9,"edges":56,"turns":66}}'::jsonb),
(231,'{"arrows":[{"id":0,"cells":[79,64,65,66,51,50,35]},{"id":1,"cells":[60,45,46,31,30,15]},{"id":2,"cells":[78,77,76]},{"id":3,"cells":[224,209,194,179,178,193]},{"id":4,"cells":[126,125,124,109,108,123,138,137]},{"id":5,"cells":[52,53,54,55,56,57,72,71]},{"id":6,"cells":[27,42,41,40,39]},{"id":7,"cells":[197,196,195,210]},{"id":8,"cells":[191,206,207,208,223]},{"id":9,"cells":[63,48,49,34,33]},{"id":10,"cells":[103,104,119,118,133,132,117]},{"id":11,"cells":[111,96,81,82,97]},{"id":12,"cells":[192,177,176,175,174,159,160]},{"id":13,"cells":[61,62,47,32,17]},{"id":14,"cells":[211,212,213,198,199,214,215]},{"id":15,"cells":[116,131,146,161,162]},{"id":16,"cells":[156,141,142,157]},{"id":17,"cells":[7,6,21,22,37]},{"id":18,"cells":[154,153,168,183,182]},{"id":19,"cells":[10,11,12,13]},{"id":20,"cells":[43,58,73,88,89,74,59]},{"id":21,"cells":[20,5,4,19,18,3,2,1]},{"id":22,"cells":[28,29,14]},{"id":23,"cells":[158,173,172,171,186,187]},{"id":24,"cells":[80,95,94,93,92,107]},{"id":25,"cells":[122,121,136,135,150,151,166,181]},{"id":26,"cells":[26,25,24,23,8,9]},{"id":27,"cells":[102,87,86,85,70,69,68]},{"id":28,"cells":[203,204,205,220,221,222]},{"id":29,"cells":[75,90,91,106,105]}],"blockers":[2097152,0,536870912,256,33554432,134226435,139779,0,0,8194,134742112,8454144,32768,2097152,268435720,0,8388608,8456224,33554432,4194304,4194304,0,0,4360,33833104,16512,4718592,8707,264,0],"metrics":{"count":30,"cells":173,"free":7,"depth":8,"edges":53,"turns":74}}'::jsonb),
(232,'{"arrows":[{"id":0,"cells":[0,1,2,17,16]},{"id":1,"cells":[15,30,31,32,33,48,47]},{"id":2,"cells":[213,212,211,210,195,180]},{"id":3,"cells":[160,175,190,205,220,219]},{"id":4,"cells":[179,164,163,162,161,146,147]},{"id":5,"cells":[51,50,65,80,79,64,49]},{"id":6,"cells":[100,99,98,97,96,81]},{"id":7,"cells":[28,13,14]},{"id":8,"cells":[7,8,23,24,9]},{"id":9,"cells":[66,67,68,53,38,39,40]},{"id":10,"cells":[76,75,90,91,92,107,106]},{"id":11,"cells":[88,103,102,117,116,131,132,133]},{"id":12,"cells":[5,20,19,4,3]},{"id":13,"cells":[142,143,144,159,174]},{"id":14,"cells":[171,186,201,216,215,200,199,184]},{"id":15,"cells":[52,37,22]},{"id":16,"cells":[69,70,55,56,41,42,43]},{"id":17,"cells":[119,104,89,74,59,44,29]},{"id":18,"cells":[194,209,208,193,178]},{"id":19,"cells":[46,45,60,61,62,63,78,77]},{"id":20,"cells":[187,202,203,218]},{"id":21,"cells":[93,94,95,110,111,112,127,128]},{"id":22,"cells":[25,10,11,12,27]},{"id":23,"cells":[57,58,73,72]},{"id":24,"cells":[182,183,168,167,166,165,150]},{"id":25,"cells":[224,223,222,221,206,207]},{"id":26,"cells":[71,86,87]},{"id":27,"cells":[6,21,36,35]},{"id":28,"cells":[204,189,188,173,158,157,172]},{"id":29,"cells":[135,136,137,138,139,124,123]}],"blockers":[2,524288,554173443,1064964,0,4096,134218272,0,0,196608,0,0,1,268435464,538972192,256,131072,128,8456336,1024,0,2048,109119504,67699232,537396227,262144,133120,2,1048576,0],"metrics":{"count":30,"cells":177,"free":7,"depth":10,"edges":55,"turns":70}}'::jsonb),
(233,'{"arrows":[{"id":0,"cells":[42,43,44,29]},{"id":1,"cells":[88,87,102,117,116,131]},{"id":2,"cells":[51,36,37,22,7,6,5]},{"id":3,"cells":[39,40,25,10,11,26,41,56]},{"id":4,"cells":[86,85,70,71]},{"id":5,"cells":[15,30,31,32,17]},{"id":6,"cells":[112,97,98,83,84,99,100,101]},{"id":7,"cells":[154,139,124,123,138,153]},{"id":8,"cells":[12,27,28,13,14]},{"id":9,"cells":[205,190,175,176]},{"id":10,"cells":[144,159,174,173,188,189]},{"id":11,"cells":[82,67,68,53]},{"id":12,"cells":[61,60,75,76,77,92,91]},{"id":13,"cells":[89,74,59]},{"id":14,"cells":[193,192,191,206]},{"id":15,"cells":[168,183,198,197,182]},{"id":16,"cells":[4,3,2,1]},{"id":17,"cells":[201,186,185,184]},{"id":18,"cells":[120,135,150,151,166,167,152]},{"id":19,"cells":[58,73,72,57]},{"id":20,"cells":[210,211,196,195,180,165]},{"id":21,"cells":[134,149,148]},{"id":22,"cells":[103,104,119,118,133]},{"id":23,"cells":[81,96,111,110,95,80,65]},{"id":24,"cells":[202,217,218,203,204,219,220,221]},{"id":25,"cells":[49,34,33,18,19,20,21]},{"id":26,"cells":[109,94,79,78,93,108,107]},{"id":27,"cells":[163,164,179,194,209,208,223]},{"id":28,"cells":[45,46,47,48,63,62]},{"id":29,"cells":[212,213,214,199,200,215]}],"blockers":[256,16794112,65536,16794194,532480,65536,4194306,536903680,0,134217728,134234624,0,0,257,16777216,335876128,0,1081344,335613984,257,268701728,263296,136331264,33554436,134217728,269,0,0,4096,0],"metrics":{"count":30,"cells":167,"free":7,"depth":11,"edges":58,"turns":72}}'::jsonb),
(234,'{"arrows":[{"id":0,"cells":[3,4,19,18,17,16,31]},{"id":1,"cells":[155,154,169,184]},{"id":2,"cells":[72,73,88,89,74,59,58]},{"id":3,"cells":[39,54,69,70,55]},{"id":4,"cells":[171,156,157,142]},{"id":5,"cells":[46,45,30,15]},{"id":6,"cells":[66,81,82,97,112,127,128,113]},{"id":7,"cells":[29,14,13,28,27,26]},{"id":8,"cells":[170,185,186,201]},{"id":9,"cells":[6,5,20,35,36]},{"id":10,"cells":[21,22,37,38]},{"id":11,"cells":[196,181,182,183]},{"id":12,"cells":[86,71,56,57,42,43]},{"id":13,"cells":[65,50,49,48,33,34]},{"id":14,"cells":[102,103,104,119,134,149]},{"id":15,"cells":[108,107,122,123,124]},{"id":16,"cells":[105,106,121,120]},{"id":17,"cells":[41,40,25]},{"id":18,"cells":[131,130,129,144,145,160,159,174]},{"id":19,"cells":[224,209,194,193,192,177,178]},{"id":20,"cells":[24,9,8,7]},{"id":21,"cells":[204,205,206,221,222,223,208]},{"id":22,"cells":[164,163,162,161,176,175,190,191]},{"id":23,"cells":[101,100,115,114,99,98,83,84]},{"id":24,"cells":[140,139,138,137,136,151]},{"id":25,"cells":[147,132,133,118]},{"id":26,"cells":[67,68,53,52]},{"id":27,"cells":[213,212,211,210,195,180,165]},{"id":28,"cells":[220,219,218,203,188,187,202]},{"id":29,"cells":[77,92,91,90,75,60]}],"blockers":[687933472,0,67121192,131072,68158528,0,76547072,1181217,0,136200,135176,273154306,0,136712,4718592,33833024,0,0,270532608,0,513,38293636,524288,4100,134219776,20612,8224,536936480,0,32],"metrics":{"count":30,"cells":168,"free":8,"depth":11,"edges":75,"turns":72}}'::jsonb),
(235,'{"arrows":[{"id":0,"cells":[143,144,129,114,113,112]},{"id":1,"cells":[153,154,139,138]},{"id":2,"cells":[215,200,199,184,183,168,167]},{"id":3,"cells":[80,65,64,49,48]},{"id":4,"cells":[14,29,28,43,44]},{"id":5,"cells":[152,137,136]},{"id":6,"cells":[209,194,179,178,193,192]},{"id":7,"cells":[79,94,93,78]},{"id":8,"cells":[122,121,120]},{"id":9,"cells":[11,12,13]},{"id":10,"cells":[75,76,77,62,47]},{"id":11,"cells":[39,24,9,10,25,26]},{"id":12,"cells":[212,211,196,195,210]},{"id":13,"cells":[123,108,107,106,105,90,91,92]},{"id":14,"cells":[148,147,146,131,132]},{"id":15,"cells":[31,32,33,18,3,4]},{"id":16,"cells":[218,203,204,219]},{"id":17,"cells":[116,101,86,71,72,87]},{"id":18,"cells":[197,182,181,166,151,150,165,180]},{"id":19,"cells":[68,53,52,51,50]},{"id":20,"cells":[100,115,130,145,160,175,176,161]},{"id":21,"cells":[103,88,73,74,59,58,57]},{"id":22,"cells":[220,221,222,207,206,191,190,189]},{"id":23,"cells":[157,158,159,174,173,188]},{"id":24,"cells":[61,60,45,30,15]},{"id":25,"cells":[201,202,187,172,171,186,185]},{"id":26,"cells":[118,133,134,149,164]},{"id":27,"cells":[35,36,37,22]},{"id":28,"cells":[16,17,2,1]},{"id":29,"cells":[69,54,55,40,41,42,27]}],"blockers":[8192,32,262144,16778240,0,0,46399492,32776,0,16,268468224,536870928,0,3276928,67108864,2576,0,4210752,4096,16778248,537020928,554173448,42205188,65536,0,262148,64,0,0,512],"metrics":{"count":30,"cells":165,"free":8,"depth":12,"edges":51,"turns":70}}'::jsonb),
(236,'{"arrows":[{"id":0,"cells":[222,221,220,205,204,219]},{"id":1,"cells":[223,208,193,194,209]},{"id":2,"cells":[59,74,73,88,103,102,101,100]},{"id":3,"cells":[176,175,190,191,206]},{"id":4,"cells":[179,178,163,148]},{"id":5,"cells":[213,214,215,200,201,216]},{"id":6,"cells":[93,92,77,62,61,76,75,90]},{"id":7,"cells":[169,154,155,156,171,186]},{"id":8,"cells":[203,202,217,218]},{"id":9,"cells":[96,97,82,67,52,53,38]},{"id":10,"cells":[29,28,43,42,57,72,71,56]},{"id":11,"cells":[37,36,21,20,5,4]},{"id":12,"cells":[30,15,0]},{"id":13,"cells":[166,181,180,195]},{"id":14,"cells":[207,192,177,162,147,146,161]},{"id":15,"cells":[110,111,126,141,142,157]},{"id":16,"cells":[137,136,121,120,135]},{"id":17,"cells":[125,124,123,108]},{"id":18,"cells":[48,47,46,45,60]},{"id":19,"cells":[170,185,184,199]},{"id":20,"cells":[19,18,3,2]},{"id":21,"cells":[69,70,85,84,83,68]},{"id":22,"cells":[89,104,119,118,117,116,131,132]},{"id":23,"cells":[168,167,152,151,150,165]},{"id":24,"cells":[41,40,25,26,11,10,9]},{"id":25,"cells":[187,172,173,174,159,160]},{"id":26,"cells":[17,16,31,32,33,34]},{"id":27,"cells":[182,197,212,211,210]},{"id":28,"cells":[6,7,22,23,8]},{"id":29,"cells":[143,128,127,112,113,98]}],"blockers":[0,0,536871488,1,4195332,0,142680064,32,3,268435456,16777216,1052672,0,134217728,9,33554688,142614528,68419648,142680128,32,4096,268435968,0,134225920,269490176,16400,16780800,0,0,270533120],"metrics":{"count":30,"cells":170,"free":7,"depth":9,"edges":54,"turns":78}}'::jsonb),
(237,'{"arrows":[{"id":0,"cells":[25,26,41,40,55,70]},{"id":1,"cells":[72,71,56,57,42]},{"id":2,"cells":[214,213,198,197,212]},{"id":3,"cells":[144,145,146,161,176,175,190]},{"id":4,"cells":[210,195,180,181,166,167,152]},{"id":5,"cells":[1,2,3,4,5,6]},{"id":6,"cells":[126,111,110,125,124,123]},{"id":7,"cells":[208,223,222,207,206,221,220]},{"id":8,"cells":[202,187,186,201]},{"id":9,"cells":[14,29,44,59,74,73,58,43]},{"id":10,"cells":[157,156,141,140,139,138,137]},{"id":11,"cells":[122,121,136,135]},{"id":12,"cells":[160,159,174,189]},{"id":13,"cells":[120,105,90,91,106,107,92]},{"id":14,"cells":[182,183,184,199]},{"id":15,"cells":[35,50,65,66,67,52,53]},{"id":16,"cells":[119,134,149,164]},{"id":17,"cells":[81,80,79,78,93,108]},{"id":18,"cells":[99,98,97,112,113,128,127,142]},{"id":19,"cells":[171,172,173,188]},{"id":20,"cells":[13,28,27,12]},{"id":21,"cells":[117,118,103,104,89,88]},{"id":22,"cells":[163,148,147,132,133]},{"id":23,"cells":[10,9,24,39,54,69,68,83]},{"id":24,"cells":[178,193,194,209]},{"id":25,"cells":[216,215,200,185,170,155,154,169]},{"id":26,"cells":[62,61,76,75,60,45]},{"id":27,"cells":[102,87,86,101]},{"id":28,"cells":[48,47,32,17,16,31,30,15]},{"id":29,"cells":[100,115,114,129,130,131]}],"blockers":[536875144,1048576,0,128,335555616,9437696,10240,33554452,33554432,1048576,2048,0,0,335544352,4,8389123,16777216,17476,525568,0,0,209846272,65536,786432,0,16388,268435456,536871048,0,4259840],"metrics":{"count":30,"cells":175,"free":7,"depth":13,"edges":54,"turns":78}}'::jsonb),
(238,'{"arrows":[{"id":0,"cells":[180,165,150,151,136,137,152]},{"id":1,"cells":[148,163,162,147]},{"id":2,"cells":[111,112,113,114,115,130,131,132]},{"id":3,"cells":[5,4,19,18,17,16]},{"id":4,"cells":[223,224,209,194,193,178]},{"id":5,"cells":[118,119,104,89,74]},{"id":6,"cells":[168,183,184,199,198,197]},{"id":7,"cells":[182,167,166,181,196,195,210]},{"id":8,"cells":[13,28,43,44,29]},{"id":9,"cells":[108,93,92,107,106]},{"id":10,"cells":[109,124,123,122,121,120]},{"id":11,"cells":[8,7,6,21,36]},{"id":12,"cells":[179,164,149,134]},{"id":13,"cells":[145,144,143,142,127]},{"id":14,"cells":[219,220,205,190,191,206]},{"id":15,"cells":[11,12,27,26,25,10]},{"id":16,"cells":[211,212,213,214,215,200,185]},{"id":17,"cells":[71,56,57,42,41,40,55]},{"id":18,"cells":[173,158,159,160,175]},{"id":19,"cells":[201,216,217,218,203,188,189,204]},{"id":20,"cells":[78,77,76,91]},{"id":21,"cells":[117,116,101,102,87,88,73,72]},{"id":22,"cells":[139,140,125,126,141,156]},{"id":23,"cells":[9,24,39,54,53,38,23]},{"id":24,"cells":[146,161,176,177,192,207]},{"id":25,"cells":[97,98,83,68]},{"id":26,"cells":[64,63,62,47,32,31,30,15]},{"id":27,"cells":[46,45,60,75,90]},{"id":28,"cells":[81,96,95,80,65]},{"id":29,"cells":[3,2,1,0]}],"blockers":[65728,2260996,4096,67108864,2097442,256,128,0,0,0,0,273154052,288,33556484,0,0,272629768,286724,16384,16384,67201,503447552,524288,2048,0,8390656,536870912,1153,8,0],"metrics":{"count":30,"cells":175,"free":8,"depth":12,"edges":52,"turns":67}}'::jsonb),
(239,'{"arrows":[{"id":0,"cells":[68,69,70,85,100]},{"id":1,"cells":[198,213,214,199]},{"id":2,"cells":[117,132,133,134,149,164]},{"id":3,"cells":[95,80,79,78,63,48]},{"id":4,"cells":[0,15,30,31,16]},{"id":5,"cells":[179,194,209]},{"id":6,"cells":[176,177,178,193,208,223,222,221]},{"id":7,"cells":[135,120,105,106,91,90]},{"id":8,"cells":[136,151,150,165]},{"id":9,"cells":[103,88,73,58]},{"id":10,"cells":[152,137,138,139,140,125,124,123]},{"id":11,"cells":[96,81,66,67,52]},{"id":12,"cells":[32,47,62,77,92,107,122,121]},{"id":13,"cells":[26,11,10,25,40,55,54,39]},{"id":14,"cells":[187,172,171,170,169,154,153]},{"id":15,"cells":[127,126,111,110,109]},{"id":16,"cells":[21,36,35,34,49,64,65]},{"id":17,"cells":[118,119,104,89,74]},{"id":18,"cells":[98,83,84,99,114,129,144,145]},{"id":19,"cells":[161,160,159,158,157,156,141,142]},{"id":20,"cells":[196,195,210]},{"id":21,"cells":[217,218,203,188,173,174,189]},{"id":22,"cells":[115,130,131,116,101,86,71,72]},{"id":23,"cells":[53,38,23,8,7]},{"id":24,"cells":[180,181,182,197,212,211]},{"id":25,"cells":[2,3,18,17]},{"id":26,"cells":[28,43,42,57,56,41]},{"id":27,"cells":[76,61,60,45,46]},{"id":28,"cells":[59,44,29]},{"id":29,"cells":[27,12,13,14]}],"blockers":[4980736,115720,32,33554432,0,0,19922946,0,17825792,603979776,4224,8388608,128,0,1280,4224,4327937,805306368,4,262148,0,0,131584,33554448,1048576,16,8192,344013320,536870912,0],"metrics":{"count":30,"cells":171,"free":7,"depth":8,"edges":53,"turns":60}}'::jsonb),
(240,'{"arrows":[{"id":0,"cells":[152,151,150]},{"id":1,"cells":[47,32,31,16,17,2,1]},{"id":2,"cells":[135,136,137,138,123,122]},{"id":3,"cells":[211,196,181,182,183,184,169]},{"id":4,"cells":[86,87,102,103]},{"id":5,"cells":[207,206,221,222]},{"id":6,"cells":[81,80,79,78,77,92,93]},{"id":7,"cells":[85,70,71,72,57,56,55]},{"id":8,"cells":[133,118,119,134,149]},{"id":9,"cells":[45,60,75,90,105]},{"id":10,"cells":[173,188,203,204,219,220]},{"id":11,"cells":[25,40,39,24]},{"id":12,"cells":[215,214,199,198,213]},{"id":13,"cells":[162,161,146,147,148,163,164,179]},{"id":14,"cells":[61,76,91,106]},{"id":15,"cells":[41,26,11,10]},{"id":16,"cells":[224,209,208,223]},{"id":17,"cells":[142,141,140,125,110,109,94,95]},{"id":18,"cells":[216,217,202,201,186,185,200]},{"id":19,"cells":[30,15,0]},{"id":20,"cells":[33,48,63,62]},{"id":21,"cells":[14,13,28,29,44,59]},{"id":22,"cells":[193,178,177,192,191,176]},{"id":23,"cells":[38,53,52,67,68,69,54]},{"id":24,"cells":[104,89,88,73,74]},{"id":25,"cells":[165,166,167,168,153,154,155,170]},{"id":26,"cells":[22,21,6,5,4]},{"id":27,"cells":[112,113,114,99,84]},{"id":28,"cells":[50,65,64,49,34,35,36,37]},{"id":29,"cells":[117,132,131,116,115,100,101]}],"blockers":[0,524288,0,369229888,16777216,65536,687996944,277873154,73728,33554437,65568,0,0,65536,33554445,67633154,0,687865872,4096,0,16896,16851200,536912016,2048,0,266240,524290,8390656,10520576,16777232],"metrics":{"count":30,"cells":169,"free":7,"depth":10,"edges":62,"turns":74}}'::jsonb),
(241,'{"arrows":[{"id":0,"cells":[64,49,34]},{"id":1,"cells":[14,29,28,13]},{"id":2,"cells":[10,9,24,39,54,69,68,53]},{"id":3,"cells":[21,36,35,50,51,66,65]},{"id":4,"cells":[119,134,149,148,147,162]},{"id":5,"cells":[203,204,189,190,191,192]},{"id":6,"cells":[156,155,140,139,138]},{"id":7,"cells":[5,20,19,4]},{"id":8,"cells":[208,207,206,221,222,223]},{"id":9,"cells":[88,73,74,59,44]},{"id":10,"cells":[124,123,108,109,94,79]},{"id":11,"cells":[52,67,82,97,98,83,84]},{"id":12,"cells":[209,194,179,164,163,178]},{"id":13,"cells":[102,87,72,71,56]},{"id":14,"cells":[142,157,172,171,170,169,184,185]},{"id":15,"cells":[196,195,180,165,166,167,152,151]},{"id":16,"cells":[219,218,217,202,201,216,215]},{"id":17,"cells":[45,30,15,0,1,16,17]},{"id":18,"cells":[22,37,38,23]},{"id":19,"cells":[127,128,113,114,129,130,145,146]},{"id":20,"cells":[80,95,110,125,126,141]},{"id":21,"cells":[186,187,188,173,174]},{"id":22,"cells":[48,63,78,93]},{"id":23,"cells":[25,26,11,12]},{"id":24,"cells":[62,77,92,107,122,137,136]},{"id":25,"cells":[132,117,118,103,104,89]},{"id":26,"cells":[160,159,144,143,158]},{"id":27,"cells":[120,105,106,91,76,61,60]},{"id":28,"cells":[58,57,42,41,40]},{"id":29,"cells":[210,211,212,213,198,197]}],"blockers":[128,0,262144,155189249,288,4096,16777216,0,0,2,129,33563136,256,276824064,2101280,0,536870912,8650894,0,16,2179136,4096,536872000,2,0,514,2162720,0,393229,32768],"metrics":{"count":30,"cells":175,"free":7,"depth":9,"edges":50,"turns":75}}'::jsonb),
(242,'{"arrows":[{"id":0,"cells":[24,39,40,41]},{"id":1,"cells":[13,12,11,10,25,26]},{"id":2,"cells":[4,5,20,21,22,7,8]},{"id":3,"cells":[88,87,86,101,100,99,114,115]},{"id":4,"cells":[89,74,73,58,59]},{"id":5,"cells":[91,92,93,108,123,138,139,124]},{"id":6,"cells":[35,36,51,52,37]},{"id":7,"cells":[151,136,135,150]},{"id":8,"cells":[60,61,62,77,76]},{"id":9,"cells":[181,166,165,180]},{"id":10,"cells":[109,110,111,112,113,128,129]},{"id":11,"cells":[70,69,84,85]},{"id":12,"cells":[38,53,68,83,98,97]},{"id":13,"cells":[65,80,95,96,81,82,67]},{"id":14,"cells":[27,42,43,28,29,14]},{"id":15,"cells":[104,103,102,117,118]},{"id":16,"cells":[107,106,105,120]},{"id":17,"cells":[94,79,78]},{"id":18,"cells":[132,133,134]},{"id":19,"cells":[71,72,57,56,55,54]},{"id":20,"cells":[157,142,143,144,159,174]},{"id":21,"cells":[196,197,182,183,184,169,168]},{"id":22,"cells":[217,216,215,214,199]},{"id":23,"cells":[163,148,147,146,131,130,145,160]},{"id":24,"cells":[207,206,205,190,189,188,203]},{"id":25,"cells":[154,153,152,137,122]},{"id":26,"cells":[63,48,49,34,33,32,17,18]},{"id":27,"cells":[3,2,1,16,15,0]},{"id":28,"cells":[45,30,31,46]},{"id":29,"cells":[179,194,209,224,223,222]}],"blockers":[16384,16384,16386,32768,0,67240964,4,512,0,0,8650752,24,139296,68,0,0,640,256,0,335548480,16777216,512,102892580,16777216,0,201392416,16391,0,2163616,4194304],"metrics":{"count":30,"cells":169,"free":8,"depth":8,"edges":53,"turns":71}}'::jsonb),
(243,'{"arrows":[{"id":0,"cells":[224,223,208,209,194]},{"id":1,"cells":[150,165,180,195]},{"id":2,"cells":[221,206,205,190,191,192,207]},{"id":3,"cells":[162,161,160,159,158,173,188]},{"id":4,"cells":[133,118,119,104,103,102,117]},{"id":5,"cells":[132,131,130,145,144,143,142,157]},{"id":6,"cells":[156,171,170,185,200]},{"id":7,"cells":[28,43,42,27]},{"id":8,"cells":[217,202,203,218]},{"id":9,"cells":[82,97,98,113,112,127,126,111]},{"id":10,"cells":[198,213,212,197,182,167,166]},{"id":11,"cells":[177,176,175,174,189]},{"id":12,"cells":[16,15,30,45,60,75,90,105]},{"id":13,"cells":[163,178,179,164,149,134]},{"id":14,"cells":[63,48,49,34,33,18]},{"id":15,"cells":[21,36,35,50,65,80,79,64]},{"id":16,"cells":[6,7,22,37,38]},{"id":17,"cells":[32,17,2,1]},{"id":18,"cells":[121,122,137,138,153,154,169,168]},{"id":19,"cells":[14,29,44,59,74,73,58]},{"id":20,"cells":[96,95,110,109,124,125,140]},{"id":21,"cells":[181,196,211,210]},{"id":22,"cells":[129,114,99,84,69]},{"id":23,"cells":[25,40,39,54,55]},{"id":24,"cells":[120,135,136,151]},{"id":25,"cells":[26,41,56,71,72,57]},{"id":26,"cells":[62,61,76,91,92,93,94]},{"id":27,"cells":[88,87,86,101,116,115]},{"id":28,"cells":[5,20,19,4,3]},{"id":29,"cells":[10,9,8,23]}],"blockers":[532496,2097152,0,256,2092,256,0,0,0,1146880,2,0,18874370,524304,268435456,268451840,42467456,0,1026,128,64,0,545259520,34078720,2098176,128,139461136,5247488,131072,66344],"metrics":{"count":30,"cells":176,"free":7,"depth":9,"edges":52,"turns":74}}'::jsonb),
(244,'{"arrows":[{"id":0,"cells":[75,60,61,62,47,46,31]},{"id":1,"cells":[182,197,212,213,198,183]},{"id":2,"cells":[149,164,163,178,193,194]},{"id":3,"cells":[67,82,97,96]},{"id":4,"cells":[10,9,8,7,22,21,6]},{"id":5,"cells":[195,180,181,196,211,210]},{"id":6,"cells":[106,121,120,135,150,165]},{"id":7,"cells":[16,15,0]},{"id":8,"cells":[87,72,57,56,41]},{"id":9,"cells":[24,39,38,37,52,51,36]},{"id":10,"cells":[155,140,139,124,123]},{"id":11,"cells":[117,118,119,134,133]},{"id":12,"cells":[11,26,25,40,55,70,69,54]},{"id":13,"cells":[185,184,199,214,215]},{"id":14,"cells":[92,107,122,137,136,151,166]},{"id":15,"cells":[129,144,145,130,115,100,85]},{"id":16,"cells":[3,4,5,20,19]},{"id":17,"cells":[160,175,176,161,162]},{"id":18,"cells":[156,157,172,173,174,159]},{"id":19,"cells":[13,28,43,44,59]},{"id":20,"cells":[95,80,79,78]},{"id":21,"cells":[32,33,18,17,2,1]},{"id":22,"cells":[74,89,104,103,102,101,86,71]},{"id":23,"cells":[125,110,109,108]},{"id":24,"cells":[218,219,204,205,190,191,192,177]},{"id":25,"cells":[53,68,83,98,113,112,127]},{"id":26,"cells":[132,131,146,147,148]},{"id":27,"cells":[167,168,169,170,171,186,187,202]},{"id":28,"cells":[209,208,207,206]},{"id":29,"cells":[220,221,222]}],"blockers":[2097280,145818624,0,1064960,0,0,32,0,4096,16,16448,109102144,528,553648128,32,4112,2097280,4,37392,272631812,1,128,4352,16448,71436544,134479872,4,0,151003170,0],"metrics":{"count":30,"cells":172,"free":6,"depth":11,"edges":59,"turns":70}}'::jsonb),
(245,'{"arrows":[{"id":0,"cells":[42,43,28,29]},{"id":1,"cells":[221,220,219,204,205,190,191]},{"id":2,"cells":[208,209,224]},{"id":3,"cells":[213,214,215,200,185,186]},{"id":4,"cells":[46,31,16,1,0,15,30,45]},{"id":5,"cells":[71,72,87,88]},{"id":6,"cells":[159,174,189,188,203]},{"id":7,"cells":[218,217,202,201,216]},{"id":8,"cells":[14,13,12,11,26,27]},{"id":9,"cells":[52,67,82,83,84]},{"id":10,"cells":[74,73,58,57,56]},{"id":11,"cells":[35,34,19,20,21,6,7]},{"id":12,"cells":[63,48,33,32,17,2,3,4]},{"id":13,"cells":[180,181,182,183,198]},{"id":14,"cells":[81,96,111,112,97,98]},{"id":15,"cells":[137,138,123,108,107]},{"id":16,"cells":[41,40,39,54,55,70,85,86]},{"id":17,"cells":[104,119,134,149,148,133]},{"id":18,"cells":[47,62,61]},{"id":19,"cells":[173,158,157,156,155]},{"id":20,"cells":[105,90,91,92,77,76]},{"id":21,"cells":[109,94,79,64,49,50,65,80]},{"id":22,"cells":[193,192,207,222,223]},{"id":23,"cells":[36,37,22,23,8,9,10]},{"id":24,"cells":[153,152,151]},{"id":25,"cells":[194,179,178,177,162,161]},{"id":26,"cells":[167,168,169,154,139,140,125,124]},{"id":27,"cells":[170,171,172,187]},{"id":28,"cells":[113,128,129,144,143,142,127]},{"id":29,"cells":[210,211,212,197,196]}],"blockers":[0,37748736,0,171966530,537927680,0,128,0,1,65568,2429456,8388864,8390912,8,131072,1048576,32,1313,0,83886080,0,201850888,4,256,0,84410432,32768,128,8407552,0],"metrics":{"count":30,"cells":170,"free":8,"depth":13,"edges":51,"turns":69}}'::jsonb),
(246,'{"arrows":[{"id":0,"cells":[195,180,165,150,135,120,105,106]},{"id":1,"cells":[91,76,77,62,61,60]},{"id":2,"cells":[51,50,49,34]},{"id":3,"cells":[177,176,191,206,221,220,219,218]},{"id":4,"cells":[6,5,20,21]},{"id":5,"cells":[172,171,186,201,216]},{"id":6,"cells":[149,134,119,104,89,74,73,88]},{"id":7,"cells":[101,86,71,72,57,58,59,44]},{"id":8,"cells":[63,64,79,78,93,92]},{"id":9,"cells":[1,2,3,4,19,18]},{"id":10,"cells":[39,38,37,36,35]},{"id":11,"cells":[66,65,80,81,96,111]},{"id":12,"cells":[156,141,142,127,128,143,144,129]},{"id":13,"cells":[222,223,224]},{"id":14,"cells":[208,207,192,193]},{"id":15,"cells":[158,173,188,187,202]},{"id":16,"cells":[42,41,26,27,12,11,10,25]},{"id":17,"cells":[203,204,189,174,175]},{"id":18,"cells":[178,163,164,179,194]},{"id":19,"cells":[48,33,32,17,16]},{"id":20,"cells":[113,112,97,82,67,52,53]},{"id":21,"cells":[43,28,29]},{"id":22,"cells":[107,108,123,124,109,110,95,94]},{"id":23,"cells":[198,213,212,211]},{"id":24,"cells":[100,85,84,69,54,55,56]},{"id":25,"cells":[159,160,161,146,131,116,117]},{"id":26,"cells":[185,200,215,214]},{"id":27,"cells":[162,147,132,133,148]},{"id":28,"cells":[170,155,154,153,138,139,140,125]},{"id":29,"cells":[30,31,46,47]}],"blockers":[38799424,0,512,75497504,2162688,0,134504448,2097152,2,524288,537395204,4128,16778240,0,262144,0,50462728,262152,8192,0,16777344,0,258,0,128,64,8388608,286720,4197396,18350212],"metrics":{"count":30,"cells":174,"free":7,"depth":9,"edges":53,"turns":71}}'::jsonb),
(247,'{"arrows":[{"id":0,"cells":[135,150,165,180]},{"id":1,"cells":[177,178,193,194,209]},{"id":2,"cells":[87,88,89,74,59]},{"id":3,"cells":[37,52,67,66]},{"id":4,"cells":[82,83,68,53,38,39]},{"id":5,"cells":[11,12,13]},{"id":6,"cells":[132,133,134,119,104]},{"id":7,"cells":[28,29,14]},{"id":8,"cells":[103,118,117,116,115,130,131]},{"id":9,"cells":[18,3,2,17,32,31,16]},{"id":10,"cells":[105,120,121,122,137,136,151]},{"id":11,"cells":[35,20,21,6,7,8,23]},{"id":12,"cells":[143,158,173,172]},{"id":13,"cells":[162,147,146,145,144]},{"id":14,"cells":[222,221,220,205,204,219]},{"id":15,"cells":[69,84,85,100]},{"id":16,"cells":[218,217,216,215,200,199]},{"id":17,"cells":[78,77,62,61]},{"id":18,"cells":[15,30,45,46,47,48]},{"id":19,"cells":[127,142,141,156,155,170,169]},{"id":20,"cells":[175,160,161,176]},{"id":21,"cells":[111,96,81,80,65,64]},{"id":22,"cells":[73,72,57,58,43]},{"id":23,"cells":[185,186,201,202,203,188,189,190]},{"id":24,"cells":[5,4,19,34,33]},{"id":25,"cells":[42,27,26,25,24,9,10]},{"id":26,"cells":[181,196,197,198,213,212]},{"id":27,"cells":[138,123,108,107,106,91,76]},{"id":28,"cells":[113,98,99,114,129]},{"id":29,"cells":[192,191,206,207,208,223,224]}],"blockers":[0,536870912,128,2228224,37748736,128,132,0,64,0,67108864,276893712,524289,134747137,0,9462016,67108864,0,4194332,1,536887296,131072,160,536870914,262656,160,0,393728,8413184,0],"metrics":{"count":30,"cells":165,"free":7,"depth":9,"edges":51,"turns":69}}'::jsonb),
(248,'{"arrows":[{"id":0,"cells":[206,205,220,221,222,223]},{"id":1,"cells":[31,32,17,16,1]},{"id":2,"cells":[44,43,42,57,72,87]},{"id":3,"cells":[141,142,143,128,127,112,97,96]},{"id":4,"cells":[116,101,86,71,70,55]},{"id":5,"cells":[74,89,88,103,102,117]},{"id":6,"cells":[20,5,4,3,2]},{"id":7,"cells":[151,136,121,120]},{"id":8,"cells":[177,176,161,160,145]},{"id":9,"cells":[202,187,186,185]},{"id":10,"cells":[0,15,30,45,60,61,46]},{"id":11,"cells":[170,155,140,139,154]},{"id":12,"cells":[208,209,224]},{"id":13,"cells":[213,212,197,196,181,180,165,166]},{"id":14,"cells":[159,158,157,156,171,172,173,188]},{"id":15,"cells":[215,214,199,184,183,182,167]},{"id":16,"cells":[56,41,26,25,10,11]},{"id":17,"cells":[62,63,48,33,18]},{"id":18,"cells":[207,192,193,178,179,194]},{"id":19,"cells":[137,138,123,122]},{"id":20,"cells":[34,49,64,79,94,95,80,81]},{"id":21,"cells":[53,38,23]},{"id":22,"cells":[28,27,12,13]},{"id":23,"cells":[91,106,107,108,93,78]},{"id":24,"cells":[98,83,84,85,100,115,130,131]},{"id":25,"cells":[109,110,111,126,125,124]},{"id":26,"cells":[164,149,134,119,118,133]},{"id":27,"cells":[219,204,203,218]},{"id":28,"cells":[82,67,68,69,54,39]},{"id":29,"cells":[7,22,21,36,37,52]}],"blockers":[4096,0,262433,9437184,65536,262401,1026,0,16842768,40960,2,32768,0,313600,134217728,9044034,4194304,64,4096,128,285212724,0,0,131136,67108864,524416,266241,0,0,268452360],"metrics":{"count":30,"cells":171,"free":7,"depth":10,"edges":52,"turns":71}}'::jsonb),
(249,'{"arrows":[{"id":0,"cells":[0,1,2,3,18,17]},{"id":1,"cells":[131,132,147,162,163]},{"id":2,"cells":[11,12,13]},{"id":3,"cells":[222,207,192,191,176,175,160,161]},{"id":4,"cells":[6,5,20,19,34,33,32]},{"id":5,"cells":[43,42,41,26,27]},{"id":6,"cells":[118,103,88,87,72,73]},{"id":7,"cells":[218,217,216,201,200,215]},{"id":8,"cells":[199,198,213,212,197]},{"id":9,"cells":[57,58,59,44,29]},{"id":10,"cells":[164,149,134,119]},{"id":11,"cells":[36,37,38,39,40]},{"id":12,"cells":[158,173,172,171,170,155]},{"id":13,"cells":[206,205,190,189,204,219,220]},{"id":14,"cells":[138,153,152,151,150,135]},{"id":15,"cells":[140,141,142,127,126,125]},{"id":16,"cells":[102,101,100,85,70]},{"id":17,"cells":[76,91,106,105,90]},{"id":18,"cells":[21,22,7,8,23,24,9,10]},{"id":19,"cells":[71,56,55,54,69,68]},{"id":20,"cells":[203,202,187,186,185,184,183,182]},{"id":21,"cells":[154,169,168,167,166,181,196]},{"id":22,"cells":[60,61,46,45,30,31,16,15]},{"id":23,"cells":[107,122,121,120]},{"id":24,"cells":[112,111,96,95,94,79]},{"id":25,"cells":[78,93,108,109,124,123]},{"id":26,"cells":[62,63,48,49,64,65,50,35]},{"id":27,"cells":[53,52,51,66]},{"id":28,"cells":[179,194,209,208]},{"id":29,"cells":[165,180,195]}],"blockers":[4194304,1024,0,1026,4194304,512,0,0,78659601,0,512,544,83918864,8,12713985,41943040,788480,4194305,4,205520896,538968064,0,0,0,67108880,8388608,16,17862784,540025224,0],"metrics":{"count":30,"cells":172,"free":8,"depth":8,"edges":54,"turns":71}}'::jsonb),
(250,'{"arrows":[{"id":0,"cells":[119,104,89,74,59]},{"id":1,"cells":[165,166,151,150,135,120,121]},{"id":2,"cells":[32,17,18,19,4,3]},{"id":3,"cells":[36,21,20,5]},{"id":4,"cells":[110,111,96,97,82,67,52]},{"id":5,"cells":[224,223,222,221,206,207]},{"id":6,"cells":[144,129,114,113,98,83,84,69]},{"id":7,"cells":[211,212,197,198,199,184]},{"id":8,"cells":[177,192,193,194]},{"id":9,"cells":[160,175,176,161,162]},{"id":10,"cells":[205,220,219,218,217,216]},{"id":11,"cells":[80,95,94,79,78]},{"id":12,"cells":[148,163,178,179,164,149,134]},{"id":13,"cells":[56,41,42,27,12,13,28,29]},{"id":14,"cells":[171,170,185,200,215,214,213]},{"id":15,"cells":[43,58,73,88,103,102,101,116]},{"id":16,"cells":[105,106,107,122,137,138]},{"id":17,"cells":[22,37,38,23,24,39,40,25]},{"id":18,"cells":[124,109,108,93,92,91]},{"id":19,"cells":[158,159,174,189,190]},{"id":20,"cells":[7,8,9,10,11,26]},{"id":21,"cells":[180,195,210]},{"id":22,"cells":[143,142,157,156,155,154,139]},{"id":23,"cells":[76,75,60,61,62,63,48]},{"id":24,"cells":[15,30,45,46]},{"id":25,"cells":[188,173,172,187,186]},{"id":26,"cells":[196,181,182,167,168,153,152]},{"id":27,"cells":[31,16,1]},{"id":28,"cells":[132,133,118,117]},{"id":29,"cells":[35,50,51,66,65,64,49]}],"blockers":[8192,268767296,134217728,0,1179648,0,1179648,541329412,0,4096,2113664,8388608,8193,0,2097280,544,4198464,1048576,0,256,41504,0,537135108,4,545300497,69222528,2,0,360528,4],"metrics":{"count":30,"cells":177,"free":7,"depth":13,"edges":58,"turns":75}}'::jsonb),
(251,'{"arrows":[{"id":0,"cells":[170,155,140,125,124,139]},{"id":1,"cells":[167,168,153,138,123,122]},{"id":2,"cells":[6,5,4,3,2]},{"id":3,"cells":[83,98,99,84,69]},{"id":4,"cells":[175,160,145,146,147,148]},{"id":5,"cells":[166,151,150,165]},{"id":6,"cells":[154,169,184,183,182,197]},{"id":7,"cells":[91,92,77,76]},{"id":8,"cells":[39,24,25,10]},{"id":9,"cells":[90,75,60,45,30]},{"id":10,"cells":[174,159,144,143,128,127]},{"id":11,"cells":[133,118,103,104,89,74,73,58]},{"id":12,"cells":[32,17,18,19,20]},{"id":13,"cells":[181,196,195,210,211]},{"id":14,"cells":[97,112,113,114,115,130,131,132]},{"id":15,"cells":[0,1,16,15]},{"id":16,"cells":[141,126,111,96,95,94,79,78]},{"id":17,"cells":[217,216,215,214,199,198,213]},{"id":18,"cells":[67,68,53,54,55,40]},{"id":19,"cells":[224,209,194,193,208]},{"id":20,"cells":[100,85,70,71,86,101,116,117]},{"id":21,"cells":[186,171,172,157,158,173]},{"id":22,"cells":[161,162,163]},{"id":23,"cells":[38,37,36,21,22,23,8,7]},{"id":24,"cells":[152,137,136,135,120,105]},{"id":25,"cells":[218,203,188,187,202]},{"id":26,"cells":[189,190,205,206,191,192,177,176]},{"id":27,"cells":[121,106,107,108,109]},{"id":28,"cells":[59,44,43,28]},{"id":29,"cells":[12,27,26,41,56]}],"blockers":[131136,150994944,32768,262400,0,8192,0,512,0,32768,151060483,268435456,813695232,34209792,2048,0,640,0,256,0,2048,33554432,0,32772,33280,131072,2098291,1132544,0,72368144],"metrics":{"count":30,"cells":171,"free":8,"depth":10,"edges":50,"turns":68}}'::jsonb),
(252,'{"arrows":[{"id":0,"cells":[219,220,221,222,207,208]},{"id":1,"cells":[81,66,67,52,51,50]},{"id":2,"cells":[178,177,176,191,206]},{"id":3,"cells":[145,130,131,116,117]},{"id":4,"cells":[141,142,143,158,159,160]},{"id":5,"cells":[127,126,125,140,139,154,153,152]},{"id":6,"cells":[121,136,137,138,123,124]},{"id":7,"cells":[151,166,181,182,183,198]},{"id":8,"cells":[115,100,101,102,103,88,89,104]},{"id":9,"cells":[190,189,174,173,172,157,156,171]},{"id":10,"cells":[134,149,148,133,118,119]},{"id":11,"cells":[65,64,79,94,109,108,107,122]},{"id":12,"cells":[68,69,84,83,82,97,96,95]},{"id":13,"cells":[114,99,98,113,128,129]},{"id":14,"cells":[75,76,77,78]},{"id":15,"cells":[155,170,185]},{"id":16,"cells":[47,62,61,60,45,30]},{"id":17,"cells":[192,193,194,209]},{"id":18,"cells":[11,26,25,10,9,8,23]},{"id":19,"cells":[197,212,213,214,199,200,215]},{"id":20,"cells":[85,70,55,40,41,42,57]},{"id":21,"cells":[86,87,72,73,58]},{"id":22,"cells":[167,168,169,184]},{"id":23,"cells":[46,31,16,15,0]},{"id":24,"cells":[179,164,163,162,161,146,147]},{"id":25,"cells":[13,12,27,28,43,44,29]},{"id":26,"cells":[211,210,195,180,165]},{"id":27,"cells":[218,217,216,201,202]},{"id":28,"cells":[17,32,33,18,3,4,5,6]},{"id":29,"cells":[186,187,188,203,204,205]}],"blockers":[131072,8454144,1,1024,16777216,128,9256,524288,16909312,671088640,0,4718816,2048,1032,3152130,524288,8388608,0,671101456,0,19005709,33554432,524288,0,1024,0,8470528,537001989,33816576,131077],"metrics":{"count":30,"cells":182,"free":5,"depth":8,"edges":61,"turns":77}}'::jsonb),
(253,'{"arrows":[{"id":0,"cells":[168,167,152,137,136,135,120]},{"id":1,"cells":[14,13,12]},{"id":2,"cells":[183,198,213,212]},{"id":3,"cells":[101,100,115,130,131]},{"id":4,"cells":[139,138,153,154]},{"id":5,"cells":[223,224,209,194,193]},{"id":6,"cells":[134,119,118,133,132,147,148]},{"id":7,"cells":[48,33,18,3,2,17]},{"id":8,"cells":[217,216,215,200,185,170,155,140]},{"id":9,"cells":[58,43,44,29]},{"id":10,"cells":[99,114,113,128,127,112]},{"id":11,"cells":[116,117,102,103,104,89,74,59]},{"id":12,"cells":[6,5,20,19]},{"id":13,"cells":[107,92,91,90,75,76,61,60]},{"id":14,"cells":[56,57,42,27,26,25,10]},{"id":15,"cells":[110,95,80,65]},{"id":16,"cells":[94,93,78,77]},{"id":17,"cells":[22,21,36,37,52,53,38]},{"id":18,"cells":[178,179,164,163,162,177]},{"id":19,"cells":[166,181,196,195,180,165,150,151]},{"id":20,"cells":[201,186,187,188,189,204]},{"id":21,"cells":[190,191,176,175,174,173]},{"id":22,"cells":[51,50,35,34]},{"id":23,"cells":[123,124,125,126,141,156,157]},{"id":24,"cells":[69,68,83,98,97,82]},{"id":25,"cells":[32,31,16,1,0]},{"id":26,"cells":[84,85,86,71]},{"id":27,"cells":[47,46,45,30]},{"id":28,"cells":[160,159,158,143,144,129]},{"id":29,"cells":[24,39,54,55,40]}],"blockers":[167780352,33575040,0,64,277086464,3670276,0,167845893,12619776,2,16908288,514,33554560,0,0,4198400,8192,0,0,277086481,0,524545,167772288,268697600,131072,0,16384,33554432,620758016,16384],"metrics":{"count":30,"cells":168,"free":8,"depth":11,"edges":59,"turns":70}}'::jsonb),
(254,'{"arrows":[{"id":0,"cells":[7,6,21,36,35]},{"id":1,"cells":[88,89,104,119]},{"id":2,"cells":[78,63,64,49,48,47,46]},{"id":3,"cells":[148,147,146,145,144,143,158]},{"id":4,"cells":[200,185,184,199]},{"id":5,"cells":[81,82,97,96,111,110,95]},{"id":6,"cells":[186,171,172,157,156,155,170]},{"id":7,"cells":[103,102,87,72,57,42,43,28]},{"id":8,"cells":[129,130,131,132,133]},{"id":9,"cells":[177,178,179,194]},{"id":10,"cells":[219,220,221,222,223]},{"id":11,"cells":[162,163,164]},{"id":12,"cells":[193,192,191,176,175,160,161]},{"id":13,"cells":[92,91,76,75,90,105]},{"id":14,"cells":[207,208,209,224]},{"id":15,"cells":[29,44,59,58,73]},{"id":16,"cells":[5,4,3,2,1,0,15,16]},{"id":17,"cells":[169,154,139,140,141,126]},{"id":18,"cells":[188,189,204,205,206]},{"id":19,"cells":[101,116,115,114,113,112,127,128]},{"id":20,"cells":[10,11,12,27,26,41,40,39]},{"id":21,"cells":[65,80,79,94,93,108,107,106]},{"id":22,"cells":[180,181,196,195]},{"id":23,"cells":[182,167,152,137,122,121,120]},{"id":24,"cells":[22,37,38,23]},{"id":25,"cells":[210,211,212,213,198,197]},{"id":26,"cells":[18,19,34,33,32,31,30,45]},{"id":27,"cells":[71,86,85,84,83,98,99,100]},{"id":28,"cells":[183,168,153,138,123,124,109]},{"id":29,"cells":[136,135,150,165]}],"blockers":[67108864,18944,67108864,262144,0,2162689,16,0,0,16384,16384,0,2048,583008256,0,24458,84967553,33,16384,256,83886081,8192,0,0,0,4194304,583016448,524418,69271556,37748736],"metrics":{"count":30,"cells":179,"free":8,"depth":10,"edges":55,"turns":66}}'::jsonb),
(255,'{"arrows":[{"id":0,"cells":[27,28,13]},{"id":1,"cells":[134,149,164,179]},{"id":2,"cells":[138,153,152,167,166,165,180]},{"id":3,"cells":[174,175,160,145,130,131]},{"id":4,"cells":[193,194,209]},{"id":5,"cells":[141,156,155,154,139]},{"id":6,"cells":[93,78,79,64]},{"id":7,"cells":[9,24,39,38,37]},{"id":8,"cells":[137,136,151,150]},{"id":9,"cells":[6,21,20,19,34,49,48,33]},{"id":10,"cells":[71,86,101,100,115,116]},{"id":11,"cells":[94,95,110,109,124,123]},{"id":12,"cells":[87,102,117,118]},{"id":13,"cells":[40,25,10,11,12]},{"id":14,"cells":[210,211,196,195]},{"id":15,"cells":[203,188,187,186,185,184,169,170]},{"id":16,"cells":[32,17,2,1,0,15]},{"id":17,"cells":[208,207,206,221,222]},{"id":18,"cells":[159,158,143,142,157]},{"id":19,"cells":[26,41,42,43]},{"id":20,"cells":[81,82,97,96,111,126,125,140]},{"id":21,"cells":[202,201,200,215,214]},{"id":22,"cells":[192,177,178,163,162,161,176,191]},{"id":23,"cells":[45,46,61,76,91,92]},{"id":24,"cells":[146,147,132,133,148]},{"id":25,"cells":[213,212,197,198,183,182,181]},{"id":26,"cells":[190,205,220,219,204,189]},{"id":27,"cells":[68,69,70,85,84,83,98,99]},{"id":28,"cells":[119,104,103,88,73,72,57]},{"id":29,"cells":[108,107,122,121]}],"blockers":[0,16,16384,16777218,0,2624,512,66048,0,0,268439552,536870912,268435456,1,0,4194314,8405252,0,2129920,0,2129952,33570816,131072,403708992,4325392,4,134480008,268440576,532481,0],"metrics":{"count":30,"cells":166,"free":8,"depth":10,"edges":51,"turns":73}}'::jsonb),
(256,'{"arrows":[{"id":0,"cells":[175,160,145,130,131,116]},{"id":1,"cells":[178,163,148,149,164,179,194]},{"id":2,"cells":[20,19,4,3,2,1]},{"id":3,"cells":[75,60,45,30,15]},{"id":4,"cells":[177,162,147,146,161,176,191]},{"id":5,"cells":[155,156,157,172,173,174]},{"id":6,"cells":[84,85,100,101]},{"id":7,"cells":[207,206,221,220,205,190,189,188]},{"id":8,"cells":[151,136,137,138,123,122,121]},{"id":9,"cells":[128,129,144,159,158,143,142]},{"id":10,"cells":[77,76,61]},{"id":11,"cells":[18,33,48,47,32]},{"id":12,"cells":[169,168,183,182,197,196,211]},{"id":13,"cells":[56,41,40,25]},{"id":14,"cells":[13,14,29,28,43,42,27]},{"id":15,"cells":[82,81,80,65,64]},{"id":16,"cells":[95,96,97,98,99]},{"id":17,"cells":[171,170,185,184,199,198]},{"id":18,"cells":[79,78,63,62]},{"id":19,"cells":[104,119,118,103,102,87,88,73]},{"id":20,"cells":[8,7,22,37]},{"id":21,"cells":[216,215,214,213,212]},{"id":22,"cells":[86,71,72,57,58,59,44]},{"id":23,"cells":[224,209,208,223,222]},{"id":24,"cells":[135,150,165,166]},{"id":25,"cells":[112,111,110,109,94,93,92,107]},{"id":26,"cells":[23,38,39,24]},{"id":27,"cells":[90,91,106,105]},{"id":28,"cells":[204,203,218,217,202,187,186]},{"id":29,"cells":[50,35,36,51,52,67,66]}],"blockers":[4202560,8388608,0,0,128,19,524288,268570624,0,16777472,4,4,0,0,0,263176,524352,4096,1032,4210688,838959648,4096,16384,270536832,135219,2101504,0,0,135168,295944],"metrics":{"count":30,"cells":172,"free":8,"depth":10,"edges":54,"turns":77}}'::jsonb);
create or replace function private.make_arrow_cube_face(p_count integer) returns jsonb language plpgsql volatile set search_path='' as $$
declare p jsonb;arrows jsonb:='[]';cells jsonb;a jsonb;c integer;x integer;y integer;t integer;i integer;turns integer:=floor(random()*4)::integer;flipped boolean:=random()<.5;
begin
 if p_count<>30 then raise exception 'Invalid face size';end if;
 select pattern into p from private.arrow_cube_face_pool order by random() limit 1;if p is null then raise exception 'Cube face pool is empty';end if;
 for a in select value from jsonb_array_elements(p->'arrows') loop
  cells:='[]';
  for c in select value::integer from jsonb_array_elements_text(a->'cells') loop
   x:=c%15;y:=c/15;if flipped then x:=14-x;end if;
   for i in 1..turns loop t:=x;x:=14-y;y:=t;end loop;
   cells:=cells||to_jsonb(y*15+x);
  end loop;
  arrows:=arrows||jsonb_build_array(a||jsonb_build_object('cells',cells));
 end loop;
 return jsonb_build_object('board',jsonb_build_object('version',1,'width',15,'height',15,'arrows',arrows),'blockers',p->'blockers','metrics',p->'metrics');
end;$$;
revoke all on function private.make_arrow_cube_face(integer) from public,anon,authenticated,service_role;
notify pgrst,'reload schema';
commit;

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
