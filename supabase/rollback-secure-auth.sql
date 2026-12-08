-- ================================================================
-- EMERGENCY UNDO for secure-auth-migration.sql
-- Only run this if the new login is broken and you need the OLD app back.
-- WARNING: this re-opens the database to anyone with the public key
-- (the original insecure behaviour). Data rows are not touched.
-- After running it, redeploy the previous index.html / admin-register.html.
-- ================================================================

begin;

do $$
declare r record;
begin
  for r in
    select schemaname, tablename, policyname from pg_policies
    where schemaname = 'public'
      and tablename in ('admins', 'admin_requests', 'app_users',
                        'credits', 'disbursements', 'bills', 'cc_bills',
                        'inflows', 'bank_accounts', 'activity_log', 'user_meta')
  loop
    execute format('drop policy %I on %I.%I', r.policyname, r.schemaname, r.tablename);
  end loop;
end
$$;

grant all on public.admins, public.admin_requests to anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['admins', 'admin_requests', 'app_users',
                           'credits', 'disbursements', 'bills', 'cc_bills',
                           'inflows', 'bank_accounts', 'activity_log', 'user_meta']
  loop
    execute format(
      'create policy "legacy open access" on public.%I for all to anon, authenticated using (true) with check (true)', t);
  end loop;
end
$$;

commit;

-- The Supabase Auth accounts and the profiles table created by the migration
-- are left in place (harmless); they are reused if you run the migration again.
