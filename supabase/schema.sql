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
