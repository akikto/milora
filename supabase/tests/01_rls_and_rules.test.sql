BEGIN;

CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(14);
-- These tests check other rules; two-factor login is tested in 10_verification_kyc_deletion_mfa.
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';

-- ----------------------------------------------------------------------------
-- Setup Test Users & Roles (running as superuser inside test transaction)
-- ----------------------------------------------------------------------------
INSERT INTO auth.users (id, email) VALUES
  ('11111111-1111-1111-1111-111111111111', 'groom@test.milora'),
  ('22222222-2222-2222-2222-222222222222', 'bride@test.milora'),
  ('33333333-3333-3333-3333-333333333333', 'admin@test.milora');

INSERT INTO public.user_roles (user_id, role) VALUES
  ('33333333-3333-3333-3333-333333333333', 'matchmaker_admin');

INSERT INTO public.profiles (id, display_name, gender, age_years, status, district, city_town, approved_at)
VALUES
  ('11111111-1111-1111-1111-111111111111', 'Aarav', 'male', 26, 'approved', 'Murshidabad', 'Berhampore', now()),
  ('22222222-2222-2222-2222-222222222222', 'Ananya', 'female', 24, 'approved', 'Nadia', 'Krishnanagar', now());

INSERT INTO public.user_contacts_private (user_id, legal_name, email, phone, dob)
VALUES
  ('11111111-1111-1111-1111-111111111111', 'Aarav Sen', 'groom@test.milora', '+919000000001', '1999-05-10'),
  ('22222222-2222-2222-2222-222222222222', 'Ananya Das', 'bride@test.milora', '+919000000002', '2001-08-15');

INSERT INTO public.profile_addresses (profile_id, district, city_town, pin_code, full_address)
VALUES
  ('22222222-2222-2222-2222-222222222222', 'Nadia', 'Krishnanagar', '741101', 'House 12, Hidden Lane');

INSERT INTO public.profile_photos (profile_id, storage_path, perceptual_hash, review_status)
VALUES
  ('22222222-2222-2222-2222-222222222222', 'private/bride/photo1.jpg', 'hash_abc', 'approved');

INSERT INTO public.audit_logs (actor_id, action, entity_type)
VALUES ('33333333-3333-3333-3333-333333333333', 'test_init', 'system');

-- Test 1: Non-sequential codes generated
SELECT matches(
  (SELECT public_code FROM public.profiles WHERE id = '11111111-1111-1111-1111-111111111111'),
  '^GR-[0-9]{6}$',
  'Groom receives non-sequential GR-XXXXXX code'
);

-- Test 2: Minimum Age Gate (Male < 21 rejected)
INSERT INTO auth.users (id, email) VALUES ('44444444-4444-4444-4444-444444444444', 'young@test.milora');
INSERT INTO public.profiles (id, display_name, gender, age_years, district, city_town)
VALUES ('44444444-4444-4444-4444-444444444444', 'Young', 'male', 19, 'Nadia', 'Kalyani');

SELECT throws_ok(
  $$ INSERT INTO public.user_contacts_private (user_id, legal_name, email, phone, dob)
     VALUES ('44444444-4444-4444-4444-444444444444', 'Young Boy', 'young@test.milora', '+919000000009', (CURRENT_DATE - INTERVAL '19 years')::DATE) $$,
  'P0001',
  'minimum_age_violation: Male applicants must be at least 21 years old',
  'Server rejects male under 21'
);

-- Test 3: Append-only audit_logs blocks DELETE even as postgres
SELECT throws_ok(
  $$ DELETE FROM public.audit_logs $$,
  'P0001',
  NULL,
  'audit_logs rejects DELETE'
);

-- Test 4: Dual Consent Guard on contact_requests
INSERT INTO public.contact_requests (id, requester_id, target_id, preferred_channel, preferred_date, preferred_time)
VALUES ('99999999-9999-9999-9999-999999999999', '11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222', 'call', CURRENT_DATE + 1, '17:00');

INSERT INTO public.contact_request_admin_notes (request_id, requester_note)
VALUES ('99999999-9999-9999-9999-999999999999', 'Secret note: call me at 9999999999');

SELECT throws_ok(
  $$ UPDATE public.contact_requests SET status = 'mutual_consent_confirmed', requester_consented_at = now() WHERE id = '99999999-9999-9999-9999-999999999999' $$,
  'P0001',
  NULL,
  'Cannot reach mutual_consent_confirmed without both consents'
);

-- Test 5: Optimistic concurrency version lock rejects stale version
SELECT throws_ok(
  $$ UPDATE public.contact_requests SET status = 'pending_admin_review', version = 99 WHERE id = '99999999-9999-9999-9999-999999999999' $$,
  '40001',
  NULL,
  'Stale version triggers 40001 conflict'
);

-- ----------------------------------------------------------------------------
-- Switch to Member A (Groom) JWT Context
-- ----------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}';

-- Test 6: Groom can read approved Bride public profile
SELECT is(
  (SELECT count(*)::INT FROM public.profiles WHERE id = '22222222-2222-2222-2222-222222222222'),
  1,
  'Member can read approved profile'
);

-- Test 7: Groom CANNOT read Bride private contact info
SELECT is(
  (SELECT count(*)::INT FROM public.user_contacts_private WHERE user_id = '22222222-2222-2222-2222-222222222222'),
  0,
  'Member cannot read another member private contacts'
);

-- Test 8: Groom CANNOT read Bride exact PIN or address
SELECT is(
  (SELECT count(*)::INT FROM public.profile_addresses WHERE profile_id = '22222222-2222-2222-2222-222222222222'),
  0,
  'Member cannot read another member address or PIN'
);

-- Test 9: Groom CANNOT read Bride raw photo storage_path
SELECT is(
  (SELECT count(*)::INT FROM public.profile_photos WHERE profile_id = '22222222-2222-2222-2222-222222222222'),
  0,
  'Member cannot read another member raw photo path'
);

-- Test 10: Member CANNOT escalate own kyc_verified or status
SELECT throws_ok(
  $$ UPDATE public.profiles SET kyc_verified = true WHERE id = '11111111-1111-1111-1111-111111111111' $$,
  'P0001',
  NULL,
  'Member cannot self-verify KYC'
);

-- Test 11: Member CANNOT insert into subscriptions
SELECT throws_ok(
  $$ INSERT INTO public.subscriptions (user_id, tier, status, ends_at) VALUES ('11111111-1111-1111-1111-111111111111', 'vip', 'active', now() + INTERVAL '30 days') $$,
  '42501',
  NULL,
  'Member cannot self-grant VIP subscription'
);

-- Test 12: Identity Lock after approval (Groom cannot change gender)
SELECT throws_ok(
  $$ UPDATE public.profiles SET gender = 'female' WHERE id = '11111111-1111-1111-1111-111111111111' $$,
  'P0001',
  NULL,
  'Approved member cannot change gender'
);

-- ----------------------------------------------------------------------------
-- Switch to Member B (Bride) JWT Context (v2.4 Note Isolation & Silent Block)
-- ----------------------------------------------------------------------------
SET LOCAL "request.jwt.claims" TO '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated"}';

-- Test 13 (v2.4 Fix): Bride CANNOT read Groom requester_note
SELECT is(
  (SELECT count(*)::INT FROM public.contact_request_admin_notes WHERE request_id = '99999999-9999-9999-9999-999999999999'),
  0,
  'Target member cannot read requester_note via RLS'
);

-- Test 14: Silent block hides Groom from Bride mutually
INSERT INTO public.blocks (blocker_id, blocked_id)
VALUES ('22222222-2222-2222-2222-222222222222', '11111111-1111-1111-1111-111111111111');

SELECT is(
  (SELECT count(*)::INT FROM public.profiles WHERE id = '11111111-1111-1111-1111-111111111111'),
  0,
  'Blocked profile disappears from search/select'
);

SELECT * FROM finish();
ROLLBACK;