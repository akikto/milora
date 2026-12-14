BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(4);
INSERT INTO auth.users(id) VALUES ('00000000-0000-0000-0000-000000000001'), ('00000000-0000-0000-0000-000000000002');
INSERT INTO public.profiles(id, display_name, gender, age_years, district, city_town, status)
VALUES ('00000000-0000-0000-0000-000000000001', 'A', 'male', 25, 'Nadia', 'Kalyani', 'approved'),
       ('00000000-0000-0000-0000-000000000002', 'B', 'female', 24, 'Nadia', 'Kalyani', 'approved');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT lives_ok($$INSERT INTO public.partner_preferences(profile_id, min_age, max_age, preferred_districts, preferred_marital_statuses)
  VALUES (auth.uid(), 22, 30, '{Nadia,Kolkata}', '{never_married}')$$, 'member saves preferences');
SELECT throws_like($$UPDATE public.partner_preferences SET min_age = 35 WHERE profile_id = auth.uid()$$,
  '%partner_prefs_ranges%', 'minimum age above maximum is refused');
SELECT throws_like($$INSERT INTO public.partner_preferences(profile_id) VALUES ('00000000-0000-0000-0000-000000000002')$$,
  '%row-level security%', 'cannot save preferences for someone else');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000002"}';
SELECT is((SELECT count(*)::int FROM public.partner_preferences), 0, 'other members cannot read them');
SELECT * FROM finish();
ROLLBACK;
