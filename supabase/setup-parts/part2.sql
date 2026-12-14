-- MiLora database setup, PART 2 of 5. Run parts in order: 1, 2, 3, 4, 5. Paste the whole part, press Run, wait for Success.

-- ----------------------------------------------------------------------------
-- 10. BUSINESS LOGIC TRIGGERS & SECURITY GUARDS
-- ----------------------------------------------------------------------------

-- A. Minimum Age Enforcement (Male >= 21, Female >= 18) & Identity Lock
CREATE OR REPLACE FUNCTION public.enforce_minimum_age_and_identity()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_gender public.gender_type;
  v_age INT;
BEGIN
  v_age := DATE_PART('year', AGE(CURRENT_DATE, NEW.dob))::INT;
  SELECT gender INTO v_gender FROM public.profiles WHERE id = NEW.user_id;

  IF v_gender = 'male' AND v_age < 21 THEN
    RAISE EXCEPTION 'minimum_age_violation: Male applicants must be at least 21 years old';
  ELSIF v_gender = 'female' AND v_age < 18 THEN
    RAISE EXCEPTION 'minimum_age_violation: Female applicants must be at least 18 years old';
  ELSIF v_age < 18 THEN
    RAISE EXCEPTION 'minimum_age_violation: Applicants must be at least 18 years old';
  END IF;

  IF TG_OP = 'UPDATE' AND NOT public.is_super_admin() THEN
    IF EXISTS (SELECT 1 FROM public.profiles WHERE id = NEW.user_id AND approved_at IS NOT NULL) THEN
      IF NEW.dob <> OLD.dob OR NEW.legal_name <> OLD.legal_name THEN
        RAISE EXCEPTION 'identity_lock_violation: Legal name and DOB are immutable after approval';
      END IF;
    END IF;
  END IF;

  UPDATE public.profiles SET age_years = v_age, updated_at = now() WHERE id = NEW.user_id;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_enforce_age_and_identity
BEFORE INSERT OR UPDATE ON public.user_contacts_private
FOR EACH ROW EXECUTE FUNCTION public.enforce_minimum_age_and_identity();

-- B. Profile Code Auto-Generation, Identity Lock & Privilege Guard
CREATE OR REPLACE FUNCTION public.guard_profile_mutations()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.public_code := public.generate_unique_public_code(
      CASE WHEN NEW.gender = 'female' THEN 'BR' ELSE 'GR' END
    );
    IF NOT public.is_staff() AND auth.uid() IS NOT NULL THEN
      NEW.status := 'profile_incomplete';
      NEW.kyc_verified := false;
      NEW.has_approved_photo := false;
      NEW.approved_at := NULL;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF NEW.public_code <> OLD.public_code THEN
      RAISE EXCEPTION 'public_code_immutable';
    END IF;

    IF NOT public.is_super_admin() AND OLD.approved_at IS NOT NULL AND NEW.gender <> OLD.gender THEN
      RAISE EXCEPTION 'identity_lock_violation: Gender is immutable after approval';
    END IF;

    IF NOT public.is_staff() AND auth.uid() IS NOT NULL THEN
      IF NEW.kyc_verified <> OLD.kyc_verified
         OR NEW.has_approved_photo <> OLD.has_approved_photo
         OR NEW.approved_at IS DISTINCT FROM OLD.approved_at THEN
        RAISE EXCEPTION 'privilege_escalation_denied: Cannot modify verification or approval fields';
      END IF;

      IF NEW.status <> OLD.status AND NEW.status NOT IN (
        'submitted_for_review', 'paused', 'approved', 'deactivated', 'deletion_requested'
      ) THEN
        RAISE EXCEPTION 'privilege_escalation_denied: Invalid member status transition';
      END IF;
      IF NEW.status = 'approved' AND OLD.status <> 'paused' THEN
        RAISE EXCEPTION 'privilege_escalation_denied: Only staff can approve a profile';
      END IF;
    END IF;

    NEW.updated_at := now();
    RETURN NEW;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_guard_profiles
BEFORE INSERT OR UPDATE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.guard_profile_mutations();

-- C. Photo Duplicate & Banned Hash Registry Guard (§9 & Acceptance Test #14)
CREATE OR REPLACE FUNCTION public.guard_photo_hash_uniqueness()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_existing_profile UUID;
  v_is_banned BOOLEAN;
BEGIN
  SELECT profile_id, is_banned
    INTO v_existing_profile, v_is_banned
  FROM public.photo_hashes
  WHERE perceptual_hash = NEW.perceptual_hash;

  IF FOUND THEN
    IF v_is_banned THEN
      RAISE EXCEPTION 'photo_hash_banned: This photo cannot be submitted';
    END IF;
    IF v_existing_profile IS NOT NULL AND v_existing_profile <> NEW.profile_id THEN
      RAISE EXCEPTION 'photo_hash_duplicate: This photo is already linked to another account';
    END IF;
  ELSE
    INSERT INTO public.photo_hashes (perceptual_hash, profile_id, is_banned)
    VALUES (NEW.perceptual_hash, NEW.profile_id, false);
  END IF;

  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_guard_photo_hash
BEFORE INSERT ON public.profile_photos
FOR EACH ROW EXECUTE FUNCTION public.guard_photo_hash_uniqueness();

-- D. Contact Request Code, Hold Check, Cooldown, Dual-Consent Gate & Optimistic Lock
CREATE OR REPLACE FUNCTION public.guard_contact_requests()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
DECLARE
  v_target_status public.account_status;
  v_cooldown_days INT;
BEGIN
  IF TG_OP = 'INSERT' THEN
    SELECT status INTO v_target_status FROM public.profiles WHERE id = NEW.target_id;

    IF v_target_status IS NULL OR v_target_status <> 'approved' THEN
      -- Generic response: never reveals 'in_conversation' status or partner (§10.3)
      RAISE EXCEPTION 'not_accepting_requests: This profile is currently not accepting requests';
    END IF;

    IF public.is_blocked_between(NEW.requester_id, NEW.target_id) THEN
      RAISE EXCEPTION 'not_accepting_requests: This profile is currently not accepting requests';
    END IF;

    SELECT COALESCE((value)::TEXT::INT, 90)
      INTO v_cooldown_days
    FROM public.app_settings
    WHERE key = 'decline_cooldown_days';

    IF EXISTS (
      SELECT 1 FROM public.contact_requests
      WHERE requester_id = NEW.requester_id
        AND target_id = NEW.target_id
        AND status = 'second_party_declined'
        AND updated_at > now() - make_interval(days => COALESCE(v_cooldown_days, 90))
    ) THEN
      RAISE EXCEPTION 'decline_cooldown_active: You cannot send a new request to this profile during the cooldown period';
    END IF;

    NEW.request_code := public.generate_unique_public_code('CR');
    NEW.version := 1;
    IF NOT public.is_staff() AND auth.uid() IS NOT NULL THEN
      NEW.status := 'submitted';
      NEW.target_consented_at := NULL;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF NEW.request_code <> OLD.request_code THEN
      RAISE EXCEPTION 'request_code_immutable';
    END IF;

    -- Optimistic concurrency version lock (maps to HTTP 409)
    IF NEW.version <> OLD.version THEN
      RAISE EXCEPTION 'stale_version_conflict: Contact request was modified by another staff member'
        USING ERRCODE = '40001';
    END IF;
    NEW.version := OLD.version + 1;

    -- Hard dual-consent gate
    IF NEW.status IN (
      'mutual_consent_confirmed',
      'introduction_scheduled',
      'introduction_completed',
      'in_conversation',
      'marriage_confirmed'
    ) THEN
      IF NEW.requester_consented_at IS NULL OR NEW.target_consented_at IS NULL THEN
        RAISE EXCEPTION 'dual_consent_required: Both parties must explicitly consent before %', NEW.status;
      END IF;
    END IF;

    NEW.updated_at := now();
    RETURN NEW;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_guard_contact_requests
BEFORE INSERT OR UPDATE ON public.contact_requests
FOR EACH ROW EXECUTE FUNCTION public.guard_contact_requests();

CREATE OR REPLACE FUNCTION public.log_contact_request_event()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $$
BEGIN
  IF TG_OP = 'INSERT' OR (TG_OP = 'UPDATE' AND NEW.status IS DISTINCT FROM OLD.status) THEN
    INSERT INTO public.contact_request_events (request_id, actor_id, from_status, to_status)
    VALUES (
      NEW.id,
      auth.uid(),
      CASE WHEN TG_OP = 'UPDATE' THEN OLD.status ELSE NULL END,
      NEW.status
    );
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_log_contact_request_event
AFTER INSERT OR UPDATE ON public.contact_requests
FOR EACH ROW EXECUTE FUNCTION public.log_contact_request_event();

-- E. Requester Note Contact Scan (§10.1 & Acceptance Test #16)
CREATE OR REPLACE FUNCTION public.scan_requester_note_for_contacts()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.requester_note IS NOT NULL AND (
    NEW.requester_note ~* '(\+?\d[\d\s\-]{7,}\d)' OR
    NEW.requester_note ~* '[A-Z0-9._%+-]+@[A-Z0-9.-]+' OR
    NEW.requester_note ~* '(https?://|www\.|wa\.me|t\.me)'
  ) THEN
    INSERT INTO public.trust_flags (profile_id, request_id, signal_type, details)
    SELECT cr.requester_id, NEW.request_id, 'contact_info_in_note',
           jsonb_build_object('flagged_at', now())
    FROM public.contact_requests cr
    WHERE cr.id = NEW.request_id;
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_scan_requester_note
BEFORE INSERT OR UPDATE ON public.contact_request_admin_notes
FOR EACH ROW EXECUTE FUNCTION public.scan_requester_note_for_contacts();

-- F. Active Dual-Gated Photo Access Helper
CREATE OR REPLACE FUNCTION public.has_active_photo_grant(p_owner_id UUID, p_viewer_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.photo_access_grants
    WHERE photo_owner_id = p_owner_id
      AND viewer_id = p_viewer_id
      AND owner_consented_at IS NOT NULL
      AND admin_granted_by IS NOT NULL
      AND admin_granted_at IS NOT NULL
      AND revoked_at IS NULL
      AND expires_at > now()
  );
$$;

-- G. Append-Only Immutability Guard (Rejects UPDATE & DELETE for ALL roles)
CREATE OR REPLACE FUNCTION public.prevent_append_only_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'append_only_violation: % is forbidden on table %', TG_OP, TG_TABLE_NAME;
END;
$$;

CREATE TRIGGER trg_immutable_audit_logs
BEFORE UPDATE OR DELETE ON public.audit_logs
FOR EACH ROW EXECUTE FUNCTION public.prevent_append_only_mutation();

CREATE TRIGGER trg_immutable_consent_logs
BEFORE UPDATE OR DELETE ON public.consent_logs
FOR EACH ROW EXECUTE FUNCTION public.prevent_append_only_mutation();

CREATE TRIGGER trg_immutable_contact_request_events
BEFORE UPDATE OR DELETE ON public.contact_request_events
FOR EACH ROW EXECUTE FUNCTION public.prevent_append_only_mutation();

CREATE TRIGGER trg_immutable_policy_acceptances
BEFORE UPDATE OR DELETE ON public.policy_acceptances
FOR EACH ROW EXECUTE FUNCTION public.prevent_append_only_mutation();

-- ----------------------------------------------------------------------------
-- 11. SAFE PUBLIC DISCOVERY VIEW (Consent-Respecting Fields)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW public.public_profile_cards
WITH (security_invoker = true) AS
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
LEFT JOIN public.profile_biodata b ON b.profile_id = p.id;

-- ----------------------------------------------------------------------------
-- 12. PERFORMANCE INDEXES
-- ----------------------------------------------------------------------------
CREATE INDEX idx_profiles_discovery ON public.profiles (status, gender, district, age_years);
CREATE INDEX idx_profiles_city ON public.profiles (city_town) WHERE status = 'approved';
CREATE INDEX idx_biodata_income ON public.profile_biodata (income_annual_normalized);
CREATE INDEX idx_blocks_blocked_id ON public.blocks (blocked_id);
CREATE INDEX idx_requests_requester_status ON public.contact_requests (requester_id, status);
CREATE INDEX idx_requests_target_status ON public.contact_requests (target_id, status);
CREATE INDEX idx_requests_expires ON public.contact_requests (expires_at) WHERE status IN ('submitted', 'pending_admin_review', 'waiting_for_second_party_consent');
CREATE INDEX idx_req_events_request ON public.contact_request_events (request_id, created_at DESC);
CREATE INDEX idx_photo_grants_lookup ON public.photo_access_grants (photo_owner_id, viewer_id, expires_at) WHERE revoked_at IS NULL;
CREATE INDEX idx_subscriptions_active ON public.subscriptions (user_id, status, ends_at DESC);
CREATE INDEX idx_notifications_user_unread ON public.notifications (user_id, created_at DESC) WHERE read_at IS NULL;
CREATE INDEX idx_audit_logs_created ON public.audit_logs (created_at DESC);
CREATE INDEX idx_pii_access_admin_time ON public.admin_pii_access_logs (admin_id, created_at DESC);
CREATE INDEX idx_trust_flags_open ON public.trust_flags (created_at DESC) WHERE resolved_at IS NULL;

-- ----------------------------------------------------------------------------
-- 13. ENABLE ROW LEVEL SECURITY ON EVERY TABLE (Zero Tables Without RLS)
-- ----------------------------------------------------------------------------
ALTER TABLE public.issued_public_codes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_roles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_contacts_private ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.verification_tokens ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.kyc_verifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.banned_identifier_hashes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.account_recovery_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profile_biodata ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profile_health_private ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profile_addresses ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profile_coordinates ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.partner_preferences ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.user_availability ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.consent_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.saved_searches ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profile_exclusions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.policy_acceptances ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.photo_hashes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profile_photos ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.photo_access_grants ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.photo_view_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.family_share_links ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.shortlists ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.blocks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.contact_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.contact_request_admin_notes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.contact_request_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.mediated_qa ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.admin_call_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.follow_up_tasks ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.trust_flags ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.introductions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.match_outcomes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.membership_plans ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.subscriptions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.promo_offers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.refunds ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.invoices ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.webhook_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.locations_master ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.feature_flags ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.notification_deliveries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.push_devices ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.grievance_tickets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sla_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.admin_pii_access_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.admin_handovers ENABLE ROW LEVEL SECURITY;

-- ----------------------------------------------------------------------------
-- 14. RLS POLICIES
--     Note: issued_public_codes, verification_tokens, profile_coordinates,
--     and webhook_events intentionally have NO client policies (server/service_role only).
-- ----------------------------------------------------------------------------

-- user_roles
CREATE POLICY "roles_select_own_or_staff" ON public.user_roles
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff());
CREATE POLICY "roles_manage_super_admin" ON public.user_roles
  FOR ALL USING (public.is_super_admin()) WITH CHECK (public.is_super_admin());

-- user_contacts_private (Owner + Staff ONLY)
CREATE POLICY "contacts_select_own_or_staff" ON public.user_contacts_private
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff());
CREATE POLICY "contacts_insert_own" ON public.user_contacts_private
  FOR INSERT WITH CHECK (user_id = auth.uid() OR public.is_staff());
CREATE POLICY "contacts_update_own_or_staff" ON public.user_contacts_private
  FOR UPDATE USING (user_id = auth.uid() OR public.is_staff())
  WITH CHECK (user_id = auth.uid() OR public.is_staff());

-- kyc_verifications
CREATE POLICY "kyc_select_own_or_staff" ON public.kyc_verifications
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff());
CREATE POLICY "kyc_manage_staff" ON public.kyc_verifications
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

-- banned_identifier_hashes (Staff ONLY)
CREATE POLICY "banned_hashes_staff_select" ON public.banned_identifier_hashes
  FOR SELECT USING (public.is_staff());
CREATE POLICY "banned_hashes_super_admin_write" ON public.banned_identifier_hashes
  FOR ALL USING (public.is_super_admin()) WITH CHECK (public.is_super_admin());

-- user_sessions (Own devices + Staff read)
CREATE POLICY "sessions_select_own_or_staff" ON public.user_sessions
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff());
CREATE POLICY "sessions_update_own_revoke" ON public.user_sessions
  FOR UPDATE USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

-- account_recovery_requests
CREATE POLICY "recovery_select_own_or_staff" ON public.account_recovery_requests
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff());
CREATE POLICY "recovery_insert_own" ON public.account_recovery_requests
  FOR INSERT WITH CHECK (user_id = auth.uid());
CREATE POLICY "recovery_update_staff" ON public.account_recovery_requests
  FOR UPDATE USING (public.is_staff()) WITH CHECK (public.is_staff());

-- profiles (Approved non-blocked profiles visible to authenticated members)
CREATE POLICY "profiles_select_visible" ON public.profiles
  FOR SELECT USING (
    id = auth.uid()
    OR public.is_staff()
    OR (
      auth.uid() IS NOT NULL
      AND status = 'approved'
      AND NOT public.is_blocked_between(auth.uid(), id)
    )
  );
CREATE POLICY "profiles_insert_own" ON public.profiles
  FOR INSERT WITH CHECK (id = auth.uid() OR public.is_staff());
CREATE POLICY "profiles_update_own_or_staff" ON public.profiles
  FOR UPDATE USING (id = auth.uid() OR public.is_staff())
  WITH CHECK (id = auth.uid() OR public.is_staff());

-- profile_biodata
CREATE POLICY "biodata_select_visible" ON public.profile_biodata
  FOR SELECT USING (
    profile_id = auth.uid()
    OR public.is_staff()
    OR EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id = profile_biodata.profile_id
        AND p.status = 'approved'
        AND auth.uid() IS NOT NULL
        AND NOT public.is_blocked_between(auth.uid(), p.id)
    )
  );
CREATE POLICY "biodata_write_own_or_staff" ON public.profile_biodata
  FOR ALL USING (profile_id = auth.uid() OR public.is_staff())
  WITH CHECK (profile_id = auth.uid() OR public.is_staff());

-- profile_health_private (Owner + Staff ONLY)
CREATE POLICY "health_own_or_staff" ON public.profile_health_private
  FOR ALL USING (profile_id = auth.uid() OR public.is_staff())
  WITH CHECK (profile_id = auth.uid() OR public.is_staff());

-- profile_addresses (Owner + Staff ONLY)
CREATE POLICY "addresses_own_or_staff" ON public.profile_addresses
  FOR ALL USING (profile_id = auth.uid() OR public.is_staff())
  WITH CHECK (profile_id = auth.uid() OR public.is_staff());

-- partner_preferences, user_availability, saved_searches, profile_exclusions
CREATE POLICY "prefs_own_or_staff" ON public.partner_preferences
  FOR ALL USING (profile_id = auth.uid() OR public.is_staff())
  WITH CHECK (profile_id = auth.uid() OR public.is_staff());

CREATE POLICY "availability_own_or_staff" ON public.user_availability
  FOR ALL USING (profile_id = auth.uid() OR public.is_staff())
  WITH CHECK (profile_id = auth.uid() OR public.is_staff());

CREATE POLICY "saved_searches_own" ON public.saved_searches
  FOR ALL USING (profile_id = auth.uid()) WITH CHECK (profile_id = auth.uid());

CREATE POLICY "exclusions_own_or_staff" ON public.profile_exclusions
  FOR ALL USING (profile_id = auth.uid() OR public.is_staff())
  WITH CHECK (profile_id = auth.uid() OR public.is_staff());

-- consent_logs & policy_acceptances (Append-only enforced by trigger)
CREATE POLICY "consents_select_own_staff_auditor" ON public.consent_logs
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff() OR public.is_auditor());
CREATE POLICY "consents_insert_own" ON public.consent_logs
  FOR INSERT WITH CHECK (user_id = auth.uid());

CREATE POLICY "policies_select_own_staff_auditor" ON public.policy_acceptances
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff() OR public.is_auditor());
CREATE POLICY "policies_insert_own" ON public.policy_acceptances
  FOR INSERT WITH CHECK (user_id = auth.uid());

-- photo_hashes (Staff ONLY)
CREATE POLICY "photo_hashes_staff" ON public.photo_hashes
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

-- profile_photos (Owner + Staff ONLY; other members never see raw storage_path)
CREATE POLICY "photos_select_own_or_staff" ON public.profile_photos
  FOR SELECT USING (profile_id = auth.uid() OR public.is_staff());
CREATE POLICY "photos_insert_own" ON public.profile_photos
  FOR INSERT WITH CHECK (profile_id = auth.uid() AND review_status = 'pending');
CREATE POLICY "photos_delete_own_or_staff" ON public.profile_photos
  FOR DELETE USING (profile_id = auth.uid() OR public.is_staff());
CREATE POLICY "photos_update_staff" ON public.profile_photos
  FOR UPDATE USING (public.is_staff()) WITH CHECK (public.is_staff());

-- photo_access_grants & photo_view_logs
CREATE POLICY "photo_grants_select_parties_or_staff" ON public.photo_access_grants
  FOR SELECT USING (photo_owner_id = auth.uid() OR viewer_id = auth.uid() OR public.is_staff());
CREATE POLICY "photo_grants_manage_staff" ON public.photo_access_grants
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

CREATE POLICY "photo_views_staff_or_auditor" ON public.photo_view_logs
  FOR SELECT USING (public.is_staff() OR public.is_auditor());

-- family_share_links
CREATE POLICY "share_links_own_or_staff" ON public.family_share_links
  FOR ALL USING (profile_id = auth.uid() OR public.is_staff())
  WITH CHECK (profile_id = auth.uid() OR public.is_staff());

-- shortlists, blocks (silent), reports
CREATE POLICY "shortlists_own" ON public.shortlists
  FOR ALL USING (owner_id = auth.uid()) WITH CHECK (owner_id = auth.uid());

CREATE POLICY "blocks_select_own_or_staff" ON public.blocks
  FOR SELECT USING (blocker_id = auth.uid() OR public.is_staff());
CREATE POLICY "blocks_insert_own" ON public.blocks
  FOR INSERT WITH CHECK (blocker_id = auth.uid());
CREATE POLICY "blocks_delete_own" ON public.blocks
  FOR DELETE USING (blocker_id = auth.uid());

CREATE POLICY "reports_select_own_or_staff" ON public.reports
  FOR SELECT USING (reporter_id = auth.uid() OR public.is_staff());
CREATE POLICY "reports_insert_own" ON public.reports
  FOR INSERT WITH CHECK (reporter_id = auth.uid());
CREATE POLICY "reports_update_staff" ON public.reports
  FOR UPDATE USING (public.is_staff()) WITH CHECK (public.is_staff());

-- contact_requests
CREATE POLICY "requests_select_parties_or_staff" ON public.contact_requests
  FOR SELECT USING (requester_id = auth.uid() OR target_id = auth.uid() OR public.is_staff());
CREATE POLICY "requests_insert_requester" ON public.contact_requests
  FOR INSERT WITH CHECK (requester_id = auth.uid());
CREATE POLICY "requests_update_staff" ON public.contact_requests
  FOR UPDATE USING (public.is_staff()) WITH CHECK (public.is_staff());

-- contact_request_admin_notes (v2.4 Column-Isolation: Staff READ ONLY; target NEVER reads)
CREATE POLICY "req_notes_select_staff_only" ON public.contact_request_admin_notes
  FOR SELECT USING (public.is_staff());
CREATE POLICY "req_notes_insert_requester_or_staff" ON public.contact_request_admin_notes
  FOR INSERT WITH CHECK (
    public.is_staff()
    OR (
      admin_internal_notes IS NULL
      AND rejection_reason_code IS NULL
      AND EXISTS (
        SELECT 1 FROM public.contact_requests cr
        WHERE cr.id = contact_request_admin_notes.request_id
          AND cr.requester_id = auth.uid()
      )
    )
  );
CREATE POLICY "req_notes_update_staff_only" ON public.contact_request_admin_notes
  FOR UPDATE USING (public.is_staff()) WITH CHECK (public.is_staff());

-- contact_request_events
CREATE POLICY "req_events_select_parties_staff_auditor" ON public.contact_request_events
  FOR SELECT USING (
    public.is_staff()
    OR public.is_auditor()
    OR EXISTS (
      SELECT 1 FROM public.contact_requests cr
      WHERE cr.id = contact_request_events.request_id
        AND (cr.requester_id = auth.uid() OR cr.target_id = auth.uid())
    )
  );

-- mediated_qa
CREATE POLICY "qa_select_parties_or_staff" ON public.mediated_qa
  FOR SELECT USING (
    public.is_staff()
    OR EXISTS (
      SELECT 1 FROM public.contact_requests cr
      WHERE cr.id = mediated_qa.request_id
        AND (cr.requester_id = auth.uid() OR cr.target_id = auth.uid())
    )
  );
CREATE POLICY "qa_manage_staff" ON public.mediated_qa
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

-- admin_call_logs, follow_up_tasks, trust_flags (Staff/Auditor ONLY)
CREATE POLICY "call_logs_staff" ON public.admin_call_logs
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

CREATE POLICY "followup_tasks_staff" ON public.follow_up_tasks
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

CREATE POLICY "trust_flags_select_staff_or_auditor" ON public.trust_flags
  FOR SELECT USING (public.is_staff() OR public.is_auditor());
CREATE POLICY "trust_flags_manage_staff" ON public.trust_flags
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

-- introductions & match_outcomes
CREATE POLICY "intros_select_parties_or_staff" ON public.introductions
  FOR SELECT USING (
    public.is_staff()
    OR EXISTS (
      SELECT 1 FROM public.contact_requests cr
      WHERE cr.id = introductions.request_id
        AND (cr.requester_id = auth.uid() OR cr.target_id = auth.uid())
    )
  );
CREATE POLICY "intros_manage_staff" ON public.introductions
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

CREATE POLICY "outcomes_select_parties_or_staff" ON public.match_outcomes
  FOR SELECT USING (
    public.is_staff()
    OR EXISTS (
      SELECT 1 FROM public.contact_requests cr
      WHERE cr.id = match_outcomes.request_id
        AND (cr.requester_id = auth.uid() OR cr.target_id = auth.uid())
    )
  );
CREATE POLICY "outcomes_manage_staff" ON public.match_outcomes
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

-- membership_plans, subscriptions, promo_offers, payments, refunds, invoices
CREATE POLICY "plans_public_read" ON public.membership_plans
  FOR SELECT USING (true);
CREATE POLICY "plans_super_admin_write" ON public.membership_plans
  FOR ALL USING (public.is_super_admin()) WITH CHECK (public.is_super_admin());

CREATE POLICY "subs_select_own_or_staff" ON public.subscriptions
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff());
CREATE POLICY "subs_super_admin_write" ON public.subscriptions
  FOR ALL USING (public.is_super_admin()) WITH CHECK (public.is_super_admin());

CREATE POLICY "promos_staff" ON public.promo_offers
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

CREATE POLICY "payments_select_own_or_staff" ON public.payments
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff());
CREATE POLICY "payments_super_admin_write" ON public.payments
  FOR ALL USING (public.is_super_admin()) WITH CHECK (public.is_super_admin());

CREATE POLICY "refunds_staff_select" ON public.refunds
  FOR SELECT USING (public.is_staff() OR public.is_auditor());
CREATE POLICY "refunds_staff_manage" ON public.refunds
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

CREATE POLICY "invoices_select_own_or_staff" ON public.invoices
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff());

-- locations_master, app_settings, feature_flags, sla_policies
CREATE POLICY "locations_read_all" ON public.locations_master
  FOR SELECT USING (is_active = true OR public.is_staff());
CREATE POLICY "locations_super_admin_write" ON public.locations_master
  FOR ALL USING (public.is_super_admin()) WITH CHECK (public.is_super_admin());

CREATE POLICY "settings_read_public_or_staff" ON public.app_settings
  FOR SELECT USING (is_public = true OR public.is_staff());
CREATE POLICY "settings_super_admin_write" ON public.app_settings
  FOR ALL USING (public.is_super_admin()) WITH CHECK (public.is_super_admin());

CREATE POLICY "flags_read_all" ON public.feature_flags
  FOR SELECT USING (true);
CREATE POLICY "flags_super_admin_write" ON public.feature_flags
  FOR ALL USING (public.is_super_admin()) WITH CHECK (public.is_super_admin());

CREATE POLICY "sla_read_staff_or_auditor" ON public.sla_policies
  FOR SELECT USING (public.is_staff() OR public.is_auditor());
CREATE POLICY "sla_super_admin_write" ON public.sla_policies
  FOR ALL USING (public.is_super_admin()) WITH CHECK (public.is_super_admin());

-- notifications, notification_deliveries, push_devices
CREATE POLICY "notifs_select_own" ON public.notifications
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff());
CREATE POLICY "notifs_update_own_read" ON public.notifications
  FOR UPDATE USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

CREATE POLICY "notif_deliveries_staff" ON public.notification_deliveries
  FOR SELECT USING (public.is_staff() OR public.is_auditor());

CREATE POLICY "push_devices_own" ON public.push_devices
  FOR ALL USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

-- audit_logs, grievance_tickets, admin_pii_access_logs, admin_handovers
CREATE POLICY "audit_select_staff_or_auditor" ON public.audit_logs
  FOR SELECT USING (public.is_staff() OR public.is_auditor());
CREATE POLICY "audit_insert_staff" ON public.audit_logs
  FOR INSERT WITH CHECK (public.is_staff());

CREATE POLICY "grievance_select_own_staff_auditor" ON public.grievance_tickets
  FOR SELECT USING (user_id = auth.uid() OR public.is_staff() OR public.is_auditor());
CREATE POLICY "grievance_insert_own" ON public.grievance_tickets
  FOR INSERT WITH CHECK (user_id = auth.uid() OR user_id IS NULL);
CREATE POLICY "grievance_update_staff" ON public.grievance_tickets
  FOR UPDATE USING (public.is_staff()) WITH CHECK (public.is_staff());

CREATE POLICY "pii_logs_select_super_or_auditor" ON public.admin_pii_access_logs
  FOR SELECT USING (public.is_super_admin() OR public.is_auditor());
CREATE POLICY "pii_logs_insert_staff" ON public.admin_pii_access_logs
  FOR INSERT WITH CHECK (public.is_staff());

CREATE POLICY "handovers_staff" ON public.admin_handovers
  FOR ALL USING (public.is_staff()) WITH CHECK (public.is_staff());

