import { useCallback, useEffect, useState, type ChangeEvent } from 'react';
import { supabase } from '../lib/supabase';

// Turns the number the member typed into the +country format Supabase Auth expects (India by default).
export function toE164(raw: string): string {
  const digits = raw.replace(/\D/g, '');
  if (digits.length === 10) return `+91${digits}`;
  if (digits.length === 11 && digits.startsWith('0')) return `+91${digits.slice(1)}`;
  return `+${digits}`;
}

export function VerifyPhone({ userId, onVerified }: { userId: string; onVerified?: () => void }) {
  const [phone, setPhone] = useState<string | null>(null);
  const [verified, setVerified] = useState(true);
  const [required, setRequired] = useState(false);
  const [sent, setSent] = useState(false);
  const [code, setCode] = useState('');
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState('');

  const load = useCallback(async () => {
    const [contact, flag] = await Promise.all([
      supabase.from('user_contacts_private').select('phone, phone_verified_at').eq('user_id', userId).maybeSingle(),
      supabase.from('feature_flags').select('enabled').eq('key', 'require_phone_otp').maybeSingle(),
    ]);
    setPhone(contact.data?.phone ?? null);
    setVerified(Boolean(contact.data?.phone_verified_at));
    setRequired(Boolean(flag.data?.enabled));
  }, [userId]);

  useEffect(() => { void load(); }, [load]);
  // During registration the phone is saved later, so look again until it appears.
  useEffect(() => {
    if (phone) return undefined;
    const timer = window.setInterval(() => { void load(); }, 10000);
    return () => window.clearInterval(timer);
  }, [phone, load]);

  async function send() {
    if (!phone) return;
    setBusy(true);
    setMessage('');
    const { error } = await supabase.auth.updateUser({ phone: toE164(phone) });
    setBusy(false);
    if (error) {
      setMessage(/provider|sms|phone.*(disabled|not enabled)/i.test(error.message)
        ? 'Phone verification is not switched on yet. Please try later or call Admin.'
        : error.message);
      return;
    }
    setSent(true);
    setMessage(`We sent a 6-digit code to ${toE164(phone)}.`);
  }

  async function check() {
    if (!phone) return;
    setBusy(true);
    const { error } = await supabase.auth.verifyOtp({ phone: toE164(phone), token: code.trim(), type: 'phone_change' });
    if (error) { setBusy(false); return setMessage(error.message); }
    const { data, error: syncError } = await supabase.rpc('sync_my_phone_verification');
    setBusy(false);
    if (syncError || !data) return setMessage(syncError?.message ?? 'The verified number does not match your profile number.');
    setMessage('Phone number verified.');
    setVerified(true);
    onVerified?.();
  }

  if (!phone || verified) return null;
  return (
    <section className="card">
      <h3>Verify your phone number</h3>
      <p className="muted">
        {required ? 'You must verify your phone before your profile can be reviewed. ' : 'A verified phone helps Admin trust your profile. '}
        Number: <strong>{phone}</strong>. To change it, edit your profile.
      </p>
      {message && <p className="trust-notice">{message}</p>}
      {sent ? (
        <>
          <div className="field"><label>Code<input inputMode="numeric" autoComplete="one-time-code" maxLength={6} value={code}
            onChange={(e) => setCode(e.target.value.replace(/\D/g, ''))} /></label></div>
          <div className="btn-row">
            <button type="button" className="btn-primary" disabled={busy || code.length !== 6} onClick={() => void check()}>Verify</button>
            <button type="button" className="btn-link" disabled={busy} onClick={() => void send()}>Send again</button>
          </div>
        </>
      ) : <button type="button" className="btn-primary" disabled={busy} onClick={() => void send()}>Send code</button>}
    </section>
  );
}

const DOCUMENTS = [
  ['aadhaar_masked', 'Masked Aadhaar (only last 4 digits visible)'], ['pan', 'PAN card'], ['voter_id', 'Voter ID'],
  ['passport', 'Passport'], ['driving_licence', 'Driving licence'],
] as const;

interface Kyc { status: string; document_type: string | null; decision_reason: string | null; created_at: string }

// Images are re-encoded so camera and location data are removed. PDFs are sent as they are.
async function cleanDocument(file: File): Promise<{ blob: Blob; ext: string; type: string }> {
  if (file.type === 'application/pdf') return { blob: file, ext: 'pdf', type: file.type };
  if (!file.type.startsWith('image/')) throw new Error('Choose a photo or a PDF of your ID.');
  const bitmap = await createImageBitmap(file);
  const scale = Math.min(1, 2000 / Math.max(bitmap.width, bitmap.height));
  const canvas = document.createElement('canvas');
  canvas.width = Math.round(bitmap.width * scale);
  canvas.height = Math.round(bitmap.height * scale);
  canvas.getContext('2d')!.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
  bitmap.close();
  const blob = await new Promise<Blob>((resolve, reject) =>
    canvas.toBlob((b) => (b ? resolve(b) : reject(new Error('Could not process the image.'))), 'image/jpeg', 0.9));
  return { blob, ext: 'jpg', type: 'image/jpeg' };
}

export function IdVerification({ userId }: { userId: string }) {
  const [latest, setLatest] = useState<Kyc | null>(null);
  const [docType, setDocType] = useState<string>('aadhaar_masked');
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState('');

  const load = useCallback(async () => {
    const { data } = await supabase.from('kyc_verifications').select('status, document_type, decision_reason, created_at')
      .eq('user_id', userId).order('created_at', { ascending: false }).limit(1).maybeSingle();
    setLatest(data as Kyc | null);
  }, [userId]);

  useEffect(() => { void load(); }, [load]);

  async function upload(event: ChangeEvent<HTMLInputElement>) {
    const file = event.target.files?.[0];
    event.target.value = '';
    if (!file) return;
    if (file.size > 10 * 1024 * 1024) return setMessage('This file is too large. Choose one under 10 MB.');
    setBusy(true);
    setMessage('');
    try {
      const { blob, ext, type } = await cleanDocument(file);
      if (blob.size > 5 * 1024 * 1024) throw new Error('This file is too large after processing. Choose a smaller one.');
      const path = `${userId}/${crypto.randomUUID()}.${ext}`;
      const stored = await supabase.storage.from('kyc-documents').upload(path, blob, { contentType: type, upsert: false });
      if (stored.error) throw stored.error;
      const { error } = await supabase.rpc('submit_kyc', { p_document_type: docType, p_path: path });
      if (error) {
        await supabase.storage.from('kyc-documents').remove([path]);
        throw error;
      }
      setMessage('ID sent. Admin will check it and then delete the file.');
      await load();
    } catch (error) {
      setMessage(error instanceof Error ? error.message : 'Upload failed.');
    } finally {
      setBusy(false);
    }
  }

  const canSubmit = !latest || latest.status === 'rejected';
  return (
    <section className="card">
      <h3>ID verification</h3>
      <p className="muted">Optional. A verified ID shows an "ID verified" mark on your profile. We delete the file after checking it and keep only the result.</p>
      {latest && (
        <p><span className="badge">{latest.status === 'verified' ? 'ID verified' : latest.status === 'pending' ? 'Being checked' : 'Not accepted'}</span>
          {latest.status === 'rejected' && latest.decision_reason && <> {latest.decision_reason}</>}</p>
      )}
      {message && <p className="trust-notice">{message}</p>}
      {canSubmit && (
        <>
          <div className="field"><label>Document<select value={docType} onChange={(e) => setDocType(e.target.value)}>
            {DOCUMENTS.map(([value, text]) => <option key={value} value={value}>{text}</option>)}
          </select></label></div>
          <p className="muted">For Aadhaar, use the masked copy from the UIDAI website. Never send your full Aadhaar number.</p>
          <label className="btn-secondary">
            {busy ? 'Uploading...' : 'Upload ID'}
            <input type="file" accept="image/jpeg,image/png,image/webp,application/pdf" hidden disabled={busy} onChange={(e) => void upload(e)} />
          </label>
        </>
      )}
    </section>
  );
}
