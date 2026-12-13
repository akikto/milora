-- Admin profile review: reviewer role, private notes, PII log hardening, atomic RPC
CREATE OR REPLACE FUNCTION public.is_profile_reviewer() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT public.current_app_role() IN ('reviewer_admin','matchmaker_admin','super_admin');
$$;

CREATE TABLE public.profile_review_notes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  reviewer_id uuid NOT NULL REFERENCES auth.users(id),
  from_status public.account_status NOT NULL,
  to_status public.account_status NOT NULL,
  reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (profile_id <> reviewer_id),
  CHECK (to_status = 'approved' OR (reason IS NOT NULL AND length(btrim(reason)) > 0))
);
ALTER TABLE public.profile_review_notes ENABLE ROW LEVEL SECURITY;
CREATE POLICY "review_notes_read" ON public.profile_review_notes FOR SELECT
  USING (public.is_profile_reviewer() OR public.is_auditor());
CREATE TRIGGER trg_immutable_profile_review_notes BEFORE UPDATE OR DELETE ON public.profile_review_notes
FOR EACH ROW EXECUTE FUNCTION public.prevent_append_only_mutation();

CREATE OR REPLACE FUNCTION public.block_staff_self_review() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_changed boolean := NEW.approved_at IS DISTINCT FROM OLD.approved_at
    OR NEW.kyc_verified <> OLD.kyc_verified OR NEW.has_approved_photo <> OLD.has_approved_photo;
BEGIN
  IF auth.uid() IS NULL THEN RETURN NEW; END IF;
  IF NEW.id = auth.uid() THEN
    IF v_changed OR (NEW.status <> OLD.status AND (
         NEW.status IN ('under_admin_review','rejected','changes_requested','suspended')
         OR (NEW.status = 'approved' AND OLD.status <> 'paused'))) THEN
      RAISE EXCEPTION 'self_review_forbidden' USING ERRCODE = '42501';
    END IF;
  ELSIF (v_changed OR NEW.status <> OLD.status) AND NOT public.is_profile_reviewer() THEN
    RAISE EXCEPTION 'forbidden: reviewer role required' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_block_staff_self_review BEFORE UPDATE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.block_staff_self_review();

CREATE OR REPLACE FUNCTION public.guard_pii_access_log_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF auth.uid() IS NOT NULL AND (NOT public.is_staff() OR NEW.admin_id <> auth.uid()) THEN
    RAISE EXCEPTION 'forbidden: invalid PII log entry' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_guard_pii_access_log_insert BEFORE INSERT ON public.admin_pii_access_logs
FOR EACH ROW EXECUTE FUNCTION public.guard_pii_access_log_insert();
CREATE TRIGGER trg_immutable_admin_pii_access_logs BEFORE UPDATE OR DELETE ON public.admin_pii_access_logs
FOR EACH ROW EXECUTE FUNCTION public.prevent_append_only_mutation();

CREATE OR REPLACE FUNCTION public.admin_review_profile(
  p_profile_id uuid, p_decision public.account_status, p_reason text DEFAULT NULL)
RETURNS public.profiles LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_reason text := NULLIF(btrim(COALESCE(p_reason, '')), '');
  v_before public.profiles;
  v_after public.profiles;
BEGIN
  IF v_actor IS NULL OR NOT public.is_profile_reviewer() OR v_actor = p_profile_id THEN
    RAISE EXCEPTION 'forbidden: not allowed to review this profile' USING ERRCODE = '42501';
  END IF;
  IF p_decision NOT IN ('approved','changes_requested','rejected','suspended') THEN
    RAISE EXCEPTION 'invalid_review_decision';
  END IF;
  IF p_decision <> 'approved' AND v_reason IS NULL THEN
    RAISE EXCEPTION 'reason_required: A reason is required';
  END IF;
  SELECT * INTO v_before FROM public.profiles WHERE id = p_profile_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'profile_not_found'; END IF;
  IF p_decision = 'approved' AND v_before.status NOT IN
     ('submitted_for_review','under_admin_review','changes_requested','suspended','rejected') THEN
    RAISE EXCEPTION 'invalid_transition: cannot approve from %', v_before.status;
  END IF;
  UPDATE public.profiles SET status = p_decision,
    approved_at = CASE WHEN p_decision = 'approved' THEN now() ELSE approved_at END
  WHERE id = p_profile_id RETURNING * INTO v_after;
  INSERT INTO public.profile_review_notes(profile_id, reviewer_id, from_status, to_status, reason)
  VALUES (p_profile_id, v_actor, v_before.status, p_decision, v_reason);
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (v_actor, 'profile_review_' || p_decision::text, 'profile', p_profile_id,
    jsonb_build_object('from_status', v_before.status, 'to_status', p_decision));
  RETURN v_after;
END $$;
REVOKE ALL ON FUNCTION public.admin_review_profile(uuid, public.account_status, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_review_profile(uuid, public.account_status, text) TO authenticated;
