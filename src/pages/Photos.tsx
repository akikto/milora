import { useCallback, useEffect, useState, type ChangeEvent, type FormEvent } from 'react';
import { supabase } from '../lib/supabase';
import { friendlyError } from '../lib/errors';

const BUCKET = 'profile-photos';
const MAX_SIDE = 1080;
const words = (value: string) => value.replace(/_/g, ' ');

async function signedUrls(paths: string[], seconds: number): Promise<Record<string, string>> {
  if (!paths.length) return {};
  const { data, error } = await supabase.storage.from(BUCKET).createSignedUrls(paths, seconds);
  if (error) throw error;
  return Object.fromEntries((data ?? []).filter((d) => d.signedUrl && d.path).map((d) => [d.path as string, d.signedUrl as string]));
}

// Re-encodes the image as JPEG (removes location and camera data) and builds a 64-bit average hash
// used by the database to block the same photo being used on two accounts.
async function preparePhoto(file: File): Promise<{ blob: Blob; hash: string }> {
  if (!file.type.startsWith('image/')) throw new Error('Choose an image file.');
  if (file.size > 15 * 1024 * 1024) throw new Error('This image is too large. Choose one under 15 MB.');
  const bitmap = await createImageBitmap(file);
  const scale = Math.min(1, MAX_SIDE / Math.max(bitmap.width, bitmap.height));
  const canvas = document.createElement('canvas');
  canvas.width = Math.round(bitmap.width * scale);
  canvas.height = Math.round(bitmap.height * scale);
  const ctx = canvas.getContext('2d');
  if (!ctx) throw new Error('Could not process the image.');
  ctx.drawImage(bitmap, 0, 0, canvas.width, canvas.height);

  const tiny = document.createElement('canvas');
  tiny.width = 8; tiny.height = 8;
  const tctx = tiny.getContext('2d');
  if (!tctx) throw new Error('Could not process the image.');
  tctx.drawImage(bitmap, 0, 0, 8, 8);
  const px = tctx.getImageData(0, 0, 8, 8).data;
  const gray: number[] = [];
  for (let i = 0; i < px.length; i += 4) gray.push(0.299 * px[i] + 0.587 * px[i + 1] + 0.114 * px[i + 2]);
  const mean = gray.reduce((a, b) => a + b, 0) / gray.length;
  let hash = '';
  for (let i = 0; i < 64; i += 4) {
    hash += (((gray[i] > mean ? 8 : 0) | (gray[i + 1] > mean ? 4 : 0) | (gray[i + 2] > mean ? 2 : 0) | (gray[i + 3] > mean ? 1 : 0))).toString(16);
  }
  bitmap.close();
  const blob = await new Promise<Blob>((resolve, reject) =>
    canvas.toBlob((b) => (b ? resolve(b) : reject(new Error('Could not process the image.'))), 'image/jpeg', 0.85));
  return { blob, hash };
}

// The watermark names the viewer, so a screenshot shared outside the app shows who leaked it.
function Photo({ src, alt, watermark }: { src?: string; alt: string; watermark?: string }) {
  if (!src) return <div className="photo photo-empty">Loading</div>;
  const img = <img className="photo" src={src} alt={alt} draggable={false} onContextMenu={(e) => e.preventDefault()} />;
  if (!watermark) return img;
  return (
    <div className="photo-wrap">
      {img}
      <div className="photo-mark" aria-hidden="true">{Array.from({ length: 6 }, (_, i) => <span key={i}>{watermark}</span>)}</div>
    </div>
  );
}

interface OwnPhoto { id: string; storage_path: string; is_primary: boolean; review_status: string; review_reason: string | null }

export function MyPhotos({ userId }: { userId: string }) {
  const [photos, setPhotos] = useState<OwnPhoto[]>([]);
  const [urls, setUrls] = useState<Record<string, string>>({});
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);

  const load = useCallback(async () => {
    const { data, error } = await supabase.from('profile_photos')
      .select('id, storage_path, is_primary, review_status, review_reason')
      .eq('profile_id', userId).is('deleted_at', null).order('created_at');
    if (error) return setMessage(friendlyError(error.message));
    const rows = (data ?? []) as OwnPhoto[];
    setPhotos(rows);
    try {
      setUrls(await signedUrls(rows.map((p) => p.storage_path), 300));
    } catch (err) {
      setMessage(err instanceof Error ? friendlyError(err.message) : 'Could not load your photos.');
    }
  }, [userId]);

  useEffect(() => { void load(); }, [load]);

  async function upload(event: ChangeEvent<HTMLInputElement>) {
    const file = event.target.files?.[0];
    event.target.value = '';
    if (!file) return;
    setBusy(true);
    setMessage('');
    try {
      const { blob, hash } = await preparePhoto(file);
      const path = `${userId}/${crypto.randomUUID()}.jpg`;
      const stored = await supabase.storage.from(BUCKET).upload(path, blob, { contentType: 'image/jpeg', upsert: false });
      if (stored.error) throw stored.error;
      const { error } = await supabase.from('profile_photos').insert({ profile_id: userId, storage_path: path, perceptual_hash: hash });
      if (error) {
        await supabase.storage.from(BUCKET).remove([path]);
        throw error;
      }
      setMessage('Photo uploaded. Admin will review it before anyone else can see it.');
      await load();
    } catch (error) {
      setMessage(error instanceof Error ? friendlyError(error.message) : 'Upload failed.');
    } finally {
      setBusy(false);
    }
  }

  async function remove(photo: OwnPhoto) {
    if (!window.confirm('Delete this photo?')) return;
    const { data, error } = await supabase.rpc('delete_my_photo', { p_photo: photo.id });
    if (error) return setMessage(friendlyError(error.message));
    await supabase.storage.from(BUCKET).remove([data as string]);
    await load();
  }

  async function makePrimary(photo: OwnPhoto) {
    const { error } = await supabase.rpc('set_primary_photo', { p_photo: photo.id });
    if (error) setMessage(friendlyError(error.message));
    else await load();
  }

  return (
    <section className="card">
      <h3>My photos</h3>
      <p className="muted">Photos stay hidden. A member sees them only after you agree and Admin allows it. You can stop access at any time.</p>
      {message && <p className="trust-notice">{message}</p>}
      <div className="photo-grid">
        {photos.map((photo) => (
          <figure key={photo.id} className="photo-item">
            <Photo src={urls[photo.storage_path]} alt="Your photo" />
            <figcaption>
              <span className="badge">{photo.is_primary ? 'Main · ' : ''}{words(photo.review_status)}</span>
              {photo.review_status === 'rejected' && photo.review_reason && <small className="muted">{photo.review_reason}</small>}
              <span className="btn-row">
                {!photo.is_primary && <button type="button" className="btn-link" onClick={() => void makePrimary(photo)}>Make main</button>}
                <button type="button" className="btn-link" onClick={() => void remove(photo)}>Delete</button>
              </span>
            </figcaption>
          </figure>
        ))}
      </div>
      {photos.length < 6 && (
        <label className="btn-secondary">
          {busy ? 'Uploading...' : 'Add photo'}
          <input type="file" accept="image/jpeg,image/png,image/webp" hidden disabled={busy} onChange={(e) => void upload(e)} />
        </label>
      )}
    </section>
  );
}

interface PhotoRequest { grant_id: string; viewer_code: string; viewer_name: string; state: string; expires_at: string }

export function PhotoRequests() {
  const [rows, setRows] = useState<PhotoRequest[]>([]);
  const [message, setMessage] = useState('');

  const load = useCallback(async () => {
    const { data, error } = await supabase.rpc('my_photo_requests');
    if (error) setMessage(friendlyError(error.message));
    setRows((data ?? []) as PhotoRequest[]);
  }, []);

  useEffect(() => { void load(); }, [load]);

  async function respond(row: PhotoRequest, accept: boolean) {
    if (!accept && !window.confirm(row.state === 'active' ? 'Stop this member seeing your photos?' : 'Decline this photo request?')) return;
    const { error } = await supabase.rpc('respond_photo_request', { p_grant: row.grant_id, p_accept: accept });
    setMessage(error ? friendlyError(error.message) : accept ? 'You agreed. Admin will confirm.' : 'Done.');
    await load();
  }

  if (!rows.length && !message) return null;
  return (
    <section className="card">
      <h3>Requests to see your photos</h3>
      {message && <p className="trust-notice">{message}</p>}
      {rows.map((row) => (
        <div className="summary-row" key={row.grant_id}>
          <span><strong>{row.viewer_code}</strong> {row.viewer_name}<br />
            <span className="muted">{row.state === 'active' ? `Can see until ${new Date(row.expires_at).toLocaleDateString()}` : words(row.state)}</span></span>
          <span className="btn-row">
            {row.state === 'waiting_for_you' && <button type="button" className="btn-primary" onClick={() => void respond(row, true)}>Agree</button>}
            <button type="button" className="btn-secondary" onClick={() => void respond(row, false)}>{row.state === 'active' ? 'Stop access' : 'Decline'}</button>
          </span>
        </div>
      ))}
    </section>
  );
}

export function ProfilePhotos({ ownerId, hasPhoto, userId, viewerCode }: { ownerId: string; hasPhoto: boolean; userId: string; viewerCode: string }) {
  const [urls, setUrls] = useState<string[]>([]);
  const [state, setState] = useState<'loading' | 'none' | 'asked' | 'agreed' | 'shown'>('loading');
  const [message, setMessage] = useState('');

  const load = useCallback(async () => {
    if (!hasPhoto) return setState('none');
    setMessage('');
    const { data, error } = await supabase.rpc('granted_photos', { p_owner: ownerId });
    if (error) { setMessage(friendlyError(error.message)); return setState('none'); }
    const rows = (data ?? []) as { storage_path: string }[];
    if (rows.length) {
      try {
        const map = await signedUrls(rows.map((r) => r.storage_path), 60);
        const resolved = rows.map((r) => map[r.storage_path]).filter(Boolean);
        if (!resolved.length) throw new Error('Could not load photos.');
        setUrls(resolved);
        return setState('shown');
      } catch (err) {
        setMessage(err instanceof Error ? friendlyError(err.message) : 'Could not load photos.');
        return setState('none');
      }
    }
    const grant = await supabase.from('photo_access_grants').select('owner_consented_at')
      .eq('photo_owner_id', ownerId).eq('viewer_id', userId).is('revoked_at', null)
      .gt('expires_at', new Date().toISOString()).order('created_at', { ascending: false }).limit(1).maybeSingle();
    setState(grant.data ? (grant.data.owner_consented_at ? 'agreed' : 'asked') : 'none');
  }, [ownerId, hasPhoto, userId]);

  useEffect(() => { void load(); }, [load]);

  async function ask() {
    const { error } = await supabase.rpc('request_photo_access', { p_owner: ownerId });
    setMessage(error ? friendlyError(error.message) : 'Request sent. The member and Admin must both agree.');
    await load();
  }

  if (!hasPhoto) return <p className="muted">No approved photo yet.</p>;
  if (state === 'shown') {
    return (
      <div className="photo-grid">
        {urls.map((url, i) => <figure key={url} className="photo-item"><Photo src={url} alt={`Photo ${i + 1}`}
          watermark={`MiLora · seen by ${viewerCode} · ${new Date().toISOString().slice(0, 16).replace('T', ' ')} UTC`} /></figure>)}
      </div>
    );
  }
  return (
    <div>
      {message && <p className="trust-notice">{message}</p>}
      {state === 'none' && <button type="button" className="btn-secondary" onClick={() => void ask()}>Ask to see photos</button>}
      {state === 'asked' && <p className="muted">Photo request sent. Waiting for the member to agree.</p>}
      {state === 'agreed' && <p className="muted">The member agreed. Waiting for Admin to allow access.</p>}
    </div>
  );
}

const REPORT_REASONS = [
  ['dowry_demand', 'Dowry demand'], ['harassment', 'Harassment'], ['fraud', 'Fraud or asking for money'],
  ['fake_profile', 'Fake profile'], ['caste_abuse', 'Caste abuse'], ['underage_concern', 'May be under age'], ['other', 'Something else'],
] as const;

export function SafetyActions({ targetId, userId, onBlocked }: { targetId: string; userId: string; onBlocked: () => void }) {
  const [reporting, setReporting] = useState(false);
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);

  async function block() {
    if (!window.confirm('Block this profile? You will not see each other, and any photo access ends.')) return;
    const { error } = await supabase.from('blocks').insert({ blocker_id: userId, blocked_id: targetId });
    if (error) return setMessage(friendlyError(error.message));
    onBlocked();
  }

  async function report(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (busy) return;
    const form = new FormData(event.currentTarget);
    setBusy(true);
    const { error } = await supabase.from('reports').insert({
      reporter_id: userId, reported_id: targetId, category: form.get('category'), details: String(form.get('details') ?? '').trim(),
    });
    setBusy(false);
    setMessage(error ? friendlyError(error.message) : 'Report sent. Admin will look into it. The member is not told who reported.');
    if (!error) setReporting(false);
  }

  return (
    <section className="card">
      {message && <p className="trust-notice">{message}</p>}
      {reporting ? (
        <form onSubmit={report}>
          <h3>Report this profile</h3>
          <div className="field"><label>Reason<select name="category">
            {REPORT_REASONS.map(([value, text]) => <option key={value} value={value}>{text}</option>)}
          </select></label></div>
          <div className="field"><label>What happened<textarea name="details" minLength={10} maxLength={1000} required /></label></div>
          <div className="btn-row">
            <button className="btn-primary" disabled={busy}>{busy ? 'Sending...' : 'Send report'}</button>
            <button type="button" className="btn-secondary" onClick={() => setReporting(false)}>Cancel</button>
          </div>
        </form>
      ) : (
        <div className="btn-row">
          <button type="button" className="btn-link" onClick={() => setReporting(true)}>Report</button>
          <button type="button" className="btn-link" onClick={() => void block()}>Block</button>
        </div>
      )}
    </section>
  );
}

interface Blocked { profile_id: string; public_code: string; display_name: string }

export function AccountActions({ userId, onStatusUpdated }: { userId: string; onStatusUpdated?: () => void }) {
  const [blocked, setBlocked] = useState<Blocked[]>([]);
  const [message, setMessage] = useState('');

  const load = useCallback(async () => {
    const { data } = await supabase.rpc('my_blocked_profiles');
    setBlocked((data ?? []) as Blocked[]);
  }, []);

  useEffect(() => { void load(); }, [load]);

  async function unblock(id: string) {
    const { error } = await supabase.from('blocks').delete().eq('blocker_id', userId).eq('blocked_id', id);
    setMessage(error ? friendlyError(error.message) : 'Unblocked.');
    await load();
  }

  async function setStatus(status: 'paused' | 'deletion_requested') {
    if (status === 'paused' && !window.confirm('Pause your profile? Others will not see you until you resume.')) return;
    if (status === 'deletion_requested' && window.prompt('This asks Admin to delete your account. Type DELETE to confirm.') !== 'DELETE') return;
    const { error } = await supabase.from('profiles').update({ status }).eq('id', userId);
    if (error) setMessage(friendlyError(error.message));
    else if (onStatusUpdated) onStatusUpdated();
    else window.location.reload();
  }

  return (
    <section className="card">
      <h3>Privacy and account</h3>
      {message && <p className="trust-notice">{message}</p>}
      <h4>Blocked profiles</h4>
      {blocked.length ? blocked.map((b) => (
        <div className="summary-row" key={b.profile_id}>
          <span><strong>{b.public_code}</strong> {b.display_name}</span>
          <button type="button" className="btn-link" onClick={() => void unblock(b.profile_id)}>Unblock</button>
        </div>
      )) : <p className="muted">You have not blocked anyone.</p>}
      <div className="btn-row">
        <button type="button" className="btn-secondary" onClick={() => void setStatus('paused')}>Pause my profile</button>
        <button type="button" className="btn-link" onClick={() => void setStatus('deletion_requested')}>Delete my account</button>
      </div>
    </section>
  );
}
