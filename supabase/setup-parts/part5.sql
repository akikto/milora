-- MiLora database setup, PART 5 of 5. Run parts in order: 1, 2, 3, 4, 5. Paste the whole part, press Run, wait for Success.
-- Already ran parts 1-4 before December 2026? Run only this part.
-- 20260120000000_fixes_and_member_tools.sql
-- Bug fixes found in review (Dec 2026) and new member tools.
-- Fixes:
--   1. Admin review could change a deleted account or a pending deletion request (e.g. "Reject" brought a deleted account back).
--   2. A member could move a deleted account, or a pending deletion request, to "deactivated"; and when the
--      saved "status before deletion" was empty, a member could leave a deletion request for ANY status (even approved).
--   3. Blocking a member left open contact requests between the two running.
--   4. Admin could keep working a request after one side was suspended or deleted; "marriage confirmed" was not treated as finished.
--   5. Ages shown in Discover never changed after the profile was saved (a member stayed 25 for years).
-- New:
--   6. Matchmakers can close every request that is past its expiry in one step.
--   7. Shortlist gets a private note per profile.
--   8. Profile cards carry approved_at so Discover can sort by newest.

-- ============================================================================
-- 1. Admin review: no decisions on deleted accounts or pending deletion requests
-- ============================================================================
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
  -- Deletion is handled only by a super admin (Erase / Cancel deletion).
  IF v_before.status IN ('deleted', 'deletion_requested') THEN
    RAISE EXCEPTION 'invalid_transition: this account is % and cannot be reviewed', replace(v_before.status::text, '_', ' ');
  END IF;
  IF v_before.status = p_decision THEN
    RAISE EXCEPTION 'invalid_transition: the profile is already %', replace(p_decision::text, '_', ' ');
  END IF;
  IF p_decision = 'approved' AND v_before.status NOT IN
     ('submitted_for_review','under_admin_review','changes_requested','suspended','rejected') THEN
    RAISE EXCEPTION 'invalid_transition: cannot approve from %', replace(v_before.status::text, '_', ' ');
  END IF;
  IF p_decision = 'changes_requested' AND v_before.status = 'profile_incomplete' THEN
    RAISE EXCEPTION 'invalid_transition: the member has not submitted the profile yet';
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

-- ============================================================================
-- 2. Profile guard (same as 20260119) with one change: "deactivated" is not allowed
--    from deleted, deletion_requested or suspended.
-- ============================================================================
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
      IF NEW.status <> OLD.status AND (NOT (
           (OLD.status IN ('profile_incomplete','changes_requested') AND NEW.status = 'submitted_for_review')
        OR (OLD.status = 'approved' AND NEW.status = 'paused')
        OR (OLD.status = 'paused' AND NEW.status = 'approved' AND OLD.approved_at IS NOT NULL)
        OR (NEW.status = 'deactivated' AND OLD.status NOT IN ('suspended', 'deleted', 'deletion_requested'))
        OR (NEW.status = 'deletion_requested' AND OLD.status <> 'deleted')
        -- A member may take back a deletion request, but only to the exact status they had before.
        -- (A NULL earlier status used to let the check pass for any target status.)
        OR (OLD.status = 'deletion_requested' AND OLD.status_before_deletion IS NOT NULL
            AND NEW.status = OLD.status_before_deletion))) IS NOT FALSE THEN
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

-- ============================================================================
-- 3. Blocking closes open contact requests between the two members
-- ============================================================================
CREATE OR REPLACE FUNCTION public.close_requests_on_block() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE public.contact_requests SET status = 'closed'
  WHERE ((requester_id = NEW.blocker_id AND target_id = NEW.blocked_id)
      OR (requester_id = NEW.blocked_id AND target_id = NEW.blocker_id))
    AND status NOT IN ('second_party_declined','expired','closed','cancelled','introduction_completed','marriage_confirmed');
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_close_requests_on_block ON public.blocks;
CREATE TRIGGER trg_close_requests_on_block AFTER INSERT ON public.blocks
FOR EACH ROW EXECUTE FUNCTION public.close_requests_on_block();

-- ============================================================================
-- 4. Admin request steps: stop if one side is no longer active
-- ============================================================================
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
  IF r.status IN ('second_party_declined','expired','closed','cancelled','introduction_completed','marriage_confirmed') THEN
    RAISE EXCEPTION 'finished: this request is already %', replace(r.status::text, '_', ' ');
  END IF;
  IF p_action <> 'close' AND r.expires_at <= now() THEN RAISE EXCEPTION 'expired: close this request'; END IF;
  IF p_action <> 'close' AND EXISTS (
       SELECT 1 FROM public.profiles WHERE id IN (r.requester_id, r.target_id)
         AND status IN ('suspended', 'deactivated', 'deletion_requested', 'deleted')) THEN
    RAISE EXCEPTION 'party_unavailable: one member is suspended, deactivated or leaving; close this request';
  END IF;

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

-- ============================================================================
-- 5 + 8. Profile cards: age worked out from the date of birth today (India date),
--        and approved_at added at the end for "Newest first".
-- ============================================================================
CREATE OR REPLACE VIEW public.public_profile_cards
WITH (security_barrier = true, security_invoker = false) AS
SELECT
  p.id,
  p.public_code,
  p.display_name,
  p.gender,
  COALESCE(DATE_PART('year', AGE((now() AT TIME ZONE 'Asia/Kolkata')::date, c.dob))::int, p.age_years) AS age_years,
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
  CASE WHEN b.show_astro THEN b.astro_optional ELSE NULL END AS astro_public,
  b.institution,
  b.siblings_summary,
  b.food_preference,
  b.hobbies,
  b.about_me,
  b.future_plans,
  b.expectations,
  p.approved_at
FROM public.profiles p
LEFT JOIN public.profile_biodata b ON b.profile_id = p.id
LEFT JOIN public.user_contacts_private c ON c.user_id = p.id
WHERE auth.uid() IS NOT NULL AND (p.id = auth.uid() OR public.is_staff()
  OR (p.status = 'approved' AND NOT public.is_blocked_between(auth.uid(), p.id)
    AND EXISTS (SELECT 1 FROM public.profiles me WHERE me.id = auth.uid() AND me.status = 'approved' AND me.gender <> p.gender)));

REVOKE ALL ON public.public_profile_cards FROM anon, authenticated;
GRANT SELECT ON public.public_profile_cards TO authenticated;

-- Keeps the stored age (used by Admin search and reports) up to date. Safe to run any time.
CREATE OR REPLACE FUNCTION public.refresh_member_ages() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_count int;
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.is_staff() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  UPDATE public.profiles p SET age_years = DATE_PART('year', AGE((now() AT TIME ZONE 'Asia/Kolkata')::date, c.dob))::int
  FROM public.user_contacts_private c
  WHERE c.user_id = p.id AND p.status <> 'deleted'
    AND p.age_years IS DISTINCT FROM DATE_PART('year', AGE((now() AT TIME ZONE 'Asia/Kolkata')::date, c.dob))::int;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END $$;
REVOKE ALL ON FUNCTION public.refresh_member_ages() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refresh_member_ages() TO authenticated;

-- If pg_cron is switched on (Supabase: Database > Extensions > pg_cron), run it every night at 00:05 India time.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.schedule('milora-refresh-ages', '35 18 * * *', 'SELECT public.refresh_member_ages()');
  END IF;
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'pg_cron schedule skipped: %', SQLERRM;
END $$;

-- ============================================================================
-- 6. Close every open request that is past its expiry (matchmaker or super admin)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_expire_requests() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_count int;
BEGIN
  IF NOT public.is_matchmaker() THEN
    RAISE EXCEPTION 'forbidden: matchmaker role required' USING ERRCODE = '42501';
  END IF;
  UPDATE public.contact_requests SET status = 'expired'
  WHERE expires_at <= now()
    AND status NOT IN ('second_party_declined','expired','closed','cancelled','introduction_completed','marriage_confirmed');
  GET DIAGNOSTICS v_count = ROW_COUNT;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, details)
  VALUES (auth.uid(), 'requests_expired', 'contact_request', jsonb_build_object('count', v_count));
  RETURN v_count;
END $$;
REVOKE ALL ON FUNCTION public.admin_expire_requests() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_expire_requests() TO authenticated;

-- ============================================================================
-- 7. Private note on a shortlisted profile (only the owner can read it)
-- ============================================================================
ALTER TABLE public.shortlists ADD COLUMN IF NOT EXISTS private_note text;
ALTER TABLE public.shortlists DROP CONSTRAINT IF EXISTS shortlists_private_note_len;
ALTER TABLE public.shortlists ADD CONSTRAINT shortlists_private_note_len CHECK (private_note IS NULL OR length(private_note) <= 200);

-- Availability note is read by Admin only; keep it short.
ALTER TABLE public.user_availability DROP CONSTRAINT IF EXISTS user_availability_note_len;
ALTER TABLE public.user_availability ADD CONSTRAINT user_availability_note_len CHECK (note IS NULL OR length(note) <= 200) NOT VALID;
ALTER TABLE public.user_availability DROP CONSTRAINT IF EXISTS user_availability_days_valid;
ALTER TABLE public.user_availability ADD CONSTRAINT user_availability_days_valid
  CHECK (days_of_week <@ ARRAY['mon','tue','wed','thu','fri','sat','sun']::text[]) NOT VALID;
