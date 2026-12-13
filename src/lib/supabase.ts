import { createClient } from '@supabase/supabase-js';

const url = import.meta.env.VITE_SUPABASE_URL;
const key = import.meta.env.VITE_SUPABASE_ANON_KEY;
if (!url || !key) throw new Error('Missing VITE_SUPABASE_URL or VITE_SUPABASE_ANON_KEY. Copy .env.example to .env.');

export const supabase = createClient(url, key, {
  auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true, flowType: 'pkce' },
});

export type AccountStatus =
  | 'email_verification_pending' | 'phone_verification_pending' | 'profile_incomplete'
  | 'submitted_for_review' | 'under_admin_review' | 'approved' | 'rejected' | 'changes_requested'
  | 'paused' | 'in_conversation' | 'suspended' | 'deactivated' | 'deletion_requested' | 'deleted';
export type GenderType = 'female' | 'male';
export type MaritalStatusType = 'never_married' | 'divorced' | 'widowed';
export type PolicyType = 'terms' | 'privacy' | 'refund' | 'community_guidelines';

export interface ProfileSummary {
  id: string; public_code: string; display_name: string; gender: GenderType; age_years: number;
  status: AccountStatus; kyc_verified: boolean; country: string; state: string; district: string;
  city_town: string; locality_public: string | null; approved_at: string | null; updated_at: string;
}

export const CURRENT_POLICY_VERSION = 'v1.0';
