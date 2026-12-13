BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(17);
-- 1 male member, 2 female member, 3 reviewer, 4 super admin
INSERT INTO auth.users(id, phone, phone_confirmed_at) VALUES
  ('00000000-0000-0000-0000-000000000001', '919000000001', NULL),
  ('00000000-0000-0000-0000-000000000002', '919000000002', now()),
  ('00000000-0000-0000-0000-000000000003', NULL, NULL),
  ('00000000-0000-0000-0000-000000000004', NULL, NULL);
INSERT INTO public.user_roles(user_id, role) VALUES
  ('00000000-0000-0000-0000-000000000003', 'reviewer_admin'), ('00000000-0000-0000-0000-000000000004', 'super_admin');
INSERT INTO public.profiles(id, display_name, gender, age_years, status, district, city_town)
SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid, 'P' || n,
  (CASE WHEN n = 1 THEN 'male' ELSE 'female' END)::public.gender_type, 25, 'approved', 'Nadia', 'Kalyani'
FROM generate_series(1,2) n;
UPDATE public.profiles SET approved_at = now();
INSERT INTO public.user_contacts_private(user_id, legal_name, email, phone, dob)
SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid, 'P' || n, 'p' || n || '@x.test', '+91 90000 0000' || n, '1995-01-01'
FROM generate_series(1,2) n;
INSERT INTO public.profile_addresses(profile_id, district, city_town, pin_code, full_address)
VALUES ('00000000-0000-0000-0000-000000000002', 'Nadia', 'Kalyani', '741235', 'House 1');
UPDATE public.feature_flags SET enabled = true WHERE key IN ('require_admin_mfa', 'require_phone_otp');

SET LOCAL ROLE authenticated;
-- Phone verification
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT throws_ok($$ UPDATE public.user_contacts_private SET phone_verified_at = now() WHERE user_id = auth.uid() $$, '42501', NULL, 'cannot fake phone verification');
SELECT is(public.sync_my_phone_verification(), false, 'unconfirmed phone is not marked verified');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000002"}';
SELECT is(public.sync_my_phone_verification(), true, 'confirmed phone is marked verified');
SELECT ok((SELECT phone_verified_at IS NOT NULL FROM public.user_contacts_private WHERE user_id = auth.uid()), 'verified time saved');
UPDATE public.user_contacts_private SET phone = '9111111111' WHERE user_id = auth.uid();
SELECT ok((SELECT phone_verified_at IS NULL FROM public.user_contacts_private WHERE user_id = auth.uid()), 'changing the number clears verification');

-- KYC
SELECT throws_like($$ SELECT public.submit_kyc('pan', '00000000-0000-0000-0000-000000000001/x.jpg') $$, 'invalid_path%', 'KYC file must be in own folder');
SELECT lives_ok($$ SELECT public.submit_kyc('pan', auth.uid() || '/id1.jpg') $$, 'member submits ID');
SELECT throws_like($$ SELECT public.submit_kyc('pan', auth.uid() || '/id2.jpg') $$, 'duplicate_kyc%', 'only one pending ID');

-- Admin two-factor
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003","aal":"aal1"}';
SELECT is(public.is_staff(), false, 'staff without two-factor has no staff power');
SELECT throws_ok($$ SELECT public.admin_review_kyc((SELECT id FROM public.kyc_verifications), 'verified') $$, '42501', NULL, 'aal1 reviewer blocked');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003","aal":"aal2"}';
SELECT is(public.is_staff(), true, 'staff with two-factor has staff power');
SELECT is(public.admin_review_kyc((SELECT id FROM public.kyc_verifications), 'verified'), '00000000-0000-0000-0000-000000000002/id1.jpg', 'reviewer verifies ID and gets the file to delete');
SELECT is((SELECT kyc_verified FROM public.profiles WHERE id = '00000000-0000-0000-0000-000000000002'), true, 'profile marked ID verified');

-- Deletion
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000002"}';
SELECT lives_ok($$ UPDATE public.profiles SET status = 'deletion_requested' WHERE id = auth.uid() $$, 'member asks for deletion');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003","aal":"aal2"}';
SELECT throws_ok($$ SELECT * FROM public.admin_process_deletion('00000000-0000-0000-0000-000000000002') $$, '42501', NULL, 'reviewer cannot delete accounts');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000004","aal":"aal2"}';
SELECT lives_ok($$ SELECT * FROM public.admin_process_deletion('00000000-0000-0000-0000-000000000002', 'member asked by phone') $$, 'super admin deletes');
SELECT is((SELECT count(*)::int FROM public.profile_addresses WHERE profile_id = '00000000-0000-0000-0000-000000000002')
  + (SELECT count(*)::int FROM public.user_contacts_private WHERE user_id = '00000000-0000-0000-0000-000000000002' AND phone <> '0000000000'), 0,
  'address removed and contact details erased');
SELECT * FROM finish();
ROLLBACK;
