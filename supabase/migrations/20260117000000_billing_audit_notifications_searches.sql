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
