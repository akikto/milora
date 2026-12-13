-- Phone verification, ID verification (KYC), account deletion and Admin two-factor login.

-- ---------------------------------------------------------------------------
-- 1. Settings (feature flags; a super admin can switch them in the Admin app)
-- ---------------------------------------------------------------------------
INSERT INTO public.feature_flags (key, enabled) VALUES
  ('require_phone_otp', false),   -- turn on after an SMS provider is set up in Supabase Auth
  ('require_admin_mfa', true)     -- staff powers only after two-factor login
ON CONFLICT (key) DO NOTHING;

CREATE OR REPLACE FUNCTION public.flag_on(p_key text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT COALESCE((SELECT enabled FROM public.feature_flags WHERE key = p_key), false);
$$;

-- ---------------------------------------------------------------------------
-- 2. Admin two-factor: a staff role counts only in a session with aal2.
--    Without it the account acts as an ordinary member everywhere (RLS, RPCs).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.current_app_role()
RETURNS public.app_role LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_role public.app_role;
BEGIN
  SELECT role INTO v_role FROM public.user_roles WHERE user_id = auth.uid();
  IF v_role IS NULL THEN RETURN 'member'; END IF;
  IF v_role <> 'member' AND public.flag_on('require_admin_mfa')
     AND COALESCE(auth.jwt() ->> 'aal', 'aal1') <> 'aal2' THEN
    RETURN 'member';
  END IF;
  RETURN v_role;
END $$;

-- Lets the Admin app ask: does my role need two-factor, and is this session already verified?
CREATE OR REPLACE FUNCTION public.my_staff_access() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT jsonb_build_object(
    'role', COALESCE((SELECT role::text FROM public.user_roles WHERE user_id = auth.uid()), 'member'),
    'mfa_required', public.flag_on('require_admin_mfa'),
    'aal', COALESCE(auth.jwt() ->> 'aal', 'aal1'));
$$;

-- ---------------------------------------------------------------------------
-- 3. Phone verification (Supabase Auth sends and checks the OTP)
-- ---------------------------------------------------------------------------
ALTER TABLE public.user_contacts_private ADD COLUMN IF NOT EXISTS phone_verified_at timestamptz;

CREATE OR REPLACE FUNCTION public.last10(p text) RETURNS text
LANGUAGE sql IMMUTABLE AS $$ SELECT right(regexp_replace(COALESCE(p, ''), '\D', '', 'g'), 10) $$;

-- The verified mark must match a phone that Supabase Auth has confirmed for this account.
CREATE OR REPLACE FUNCTION public.guard_phone_verification() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_ok boolean;
BEGIN
  IF auth.uid() IS NULL OR public.is_super_admin() THEN RETURN NEW; END IF;
  SELECT u.phone_confirmed_at IS NOT NULL AND public.last10(u.phone) = public.last10(NEW.phone)
         AND length(public.last10(NEW.phone)) = 10
    INTO v_ok FROM auth.users u WHERE u.id = NEW.user_id;
  IF TG_OP = 'UPDATE' AND public.last10(NEW.phone) <> public.last10(OLD.phone) THEN
    NEW.phone_verified_at := NULL;  -- a new number needs a new OTP
  END IF;
  IF NEW.phone_verified_at IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.phone_verified_at IS DISTINCT FROM OLD.phone_verified_at)
     AND NOT COALESCE(v_ok, false) THEN
    RAISE EXCEPTION 'phone_not_verified: verify this number with the OTP first' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_guard_phone_verification BEFORE INSERT OR UPDATE ON public.user_contacts_private
FOR EACH ROW EXECUTE FUNCTION public.guard_phone_verification();

-- Called by the app after verifyOtp succeeds.
CREATE OR REPLACE FUNCTION public.sync_my_phone_verification() RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_at timestamptz;
BEGIN
  SELECT u.phone_confirmed_at INTO v_at FROM auth.users u JOIN public.user_contacts_private c ON c.user_id = u.id
  WHERE u.id = auth.uid() AND public.last10(u.phone) = public.last10(c.phone) AND length(public.last10(c.phone)) = 10;
  IF v_at IS NULL THEN RETURN false; END IF;
  UPDATE public.user_contacts_private SET phone_verified_at = v_at WHERE user_id = auth.uid() AND phone_verified_at IS NULL;
  RETURN true;
END $$;

-- With the flag on, a profile cannot go to review without a verified phone.
CREATE OR REPLACE FUNCTION public.require_verified_phone() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.is_staff() AND public.flag_on('require_phone_otp')
     AND NEW.status = 'submitted_for_review' AND OLD.status IS DISTINCT FROM NEW.status
     AND NOT EXISTS (SELECT 1 FROM public.user_contacts_private WHERE user_id = NEW.id AND phone_verified_at IS NOT NULL) THEN
    RAISE EXCEPTION 'phone_verification_required: verify your phone number before sending your profile for review';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_require_verified_phone BEFORE UPDATE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.require_verified_phone();

-- ---------------------------------------------------------------------------
-- 4. ID verification (KYC). The document is deleted after the decision; only the outcome is kept.
-- ---------------------------------------------------------------------------
ALTER TABLE public.kyc_verifications ADD COLUMN IF NOT EXISTS document_type text
  CHECK (document_type IN ('aadhaar_masked', 'pan', 'voter_id', 'passport', 'driving_licence'));
ALTER TABLE public.kyc_verifications ADD COLUMN IF NOT EXISTS document_path text;
ALTER TABLE public.kyc_verifications ADD COLUMN IF NOT EXISTS decision_reason text;
CREATE INDEX IF NOT EXISTS idx_kyc_pending ON public.kyc_verifications (created_at) WHERE status = 'pending';

CREATE OR REPLACE FUNCTION public.submit_kyc(p_document_type text, p_path text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid()) THEN
    RAISE EXCEPTION 'forbidden: create your profile first' USING ERRCODE = '42501';
  END IF;
  IF p_path !~ ('^' || auth.uid()::text || '/[A-Za-z0-9-]+\.(jpg|jpeg|png|webp|pdf)$') THEN
    RAISE EXCEPTION 'invalid_path: document must be stored in your own folder';
  END IF;
  IF EXISTS (SELECT 1 FROM public.kyc_verifications WHERE user_id = auth.uid() AND status IN ('pending', 'verified')) THEN
    RAISE EXCEPTION 'duplicate_kyc: your ID is already submitted or verified';
  END IF;
  INSERT INTO public.kyc_verifications(user_id, status, document_type, document_path)
  VALUES (auth.uid(), 'pending', p_document_type, p_path);
END $$;

-- Returns the stored file path so the Admin app can delete the file right after the decision.
CREATE OR REPLACE FUNCTION public.admin_review_kyc(p_id uuid, p_decision text, p_reason text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  k public.kyc_verifications;
  v_reason text := NULLIF(btrim(COALESCE(p_reason, '')), '');
BEGIN
  SELECT * INTO k FROM public.kyc_verifications WHERE id = p_id FOR UPDATE;
  IF NOT public.is_profile_reviewer() OR k.id IS NULL OR k.user_id = auth.uid() THEN
    RAISE EXCEPTION 'forbidden: you cannot review this ID' USING ERRCODE = '42501';
  END IF;
  IF k.status <> 'pending' THEN RAISE EXCEPTION 'finished: this ID was already reviewed'; END IF;
  IF p_decision NOT IN ('verified', 'rejected', 'underage_flagged') THEN RAISE EXCEPTION 'invalid_decision'; END IF;
  IF p_decision <> 'verified' AND v_reason IS NULL THEN RAISE EXCEPTION 'reason_required: say why'; END IF;
  UPDATE public.kyc_verifications SET status = p_decision, reviewed_by = auth.uid(), reviewed_at = now(),
    decision_reason = v_reason, document_path = NULL, purged_at = now()
  WHERE id = p_id;
  IF p_decision = 'verified' THEN
    UPDATE public.profiles SET kyc_verified = true WHERE id = k.user_id;
  ELSIF p_decision = 'underage_flagged' THEN
    UPDATE public.profiles SET kyc_verified = false, status = 'suspended' WHERE id = k.user_id;
  END IF;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'kyc_' || p_decision, 'kyc_verification', p_id, jsonb_build_object('user_id', k.user_id, 'reason', v_reason));
  RETURN k.document_path;
END $$;

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('kyc-documents', 'kyc-documents', false, 5242880, ARRAY['image/jpeg', 'image/png', 'image/webp', 'application/pdf'])
ON CONFLICT (id) DO UPDATE SET public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

CREATE POLICY "kyc_docs_upload_own" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'kyc-documents' AND split_part(name, '/', 1) = auth.uid()::text);
CREATE POLICY "kyc_docs_read_reviewer" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'kyc-documents' AND public.is_profile_reviewer());
CREATE POLICY "kyc_docs_delete_reviewer" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'kyc-documents' AND public.is_profile_reviewer());

-- ---------------------------------------------------------------------------
-- 5. Account deletion: a super admin erases the member's personal data.
--    History rows (requests, reports, logs) stay but point to an anonymous profile.
-- ---------------------------------------------------------------------------
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS deletion_requested_at timestamptz;

CREATE OR REPLACE FUNCTION public.stamp_deletion_request() RETURNS trigger
LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF NEW.status = 'deletion_requested' AND OLD.status IS DISTINCT FROM 'deletion_requested' THEN
    NEW.deletion_requested_at := now();
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_stamp_deletion_request BEFORE UPDATE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.stamp_deletion_request();

-- Returns the storage files (photos and ID documents) that the Admin app must remove.
CREATE OR REPLACE FUNCTION public.admin_process_deletion(p_profile uuid, p_note text DEFAULT NULL)
RETURNS TABLE (bucket text, path text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  p public.profiles;
BEGIN
  SELECT * INTO p FROM public.profiles WHERE id = p_profile FOR UPDATE;
  IF NOT public.is_super_admin() OR p.id IS NULL OR p.id = auth.uid() THEN
    RAISE EXCEPTION 'forbidden: only a super admin can delete another account' USING ERRCODE = '42501';
  END IF;
  IF p.status <> 'deletion_requested' THEN
    RAISE EXCEPTION 'not_requested: the member has not asked for deletion';
  END IF;

  RETURN QUERY
    SELECT 'profile-photos'::text, ph.storage_path FROM public.profile_photos ph WHERE ph.profile_id = p_profile AND ph.deleted_at IS NULL
    UNION ALL
    SELECT 'kyc-documents'::text, k.document_path FROM public.kyc_verifications k WHERE k.user_id = p_profile AND k.document_path IS NOT NULL;

  UPDATE public.profile_photos SET deleted_at = now(), is_primary = false WHERE profile_id = p_profile AND deleted_at IS NULL;
  UPDATE public.kyc_verifications SET document_path = NULL, purged_at = now() WHERE user_id = p_profile;
  UPDATE public.photo_access_grants SET revoked_at = now()
  WHERE revoked_at IS NULL AND (photo_owner_id = p_profile OR viewer_id = p_profile);
  UPDATE public.contact_requests SET status = 'closed'
  WHERE (requester_id = p_profile OR target_id = p_profile)
    AND status NOT IN ('second_party_declined','expired','closed','cancelled','introduction_completed','marriage_confirmed');

  DELETE FROM public.profile_biodata WHERE profile_id = p_profile;
  DELETE FROM public.profile_health_private WHERE profile_id = p_profile;
  DELETE FROM public.profile_addresses WHERE profile_id = p_profile;
  DELETE FROM public.profile_coordinates WHERE profile_id = p_profile;
  DELETE FROM public.partner_preferences WHERE profile_id = p_profile;
  DELETE FROM public.user_availability WHERE profile_id = p_profile;
  DELETE FROM public.saved_searches WHERE profile_id = p_profile;
  DELETE FROM public.profile_exclusions WHERE profile_id = p_profile;
  DELETE FROM public.family_share_links WHERE profile_id = p_profile;
  DELETE FROM public.shortlists WHERE owner_id = p_profile OR target_id = p_profile;
  DELETE FROM public.blocks WHERE blocker_id = p_profile OR blocked_id = p_profile;
  DELETE FROM public.contact_request_admin_notes WHERE request_id IN
    (SELECT id FROM public.contact_requests WHERE requester_id = p_profile OR target_id = p_profile);

  UPDATE public.user_contacts_private SET legal_name = 'Deleted member', email = 'deleted-' || p_profile || '@invalid.milora',
    phone = '0000000000', dob = DATE '1900-01-01', phone_verified_at = NULL
  WHERE user_id = p_profile;
  UPDATE public.profiles SET status = 'deleted', display_name = 'Deleted member', city_town = 'Deleted', district = 'Deleted',
    locality_public = NULL, has_approved_photo = false, kyc_verified = false
  WHERE id = p_profile;

  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'account_deleted', 'profile', p_profile,
          jsonb_build_object('public_code', p.public_code, 'requested_at', p.deletion_requested_at, 'note', NULLIF(btrim(COALESCE(p_note, '')), '')));
END $$;

-- Super admin can also undo a deletion request (for example if the member changes their mind by phone).
CREATE OR REPLACE FUNCTION public.admin_cancel_deletion(p_profile uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  p public.profiles;
BEGIN
  SELECT * INTO p FROM public.profiles WHERE id = p_profile FOR UPDATE;
  IF NOT public.is_super_admin() OR p.id IS NULL OR p.id = auth.uid() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF p.status <> 'deletion_requested' THEN RAISE EXCEPTION 'not_requested'; END IF;
  UPDATE public.profiles SET status = CASE WHEN approved_at IS NOT NULL THEN 'approved' ELSE 'profile_incomplete' END::public.account_status,
    deletion_requested_at = NULL
  WHERE id = p_profile;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id) VALUES (auth.uid(), 'deletion_cancelled', 'profile', p_profile);
END $$;

DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['flag_on(text)', 'my_staff_access()', 'sync_my_phone_verification()', 'submit_kyc(text, text)',
    'admin_review_kyc(uuid, text, text)', 'admin_process_deletion(uuid, text)', 'admin_cancel_deletion(uuid)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%s TO authenticated', f);
  END LOOP;
END $$;
