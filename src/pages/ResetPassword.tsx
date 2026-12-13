import { useState, type FormEvent } from 'react';
import { supabase } from '../lib/supabase';

interface ResetPasswordProps {
  isRecoveryFlow: boolean;
  onBackToLogin: () => void;
  onRecoveryComplete: () => void;
}

export default function ResetPassword({
  isRecoveryFlow,
  onBackToLogin,
  onRecoveryComplete,
}: ResetPasswordProps) {
  const [email, setEmail] = useState('');
  const [newPassword, setNewPassword] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');

  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [message, setMessage] = useState<string | null>(null);

  async function handleRequestReset(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setError(null);
    setMessage(null);

    const trimmedEmail = email.trim().toLowerCase();
    if (!trimmedEmail) {
      setError('Enter your registered email address.');
      return;
    }

    setLoading(true);
    const { error: resetError } = await supabase.auth.resetPasswordForEmail(
      trimmedEmail,
      {
        redirectTo: window.location.origin,
      }
    );
    setLoading(false);

    if (resetError) {
      setError(resetError.message);
      return;
    }

    setMessage(
      'If an account exists for this email, a password reset link has been sent.'
    );
  }

  async function handleUpdatePassword(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setError(null);
    setMessage(null);

    if (newPassword.length < 8) {
      setError('New password must be at least 8 characters long.');
      return;
    }
    if (newPassword !== confirmPassword) {
      setError('Passwords do not match.');
      return;
    }

    setLoading(true);
    const { error: updateError } = await supabase.auth.updateUser({
      password: newPassword,
    });
    setLoading(false);

    if (updateError) {
      setError(updateError.message);
      return;
    }

    setMessage('Your password has been updated.');
    onRecoveryComplete();
  }

  if (isRecoveryFlow) {
    return (
      <section className="card">
        <h2>Set a new password</h2>
        <p className="muted">
          Choose a strong password for your MiLora account.
        </p>

        {error && (
          <p className="alert-error" role="alert">
            {error}
          </p>
        )}
        {message && (
          <p className="alert-success" role="status" aria-live="polite">
            {message}
          </p>
        )}

        <form onSubmit={(e) => void handleUpdatePassword(e)} noValidate>
          <div className="field">
            <div className="field-header">
              <label htmlFor="reset-new-password">New password</label>
            </div>
            <input
              id="reset-new-password"
              type="password"
              autoComplete="new-password"
              required
              minLength={8}
              value={newPassword}
              onChange={(e) => setNewPassword(e.target.value)}
              placeholder="Minimum 8 characters"
            />
          </div>

          <div className="field">
            <div className="field-header">
              <label htmlFor="reset-confirm-password">Confirm new password</label>
            </div>
            <input
              id="reset-confirm-password"
              type="password"
              autoComplete="new-password"
              required
              value={confirmPassword}
              onChange={(e) => setConfirmPassword(e.target.value)}
              placeholder="Re-enter new password"
            />
          </div>

          <div className="btn-row">
            <button type="submit" className="btn-primary" disabled={loading}>
              {loading ? 'Updating...' : 'Update password'}
            </button>
          </div>
        </form>
      </section>
    );
  }

  return (
    <section className="card">
      <h2>Reset your password</h2>
      <p className="muted">
        Enter the verified email address on your account to receive a password
        reset link.
      </p>

      {error && (
        <p className="alert-error" role="alert">
          {error}
        </p>
      )}
      {message && (
        <p className="alert-success" role="status" aria-live="polite">
          {message}
        </p>
      )}

      <form onSubmit={(e) => void handleRequestReset(e)} noValidate>
        <div className="field">
          <div className="field-header">
            <label htmlFor="reset-email">Email address</label>
          </div>
          <input
            id="reset-email"
            type="email"
            autoComplete="email"
            required
            value={email}
            onChange={(e) => setEmail(e.target.value)}
            placeholder="you@example.com"
          />
        </div>

        <div className="btn-row">
          <button type="submit" className="btn-primary" disabled={loading}>
            {loading ? 'Sending link...' : 'Send reset link'}
          </button>
        </div>
      </form>

      <div className="auth-footer">
        <button type="button" className="btn-link" onClick={onBackToLogin}>
          Back to sign in
        </button>
      </div>
    </section>
  );
}