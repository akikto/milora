BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(3);
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
INSERT INTO auth.users(id) VALUES ('00000000-0000-0000-0000-000000000001');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
INSERT INTO public.profiles(id, display_name, gender, age_years, district, city_town)
VALUES (auth.uid(), 'Test', 'male', 25, 'Nadia', 'Kalyani');
SELECT ok((SELECT public_code LIKE 'GR-%' FROM public.profiles WHERE id = auth.uid()), 'male gets GR');
UPDATE public.profiles SET gender = 'female' WHERE id = auth.uid();
SELECT ok((SELECT public_code LIKE 'BR-%' FROM public.profiles WHERE id = auth.uid()), 'changing to female before approval gives BR');
SELECT throws_like($$ UPDATE public.profiles SET public_code = 'BR-000000' WHERE id = auth.uid() $$, '%public_code_immutable%', 'members still cannot set the code');
SELECT * FROM finish();
ROLLBACK;
