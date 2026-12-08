-- ================================================================
-- CREDITS TRACKER — SECURITY MIGRATION
-- Run ONCE in: Supabase → SQL Editor → New query → paste all → Run
--
-- What it does
--   * Moves login to Supabase Auth (passwords stored hashed, checked by Supabase)
--   * Existing admins keep their CURRENT username + password
--   * Every other existing username is reserved (locked, cannot log in),
--     its data stays and the super admin can still view it
--   * Locks every table with Row Level Security: the public key alone
--     can no longer read or change anything
--   * Hides the old plaintext password columns from the API
--
-- What it does NOT do
--   * It does not change, move or delete any data row.
--   * It runs in one transaction: if any step fails, nothing is changed.
--
-- Login emails are synthetic: <username>@credits-tracker.vercel.app
-- (no email is ever sent to them).
-- ================================================================

begin;

-- ----------------------------------------------------------------
-- 1. PROFILES — links each Supabase Auth account to a username
-- ----------------------------------------------------------------
create table if not exists public.profiles (
  id       uuid primary key references auth.users (id) on delete cascade,
  username text not null unique
);
alter table public.profiles enable row level security;

create or replace function public.handle_new_auth_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  u text := lower(split_part(new.email, '@', 1));
begin
  if lower(split_part(new.email, '@', 2)) <> 'credits-tracker.vercel.app' then
    raise exception 'Sign-ups must use the app';
  end if;
  if u !~ '^[a-z0-9._-]{2,32}$' then
    raise exception 'Invalid username: %', u;
  end if;
  insert into public.profiles (id, username) values (new.id, u);
  return new;
end
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_auth_user();

-- ----------------------------------------------------------------
-- 2. HELPER FUNCTIONS used by the security rules
-- ----------------------------------------------------------------
create or replace function public.current_username()
returns text
language sql stable security definer
set search_path = public
as $$
  select username from public.profiles where id = auth.uid()
$$;

create or replace function public.current_app_role()
returns text
language sql stable security definer
set search_path = public
as $$
  select coalesce(
    (select role from public.admins
      where lower(username) = public.current_username()
      order by (role = 'super_admin') desc
      limit 1),
    'user')
$$;

create or replace function public.is_super_admin()
returns boolean language sql stable
set search_path = public
as $$ select public.current_app_role() = 'super_admin' $$;

create or replace function public.is_admin()
returns boolean language sql stable
set search_path = public
as $$ select public.current_app_role() in ('admin', 'super_admin') $$;

-- ----------------------------------------------------------------
-- 3. AUTH ACCOUNTS for every existing username
--    admins  -> their current password (hashed with bcrypt)
--    others  -> a random password nobody knows (account is reserved)
-- ----------------------------------------------------------------
create temp table _accounts on commit drop as
with names as (
  select username as n from public.admins
  union select username from public.app_users
  union select user_id  from public.credits
  union select user_id  from public.disbursements
  union select user_id  from public.bills
  union select user_id  from public.cc_bills
  union select user_id  from public.inflows
  union select user_id  from public.bank_accounts
  union select user_id  from public.activity_log
  union select user_id  from public.user_meta
)
select distinct
  lower(n) as username,
  (select a.password from public.admins a
     where lower(a.username) = lower(names.n)
     order by (a.role = 'super_admin') desc
     limit 1) as pw
from names
where n is not null and n <> '';

insert into auth.users (
  instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
  confirmation_token, recovery_token, email_change_token_new, email_change,
  email_change_token_current, phone_change, phone_change_token, reauthentication_token
)
select
  '00000000-0000-0000-0000-000000000000', gen_random_uuid(), 'authenticated', 'authenticated',
  a.username || '@credits-tracker.vercel.app',
  extensions.crypt(
    coalesce(a.pw, encode(extensions.gen_random_bytes(32), 'hex')),
    extensions.gen_salt('bf')),
  now(),
  '{"provider":"email","providers":["email"]}'::jsonb, '{}'::jsonb, now(), now(),
  '', '', '', '', '', '', '', ''
from _accounts a
where not exists (
  select 1 from auth.users u
  where u.email = a.username || '@credits-tracker.vercel.app');

insert into auth.identities (
  id, provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at
)
select
  gen_random_uuid(), u.id::text, u.id,
  jsonb_build_object('sub', u.id::text, 'email', u.email,
                     'email_verified', true, 'phone_verified', false),
  'email', now(), now(), now()
from auth.users u
where u.email like '%@credits-tracker.vercel.app'
  and not exists (
    select 1 from auth.identities i
    where i.user_id = u.id and i.provider = 'email');

-- ----------------------------------------------------------------
-- 4. HIDE THE OLD PLAINTEXT PASSWORD COLUMNS
--    (values are kept in the table, but the API can no longer read them;
--     new rows no longer need a password)
-- ----------------------------------------------------------------
alter table public.admins         alter column password drop not null;
alter table public.admin_requests alter column password drop not null;

revoke all on public.admins         from anon, authenticated;
revoke all on public.admin_requests from anon, authenticated;

grant select (id, username, role, created_at), insert (username, role),
      update (role), delete
  on public.admins to authenticated;

grant select (id, username, status, requested_at, approved_at, approved_by),
      insert (username, status),
      update (status, approved_by, approved_at)
  on public.admin_requests to authenticated;

-- ----------------------------------------------------------------
-- 5. ROW LEVEL SECURITY — remove every old rule, add strict ones
-- ----------------------------------------------------------------
do $$
declare r record;
begin
  for r in
    select schemaname, tablename, policyname from pg_policies
    where schemaname = 'public'
      and tablename in ('admins', 'admin_requests', 'app_users', 'profiles',
                        'credits', 'disbursements', 'bills', 'cc_bills',
                        'inflows', 'bank_accounts', 'activity_log', 'user_meta')
  loop
    execute format('drop policy %I on %I.%I', r.policyname, r.schemaname, r.tablename);
  end loop;
end
$$;

-- Money tables: you see/edit only your own rows; super admin can see/edit all
do $$
declare t text;
begin
  foreach t in array array['credits', 'disbursements', 'bills', 'cc_bills',
                           'inflows', 'bank_accounts', 'activity_log', 'user_meta']
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format($p$
      create policy "own rows or super admin" on public.%I
        for all to authenticated
        using      (user_id = (select public.current_username()) or (select public.is_super_admin()))
        with check (user_id = (select public.current_username()) or (select public.is_super_admin()))
    $p$, t);
  end loop;
end
$$;

-- Profiles: read your own (super admin reads all). Written only by the trigger.
create policy "profiles read" on public.profiles
  for select to authenticated
  using (id = auth.uid() or (select public.is_super_admin()));

-- App users (login stats)
alter table public.app_users enable row level security;
create policy "app_users read" on public.app_users
  for select to authenticated
  using (
    username = (select public.current_username())
    or (select public.is_super_admin())
    or ((select public.is_admin()) and role = 'user'));
create policy "app_users insert own" on public.app_users
  for insert to authenticated
  with check (username = (select public.current_username())
              and role = (select public.current_app_role()));
create policy "app_users update own" on public.app_users
  for update to authenticated
  using      (username = (select public.current_username()))
  with check (username = (select public.current_username())
              and role = (select public.current_app_role()));

-- Admins: read your own row (super admin reads all); only super admin changes it
alter table public.admins enable row level security;
create policy "admins read" on public.admins
  for select to authenticated
  using (lower(username) = (select public.current_username()) or (select public.is_super_admin()));
create policy "admins insert" on public.admins
  for insert to authenticated with check ((select public.is_super_admin()));
create policy "admins update" on public.admins
  for update to authenticated
  using ((select public.is_super_admin())) with check ((select public.is_super_admin()));
create policy "admins delete" on public.admins
  for delete to authenticated using ((select public.is_super_admin()));

-- Admin requests: request for yourself; super admin reviews
alter table public.admin_requests enable row level security;
create policy "admin_requests read" on public.admin_requests
  for select to authenticated
  using (username = (select public.current_username()) or (select public.is_super_admin()));
create policy "admin_requests insert own" on public.admin_requests
  for insert to authenticated
  with check (username = (select public.current_username()) and status = 'pending');
create policy "admin_requests review" on public.admin_requests
  for update to authenticated
  using ((select public.is_super_admin())) with check ((select public.is_super_admin()));

commit;

-- ----------------------------------------------------------------
-- RESULT — who can log in now
-- ----------------------------------------------------------------
select p.username,
       coalesce(a.role, '—') as role,
       case when a.username is not null
            then 'can log in with current password'
            else 'reserved (locked, data kept)' end as login
from public.profiles p
left join public.admins a on lower(a.username) = p.username
order by (a.username is null), p.username;
