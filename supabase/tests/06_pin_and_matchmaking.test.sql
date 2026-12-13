BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(8);
-- These tests check other rules; two-factor login is tested in 10_verification_kyc_deletion_mfa.
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
INSERT INTO auth.users(id) SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid FROM generate_series(1,3) n;
INSERT INTO public.user_roles(user_id, role) VALUES ('00000000-0000-0000-0000-000000000003', 'matchmaker_admin');
INSERT INTO public.profiles(id, display_name, gender, age_years, status, district, city_town)
SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid, 'P' || n,
  (CASE WHEN n = 1 THEN 'male' ELSE 'female' END)::public.gender_type, 25, 'approved', 'Nadia', 'Kalyani'
FROM generate_series(1,2) n;
INSERT INTO public.profile_addresses(profile_id, district, city_town, pin_code, full_address)
VALUES ('00000000-0000-0000-0000-000000000002', 'Nadia', 'Kalyani', '741235', 'x');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT is((SELECT count(*)::int FROM public.profile_ids_by_pin('741235')), 1, 'PIN search finds the profile');
SELECT lives_ok($$ SELECT public.send_contact_request('00000000-0000-0000-0000-000000000002', 'call', current_date + 1, '17:00') $$, 'request sent');
SELECT throws_ok($$ SELECT public.admin_request_action(id, version, 'requester_yes') FROM public.contact_requests $$, '42501', NULL, 'member cannot act');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003"}';
SELECT throws_like($$ SELECT public.admin_request_action(id, version, 'reconfirmed') FROM public.contact_requests $$, 'invalid_step%', 'cannot skip consent');
SELECT lives_ok($$ SELECT public.admin_request_action(id, version, 'requester_yes', 'ok') FROM public.contact_requests $$, 'requester consent');
SELECT lives_ok($$ SELECT public.admin_request_action(id, version, 'ask_second') FROM public.contact_requests $$, 'ask second party');
SELECT lives_ok($$ SELECT public.admin_request_action(id, version, 'second_yes') FROM public.contact_requests $$, 'second consent');
SELECT lives_ok($$ SELECT public.admin_request_action(id, version, 'reconfirmed') FROM public.contact_requests $$, 'mutual consent');
SELECT * FROM finish();
ROLLBACK;
