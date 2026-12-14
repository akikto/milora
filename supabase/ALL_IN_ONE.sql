-- MiLora: complete database setup in one file.
-- How to use: Supabase Dashboard -> SQL Editor -> New query -> paste this whole file -> Run.
-- Run it ONCE on a new, empty project. Generated from supabase/migrations (same content, same order).

-- 20260101000000_phase1_init.sql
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



-- 20260101000001_security_fixes.sql
-- MiLora: security fixes on top of 20260101000000_phase1_init.sql

-- 1. Supabase keeps pgcrypto in the "extensions" schema
ALTER FUNCTION public.generate_unique_public_code(text) SET search_path = public, extensions;
REVOKE EXECUTE ON FUNCTION public.generate_unique_public_code(text) FROM PUBLIC, anon, authenticated;

-- 2. Visitors (not logged in) get no table access
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon;

-- 3. Profile guard: no self-approval, age always checked against DOB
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
         OR NEW.has_approved_photo <> OLD.has_approved_photo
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

-- 4. Members cannot pre-fill consent on a new request
CREATE OR REPLACE FUNCTION public.reset_new_request() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT public.is_staff() AND auth.uid() IS NOT NULL THEN
    NEW.requester_consented_at := NULL;
    NEW.target_consented_at := NULL;
    NEW.expires_at := now() + INTERVAL '14 days';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_reset_new_request BEFORE INSERT ON public.contact_requests
FOR EACH ROW EXECUTE FUNCTION public.reset_new_request();

DROP POLICY "requests_insert_requester" ON public.contact_requests;
CREATE POLICY "create_own_request" ON public.contact_requests FOR INSERT WITH CHECK (
  requester_id = auth.uid()
  AND NOT public.is_blocked_between(auth.uid(), target_id)
  AND EXISTS (SELECT 1 FROM public.profiles WHERE id = auth.uid() AND status = 'approved')
  AND EXISTS (SELECT 1 FROM public.profiles WHERE id = target_id AND status = 'approved'));

-- 5. Members cannot self-approve photos or write admin notes
DROP POLICY "photos_insert_own" ON public.profile_photos;
CREATE POLICY "own_insert_photos" ON public.profile_photos FOR INSERT
  WITH CHECK (profile_id = auth.uid() AND review_status = 'pending' AND reviewed_by IS NULL);

-- 6. Other members read only the safe card view, never the full biodata row
DROP POLICY "biodata_select_visible" ON public.profile_biodata;
CREATE POLICY "biodata_select_visible" ON public.profile_biodata FOR SELECT
  USING (profile_id = auth.uid() OR public.is_staff());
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
  OR (p.status = 'approved' AND NOT public.is_blocked_between(auth.uid(), p.id)));
REVOKE ALL ON public.public_profile_cards FROM anon, authenticated;
GRANT SELECT ON public.public_profile_cards TO authenticated;

-- 7. Block list cannot be probed for other people
CREATE OR REPLACE FUNCTION public.is_blocked_between(user_a uuid, user_b uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT (auth.uid() IS NULL OR auth.uid() IN (user_a, user_b) OR public.is_staff()) AND EXISTS (
    SELECT 1 FROM public.blocks
    WHERE (blocker_id = user_a AND blocked_id = user_b) OR (blocker_id = user_b AND blocked_id = user_a));
$$;
REVOKE EXECUTE ON FUNCTION public.is_blocked_between(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_blocked_between(uuid, uuid) TO authenticated, service_role;


-- 20260102000000_admin_profile_review.sql
-- Admin profile review: reviewer role, private notes, PII log hardening, atomic RPC
CREATE OR REPLACE FUNCTION public.is_profile_reviewer() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT public.current_app_role() IN ('reviewer_admin','matchmaker_admin','super_admin');
$$;

CREATE TABLE public.profile_review_notes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  reviewer_id uuid NOT NULL REFERENCES auth.users(id),
  from_status public.account_status NOT NULL,
  to_status public.account_status NOT NULL,
  reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (profile_id <> reviewer_id),
  CHECK (to_status = 'approved' OR (reason IS NOT NULL AND length(btrim(reason)) > 0))
);
ALTER TABLE public.profile_review_notes ENABLE ROW LEVEL SECURITY;
CREATE POLICY "review_notes_read" ON public.profile_review_notes FOR SELECT
  USING (public.is_profile_reviewer() OR public.is_auditor());
CREATE TRIGGER trg_immutable_profile_review_notes BEFORE UPDATE OR DELETE ON public.profile_review_notes
FOR EACH ROW EXECUTE FUNCTION public.prevent_append_only_mutation();

CREATE OR REPLACE FUNCTION public.block_staff_self_review() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_changed boolean := NEW.approved_at IS DISTINCT FROM OLD.approved_at
    OR NEW.kyc_verified <> OLD.kyc_verified OR NEW.has_approved_photo <> OLD.has_approved_photo;
BEGIN
  IF auth.uid() IS NULL THEN RETURN NEW; END IF;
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
CREATE TRIGGER trg_block_staff_self_review BEFORE UPDATE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.block_staff_self_review();

CREATE OR REPLACE FUNCTION public.guard_pii_access_log_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF auth.uid() IS NOT NULL AND (NOT public.is_staff() OR NEW.admin_id <> auth.uid()) THEN
    RAISE EXCEPTION 'forbidden: invalid PII log entry' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_guard_pii_access_log_insert BEFORE INSERT ON public.admin_pii_access_logs
FOR EACH ROW EXECUTE FUNCTION public.guard_pii_access_log_insert();
CREATE TRIGGER trg_immutable_admin_pii_access_logs BEFORE UPDATE OR DELETE ON public.admin_pii_access_logs
FOR EACH ROW EXECUTE FUNCTION public.prevent_append_only_mutation();

CREATE OR REPLACE FUNCTION public.admin_review_profile(
  p_profile_id uuid, p_decision public.account_status, p_reason text DEFAULT NULL)
RETURNS public.profiles LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_reason text := NULLIF(btrim(COALESCE(p_reason, '')), '');
  v_before public.profiles;
  v_after public.profiles;
BEGIN
  IF v_actor IS NULL OR NOT public.is_profile_reviewer() OR v_actor = p_profile_id THEN
    RAISE EXCEPTION 'forbidden: not allowed to review this profile' USING ERRCODE = '42501';
  END IF;
  IF p_decision NOT IN ('approved','changes_requested','rejected','suspended') THEN
    RAISE EXCEPTION 'invalid_review_decision';
  END IF;
  IF p_decision <> 'approved' AND v_reason IS NULL THEN
    RAISE EXCEPTION 'reason_required: A reason is required';
  END IF;
  SELECT * INTO v_before FROM public.profiles WHERE id = p_profile_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'profile_not_found'; END IF;
  IF p_decision = 'approved' AND v_before.status NOT IN
     ('submitted_for_review','under_admin_review','changes_requested','suspended','rejected') THEN
    RAISE EXCEPTION 'invalid_transition: cannot approve from %', v_before.status;
  END IF;
  UPDATE public.profiles SET status = p_decision,
    approved_at = CASE WHEN p_decision = 'approved' THEN now() ELSE approved_at END
  WHERE id = p_profile_id RETURNING * INTO v_after;
  INSERT INTO public.profile_review_notes(profile_id, reviewer_id, from_status, to_status, reason)
  VALUES (p_profile_id, v_actor, v_before.status, p_decision, v_reason);
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (v_actor, 'profile_review_' || p_decision::text, 'profile', p_profile_id,
    jsonb_build_object('from_status', v_before.status, 'to_status', p_decision));
  RETURN v_after;
END $$;
REVOKE ALL ON FUNCTION public.admin_review_profile(uuid, public.account_status, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_review_profile(uuid, public.account_status, text) TO authenticated;


-- 20260103000000_manual_plan_activation.sql
-- Plans are paid outside the app. A super admin activates them after verifying the payment.
CREATE OR REPLACE FUNCTION public.admin_set_plan(p_profile_id uuid, p_tier public.membership_tier, p_payment_ref text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_days int;
  v_ref text := NULLIF(btrim(COALESCE(p_payment_ref, '')), '');
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_super_admin() OR auth.uid() = p_profile_id THEN
    RAISE EXCEPTION 'forbidden: only a super admin can set another member''s plan' USING ERRCODE = '42501';
  END IF;
  IF p_tier <> 'free' AND v_ref IS NULL THEN
    RAISE EXCEPTION 'reference_required: enter the payment transaction ID';
  END IF;
  SELECT validity_days INTO v_days FROM public.membership_plans WHERE tier = p_tier;
  UPDATE public.subscriptions SET status = 'cancelled' WHERE user_id = p_profile_id AND status = 'active';
  IF p_tier <> 'free' THEN
    INSERT INTO public.subscriptions(user_id, tier, status, source, ends_at)
    VALUES (p_profile_id, p_tier, 'active', 'admin_grant', now() + make_interval(days => v_days));
  END IF;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'plan_set', 'profile', p_profile_id, jsonb_build_object('tier', p_tier, 'payment_ref', v_ref));
END $$;
REVOKE ALL ON FUNCTION public.admin_set_plan(uuid, public.membership_tier, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_set_plan(uuid, public.membership_tier, text) TO authenticated;


-- 20260104000000_discovery_and_requests.sql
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


-- 20260105000000_pin_search_and_matchmaking.sql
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


-- 20260106000000_search_indexes.sql
-- Indexes that support the Discover filters (server-side search with pagination).
CREATE INDEX IF NOT EXISTS idx_profiles_search_location ON public.profiles (state, district) WHERE status = 'approved';
CREATE INDEX IF NOT EXISTS idx_profiles_search_age ON public.profiles (age_years) WHERE status = 'approved';
CREATE INDEX IF NOT EXISTS idx_biodata_height ON public.profile_biodata (height_cm);
CREATE INDEX IF NOT EXISTS idx_biodata_marital ON public.profile_biodata (marital_status);
CREATE INDEX IF NOT EXISTS idx_addresses_pin ON public.profile_addresses (pin_code);


-- 20260107000000_admin_dashboard.sql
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


-- 20260120000000_fixes_and_member_tools.sql
-- Bug fixes found in review (Dec 2026) and new member tools.
-- Fixes:
--   1. Admin review could change a deleted account or a pending deletion request (e.g. "Reject" brought a deleted account back).
--   2. A member could move a deleted account, or a pending deletion request, to "deactivated"; and when the
--      saved "status before deletion" was empty, a member could leave a deletion request for ANY status (even approved).
--   3. Blocking a member left open contact requests between the two running.
--   4. Admin could keep working a request after one side was suspended or deleted; "marriage confirmed" was not treated as finished.
--   5. Ages shown in Discover never changed after the profile was saved (a member stayed 25 for years).
-- New:
--   6. Matchmakers can close every request that is past its expiry in one step.
--   7. Shortlist gets a private note per profile.
--   8. Profile cards carry approved_at so Discover can sort by newest.

-- ============================================================================
-- 1. Admin review: no decisions on deleted accounts or pending deletion requests
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_review_profile(
  p_profile_id uuid, p_decision public.account_status, p_reason text DEFAULT NULL)
RETURNS public.profiles LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_actor uuid := auth.uid();
  v_reason text := NULLIF(btrim(COALESCE(p_reason, '')), '');
  v_before public.profiles;
  v_after public.profiles;
BEGIN
  IF v_actor IS NULL OR NOT public.is_profile_reviewer() OR v_actor = p_profile_id THEN
    RAISE EXCEPTION 'forbidden: not allowed to review this profile' USING ERRCODE = '42501';
  END IF;
  IF p_decision NOT IN ('approved','changes_requested','rejected','suspended') THEN
    RAISE EXCEPTION 'invalid_review_decision';
  END IF;
  IF p_decision <> 'approved' AND v_reason IS NULL THEN
    RAISE EXCEPTION 'reason_required: A reason is required';
  END IF;
  SELECT * INTO v_before FROM public.profiles WHERE id = p_profile_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'profile_not_found'; END IF;
  -- Deletion is handled only by a super admin (Erase / Cancel deletion).
  IF v_before.status IN ('deleted', 'deletion_requested') THEN
    RAISE EXCEPTION 'invalid_transition: this account is % and cannot be reviewed', replace(v_before.status::text, '_', ' ');
  END IF;
  IF v_before.status = p_decision THEN
    RAISE EXCEPTION 'invalid_transition: the profile is already %', replace(p_decision::text, '_', ' ');
  END IF;
  IF p_decision = 'approved' AND v_before.status NOT IN
     ('submitted_for_review','under_admin_review','changes_requested','suspended','rejected') THEN
    RAISE EXCEPTION 'invalid_transition: cannot approve from %', replace(v_before.status::text, '_', ' ');
  END IF;
  IF p_decision = 'changes_requested' AND v_before.status = 'profile_incomplete' THEN
    RAISE EXCEPTION 'invalid_transition: the member has not submitted the profile yet';
  END IF;
  UPDATE public.profiles SET status = p_decision,
    approved_at = CASE WHEN p_decision = 'approved' THEN now() ELSE approved_at END
  WHERE id = p_profile_id RETURNING * INTO v_after;
  INSERT INTO public.profile_review_notes(profile_id, reviewer_id, from_status, to_status, reason)
  VALUES (p_profile_id, v_actor, v_before.status, p_decision, v_reason);
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (v_actor, 'profile_review_' || p_decision::text, 'profile', p_profile_id,
    jsonb_build_object('from_status', v_before.status, 'to_status', p_decision));
  RETURN v_after;
END $$;
REVOKE ALL ON FUNCTION public.admin_review_profile(uuid, public.account_status, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_review_profile(uuid, public.account_status, text) TO authenticated;

-- ============================================================================
-- 2. Profile guard (same as 20260119) with one change: "deactivated" is not allowed
--    from deleted, deletion_requested or suspended.
-- ============================================================================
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
      IF NEW.status <> OLD.status AND (NOT (
           (OLD.status IN ('profile_incomplete','changes_requested') AND NEW.status = 'submitted_for_review')
        OR (OLD.status = 'approved' AND NEW.status = 'paused')
        OR (OLD.status = 'paused' AND NEW.status = 'approved' AND OLD.approved_at IS NOT NULL)
        OR (NEW.status = 'deactivated' AND OLD.status NOT IN ('suspended', 'deleted', 'deletion_requested'))
        OR (NEW.status = 'deletion_requested' AND OLD.status <> 'deleted')
        -- A member may take back a deletion request, but only to the exact status they had before.
        -- (A NULL earlier status used to let the check pass for any target status.)
        OR (OLD.status = 'deletion_requested' AND OLD.status_before_deletion IS NOT NULL
            AND NEW.status = OLD.status_before_deletion))) IS NOT FALSE THEN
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

-- ============================================================================
-- 3. Blocking closes open contact requests between the two members
-- ============================================================================
CREATE OR REPLACE FUNCTION public.close_requests_on_block() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE public.contact_requests SET status = 'closed'
  WHERE ((requester_id = NEW.blocker_id AND target_id = NEW.blocked_id)
      OR (requester_id = NEW.blocked_id AND target_id = NEW.blocker_id))
    AND status NOT IN ('second_party_declined','expired','closed','cancelled','introduction_completed','marriage_confirmed');
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_close_requests_on_block ON public.blocks;
CREATE TRIGGER trg_close_requests_on_block AFTER INSERT ON public.blocks
FOR EACH ROW EXECUTE FUNCTION public.close_requests_on_block();

-- ============================================================================
-- 4. Admin request steps: stop if one side is no longer active
-- ============================================================================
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
  IF r.status IN ('second_party_declined','expired','closed','cancelled','introduction_completed','marriage_confirmed') THEN
    RAISE EXCEPTION 'finished: this request is already %', replace(r.status::text, '_', ' ');
  END IF;
  IF p_action <> 'close' AND r.expires_at <= now() THEN RAISE EXCEPTION 'expired: close this request'; END IF;
  IF p_action <> 'close' AND EXISTS (
       SELECT 1 FROM public.profiles WHERE id IN (r.requester_id, r.target_id)
         AND status IN ('suspended', 'deactivated', 'deletion_requested', 'deleted')) THEN
    RAISE EXCEPTION 'party_unavailable: one member is suspended, deactivated or leaving; close this request';
  END IF;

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

-- ============================================================================
-- 5 + 8. Profile cards: age worked out from the date of birth today (India date),
--        and approved_at added at the end for "Newest first".
-- ============================================================================
CREATE OR REPLACE VIEW public.public_profile_cards
WITH (security_barrier = true, security_invoker = false) AS
SELECT
  p.id,
  p.public_code,
  p.display_name,
  p.gender,
  COALESCE(DATE_PART('year', AGE((now() AT TIME ZONE 'Asia/Kolkata')::date, c.dob))::int, p.age_years) AS age_years,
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
  b.expectations,
  p.approved_at
FROM public.profiles p
LEFT JOIN public.profile_biodata b ON b.profile_id = p.id
LEFT JOIN public.user_contacts_private c ON c.user_id = p.id
WHERE auth.uid() IS NOT NULL AND (p.id = auth.uid() OR public.is_staff()
  OR (p.status = 'approved' AND NOT public.is_blocked_between(auth.uid(), p.id)
    AND EXISTS (SELECT 1 FROM public.profiles me WHERE me.id = auth.uid() AND me.status = 'approved' AND me.gender <> p.gender)));

REVOKE ALL ON public.public_profile_cards FROM anon, authenticated;
GRANT SELECT ON public.public_profile_cards TO authenticated;

-- Keeps the stored age (used by Admin search and reports) up to date. Safe to run any time.
CREATE OR REPLACE FUNCTION public.refresh_member_ages() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_count int;
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.is_staff() THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  UPDATE public.profiles p SET age_years = DATE_PART('year', AGE((now() AT TIME ZONE 'Asia/Kolkata')::date, c.dob))::int
  FROM public.user_contacts_private c
  WHERE c.user_id = p.id AND p.status <> 'deleted'
    AND p.age_years IS DISTINCT FROM DATE_PART('year', AGE((now() AT TIME ZONE 'Asia/Kolkata')::date, c.dob))::int;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END $$;
REVOKE ALL ON FUNCTION public.refresh_member_ages() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refresh_member_ages() TO authenticated;

-- If pg_cron is switched on (Supabase: Database > Extensions > pg_cron), run it every night at 00:05 India time.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.schedule('milora-refresh-ages', '35 18 * * *', 'SELECT public.refresh_member_ages()');
  END IF;
EXCEPTION WHEN OTHERS THEN
  RAISE NOTICE 'pg_cron schedule skipped: %', SQLERRM;
END $$;

-- ============================================================================
-- 6. Close every open request that is past its expiry (matchmaker or super admin)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.admin_expire_requests() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_count int;
BEGIN
  IF NOT public.is_matchmaker() THEN
    RAISE EXCEPTION 'forbidden: matchmaker role required' USING ERRCODE = '42501';
  END IF;
  UPDATE public.contact_requests SET status = 'expired'
  WHERE expires_at <= now()
    AND status NOT IN ('second_party_declined','expired','closed','cancelled','introduction_completed','marriage_confirmed');
  GET DIAGNOSTICS v_count = ROW_COUNT;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, details)
  VALUES (auth.uid(), 'requests_expired', 'contact_request', jsonb_build_object('count', v_count));
  RETURN v_count;
END $$;
REVOKE ALL ON FUNCTION public.admin_expire_requests() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_expire_requests() TO authenticated;

-- ============================================================================
-- 7. Private note on a shortlisted profile (only the owner can read it)
-- ============================================================================
ALTER TABLE public.shortlists ADD COLUMN IF NOT EXISTS private_note text;
ALTER TABLE public.shortlists DROP CONSTRAINT IF EXISTS shortlists_private_note_len;
ALTER TABLE public.shortlists ADD CONSTRAINT shortlists_private_note_len CHECK (private_note IS NULL OR length(private_note) <= 200);

-- Availability note is read by Admin only; keep it short.
ALTER TABLE public.user_availability DROP CONSTRAINT IF EXISTS user_availability_note_len;
ALTER TABLE public.user_availability ADD CONSTRAINT user_availability_note_len CHECK (note IS NULL OR length(note) <= 200) NOT VALID;
ALTER TABLE public.user_availability DROP CONSTRAINT IF EXISTS user_availability_days_valid;
ALTER TABLE public.user_availability ADD CONSTRAINT user_availability_days_valid
  CHECK (days_of_week <@ ARRAY['mon','tue','wed','thu','fri','sat','sun']::text[]) NOT VALID;
