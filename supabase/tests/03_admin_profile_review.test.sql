BEGIN;

CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(13);
-- These tests check other rules; two-factor login is tested in 10_verification_kyc_deletion_mfa.
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';

-- Setup test users, roles, and profiles
INSERT INTO auth.users (id, email) VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'applicant@test.milora'),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2', 'reviewer@test.milora'),
  ('cccccccc-cccc-cccc-cccc-ccccccccccc3', 'billing@test.milora');

INSERT INTO public.user_roles (user_id, role) VALUES
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2', 'reviewer_admin'),
  ('cccccccc-cccc-cccc-cccc-ccccccccccc3', 'billing_admin');

INSERT INTO public.profiles (id, display_name, gender, age_years, status, district, city_town)
VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'Ananya D.', 'female', 25, 'submitted_for_review', 'Kolkata', 'Kolkata'),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2', 'Reviewer Self', 'male', 30, 'submitted_for_review', 'Howrah', 'Howrah');

INSERT INTO public.user_contacts_private (user_id, legal_name, email, phone, dob) VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'Ananya Test', 'applicant@test.milora', '9000000000', '2000-01-01');

-- Switch to billing_admin JWT
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"cccccccc-cccc-cccc-cccc-ccccccccccc3","role":"authenticated"}';

-- Test 1: billing_admin cannot review profiles
SELECT throws_ok(
  $$ SELECT public.admin_review_profile('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'approved', NULL) $$,
  '42501',
  NULL,
  '1. billing_admin is rejected from admin_review_profile'
);

-- Switch to reviewer_admin JWT
SET LOCAL "request.jwt.claims" TO '{"sub":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2","role":"authenticated"}';

-- Test 2: reviewer_admin cannot act on own profile via RPC
SELECT throws_ok(
  $$ SELECT public.admin_review_profile('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2', 'approved', NULL) $$,
  '42501',
  NULL,
  '2. reviewer_admin cannot approve own profile via RPC'
);

-- Test 3: reviewer_admin cannot directly UPDATE own profile to approved
SELECT throws_ok(
  $$ UPDATE public.profiles SET status = 'approved', approved_at = now() WHERE id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2' $$,
  '42501',
  NULL,
  '3. reviewer_admin cannot directly approve own profile'
);

-- Test 4: Reject without reason fails
SELECT throws_ok(
  $$ SELECT public.admin_review_profile('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'rejected', '   ') $$,
  'P0001',
  NULL,
  '4. Rejecting a profile without a reason is blocked'
);

-- Test 5 & 6: Request changes with reason succeeds and writes profile_review_notes
SELECT is(
  (SELECT status::TEXT FROM public.admin_review_profile('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'changes_requested', 'Please clarify highest qualification')),
  'changes_requested',
  '5. reviewer_admin can request changes with reason'
);

SELECT is(
  (SELECT count(*)::INT FROM public.profile_review_notes WHERE profile_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1' AND to_status = 'changes_requested'),
  1,
  '6. Review decision writes a row to profile_review_notes'
);

-- Test 7 & 8: Approve sets approved_at and writes audit_logs
SELECT ok(
  (SELECT status = 'approved' AND approved_at IS NOT NULL FROM public.admin_review_profile('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'approved', NULL)),
  '7. Approving profile sets status=approved and approved_at'
);

SELECT is(
  (SELECT count(*)::INT FROM public.audit_logs WHERE entity_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1' AND action = 'profile_review_approved'),
  1,
  '8. Approval appends row to audit_logs'
);

-- Test 9 & 10: admin_pii_access_logs prevents admin_id spoofing and allows legitimate logging
SELECT throws_ok(
  $$ INSERT INTO public.admin_pii_access_logs (admin_id, target_user_id, resource, reason)
     VALUES ('cccccccc-cccc-cccc-cccc-ccccccccccc3', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'profile_review_contact_and_address', 'profile_review') $$,
  '42501',
  NULL,
  '9. Staff cannot spoof another admin_id in admin_pii_access_logs'
);

SELECT lives_ok(
  $$ INSERT INTO public.admin_pii_access_logs (admin_id, target_user_id, resource, reason)
     VALUES ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'profile_review_contact_and_address', 'profile_review') $$,
  '10. Staff can log own PII access'
);

-- Switch to regular member JWT
SET LOCAL "request.jwt.claims" TO '{"sub":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1","role":"authenticated"}';

-- Test 11: Member cannot read internal profile_review_notes
SELECT is(
  (SELECT count(*)::INT FROM public.profile_review_notes WHERE profile_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1'),
  0,
  '11. Member cannot read profile_review_notes via RLS'
);

-- Reset to superuser to test append-only triggers
RESET ROLE;

-- Test 12 & 13: Append-only enforcement
SELECT throws_ok(
  $$ DELETE FROM public.profile_review_notes $$,
  'P0001',
  NULL,
  '12. profile_review_notes rejects DELETE'
);

SELECT throws_ok(
  $$ DELETE FROM public.admin_pii_access_logs $$,
  'P0001',
  NULL,
  '13. admin_pii_access_logs rejects DELETE'
);

SELECT * FROM finish();
ROLLBACK;