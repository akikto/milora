BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(5);
-- These tests check other rules; two-factor login is tested in 10_verification_kyc_deletion_mfa.
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
INSERT INTO auth.users(id, email) VALUES
  ('00000000-0000-0000-0000-000000000001', 'boss@x.test'), ('00000000-0000-0000-0000-000000000002', 'helper@x.test');
INSERT INTO public.user_roles(user_id, role) VALUES ('00000000-0000-0000-0000-000000000001', 'super_admin');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000002"}';
SELECT throws_ok($$ SELECT public.admin_set_role('helper@x.test', 'super_admin') $$, '42501', NULL, 'member cannot give roles');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT lives_ok($$ SELECT public.admin_set_role('Helper@x.test ', 'reviewer_admin') $$, 'super admin gives a role');
SELECT is((SELECT count(*)::int FROM public.admin_list_staff()), 2, 'staff list shows both');
SELECT throws_ok($$ SELECT public.admin_set_role('boss@x.test', 'member') $$, '42501', NULL, 'cannot remove own role');
SELECT lives_ok($$ SELECT public.admin_set_role('helper@x.test', 'member') $$, 'role removed');
SELECT * FROM finish();
ROLLBACK;
