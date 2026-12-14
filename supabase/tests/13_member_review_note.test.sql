BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(3);
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
INSERT INTO auth.users(id) VALUES ('00000000-0000-0000-0000-000000000001'), ('00000000-0000-0000-0000-000000000002');
INSERT INTO public.profiles(id, display_name, gender, age_years, district, city_town, status)
VALUES ('00000000-0000-0000-0000-000000000001', 'A', 'male', 25, 'Nadia', 'Kalyani', 'changes_requested');
INSERT INTO public.profile_review_notes(profile_id, reviewer_id, from_status, to_status, reason)
VALUES ('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-000000000002', 'submitted_for_review', 'changes_requested', 'Add your occupation');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT is(public.my_latest_review_note(), 'Add your occupation', 'member sees own latest note');
SELECT is((SELECT count(*)::int FROM public.profile_review_notes), 0, 'member still cannot read the notes table');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000002"}';
SELECT is(public.my_latest_review_note(), NULL, 'nobody else sees it');
SELECT * FROM finish();
ROLLBACK;
