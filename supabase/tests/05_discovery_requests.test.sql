BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(7);
-- These tests check other rules; two-factor login is tested in 10_verification_kyc_deletion_mfa.
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
INSERT INTO auth.users(id) SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid FROM generate_series(1,5) n;
INSERT INTO public.profiles(id, display_name, gender, age_years, status, district, city_town)
SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid, 'P' || n,
  (CASE WHEN n = 1 THEN 'male' ELSE 'female' END)::public.gender_type, 25,
  (CASE WHEN n = 5 THEN 'submitted_for_review' ELSE 'approved' END)::public.account_status, 'Nadia', 'Kalyani'
FROM generate_series(1,5) n;
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000005"}';
SELECT is((SELECT count(*)::int FROM public.public_profile_cards WHERE id <> auth.uid()), 0, 'unapproved member sees nobody');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT is((SELECT count(*)::int FROM public.public_profile_cards WHERE id <> auth.uid()), 3, 'approved member sees approved profiles');
SELECT lives_ok($$ SELECT public.send_contact_request('00000000-0000-0000-0000-000000000002', 'call', current_date + 1, '17:00', 'Hello') $$, 'request is sent');
SELECT throws_like($$ SELECT public.send_contact_request('00000000-0000-0000-0000-000000000002', 'call', current_date + 1, '17:00') $$, 'duplicate_request%', 'duplicate blocked');
SELECT lives_ok($$ SELECT public.send_contact_request('00000000-0000-0000-0000-000000000003', 'sms', current_date + 1, '17:00') $$, 'second request allowed');
SELECT throws_like($$ SELECT public.send_contact_request('00000000-0000-0000-0000-000000000004', 'call', current_date + 1, '17:00') $$, 'request_limit%', 'free limit enforced');
SELECT lives_ok($$ SELECT public.cancel_my_request((SELECT id FROM public.contact_requests WHERE target_id = '00000000-0000-0000-0000-000000000002')) $$, 'owner can cancel');
SELECT * FROM finish();
ROLLBACK;
