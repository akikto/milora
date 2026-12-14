BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(23);
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
-- 1 member (male), 2 member (female), 3 billing admin, 4 auditor, 5 reviewer
INSERT INTO auth.users(id) VALUES ('00000000-0000-0000-0000-000000000001'), ('00000000-0000-0000-0000-000000000002'),
  ('00000000-0000-0000-0000-000000000003'), ('00000000-0000-0000-0000-000000000004'), ('00000000-0000-0000-0000-000000000005');
INSERT INTO public.profiles(id, display_name, gender, age_years, district, city_town, status)
VALUES ('00000000-0000-0000-0000-000000000001', 'A', 'male', 25, 'Nadia', 'Kalyani', 'submitted_for_review'),
       ('00000000-0000-0000-0000-000000000002', 'B', 'female', 24, 'Nadia', 'Kalyani', 'approved');
INSERT INTO public.user_roles(user_id, role) VALUES ('00000000-0000-0000-0000-000000000003', 'billing_admin'),
  ('00000000-0000-0000-0000-000000000004', 'auditor'), ('00000000-0000-0000-0000-000000000005', 'reviewer_admin');

-- Notifications
UPDATE public.profiles SET status = 'approved' WHERE id = '00000000-0000-0000-0000-000000000001';
SELECT is((SELECT title_key FROM public.notifications WHERE user_id = '00000000-0000-0000-0000-000000000001'),
  'profile.approved', 'approval creates a notification');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT is((SELECT count(*)::int FROM public.notifications), 1, 'member sees own notification');
SELECT lives_ok($$SELECT public.mark_notifications_read(NULL)$$, 'member marks all read');
SELECT is((SELECT count(*)::int FROM public.notifications WHERE read_at IS NULL), 0, 'nothing unread');
UPDATE public.notifications SET title_key = 'x';
SELECT is((SELECT count(*)::int FROM public.notifications WHERE title_key = 'x'), 0,
  'member cannot edit notifications directly');

-- Saved searches: Free plan allows 1
SELECT lives_ok($$INSERT INTO public.saved_searches(profile_id, name, filters) VALUES (auth.uid(), 'Nadia', '{"district":"Nadia"}')$$,
  'first saved search allowed');
SELECT throws_like($$INSERT INTO public.saved_searches(profile_id, name, filters) VALUES (auth.uid(), 'Second', '{}')$$,
  '%saved_search_limit%', 'free plan limit enforced');

-- Billing
SELECT throws_like($$SELECT public.admin_record_payment('00000000-0000-0000-0000-000000000002', 'premium', 999, 'UPI1')$$,
  '%forbidden%', 'member cannot record payments');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000005"}';
SELECT throws_like($$SELECT * FROM public.admin_list_payments(NULL)$$, '%forbidden%', 'reviewer cannot see payments');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003"}';
SELECT is((SELECT current_tier FROM public.admin_billing_lookup('gr-' || substr((SELECT public_code FROM public.profiles WHERE id = '00000000-0000-0000-0000-000000000001'), 4))),
  'free', 'lookup by code ignores case');
SELECT ok(public.admin_record_payment('00000000-0000-0000-0000-000000000001', 'premium', 999, 'UPI123') LIKE 'GR-%',
  'billing admin records payment');
SELECT is((SELECT current_tier FROM public.admin_billing_lookup((SELECT public_code FROM public.profiles WHERE id = '00000000-0000-0000-0000-000000000001'))),
  'premium', 'plan is active after payment');
SELECT throws_like($$SELECT public.admin_record_payment('00000000-0000-0000-0000-000000000002', 'vip', 2999, 'UPI123')$$,
  '%duplicate_reference%', 'same transaction ID cannot be used twice');
SELECT throws_like($$SELECT public.admin_record_refund((SELECT id FROM public.payments LIMIT 1), 1000, 'Too much', NULL)$$,
  '%invalid_amount%', 'refund cannot exceed payment');
SELECT lives_ok($$SELECT public.admin_record_refund((SELECT id FROM public.payments LIMIT 1), 400, 'Partial refund', 'R1')$$,
  'partial refund recorded');
SELECT lives_ok($$SELECT public.admin_record_refund((SELECT id FROM public.payments LIMIT 1), 599, 'Rest of it', 'R2')$$,
  'rest refunded');
SELECT is((SELECT status FROM public.admin_list_payments(NULL) LIMIT 1), 'refunded', 'payment marked refunded');
SELECT is((SELECT current_tier FROM public.admin_billing_lookup((SELECT public_code FROM public.profiles WHERE id = '00000000-0000-0000-0000-000000000001'))),
  'free', 'full refund ends the plan');

-- Auditor
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000004"}';
SELECT ok((SELECT count(*) FROM public.audit_actions()) >= 3, 'auditor sees staff actions');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003"}';
SELECT throws_like($$SELECT * FROM public.audit_actions()$$, '%forbidden%', 'billing admin cannot open audit lists');
SELECT ok((SELECT bool_and(relrowsecurity) FROM pg_class WHERE oid IN
  ('public.saved_searches'::regclass, 'public.notifications'::regclass, 'public.payments'::regclass, 'public.refunds'::regclass)),
  'row security is on for the new feature tables');
RESET ROLE;
SET LOCAL ROLE anon;
SELECT throws_like($$SELECT * FROM public.admin_list_payments(NULL)$$, '%permission denied%', 'visitors cannot list payments');
SELECT throws_like($$SELECT * FROM public.audit_pii_access()$$, '%permission denied%', 'visitors cannot open audit lists');
SELECT * FROM finish();
ROLLBACK;
