import { useCallback, useEffect, useState, type FormEvent, type ReactNode } from 'react';
import { supabase } from './lib/supabase';

const words = (value: string) => value.replace(/_/g, ' ');

// Staff powers work only after a two-factor (TOTP) login. The database enforces this too.
export function MfaGate({ children }: { children: ReactNode }) {
  const [state, setState] = useState<'checking' | 'ok' | 'enroll' | 'challenge'>('checking');
  const [factorId, setFactorId] = useState('');
  const [qr, setQr] = useState('');
  const [secret, setSecret] = useState('');
  const [code, setCode] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);

  const check = useCallback(async () => {
    setError('');
    setState('checking');
    const access = await supabase.rpc('my_staff_access');
    if (access.error) return setError(access.error.message);
    const required = Boolean((access.data as { mfa_required?: boolean } | null)?.mfa_required);
    const { data, error: aalError } = await supabase.auth.mfa.getAuthenticatorAssuranceLevel();
    if (aalError) return setError(aalError.message);
    if (!required || data.currentLevel === 'aal2') return setState('ok');
    const factors = await supabase.auth.mfa.listFactors();
    if (factors.error) return setError(factors.error.message);
    const verified = factors.data?.totp.find((f) => f.status === 'verified');
    if (verified) {
      setFactorId(verified.id);
      setState('challenge');
      return;
    }
    // Remove half-finished enrolments so a fresh QR code can be made.
    for (const f of factors.data?.all ?? []) {
      if (f.status !== 'verified') {
        const removed = await supabase.auth.mfa.unenroll({ factorId: f.id });
        if (removed.error) return setError(removed.error.message);
      }
    }
    const enrolled = await supabase.auth.mfa.enroll({ factorType: 'totp', friendlyName: `MiLora Admin ${new Date().toISOString().slice(0, 10)}` });
    if (enrolled.error) return setError(enrolled.error.message);
    setFactorId(enrolled.data.id);
    setQr(enrolled.data.totp.qr_code);
    setSecret(enrolled.data.totp.secret);
    setState('enroll');
  }, []);

  useEffect(() => { void check(); }, [check]);

  async function verify(event: FormEvent) {
    event.preventDefault();
    setError('');
    setBusy(true);
    const { error: verifyError } = await supabase.auth.mfa.challengeAndVerify({ factorId, code: code.trim() });
    setBusy(false);
    if (verifyError) return setError(verifyError.message);
    setCode('');
    setState('ok');
  }

  if (state === 'ok') return <>{children}</>;
  if (state === 'checking') {
    if (error) {
      return (
        <section className="card login-wrap">
          <p className="alert-error" role="alert">{error}</p>
          <button type="button" className="btn-primary" onClick={() => void check()}>Retry</button>
        </section>
      );
    }
    return <p className="muted">Checking two-factor login...</p>;
  }
  return (
    <section className="card login-wrap">
      <h2>Two-factor login</h2>
      {state === 'enroll' ? (
        <>
          <p>Admin accounts need an authenticator app (Google Authenticator, Microsoft Authenticator or similar).
            Scan this code with the app, then type the 6-digit code it shows.</p>
          {qr && <img src={qr} alt="QR code for the authenticator app" width={200} height={200} />}
          <p className="muted">Cannot scan? Enter this key in the app: <code>{secret}</code></p>
        </>
      ) : <p>Open your authenticator app and type the 6-digit code for MiLora Admin.</p>}
      {error && <p className="alert-error" role="alert">{error}</p>}
      <form onSubmit={(e) => void verify(e)}>
        <div className="field"><label>Code<input inputMode="numeric" autoComplete="one-time-code" maxLength={6} value={code}
          onChange={(e) => setCode(e.target.value.replace(/\D/g, ''))} /></label></div>
        <button className="btn-primary" disabled={busy || code.length !== 6}>Verify</button>
      </form>
      <p className="muted">Lost your phone? Another super admin must remove your old factor in Supabase (Authentication, Users).</p>
    </section>
  );
}

interface Pending { id: string; user_id: string; document_type: string | null; document_path: string | null; created_at: string }

export function KycReview({ ownId }: { ownId: string }) {
  const [rows, setRows] = useState<Pending[]>([]);
  const [codes, setCodes] = useState<Record<string, string>>({});
  const [reason, setReason] = useState<Record<string, string>>({});
  const [message, setMessage] = useState('');

  const load = useCallback(async () => {
    const { data, error } = await supabase.from('kyc_verifications').select('id, user_id, document_type, document_path, created_at')
      .eq('status', 'pending').order('created_at').limit(50);
    if (error) return setMessage(error.message);
    const list = (data ?? []) as Pending[];
    setRows(list);
    const ids = [...new Set(list.map((r) => r.user_id))];
    if (ids.length) {
      const { data: profiles } = await supabase.from('profiles').select('id, public_code').in('id', ids);
      setCodes(Object.fromEntries((profiles ?? []).map((p) => [p.id as string, p.public_code as string])));
    }
  }, []);

  useEffect(() => { void load(); }, [load]);

  async function open(row: Pending) {
    if (!row.document_path) return;
    const log = await supabase.from('admin_pii_access_logs').insert({
      admin_id: ownId, target_user_id: row.user_id, resource: 'kyc_document', reason: 'id_verification',
    });
    if (log.error) return setMessage(log.error.message);
    const { data, error } = await supabase.storage.from('kyc-documents').createSignedUrl(row.document_path, 120);
    if (error || !data) return setMessage(error?.message ?? 'Could not open the file.');
    window.open(data.signedUrl, '_blank', 'noopener,noreferrer');
  }

  async function decide(row: Pending, decision: 'verified' | 'rejected' | 'underage_flagged') {
    if (decision === 'underage_flagged' && !window.confirm('This suspends the profile. Continue?')) return;
    const { data, error } = await supabase.rpc('admin_review_kyc', { p_id: row.id, p_decision: decision, p_reason: reason[row.id] ?? null });
    if (error) return setMessage(error.message);
    const removed = data ? await supabase.storage.from('kyc-documents').remove([data as string]) : null;
    setMessage(removed?.error
      ? `Decision saved, but the file could not be deleted: ${removed.error.message}. Delete it in Supabase Storage.`
      : `ID ${words(decision)}. The file was deleted.`);
    await load();
  }

  return (
    <>
      <p className="muted">Check that the name and date of birth match the profile. Each time you open a document it is logged. The file is deleted after your decision.</p>
      {message && <p className="alert-warn" role="status">{message}</p>}
      {!rows.length && <p className="muted">No IDs waiting.</p>}
      {rows.map((row) => (
        <section className="card" key={row.id}>
          <p><strong>{codes[row.user_id] ?? 'Member'}</strong> · {words(row.document_type ?? 'document')} · {new Date(row.created_at).toLocaleString()}</p>
          {row.user_id === ownId ? <p className="alert-warn">Your own ID. Another admin must check it.</p> : (
            <>
              <button className="btn-ghost" onClick={() => void open(row)}>Open document</button>
              <div className="field"><label>Reason if not accepted<input value={reason[row.id] ?? ''} onChange={(e) => setReason({ ...reason, [row.id]: e.target.value })} /></label></div>
              <div className="btn-row">
                <button className="btn-approve" onClick={() => void decide(row, 'verified')}>Verified</button>
                <button className="btn-warn" onClick={() => void decide(row, 'rejected')}>Not accepted</button>
                <button className="btn-danger" onClick={() => void decide(row, 'underage_flagged')}>Under age</button>
              </div>
            </>
          )}
        </section>
      ))}
    </>
  );
}

// Shown on a profile that asked to be deleted. Super admin only.
export function DeletionControl({ profileId, status, onDone }: { profileId: string; status: string; onDone: () => void }) {
  const [note, setNote] = useState('');
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);
  if (status !== 'deletion_requested') return null;

  async function erase() {
    if (window.prompt('This permanently erases the member\'s personal data and photos. Type ERASE to continue.') !== 'ERASE') return;
    setBusy(true);
    const { data, error } = await supabase.rpc('admin_process_deletion', { p_profile: profileId, p_note: note.trim() || null });
    if (error) { setBusy(false); return setMessage(error.message); }
    const files = (data ?? []) as { bucket: string; path: string }[];
    const problems: string[] = [];
    for (const bucket of ['profile-photos', 'kyc-documents']) {
      const paths = files.filter((f) => f.bucket === bucket).map((f) => f.path);
      if (paths.length) {
        const removed = await supabase.storage.from(bucket).remove(paths);
        if (removed.error) problems.push(`${bucket}: ${removed.error.message}`);
      }
    }
    const auth = await supabase.functions.invoke('admin-close-auth-user', { body: { profile_id: profileId } });
    if (auth.error) problems.push('the sign-in account could not be closed (deploy the admin-close-auth-user function, or ban the user in Supabase Authentication)');
    setBusy(false);
    setMessage(problems.length ? `Personal data erased, but: ${problems.join('; ')}.` : 'Account erased and sign-in closed.');
    if (!problems.length) window.setTimeout(onDone, 1500);
  }

  async function cancel() {
    const { error } = await supabase.rpc('admin_cancel_deletion', { p_profile: profileId });
    if (error) setMessage(error.message);
    else onDone();
  }

  return (
    <section className="card">
      <h3>Deletion request</h3>
      <p>The member asked to delete their account. Call them to confirm before erasing. History (requests, reports, logs) stays, linked to an anonymous profile.</p>
      {message && <p className="alert-warn" role="status">{message}</p>}
      <div className="field"><label>Note<input value={note} onChange={(e) => setNote(e.target.value)} /></label></div>
      <div className="btn-row">
        <button className="btn-danger" disabled={busy} onClick={() => void erase()}>Erase account</button>
        <button className="btn-ghost" disabled={busy} onClick={() => void cancel()}>Cancel request</button>
      </div>
    </section>
  );
}

const FLAGS: [string, string][] = [
  ['registration_enabled', 'New sign-ups allowed'],
  ['require_phone_otp', 'Phone OTP required before review (needs an SMS provider in Supabase)'],
  ['require_admin_mfa', 'Admins must use two-factor login'],
  ['photo_unlock_enabled', 'Photo access requests allowed'],
  ['screenshot_protection', 'Block screenshots in the Android app (turn off only for testing; members must reopen the app)'],
];
const ROLES = ['reviewer_admin', 'matchmaker_admin', 'billing_admin', 'super_admin', 'auditor', 'member'] as const;

export function Settings() {
  const [flags, setFlags] = useState<Record<string, boolean>>({});
  const [staff, setStaff] = useState<{ user_id: string; email: string; role: string }[]>([]);
  const [phone, setPhone] = useState('');
  const [email, setEmail] = useState('');
  const [role, setRole] = useState<(typeof ROLES)[number]>('reviewer_admin');
  const [message, setMessage] = useState('');

  const load = useCallback(async () => {
    const [f, s, p] = await Promise.all([
      supabase.from('feature_flags').select('key, enabled'),
      supabase.rpc('admin_list_staff'),
      supabase.from('app_settings').select('value').eq('key', 'support_phone_display').maybeSingle(),
    ]);
    setFlags(Object.fromEntries((f.data ?? []).map((r) => [r.key as string, Boolean(r.enabled)])));
    setStaff((s.data ?? []) as typeof staff);
    setPhone(typeof p.data?.value === 'string' ? p.data.value : '');
    const failed = f.error ?? s.error ?? p.error;
    if (failed) setMessage(failed.message);
  }, []);

  useEffect(() => { void load(); }, [load]);

  async function toggle(key: string) {
    if (key === 'require_admin_mfa' && flags[key] && !window.confirm('Turning this off lets admins work without two-factor login. Continue?')) return;
    const { data: me } = await supabase.auth.getUser();
    const { error } = await supabase.from('feature_flags').update({ enabled: !flags[key], updated_by: me.user?.id, updated_at: new Date().toISOString() }).eq('key', key);
    setMessage(error ? error.message : 'Saved.');
    await load();
  }

  async function savePhone() {
    const digits = phone.replace(/\D/g, '');
    if (digits.length < 10 || digits.length > 15) return setMessage('Enter a full phone number with country code.');
    const normalized = digits.length === 10
      ? `91${digits}`
      : digits.length === 11 && digits.startsWith('0')
        ? `91${digits.slice(1)}`
        : digits;
    const tel = `tel:+${normalized}`;
    const { error } = await supabase.from('app_settings').upsert([
      { key: 'support_phone', value: tel, is_public: true },
      { key: 'support_phone_display', value: phone.trim(), is_public: true },
    ]);
    setMessage(error ? error.message : 'Support number saved.');
  }

  async function setStaffRole(event: FormEvent) {
    event.preventDefault();
    const cleanEmail = email.trim();
    const { error } = await supabase.rpc('admin_set_role', { p_email: cleanEmail, p_role: role });
    setMessage(error ? error.message : role === 'member' ? 'Role removed.' : `${cleanEmail} is now ${words(role)}.`);
    if (!error) { setEmail(''); await load(); }
  }

  return (
    <>
      {message && <p className="alert-warn" role="status">{message}</p>}
      <section className="card">
        <h3>Switches</h3>
        {FLAGS.map(([key, text]) => (
          <label key={key} className="kv-row">
            <span>{text}</span>
            <input type="checkbox" checked={Boolean(flags[key])} onChange={() => void toggle(key)} />
          </label>
        ))}
      </section>
      <section className="card">
        <h3>Admin phone number (shown on Call Admin)</h3>
        <div className="toolbar">
          <input aria-label="Admin phone" value={phone} onChange={(e) => setPhone(e.target.value)} placeholder="+91 74788 43560" />
          <button className="btn-primary" onClick={() => void savePhone()}>Save</button>
        </div>
      </section>
      <section className="card">
        <h3>Staff</h3>
        <div className="table-wrap">
          <table>
            <thead><tr><th>Email</th><th>Role</th></tr></thead>
            <tbody>{staff.map((s) => <tr key={s.user_id}><td>{s.email}</td><td>{words(s.role)}</td></tr>)}</tbody>
          </table>
        </div>
        <form className="toolbar" onSubmit={(e) => void setStaffRole(e)}>
          <input aria-label="Email" type="email" required placeholder="person@example.com" value={email} onChange={(e) => setEmail(e.target.value)} />
          <select aria-label="Role" value={role} onChange={(e) => setRole(e.target.value as typeof role)}>
            {ROLES.map((r) => <option key={r} value={r}>{r === 'member' ? 'Remove staff role' : words(r)}</option>)}
          </select>
          <button className="btn-primary">Apply</button>
        </form>
        <p className="muted">The person must sign up first. New staff set up two-factor login on their first Admin sign-in.</p>
      </section>
    </>
  );
}
