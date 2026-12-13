-- ============================================================================
-- MiLora Phase 1 Complete Schema, Triggers, Views, Indexes & Strict RLS
-- Single Source of Truth: MiLora Master Blueprint v2.5
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ----------------------------------------------------------------------------
-- 1. ENUMS
-- ----------------------------------------------------------------------------
CREATE TYPE public.app_role AS ENUM (
  'member',
  'reviewer_admin',
  'matchmaker_admin',
  'billing_admin',
  'super_admin',
  'auditor'
);

CREATE TYPE public.account_status AS ENUM (
  'email_verification_pending',
  'phone_verification_pending',
  'profile_incomplete',
  'submitted_for_review',
  'under_admin_review',
  'approved',
  'rejected',
  'changes_requested',
  'paused',
  'in_conversation',
  'suspended',
  'deactivated',
  'deletion_requested',
  'deleted'
);

CREATE TYPE public.gender_type AS ENUM ('female', 'male');

CREATE TYPE public.marital_status_type AS ENUM (
  'never_married',
  'divorced',
  'widowed'
);

CREATE TYPE public.request_status AS ENUM (
  'submitted',
  'pending_admin_review',
  'requester_contact_pending',
  'requester_verified',
  'second_party_contact_pending',
  'waiting_for_second_party_consent',
  'more_info_requested',
  'second_party_accepted',
  'second_party_declined',
  'waiting_for_final_confirmation',
  'mutual_consent_confirmed',
  'introduction_scheduled',
  'introduction_completed',
  'in_conversation',
  'marriage_confirmed',
  'expired',
  'closed',
  'cancelled'
);

CREATE TYPE public.membership_tier AS ENUM ('free', 'premium', 'vip');

-- ----------------------------------------------------------------------------
-- 2. NON-SEQUENTIAL CODE GENERATOR (BR-XXXXXX, GR-XXXXXX, CR-XXXXXX)
--    Cryptographically random, checksummed, and never recycled (§10.4)
-- ----------------------------------------------------------------------------
CREATE TABLE public.issued_public_codes (
  code TEXT PRIMARY KEY,
  issued_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE OR REPLACE FUNCTION public.generate_unique_public_code(prefix TEXT)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  candidate TEXT;
  base_num INT;
  chk_digit INT;
  attempts INT := 0;
BEGIN
  LOOP
    attempts := attempts + 1;
    IF attempts > 30 THEN
      RAISE EXCEPTION 'Could not generate unique code for prefix %', prefix;
    END IF;
    base_num := 10000 + (
      (('x' || encode(gen_random_bytes(4), 'hex'))::bit(32)::bigint & 2147483647) % 90000
    )::INT;
    chk_digit := (
      ((base_num / 10000) % 10) * 3 +
      ((base_num / 1000) % 10) * 7 +
      ((base_num / 100) % 10) * 1 +
      ((base_num / 10) % 10) * 3 +
      (base_num % 10) * 7
    ) % 10;
    candidate := prefix || '-' || base_num::TEXT || chk_digit::TEXT;
    BEGIN
      INSERT INTO public.issued_public_codes(code) VALUES (candidate);
      RETURN candidate;
    EXCEPTION WHEN unique_violation THEN
      -- Collision or retired code; retry
    END;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.verify_public_code_checksum(code TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  digits TEXT;
  base_num INT;
  expected_chk INT;
  actual_chk INT;
BEGIN
  IF code !~ '^(BR|GR|CR)-[0-9]{6}$' THEN
    RETURN false;
  END IF;
  digits := substring(code FROM 4 FOR 6);
  base_num := substring(digits FROM 1 FOR 5)::INT;
  actual_chk := substring(digits FROM 6 FOR 1)::INT;
  expected_chk := (
    ((base_num / 10000) % 10) * 3 +
    ((base_num / 1000) % 10) * 7 +
    ((base_num / 100) % 10) * 1 +
    ((base_num / 10) % 10) * 3 +
    (base_num % 10) * 7
  ) % 10;
  RETURN actual_chk = expected_chk;
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. ROLES & STAFF HELPERS
-- ----------------------------------------------------------------------------
CREATE TABLE public.user_roles (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  role public.app_role NOT NULL DEFAULT 'member',
  assigned_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE OR REPLACE FUNCTION public.current_app_role()
RETURNS public.app_role
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
  SELECT COALESCE(
    (SELECT role FROM public.user_roles WHERE user_id = auth.uid()),
    'member'::public.app_role
  );
$$;

CREATE OR REPLACE FUNCTION public.is_staff()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
  SELECT public.current_app_role() IN (
    'reviewer_admin',
    'matchmaker_admin',
    'billing_admin',
    'super_admin'
  );
$$;

CREATE OR REPLACE FUNCTION public.is_super_admin()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
  SELECT public.current_app_role() = 'super_admin';
$$;

CREATE OR REPLACE FUNCTION public.is_auditor()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, auth
AS $$
  SELECT public.current_app_role() = 'auditor';
$$;

-- ----------------------------------------------------------------------------
-- 4. AUTH, IDENTITY & KYC TABLES (Private from other members per §17)
-- ----------------------------------------------------------------------------
CREATE TABLE public.user_contacts_private (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  legal_name TEXT NOT NULL,
  email TEXT NOT NULL,
  phone TEXT NOT NULL,
  dob DATE NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.verification_tokens (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  channel TEXT NOT NULL CHECK (channel IN ('email', 'phone')),
  token_hash TEXT NOT NULL,
  expires_at TIMESTAMPTZ NOT NULL,
  consumed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.kyc_verifications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  status TEXT NOT NULL CHECK (status IN ('pending', 'verified', 'rejected', 'underage_flagged')),
  id_hash TEXT,
  reviewed_by UUID REFERENCES auth.users(id),
  reviewed_at TIMESTAMPTZ,
  purged_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.banned_identifier_hashes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  identifier_hash TEXT NOT NULL UNIQUE,
  reason_code TEXT NOT NULL,
  created_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.user_sessions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  device_label TEXT NOT NULL,
  user_agent TEXT,
  ip_hash TEXT,
  last_active_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  revoked_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.account_recovery_requests (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  verified_email TEXT NOT NULL,
  new_phone TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
  reviewed_by UUID REFERENCES auth.users(id),
  reviewed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- 5. PROFILE, BIODATA, PRIVACY & AVAILABILITY TABLES
-- ----------------------------------------------------------------------------
CREATE TABLE public.profiles (
  id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  public_code TEXT UNIQUE NOT NULL,
  display_name TEXT NOT NULL,
  gender public.gender_type NOT NULL,
  age_years INT NOT NULL CHECK (age_years >= 18),
  status public.account_status NOT NULL DEFAULT 'profile_incomplete',
  kyc_verified BOOLEAN NOT NULL DEFAULT false,
  country TEXT NOT NULL DEFAULT 'India',
  state TEXT NOT NULL DEFAULT 'West Bengal',
  district TEXT NOT NULL,
  city_town TEXT NOT NULL,
  locality_public TEXT,
  has_approved_photo BOOLEAN NOT NULL DEFAULT false,
  approved_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.profile_biodata (
  profile_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  height_cm INT NOT NULL CHECK (height_cm BETWEEN 120 AND 230),
  marital_status public.marital_status_type NOT NULL DEFAULT 'never_married',
  mother_tongue TEXT NOT NULL,
  spoken_languages TEXT[] NOT NULL DEFAULT '{}',
  nationality TEXT NOT NULL DEFAULT 'Indian',
  highest_qualification TEXT NOT NULL,
  institution TEXT,
  occupation TEXT NOT NULL,
  employment_type TEXT,
  company_optional TEXT,
  job_location TEXT,
  income_amount NUMERIC(12,2),
  income_currency TEXT DEFAULT 'INR',
  income_period TEXT CHECK (income_period IN ('monthly', 'annual')),
  income_annual_normalized NUMERIC(14,2),
  parent_occupations_optional TEXT,
  family_type TEXT,
  siblings_summary TEXT,
  food_preference TEXT,
  hobbies TEXT,
  about_me TEXT,
  future_plans TEXT,
  marriage_intent TEXT,
  marriage_timeline TEXT,
  previous_marriage_details TEXT,
  expectations TEXT,
  community_optional TEXT,
  show_community BOOLEAN NOT NULL DEFAULT false,
  astro_optional TEXT,
  show_astro BOOLEAN NOT NULL DEFAULT false,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Optional self-declared health note: isolated at same RLS tier as address (§6)
CREATE TABLE public.profile_health_private (
  profile_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  health_note TEXT,
  show_on_mediated_intro BOOLEAN NOT NULL DEFAULT false,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Private Address (Owner + Staff only; PIN never on public cards)
CREATE TABLE public.profile_addresses (
  profile_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  country TEXT NOT NULL DEFAULT 'India',
  state TEXT NOT NULL DEFAULT 'West Bengal',
  district TEXT NOT NULL,
  block TEXT,
  city_town TEXT NOT NULL,
  post_office TEXT,
  pin_code TEXT NOT NULL,
  locality TEXT,
  full_address TEXT NOT NULL,
  show_locality_publicly BOOLEAN NOT NULL DEFAULT false,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- PIN Centroid Coordinates (Server/System ONLY - zero client access)
CREATE TABLE public.profile_coordinates (
  profile_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  lat_pin_centroid DOUBLE PRECISION NOT NULL,
  lng_pin_centroid DOUBLE PRECISION NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.partner_preferences (
  profile_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  min_age INT NOT NULL DEFAULT 18,
  max_age INT NOT NULL DEFAULT 60,
  min_height_cm INT,
  max_height_cm INT,
  preferred_districts TEXT[] NOT NULL DEFAULT '{}',
  preferred_marital_statuses public.marital_status_type[] NOT NULL DEFAULT '{}',
  preferred_languages TEXT[] NOT NULL DEFAULT '{}',
  notes TEXT,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.user_availability (
  profile_id UUID PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  days_of_week TEXT[] NOT NULL DEFAULT '{}',
  time_from TIME NOT NULL,
  time_to TIME NOT NULL,
  timezone_iana TEXT NOT NULL DEFAULT 'Asia/Kolkata',
  preferred_channel TEXT NOT NULL CHECK (preferred_channel IN ('call', 'whatsapp', 'sms', 'email')),
  message_before_call BOOLEAN NOT NULL DEFAULT true,
  quiet_hours_start TIME,
  quiet_hours_end TIME,
  blackout_dates DATE[] NOT NULL DEFAULT '{}',
  note TEXT,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Append-Only Consent Log
CREATE TABLE public.consent_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id),
  purpose TEXT NOT NULL,
  granted BOOLEAN NOT NULL,
  policy_version TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.saved_searches (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  filters JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Hide-from list for selected districts, PINs, or workplace keywords (§16)
CREATE TABLE public.profile_exclusions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  exclusion_type TEXT NOT NULL CHECK (exclusion_type IN ('district', 'pin_code', 'workplace_keyword')),
  exclusion_value TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (profile_id, exclusion_type, exclusion_value)
);

-- Append-Only Versioned Policy Acceptances (§16)
CREATE TABLE public.policy_acceptances (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id),
  policy_type TEXT NOT NULL CHECK (policy_type IN ('terms', 'privacy', 'refund', 'community_guidelines')),
  policy_version TEXT NOT NULL,
  accepted_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- 6. MEDIA, PHOTO ZERO-TRUST & FAMILY SHARE LINKS
-- ----------------------------------------------------------------------------
CREATE TABLE public.photo_hashes (
  perceptual_hash TEXT PRIMARY KEY,
  profile_id UUID REFERENCES public.profiles(id) ON DELETE SET NULL,
  is_banned BOOLEAN NOT NULL DEFAULT false,
  reason_code TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.profile_photos (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  storage_path TEXT NOT NULL,
  perceptual_hash TEXT NOT NULL,
  is_primary BOOLEAN NOT NULL DEFAULT false,
  review_status TEXT NOT NULL DEFAULT 'pending' CHECK (review_status IN ('pending', 'approved', 'rejected')),
  reviewed_by UUID REFERENCES auth.users(id),
  reviewed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.photo_access_grants (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  photo_owner_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  viewer_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  owner_consented_at TIMESTAMPTZ,
  admin_granted_by UUID REFERENCES auth.users(id),
  admin_granted_at TIMESTAMPTZ,
  expires_at TIMESTAMPTZ NOT NULL,
  revoked_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (photo_owner_id <> viewer_id)
);

CREATE TABLE public.photo_view_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  grant_id UUID NOT NULL REFERENCES public.photo_access_grants(id),
  viewer_id UUID NOT NULL REFERENCES public.profiles(id),
  photo_id UUID NOT NULL REFERENCES public.profile_photos(id),
  viewed_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.family_share_links (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  token_hash TEXT UNIQUE NOT NULL,
  passcode_hash TEXT NOT NULL,
  max_views INT NOT NULL DEFAULT 10 CHECK (max_views BETWEEN 1 AND 50),
  view_count INT NOT NULL DEFAULT 0,
  expires_at TIMESTAMPTZ NOT NULL DEFAULT (now() + INTERVAL '72 hours'),
  revoked_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- 7. MATCHMAKING, SAFETY, REQUESTS & OUTCOMES
-- ----------------------------------------------------------------------------
CREATE TABLE public.shortlists (
  owner_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  target_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (owner_id, target_id),
  CHECK (owner_id <> target_id)
);

CREATE TABLE public.blocks (
  blocker_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  blocked_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (blocker_id, blocked_id),
  CHECK (blocker_id <> blocked_id)
);

-- Helper for mutual silent blocking without exposing blocks rows to blocked party
CREATE OR REPLACE FUNCTION public.is_blocked_between(user_a UUID, user_b UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.blocks
    WHERE (blocker_id = user_a AND blocked_id = user_b)
       OR (blocker_id = user_b AND blocked_id = user_a)
  );
$$;

CREATE TABLE public.reports (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  reporter_id UUID NOT NULL REFERENCES public.profiles(id),
  reported_id UUID NOT NULL REFERENCES public.profiles(id),
  category TEXT NOT NULL CHECK (category IN ('dowry_demand', 'harassment', 'fraud', 'fake_profile', 'caste_abuse', 'underage_concern', 'other')),
  details TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'reviewing', 'resolved', 'dismissed')),
  reviewed_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (reporter_id <> reported_id)
);

-- Contact Requests: NO requester_note column here per Blueprint v2.4 Column-Isolation Rule
CREATE TABLE public.contact_requests (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  request_code TEXT UNIQUE NOT NULL,
  requester_id UUID NOT NULL REFERENCES public.profiles(id),
  target_id UUID NOT NULL REFERENCES public.profiles(id),
  linked_reverse_request_id UUID REFERENCES public.contact_requests(id),
  status public.request_status NOT NULL DEFAULT 'submitted',
  preferred_channel TEXT NOT NULL CHECK (preferred_channel IN ('call', 'whatsapp', 'sms', 'email')),
  preferred_date DATE NOT NULL,
  preferred_time TIME NOT NULL,
  requester_consented_at TIMESTAMPTZ,
  target_consented_at TIMESTAMPTZ,
  assigned_admin_id UUID REFERENCES auth.users(id),
  locked_by_admin_id UUID REFERENCES auth.users(id),
  locked_at TIMESTAMPTZ,
  expires_at TIMESTAMPTZ NOT NULL DEFAULT (now() + INTERVAL '14 days'),
  version INT NOT NULL DEFAULT 1,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (requester_id <> target_id)
);

-- Isolated Admin-Only Notes for Contact Requests (Member B can NEVER read this)
CREATE TABLE public.contact_request_admin_notes (
  request_id UUID PRIMARY KEY REFERENCES public.contact_requests(id) ON DELETE CASCADE,
  requester_note TEXT,
  admin_internal_notes TEXT,
  rejection_reason_code TEXT,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Append-Only Contact Request Events
CREATE TABLE public.contact_request_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  request_id UUID NOT NULL REFERENCES public.contact_requests(id),
  actor_id UUID REFERENCES auth.users(id),
  from_status public.request_status,
  to_status public.request_status NOT NULL,
  metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.mediated_qa (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  request_id UUID NOT NULL REFERENCES public.contact_requests(id) ON DELETE CASCADE,
  asked_by_role TEXT NOT NULL CHECK (asked_by_role IN ('requester', 'target')),
  question_safe TEXT NOT NULL,
  answer_safe TEXT,
  moderated_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  answered_at TIMESTAMPTZ
);

CREATE TABLE public.admin_call_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  request_id UUID REFERENCES public.contact_requests(id) ON DELETE SET NULL,
  profile_id UUID NOT NULL REFERENCES public.profiles(id),
  admin_id UUID NOT NULL REFERENCES auth.users(id),
  direction TEXT NOT NULL CHECK (direction IN ('outbound', 'inbound')),
  outcome TEXT NOT NULL CHECK (outcome IN ('connected', 'no_answer', 'busy', 'callback_requested', 'wrong_number')),
  summary TEXT NOT NULL,
  called_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.follow_up_tasks (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  request_id UUID REFERENCES public.contact_requests(id) ON DELETE CASCADE,
  profile_id UUID REFERENCES public.profiles(id) ON DELETE CASCADE,
  assigned_admin_id UUID REFERENCES auth.users(id),
  due_at TIMESTAMPTZ NOT NULL,
  status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'completed', 'cancelled')),
  note TEXT NOT NULL,
  completed_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.trust_flags (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id UUID REFERENCES public.profiles(id),
  request_id UUID REFERENCES public.contact_requests(id),
  signal_type TEXT NOT NULL,
  details JSONB NOT NULL DEFAULT '{}'::jsonb,
  resolved_by UUID REFERENCES auth.users(id),
  resolved_at TIMESTAMPTZ,
  resolution_code TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.introductions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  request_id UUID NOT NULL UNIQUE REFERENCES public.contact_requests(id) ON DELETE CASCADE,
  mode TEXT NOT NULL DEFAULT 'admin_phone' CHECK (mode IN ('admin_phone', 'masked_bridge', 'mediated_video', 'direct_exception')),
  scheduled_at TIMESTAMPTZ NOT NULL,
  completed_at TIMESTAMPTZ,
  coordinator_id UUID NOT NULL REFERENCES auth.users(id),
  exception_checker_admin_id UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.match_outcomes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  request_id UUID NOT NULL UNIQUE REFERENCES public.contact_requests(id) ON DELETE CASCADE,
  outcome TEXT NOT NULL CHECK (outcome IN ('introduction_done', 'not_proceeding', 'marriage_confirmed')),
  recorded_by UUID NOT NULL REFERENCES auth.users(id),
  story_consent_granted BOOLEAN NOT NULL DEFAULT false,
  recorded_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- 8. MEMBERSHIP & BILLING TABLES
-- ----------------------------------------------------------------------------
CREATE TABLE public.membership_plans (
  tier public.membership_tier PRIMARY KEY,
  name TEXT NOT NULL,
  price_inr INT NOT NULL CHECK (price_inr >= 0),
  validity_days INT NOT NULL CHECK (validity_days > 0),
  max_pending_requests INT NOT NULL CHECK (max_pending_requests >= 0),
  max_shortlists INT NOT NULL CHECK (max_shortlists >= 0),
  max_saved_searches INT NOT NULL CHECK (max_saved_searches >= 0),
  max_active_share_links INT NOT NULL DEFAULT 0 CHECK (max_active_share_links >= 0),
  can_share_family_link BOOLEAN NOT NULL DEFAULT false
);

INSERT INTO public.membership_plans (
  tier, name, price_inr, validity_days, max_pending_requests,
  max_shortlists, max_saved_searches, max_active_share_links, can_share_family_link
) VALUES
  ('free', 'Free', 0, 36500, 2, 10, 1, 0, false),
  ('premium', 'Premium', 999, 90, 5, 50, 5, 3, true),
  ('vip', 'VIP', 2999, 180, 10, 150, 15, 10, true);

CREATE TABLE public.subscriptions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  tier public.membership_tier NOT NULL DEFAULT 'free',
  status TEXT NOT NULL CHECK (status IN ('active', 'expired', 'cancelled')),
  source TEXT NOT NULL DEFAULT 'web_razorpay' CHECK (source IN ('web_razorpay', 'play_billing', 'apple_iap', 'admin_grant')),
  starts_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  ends_at TIMESTAMPTZ NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.promo_offers (
  code TEXT PRIMARY KEY,
  discount_percent INT NOT NULL CHECK (discount_percent BETWEEN 1 AND 100),
  max_redemptions INT,
  redemption_count INT NOT NULL DEFAULT 0,
  valid_until TIMESTAMPTZ NOT NULL,
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.payments (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id),
  subscription_id UUID REFERENCES public.subscriptions(id),
  provider TEXT NOT NULL CHECK (provider IN ('razorpay', 'google_play', 'apple_iap')),
  provider_payment_id TEXT UNIQUE NOT NULL,
  amount_minor INT NOT NULL CHECK (amount_minor >= 0),
  currency TEXT NOT NULL DEFAULT 'INR',
  status TEXT NOT NULL CHECK (status IN ('created', 'captured', 'failed', 'refunded')),
  promo_code TEXT REFERENCES public.promo_offers(code),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.refunds (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_id UUID NOT NULL REFERENCES public.payments(id),
  amount_minor INT NOT NULL CHECK (amount_minor > 0),
  reason TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'processed', 'rejected')),
  requested_by UUID NOT NULL REFERENCES auth.users(id),
  approved_by UUID REFERENCES auth.users(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  processed_at TIMESTAMPTZ,
  CHECK (approved_by IS NULL OR approved_by <> requested_by)
);

CREATE TABLE public.invoices (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_id UUID NOT NULL UNIQUE REFERENCES public.payments(id),
  user_id UUID NOT NULL REFERENCES auth.users(id),
  invoice_number TEXT UNIQUE NOT NULL,
  storage_path TEXT,
  issued_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.webhook_events (
  provider_event_id TEXT PRIMARY KEY,
  provider TEXT NOT NULL,
  payload JSONB NOT NULL,
  processed_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- 9. SYSTEM, LOCATIONS, NOTIFICATIONS, GRIEVANCE & GOVERNANCE TABLES
-- ----------------------------------------------------------------------------
CREATE TABLE public.locations_master (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  country TEXT NOT NULL DEFAULT 'India',
  state TEXT NOT NULL,
  district TEXT NOT NULL,
  city_town TEXT NOT NULL,
  pin_code TEXT,
  is_active BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (country, state, district, city_town, pin_code)
);

INSERT INTO public.locations_master (country, state, district, city_town, pin_code) VALUES
  ('India', 'West Bengal', 'Kolkata', 'Kolkata', '700001'),
  ('India', 'West Bengal', 'Howrah', 'Howrah', '711101'),
  ('India', 'West Bengal', 'North 24 Parganas', 'Barasat', '700124'),
  ('India', 'West Bengal', 'South 24 Parganas', 'Baruipur', '700144'),
  ('India', 'West Bengal', 'Hooghly', 'Chinsurah', '712101'),
  ('India', 'West Bengal', 'Purba Bardhaman', 'Burdwan', '713101'),
  ('India', 'West Bengal', 'Paschim Bardhaman', 'Durgapur', '713201'),
  ('India', 'West Bengal', 'Nadia', 'Krishnanagar', '741101'),
  ('India', 'West Bengal', 'Murshidabad', 'Berhampore', '742101'),
  ('India', 'West Bengal', 'Darjeeling', 'Siliguri', '734001');

CREATE TABLE public.app_settings (
  key TEXT PRIMARY KEY,
  value JSONB NOT NULL,
  is_public BOOLEAN NOT NULL DEFAULT false,
  updated_by UUID REFERENCES auth.users(id),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Official support phone & call settings per Blueprint v2.5 (§11.1)
INSERT INTO public.app_settings (key, value, is_public) VALUES
  ('support_phone', '"tel:+917478843560"'::jsonb, true),
  ('support_phone_display', '"+91 74788 43560"'::jsonb, true),
  ('support_hours_ist', '{"days":"Mon-Sat","start":"10:00","end":"19:00","timezone":"Asia/Kolkata"}'::jsonb, true),
  ('call_script_bn', '"আপনার যোগাযোগের অনুরোধটি আমরা পেয়েছি। আপনি একটু অপেক্ষা করুন। আমরা সংশ্লিষ্ট পাত্র বা পাত্রীর সঙ্গে কথা বলে আপনাকে পরবর্তী সিদ্ধান্ত জানাব।"'::jsonb, true),
  ('call_script_en', '"We have received your contact request. Please wait while our coordinator speaks with the other party and updates you."'::jsonb, true),
  ('call_script_hi', '"हमें आपका संपर्क अनुरोध मिल गया है। कृपया प्रतीक्षा करें, हमारे समन्वयक दूसरे पक्ष से बात करके आपको अगली जानकारी देंगे।"'::jsonb, true),
  ('request_expiry_days', '14'::jsonb, false),
  ('decline_cooldown_days', '90'::jsonb, false);

CREATE TABLE public.feature_flags (
  key TEXT PRIMARY KEY,
  enabled BOOLEAN NOT NULL DEFAULT true,
  updated_by UUID REFERENCES auth.users(id),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO public.feature_flags (key, enabled) VALUES
  ('registration_enabled', true),
  ('payments_enabled', true),
  ('photo_unlock_enabled', true),
  ('family_share_enabled', true),
  ('partner_module_enabled', false);

-- Notifications (Payloads carry code & deep link only; NEVER phone/email/address per §15)
CREATE TABLE public.notifications (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  category TEXT NOT NULL CHECK (category IN ('security', 'verification', 'review', 'request', 'photo', 'billing')),
  title_key TEXT NOT NULL,
  body_key TEXT NOT NULL,
  reference_code TEXT,
  deep_link TEXT,
  read_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.notification_deliveries (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  notification_id UUID NOT NULL REFERENCES public.notifications(id) ON DELETE CASCADE,
  channel TEXT NOT NULL CHECK (channel IN ('in_app', 'email', 'fcm')),
  status TEXT NOT NULL CHECK (status IN ('queued', 'sent', 'failed', 'suppressed_quiet_hours')),
  provider_message_id TEXT,
  error_message TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.push_devices (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  platform TEXT NOT NULL CHECK (platform IN ('android', 'ios', 'web')),
  fcm_token TEXT UNIQUE NOT NULL,
  is_active BOOLEAN NOT NULL DEFAULT true,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Append-Only Audit Logs
CREATE TABLE public.audit_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_id UUID REFERENCES auth.users(id),
  action TEXT NOT NULL,
  entity_type TEXT NOT NULL,
  entity_id UUID,
  details JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.grievance_tickets (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  ticket_code TEXT UNIQUE NOT NULL,
  user_id UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  category TEXT NOT NULL CHECK (category IN ('privacy', 'safety', 'billing', 'kyc', 'account', 'other')),
  subject TEXT NOT NULL,
  description TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'in_progress', 'resolved', 'closed')),
  assigned_to UUID REFERENCES auth.users(id),
  sla_due_at TIMESTAMPTZ NOT NULL DEFAULT (now() + INTERVAL '48 hours'),
  resolved_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.sla_policies (
  key TEXT PRIMARY KEY,
  target_hours INT NOT NULL CHECK (target_hours > 0),
  description TEXT NOT NULL
);

INSERT INTO public.sla_policies (key, target_hours, description) VALUES
  ('profile_review', 24, '90% of submitted profiles reviewed within 24 hours'),
  ('request_first_contact', 48, '90% of contact requests actioned within 48 hours'),
  ('grievance_response', 48, 'Initial grievance acknowledgement within 48 hours');

CREATE TABLE public.admin_pii_access_logs (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  admin_id UUID NOT NULL REFERENCES auth.users(id),
  target_user_id UUID NOT NULL REFERENCES auth.users(id),
  resource TEXT NOT NULL,
  reason TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.admin_handovers (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  from_admin_id UUID NOT NULL REFERENCES auth.users(id),
  to_admin_id UUID REFERENCES auth.users(id),
  open_sla_request_ids UUID[] NOT NULL DEFAULT '{}',
  note TEXT NOT NULL,
  acknowledged_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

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

