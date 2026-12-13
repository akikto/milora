-- ============================================================================
-- MiLora Phase 1 Module 2: Membership Plans, Subscriptions, Request Quotas &
-- Idempotent Payment Webhooks
-- Additive migration built on v7 + 20260104000000_security_fixes.sql
-- Does NOT modify any earlier migration file.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. MEMBERSHIP TIER ENUM & FEATURE FLAG (payments_enabled)
-- ----------------------------------------------------------------------------
DO $$
BEGIN
  CREATE TYPE public.membership_tier AS ENUM ('free', 'premium', 'vip');
EXCEPTION
  WHEN duplicate_object THEN NULL;
END $$;

CREATE TABLE IF NOT EXISTS public.feature_flags (
  key TEXT PRIMARY KEY,
  enabled BOOLEAN NOT NULL DEFAULT true,
  updated_by UUID REFERENCES auth.users(id),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO public.feature_flags (key, enabled)
VALUES ('payments_enabled', true)
ON CONFLICT (key) DO NOTHING;

-- ----------------------------------------------------------------------------
-- 2. MEMBERSHIP PLANS (Database-configurable pricing & limits)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.membership_plans (
  tier public.membership_tier PRIMARY KEY,
  name TEXT NOT NULL,
  price_inr INT NOT NULL CHECK (price_inr >= 0),
  validity_days INT NOT NULL CHECK (validity_days > 0),
  max_pending_requests INT NOT NULL CHECK (max_pending_requests >= 0),
  max_shortlists INT NOT NULL DEFAULT 10 CHECK (max_shortlists >= 0),
  max_saved_searches INT NOT NULL DEFAULT 1 CHECK (max_saved_searches >= 0),
  can_share_family_link BOOLEAN NOT NULL DEFAULT false,
  is_active BOOLEAN NOT NULL DEFAULT true,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO public.membership_plans (
  tier, name, price_inr, validity_days, max_pending_requests,
  max_shortlists, max_saved_searches, can_share_family_link, is_active
) VALUES
  ('free',    'Free',    0,    36500, 2,  10,  1,  false, true),
  ('premium', 'Premium', 999,  90,    5,  50,  5,  true,  true),
  ('vip',     'VIP',     2999, 180,   10, 150, 15, true,  true)
ON CONFLICT (tier) DO UPDATE
SET
  name = EXCLUDED.name,
  price_inr = EXCLUDED.price_inr,
  validity_days = EXCLUDED.validity_days,
  max_pending_requests = EXCLUDED.max_pending_requests,
  max_shortlists = EXCLUDED.max_shortlists,
  max_saved_searches = EXCLUDED.max_saved_searches,
  can_share_family_link = EXCLUDED.can_share_family_link,
  updated_at = now();

-- ----------------------------------------------------------------------------
-- 3. SUBSCRIPTIONS, PAYMENTS & WEBHOOK EVENTS (Idempotent & Tamper-Proof)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.subscriptions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  tier public.membership_tier NOT NULL DEFAULT 'free',
  status TEXT NOT NULL CHECK (status IN ('active', 'expired', 'cancelled')),
  source TEXT NOT NULL DEFAULT 'web_razorpay'
    CHECK (source IN ('web_razorpay', 'play_billing', 'apple_iap', 'admin_grant')),
  starts_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  ends_at TIMESTAMPTZ NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (ends_at > starts_at)
);

ALTER TABLE public.subscriptions
  ADD COLUMN IF NOT EXISTS source TEXT NOT NULL DEFAULT 'web_razorpay';

CREATE TABLE IF NOT EXISTS public.payments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id),
  subscription_id UUID REFERENCES public.subscriptions(id),
  tier public.membership_tier NOT NULL,
  provider TEXT NOT NULL CHECK (provider IN ('razorpay', 'google_play', 'apple_iap')),
  provider_order_id TEXT UNIQUE,
  provider_payment_id TEXT UNIQUE,
  amount_paise INT NOT NULL CHECK (amount_paise >= 0),
  currency TEXT NOT NULL DEFAULT 'INR',
  status TEXT NOT NULL CHECK (status IN ('created', 'captured', 'failed', 'refunded')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.webhook_events (
  provider_event_id TEXT PRIMARY KEY,
  provider TEXT NOT NULL,
  event_type TEXT NOT NULL DEFAULT 'unknown',
  payload JSONB NOT NULL,
  processed_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE public.webhook_events
  ADD COLUMN IF NOT EXISTS event_type TEXT NOT NULL DEFAULT 'unknown';

CREATE INDEX IF NOT EXISTS idx_subscriptions_user_active
  ON public.subscriptions (user_id, status, ends_at DESC);

CREATE INDEX IF NOT EXISTS idx_payments_user_created
  ON public.payments (user_id, created_at DESC);

-- Append-only guard on webhook_events (reuses milora_reject_append_only_mutation)
DROP TRIGGER IF EXISTS trg_immutable_webhook_events ON public.webhook_events;
CREATE TRIGGER trg_immutable_webhook_events
BEFORE UPDATE OR DELETE ON public.webhook_events
FOR EACH ROW EXECUTE FUNCTION public.milora_reject_append_only_mutation();

-- ----------------------------------------------------------------------------
-- 4. STRICT RLS ON ALL BILLING TABLES
-- ----------------------------------------------------------------------------
ALTER TABLE public.membership_plans ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.subscriptions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.webhook_events ENABLE ROW LEVEL SECURITY;

-- membership_plans: readable by everyone; editable ONLY by super_admin
DROP POLICY IF EXISTS "plans_public_read" ON public.membership_plans;
CREATE POLICY "plans_public_read" ON public.membership_plans
  FOR SELECT
  USING (is_active = true OR public.current_user_role()::TEXT = 'super_admin');

DROP POLICY IF EXISTS "plans_super_admin_write" ON public.membership_plans;
CREATE POLICY "plans_super_admin_write" ON public.membership_plans
  FOR ALL
  USING (public.current_user_role()::TEXT = 'super_admin')
  WITH CHECK (public.current_user_role()::TEXT = 'super_admin');

-- subscriptions: member reads own; staff reads; ONLY super_admin or service_role writes
DROP POLICY IF EXISTS "subs_select_own_or_staff" ON public.subscriptions;
CREATE POLICY "subs_select_own_or_staff" ON public.subscriptions
  FOR SELECT
  USING (
    user_id = auth.uid()
    OR public.is_staff_reviewer()
    OR public.current_user_role()::TEXT IN ('billing_admin', 'auditor')
  );

DROP POLICY IF EXISTS "subs_super_admin_write" ON public.subscriptions;
CREATE POLICY "subs_super_admin_write" ON public.subscriptions
  FOR ALL
  USING (public.current_user_role()::TEXT = 'super_admin')
  WITH CHECK (public.current_user_role()::TEXT = 'super_admin');

-- payments: member reads own; staff/billing/auditor reads; ONLY server/super_admin writes
DROP POLICY IF EXISTS "payments_select_own_or_staff" ON public.payments;
CREATE POLICY "payments_select_own_or_staff" ON public.payments
  FOR SELECT
  USING (
    user_id = auth.uid()
    OR public.is_staff_reviewer()
    OR public.current_user_role()::TEXT IN ('billing_admin', 'auditor')
  );

DROP POLICY IF EXISTS "payments_super_admin_write" ON public.payments;
CREATE POLICY "payments_super_admin_write" ON public.payments
  FOR ALL
  USING (public.current_user_role()::TEXT = 'super_admin')
  WITH CHECK (public.current_user_role()::TEXT = 'super_admin');

-- webhook_events: ZERO client policies (service_role only)

-- ----------------------------------------------------------------------------
-- 5. ENTITLEMENT CALCULATION & CONTACT REQUEST QUOTA ENFORCEMENT
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_member_entitlement(p_user_id UUID)
RETURNS TABLE (
  tier public.membership_tier,
  plan_name TEXT,
  price_inr INT,
  max_pending_requests INT,
  active_pending_requests INT,
  max_shortlists INT,
  max_saved_searches INT,
  can_share_family_link BOOLEAN,
  subscription_ends_at TIMESTAMPTZ
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_active_tier public.membership_tier := 'free';
  v_ends_at TIMESTAMPTZ := NULL;
  v_pending_count INT := 0;
BEGIN
  SELECT s.tier, s.ends_at
    INTO v_active_tier, v_ends_at
  FROM public.subscriptions s
  WHERE s.user_id = p_user_id
    AND s.status = 'active'
    AND s.starts_at <= now()
    AND s.ends_at > now()
  ORDER BY s.ends_at DESC
  LIMIT 1;

  IF NOT FOUND THEN
    v_active_tier := 'free';
    v_ends_at := NULL;
  END IF;

  SELECT count(*)::INT
    INTO v_pending_count
  FROM public.contact_requests cr
  WHERE cr.requester_id = p_user_id
    AND cr.status IN (
      'submitted',
      'pending_admin_review',
      'requester_contact_pending',
      'requester_verified',
      'second_party_contact_pending',
      'waiting_for_second_party_consent',
      'more_info_requested',
      'second_party_accepted',
      'waiting_for_final_confirmation'
    )
    AND (cr.expires_at IS NULL OR cr.expires_at > now());

  RETURN QUERY
  SELECT
    mp.tier,
    mp.name,
    mp.price_inr,
    mp.max_pending_requests,
    v_pending_count,
    mp.max_shortlists,
    mp.max_saved_searches,
    mp.can_share_family_link,
    v_ends_at
  FROM public.membership_plans mp
  WHERE mp.tier = v_active_tier;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_my_entitlement()
RETURNS TABLE (
  tier public.membership_tier,
  plan_name TEXT,
  price_inr INT,
  max_pending_requests INT,
  active_pending_requests INT,
  max_shortlists INT,
  max_saved_searches INT,
  can_share_family_link BOOLEAN,
  subscription_ends_at TIMESTAMPTZ
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'unauthenticated' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY SELECT * FROM public.get_member_entitlement(auth.uid());
END;
$$;

REVOKE ALL ON FUNCTION public.get_member_entitlement(UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_my_entitlement() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_my_entitlement() TO authenticated;

-- Trigger: Enforce active pending contact request quota on contact_requests INSERT
CREATE OR REPLACE FUNCTION public.enforce_contact_request_quota()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_ent RECORD;
BEGIN
  SELECT * INTO v_ent FROM public.get_member_entitlement(NEW.requester_id);

  IF v_ent.active_pending_requests >= v_ent.max_pending_requests THEN
    RAISE EXCEPTION 'request_quota_exceeded: Active contact request limit (%) reached for your % plan',
      v_ent.max_pending_requests, v_ent.plan_name;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_enforce_contact_request_quota ON public.contact_requests;
CREATE TRIGGER trg_enforce_contact_request_quota
BEFORE INSERT ON public.contact_requests
FOR EACH ROW EXECUTE FUNCTION public.enforce_contact_request_quota();

-- ----------------------------------------------------------------------------
-- 6. SERVER-ONLY IDEMPOTENT SUBSCRIPTION ACTIVATION RPC (service_role ONLY)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.activate_subscription_from_webhook(
  p_provider TEXT,
  p_provider_event_id TEXT,
  p_event_type TEXT,
  p_provider_order_id TEXT,
  p_provider_payment_id TEXT,
  p_user_id UUID,
  p_tier public.membership_tier,
  p_amount_paise INT,
  p_payload JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_inserted_event TEXT;
  v_plan public.membership_plans;
  v_sub_id UUID;
  v_ends_at TIMESTAMPTZ;
BEGIN
  IF p_tier NOT IN ('premium', 'vip') THEN
    RAISE EXCEPTION 'invalid_paid_tier: Only premium or vip plans can be activated via payment';
  END IF;

  -- Idempotency check on provider_event_id
  INSERT INTO public.webhook_events (provider_event_id, provider, event_type, payload)
  VALUES (p_provider_event_id, p_provider, p_event_type, p_payload)
  ON CONFLICT (provider_event_id) DO NOTHING
  RETURNING provider_event_id INTO v_inserted_event;

  IF v_inserted_event IS NULL THEN
    RETURN jsonb_build_object('duplicate', true, 'activated', false);
  END IF;

  SELECT * INTO v_plan
  FROM public.membership_plans
  WHERE tier = p_tier AND is_active = true;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'plan_not_found: Plan % is not active', p_tier;
  END IF;

  -- Server-side price verification: paid amount must match DB plan price in paise
  IF p_amount_paise <> (v_plan.price_inr * 100) THEN
    RAISE EXCEPTION 'amount_mismatch: Paid % paise does not match plan price % paise',
      p_amount_paise, (v_plan.price_inr * 100);
  END IF;

  -- Expire any currently active subscription for this user before activating the new one
  UPDATE public.subscriptions
  SET status = 'expired'
  WHERE user_id = p_user_id AND status = 'active';

  v_ends_at := now() + make_interval(days => v_plan.validity_days);

  INSERT INTO public.subscriptions (user_id, tier, status, source, starts_at, ends_at)
  VALUES (
    p_user_id,
    p_tier,
    'active',
    CASE
      WHEN p_provider = 'razorpay' THEN 'web_razorpay'
      WHEN p_provider = 'google_play' THEN 'play_billing'
      ELSE 'apple_iap'
    END,
    now(),
    v_ends_at
  )
  RETURNING id INTO v_sub_id;

  INSERT INTO public.payments (
    user_id, subscription_id, tier, provider, provider_order_id,
    provider_payment_id, amount_paise, currency, status
  ) VALUES (
    p_user_id, v_sub_id, p_tier, p_provider, p_provider_order_id,
    p_provider_payment_id, p_amount_paise, 'INR', 'captured'
  )
  ON CONFLICT (provider_order_id) DO UPDATE
  SET
    subscription_id = EXCLUDED.subscription_id,
    provider_payment_id = EXCLUDED.provider_payment_id,
    amount_paise = EXCLUDED.amount_paise,
    status = 'captured',
    updated_at = now();

  INSERT INTO public.audit_logs (actor_id, action, entity_type, entity_id, details)
  VALUES (
    NULL,
    'subscription_activated_via_webhook',
    'subscription',
    v_sub_id,
    jsonb_build_object(
      'user_id', p_user_id,
      'tier', p_tier,
      'provider', p_provider,
      'provider_event_id', p_provider_event_id,
      'amount_paise', p_amount_paise,
      'ends_at', v_ends_at
    )
  );

  RETURN jsonb_build_object(
    'duplicate', false,
    'activated', true,
    'subscription_id', v_sub_id,
    'tier', p_tier,
    'ends_at', v_ends_at
  );
END;
$$;

REVOKE ALL ON FUNCTION public.activate_subscription_from_webhook(
  TEXT, TEXT, TEXT, TEXT, TEXT, UUID, public.membership_tier, INT, JSONB
) FROM PUBLIC, anon, authenticated;