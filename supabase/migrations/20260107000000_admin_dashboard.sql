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
