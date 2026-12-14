import { useEffect, useState, type FormEvent } from 'react';
import { supabase } from '../lib/supabase';

interface SignUpProps {
  onGoToLogin: () => void;
}

export default function SignUp({ onGoToLogin }: SignUpProps) {
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');

  const [registrationEnabled, setRegistrationEnabled] = useState(true);
  const [loading, setLoading] = useState(false);
  const [resending, setResending] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [verificationSentTo, setVerificationSentTo] = useState<string | null>(
    null
  );
  const [statusMessage, setStatusMessage] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    supabase
      .from('feature_flags')
      .select('enabled')
      .eq('key', 'registration_enabled')
      .maybeSingle<{ enabled: boolean }>()
      .then(({ data }) => {
        if (active && data && data.enabled === false) {
          setRegistrationEnabled(false);
        }
      });
    return () => {
      active = false;
    };
  }, []);

  async function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setError(null);
    setStatusMessage(null);

    if (!registrationEnabled) {
      setError('New registrations are temporarily paused. Please try again later.');
      return;
    }

    const trimmedEmail = email.trim().toLowerCase();
    if (!trimmedEmail) {
      setError('Enter your email address.');
      return;
    }
    if (password.length < 8) {
      setError('Password must be at least 8 characters long.');
      return;
    }
    if (password !== confirmPassword) {
      setError('Passwords do not match.');
      return;
    }

    setLoading(true);
    const { data, error: signUpError } = await supabase.auth.signUp({
      email: trimmedEmail,
      password,
      options: {
        emailRedirectTo: window.location.origin,
      },
    });
    setLoading(false);

    if (signUpError) {
      setError(signUpError.message);
      return;
    }

    if (data.session) {
      return;
    }

    setVerificationSentTo(trimmedEmail);
    setStatusMessage(
      'Verification email sent. Open the link in your inbox, then sign in to complete your biodata.'
    );
  }

  async function handleResend() {
    if (!verificationSentTo) return;
    setResending(true);
    setError(null);

    const { error: resendError } = await supabase.auth.resend({
      type: 'signup',
      email: verificationSentTo,
      options: {
        emailRedirectTo: window.location.origin,
      },
    });

    setResending(false);
    if (resendError) {
      setError(resendError.message);
    } else {
      setStatusMessage('Verification email resent. Check your inbox and spam folder.');
    }
  }

  return (
    <section className="card">
      <h2>Create your MiLora account</h2>
      <p className="muted">
        Self-managed adult accounts only (Male 21+, Female 18+). Every profile
        is reviewed by our Admin team before becoming visible.
      </p>

      <div className="trust-notice">
        We send a link to confirm your email. After you sign in, you can also verify
        your phone number.
      </div>

      {!registrationEnabled && (
        <p className="alert-error" role="alert">
          New registrations are currently paused by the MiLora Admin team.
        </p>
      )}

      {error && (
        <p className="alert-error" role="alert">
          {error}
        </p>
      )}

      {statusMessage && (
        <div className="alert-success" role="status" aria-live="polite">
          <p>{statusMessage}</p>
        </div>
      )}

      {verificationSentTo ? (
        <div className="btn-row">
          <button
            type="button"
            className="btn-secondary"
            disabled={resending}
            onClick={() => void handleResend()}
          >
            {resending ? 'Sending...' : 'Resend verification email'}
          </button>
          <button
            type="button"
            className="btn-primary"
            onClick={onGoToLogin}
          >
            Go to sign in
          </button>
        </div>
      ) : (
        <form onSubmit={(e) => void handleSubmit(e)} noValidate>
          <div className="field">
            <div className="field-header">
              <label htmlFor="signup-email">Email address</label>
              <span className="badge badge-private">Private</span>
            </div>
            <input
              id="signup-email"
              type="email"
              autoComplete="email"
              required
              value={email}
              onChange={(e) => setEmail(e.target.value)}
              placeholder="you@example.com"
            />
          </div>

          <div className="field">
            <div className="field-header">
              <label htmlFor="signup-password">Password</label>
              <span className="badge badge-private">Private</span>
            </div>
            <input
              id="signup-password"
              type="password"
              autoComplete="new-password"
              required
              minLength={8}
              value={password}
              onChange={(e) => setPassword(e.target.value)}
              placeholder="Minimum 8 characters"
            />
          </div>

          <div className="field">
            <div className="field-header">
              <label htmlFor="signup-confirm">Confirm password</label>
            </div>
            <input
              id="signup-confirm"
              type="password"
              autoComplete="new-password"
              required
              value={confirmPassword}
              onChange={(e) => setConfirmPassword(e.target.value)}
              placeholder="Re-enter password"
            />
          </div>

          <div className="btn-row">
            <button
              type="submit"
              className="btn-primary"
              disabled={loading || !registrationEnabled}
            >
              {loading ? 'Creating account...' : 'Create account'}
            </button>
          </div>
        </form>
      )}

      <div className="auth-footer">
        <button type="button" className="btn-link" onClick={onGoToLogin}>
          Already have an account? Sign in
        </button>
      </div>
    </section>
  );
}