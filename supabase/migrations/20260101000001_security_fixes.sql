-- MiLora: security fixes on top of 20260101000000_phase1_init.sql

-- 1. Supabase keeps pgcrypto in the "extensions" schema
ALTER FUNCTION public.generate_unique_public_code(text) SET search_path = public, extensions;
REVOKE EXECUTE ON FUNCTION public.generate_unique_public_code(text) FROM PUBLIC, anon, authenticated;

-- 2. Visitors (not logged in) get no table access
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon;

-- 3. Profile guard: no self-approval, age always checked against DOB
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
         OR NEW.has_approved_photo <> OLD.has_approved_photo
         OR NEW.approved_at IS DISTINCT FROM OLD.approved_at THEN
        RAISE EXCEPTION 'privilege_escalation_denied: verification fields';
      END IF;
      IF NEW.status <> OLD.status AND NOT (
           (OLD.status IN ('profile_incomplete','changes_requested') AND NEW.status = 'submitted_for_review')
        OR (OLD.status = 'approved' AND NEW.status = 'paused')
        OR (OLD.status = 'paused' AND NEW.status = 'approved' AND OLD.approved_at IS NOT NULL)
        OR (NEW.status = 'deactivated' AND OLD.status <> 'suspended')
        OR NEW.status = 'deletion_requested') THEN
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

-- 4. Members cannot pre-fill consent on a new request
CREATE OR REPLACE FUNCTION public.reset_new_request() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT public.is_staff() AND auth.uid() IS NOT NULL THEN
    NEW.requester_consented_at := NULL;
    NEW.target_consented_at := NULL;
    NEW.expires_at := now() + INTERVAL '14 days';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_reset_new_request BEFORE INSERT ON public.contact_requests
FOR EACH ROW EXECUTE FUNCTION public.reset_new_request();

DROP POLICY "requests_insert_requester" ON public.contact_requests;
CREATE POLICY "create_own_request" ON public.contact_requests FOR INSERT WITH CHECK (
  requester_id = auth.uid()
  AND NOT public.is_blocked_between(auth.uid(), target_id)
  AND EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid() AND status = 'approved')
  AND EXISTS (SELECT 1 FROM public.profiles WHERE id = target_id AND status = 'approved'));

-- 5. Members cannot self-approve photos or write admin notes
DROP POLICY "photos_insert_own" ON public.profile_photos;
CREATE POLICY "own_insert_photos" ON public.profile_photos FOR INSERT
  WITH CHECK (profile_id = auth.uid() AND review_status = 'pending' AND reviewed_by IS NULL);

-- 6. Other members read only the safe card view, never the full biodata row
DROP POLICY "biodata_select_visible" ON public.profile_biodata;
CREATE POLICY "biodata_select_visible" ON public.profile_biodata FOR SELECT
  USING (profile_id = auth.uid() OR public.is_staff());
CREATE OR REPLACE VIEW public.public_profile_cards
WITH (security_barrier = true, security_invoker = false) AS
SELECT
  p.id,
  p.public_code,
  p.display_name,
  p.gender,
  p.age_years,
  p.status,
  p.kyc_verified,
  p.country,
  p.state,
  p.district,
  p.city_town,
  p.locality_public,
  p.has_approved_photo,
  b.height_cm,
  b.marital_status,
  b.mother_tongue,
  b.spoken_languages,
  b.highest_qualification,
  b.occupation,
  b.employment_type,
  b.job_location,
  b.family_type,
  b.marriage_timeline,
  CASE WHEN b.show_community THEN b.community_optional ELSE NULL END AS community_public,
  CASE WHEN b.show_astro THEN b.astro_optional ELSE NULL END AS astro_public
FROM public.profiles p
LEFT JOIN public.profile_biodata b ON b.profile_id = p.id
WHERE auth.uid() IS NOT NULL AND (p.id = auth.uid() OR public.is_staff()
  OR (p.status = 'approved' AND NOT public.is_blocked_between(auth.uid(), p.id)));
REVOKE ALL ON public.public_profile_cards FROM anon, authenticated;
GRANT SELECT ON public.public_profile_cards TO authenticated;

-- 7. Block list cannot be probed for other people
CREATE OR REPLACE FUNCTION public.is_blocked_between(user_a uuid, user_b uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT (auth.uid() IS NULL OR auth.uid() IN (user_a, user_b) OR public.is_staff()) AND EXISTS (
    SELECT 1 FROM public.blocks
    WHERE (blocker_id = user_a AND blocked_id = user_b) OR (blocker_id = user_b AND blocked_id = user_a));
$$;
REVOKE EXECUTE ON FUNCTION public.is_blocked_between(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_blocked_between(uuid, uuid) TO authenticated, service_role;
