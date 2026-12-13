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
