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
