-- MiLora database setup, PART 4 of 4. Run parts in order: 1, 2, 3, 4. Paste the whole part, press Run, wait for Success.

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

-- Done. Next: sign up in the app, then make yourself super admin (see docs/EASY_SETUP.md).
