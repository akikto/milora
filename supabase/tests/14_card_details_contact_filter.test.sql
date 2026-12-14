BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(8);
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
INSERT INTO auth.users(id) VALUES ('00000000-0000-0000-0000-000000000001'), ('00000000-0000-0000-0000-000000000002');
INSERT INTO public.profiles(id, display_name, gender, age_years, district, city_town, status)
VALUES ('00000000-0000-0000-0000-000000000001', 'A', 'male', 25, 'Nadia', 'Kalyani', 'approved'),
       ('00000000-0000-0000-0000-000000000002', 'B', 'female', 24, 'Nadia', 'Kalyani', 'approved');
INSERT INTO public.profile_biodata(profile_id, height_cm, mother_tongue, highest_qualification, occupation, about_me, hobbies)
VALUES ('00000000-0000-0000-0000-000000000002', 160, 'Bengali', 'MA', 'Teacher', 'I love teaching', 'Music');

SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
SELECT is((SELECT about_me FROM public.public_profile_cards WHERE id = '00000000-0000-0000-0000-000000000002'),
  'I love teaching', 'approved viewer sees about me on the card');
SELECT is((SELECT hobbies FROM public.public_profile_cards WHERE id = '00000000-0000-0000-0000-000000000002'),
  'Music', 'approved viewer sees hobbies on the card');

INSERT INTO public.profile_biodata(profile_id, height_cm, mother_tongue, highest_qualification, occupation, about_me)
VALUES ('00000000-0000-0000-0000-000000000001', 170, 'Bengali', 'B.Tech 2015-2019', 'Engineer', 'Born 1998');
SELECT pass('dates and years are allowed');
SELECT throws_like($$UPDATE public.profile_biodata SET about_me = 'Call me on 98765 43210' WHERE profile_id = auth.uid()$$,
  '%contact_info_not_allowed%', 'phone number is blocked');
SELECT throws_like($$UPDATE public.profile_biodata SET hobbies = 'mail me a.b@gmail.com' WHERE profile_id = auth.uid()$$,
  '%contact_info_not_allowed%', 'email is blocked');
SELECT throws_like($$UPDATE public.profile_biodata SET expectations = 'see wa.me/919876543210' WHERE profile_id = auth.uid()$$,
  '%contact_info_not_allowed%', 'link is blocked');
SELECT throws_like($$UPDATE public.profiles SET display_name = 'A +91 9876543210' WHERE id = auth.uid()$$,
  '%contact_info_not_allowed%', 'phone in display name is blocked');
SELECT lives_ok($$UPDATE public.profile_biodata SET about_me = 'Kind and calm' WHERE profile_id = auth.uid()$$,
  'approved member can edit about me');
SELECT * FROM finish();
ROLLBACK;
