BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(4);
-- These tests check other rules; two-factor login is tested in 10_verification_kyc_deletion_mfa.
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
INSERT INTO auth.users(id) VALUES ('11111111-1111-1111-1111-111111111111'), ('22222222-2222-2222-2222-222222222222');
INSERT INTO public.user_roles(user_id, role) VALUES ('22222222-2222-2222-2222-222222222222', 'super_admin');
INSERT INTO public.profiles(id, display_name, gender, age_years, district, city_town)
VALUES ('11111111-1111-1111-1111-111111111111', 'Member', 'female', 25, 'Nadia', 'Kalyani');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"11111111-1111-1111-1111-111111111111"}';
SELECT throws_ok($$ SELECT public.admin_set_plan('11111111-1111-1111-1111-111111111111', 'vip', 'x') $$, '42501', NULL, 'member cannot activate a plan');
SET LOCAL "request.jwt.claims" TO '{"sub":"22222222-2222-2222-2222-222222222222"}';
SELECT throws_ok($$ SELECT public.admin_set_plan('11111111-1111-1111-1111-111111111111', 'premium', ' ') $$, 'P0001', NULL, 'payment reference is required');
SELECT lives_ok($$ SELECT public.admin_set_plan('11111111-1111-1111-1111-111111111111', 'premium', 'TXN1') $$, 'super admin activates a plan');
SELECT is((SELECT count(*)::int FROM public.subscriptions WHERE status = 'active' AND tier = 'premium'), 1, 'one active subscription');
SELECT * FROM finish();
ROLLBACK;
