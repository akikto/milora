import { useEffect, useState } from 'react';
import {
  supabase,
  type AccountStatus,
  type ProfileSummary,
} from '../lib/supabase';
import Plan from './Plan';

interface ReviewStatusProps {
  profile: ProfileSummary;
  userEmail: string;
  onRefresh: () => void;
  onEditProfile: () => void;
  onSignOut: () => void;
}

interface SupportInfo {
  phoneHref: string | null;
  phoneDisplay: string | null;
  hoursSummary: string | null;
}

const STATUS_COPY: Record<
  AccountStatus,
  { heading: string; description: string }
> = {
  email_verification_pending: {
    heading: 'Email verification pending',
    description: 'Verify your email address to continue.',
  },
  phone_verification_pending: {
    heading: 'Phone verification pending',
    description: 'Phone verification is required before submission.',
  },
  profile_incomplete: {
    heading: 'Profile incomplete',
    description: 'Complete your biodata to submit for Admin review.',
  },
  submitted_for_review: {
    heading: 'Submitted for Admin review',
    description:
      'Our team will review your profile. Your profile will remain private and hidden from search until an Admin approves it.',
  },
  under_admin_review: {
    heading: 'Under Admin review',
    description:
      'A MiLora Profile Reviewer is currently verifying your submission.',
  },
  approved: {
    heading: 'Profile approved',
    description:
      'Your profile is approved and active. Use the tabs to discover profiles and send requests through Admin.',
  },
  changes_requested: {
    heading: 'Changes requested',
    description:
      'Our reviewer requested updates to your biodata before approval. Please update your details and submit again.',
  },
  rejected: {
    heading: 'Application not approved',
    description:
      'Your profile was not approved. You may contact MiLora Admin for one review appeal.',
  },
  paused: {
    heading: 'Profile paused',
    description: 'Your profile is currently hidden from discovery.',
  },
  in_conversation: {
    heading: 'In conversation hold',
    description:
      'New inbound contact requests are paused while your conversation hold is active.',
  },
  suspended: {
    heading: 'Account suspended',
    description:
      'This account has been suspended by our Trust & Safety team. Contact MiLora Admin if you wish to submit an appeal.',
  },
  deactivated: {
    heading: 'Account deactivated',
    description: 'Your account is deactivated and hidden from all members.',
  },
  deletion_requested: {
    heading: 'Deletion requested',
    description:
      'Your account deletion request has been queued for processing.',
  },
  deleted: {
    heading: 'Account deleted',
    description: 'This account has been anonymised and closed.',
  },
};

function parseJsonString(raw: unknown): string | null {
  return typeof raw === 'string' ? raw : null;
}

export default function ReviewStatus({
  profile,
  userEmail,
  onRefresh,
  onEditProfile,
  onSignOut,
}: ReviewStatusProps) {
  const [support, setSupport] = useState<SupportInfo>({
    phoneHref: null,
    phoneDisplay: null,
    hoursSummary: null,
  });

  useEffect(() => {
    let active = true;

    supabase
      .from('app_settings')
      .select('key, value')
      .in('key', ['support_phone', 'support_phone_display', 'support_hours_ist'])
      .then(({ data }) => {
        if (!active || !data) return;

        let phoneHref: string | null = null;
        let phoneDisplay: string | null = null;
        let hoursSummary: string | null = null;

        for (const row of data) {
          if (row.key === 'support_phone') {
            phoneHref = parseJsonString(row.value);
          } else if (row.key === 'support_phone_display') {
            phoneDisplay = parseJsonString(row.value);
          } else if (
            row.key === 'support_hours_ist' &&
            row.value &&
            typeof row.value === 'object'
          ) {
            const h = row.value as {
              days?: string;
              start?: string;
              end?: string;
              timezone?: string;
            };
            if (h.days && h.start && h.end) {
              hoursSummary = `${h.days}, ${h.start}–${h.end} (${h.timezone ?? 'IST'})`;
            }
          }
        }

        setSupport({ phoneHref, phoneDisplay, hoursSummary });
      });

    return () => {
      active = false;
    };
  }, []);

  const copy = STATUS_COPY[profile.status];

  return (
    <>
      <section className="card">
        <div className="field-header">
          <span className="badge badge-status">
            {profile.status.replace(/_/g, ' ')}
          </span>
          {profile.kyc_verified && (
            <span className="badge badge-verified">KYC Verified</span>
          )}
        </div>

        <h2>{copy.heading}</h2>
        <p className="muted">{copy.description}</p>

        <div className="summary-list">
          <div className="summary-row">
            <span className="muted">Profile code</span>
            <strong>{profile.public_code}</strong>
          </div>
          <div className="summary-row">
            <span className="muted">Display name</span>
            <strong>{profile.display_name}</strong>
          </div>
          <div className="summary-row">
            <span className="muted">Location</span>
            <strong>
              {profile.city_town}, {profile.district}
            </strong>
          </div>
          <div className="summary-row">
            <span className="muted">Registered email</span>
            <strong>{userEmail}</strong>
          </div>
          <div className="summary-row">
            <span className="muted">Last updated</span>
            <strong>
              {new Intl.DateTimeFormat('en-IN', {
                dateStyle: 'medium',
                timeStyle: 'short',
              }).format(new Date(profile.updated_at))}
            </strong>
          </div>
        </div>

        <div className="btn-row">
          <button type="button" className="btn-primary" onClick={onRefresh}>
            Refresh status
          </button>
          {profile.status === 'changes_requested' && (
            <button
              type="button"
              className="btn-secondary"
              onClick={onEditProfile}
            >
              Edit &amp; resubmit
            </button>
          )}
          <button
            type="button"
            className="btn-secondary"
            onClick={onSignOut}
          >
            Sign out
          </button>
        </div>
      </section>

      <Plan userId={profile.id} profileCode={profile.public_code} />

      {support.phoneHref && support.phoneDisplay && (
        <section className="card">
          <h3>Need help from MiLora Admin?</h3>
          <p className="muted">
            Quote your profile code <strong>{profile.public_code}</strong> when
            calling. Never share an OTP or pay money to a personal number.
          </p>
          {support.hoursSummary && (
            <p className="field-hint">Calling hours: {support.hoursSummary}</p>
          )}
          <div className="btn-row">
            <a className="btn-primary" href={support.phoneHref}>
              Call Admin ({support.phoneDisplay})
            </a>
          </div>
        </section>
      )}
    </>
  );
}