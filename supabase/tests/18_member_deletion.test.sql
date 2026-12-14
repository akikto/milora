BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(9);
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
-- 1 approved member, 2 suspended member, 3 super admin
INSERT INTO auth.users(id) VALUES ('00000000-0000-0000-0000-000000000001'), ('00000000-0000-0000-0000-000000000002'), ('00000000-0000-0000-0000-000000000003');
INSERT INTO public.profiles(id, display_name, gender, age_years, district, city_town, status, approved_at)
VALUES ('00000000-0000-0000-0000-000000000001', 'A', 'male', 25, 'Nadia', 'Kalyani', 'approved', now()),
       ('00000000-0000-0000-0000-000000000002', 'B', 'female', 24, 'Nadia', 'Kalyani', 'suspended', now());
INSERT INTO public.user_roles(user_id, role) VALUES ('00000000-0000-0000-0000-000000000003', 'super_admin');
INSERT INTO public.user_contacts_private(user_id, legal_name, email, phone, dob)
VALUES ('00000000-0000-0000-0000-000000000001', 'A', 'a@example.com', '+919800000001', DATE '2000-01-01');
INSERT INTO public.notifications(user_id, category, title_key, body_key)
VALUES ('00000000-0000-0000-0000-000000000001', 'review', 'profile.approved', 'profile.approved');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
UPDATE public.profiles SET status = 'deletion_requested' WHERE id = auth.uid();
SELECT is((SELECT status_before_deletion::text FROM public.profiles WHERE id = auth.uid()), 'approved', 'earlier status is remembered');
SELECT lives_ok($$UPDATE public.profiles SET status = 'approved' WHERE id = auth.uid()$$, 'member takes back the request');
SELECT is((SELECT deletion_requested_at FROM public.profiles WHERE id = auth.uid()), NULL, 'request time is cleared');

SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000002"}';
SELECT lives_ok($$UPDATE public.profiles SET status = 'deletion_requested' WHERE id = auth.uid()$$, 'suspended member can still ask for deletion');
SELECT throws_like($$UPDATE public.profiles SET status = 'approved' WHERE id = auth.uid()$$,
  '%Invalid member status transition%', 'cancelling cannot escape a suspension');
SELECT lives_ok($$UPDATE public.profiles SET status = 'suspended' WHERE id = auth.uid()$$, 'cancelling returns to suspended');

-- Erasure clears notifications too
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
UPDATE public.profiles SET status = 'deletion_requested' WHERE id = auth.uid();
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003"}';
SELECT lives_ok($$SELECT * FROM public.admin_process_deletion('00000000-0000-0000-0000-000000000001')$$, 'super admin erases the account');
RESET ROLE;
SELECT is((SELECT count(*)::int FROM public.notifications WHERE user_id = '00000000-0000-0000-0000-000000000001'), 0, 'notifications removed');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT throws_like($$UPDATE public.profiles SET status = 'deletion_requested' WHERE id = auth.uid()$$,
  '%Invalid member status transition%', 'a deleted account cannot ask again');
SELECT * FROM finish();
ROLLBACK;
