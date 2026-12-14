-- MiLora database setup, PART 1 of 5. Run parts in order: 1, 2, 3, 4, 5. Paste the whole part, press Run, wait for Success.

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

