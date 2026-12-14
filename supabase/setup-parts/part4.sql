-- MiLora database setup, PART 4 of 5. Run parts in order: 1, 2, 3, 4, 5. Paste the whole part, press Run, wait for Success.

-- 20260108000000_photos_reports_blocks.sql
-- Photos, photo access, reports, blocks and account requests.

-- 1. Photos are soft-deleted so the review and view history stays intact.
ALTER TABLE public.profile_photos ADD COLUMN IF NOT EXISTS deleted_at timestamptz;
ALTER TABLE public.profile_photos ADD COLUMN IF NOT EXISTS review_reason text;
CREATE INDEX IF NOT EXISTS idx_profile_photos_owner ON public.profile_photos (profile_id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_profile_photos_pending ON public.profile_photos (created_at) WHERE review_status = 'pending' AND deleted_at IS NULL;

DROP POLICY IF EXISTS "photos_delete_own_or_staff" ON public.profile_photos;
CREATE POLICY "photos_delete_staff" ON public.profile_photos FOR DELETE USING (public.is_staff());

CREATE TRIGGER trg_immutable_photo_view_logs BEFORE UPDATE OR DELETE ON public.photo_view_logs
FOR EACH ROW EXECUTE FUNCTION public.prevent_append_only_mutation();

CREATE OR REPLACE FUNCTION public.profile_has_approved_photo(p_profile uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public.profile_photos
                 WHERE profile_id = p_profile AND review_status = 'approved' AND deleted_at IS NULL);
$$;

-- The profile flag may only change to match the real photo state.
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

CREATE OR REPLACE FUNCTION public.block_staff_self_review() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_changed boolean := NEW.approved_at IS DISTINCT FROM OLD.approved_at
    OR NEW.kyc_verified <> OLD.kyc_verified
    OR (NEW.has_approved_photo <> OLD.has_approved_photo
        AND NEW.has_approved_photo IS DISTINCT FROM public.profile_has_approved_photo(NEW.id));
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

CREATE OR REPLACE FUNCTION public.sync_photo_flag(p_profile uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE public.profiles SET has_approved_photo = public.profile_has_approved_photo(p_profile)
  WHERE id = p_profile AND has_approved_photo IS DISTINCT FROM public.profile_has_approved_photo(p_profile);
END $$;
REVOKE ALL ON FUNCTION public.sync_photo_flag(uuid) FROM PUBLIC, anon, authenticated;

-- At most 6 live photos. New member photos always start pending; the first one becomes primary.
CREATE OR REPLACE FUNCTION public.guard_photo_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF (SELECT count(*) FROM public.profile_photos WHERE profile_id = NEW.profile_id AND deleted_at IS NULL) >= 6 THEN
    RAISE EXCEPTION 'photo_limit: You can keep up to 6 photos';
  END IF;
  IF auth.uid() IS NOT NULL AND NOT public.is_staff() THEN
    IF NEW.review_status <> 'pending' OR NEW.reviewed_by IS NOT NULL OR NEW.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION 'forbidden: new photos must wait for review' USING ERRCODE = '42501';
    END IF;
    IF NEW.storage_path !~ ('^' || NEW.profile_id::text || '/[A-Za-z0-9-]+\.(jpg|jpeg|png|webp)$') THEN
      RAISE EXCEPTION 'invalid_path: photo must be stored in your own folder';
    END IF;
  END IF;
  NEW.is_primary := NOT EXISTS (SELECT 1 FROM public.profile_photos WHERE profile_id = NEW.profile_id AND deleted_at IS NULL);
  RETURN NEW;
END $$;
CREATE TRIGGER trg_guard_photo_insert BEFORE INSERT ON public.profile_photos
FOR EACH ROW EXECUTE FUNCTION public.guard_photo_insert();

CREATE OR REPLACE FUNCTION public.delete_my_photo(p_photo uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_photo public.profile_photos;
BEGIN
  UPDATE public.profile_photos SET deleted_at = now(), is_primary = false
  WHERE id = p_photo AND profile_id = auth.uid() AND deleted_at IS NULL RETURNING * INTO v_photo;
  IF v_photo.id IS NULL THEN RAISE EXCEPTION 'not_found: photo not found'; END IF;
  UPDATE public.profile_photos SET is_primary = true
  WHERE id = (SELECT id FROM public.profile_photos WHERE profile_id = auth.uid() AND deleted_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM public.profile_photos x WHERE x.profile_id = auth.uid() AND x.deleted_at IS NULL AND x.is_primary)
              ORDER BY (review_status = 'approved') DESC, created_at LIMIT 1);
  PERFORM public.sync_photo_flag(auth.uid());
  RETURN v_photo.storage_path; -- the app removes this file from storage
END $$;

CREATE OR REPLACE FUNCTION public.set_primary_photo(p_photo uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.profile_photos WHERE id = p_photo AND profile_id = auth.uid() AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'not_found: photo not found';
  END IF;
  UPDATE public.profile_photos SET is_primary = (id = p_photo) WHERE profile_id = auth.uid() AND deleted_at IS NULL;
END $$;

CREATE OR REPLACE FUNCTION public.admin_review_photo(p_photo uuid, p_decision text, p_reason text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_photo public.profile_photos;
  v_reason text := NULLIF(btrim(COALESCE(p_reason, '')), '');
BEGIN
  SELECT * INTO v_photo FROM public.profile_photos WHERE id = p_photo AND deleted_at IS NULL FOR UPDATE;
  IF auth.uid() IS NULL OR NOT public.is_profile_reviewer() OR v_photo.id IS NULL OR v_photo.profile_id = auth.uid() THEN
    RAISE EXCEPTION 'forbidden: you cannot review this photo' USING ERRCODE = '42501';
  END IF;
  IF p_decision NOT IN ('approved', 'rejected') THEN RAISE EXCEPTION 'invalid_decision'; END IF;
  IF p_decision = 'rejected' AND v_reason IS NULL THEN RAISE EXCEPTION 'reason_required: say why the photo is rejected'; END IF;
  UPDATE public.profile_photos SET review_status = p_decision, reviewed_by = auth.uid(), reviewed_at = now(), review_reason = v_reason
  WHERE id = p_photo;
  PERFORM public.sync_photo_flag(v_photo.profile_id);
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'photo_' || p_decision, 'profile_photo', p_photo, jsonb_build_object('profile_id', v_photo.profile_id, 'reason', v_reason));
END $$;

-- 2. Photo access: viewer asks, owner agrees, Admin grants for a limited time. Owner can revoke at any time.
CREATE OR REPLACE FUNCTION public.request_photo_access(p_owner uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.profiles me JOIN public.profiles o ON o.id = p_owner
                 WHERE me.id = auth.uid() AND me.status = 'approved' AND o.status = 'approved'
                   AND o.gender <> me.gender AND o.has_approved_photo
                   AND NOT public.is_blocked_between(me.id, o.id)) THEN
    RAISE EXCEPTION 'not_available: photos of this profile cannot be requested';
  END IF;
  IF EXISTS (SELECT 1 FROM public.photo_access_grants WHERE photo_owner_id = p_owner AND viewer_id = auth.uid()
             AND revoked_at IS NULL AND expires_at > now()) THEN
    RAISE EXCEPTION 'duplicate_request: you already asked for these photos';
  END IF;
  INSERT INTO public.photo_access_grants(photo_owner_id, viewer_id, expires_at)
  VALUES (p_owner, auth.uid(), now() + interval '30 days');
END $$;

CREATE OR REPLACE FUNCTION public.respond_photo_request(p_grant uuid, p_accept boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF p_accept THEN
    UPDATE public.photo_access_grants SET owner_consented_at = now()
    WHERE id = p_grant AND photo_owner_id = auth.uid() AND owner_consented_at IS NULL AND revoked_at IS NULL AND expires_at > now();
  ELSE
    UPDATE public.photo_access_grants SET revoked_at = now()
    WHERE id = p_grant AND photo_owner_id = auth.uid() AND revoked_at IS NULL;
  END IF;
  IF NOT FOUND THEN RAISE EXCEPTION 'not_found: this photo request is no longer open'; END IF;
END $$;

CREATE OR REPLACE FUNCTION public.admin_photo_grant(p_grant uuid, p_action text, p_days int DEFAULT 30) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  g public.photo_access_grants;
BEGIN
  SELECT * INTO g FROM public.photo_access_grants WHERE id = p_grant FOR UPDATE;
  IF NOT public.is_matchmaker() OR g.id IS NULL OR auth.uid() IN (g.photo_owner_id, g.viewer_id) THEN
    RAISE EXCEPTION 'forbidden: you cannot act on this photo request' USING ERRCODE = '42501';
  END IF;
  IF g.revoked_at IS NOT NULL THEN RAISE EXCEPTION 'finished: this photo request is closed'; END IF;
  IF p_action = 'grant' THEN
    IF g.owner_consented_at IS NULL THEN RAISE EXCEPTION 'consent_required: the photo owner has not agreed'; END IF;
    IF p_days NOT BETWEEN 1 AND 90 THEN RAISE EXCEPTION 'invalid_days: choose 1 to 90 days'; END IF;
    UPDATE public.photo_access_grants SET admin_granted_by = auth.uid(), admin_granted_at = now(),
      expires_at = now() + make_interval(days => p_days) WHERE id = p_grant;
  ELSIF p_action = 'revoke' THEN
    UPDATE public.photo_access_grants SET revoked_at = now() WHERE id = p_grant;
  ELSE
    RAISE EXCEPTION 'invalid_action';
  END IF;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'photo_access_' || p_action, 'photo_access_grant', p_grant, jsonb_build_object('days', p_days));
END $$;

-- Returns the approved photos a viewer may see right now and logs each view.
CREATE OR REPLACE FUNCTION public.granted_photos(p_owner uuid) RETURNS TABLE (photo_id uuid, storage_path text, is_primary boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_grant uuid;
BEGIN
  SELECT id INTO v_grant FROM public.photo_access_grants
  WHERE photo_owner_id = p_owner AND viewer_id = auth.uid() AND owner_consented_at IS NOT NULL
    AND admin_granted_at IS NOT NULL AND revoked_at IS NULL AND expires_at > now()
  ORDER BY admin_granted_at DESC LIMIT 1;
  IF v_grant IS NULL OR public.is_blocked_between(auth.uid(), p_owner) THEN RETURN; END IF;
  INSERT INTO public.photo_view_logs(grant_id, viewer_id, photo_id)
  SELECT v_grant, auth.uid(), id FROM public.profile_photos
  WHERE profile_id = p_owner AND review_status = 'approved' AND deleted_at IS NULL;
  RETURN QUERY SELECT id, profile_photos.storage_path, profile_photos.is_primary FROM public.profile_photos
  WHERE profile_id = p_owner AND review_status = 'approved' AND deleted_at IS NULL ORDER BY profile_photos.is_primary DESC, created_at;
END $$;

-- Used by storage policies: may the current user read this stored file?
CREATE OR REPLACE FUNCTION public.can_read_photo_object(p_name text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT auth.uid() IS NOT NULL AND (
    split_part(p_name, '/', 1) = auth.uid()::text
    OR public.is_staff()
    OR EXISTS (SELECT 1 FROM public.profile_photos ph
               WHERE ph.storage_path = p_name AND ph.review_status = 'approved' AND ph.deleted_at IS NULL
                 AND public.has_active_photo_grant(ph.profile_id, auth.uid())
                 AND NOT public.is_blocked_between(auth.uid(), ph.profile_id)));
$$;

-- Blocking ends any photo access between the two members.
CREATE OR REPLACE FUNCTION public.revoke_photos_on_block() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE public.photo_access_grants SET revoked_at = now()
  WHERE revoked_at IS NULL AND ((photo_owner_id = NEW.blocker_id AND viewer_id = NEW.blocked_id)
                             OR (photo_owner_id = NEW.blocked_id AND viewer_id = NEW.blocker_id));
  RETURN NEW;
END $$;
CREATE TRIGGER trg_revoke_photos_on_block AFTER INSERT ON public.blocks
FOR EACH ROW EXECUTE FUNCTION public.revoke_photos_on_block();

-- Lets a member see whom they blocked (blocked profiles vanish from discovery).
CREATE OR REPLACE FUNCTION public.my_blocked_profiles() RETURNS TABLE (profile_id uuid, public_code text, display_name text, blocked_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT b.blocked_id, p.public_code, p.display_name, b.created_at
  FROM public.blocks b JOIN public.profiles p ON p.id = b.blocked_id
  WHERE b.blocker_id = auth.uid() ORDER BY b.created_at DESC;
$$;

-- Owner sees who asked for photos (code and name only).
CREATE OR REPLACE FUNCTION public.my_photo_requests() RETURNS TABLE (grant_id uuid, viewer_code text, viewer_name text,
  state text, expires_at timestamptz, created_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT g.id, p.public_code, p.display_name,
    CASE WHEN g.owner_consented_at IS NULL THEN 'waiting_for_you'
         WHEN g.admin_granted_at IS NULL THEN 'waiting_for_admin' ELSE 'active' END,
    g.expires_at, g.created_at
  FROM public.photo_access_grants g JOIN public.profiles p ON p.id = g.viewer_id
  WHERE g.photo_owner_id = auth.uid() AND g.revoked_at IS NULL AND g.expires_at > now()
    AND NOT public.is_blocked_between(g.photo_owner_id, g.viewer_id)
  ORDER BY g.created_at DESC;
$$;

-- 3. Reports: one open report per member pair; reporting staff is not allowed to close their own.
CREATE OR REPLACE FUNCTION public.guard_report_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF length(btrim(NEW.details)) < 10 THEN RAISE EXCEPTION 'details_required: describe what happened (at least 10 characters)'; END IF;
  IF EXISTS (SELECT 1 FROM public.reports WHERE reporter_id = NEW.reporter_id AND reported_id = NEW.reported_id
             AND status IN ('open', 'reviewing')) THEN
    RAISE EXCEPTION 'duplicate_report: you already have an open report about this profile';
  END IF;
  NEW.status := 'open'; NEW.reviewed_by := NULL;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_guard_report_insert BEFORE INSERT ON public.reports
FOR EACH ROW EXECUTE FUNCTION public.guard_report_insert();

CREATE OR REPLACE FUNCTION public.admin_resolve_report(p_report uuid, p_status text, p_note text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  r public.reports;
  v_note text := NULLIF(btrim(COALESCE(p_note, '')), '');
BEGIN
  SELECT * INTO r FROM public.reports WHERE id = p_report FOR UPDATE;
  IF NOT public.is_staff() OR r.id IS NULL OR auth.uid() IN (r.reporter_id, r.reported_id) THEN
    RAISE EXCEPTION 'forbidden: you cannot handle this report' USING ERRCODE = '42501';
  END IF;
  IF p_status NOT IN ('reviewing', 'resolved', 'dismissed') THEN RAISE EXCEPTION 'invalid_status'; END IF;
  IF p_status <> 'reviewing' AND v_note IS NULL THEN RAISE EXCEPTION 'note_required: write what was done'; END IF;
  UPDATE public.reports SET status = p_status, reviewed_by = auth.uid(), updated_at = now() WHERE id = p_report;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'report_' || p_status, 'report', p_report, jsonb_build_object('note', v_note, 'reported_id', r.reported_id));
END $$;

-- 4. Storage bucket: private, images only, 5 MB.
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('profile-photos', 'profile-photos', false, 5242880, ARRAY['image/jpeg', 'image/png', 'image/webp'])
ON CONFLICT (id) DO UPDATE SET public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

CREATE POLICY "profile_photos_upload_own" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'profile-photos' AND split_part(name, '/', 1) = auth.uid()::text);
CREATE POLICY "profile_photos_read_allowed" ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id = 'profile-photos' AND public.can_read_photo_object(name));
CREATE POLICY "profile_photos_delete_own_or_staff" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'profile-photos' AND (split_part(name, '/', 1) = auth.uid()::text OR public.is_staff()));

DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['delete_my_photo(uuid)', 'set_primary_photo(uuid)', 'admin_review_photo(uuid, text, text)',
    'request_photo_access(uuid)', 'respond_photo_request(uuid, boolean)', 'admin_photo_grant(uuid, text, int)',
    'granted_photos(uuid)', 'can_read_photo_object(text)', 'my_blocked_profiles()', 'my_photo_requests()',
    'admin_resolve_report(uuid, text, text)', 'profile_has_approved_photo(uuid)'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%s TO authenticated', f);
  END LOOP;
END $$;

-- 20260109000000_grievances.sql
-- Help and grievance tickets: members open them, staff answer and close them.
ALTER TABLE public.grievance_tickets ADD COLUMN IF NOT EXISTS resolution_note text;
CREATE INDEX IF NOT EXISTS idx_grievances_open ON public.grievance_tickets (sla_due_at) WHERE status IN ('open', 'in_progress');
CREATE INDEX IF NOT EXISTS idx_grievances_user ON public.grievance_tickets (user_id, created_at DESC);

CREATE OR REPLACE FUNCTION public.guard_grievance_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  NEW.ticket_code := public.generate_unique_public_code('GT');
  IF auth.uid() IS NOT NULL AND NOT public.is_staff() THEN
    NEW.user_id := auth.uid();
    NEW.status := 'open';
    NEW.assigned_to := NULL;
    NEW.resolved_at := NULL;
    NEW.resolution_note := NULL;
    IF length(btrim(NEW.subject)) < 3 OR length(btrim(NEW.description)) < 10 THEN
      RAISE EXCEPTION 'details_required: add a subject and describe the problem (at least 10 characters)';
    END IF;
    IF (SELECT count(*) FROM public.grievance_tickets WHERE user_id = auth.uid() AND status IN ('open', 'in_progress')) >= 5 THEN
      RAISE EXCEPTION 'ticket_limit: you already have 5 open tickets';
    END IF;
  END IF;
  NEW.subject := left(btrim(NEW.subject), 120);
  NEW.description := left(btrim(NEW.description), 2000);
  NEW.sla_due_at := now() + make_interval(hours => COALESCE(
    (SELECT target_hours FROM public.sla_policies WHERE key = 'grievance_response'), 48));
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_guard_grievance_insert ON public.grievance_tickets;
CREATE TRIGGER trg_guard_grievance_insert BEFORE INSERT ON public.grievance_tickets
FOR EACH ROW EXECUTE FUNCTION public.guard_grievance_insert();

-- Staff change tickets only through this function, so every change is audited.
DROP POLICY IF EXISTS "grievance_update_staff" ON public.grievance_tickets;

CREATE OR REPLACE FUNCTION public.admin_update_grievance(p_id uuid, p_status text, p_note text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  t public.grievance_tickets;
  v_note text := NULLIF(btrim(COALESCE(p_note, '')), '');
BEGIN
  SELECT * INTO t FROM public.grievance_tickets WHERE id = p_id FOR UPDATE;
  IF NOT public.is_staff() OR t.id IS NULL OR t.user_id = auth.uid() THEN
    RAISE EXCEPTION 'forbidden: you cannot handle this ticket' USING ERRCODE = '42501';
  END IF;
  IF p_status NOT IN ('in_progress', 'resolved', 'closed') THEN RAISE EXCEPTION 'invalid_status'; END IF;
  IF p_status IN ('resolved', 'closed') AND v_note IS NULL THEN
    RAISE EXCEPTION 'note_required: write the answer the member will see';
  END IF;
  UPDATE public.grievance_tickets SET status = p_status, assigned_to = auth.uid(), updated_at = now(),
    resolution_note = COALESCE(left(v_note, 2000), resolution_note),
    resolved_at = CASE WHEN p_status IN ('resolved', 'closed') THEN now() ELSE NULL END
  WHERE id = p_id;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'grievance_' || p_status, 'grievance_ticket', p_id, jsonb_build_object('note', v_note));
END $$;
REVOKE ALL ON FUNCTION public.admin_update_grievance(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_grievance(uuid, text, text) TO authenticated;

-- 20260110000000_verification_kyc_deletion_mfa.sql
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

-- 20260111000000_staff_management.sql
-- Staff management for the super admin: list staff, give or remove a role by email.

CREATE OR REPLACE FUNCTION public.admin_list_staff() RETURNS TABLE (user_id uuid, email text, role public.app_role, assigned_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT public.is_super_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  RETURN QUERY SELECT r.user_id, u.email::text, r.role, r.updated_at
    FROM public.user_roles r JOIN auth.users u ON u.id = r.user_id
    WHERE r.role <> 'member' ORDER BY r.role, u.email;
END $$;

CREATE OR REPLACE FUNCTION public.admin_set_role(p_email text, p_role public.app_role) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_user uuid;
BEGIN
  IF NOT public.is_super_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT id INTO v_user FROM auth.users WHERE lower(email) = lower(btrim(p_email));
  IF v_user IS NULL THEN RAISE EXCEPTION 'not_found: no account with this email; ask the person to sign up first'; END IF;
  IF v_user = auth.uid() THEN RAISE EXCEPTION 'forbidden: you cannot change your own role' USING ERRCODE = '42501'; END IF;
  IF p_role = 'member' THEN
    DELETE FROM public.user_roles WHERE user_id = v_user;
  ELSE
    INSERT INTO public.user_roles(user_id, role, assigned_by) VALUES (v_user, p_role, auth.uid())
    ON CONFLICT (user_id) DO UPDATE SET role = excluded.role, assigned_by = excluded.assigned_by, updated_at = now();
  END IF;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'role_set', 'user', v_user, jsonb_build_object('role', p_role));
END $$;

REVOKE ALL ON FUNCTION public.admin_list_staff() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_list_staff() TO authenticated;
REVOKE ALL ON FUNCTION public.admin_set_role(text, public.app_role) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_set_role(text, public.app_role) TO authenticated;

-- 20260112000000_screenshot_flag.sql
-- Lets a super admin switch off screenshot blocking while testing. On by default.
INSERT INTO public.feature_flags (key, enabled) VALUES ('screenshot_protection', true)
ON CONFLICT (key) DO NOTHING;

-- 20260113000000_public_code_follows_gender.sql
-- The profile code starts with BR (bride, female) or GR (groom, male).
-- The code was made once, when the profile row was first saved. If the member then changed
-- gender before approval, the old prefix stayed. Now the code is remade when gender changes
-- before approval. (Gender cannot change after approval.)

CREATE OR REPLACE FUNCTION public.public_code_follows_gender() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.gender IS DISTINCT FROM OLD.gender AND OLD.approved_at IS NULL THEN
    NEW.public_code := public.generate_unique_public_code(CASE WHEN NEW.gender = 'female' THEN 'BR' ELSE 'GR' END);
  END IF;
  RETURN NEW;
END $$;

-- Name sorts after trg_guard_profiles, so it runs after the guard's "code cannot change" check.
DROP TRIGGER IF EXISTS trg_zz_public_code_follows_gender ON public.profiles;
CREATE TRIGGER trg_zz_public_code_follows_gender BEFORE UPDATE OF gender ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.public_code_follows_gender();

-- One-time repair of profiles whose prefix does not match their gender.
ALTER TABLE public.profiles DISABLE TRIGGER trg_guard_profiles;
UPDATE public.profiles
SET public_code = public.generate_unique_public_code(CASE WHEN gender = 'female' THEN 'BR' ELSE 'GR' END)
WHERE (gender = 'female' AND public_code NOT LIKE 'BR-%')
   OR (gender <> 'female' AND public_code NOT LIKE 'GR-%');
ALTER TABLE public.profiles ENABLE TRIGGER trg_guard_profiles;

-- 20260114000000_member_review_note.sql
-- Members cannot read the review-notes table (it holds reviewer details).
-- This returns only the latest reason for the caller's own profile, so the member knows what to change.
CREATE OR REPLACE FUNCTION public.my_latest_review_note() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT n.reason FROM public.profile_review_notes n
  JOIN public.profiles p ON p.id = n.profile_id
  WHERE n.profile_id = auth.uid() AND p.status IN ('changes_requested', 'rejected') AND n.reason IS NOT NULL
  ORDER BY n.created_at DESC LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.my_latest_review_note() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_latest_review_note() TO authenticated;


-- 20260115000000_card_details_and_contact_filter.sql
-- 1. The profile card shows the full public biodata. New columns are added at the end of the view.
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
  CASE WHEN b.show_astro THEN b.astro_optional ELSE NULL END AS astro_public,
  b.institution,
  b.siblings_summary,
  b.food_preference,
  b.hobbies,
  b.about_me,
  b.future_plans,
  b.expectations
FROM public.profiles p
LEFT JOIN public.profile_biodata b ON b.profile_id = p.id
WHERE auth.uid() IS NOT NULL AND (p.id = auth.uid() OR public.is_staff()
  OR (p.status = 'approved' AND NOT public.is_blocked_between(auth.uid(), p.id)
    AND EXISTS (SELECT 1 FROM public.profiles me WHERE me.id = auth.uid() AND me.status = 'approved' AND me.gender <> p.gender)));

REVOKE ALL ON public.public_profile_cards FROM anon, authenticated;
GRANT SELECT ON public.public_profile_cards TO authenticated;

-- 2. Members cannot put phone numbers, emails or links in text other members can read.
-- Approved members can edit these fields without a new review, so the check runs on every save.
CREATE OR REPLACE FUNCTION public.has_contact_info(p_text text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = public AS $$
  SELECT p_text IS NOT NULL AND (
    regexp_replace(p_text, '[\s().+-]', '', 'g') ~ '\d{10,}'
    OR p_text ~* '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}'
    OR p_text ~* '(https?://|www\.|wa\.me|t\.me|instagram\.com|facebook\.com)'
  );
$$;

CREATE OR REPLACE FUNCTION public.block_contact_info_in_biodata() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_field text;
  v_value text;
BEGIN
  IF auth.uid() IS NULL OR public.is_staff() THEN RETURN NEW; END IF;
  FOR v_field, v_value IN VALUES
    ('About me', NEW.about_me), ('Hobbies', NEW.hobbies), ('Future plans', NEW.future_plans),
    ('Partner expectations', NEW.expectations), ('Siblings', NEW.siblings_summary),
    ('Food preference', NEW.food_preference), ('Institution', NEW.institution),
    ('Occupation', NEW.occupation), ('Job location', NEW.job_location), ('Family type', NEW.family_type),
    ('Marriage timeline', NEW.marriage_timeline), ('Qualification', NEW.highest_qualification),
    ('Community', NEW.community_optional), ('Astrology', NEW.astro_optional)
  LOOP
    IF public.has_contact_info(v_value) THEN
      RAISE EXCEPTION 'contact_info_not_allowed: Remove phone numbers, emails and links from "%". Contact is shared only through Admin.', v_field;
    END IF;
  END LOOP;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS trg_block_contact_info_biodata ON public.profile_biodata;
CREATE TRIGGER trg_block_contact_info_biodata BEFORE INSERT OR UPDATE ON public.profile_biodata
FOR EACH ROW EXECUTE FUNCTION public.block_contact_info_in_biodata();

CREATE OR REPLACE FUNCTION public.block_contact_info_in_profile() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF auth.uid() IS NULL OR public.is_staff() THEN RETURN NEW; END IF;
  IF public.has_contact_info(NEW.display_name) OR public.has_contact_info(NEW.locality_public) THEN
    RAISE EXCEPTION 'contact_info_not_allowed: Remove phone numbers, emails and links from your display name and locality.';
  END IF;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS trg_block_contact_info_profile ON public.profiles;
CREATE TRIGGER trg_block_contact_info_profile BEFORE INSERT OR UPDATE OF display_name, locality_public ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.block_contact_info_in_profile();

-- 20260116000000_clear_auth_phone.sql
-- Supabase Auth ignores an empty phone in an admin update, so the closed account would keep the number.
-- The close-account Edge Function calls this with the service role after the data was erased.
CREATE OR REPLACE FUNCTION public.clear_deleted_auth_phone(p_profile uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_profile AND status = 'deleted') THEN
    RAISE EXCEPTION 'not_erased: erase the member data first';
  END IF;
  UPDATE auth.users SET phone = NULL, phone_confirmed_at = NULL WHERE id = p_profile;
END $$;
REVOKE ALL ON FUNCTION public.clear_deleted_auth_phone(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.clear_deleted_auth_phone(uuid) TO service_role;

-- 20260117000000_billing_audit_notifications_searches.sql
-- Billing and auditor pages, in-app notifications and saved searches.
-- Built on the tables already created in phase 1 (payments, refunds, notifications, saved_searches).

-- ============================================================================
-- 1. Saved searches: plan limit (Free 1, Premium 5, VIP 15 from membership_plans)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.current_tier(p_user uuid) RETURNS public.membership_tier
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT COALESCE((SELECT tier FROM public.subscriptions
    WHERE user_id = p_user AND status = 'active' AND ends_at > now()
    ORDER BY ends_at DESC LIMIT 1), 'free'::public.membership_tier);
$$;
REVOKE ALL ON FUNCTION public.current_tier(uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.enforce_saved_search_limit() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_max int;
BEGIN
  NEW.name := btrim(NEW.name);
  IF length(NEW.name) NOT BETWEEN 1 AND 60 THEN
    RAISE EXCEPTION 'invalid_name: Use a name of 1 to 60 characters';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('saved_search' || NEW.profile_id::text));
  SELECT max_saved_searches INTO v_max FROM public.membership_plans WHERE tier = public.current_tier(NEW.profile_id);
  IF (SELECT count(*) FROM public.saved_searches WHERE profile_id = NEW.profile_id) >= COALESCE(v_max, 1) THEN
    RAISE EXCEPTION 'saved_search_limit: Your plan allows % saved searches. Delete one first.', COALESCE(v_max, 1);
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_saved_search_limit ON public.saved_searches;
CREATE TRIGGER trg_saved_search_limit BEFORE INSERT ON public.saved_searches
FOR EACH ROW EXECUTE FUNCTION public.enforce_saved_search_limit();

-- ============================================================================
-- 2. Notifications. Rows hold message keys and codes only, never names or numbers.
-- ============================================================================
ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_category_check;
ALTER TABLE public.notifications ADD CONSTRAINT notifications_category_check
  CHECK (category IN ('security', 'verification', 'review', 'request', 'photo', 'billing', 'support'));
CREATE INDEX IF NOT EXISTS idx_notifications_user_created ON public.notifications (user_id, created_at DESC);

-- Members may only mark their own notifications as read.
DROP POLICY IF EXISTS "notifs_update_own_read" ON public.notifications;
CREATE OR REPLACE FUNCTION public.mark_notifications_read(p_id uuid DEFAULT NULL) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public, auth AS $$
  UPDATE public.notifications SET read_at = now()
  WHERE user_id = auth.uid() AND read_at IS NULL AND (p_id IS NULL OR id = p_id);
$$;
REVOKE ALL ON FUNCTION public.mark_notifications_read(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mark_notifications_read(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.notify(p_user uuid, p_category text, p_key text, p_ref text) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  INSERT INTO public.notifications(user_id, category, title_key, body_key, reference_code)
  SELECT p_user, p_category, p_key, p_key, p_ref WHERE p_user IS NOT NULL;
$$;
REVOKE ALL ON FUNCTION public.notify(uuid, text, text, text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.notify_profile_status() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status
     AND NEW.status IN ('approved', 'changes_requested', 'rejected', 'suspended')
     AND NOT (OLD.status = 'paused' AND NEW.status = 'approved') THEN
    PERFORM public.notify(NEW.id, 'review', 'profile.' || NEW.status, NEW.public_code);
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_notify_profile_status ON public.profiles;
CREATE TRIGGER trg_notify_profile_status AFTER UPDATE OF status ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.notify_profile_status();

CREATE OR REPLACE FUNCTION public.notify_contact_request() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM public.notify(NEW.requester_id, 'request', 'request.received', NEW.request_code);
  ELSIF NEW.status IS DISTINCT FROM OLD.status AND NEW.status <> 'cancelled' THEN
    PERFORM public.notify(NEW.requester_id, 'request', 'request.status.' || NEW.status, NEW.request_code);
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_notify_contact_request ON public.contact_requests;
CREATE TRIGGER trg_notify_contact_request AFTER INSERT OR UPDATE OF status ON public.contact_requests
FOR EACH ROW EXECUTE FUNCTION public.notify_contact_request();

CREATE OR REPLACE FUNCTION public.notify_photo_grant() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM public.notify(NEW.photo_owner_id, 'photo', 'photo.requested', NULL);
  ELSIF OLD.admin_granted_at IS NULL AND NEW.admin_granted_at IS NOT NULL AND NEW.revoked_at IS NULL THEN
    PERFORM public.notify(NEW.viewer_id, 'photo', 'photo.granted', NULL);
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_notify_photo_grant ON public.photo_access_grants;
CREATE TRIGGER trg_notify_photo_grant AFTER INSERT OR UPDATE OF admin_granted_at ON public.photo_access_grants
FOR EACH ROW EXECUTE FUNCTION public.notify_photo_grant();

CREATE OR REPLACE FUNCTION public.notify_ticket() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status AND NEW.status IN ('in_progress', 'resolved', 'closed') THEN
    PERFORM public.notify(NEW.user_id, 'support', 'ticket.' || NEW.status, NEW.ticket_code);
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_notify_ticket ON public.grievance_tickets;
CREATE TRIGGER trg_notify_ticket AFTER UPDATE OF status ON public.grievance_tickets
FOR EACH ROW EXECUTE FUNCTION public.notify_ticket();

CREATE OR REPLACE FUNCTION public.notify_kyc() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status AND NEW.status IN ('verified', 'rejected') THEN
    PERFORM public.notify(NEW.user_id, 'verification', 'kyc.' || NEW.status, NULL);
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_notify_kyc ON public.kyc_verifications;
CREATE TRIGGER trg_notify_kyc AFTER UPDATE OF status ON public.kyc_verifications
FOR EACH ROW EXECUTE FUNCTION public.notify_kyc();

CREATE OR REPLACE FUNCTION public.notify_plan() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status = 'active' AND NEW.tier <> 'free' THEN
    PERFORM public.notify(NEW.user_id, 'billing', 'plan.' || NEW.tier, NULL);
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_notify_plan ON public.subscriptions;
CREATE TRIGGER trg_notify_plan AFTER INSERT ON public.subscriptions
FOR EACH ROW EXECUTE FUNCTION public.notify_plan();

-- ============================================================================
-- 3. Billing: manual payments recorded by billing admin or super admin
-- ============================================================================
CREATE OR REPLACE FUNCTION public.is_billing() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT public.current_app_role() IN ('billing_admin', 'super_admin');
$$;
REVOKE ALL ON FUNCTION public.is_billing() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_billing() TO authenticated;

ALTER TABLE public.payments DROP CONSTRAINT IF EXISTS payments_provider_check;
ALTER TABLE public.payments ADD CONSTRAINT payments_provider_check
  CHECK (provider IN ('razorpay', 'google_play', 'apple_iap', 'manual'));
ALTER TABLE public.payments DROP CONSTRAINT IF EXISTS payments_status_check;
ALTER TABLE public.payments ADD CONSTRAINT payments_status_check
  CHECK (status IN ('created', 'captured', 'failed', 'refunded', 'partially_refunded'));
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS tier public.membership_tier;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS recorded_by uuid REFERENCES auth.users(id);
ALTER TABLE public.refunds ADD COLUMN IF NOT EXISTS refund_ref text;

CREATE OR REPLACE FUNCTION public.admin_billing_lookup(p_code text)
RETURNS TABLE (profile_id uuid, public_code text, display_name text, account_status text,
               current_tier text, ends_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT public.is_billing() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  RETURN QUERY
  SELECT p.id, p.public_code, p.display_name, p.status::text, COALESCE(s.tier::text, 'free'), s.ends_at
  FROM public.profiles p
  LEFT JOIN LATERAL (SELECT x.tier, x.ends_at FROM public.subscriptions x
    WHERE x.user_id = p.id AND x.status = 'active' AND x.ends_at > now() ORDER BY x.ends_at DESC LIMIT 1) s ON true
  WHERE upper(p.public_code) = upper(btrim(p_code));
END $$;

-- Records the money and activates the plan in one step, so a plan never exists without a payment record.
CREATE OR REPLACE FUNCTION public.admin_record_payment(p_profile_id uuid, p_tier public.membership_tier,
  p_amount_inr int, p_payment_ref text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_ref text := NULLIF(btrim(COALESCE(p_payment_ref, '')), '');
  v_days int;
  v_sub uuid;
  v_code text;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_billing() OR auth.uid() = p_profile_id THEN
    RAISE EXCEPTION 'forbidden: you cannot record a payment for this member' USING ERRCODE = '42501';
  END IF;
  IF p_tier = 'free' THEN RAISE EXCEPTION 'invalid_plan: choose Premium or VIP'; END IF;
  IF p_amount_inr IS NULL OR p_amount_inr <= 0 THEN RAISE EXCEPTION 'invalid_amount: enter the amount received'; END IF;
  IF v_ref IS NULL THEN RAISE EXCEPTION 'reference_required: enter the bank or UPI transaction ID'; END IF;
  SELECT public_code INTO v_code FROM public.profiles WHERE id = p_profile_id AND status NOT IN ('deleted', 'deletion_requested');
  IF v_code IS NULL THEN RAISE EXCEPTION 'not_found: member not found'; END IF;
  IF EXISTS (SELECT 1 FROM public.payments WHERE provider_payment_id = v_ref) THEN
    RAISE EXCEPTION 'duplicate_reference: this transaction ID is already recorded';
  END IF;

  SELECT validity_days INTO v_days FROM public.membership_plans WHERE tier = p_tier;
  UPDATE public.subscriptions SET status = 'cancelled' WHERE user_id = p_profile_id AND status = 'active';
  INSERT INTO public.subscriptions(user_id, tier, status, source, ends_at)
  VALUES (p_profile_id, p_tier, 'active', 'admin_grant', now() + make_interval(days => v_days))
  RETURNING id INTO v_sub;
  INSERT INTO public.payments(user_id, subscription_id, provider, provider_payment_id, amount_minor, currency, status, tier, recorded_by)
  VALUES (p_profile_id, v_sub, 'manual', v_ref, p_amount_inr * 100, 'INR', 'captured', p_tier, auth.uid());
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'payment_recorded', 'profile', p_profile_id,
          jsonb_build_object('tier', p_tier, 'amount_inr', p_amount_inr, 'payment_ref', v_ref));
  RETURN v_code;
END $$;

CREATE OR REPLACE FUNCTION public.admin_record_refund(p_payment_id uuid, p_amount_inr int, p_reason text, p_refund_ref text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_pay public.payments%ROWTYPE;
  v_done int;
  v_reason text := NULLIF(btrim(COALESCE(p_reason, '')), '');
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_billing() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT * INTO v_pay FROM public.payments WHERE id = p_payment_id FOR UPDATE;
  IF v_pay.id IS NULL THEN RAISE EXCEPTION 'not_found: payment not found'; END IF;
  IF v_pay.user_id = auth.uid() THEN RAISE EXCEPTION 'forbidden: not your own payment' USING ERRCODE = '42501'; END IF;
  IF v_reason IS NULL OR length(v_reason) < 3 THEN RAISE EXCEPTION 'reason_required: write why the money is returned'; END IF;
  SELECT COALESCE(sum(amount_minor), 0) INTO v_done FROM public.refunds WHERE payment_id = p_payment_id AND status <> 'rejected';
  IF p_amount_inr IS NULL OR p_amount_inr <= 0 OR v_done + p_amount_inr * 100 > v_pay.amount_minor THEN
    RAISE EXCEPTION 'invalid_amount: at most % INR can still be refunded', (v_pay.amount_minor - v_done) / 100;
  END IF;
  INSERT INTO public.refunds(payment_id, amount_minor, reason, status, requested_by, processed_at, refund_ref)
  VALUES (p_payment_id, p_amount_inr * 100, v_reason, 'processed', auth.uid(), now(), NULLIF(btrim(COALESCE(p_refund_ref, '')), ''));
  IF v_done + p_amount_inr * 100 = v_pay.amount_minor THEN
    UPDATE public.payments SET status = 'refunded' WHERE id = p_payment_id;
    -- A full refund ends the plan it paid for.
    UPDATE public.subscriptions SET status = 'cancelled' WHERE id = v_pay.subscription_id AND status = 'active';
  ELSE
    UPDATE public.payments SET status = 'partially_refunded' WHERE id = p_payment_id;
  END IF;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'refund_recorded', 'payment', p_payment_id, jsonb_build_object('amount_inr', p_amount_inr, 'reason', v_reason));
END $$;

CREATE OR REPLACE FUNCTION public.admin_list_payments(p_code text DEFAULT NULL)
RETURNS TABLE (id uuid, public_code text, tier text, amount_inr numeric, refunded_inr numeric,
               payment_ref text, status text, created_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT public.is_billing() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  RETURN QUERY
  SELECT pay.id, COALESCE(p.public_code, 'Unknown'), COALESCE(pay.tier::text, ''), pay.amount_minor / 100.0,
    COALESCE((SELECT sum(r.amount_minor) FROM public.refunds r WHERE r.payment_id = pay.id AND r.status <> 'rejected'), 0) / 100.0,
    pay.provider_payment_id, pay.status, pay.created_at
  FROM public.payments pay LEFT JOIN public.profiles p ON p.id = pay.user_id
  WHERE p_code IS NULL OR btrim(p_code) = '' OR upper(p.public_code) = upper(btrim(p_code))
  ORDER BY pay.created_at DESC LIMIT 200;
END $$;

CREATE OR REPLACE FUNCTION public.admin_list_refunds()
RETURNS TABLE (id uuid, public_code text, amount_inr numeric, reason text, refund_ref text, created_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT public.is_billing() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  RETURN QUERY
  SELECT r.id, COALESCE(p.public_code, 'Unknown'), r.amount_minor / 100.0, r.reason, r.refund_ref, r.created_at
  FROM public.refunds r JOIN public.payments pay ON pay.id = r.payment_id
  LEFT JOIN public.profiles p ON p.id = pay.user_id
  ORDER BY r.created_at DESC LIMIT 200;
END $$;

-- Members see their own refunds (amount and date only).
CREATE OR REPLACE FUNCTION public.my_refunds()
RETURNS TABLE (amount_inr numeric, refund_ref text, created_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT r.amount_minor / 100.0, r.refund_ref, r.created_at FROM public.refunds r
  JOIN public.payments pay ON pay.id = r.payment_id
  WHERE pay.user_id = auth.uid() AND r.status = 'processed' ORDER BY r.created_at DESC;
$$;

-- ============================================================================
-- 4. Auditor: read-only lists that show codes and roles, never names, phones or addresses
-- ============================================================================
CREATE OR REPLACE FUNCTION public.can_audit() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT public.current_app_role() IN ('auditor', 'super_admin');
$$;
REVOKE ALL ON FUNCTION public.can_audit() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_audit() TO authenticated;

CREATE OR REPLACE FUNCTION public.audit_pii_access()
RETURNS TABLE (created_at timestamptz, staff_role text, staff_code text, target_code text, resource text, reason text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT public.can_audit() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  RETURN QUERY
  SELECT l.created_at, COALESCE(ur.role::text, 'former staff'), 'STAFF-' || upper(left(l.admin_id::text, 8)),
    COALESCE(p.public_code, 'Unknown'), l.resource, l.reason
  FROM public.admin_pii_access_logs l
  LEFT JOIN public.user_roles ur ON ur.user_id = l.admin_id
  LEFT JOIN public.profiles p ON p.id = l.target_user_id
  ORDER BY l.created_at DESC LIMIT 300;
END $$;

CREATE OR REPLACE FUNCTION public.audit_actions()
RETURNS TABLE (created_at timestamptz, staff_code text, action text, entity_type text, target_code text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT public.can_audit() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  RETURN QUERY
  SELECT a.created_at, CASE WHEN a.actor_id IS NULL THEN 'system' ELSE 'STAFF-' || upper(left(a.actor_id::text, 8)) END,
    a.action, a.entity_type, p.public_code
  FROM public.audit_logs a LEFT JOIN public.profiles p ON p.id = a.entity_id
  ORDER BY a.created_at DESC LIMIT 300;
END $$;

CREATE OR REPLACE FUNCTION public.audit_consents()
RETURNS TABLE (created_at timestamptz, public_code text, kind text, item text, granted boolean, policy_version text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT public.can_audit() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  RETURN QUERY
  SELECT * FROM (
    SELECT c.created_at, COALESCE(p.public_code, 'Unknown'), 'consent'::text, c.purpose, c.granted, c.policy_version
    FROM public.consent_logs c LEFT JOIN public.profiles p ON p.id = c.user_id
    UNION ALL
    SELECT pa.created_at, COALESCE(p.public_code, 'Unknown'), 'policy'::text, pa.policy_type, true, pa.policy_version
    FROM public.policy_acceptances pa LEFT JOIN public.profiles p ON p.id = pa.user_id
  ) x ORDER BY 1 DESC LIMIT 300;
END $$;

CREATE OR REPLACE FUNCTION public.audit_tickets()
RETURNS TABLE (ticket_code text, category text, status text, sla_due_at timestamptz, resolved_at timestamptz,
               created_at timestamptz, sla_missed boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT public.can_audit() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  RETURN QUERY
  SELECT g.ticket_code, g.category, g.status, g.sla_due_at, g.resolved_at, g.created_at,
    COALESCE(g.resolved_at, now()) > g.sla_due_at
  FROM public.grievance_tickets g ORDER BY g.created_at DESC LIMIT 300;
END $$;

DO $$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'admin_billing_lookup(text)', 'admin_record_payment(uuid, public.membership_tier, int, text)',
    'admin_record_refund(uuid, int, text, text)', 'admin_list_payments(text)', 'admin_list_refunds()', 'my_refunds()',
    'audit_pii_access()', 'audit_actions()', 'audit_consents()', 'audit_tickets()'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%s TO authenticated', f);
  END LOOP;
END $$;

-- 20260118000000_partner_preferences_checks.sql
-- Partner preferences already exist (phase 1). They only filter Discover; there is never a match score.
-- Sanity limits so saved ranges always make sense. NOT VALID keeps any older rows untouched.
ALTER TABLE public.partner_preferences DROP CONSTRAINT IF EXISTS partner_prefs_ranges;
ALTER TABLE public.partner_preferences ADD CONSTRAINT partner_prefs_ranges CHECK (
  min_age BETWEEN 18 AND 99 AND max_age BETWEEN 18 AND 99 AND min_age <= max_age
  AND (min_height_cm IS NULL OR min_height_cm BETWEEN 120 AND 230)
  AND (max_height_cm IS NULL OR max_height_cm BETWEEN 120 AND 230)
  AND (min_height_cm IS NULL OR max_height_cm IS NULL OR min_height_cm <= max_height_cm)
  AND cardinality(preferred_districts) <= 20 AND cardinality(preferred_languages) <= 10
  AND (notes IS NULL OR length(notes) <= 500)
) NOT VALID;

-- 20260119000000_member_deletion_any_stage.sql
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
