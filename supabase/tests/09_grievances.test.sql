BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(8);
-- These tests check other rules; two-factor login is tested in 10_verification_kyc_deletion_mfa.
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
INSERT INTO auth.users(id) SELECT ('00000000-0000-0000-0000-00000000000' || n)::uuid FROM generate_series(1,3) n;
INSERT INTO public.user_roles(user_id, role) VALUES ('00000000-0000-0000-0000-000000000003', 'reviewer_admin');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT lives_ok($$ INSERT INTO public.grievance_tickets(ticket_code, user_id, category, subject, description, status)
  VALUES ('x', auth.uid(), 'account', 'Login issue', 'I cannot open my profile page', 'resolved') $$, 'member opens a ticket');
SELECT is((SELECT status FROM public.grievance_tickets), 'open', 'member cannot set status');
SELECT ok((SELECT ticket_code LIKE 'GT-%' FROM public.grievance_tickets), 'ticket gets a GT code');
SELECT throws_like($$ INSERT INTO public.grievance_tickets(ticket_code, user_id, category, subject, description)
  VALUES ('x', auth.uid(), 'other', 'Hi', 'short') $$, 'details_required%', 'too short rejected');
WITH u AS (UPDATE public.grievance_tickets SET status = 'closed' RETURNING 1) SELECT is((SELECT count(*)::int FROM u), 0, 'member cannot update ticket');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000002"}';
SELECT is((SELECT count(*)::int FROM public.grievance_tickets), 0, 'other member cannot see the ticket');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003"}';
SELECT throws_like($$ SELECT public.admin_update_grievance((SELECT id FROM public.grievance_tickets), 'resolved') $$, 'note_required%', 'answer required');
SELECT lives_ok($$ SELECT public.admin_update_grievance((SELECT id FROM public.grievance_tickets), 'resolved', 'Fixed your login') $$, 'staff resolves');
SELECT * FROM finish();
ROLLBACK;
