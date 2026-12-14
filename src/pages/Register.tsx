import { useEffect, useState, type FormEvent } from 'react';
import type { User } from '@supabase/supabase-js';
import LegalLink from './Legal';
import { toE164 } from './Verify';
import {
  CURRENT_POLICY_VERSION,
  supabase,
  type AccountStatus,
  type GenderType,
  type MaritalStatusType,
  type PolicyType,
} from '../lib/supabase';

interface RegisterProps {
  user: User;
  existingStatus: AccountStatus | null;
  onCancel?: () => void;
  onSubmitted: () => void;
}

interface LocationOption {
  district: string;
  city_town: string;
}

type SaveStepKey =
  | 'profiles'
  | 'user_contacts_private'
  | 'profile_biodata'
  | 'profile_addresses'
  | 'consent_logs'
  | 'policy_acceptances'
  | 'submitted_for_review';

type StepState = 'pending' | 'saved' | 'failed';

const SAVE_STEP_LABELS: ReadonlyArray<{ key: SaveStepKey; label: string }> = [
  { key: 'profiles', label: '1. Public profile summary' },
  { key: 'user_contacts_private', label: '2. Private identity & contact' },
  { key: 'profile_biodata', label: '3. Biodata & optional disclosures' },
  { key: 'profile_addresses', label: '4. Private address' },
  { key: 'consent_logs', label: '5. Consent records' },
  { key: 'policy_acceptances', label: '6. Policy acceptances' },
  { key: 'submitted_for_review', label: '7. Submit for Admin review' },
];

const REQUIRED_POLICY_TYPES: ReadonlyArray<PolicyType> = [
  'terms',
  'privacy',
  'refund',
  'community_guidelines',
];

interface RegistrationForm {
  display_name: string;
  legal_name: string;
  gender: GenderType | '';
  dob: string;
  phone: string;

  height_cm: string;
  marital_status: MaritalStatusType;
  mother_tongue: string;
  spoken_languages: string;
  nationality: string;
  highest_qualification: string;
  institution: string;
  occupation: string;
  employment_type: string;
  company_optional: string;
  job_location: string;
  income_amount: string;
  income_currency: string;
  income_period: '' | 'monthly' | 'annual';
  parent_occupations_optional: string;
  family_type: string;
  siblings_summary: string;
  food_preference: string;
  hobbies: string;
  about_me: string;
  future_plans: string;
  marriage_timeline: string;
  previous_marriage_details: string;
  expectations: string;

  community_optional: string;
  show_community: boolean;
  astro_optional: string;
  show_astro: boolean;

  country: string;
  state: string;
  district: string;
  block: string;
  city_town: string;
  post_office: string;
  pin_code: string;
  locality: string;
  full_address: string;
  show_locality_publicly: boolean;

  consent_profile_processing: boolean;
  accept_terms: boolean;
  accept_privacy: boolean;
  accept_refund: boolean;
  accept_community_guidelines: boolean;
}

const DEFAULT_FORM: RegistrationForm = {
  display_name: '',
  legal_name: '',
  gender: '',
  dob: '',
  phone: '',
  height_cm: '',
  marital_status: 'never_married',
  mother_tongue: 'Bengali',
  spoken_languages: 'Bengali, English',
  nationality: 'Indian',
  highest_qualification: '',
  institution: '',
  occupation: '',
  employment_type: '',
  company_optional: '',
  job_location: '',
  income_amount: '',
  income_currency: 'INR',
  income_period: '',
  parent_occupations_optional: '',
  family_type: '',
  siblings_summary: '',
  food_preference: '',
  hobbies: '',
  about_me: '',
  future_plans: '',
  marriage_timeline: '',
  previous_marriage_details: '',
  expectations: '',
  community_optional: '',
  show_community: false,
  astro_optional: '',
  show_astro: false,
  country: 'India',
  state: 'West Bengal',
  district: '',
  block: '',
  city_town: '',
  post_office: '',
  pin_code: '',
  locality: '',
  full_address: '',
  show_locality_publicly: false,
  consent_profile_processing: false,
  accept_terms: false,
  accept_privacy: false,
  accept_refund: false,
  accept_community_guidelines: false,
};

function calculateAge(dobIso: string): number | null {
  const parts = dobIso.split('-').map(Number);
  if (parts.length !== 3 || parts.some((n) => Number.isNaN(n))) return null;
  const [year, month, day] = parts;
  if (year < 1920 || month < 1 || month > 12 || day < 1 || day > 31) {
    return null;
  }
  const check = new Date(year, month - 1, day);
  if (
    check.getFullYear() !== year ||
    check.getMonth() !== month - 1 ||
    check.getDate() !== day
  ) {
    return null;
  }
  const now = new Date();
  if (check > now) return null;
  let age = now.getFullYear() - year;
  const monthDiff = now.getMonth() + 1 - month;
  if (monthDiff < 0 || (monthDiff === 0 && now.getDate() < day)) {
    age -= 1;
  }
  return age;
}

function emptyToNull(value: string): string | null {
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : null;
}

function draftStorageKey(userId: string): string {
  return `milora_registration_draft_${userId}`;
}

export default function Register({
  user,
  existingStatus,
  onCancel,
  onSubmitted,
}: RegisterProps) {
  const isApprovedEdit = existingStatus === 'approved';
  const [wizardStep, setWizardStep] = useState<number>(0);
  const [form, setForm] = useState<RegistrationForm>(DEFAULT_FORM);
  const [locations, setLocations] = useState<LocationOption[]>([]);
  const [reviewNote, setReviewNote] = useState<string | null>(null);
  const [savedPhone, setSavedPhone] = useState<string | null>(null);

  const [hydrating, setHydrating] = useState(true);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [stepStates, setStepStates] = useState<Record<SaveStepKey, StepState>>({
    profiles: 'pending',
    user_contacts_private: 'pending',
    profile_biodata: 'pending',
    profile_addresses: 'pending',
    consent_logs: 'pending',
    policy_acceptances: 'pending',
    submitted_for_review: 'pending',
  });

  useEffect(() => {
    let active = true;

    async function hydrate() {
      setHydrating(true);

      const [
        locRes,
        profRes,
        contactRes,
        bioRes,
        addrRes,
        consentRes,
        policyRes,
        noteRes,
      ] = await Promise.all([
        supabase
          .from('locations_master')
          .select('district, city_town')
          .eq('is_active', true)
          .order('district', { ascending: true }),
        supabase
          .from('profiles')
          .select(
            'display_name, gender, country, state, district, city_town, locality_public, status'
          )
          .eq('id', user.id)
          .maybeSingle(),
        supabase
          .from('user_contacts_private')
          .select('legal_name, phone, dob')
          .eq('user_id', user.id)
          .maybeSingle(),
        supabase
          .from('profile_biodata')
          .select('*')
          .eq('profile_id', user.id)
          .maybeSingle(),
        supabase
          .from('profile_addresses')
          .select('*')
          .eq('profile_id', user.id)
          .maybeSingle(),
        supabase
          .from('consent_logs')
          .select('purpose, granted')
          .eq('user_id', user.id)
          .eq('policy_version', CURRENT_POLICY_VERSION)
          .order('created_at', { ascending: true }),
        supabase
          .from('policy_acceptances')
          .select('policy_type')
          .eq('user_id', user.id)
          .eq('policy_version', CURRENT_POLICY_VERSION),
        // Members cannot read the notes table, so the latest reason comes from a safe function.
        existingStatus === 'changes_requested'
          ? supabase.rpc('my_latest_review_note')
          : Promise.resolve({ data: null }),
      ]);

      if (!active) return;

      if (locRes.data) {
        setLocations(locRes.data as LocationOption[]);
      }
      if (typeof noteRes.data === 'string' && noteRes.data.trim()) {
        setReviewNote(noteRes.data);
      }

      let merged: RegistrationForm = { ...DEFAULT_FORM };

      const nextStates: Record<SaveStepKey, StepState> = {
        profiles: 'pending',
        user_contacts_private: 'pending',
        profile_biodata: 'pending',
        profile_addresses: 'pending',
        consent_logs: 'pending',
        policy_acceptances: 'pending',
        submitted_for_review: 'pending',
      };

      if (profRes.data) {
        nextStates.profiles = 'saved';
        merged.display_name = profRes.data.display_name ?? merged.display_name;
        merged.gender = profRes.data.gender ?? merged.gender;
        merged.country = profRes.data.country ?? merged.country;
        merged.state = profRes.data.state ?? merged.state;
        merged.district = profRes.data.district ?? merged.district;
        merged.city_town = profRes.data.city_town ?? merged.city_town;
        if (
          profRes.data.status === 'submitted_for_review' ||
          profRes.data.status === 'approved'
        ) {
          nextStates.submitted_for_review = 'saved';
        }
      }

      if (contactRes.data) {
        nextStates.user_contacts_private = 'saved';
        merged.legal_name = contactRes.data.legal_name ?? merged.legal_name;
        merged.phone = contactRes.data.phone ?? merged.phone;
        setSavedPhone(contactRes.data.phone ?? null);
        merged.dob = contactRes.data.dob ?? merged.dob;
      }

      if (bioRes.data) {
        nextStates.profile_biodata = 'saved';
        const b = bioRes.data;
        merged.height_cm = b.height_cm ? String(b.height_cm) : merged.height_cm;
        merged.marital_status = b.marital_status ?? merged.marital_status;
        merged.mother_tongue = b.mother_tongue ?? merged.mother_tongue;
        merged.spoken_languages = Array.isArray(b.spoken_languages)
          ? b.spoken_languages.join(', ')
          : merged.spoken_languages;
        merged.nationality = b.nationality ?? merged.nationality;
        merged.highest_qualification =
          b.highest_qualification ?? merged.highest_qualification;
        merged.institution = b.institution ?? '';
        merged.occupation = b.occupation ?? merged.occupation;
        merged.employment_type = b.employment_type ?? '';
        merged.company_optional = b.company_optional ?? '';
        merged.job_location = b.job_location ?? '';
        merged.income_amount =
          b.income_amount !== null && b.income_amount !== undefined
            ? String(b.income_amount)
            : '';
        merged.income_currency = b.income_currency ?? 'INR';
        merged.income_period = b.income_period ?? '';
        merged.parent_occupations_optional =
          b.parent_occupations_optional ?? '';
        merged.family_type = b.family_type ?? '';
        merged.siblings_summary = b.siblings_summary ?? '';
        merged.food_preference = b.food_preference ?? '';
        merged.hobbies = b.hobbies ?? '';
        merged.about_me = b.about_me ?? '';
        merged.future_plans = b.future_plans ?? '';
        merged.marriage_timeline = b.marriage_timeline ?? '';
        merged.previous_marriage_details = b.previous_marriage_details ?? '';
        merged.expectations = b.expectations ?? '';
        merged.community_optional = b.community_optional ?? '';
        merged.show_community = Boolean(b.show_community);
        merged.astro_optional = b.astro_optional ?? '';
        merged.show_astro = Boolean(b.show_astro);
      }

      if (addrRes.data) {
        nextStates.profile_addresses = 'saved';
        const a = addrRes.data;
        merged.country = a.country ?? merged.country;
        merged.state = a.state ?? merged.state;
        merged.district = a.district ?? merged.district;
        merged.block = a.block ?? '';
        merged.city_town = a.city_town ?? merged.city_town;
        merged.post_office = a.post_office ?? '';
        merged.pin_code = a.pin_code ?? merged.pin_code;
        merged.locality = a.locality ?? '';
        merged.full_address = a.full_address ?? merged.full_address;
        merged.show_locality_publicly = Boolean(a.show_locality_publicly);
      }

      if (consentRes.data && consentRes.data.length > 0) {
        const latestByPurpose = new Map<string, boolean>();
        for (const row of consentRes.data) {
          latestByPurpose.set(row.purpose, row.granted);
        }
        if (latestByPurpose.get('profile_processing') === true) {
          merged.consent_profile_processing = true;
          nextStates.consent_logs = 'saved';
        }
      }

      if (policyRes.data && policyRes.data.length > 0) {
        const accepted = new Set(policyRes.data.map((r) => r.policy_type));
        merged.accept_terms = accepted.has('terms') || merged.accept_terms;
        merged.accept_privacy =
          accepted.has('privacy') || merged.accept_privacy;
        merged.accept_refund = accepted.has('refund') || merged.accept_refund;
        merged.accept_community_guidelines =
          accepted.has('community_guidelines') ||
          merged.accept_community_guidelines;
        if (REQUIRED_POLICY_TYPES.every((t) => accepted.has(t))) {
          nextStates.policy_acceptances = 'saved';
        }
      }

      // Apply unsaved device draft on top, but preserve locked identity fields if already approved
      try {
        const rawDraft = localStorage.getItem(draftStorageKey(user.id));
        if (rawDraft) {
          const parsed = JSON.parse(rawDraft) as Partial<RegistrationForm>;
          if (isApprovedEdit) {
            delete parsed.legal_name;
            delete parsed.gender;
            delete parsed.dob;
          }
          merged = { ...merged, ...parsed };
        }
      } catch {
        // Ignore corrupt local draft
      }
      setForm(merged);
      setStepStates(nextStates);
      setHydrating(false);
    }

    void hydrate();
    return () => {
      active = false;
    };
  }, [user.id, existingStatus, isApprovedEdit]);

  useEffect(() => {
    if (hydrating) return;
    try {
      localStorage.setItem(draftStorageKey(user.id), JSON.stringify(form));
    } catch {
      // Ignore storage quota errors
    }
  }, [form, hydrating, user.id]);

  function updateField<K extends keyof RegistrationForm>(
    key: K,
    value: RegistrationForm[K]
  ) {
    setForm((prev) => ({ ...prev, [key]: value }));
  }

  function validateStep(stepIndex: number): string | null {
    if (stepIndex === 0) {
      if (!form.display_name.trim()) return 'Enter a public display name.';
      if (!form.legal_name.trim()) return 'Enter your legal full name.';
      if (form.gender !== 'female' && form.gender !== 'male') {
        return 'Select your gender.';
      }
      if (!form.dob) return 'Enter your date of birth.';
      const age = calculateAge(form.dob);
      if (age === null) return 'Enter a valid date of birth.';
      if (form.gender === 'male' && age < 21) {
        return 'Male applicants must be at least 21 years old.';
      }
      if (form.gender === 'female' && age < 18) {
        return 'Female applicants must be at least 18 years old.';
      }
      const phoneDigits = form.phone.replace(/\D/g, '');
      if (phoneDigits.length < 10 || phoneDigits.length > 15) {
        return 'Enter a valid phone number (with country code, e.g. +919876543210).';
      }
    }

    if (stepIndex === 1) {
      const height = Number(form.height_cm);
      if (!Number.isInteger(height) || height < 120 || height > 230) {
        return 'Height must be a whole number between 120 cm and 230 cm.';
      }
      if (!form.mother_tongue.trim()) return 'Enter your mother tongue.';
      if (!form.nationality.trim()) return 'Enter your nationality.';
      if (!form.highest_qualification.trim()) {
        return 'Enter your highest educational qualification.';
      }
      if (!form.occupation.trim()) return 'Enter your occupation.';
      if (form.income_amount.trim() && !form.income_period) {
        return 'Select monthly or annual for your income period.';
      }
      if (
        form.income_amount.trim() &&
        (!Number.isFinite(Number(form.income_amount)) ||
          Number(form.income_amount) < 0)
      ) {
        return 'Income amount must be a valid non-negative number.';
      }
    }

    if (stepIndex === 2) {
      if (!form.country.trim()) return 'Enter your country.';
      if (!form.state.trim()) return 'Enter your state.';
      if (!form.district.trim()) return 'Enter your district.';
      if (!form.city_town.trim()) return 'Enter your city or town.';
      if (!form.pin_code.trim()) return 'Enter your PIN or postal code.';
      if (!form.full_address.trim()) {
        return 'Enter your full residential address.';
      }
    }

    if (stepIndex === 3) {
      if (!form.consent_profile_processing) {
        return 'You must consent to MiLora processing your biodata for Admin-mediated matchmaking.';
      }
      if (
        !form.accept_terms ||
        !form.accept_privacy ||
        !form.accept_refund ||
        !form.accept_community_guidelines
      ) {
        return 'You must accept all four policies (Terms, Privacy, Refund, and Community Guidelines) before submitting.';
      }
    }

    return null;
  }

  function handleNextStep() {
    const stepError = validateStep(wizardStep);
    if (stepError) {
      setError(stepError);
      return;
    }
    setError(null);
    setWizardStep((prev) => Math.min(3, prev + 1));
  }

  function markStep(key: SaveStepKey, state: StepState) {
    setStepStates((prev) => ({ ...prev, [key]: state }));
  }

  async function handleSubmitAll(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setError(null);

    for (let i = 0; i <= 3; i += 1) {
      const validationError = validateStep(i);
      if (validationError) {
        setWizardStep(i);
        setError(validationError);
        return;
      }
    }

    const age = calculateAge(form.dob);
    if (age === null || (form.gender !== 'female' && form.gender !== 'male')) {
      setError('Invalid personal identity details.');
      return;
    }

    const userEmail = user.email?.trim();
    if (!userEmail) {
      setError('Your authenticated account is missing an email address.');
      return;
    }

    // Keep the stored number as it is when only its format differs, so a verified phone stays verified.
    const normalizedPhone =
      savedPhone && toE164(savedPhone) === toE164(form.phone) ? savedPhone : toE164(form.phone);
    setSubmitting(true);

    try {
      // STEP 1: profiles (never modify gender/age after approval)
      const localityPublic =
        form.show_locality_publicly && form.locality.trim()
          ? form.locality.trim()
          : null;

      const { data: existingProfile, error: profileLookupError } = await supabase
        .from('profiles')
        .select('id')
        .eq('id', user.id)
        .maybeSingle();

      if (profileLookupError) {
        markStep('profiles', 'failed');
        throw new Error(`Step 1 (profiles lookup): ${profileLookupError.message}`);
      }

      if (!existingProfile) {
        const { error: profileInsertError } = await supabase
          .from('profiles')
          .insert({
            id: user.id,
            display_name: form.display_name.trim(),
            gender: form.gender,
            age_years: age,
            country: form.country.trim(),
            state: form.state.trim(),
            district: form.district.trim(),
            city_town: form.city_town.trim(),
            locality_public: localityPublic,
          });
        if (profileInsertError) {
          markStep('profiles', 'failed');
          throw new Error(`Step 1 (profiles): ${profileInsertError.message}`);
        }
      } else {
        const updatePayload: Record<string, unknown> = {
          display_name: form.display_name.trim(),
          country: form.country.trim(),
          state: form.state.trim(),
          district: form.district.trim(),
          city_town: form.city_town.trim(),
          locality_public: localityPublic,
        };
        if (!isApprovedEdit) {
          updatePayload.gender = form.gender;
          updatePayload.age_years = age;
        }
        const { error: profileUpdateError } = await supabase
          .from('profiles')
          .update(updatePayload)
          .eq('id', user.id);
        if (profileUpdateError) {
          markStep('profiles', 'failed');
          throw new Error(`Step 1 (profiles): ${profileUpdateError.message}`);
        }
      }
      markStep('profiles', 'saved');

      // STEP 2: user_contacts_private (locked fields omitted if already approved)
      let contactsError = null;
      if (isApprovedEdit) {
        const res = await supabase
          .from('user_contacts_private')
          .update({ email: userEmail, phone: normalizedPhone })
          .eq('user_id', user.id);
        contactsError = res.error;
      } else {
        const res = await supabase.from('user_contacts_private').upsert(
          {
            user_id: user.id,
            legal_name: form.legal_name.trim(),
            email: userEmail,
            phone: normalizedPhone,
            dob: form.dob,
          },
          { onConflict: 'user_id' }
        );
        contactsError = res.error;
      }

      if (contactsError) {
        markStep('user_contacts_private', 'failed');
        throw new Error(
          `Step 2 (user_contacts_private): ${contactsError.message}`
        );
      }
      markStep('user_contacts_private', 'saved');

      // STEP 3: profile_biodata
      const parsedIncome = form.income_amount.trim()
        ? Number(form.income_amount)
        : null;
      const incomePeriod =
        parsedIncome !== null && form.income_period ? form.income_period : null;
      const normalizedAnnualIncome =
        parsedIncome !== null && incomePeriod
          ? incomePeriod === 'monthly'
            ? parsedIncome * 12
            : parsedIncome
          : null;

      const spokenLanguages = form.spoken_languages
        .split(',')
        .map((lang) => lang.trim())
        .filter((lang) => lang.length > 0);

      const { error: biodataError } = await supabase
        .from('profile_biodata')
        .upsert(
          {
            profile_id: user.id,
            height_cm: Number(form.height_cm),
            marital_status: form.marital_status,
            mother_tongue: form.mother_tongue.trim(),
            spoken_languages: spokenLanguages,
            nationality: form.nationality.trim(),
            highest_qualification: form.highest_qualification.trim(),
            institution: emptyToNull(form.institution),
            occupation: form.occupation.trim(),
            employment_type: emptyToNull(form.employment_type),
            company_optional: emptyToNull(form.company_optional),
            job_location: emptyToNull(form.job_location),
            income_amount: parsedIncome,
            income_currency: form.income_currency.trim() || 'INR',
            income_period: incomePeriod,
            income_annual_normalized: normalizedAnnualIncome,
            parent_occupations_optional: emptyToNull(
              form.parent_occupations_optional
            ),
            family_type: emptyToNull(form.family_type),
            siblings_summary: emptyToNull(form.siblings_summary),
            food_preference: emptyToNull(form.food_preference),
            hobbies: emptyToNull(form.hobbies),
            about_me: emptyToNull(form.about_me),
            future_plans: emptyToNull(form.future_plans),
            marriage_timeline: emptyToNull(form.marriage_timeline),
            previous_marriage_details:
              form.marital_status === 'never_married'
                ? null
                : emptyToNull(form.previous_marriage_details),
            expectations: emptyToNull(form.expectations),
            community_optional: emptyToNull(form.community_optional),
            show_community: form.show_community,
            astro_optional: emptyToNull(form.astro_optional),
            show_astro: form.show_astro,
          },
          { onConflict: 'profile_id' }
        );

      if (biodataError) {
        markStep('profile_biodata', 'failed');
        throw new Error(`Step 3 (profile_biodata): ${biodataError.message}`);
      }
      markStep('profile_biodata', 'saved');

      // STEP 4: profile_addresses
      const { error: addressError } = await supabase
        .from('profile_addresses')
        .upsert(
          {
            profile_id: user.id,
            country: form.country.trim(),
            state: form.state.trim(),
            district: form.district.trim(),
            block: emptyToNull(form.block),
            city_town: form.city_town.trim(),
            post_office: emptyToNull(form.post_office),
            pin_code: form.pin_code.trim(),
            locality: emptyToNull(form.locality),
            full_address: form.full_address.trim(),
            show_locality_publicly: form.show_locality_publicly,
          },
          { onConflict: 'profile_id' }
        );

      if (addressError) {
        markStep('profile_addresses', 'failed');
        throw new Error(`Step 4 (profile_addresses): ${addressError.message}`);
      }
      markStep('profile_addresses', 'saved');

      // STEP 5: consent_logs
      const desiredConsents: Array<{ purpose: string; granted: boolean }> = [
        { purpose: 'profile_processing', granted: form.consent_profile_processing },
        { purpose: 'community_visibility', granted: form.show_community },
        { purpose: 'astro_visibility', granted: form.show_astro },
        { purpose: 'locality_visibility', granted: form.show_locality_publicly },
      ];

      const { data: existingConsents, error: existingConsentsError } =
        await supabase
          .from('consent_logs')
          .select('purpose, granted')
          .eq('user_id', user.id)
          .eq('policy_version', CURRENT_POLICY_VERSION)
          .order('created_at', { ascending: true });

      if (existingConsentsError) {
        markStep('consent_logs', 'failed');
        throw new Error(
          `Step 5 (consent_logs lookup): ${existingConsentsError.message}`
        );
      }

      const latestConsentMap = new Map<string, boolean>();
      for (const row of existingConsents ?? []) {
        latestConsentMap.set(row.purpose, row.granted);
      }

      const consentsToInsert = desiredConsents
        .filter((item) => latestConsentMap.get(item.purpose) !== item.granted)
        .map((item) => ({
          user_id: user.id,
          purpose: item.purpose,
          granted: item.granted,
          policy_version: CURRENT_POLICY_VERSION,
        }));

      if (consentsToInsert.length > 0) {
        const { error: consentInsertError } = await supabase
          .from('consent_logs')
          .insert(consentsToInsert);
        if (consentInsertError) {
          markStep('consent_logs', 'failed');
          throw new Error(
            `Step 5 (consent_logs): ${consentInsertError.message}`
          );
        }
      }
      markStep('consent_logs', 'saved');

      // STEP 6: policy_acceptances
      const { data: existingPolicies, error: existingPoliciesError } =
        await supabase
          .from('policy_acceptances')
          .select('policy_type')
          .eq('user_id', user.id)
          .eq('policy_version', CURRENT_POLICY_VERSION);

      if (existingPoliciesError) {
        markStep('policy_acceptances', 'failed');
        throw new Error(
          `Step 6 (policy_acceptances lookup): ${existingPoliciesError.message}`
        );
      }

      const acceptedSet = new Set(
        (existingPolicies ?? []).map((row) => row.policy_type)
      );

      const policiesToInsert = REQUIRED_POLICY_TYPES.filter(
        (policyType) => !acceptedSet.has(policyType)
      ).map((policyType) => ({
        user_id: user.id,
        policy_type: policyType,
        policy_version: CURRENT_POLICY_VERSION,
      }));

      if (policiesToInsert.length > 0) {
        const { error: policyInsertError } = await supabase
          .from('policy_acceptances')
          .insert(policiesToInsert);
        if (policyInsertError) {
          markStep('policy_acceptances', 'failed');
          throw new Error(
            `Step 6 (policy_acceptances): ${policyInsertError.message}`
          );
        }
      }
      markStep('policy_acceptances', 'saved');

      // STEP 7: Update status to submitted_for_review (skip if already approved)
      if (!isApprovedEdit) {
        const { error: submitStatusError } = await supabase
          .from('profiles')
          .update({ status: 'submitted_for_review' })
          .eq('id', user.id);

        if (submitStatusError) {
          markStep('submitted_for_review', 'failed');
          throw new Error(
            `Step 7 (submit status): ${submitStatusError.message}`
          );
        }
      }
      markStep('submitted_for_review', 'saved');

      try {
        localStorage.removeItem(draftStorageKey(user.id));
      } catch {
        // Ignore
      }

      onSubmitted();
    } catch (err) {
      const message =
        err instanceof Error
          ? err.message
          : 'An unexpected error occurred while saving your registration.';
      setError(
        `${message} — Previously completed steps are already saved. Fix any issue and tap "Retry & resume submission".`
      );
    } finally {
      setSubmitting(false);
    }
  }

  async function deleteAccount() {
    const prompt = existingStatus
      ? 'This asks Admin to delete your account and erase your details. Type DELETE to confirm.'
      : 'This deletes your MiLora sign-in now. Type DELETE to confirm.';
    if (window.prompt(prompt) !== 'DELETE') return;
    setSubmitting(true);
    setError(null);
    try {
      localStorage.removeItem(draftStorageKey(user.id));
    } catch {
      // Ignore storage errors
    }
    if (existingStatus) {
      // A profile exists, so a super admin erases it after the request.
      const { error: requestError } = await supabase.from('profiles').update({ status: 'deletion_requested' }).eq('id', user.id);
      setSubmitting(false);
      if (requestError) setError(requestError.message);
      else onSubmitted();
      return;
    }
    // No profile yet: the sign-in account itself can be removed straight away.
    const { error: deleteError } = await supabase.functions.invoke('delete-my-account', { method: 'POST' });
    setSubmitting(false);
    if (deleteError) {
      setError('Could not delete your sign-in right now. Please try again later or call Admin.');
      return;
    }
    await supabase.auth.signOut();
  }

  const computedAge = form.dob ? calculateAge(form.dob) : null;
  const distinctDistricts = Array.from(
    new Set(locations.map((loc) => loc.district))
  );
  const matchingCities = locations
    .filter((loc) => !form.district || loc.district === form.district)
    .map((loc) => loc.city_town);

  const hasPartialProgress = Object.values(stepStates).some(
    (s) => s === 'saved' || s === 'failed'
  );

  if (hydrating) {
    return (
      <section className="card" aria-busy="true">
        <p className="muted">Loading your saved registration progress...</p>
      </section>
    );
  }

  return (
    <section className="card">
      <div className="field-header">
        <h2>
          {isApprovedEdit
            ? 'Edit your profile'
            : existingStatus === 'changes_requested'
              ? 'Update your profile for review'
              : 'Complete your MiLora registration'}
        </h2>
        {onCancel && (
          <button
            type="button"
            className="btn-link"
            onClick={() => {
              // Unsaved edits are thrown away, so the next edit starts from the saved profile.
              try {
                localStorage.removeItem(draftStorageKey(user.id));
              } catch {
                // Ignore storage errors
              }
              onCancel();
            }}
          >
            Cancel
          </button>
        )}
      </div>

      {reviewNote && (
        <p className="alert-error" role="status">
          <strong>Requested changes:</strong> {reviewNote}
        </p>
      )}

      {isApprovedEdit && (
        <p className="trust-notice">
          Changes show on your profile straight away. Do not add phone numbers,
          emails or links. Admin shares contact details only after both sides agree.
        </p>
      )}

      <p className="muted">
        Every field is labelled <strong>Public</strong> (shown on approved
        cards) or <strong>Private</strong> (Owner and authorised Admin only).
        Drafts save automatically on this device.
      </p>

      <nav className="stepper" aria-label="Registration steps">
        {['1. Identity', '2. Biodata', '3. Address', '4. Consent'].map(
          (label, index) => (
            <button
              key={label}
              type="button"
              className={`stepper-item ${wizardStep === index ? 'active' : ''}`}
              aria-current={wizardStep === index ? 'step' : undefined}
              onClick={() => {
                setError(null);
                setWizardStep(index);
              }}
            >
              {label}
            </button>
          )
        )}
      </nav>

      {error && (
        <p className="alert-error" role="alert">
          {error}
        </p>
      )}

      <form onSubmit={(e) => void handleSubmitAll(e)} noValidate>
        {wizardStep === 0 && (
          <div>
            <h3>Personal identity &amp; private contact</h3>

            <div className="field">
              <div className="field-header">
                <label htmlFor="reg-display-name">Display name</label>
                <span className="badge badge-public">Public card</span>
              </div>
              <input
                id="reg-display-name"
                type="text"
                required
                value={form.display_name}
                onChange={(e) => updateField('display_name', e.target.value)}
                placeholder="e.g. Ananya D."
              />
              <p className="field-hint">
                Use a first name and initial so your full legal name stays
                private.
              </p>
            </div>

            <div className="field">
              <div className="field-header">
                <label htmlFor="reg-legal-name">Legal full name</label>
                <span className="badge badge-private">
                  Private · Locked after approval
                </span>
              </div>
              <input
                id="reg-legal-name"
                type="text"
                required
                disabled={isApprovedEdit}
                value={form.legal_name}
                onChange={(e) => updateField('legal_name', e.target.value)}
                placeholder="Name as on government ID"
              />
            </div>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-gender">Gender</label>
                  <span className="badge badge-public">
                    Public · Locked after approval
                  </span>
                </div>
                <select
                  id="reg-gender"
                  disabled={isApprovedEdit}
                  value={form.gender}
                  onChange={(e) =>
                    updateField('gender', e.target.value as GenderType | '')
                  }
                >
                  <option value="">Select gender</option>
                  <option value="female">Female (18+)</option>
                  <option value="male">Male (21+)</option>
                </select>
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-dob">Date of birth</label>
                  <span className="badge badge-private">
                    Private · Locked after approval
                  </span>
                </div>
                <input
                  id="reg-dob"
                  type="date"
                  required
                  disabled={isApprovedEdit}
                  value={form.dob}
                  onChange={(e) => updateField('dob', e.target.value)}
                />
                {computedAge !== null && (
                  <p className="field-hint">
                    Computed age: {computedAge} years (Minimum:{' '}
                    {form.gender === 'male' ? '21' : '18'}).
                  </p>
                )}
              </div>
            </div>

            <div className="field">
              <div className="field-header">
                <label htmlFor="reg-phone">Phone number</label>
                <span className="badge badge-private">Private · Admin only</span>
              </div>
              <input
                id="reg-phone"
                type="tel"
                autoComplete="tel"
                required
                value={form.phone}
                onChange={(e) => updateField('phone', e.target.value)}
                placeholder="+919876543210"
              />
              <p className="field-hint">
                Never shared with other members. Used by MiLora Admin to verify
                and coordinate introductions.
              </p>
            </div>
          </div>
        )}

        {wizardStep === 1 && (
          <div>
            <h3>Biodata, education &amp; work</h3>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-height">Height (cm)</label>
                  <span className="badge badge-public">Public</span>
                </div>
                <input
                  id="reg-height"
                  type="number"
                  min={120}
                  max={230}
                  required
                  value={form.height_cm}
                  onChange={(e) => updateField('height_cm', e.target.value)}
                  placeholder="e.g. 165"
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-marital">Marital status</label>
                  <span className="badge badge-public">Public</span>
                </div>
                <select
                  id="reg-marital"
                  value={form.marital_status}
                  onChange={(e) =>
                    updateField(
                      'marital_status',
                      e.target.value as MaritalStatusType
                    )
                  }
                >
                  <option value="never_married">Never married</option>
                  <option value="divorced">Divorced</option>
                  <option value="widowed">Widowed</option>
                </select>
              </div>
            </div>

            {form.marital_status !== 'never_married' && (
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-prev-marriage">
                    Previous marriage details
                  </label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <textarea
                  id="reg-prev-marriage"
                  value={form.previous_marriage_details}
                  onChange={(e) =>
                    updateField('previous_marriage_details', e.target.value)
                  }
                  placeholder="Brief factual context (optional)"
                />
              </div>
            )}

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-tongue">Mother tongue</label>
                  <span className="badge badge-public">Public</span>
                </div>
                <input
                  id="reg-tongue"
                  type="text"
                  required
                  value={form.mother_tongue}
                  onChange={(e) => updateField('mother_tongue', e.target.value)}
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-nationality">Nationality</label>
                  <span className="badge badge-public">Public</span>
                </div>
                <input
                  id="reg-nationality"
                  type="text"
                  required
                  value={form.nationality}
                  onChange={(e) => updateField('nationality', e.target.value)}
                />
              </div>
            </div>

            <div className="field">
              <div className="field-header">
                <label htmlFor="reg-languages">Spoken languages</label>
                <span className="badge badge-public">Public</span>
              </div>
              <input
                id="reg-languages"
                type="text"
                value={form.spoken_languages}
                onChange={(e) =>
                  updateField('spoken_languages', e.target.value)
                }
                placeholder="Comma-separated, e.g. Bengali, English, Hindi"
              />
            </div>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-qualification">
                    Highest qualification
                  </label>
                  <span className="badge badge-public">Public</span>
                </div>
                <input
                  id="reg-qualification"
                  type="text"
                  required
                  value={form.highest_qualification}
                  onChange={(e) =>
                    updateField('highest_qualification', e.target.value)
                  }
                  placeholder="e.g. B.Tech, M.Sc, MBBS"
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-institution">Institution</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <input
                  id="reg-institution"
                  type="text"
                  value={form.institution}
                  onChange={(e) => updateField('institution', e.target.value)}
                  placeholder="University or college"
                />
              </div>
            </div>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-occupation">Occupation</label>
                  <span className="badge badge-public">Public</span>
                </div>
                <input
                  id="reg-occupation"
                  type="text"
                  required
                  value={form.occupation}
                  onChange={(e) => updateField('occupation', e.target.value)}
                  placeholder="e.g. Software Engineer, Teacher"
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-emp-type">Employment type</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <input
                  id="reg-emp-type"
                  type="text"
                  value={form.employment_type}
                  onChange={(e) =>
                    updateField('employment_type', e.target.value)
                  }
                  placeholder="Private, Government, Self-employed"
                />
              </div>
            </div>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-company">Company / organisation</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <input
                  id="reg-company"
                  type="text"
                  value={form.company_optional}
                  onChange={(e) =>
                    updateField('company_optional', e.target.value)
                  }
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-job-loc">Job location</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <input
                  id="reg-job-loc"
                  type="text"
                  value={form.job_location}
                  onChange={(e) => updateField('job_location', e.target.value)}
                  placeholder="e.g. Kolkata"
                />
              </div>
            </div>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-income">Income amount (INR)</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <input
                  id="reg-income"
                  type="number"
                  min={0}
                  value={form.income_amount}
                  onChange={(e) => updateField('income_amount', e.target.value)}
                  placeholder="Numeric amount"
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-income-period">Income period</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <select
                  id="reg-income-period"
                  value={form.income_period}
                  onChange={(e) =>
                    updateField(
                      'income_period',
                      e.target.value as '' | 'monthly' | 'annual'
                    )
                  }
                >
                  <option value="">Not specified</option>
                  <option value="monthly">Monthly</option>
                  <option value="annual">Annual</option>
                </select>
              </div>
            </div>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-family-type">Family type</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <input
                  id="reg-family-type"
                  type="text"
                  value={form.family_type}
                  onChange={(e) => updateField('family_type', e.target.value)}
                  placeholder="Nuclear or Joint"
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-timeline">Marriage timeline</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <input
                  id="reg-timeline"
                  type="text"
                  value={form.marriage_timeline}
                  onChange={(e) =>
                    updateField('marriage_timeline', e.target.value)
                  }
                  placeholder="e.g. Within 1 year"
                />
              </div>
            </div>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-parents">Parents' occupations</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <input
                  id="reg-parents"
                  type="text"
                  value={form.parent_occupations_optional}
                  onChange={(e) =>
                    updateField('parent_occupations_optional', e.target.value)
                  }
                  placeholder="e.g. Father retired, Mother homemaker"
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-siblings">Siblings summary</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <input
                  id="reg-siblings"
                  type="text"
                  value={form.siblings_summary}
                  onChange={(e) =>
                    updateField('siblings_summary', e.target.value)
                  }
                  placeholder="e.g. 1 younger sister"
                />
              </div>
            </div>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-food">Food preference</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <input
                  id="reg-food"
                  type="text"
                  value={form.food_preference}
                  onChange={(e) =>
                    updateField('food_preference', e.target.value)
                  }
                  placeholder="Vegetarian, Non-vegetarian, Eggetarian"
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-hobbies">Hobbies &amp; interests</label>
                  <span className="badge badge-optional">Optional</span>
                </div>
                <input
                  id="reg-hobbies"
                  type="text"
                  value={form.hobbies}
                  onChange={(e) => updateField('hobbies', e.target.value)}
                  placeholder="Reading, music, travel"
                />
              </div>
            </div>

            <div className="field">
              <div className="field-header">
                <label htmlFor="reg-about">About me</label>
                <span className="badge badge-optional">Optional</span>
              </div>
              <textarea
                id="reg-about"
                value={form.about_me}
                onChange={(e) => updateField('about_me', e.target.value)}
                placeholder="Share your background and lifestyle. Never include phone numbers, emails, or dowry requests."
              />
            </div>

            <div className="field">
              <div className="field-header">
                <label htmlFor="reg-future">Future plans</label>
                <span className="badge badge-optional">Optional</span>
              </div>
              <textarea
                id="reg-future"
                value={form.future_plans}
                onChange={(e) => updateField('future_plans', e.target.value)}
                placeholder="Career or relocation plans after marriage"
              />
            </div>

            <div className="field">
              <div className="field-header">
                <label htmlFor="reg-expectations">Partner expectations</label>
                <span className="badge badge-optional">Optional</span>
              </div>
              <textarea
                id="reg-expectations"
                value={form.expectations}
                onChange={(e) => updateField('expectations', e.target.value)}
                placeholder="What you look for in a partner (zero tolerance for dowry)"
              />
            </div>

            <h3>Optional sensitive disclosures (separate consent)</h3>
            <div className="field">
              <div className="field-header">
                <label htmlFor="reg-community">Community / religion</label>
                <span className="badge badge-optional">Optional</span>
              </div>
              <input
                id="reg-community"
                type="text"
                value={form.community_optional}
                onChange={(e) =>
                  updateField('community_optional', e.target.value)
                }
                placeholder="Leave blank if you prefer not to share"
              />
              <label className="checkbox-row">
                <input
                  type="checkbox"
                  checked={form.show_community}
                  onChange={(e) =>
                    updateField('show_community', e.target.checked)
                  }
                />
                <span>
                  I consent to show my community/religion on my public profile
                  card.
                </span>
              </label>
            </div>

            <div className="field">
              <div className="field-header">
                <label htmlFor="reg-astro">Astrology details (display only)</label>
                <span className="badge badge-optional">Optional</span>
              </div>
              <input
                id="reg-astro"
                type="text"
                value={form.astro_optional}
                onChange={(e) => updateField('astro_optional', e.target.value)}
                placeholder="Never scored or required"
              />
              <label className="checkbox-row">
                <input
                  type="checkbox"
                  checked={form.show_astro}
                  onChange={(e) => updateField('show_astro', e.target.checked)}
                />
                <span>
                  I consent to display my astrology note on my public profile
                  card.
                </span>
              </label>
            </div>
          </div>
        )}

        {wizardStep === 2 && (
          <div>
            <h3>Residential address &amp; location privacy</h3>
            <p className="muted">
              Only country, state, district, and city/town appear on approved
              public cards. Your PIN code and street address stay strictly
              private.
            </p>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-country">Country</label>
                  <span className="badge badge-public">Public</span>
                </div>
                <input
                  id="reg-country"
                  type="text"
                  required
                  value={form.country}
                  onChange={(e) => updateField('country', e.target.value)}
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-state">State</label>
                  <span className="badge badge-public">Public</span>
                </div>
                <input
                  id="reg-state"
                  type="text"
                  required
                  value={form.state}
                  onChange={(e) => updateField('state', e.target.value)}
                />
              </div>
            </div>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-district">District</label>
                  <span className="badge badge-public">Public</span>
                </div>
                <input
                  id="reg-district"
                  type="text"
                  list="milora-districts"
                  required
                  value={form.district}
                  onChange={(e) => updateField('district', e.target.value)}
                  placeholder="e.g. Kolkata, Nadia"
                />
                <datalist id="milora-districts">
                  {distinctDistricts.map((d) => (
                    <option key={d} value={d} />
                  ))}
                </datalist>
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-city">City / town</label>
                  <span className="badge badge-public">Public</span>
                </div>
                <input
                  id="reg-city"
                  type="text"
                  list="milora-cities"
                  required
                  value={form.city_town}
                  onChange={(e) => updateField('city_town', e.target.value)}
                  placeholder="e.g. Kolkata, Siliguri"
                />
                <datalist id="milora-cities">
                  {matchingCities.map((c) => (
                    <option key={c} value={c} />
                  ))}
                </datalist>
              </div>
            </div>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-pin">PIN / postal code</label>
                  <span className="badge badge-private">Private</span>
                </div>
                <input
                  id="reg-pin"
                  type="text"
                  required
                  value={form.pin_code}
                  onChange={(e) => updateField('pin_code', e.target.value)}
                  placeholder="e.g. 700001"
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-locality">Locality / village</label>
                  <span className="badge badge-optional">Private by default</span>
                </div>
                <input
                  id="reg-locality"
                  type="text"
                  value={form.locality}
                  onChange={(e) => updateField('locality', e.target.value)}
                />
              </div>
            </div>

            <div className="grid-2">
              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-block">Block / subdivision</label>
                  <span className="badge badge-private">Private · Optional</span>
                </div>
                <input
                  id="reg-block"
                  type="text"
                  value={form.block}
                  onChange={(e) => updateField('block', e.target.value)}
                />
              </div>

              <div className="field">
                <div className="field-header">
                  <label htmlFor="reg-po">Post office</label>
                  <span className="badge badge-private">Private · Optional</span>
                </div>
                <input
                  id="reg-po"
                  type="text"
                  value={form.post_office}
                  onChange={(e) => updateField('post_office', e.target.value)}
                />
              </div>
            </div>

            <div className="field">
              <div className="field-header">
                <label htmlFor="reg-full-address">Full street address</label>
                <span className="badge badge-private">Private · Admin only</span>
              </div>
              <textarea
                id="reg-full-address"
                required
                value={form.full_address}
                onChange={(e) => updateField('full_address', e.target.value)}
                placeholder="House/flat number, street name, landmark"
              />
            </div>

            <label className="checkbox-row">
              <input
                type="checkbox"
                checked={form.show_locality_publicly}
                onChange={(e) =>
                  updateField('show_locality_publicly', e.target.checked)
                }
              />
              <span>
                Opt in to show my locality on my public card (subject to
                anti-reidentification checks).
              </span>
            </label>
          </div>
        )}

        {wizardStep === 3 && (
          <div>
            <h3>Consents, policies &amp; submission ({CURRENT_POLICY_VERSION})</h3>
            <p className="muted">
              Every consent and policy acceptance is stored in an append-only
              audit record. Paid plans never guarantee a match or marriage, and
              dowry demands result in immediate suspension.
            </p>

            <label className="checkbox-row">
              <input
                type="checkbox"
                checked={form.consent_profile_processing}
                onChange={(e) =>
                  updateField('consent_profile_processing', e.target.checked)
                }
              />
              <span>
                I confirm I am a legally eligible single adult managing my own
                account, and I consent to MiLora processing my biodata for
                Admin-mediated matchmaking.
              </span>
            </label>

            <label className="checkbox-row">
              <input
                type="checkbox"
                checked={form.accept_terms}
                onChange={(e) => updateField('accept_terms', e.target.checked)}
              />
              <span>I accept the <LegalLink section="terms">Terms of Service</LegalLink> ({CURRENT_POLICY_VERSION}).</span>
            </label>

            <label className="checkbox-row">
              <input
                type="checkbox"
                checked={form.accept_privacy}
                onChange={(e) =>
                  updateField('accept_privacy', e.target.checked)
                }
              />
              <span>I accept the <LegalLink section="privacy">Privacy Policy</LegalLink> ({CURRENT_POLICY_VERSION}).</span>
            </label>

            <label className="checkbox-row">
              <input
                type="checkbox"
                checked={form.accept_refund}
                onChange={(e) => updateField('accept_refund', e.target.checked)}
              />
              <span>
                I accept the <LegalLink section="refund">Refund &amp; Cooling-Off Policy</LegalLink> (
                {CURRENT_POLICY_VERSION}).
              </span>
            </label>

            <label className="checkbox-row">
              <input
                type="checkbox"
                checked={form.accept_community_guidelines}
                onChange={(e) =>
                  updateField('accept_community_guidelines', e.target.checked)
                }
              />
              <span>
                I accept the <LegalLink section="community">Community Guidelines</LegalLink>, including zero tolerance for
                dowry demands, harassment, or fraud ({CURRENT_POLICY_VERSION}).
              </span>
            </label>

            {hasPartialProgress && (
              <div>
                <h3>Save progress</h3>
                <ul className="save-checklist" aria-live="polite">
                  {SAVE_STEP_LABELS.map((item) => {
                    const state = stepStates[item.key];
                    return (
                      <li key={item.key}>
                        <span>{item.label}</span>
                        <span className={`step-state-${state}`}>
                          {state === 'saved'
                            ? 'Saved'
                            : state === 'failed'
                              ? 'Failed'
                              : 'Pending'}
                        </span>
                      </li>
                    );
                  })}
                </ul>
              </div>
            )}
          </div>
        )}

        <div className="btn-row">
          {wizardStep > 0 && (
            <button
              type="button"
              className="btn-secondary"
              disabled={submitting}
              onClick={() => {
                setError(null);
                setWizardStep((prev) => Math.max(0, prev - 1));
              }}
            >
              Previous
            </button>
          )}

          {wizardStep < 3 ? (
            <button
              type="button"
              className="btn-primary"
              onClick={handleNextStep}
            >
              Continue
            </button>
          ) : (
            <button type="submit" className="btn-primary" disabled={submitting}>
              {submitting
                ? 'Saving...'
                : isApprovedEdit
                  ? 'Save changes'
                  : hasPartialProgress
                    ? 'Retry & resume submission'
                    : 'Submit for Admin review'}
            </button>
          )}
        </div>
      </form>
      {!isApprovedEdit && (
        <p>
          <button type="button" className="btn-link" disabled={submitting} onClick={() => void deleteAccount()}>
            Delete my account
          </button>
        </p>
      )}
    </section>
  );
}
