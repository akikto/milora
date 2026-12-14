-- Account deletion for every member, at any stage, with a safe way to take the request back.

-- 1. Remember the status a member had when they asked for deletion.
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS status_before_deletion public.account_status;

CREATE OR REPLACE FUNCTION public.stamp_deletion_request() RETURNS trigger
LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF NEW.status = 'deletion_requested' AND OLD.status IS DISTINCT FROM 'deletion_requested' THEN
    NEW.deletion_requested_at := now();
    NEW.status_before_deletion := OLD.status;
  ELSIF OLD.status = 'deletion_requested' AND NEW.status <> 'deletion_requested' THEN
    NEW.deletion_requested_at := NULL;
    NEW.status_before_deletion := NULL;
  END IF;
  RETURN NEW;
END $$;

-- 2. Profile guard (same as before) with two changes: a deleted account cannot ask again,
--    and a member can cancel a deletion request back to the earlier status only.
CREATE OR REPLACE FUNCTION public.guard_profile_mutations()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_dob date;
  v_age int;
  v_priv boolean := public.is_staff() AND NEW.id IS DISTINCT FROM auth.uid(); -- staff cannot act on own account
BEGIN
  SELECT dob INTO v_dob FROM public.user_contacts_private WHERE user_id = NEW.id;

  IF TG_OP = 'INSERT' THEN
    NEW.public_code := public.generate_unique_public_code(CASE WHEN NEW.gender = 'female' THEN 'BR' ELSE 'GR' END);
    IF NOT v_priv AND auth.uid() IS NOT NULL THEN
      NEW.status := 'profile_incomplete';
      NEW.kyc_verified := false;
      NEW.has_approved_photo := false;
      NEW.approved_at := NULL;
    END IF;
  ELSE
    IF NEW.public_code <> OLD.public_code THEN RAISE EXCEPTION 'public_code_immutable'; END IF;
    IF NOT public.is_super_admin() AND OLD.approved_at IS NOT NULL AND NEW.gender <> OLD.gender THEN
      RAISE EXCEPTION 'identity_lock_violation: Gender is immutable after approval';
    END IF;
    IF NOT v_priv AND auth.uid() IS NOT NULL THEN
      IF NEW.kyc_verified <> OLD.kyc_verified
         OR (NEW.has_approved_photo <> OLD.has_approved_photo
             AND NEW.has_approved_photo IS DISTINCT FROM public.profile_has_approved_photo(NEW.id))
         OR NEW.approved_at IS DISTINCT FROM OLD.approved_at THEN
        RAISE EXCEPTION 'privilege_escalation_denied: verification fields';
      END IF;
      IF NEW.status <> OLD.status AND NOT (
           (OLD.status IN ('profile_incomplete','changes_requested') AND NEW.status = 'submitted_for_review')
        OR (OLD.status = 'approved' AND NEW.status = 'paused')
        OR (OLD.status = 'paused' AND NEW.status = 'approved' AND OLD.approved_at IS NOT NULL)
        OR (NEW.status = 'deactivated' AND OLD.status <> 'suspended')
        OR (NEW.status = 'deletion_requested' AND OLD.status <> 'deleted')
        -- A member may take back a deletion request, but only to the exact status they had before.
        OR (OLD.status = 'deletion_requested' AND NEW.status = OLD.status_before_deletion)) THEN
        RAISE EXCEPTION 'privilege_escalation_denied: Invalid member status transition';
      END IF;
    END IF;
    NEW.updated_at := now();
  END IF;

  IF pg_trigger_depth() = 1 THEN  -- depth 2 = age sync from the contacts trigger
    IF v_dob IS NOT NULL THEN
      v_age := DATE_PART('year', AGE(CURRENT_DATE, v_dob))::int;
      IF v_age < (CASE WHEN NEW.gender = 'male' THEN 21 ELSE 18 END) THEN
        RAISE EXCEPTION 'minimum_age_violation';
      END IF;
      NEW.age_years := v_age;
    ELSIF auth.uid() IS NOT NULL AND NEW.status IN ('submitted_for_review','approved') THEN
      RAISE EXCEPTION 'date_of_birth_required';
    END IF;
  END IF;
  RETURN NEW;
END $$;

-- 3. Super admin cancel also restores the earlier status, so a suspended member stays suspended.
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
  UPDATE public.profiles SET status = COALESCE(p.status_before_deletion,
    CASE WHEN p.approved_at IS NOT NULL THEN 'approved' ELSE 'profile_incomplete' END::public.account_status)
  WHERE id = p_profile;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id) VALUES (auth.uid(), 'deletion_cancelled', 'profile', p_profile);
END $$;

-- 4. Erasing an account also removes notifications, device tokens and session records.
CREATE OR REPLACE FUNCTION public.erase_member_extras() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status = 'deleted' AND OLD.status IS DISTINCT FROM 'deleted' THEN
    DELETE FROM public.notifications WHERE user_id = NEW.id;
    DELETE FROM public.push_devices WHERE user_id = NEW.id;
    DELETE FROM public.user_sessions WHERE user_id = NEW.id;
    NEW.status_before_deletion := NULL;
    NEW.state := 'Deleted';
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_erase_member_extras ON public.profiles;
CREATE TRIGGER trg_erase_member_extras BEFORE UPDATE OF status ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.erase_member_extras();

-- 5. Closing the sign-in account also ends every session and removes two-factor and profile metadata.
--    Called by the admin-close-auth-user Edge Function with the service role.
CREATE OR REPLACE FUNCTION public.clear_deleted_auth_phone(p_profile uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_profile AND status = 'deleted') THEN
    RAISE EXCEPTION 'not_erased: erase the member data first';
  END IF;
  UPDATE auth.users SET phone = NULL, phone_confirmed_at = NULL, raw_user_meta_data = '{}'::jsonb WHERE id = p_profile;
  IF to_regclass('auth.refresh_tokens') IS NOT NULL THEN
    EXECUTE 'DELETE FROM auth.refresh_tokens WHERE user_id = $1' USING p_profile::text;
  END IF;
  IF to_regclass('auth.sessions') IS NOT NULL THEN
    EXECUTE 'DELETE FROM auth.sessions WHERE user_id = $1' USING p_profile;
  END IF;
  IF to_regclass('auth.mfa_factors') IS NOT NULL THEN
    EXECUTE 'DELETE FROM auth.mfa_factors WHERE user_id = $1' USING p_profile;
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.clear_deleted_auth_phone(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.clear_deleted_auth_phone(uuid) TO service_role;
