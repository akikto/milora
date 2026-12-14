import { createClient } from '@supabase/supabase-js';

const supabaseUrl = import.meta.env.VITE_SUPABASE_URL;
const supabaseAnonKey = import.meta.env.VITE_SUPABASE_ANON_KEY;

if (!supabaseUrl || !supabaseAnonKey) {
  throw new Error(
    'Missing VITE_SUPABASE_URL or VITE_SUPABASE_ANON_KEY. Copy admin/.env.example to admin/.env and set your public Supabase URL and anon key.'
  );
}

export const supabase = createClient(supabaseUrl, supabaseAnonKey, {
  auth: {
    persistSession: true,
    autoRefreshToken: true,
    detectSessionInUrl: false,
    flowType: 'pkce',
  },
});

export type AppRole =
  | 'member'
  | 'reviewer_admin'
  | 'matchmaker_admin'
  | 'billing_admin'
  | 'super_admin'
  | 'auditor';

export type ReviewAdminRole =
  | 'reviewer_admin'
  | 'matchmaker_admin'
  | 'super_admin';

export const ALLOWED_REVIEW_ROLES: ReadonlyArray<ReviewAdminRole> = [
  'reviewer_admin',
  'matchmaker_admin',
  'super_admin',
];

export type StaffRole = ReviewAdminRole | 'billing_admin' | 'auditor';

export function isAllowedStaffRole(role: string | null | undefined): role is StaffRole {
  return isAllowedReviewRole(role) || role === 'billing_admin' || role === 'auditor';
}

export function isAllowedReviewRole(
  role: string | null | undefined
): role is ReviewAdminRole {
  return (
    role === 'reviewer_admin' ||
    role === 'matchmaker_admin' ||
    role === 'super_admin'
  );
}

export type AccountStatus =
  | 'email_verification_pending'
  | 'phone_verification_pending'
  | 'profile_incomplete'
  | 'submitted_for_review'
  | 'under_admin_review'
  | 'approved'
  | 'rejected'
  | 'changes_requested'
  | 'paused'
  | 'in_conversation'
  | 'suspended'
  | 'deactivated'
  | 'deletion_requested'
  | 'deleted';

export const ALL_ACCOUNT_STATUSES: ReadonlyArray<AccountStatus> = [
  'submitted_for_review',
  'under_admin_review',
  'changes_requested',
  'approved',
  'rejected',
  'suspended',
  'paused',
  'in_conversation',
  'profile_incomplete',
  'email_verification_pending',
  'phone_verification_pending',
  'deactivated',
  'deletion_requested',
  'deleted',
];

export type ReviewDecision =
  | 'approved'
  | 'changes_requested'
  | 'rejected'
  | 'suspended';

export interface ProfileListItem {
  id: string;
  public_code: string;
  display_name: string;
  gender: 'female' | 'male';
  age_years: number;
  status: AccountStatus;
  kyc_verified: boolean;
  country: string;
  state: string;
  district: string;
  city_town: string;
  locality_public: string | null;
  approved_at: string | null;
  created_at: string;
  updated_at: string;
}

export interface ProfileBiodata {
  profile_id: string;
  height_cm: number;
  marital_status: 'never_married' | 'divorced' | 'widowed';
  mother_tongue: string;
  spoken_languages: string[];
  nationality: string;
  highest_qualification: string;
  institution: string | null;
  occupation: string;
  employment_type: string | null;
  company_optional: string | null;
  job_location: string | null;
  income_amount: number | null;
  income_currency: string | null;
  income_period: 'monthly' | 'annual' | null;
  income_annual_normalized: number | null;
  parent_occupations_optional: string | null;
  family_type: string | null;
  siblings_summary: string | null;
  food_preference: string | null;
  hobbies: string | null;
  about_me: string | null;
  future_plans: string | null;
  marriage_intent: string | null;
  marriage_timeline: string | null;
  previous_marriage_details: string | null;
  expectations: string | null;
  community_optional: string | null;
  show_community: boolean;
  astro_optional: string | null;
  show_astro: boolean;
  updated_at: string;
}

export interface PrivateContact {
  user_id: string;
  legal_name: string;
  email: string;
  phone: string;
  dob: string;
  updated_at: string;
}

export interface PrivateAddress {
  profile_id: string;
  country: string;
  state: string;
  district: string;
  block: string | null;
  city_town: string;
  post_office: string | null;
  pin_code: string;
  locality: string | null;
  full_address: string;
  show_locality_publicly: boolean;
  updated_at: string;
}

export interface ProfileReviewNote {
  id: string;
  profile_id: string;
  reviewer_id: string;
  from_status: AccountStatus;
  to_status: AccountStatus;
  reason: string | null;
  created_at: string;
}