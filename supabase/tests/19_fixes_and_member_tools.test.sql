BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(23);
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
-- 1 groom (approved), 2 bride (approved), 3 super admin, 4 deleted member, 5 member waiting for deletion, 6 bride 2 (approved)
INSERT INTO auth.users(id) VALUES
  ('00000000-0000-0000-0000-000000000001'), ('00000000-0000-0000-0000-000000000002'), ('00000000-0000-0000-0000-000000000003'),
  ('00000000-0000-0000-0000-000000000004'), ('00000000-0000-0000-0000-000000000005'), ('00000000-0000-0000-0000-000000000006');
INSERT INTO public.user_roles(user_id, role) VALUES ('00000000-0000-0000-0000-000000000003', 'super_admin');
INSERT INTO public.profiles(id, display_name, gender, age_years, district, city_town, status, approved_at) VALUES
  ('00000000-0000-0000-0000-000000000001', 'A', 'male', 25, 'Nadia', 'Kalyani', 'approved', now()),
  ('00000000-0000-0000-0000-000000000002', 'B', 'female', 24, 'Nadia', 'Kalyani', 'approved', now()),
  ('00000000-0000-0000-0000-000000000004', 'D', 'female', 30, 'Nadia', 'Kalyani', 'deleted', now()),
  ('00000000-0000-0000-0000-000000000005', 'E', 'female', 26, 'Nadia', 'Kalyani', 'deletion_requested', now()),
  ('00000000-0000-0000-0000-000000000006', 'F', 'female', 23, 'Nadia', 'Kalyani', 'approved', now() - interval '30 days');
-- The stored age is stale on purpose: the date of birth makes her older today.
INSERT INTO public.user_contacts_private(user_id, legal_name, email, phone, dob) VALUES
  ('00000000-0000-0000-0000-000000000002', 'B', 'b@example.com', '+919800000002', (now() AT TIME ZONE 'Asia/Kolkata')::date - interval '30 years');
ALTER TABLE public.profiles DISABLE TRIGGER USER;
UPDATE public.profiles SET age_years = 24 WHERE id = '00000000-0000-0000-0000-000000000002';
ALTER TABLE public.profiles ENABLE TRIGGER USER;

-- ---------------------------------------------------------------------------
-- Fix 1: admin review cannot touch deleted accounts or pending deletion requests
-- ---------------------------------------------------------------------------
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003","aal":"aal2"}';
SELECT throws_like($$SELECT public.admin_review_profile('00000000-0000-0000-0000-000000000004', 'rejected', 'spam')$$,
  '%cannot be reviewed%', 'a deleted account cannot be rejected back to life');
SELECT throws_like($$SELECT public.admin_review_profile('00000000-0000-0000-0000-000000000005', 'changes_requested', 'fix')$$,
  '%cannot be reviewed%', 'a pending deletion request is not silently dropped');
SELECT throws_like($$SELECT public.admin_review_profile('00000000-0000-0000-0000-000000000002', 'approved', NULL)$$,
  '%already approved%', 'approving an approved profile is refused');
SELECT lives_ok($$SELECT public.admin_review_profile('00000000-0000-0000-0000-000000000006', 'suspended', 'fake documents')$$,
  'suspending a live profile still works');

-- ---------------------------------------------------------------------------
-- Fix 2: member cannot move a deleted account or a pending deletion to deactivated
-- ---------------------------------------------------------------------------
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000004"}';
SELECT throws_like($$UPDATE public.profiles SET status = 'deactivated' WHERE id = auth.uid()$$,
  '%Invalid member status transition%', 'deleted account cannot become deactivated');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000005"}';
SELECT throws_like($$UPDATE public.profiles SET status = 'deactivated' WHERE id = auth.uid()$$,
  '%Invalid member status transition%', 'pending deletion cannot skip to deactivated');
SELECT throws_like($$UPDATE public.profiles SET status = 'approved' WHERE id = auth.uid()$$,
  '%Invalid member status transition%', 'with no saved earlier status, leaving the deletion request is refused');

-- ---------------------------------------------------------------------------
-- Fix 5 + 8: Discover shows today's age and carries approved_at
-- ---------------------------------------------------------------------------
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT is((SELECT age_years FROM public.public_profile_cards WHERE id = '00000000-0000-0000-0000-000000000002'), 30,
  'card age comes from the date of birth, not the stale stored age');
SELECT isnt((SELECT approved_at FROM public.public_profile_cards WHERE id = '00000000-0000-0000-0000-000000000002'), NULL,
  'card has approved_at for newest-first sorting');
SELECT throws_ok($$SELECT public.refresh_member_ages()$$, '42501', NULL, 'members cannot run the age refresh');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003","aal":"aal2"}';
SELECT is(public.refresh_member_ages(), 1, 'staff age refresh updates the stale row');
RESET ROLE;
SET LOCAL "request.jwt.claims" TO '';
SELECT is((SELECT age_years FROM public.profiles WHERE id = '00000000-0000-0000-0000-000000000002'), 30, 'stored age is now right');
SET LOCAL ROLE authenticated;

-- ---------------------------------------------------------------------------
-- Feature 7: private shortlist note
-- ---------------------------------------------------------------------------
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
INSERT INTO public.shortlists(owner_id, target_id) VALUES (auth.uid(), '00000000-0000-0000-0000-000000000002');
SELECT lives_ok($$UPDATE public.shortlists SET private_note = 'Same town, ask about job' WHERE owner_id = auth.uid()$$,
  'owner can write a private note');
SELECT throws_like($$UPDATE public.shortlists SET private_note = repeat('x', 201) WHERE owner_id = auth.uid()$$,
  '%shortlists_private_note_len%', 'note is limited to 200 characters');

-- Availability saved by the member, read by Admin
SELECT lives_ok($$INSERT INTO public.user_availability(profile_id, days_of_week, time_from, time_to, preferred_channel, note)
  VALUES (auth.uid(), ARRAY['sat','sun'], '10:00', '13:00', 'whatsapp', 'Message first')$$, 'member saves availability');
SELECT throws_like($$UPDATE public.user_availability SET days_of_week = ARRAY['funday'] WHERE profile_id = auth.uid()$$,
  '%user_availability_days_valid%', 'only real weekday codes are accepted');

-- ---------------------------------------------------------------------------
-- Fix 3: blocking closes open requests between the two members
-- ---------------------------------------------------------------------------
SELECT lives_ok($$SELECT public.send_contact_request('00000000-0000-0000-0000-000000000002', 'call',
  (now() AT TIME ZONE 'Asia/Kolkata')::date + 1, '10:00', NULL)$$, 'groom sends a request');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000002"}';
INSERT INTO public.blocks(blocker_id, blocked_id) VALUES (auth.uid(), '00000000-0000-0000-0000-000000000001');
RESET ROLE;
SET LOCAL "request.jwt.claims" TO '';
SELECT is((SELECT status::text FROM public.contact_requests WHERE requester_id = '00000000-0000-0000-0000-000000000001'),
  'closed', 'the request is closed when the bride blocks the groom');
DELETE FROM public.blocks;

-- ---------------------------------------------------------------------------
-- Fix 4: no steps on a request when one side is suspended; marriage_confirmed is finished
-- ---------------------------------------------------------------------------
INSERT INTO public.contact_requests(id, request_code, requester_id, target_id, preferred_channel, preferred_date, preferred_time)
VALUES ('aaaaaaaa-0000-0000-0000-000000000001', 'x', '00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000002',
        'call', current_date + 1, '10:00');
UPDATE public.profiles SET status = 'suspended' WHERE id = '00000000-0000-0000-0000-000000000002';
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003","aal":"aal2"}';
SELECT throws_like($$SELECT public.admin_request_action('aaaaaaaa-0000-0000-0000-000000000001', 1, 'start')$$,
  '%party_unavailable%', 'cannot move a request forward when a member is suspended');
SELECT lives_ok($$SELECT public.admin_request_action('aaaaaaaa-0000-0000-0000-000000000001', 1, 'close', 'Member suspended')$$,
  'closing still works');

-- ---------------------------------------------------------------------------
-- Feature 6: close everything past expiry in one step
-- ---------------------------------------------------------------------------
RESET ROLE;
SET LOCAL "request.jwt.claims" TO '';
UPDATE public.profiles SET status = 'approved' WHERE id = '00000000-0000-0000-0000-000000000002';
INSERT INTO public.contact_requests(id, request_code, requester_id, target_id, preferred_channel, preferred_date, preferred_time)
VALUES ('aaaaaaaa-0000-0000-0000-000000000002', 'x', '00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000002',
        'call', current_date + 1, '10:00');
ALTER TABLE public.contact_requests DISABLE TRIGGER USER;
UPDATE public.contact_requests SET expires_at = now() - interval '1 day' WHERE id = 'aaaaaaaa-0000-0000-0000-000000000002';
ALTER TABLE public.contact_requests ENABLE TRIGGER USER;
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT throws_ok($$SELECT public.admin_expire_requests()$$, '42501', NULL, 'members cannot expire requests');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003","aal":"aal2"}';
SELECT is(public.admin_expire_requests(), 1, 'one request past expiry is marked expired');
RESET ROLE;
SET LOCAL "request.jwt.claims" TO '';
SELECT is((SELECT count(*)::int FROM public.notifications WHERE user_id = '00000000-0000-0000-0000-000000000001'
  AND title_key = 'request.status.expired'), 1, 'the member is told the request expired');

SELECT * FROM finish();
ROLLBACK;
