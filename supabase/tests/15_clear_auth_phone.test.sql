BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(4);
INSERT INTO auth.users(id, phone, phone_confirmed_at) VALUES
  ('00000000-0000-0000-0000-000000000001', '919876543210', now()),
  ('00000000-0000-0000-0000-000000000002', '919876543211', now());
INSERT INTO public.profiles(id, display_name, gender, age_years, district, city_town, status)
VALUES ('00000000-0000-0000-0000-000000000001', 'A', 'male', 25, 'Nadia', 'Kalyani', 'deleted'),
       ('00000000-0000-0000-0000-000000000002', 'B', 'female', 24, 'Nadia', 'Kalyani', 'approved');
SELECT lives_ok($$SELECT public.clear_deleted_auth_phone('00000000-0000-0000-0000-000000000001')$$, 'erased account phone is cleared');
SELECT is((SELECT phone FROM auth.users WHERE id = '00000000-0000-0000-0000-000000000001'), NULL, 'phone is gone');
SELECT throws_like($$SELECT public.clear_deleted_auth_phone('00000000-0000-0000-0000-000000000002')$$, '%not_erased%', 'live account is refused');
SET LOCAL ROLE authenticated;
SELECT throws_like($$SELECT public.clear_deleted_auth_phone('00000000-0000-0000-0000-000000000001')$$, '%permission denied%', 'members cannot call it');
SELECT * FROM finish();
ROLLBACK;
