BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap;
SELECT plan(9);
-- These tests check other rules; two-factor login is tested in 10_verification_kyc_deletion_mfa.
UPDATE public.feature_flags SET enabled = false WHERE key = 'require_admin_mfa';
INSERT INTO auth.users(id) SELECT ('00000000-0000-0000-0000-00000000000'||i)::uuid FROM generate_series(1,4) i;
INSERT INTO public.profiles(id,display_name,gender,age_years,status,district,city_town,approved_at) VALUES
 ('00000000-0000-0000-0000-000000000001','A','male',30,'approved','Nadia','Kalyani',now()),
 ('00000000-0000-0000-0000-000000000002','B','female',25,'approved','Nadia','Kalyani',now());
INSERT INTO public.profile_biodata(profile_id,height_cm,mother_tongue,highest_qualification,occupation,community_optional)
 VALUES ('00000000-0000-0000-0000-000000000002',160,'Bengali','BA','Teacher','hidden-value');
SET LOCAL ROLE anon;
SELECT throws_ok('SELECT * FROM public.profiles','42501',NULL,'visitor cannot read profiles');
SET LOCAL ROLE authenticated;
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000003"}';
INSERT INTO public.profiles(id,display_name,gender,age_years,district,city_town)
 VALUES ('00000000-0000-0000-0000-000000000003','C','male',30,'Nadia','Kalyani');
SELECT throws_ok($$UPDATE public.profiles SET status='paused' WHERE id=auth.uid()$$,'P0001',NULL,'unapproved member cannot pause (self-approval path)');
SELECT throws_ok($$UPDATE public.profiles SET status='submitted_for_review' WHERE id=auth.uid()$$,'P0001','date_of_birth_required','cannot submit without DOB');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000004"}';
INSERT INTO public.user_contacts_private(user_id,legal_name,email,phone,dob)
 VALUES (auth.uid(),'D','d@x.test','1',(CURRENT_DATE - INTERVAL '19 years')::date);
SELECT throws_ok($$INSERT INTO public.profiles(id,display_name,gender,age_years,district,city_town) VALUES (auth.uid(),'D','male',30,'Nadia','Kalyani')$$,'P0001','minimum_age_violation','contacts-first age bypass closed');
SET LOCAL "request.jwt.claims" TO '{"sub":"00000000-0000-0000-0000-000000000001"}';
INSERT INTO public.contact_requests(requester_id,target_id,preferred_channel,preferred_date,preferred_time,requester_consented_at,target_consented_at)
 VALUES (auth.uid(),'00000000-0000-0000-0000-000000000002','call',CURRENT_DATE,'10:00',now(),now());
SELECT is((SELECT count(*)::int FROM public.contact_requests WHERE target_consented_at IS NOT NULL OR requester_consented_at IS NOT NULL),0,'forged consent is cleared');
SELECT is((SELECT count(*)::int FROM public.profile_biodata),0,'biodata table hidden from others');
SELECT is((SELECT community_public FROM public.public_profile_cards WHERE id='00000000-0000-0000-0000-000000000002'),NULL,'hidden community masked');
SELECT throws_ok($$INSERT INTO public.profile_photos(profile_id,storage_path,perceptual_hash,review_status) VALUES (auth.uid(),'p','h','approved')$$,'42501',NULL,'cannot self-approve photo');
INSERT INTO public.contact_request_admin_notes(request_id,requester_note) SELECT id,'call 9876543210' FROM public.contact_requests;
RESET ROLE;
SELECT is((SELECT count(*)::int FROM public.trust_flags WHERE signal_type='contact_info_in_note'),1,'phone in note flagged');
SELECT * FROM finish();
ROLLBACK;
