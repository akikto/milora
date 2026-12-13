import { useState, type FormEvent } from 'react';
import { supabase } from '../lib/supabase';

interface LoginProps {
  onGoToSignUp: () => void;
  onGoToReset: () => void;
}

export default function Login({ onGoToSignUp, onGoToReset }: LoginProps) {
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [unconfirmed, setUnconfirmed] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);

  async function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setError(null);
    setNotice(null);
    setUnconfirmed(false);

    const trimmedEmail = email.trim().toLowerCase();
    if (!trimmedEmail || !password) {
      setError('Enter both your email address and password.');
      return;
    }

    setLoading(true);
    const { error: signInError } = await supabase.auth.signInWithPassword({
      email: trimmedEmail,
      password,
    });
    setLoading(false);

    if (signInError) {
      setError(signInError.message);
      setUnconfirmed(/not confirmed/i.test(signInError.message));
    }
  }

  async function resendConfirmation() {
    const trimmedEmail = email.trim().toLowerCase();
    if (!trimmedEmail) return setError('Enter your email address first.');
    const { error: resendError } = await supabase.auth.resend({
      type: 'signup', email: trimmedEmail, options: { emailRedirectTo: window.location.origin },
    });
    if (resendError) setError(resendError.message);
    else {
      setError(null);
      setNotice('Verification email sent. Open the link in it, then sign in.');
    }
    setUnconfirmed(false);
  }

  return (
    <section className="card">
      <h2>Sign in to MiLora</h2>
      <p className="muted">
        No member can see your private phone, email, legal name, or full
        address. Every introduction is mediated by our Admin team.
      </p>

      {error && (
        <p className="alert-error" role="alert">
          {error}
        </p>
      )}
      {notice && <p className="alert-success" role="status">{notice}</p>}
      {unconfirmed && (
        <button type="button" className="btn-secondary" onClick={() => void resendConfirmation()}>
          Resend verification email
        </button>
      )}

      <form onSubmit={(e) => void handleSubmit(e)} noValidate>
        <div className="field">
          <div className="field-header">
            <label htmlFor="login-email">Email address</label>
          </div>
          <input
            id="login-email"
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
            <label htmlFor="login-password">Password</label>
          </div>
          <input
            id="login-password"
            type="password"
            autoComplete="current-password"
            required
            value={password}
            onChange={(e) => setPassword(e.target.value)}
            placeholder="Your password"
          />
        </div>

        <div className="btn-row">
          <button type="submit" className="btn-primary" disabled={loading}>
            {loading ? 'Signing in...' : 'Sign in'}
          </button>
        </div>
      </form>

      <div className="auth-footer">
        <button type="button" className="btn-link" onClick={onGoToSignUp}>
          Create an account
        </button>
        <button type="button" className="btn-link" onClick={onGoToReset}>
          Forgot password?
        </button>
      </div>
    </section>
  );
}