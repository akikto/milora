BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(20);
-- These tests check other rules; two-factor login is tested in 10_verification_kyc_deletion_mfa.
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
-- 1 = male member (viewer), 2 = female member (owner), 3 = matchmaker, 4 = reviewer
INSERT INTO auth.users(id) SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid FROM generate_series(1,4) n;
INSERT INTO public.user_roles(user_id, role) VALUES
  ('00000000-0000-0000-0000-000000000003', 'matchmaker_admin'), ('00000000-0000-0000-0000-000000000004', 'reviewer_admin');
INSERT INTO public.profiles(id, display_name, gender, age_years, status, district, city_town)
SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid, 'P' || n,
  (CASE WHEN n = 1 THEN 'male' ELSE 'female' END)::public.gender_type, 25, 'approved', 'Nadia', 'Kalyani'
FROM generate_series(1,2) n;
INSERT INTO public.user_contacts_private(user_id, legal_name, email, phone, dob)
SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid, 'P' || n, 'p' || n || '@x.test', '900000000' || n, '1998-01-01'
FROM generate_series(1,2) n;

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000002"}';
SELECT lives_ok($$ INSERT INTO public.profile_photos(profile_id, storage_path, perceptual_hash)
  VALUES (auth.uid(), auth.uid() || '/a1.jpg', 'h1') $$, 'owner uploads a photo');
SELECT throws_like($$ INSERT INTO public.profile_photos(profile_id, storage_path, perceptual_hash)
  VALUES (auth.uid(), '00000000-0000-0000-0000-000000000001/x.jpg', 'h2') $$, 'invalid_path%', 'photo path must be in own folder');
SELECT is((SELECT is_primary FROM public.profile_photos WHERE perceptual_hash = 'h1'), true, 'first photo is primary');
SELECT throws_ok($$ UPDATE public.profiles SET has_approved_photo = true WHERE id = auth.uid() $$, 'P0001', NULL, 'member cannot fake photo approval');
SELECT throws_ok($$ SELECT public.admin_review_photo((SELECT id FROM public.profile_photos LIMIT 1), 'approved') $$, '42501', NULL, 'member cannot approve photos');

SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000004"}';
SELECT lives_ok($$ SELECT public.admin_review_photo((SELECT id FROM public.profile_photos LIMIT 1), 'approved') $$, 'reviewer approves photo');
SELECT is((SELECT has_approved_photo FROM public.profiles WHERE id = '00000000-0000-0000-0000-000000000002'), true, 'profile shows approved photo');

SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT is(public.can_read_photo_object('00000000-0000-0000-0000-000000000002/a1.jpg'), false, 'viewer cannot read photo before grant');
SELECT lives_ok($$ SELECT public.request_photo_access('00000000-0000-0000-0000-000000000002') $$, 'viewer asks for photos');
SELECT is((SELECT count(*)::int FROM public.granted_photos('00000000-0000-0000-0000-000000000002')), 0, 'no photos before consent and grant');

SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003"}';
SELECT throws_like($$ SELECT public.admin_photo_grant((SELECT id FROM public.photo_access_grants), 'grant', 7) $$, 'consent_required%', 'admin cannot grant before owner agrees');

SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000002"}';
SELECT lives_ok($$ SELECT public.respond_photo_request((SELECT grant_id FROM public.my_photo_requests()), true) $$, 'owner agrees');

SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003"}';
SELECT lives_ok($$ SELECT public.admin_photo_grant((SELECT id FROM public.photo_access_grants), 'grant', 7) $$, 'admin grants for 7 days');

SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT is((SELECT count(*)::int FROM public.granted_photos('00000000-0000-0000-0000-000000000002')), 1, 'viewer now sees the photo');
SELECT is(public.can_read_photo_object('00000000-0000-0000-0000-000000000002/a1.jpg'), true, 'storage allows the granted file');
SELECT lives_ok($$ INSERT INTO public.reports(reporter_id, reported_id, category, details)
  VALUES (auth.uid(), '00000000-0000-0000-0000-000000000002', 'fraud', 'Asked me for money') $$, 'member reports a profile');
SELECT throws_like($$ INSERT INTO public.reports(reporter_id, reported_id, category, details)
  VALUES (auth.uid(), '00000000-0000-0000-0000-000000000002', 'fraud', 'Asked me for money again') $$, 'duplicate_report%', 'one open report per profile');
SELECT lives_ok($$ INSERT INTO public.blocks(blocker_id, blocked_id) VALUES (auth.uid(), '00000000-0000-0000-0000-000000000002') $$, 'member blocks');
SELECT is(public.can_read_photo_object('00000000-0000-0000-0000-000000000002/a1.jpg'), false, 'block ends photo access');

SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000002"}';
SELECT lives_ok($$ SELECT public.delete_my_photo((SELECT id FROM public.profile_photos LIMIT 1)) $$, 'owner deletes photo after it was viewed');
SELECT * FROM finish();
ROLLBACK;
