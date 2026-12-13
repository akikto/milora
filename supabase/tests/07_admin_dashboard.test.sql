BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(12);
-- These tests check other rules; two-factor login is tested in 10_verification_kyc_deletion_mfa.
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
INSERT INTO auth.users(id) SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid FROM generate_series(1,4) n;
INSERT INTO public.user_roles(user_id, role) VALUES
  ('00000000-0000-0000-0000-000000000003', 'reviewer_admin'),
  ('00000000-0000-0000-0000-000000000004', 'super_admin');
INSERT INTO public.profiles(id, display_name, gender, age_years, status, district, city_town)
SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid, 'Member ' || n,
  (CASE WHEN n = 1 THEN 'male' ELSE 'female' END)::public.gender_type, 25, 'approved', 'Nadia', 'Kalyani'
FROM generate_series(1,2) n;
INSERT INTO public.user_contacts_private(user_id, legal_name, email, phone, dob)
VALUES ('00000000-0000-0000-0000-000000000002', 'Rina Das', 'rina@example.test', '+91 90000 11111', '2000-01-01');
INSERT INTO public.profile_addresses(profile_id, district, city_town, pin_code, full_address)
VALUES ('00000000-0000-0000-0000-000000000002', 'Nadia', 'Kalyani', '741235', 'x');
INSERT INTO public.follow_up_tasks(profile_id, due_at, note)
VALUES ('00000000-0000-0000-0000-000000000002', now() - interval '1 hour', 'Call back');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT throws_ok($$ SELECT public.admin_dashboard_stats() $$, '42501', NULL, 'member cannot read dashboard');
SELECT throws_ok($$ SELECT * FROM public.admin_search_members('name', 'Member') $$, '42501', NULL, 'member cannot search');

SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003"}';
SELECT is((public.admin_dashboard_stats()->>'members_total')::int, 2, 'dashboard counts members');
SELECT is((public.admin_dashboard_stats()->'by_status'->>'approved')::int, 2, 'dashboard counts by status');
SELECT is((public.admin_dashboard_stats()->>'followups_overdue')::int, 1, 'dashboard counts overdue follow-ups');
SELECT throws_like($$ SELECT public.admin_dashboard_stats(current_date, current_date - 3) $$, 'invalid_range%', 'reversed range rejected');
SELECT is((SELECT count(*)::int FROM public.admin_search_members('name', 'Member')), 2, 'reviewer searches by name');
SELECT throws_ok($$ SELECT * FROM public.admin_search_members('phone', '9000011111') $$, '42501', NULL, 'reviewer cannot search by phone');

SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000004"}';
SELECT is((SELECT public_code FROM public.admin_search_members('phone', '90000 11111')),
  (SELECT public_code FROM public.profiles WHERE id = '00000000-0000-0000-0000-000000000002'), 'super admin finds by phone');
SELECT is((SELECT count(*)::int FROM public.admin_pii_access_logs WHERE resource = 'member_search_phone'), 1, 'phone search is logged');
SELECT is((SELECT count(*)::int FROM public.admin_search_members('pin', '741235')), 1, 'super admin finds by PIN');
SELECT throws_like($$ SELECT * FROM public.admin_search_members('pin', '7412') $$, 'invalid_term%', 'short PIN rejected');
SELECT * FROM finish();
ROLLBACK;
