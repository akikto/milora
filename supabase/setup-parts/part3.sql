-- MiLora database setup, PART 3 of 5. Run parts in order: 1, 2, 3, 4, 5. Paste the whole part, press Run, wait for Success.

-- 20260101000001_security_fixes.sql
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

-- 20260102000000_admin_profile_review.sql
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

-- 20260103000000_manual_plan_activation.sql
-- Plans are paid outside the app. A super admin activates them after verifying the payment.
CREATE OR REPLACE FUNCTION public.admin_set_plan(p_profile_id uuid, p_tier public.membership_tier, p_payment_ref text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_days int;
  v_ref text := NULLIF(btrim(COALESCE(p_payment_ref, '')), '');
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_super_admin() OR auth.uid() = p_profile_id THEN
    RAISE EXCEPTION 'forbidden: only a super admin can set another member''s plan' USING ERRCODE = '42501';
  END IF;
  IF p_tier <> 'free' AND v_ref IS NULL THEN
    RAISE EXCEPTION 'reference_required: enter the payment transaction ID';
  END IF;
  SELECT validity_days INTO v_days FROM public.membership_plans WHERE tier = p_tier;
  UPDATE public.subscriptions SET status = 'cancelled' WHERE user_id = p_profile_id AND status = 'active';
  IF p_tier <> 'free' THEN
    INSERT INTO public.subscriptions(user_id, tier, status, source, ends_at)
    VALUES (p_profile_id, p_tier, 'active', 'admin_grant', now() + make_interval(days => v_days));
  END IF;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'plan_set', 'profile', p_profile_id, jsonb_build_object('tier', p_tier, 'payment_ref', v_ref));
END $$;
REVOKE ALL ON FUNCTION public.admin_set_plan(uuid, public.membership_tier, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_set_plan(uuid, public.membership_tier, text) TO authenticated;

-- 20260104000000_discovery_and_requests.sql
-- Only approved members see approved profiles of the other gender.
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
  OR (p.status = 'approved' AND NOT public.is_blocked_between(auth.uid(), p.id)
    AND EXISTS (SELECT 1 FROM public.profiles me WHERE me.id = auth.uid() AND me.status = 'approved' AND me.gender <> p.gender)));

CREATE OR REPLACE FUNCTION public.enforce_request_rules() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_closed public.request_status[] := ARRAY['second_party_declined','expired','closed','cancelled','introduction_completed','marriage_confirmed']::public.request_status[];
  v_limit int;
  v_tier public.membership_tier;
BEGIN
  IF auth.uid() IS NULL OR public.is_staff() THEN RETURN NEW; END IF;
  PERFORM pg_advisory_xact_lock(hashtext(NEW.requester_id::text));
  IF (SELECT gender FROM public.profiles WHERE id = NEW.requester_id) =
     (SELECT gender FROM public.profiles WHERE id = NEW.target_id) THEN
    RAISE EXCEPTION 'not_accepting_requests: This profile is currently not accepting requests';
  END IF;
  IF NEW.preferred_date < (now() AT TIME ZONE 'Asia/Kolkata')::date THEN
    RAISE EXCEPTION 'invalid_date: Choose today or a later date';
  END IF;
  IF EXISTS (SELECT 1 FROM public.contact_requests WHERE requester_id = NEW.requester_id AND target_id = NEW.target_id
             AND status <> ALL (v_closed) AND expires_at > now()) THEN
    RAISE EXCEPTION 'duplicate_request: You already have an open request for this profile';
  END IF;
  SELECT tier INTO v_tier FROM public.subscriptions WHERE user_id = NEW.requester_id AND status = 'active' AND ends_at > now() LIMIT 1;
  SELECT max_pending_requests INTO v_limit FROM public.membership_plans WHERE tier = COALESCE(v_tier, 'free');
  IF (SELECT count(*) FROM public.contact_requests WHERE requester_id = NEW.requester_id
      AND status <> ALL (v_closed) AND expires_at > now()) >= v_limit THEN
    RAISE EXCEPTION 'request_limit: Your plan allows % open requests', v_limit;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_enforce_request_rules BEFORE INSERT ON public.contact_requests
FOR EACH ROW EXECUTE FUNCTION public.enforce_request_rules();

-- Runs with the caller's rights, so row level security still applies.
CREATE OR REPLACE FUNCTION public.send_contact_request(p_target uuid, p_channel text, p_date date, p_time time, p_note text DEFAULT NULL)
RETURNS text LANGUAGE plpgsql SECURITY INVOKER SET search_path = public AS $$
DECLARE
  v_id uuid;
  v_code text;
BEGIN
  INSERT INTO public.contact_requests(request_code, requester_id, target_id, preferred_channel, preferred_date, preferred_time)
  VALUES ('pending', auth.uid(), p_target, p_channel, p_date, p_time) RETURNING id, request_code INTO v_id, v_code;
  IF NULLIF(btrim(p_note), '') IS NOT NULL THEN
    INSERT INTO public.contact_request_admin_notes(request_id, requester_note) VALUES (v_id, left(btrim(p_note), 300));
  END IF;
  RETURN v_code;
END $$;
REVOKE ALL ON FUNCTION public.send_contact_request(uuid, text, date, time, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.send_contact_request(uuid, text, date, time, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.cancel_my_request(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  UPDATE public.contact_requests SET status = 'cancelled'
  WHERE id = p_id AND requester_id = auth.uid()
    AND status NOT IN ('second_party_declined','expired','closed','cancelled','introduction_completed','marriage_confirmed');
  IF NOT FOUND THEN RAISE EXCEPTION 'not_cancellable: This request cannot be cancelled'; END IF;
END $$;
REVOKE ALL ON FUNCTION public.cancel_my_request(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_my_request(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.block_staff_self_review() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_changed boolean := NEW.approved_at IS DISTINCT FROM OLD.approved_at
    OR NEW.kyc_verified <> OLD.kyc_verified OR NEW.has_approved_photo <> OLD.has_approved_photo;
BEGIN
  -- Members are handled by guard_profile_mutations.
  IF auth.uid() IS NULL OR NOT public.is_staff() THEN RETURN NEW; END IF;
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

-- 20260105000000_pin_search_and_matchmaking.sql
-- PIN search returns ids only. The PIN itself stays private.
CREATE OR REPLACE FUNCTION public.profile_ids_by_pin(p_pin text) RETURNS SETOF uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT p.id FROM public.profiles p
  JOIN public.profile_addresses a ON a.profile_id = p.id
  JOIN public.profiles me ON me.id = auth.uid() AND me.status = 'approved'
  WHERE p_pin ~ '^[0-9]{6}$' AND a.pin_code = p_pin AND p.status = 'approved'
    AND p.gender <> me.gender AND NOT public.is_blocked_between(me.id, p.id);
$$;
REVOKE ALL ON FUNCTION public.profile_ids_by_pin(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.profile_ids_by_pin(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.is_matchmaker() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT public.current_app_role() IN ('matchmaker_admin', 'super_admin');
$$;
DROP POLICY "requests_update_staff" ON public.contact_requests;
CREATE POLICY "requests_update_matchmaker" ON public.contact_requests FOR UPDATE
  USING (public.is_matchmaker()) WITH CHECK (public.is_matchmaker());

CREATE OR REPLACE FUNCTION public.admin_request_action(
  p_id uuid, p_version int, p_action text, p_note text DEFAULT NULL, p_when timestamptz DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  r public.contact_requests;
  v_note text := NULLIF(btrim(COALESCE(p_note, '')), '');
  v_next public.request_status;
BEGIN
  SELECT * INTO r FROM public.contact_requests WHERE id = p_id FOR UPDATE;
  IF NOT public.is_matchmaker() OR r.id IS NULL OR auth.uid() IN (r.requester_id, r.target_id) THEN
    RAISE EXCEPTION 'forbidden: you cannot act on this request' USING ERRCODE = '42501';
  END IF;
  IF r.version <> p_version THEN RAISE EXCEPTION 'stale: reload the request and try again'; END IF;
  IF r.status IN ('second_party_declined','expired','closed','cancelled','introduction_completed') THEN
    RAISE EXCEPTION 'finished: this request is already %', r.status;
  END IF;
  IF p_action <> 'close' AND r.expires_at <= now() THEN RAISE EXCEPTION 'expired: close this request'; END IF;

  v_next := CASE
    WHEN p_action = 'start' AND r.status IN ('submitted','pending_admin_review') THEN 'requester_contact_pending'
    WHEN p_action = 'requester_yes' AND r.status IN ('submitted','pending_admin_review','requester_contact_pending') THEN 'requester_verified'
    WHEN p_action = 'ask_second' AND r.status = 'requester_verified' THEN 'waiting_for_second_party_consent'
    WHEN p_action = 'second_yes' AND r.status = 'waiting_for_second_party_consent' THEN 'second_party_accepted'
    WHEN p_action = 'second_no' AND r.status = 'waiting_for_second_party_consent' THEN 'second_party_declined'
    WHEN p_action = 'reconfirmed' AND r.status = 'second_party_accepted' THEN 'mutual_consent_confirmed'
    WHEN p_action = 'schedule' AND r.status = 'mutual_consent_confirmed' AND p_when > now() THEN 'introduction_scheduled'
    WHEN p_action = 'complete' AND r.status = 'introduction_scheduled' THEN 'introduction_completed'
    WHEN p_action = 'close' AND v_note IS NOT NULL THEN 'closed'
  END;
  IF v_next IS NULL THEN RAISE EXCEPTION 'invalid_step: that action is not allowed now'; END IF;

  UPDATE public.contact_requests SET status = v_next, assigned_admin_id = auth.uid(),
    requester_consented_at = CASE WHEN p_action = 'requester_yes' THEN now() ELSE requester_consented_at END,
    target_consented_at = CASE WHEN p_action = 'second_yes' THEN now() ELSE target_consented_at END,
    expires_at = now() + interval '14 days'
  WHERE id = p_id;
  IF p_action = 'schedule' THEN
    INSERT INTO public.introductions(request_id, scheduled_at, coordinator_id) VALUES (p_id, p_when, auth.uid());
  ELSIF p_action = 'complete' THEN
    UPDATE public.introductions SET completed_at = now() WHERE request_id = p_id;
  END IF;
  IF v_note IS NOT NULL THEN
    INSERT INTO public.contact_request_admin_notes(request_id, admin_internal_notes) VALUES (p_id, p_action || ': ' || v_note)
    ON CONFLICT (request_id) DO UPDATE SET
      admin_internal_notes = concat_ws(E'\n', contact_request_admin_notes.admin_internal_notes, excluded.admin_internal_notes);
  END IF;
END $$;
REVOKE ALL ON FUNCTION public.admin_request_action(uuid, int, text, text, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_request_action(uuid, int, text, text, timestamptz) TO authenticated;

-- 20260106000000_search_indexes.sql
-- Indexes that support the Discover filters (server-side search with pagination).
CREATE INDEX IF NOT EXISTS idx_profiles_search_location ON public.profiles (state, district) WHERE status = 'approved';
CREATE INDEX IF NOT EXISTS idx_profiles_search_age ON public.profiles (age_years) WHERE status = 'approved';
CREATE INDEX IF NOT EXISTS idx_biodata_height ON public.profile_biodata (height_cm);
CREATE INDEX IF NOT EXISTS idx_biodata_marital ON public.profile_biodata (marital_status);
CREATE INDEX IF NOT EXISTS idx_addresses_pin ON public.profile_addresses (pin_code);

-- 20260107000000_admin_dashboard.sql
-- Admin dashboard: statistics, member search and follow-up queue support.

-- Dashboard numbers. Every staff role may read them; they contain counts only, no personal data.
-- Date range is inclusive and measured in India time (Asia/Kolkata).
CREATE OR REPLACE FUNCTION public.admin_dashboard_stats(p_from date DEFAULT NULL, p_to date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_today date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
  v_from timestamptz;
  v_to timestamptz;
  v_closed public.request_status[] := ARRAY['second_party_declined','expired','closed','cancelled',
    'introduction_completed','marriage_confirmed']::public.request_status[];
BEGIN
  IF auth.uid() IS NULL OR NOT (public.is_staff() OR public.is_auditor()) THEN
    RAISE EXCEPTION 'forbidden: staff only' USING ERRCODE = '42501';
  END IF;
  v_from := (COALESCE(p_from, v_today - 29)::timestamp) AT TIME ZONE 'Asia/Kolkata';
  v_to := ((COALESCE(p_to, v_today) + 1)::timestamp) AT TIME ZONE 'Asia/Kolkata';
  IF v_to <= v_from THEN RAISE EXCEPTION 'invalid_range: the start date must be on or before the end date'; END IF;

  RETURN jsonb_build_object(
    'range_from', (v_from AT TIME ZONE 'Asia/Kolkata')::date,
    'range_to', ((v_to AT TIME ZONE 'Asia/Kolkata')::date - 1),
    'members_total', (SELECT count(*) FROM public.profiles WHERE status <> 'deleted'),
    'by_status', (SELECT COALESCE(jsonb_object_agg(status, n), '{}'::jsonb)
                  FROM (SELECT status, count(*) AS n FROM public.profiles GROUP BY status) s),
    'new_registrations', (SELECT count(*) FROM public.profiles WHERE created_at >= v_from AND created_at < v_to),
    'approved_in_range', (SELECT count(*) FROM public.profiles WHERE approved_at >= v_from AND approved_at < v_to),
    'active_plans', (SELECT COALESCE(jsonb_object_agg(tier, n), '{}'::jsonb)
                     FROM (SELECT tier, count(DISTINCT user_id) AS n FROM public.subscriptions
                           WHERE status = 'active' AND ends_at > now() GROUP BY tier) t),
    'requests_new', (SELECT count(*) FROM public.contact_requests WHERE created_at >= v_from AND created_at < v_to),
    'requests_open', (SELECT count(*) FROM public.contact_requests WHERE status <> ALL (v_closed) AND expires_at > now()),
    'requests_unassigned', (SELECT count(*) FROM public.contact_requests
                            WHERE status <> ALL (v_closed) AND expires_at > now() AND assigned_admin_id IS NULL),
    'requests_past_expiry', (SELECT count(*) FROM public.contact_requests WHERE status <> ALL (v_closed) AND expires_at <= now()),
    'introductions_in_range', (SELECT count(*) FROM public.introductions WHERE completed_at >= v_from AND completed_at < v_to),
    'followups_due_today', (SELECT count(*) FROM public.follow_up_tasks WHERE status = 'open'
                            AND (due_at AT TIME ZONE 'Asia/Kolkata')::date = v_today),
    'followups_overdue', (SELECT count(*) FROM public.follow_up_tasks WHERE status = 'open' AND due_at < now()),
    'reports_open', (SELECT count(*) FROM public.reports WHERE status IN ('open', 'reviewing')),
    'grievances_open', (SELECT count(*) FROM public.grievance_tickets WHERE status IN ('open', 'in_progress')),
    'grievances_past_sla', (SELECT count(*) FROM public.grievance_tickets
                            WHERE status IN ('open', 'in_progress') AND sla_due_at < now())
  );
END $$;
REVOKE ALL ON FUNCTION public.admin_dashboard_stats(date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_dashboard_stats(date, date) TO authenticated;

-- Member search for staff.
--   code, name, district: any staff role.
--   phone, email, pin: super admin only, and every matched member is written to admin_pii_access_logs.
CREATE OR REPLACE FUNCTION public.admin_search_members(
  p_field text, p_term text, p_status public.account_status DEFAULT NULL, p_limit int DEFAULT 25, p_offset int DEFAULT 0)
RETURNS TABLE (id uuid, public_code text, display_name text, gender public.gender_type, age_years int,
  district text, city_town text, status public.account_status, created_at timestamptz, total_count bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_term text := btrim(COALESCE(p_term, ''));
  v_digits text := regexp_replace(COALESCE(p_term, ''), '\D', '', 'g');
  v_private boolean := p_field IN ('phone', 'email', 'pin');
  v_limit int := LEAST(GREATEST(COALESCE(p_limit, 25), 1), 50);
  v_ids uuid[];
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION 'forbidden: staff only' USING ERRCODE = '42501';
  END IF;
  IF p_field NOT IN ('code', 'name', 'district', 'phone', 'email', 'pin') THEN
    RAISE EXCEPTION 'invalid_field: unknown search field';
  END IF;
  IF v_private AND NOT public.is_super_admin() THEN
    RAISE EXCEPTION 'forbidden: only a super admin can search by phone, email or PIN' USING ERRCODE = '42501';
  END IF;
  IF (p_field = 'phone' AND length(v_digits) < 6)
     OR (p_field = 'pin' AND v_digits !~ '^[0-9]{6}$')
     OR (p_field = 'email' AND length(v_term) < 3)
     OR (p_field IN ('code', 'name', 'district') AND length(v_term) < 2 AND p_status IS NULL) THEN
    RAISE EXCEPTION 'invalid_term: enter a longer search term';
  END IF;

  SELECT array_agg(p.id ORDER BY p.created_at DESC) INTO v_ids
  FROM public.profiles p
  LEFT JOIN public.user_contacts_private c ON c.user_id = p.id
  LEFT JOIN public.profile_addresses a ON a.profile_id = p.id
  WHERE (p_status IS NULL OR p.status = p_status)
    AND (v_term = '' OR CASE p_field
      WHEN 'code' THEN p.public_code ILIKE '%' || v_term || '%'
      WHEN 'name' THEN p.display_name ILIKE '%' || v_term || '%' OR c.legal_name ILIKE '%' || v_term || '%'
      WHEN 'district' THEN p.district ILIKE '%' || v_term || '%' OR p.city_town ILIKE '%' || v_term || '%'
      WHEN 'phone' THEN regexp_replace(c.phone, '\D', '', 'g') LIKE '%' || v_digits
      WHEN 'email' THEN c.email ILIKE '%' || v_term || '%'
      WHEN 'pin' THEN a.pin_code = v_digits
    END);

  v_ids := COALESCE(v_ids, '{}');
  IF v_private THEN
    INSERT INTO public.admin_pii_access_logs(admin_id, target_user_id, resource, reason)
    SELECT auth.uid(), x, 'member_search_' || p_field, 'Matched an Admin search'
    FROM unnest(v_ids[1 + GREATEST(p_offset, 0) : GREATEST(p_offset, 0) + v_limit]) x;
  END IF;

  RETURN QUERY
  SELECT p.id, p.public_code, p.display_name, p.gender, p.age_years, p.district, p.city_town, p.status, p.created_at,
    cardinality(v_ids)::bigint
  FROM unnest(v_ids[1 + GREATEST(p_offset, 0) : GREATEST(p_offset, 0) + v_limit]) WITH ORDINALITY u(pid, ord)
  JOIN public.profiles p ON p.id = u.pid
  ORDER BY u.ord;
END $$;
REVOKE ALL ON FUNCTION public.admin_search_members(text, text, public.account_status, int, int) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_search_members(text, text, public.account_status, int, int) TO authenticated;

-- Completing a follow-up stamps the completion time and the request history.
CREATE OR REPLACE FUNCTION public.stamp_follow_up() RETURNS trigger
LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF NEW.status = 'completed' AND OLD.status <> 'completed' THEN NEW.completed_at := now(); END IF;
  IF NEW.status = 'open' THEN NEW.completed_at := NULL; END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_stamp_follow_up ON public.follow_up_tasks;
CREATE TRIGGER trg_stamp_follow_up BEFORE UPDATE ON public.follow_up_tasks
FOR EACH ROW EXECUTE FUNCTION public.stamp_follow_up();

CREATE INDEX IF NOT EXISTS idx_follow_up_open_due ON public.follow_up_tasks (due_at) WHERE status = 'open';
CREATE INDEX IF NOT EXISTS idx_profiles_created ON public.profiles (created_at DESC);

