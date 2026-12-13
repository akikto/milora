import { useCallback, useEffect, useState } from 'react';
import { supabase } from './lib/supabase';

const words = (value: string) => value.replace(/_/g, ' ');

async function codesFor(ids: string[]): Promise<Record<string, string>> {
  const unique = [...new Set(ids)];
  if (!unique.length) return {};
  const { data } = await supabase.from('profiles').select('id, public_code').in('id', unique);
  return Object.fromEntries((data ?? []).map((p) => [p.id as string, p.public_code as string]));
}

interface PendingPhoto { id: string; profile_id: string; storage_path: string; created_at: string }

export function PhotoReview({ ownId }: { ownId: string }) {
  const [rows, setRows] = useState<PendingPhoto[]>([]);
  const [urls, setUrls] = useState<Record<string, string>>({});
  const [codes, setCodes] = useState<Record<string, string>>({});
  const [reason, setReason] = useState<Record<string, string>>({});
  const [message, setMessage] = useState('');

  const load = useCallback(async () => {
    const { data, error } = await supabase.from('profile_photos').select('id, profile_id, storage_path, created_at')
      .eq('review_status', 'pending').is('deleted_at', null).order('created_at').limit(50);
    if (error) return setMessage(error.message);
    const list = (data ?? []) as PendingPhoto[];
    setRows(list);
    setCodes(await codesFor(list.map((r) => r.profile_id)));
    if (list.length) {
      const signed = await supabase.storage.from('profile-photos').createSignedUrls(list.map((r) => r.storage_path), 120);
      if (signed.error) setMessage(signed.error.message);
      setUrls(Object.fromEntries((signed.data ?? []).filter((s) => s.path && s.signedUrl).map((s) => [s.path as string, s.signedUrl as string])));
    }
  }, []);

  useEffect(() => { void load(); }, [load]);

  async function decide(photo: PendingPhoto, decision: 'approved' | 'rejected') {
    const { error } = await supabase.rpc('admin_review_photo', { p_photo: photo.id, p_decision: decision, p_reason: reason[photo.id] ?? null });
    setMessage(error ? error.message : `Photo ${decision}.`);
    if (!error) await load();
  }

  return (
    <>
      <p className="muted">Approve only clear photos of the member. Reject group photos, photos with phone numbers or other contact details, and photos that are not of the member.</p>
      {message && <p className="alert-warn" role="status">{message}</p>}
      {!rows.length && <p className="muted">No photos waiting.</p>}
      <div className="photo-queue">
        {rows.map((photo) => (
          <section className="card" key={photo.id}>
            {urls[photo.storage_path] ? <img className="review-photo" src={urls[photo.storage_path]} alt={`Photo from ${codes[photo.profile_id] ?? 'member'}`} /> : <p className="muted">Loading photo</p>}
            <p><strong>{codes[photo.profile_id]}</strong> · {new Date(photo.created_at).toLocaleString()}</p>
            {photo.profile_id === ownId ? <p className="alert-warn">Your own photo. Another admin must review it.</p> : (
              <>
                <div className="field"><label>Reason if rejected<input value={reason[photo.id] ?? ''} onChange={(e) => setReason({ ...reason, [photo.id]: e.target.value })} /></label></div>
                <div className="btn-row">
                  <button className="btn-approve" onClick={() => void decide(photo, 'approved')}>Approve</button>
                  <button className="btn-danger" onClick={() => void decide(photo, 'rejected')}>Reject</button>
                </div>
              </>
            )}
          </section>
        ))}
      </div>
    </>
  );
}

interface Grant { id: string; photo_owner_id: string; viewer_id: string; owner_consented_at: string | null; admin_granted_at: string | null; expires_at: string; created_at: string }

export function PhotoAccess({ ownId }: { ownId: string }) {
  const [rows, setRows] = useState<Grant[]>([]);
  const [codes, setCodes] = useState<Record<string, string>>({});
  const [days, setDays] = useState('30');
  const [message, setMessage] = useState('');

  const load = useCallback(async () => {
    const { data, error } = await supabase.from('photo_access_grants').select('*')
      .is('revoked_at', null).gt('expires_at', new Date().toISOString()).order('created_at', { ascending: false }).limit(100);
    if (error) return setMessage(error.message);
    const list = (data ?? []) as Grant[];
    setRows(list);
    setCodes(await codesFor(list.flatMap((g) => [g.photo_owner_id, g.viewer_id])));
  }, []);

  useEffect(() => { void load(); }, [load]);

  async function act(grant: Grant, action: 'grant' | 'revoke') {
    const d = Number(days);
    if (action === 'grant' && (!Number.isInteger(d) || d < 1 || d > 90)) {
      return setMessage('Enter a whole number of days between 1 and 90.');
    }
    if (action === 'revoke' && !window.confirm('Stop this photo access now?')) return;
    const { error } = await supabase.rpc('admin_photo_grant', { p_grant: grant.id, p_action: action, p_days: action === 'grant' ? d : 1 });
    setMessage(error ? error.message : action === 'grant' ? 'Access allowed.' : 'Access stopped.');
    if (!error) await load();
  }

  const state = (g: Grant) => (!g.owner_consented_at ? 'Waiting for owner' : !g.admin_granted_at ? 'Owner agreed, needs Admin' : `Active until ${new Date(g.expires_at).toLocaleDateString()}`);
  return (
    <>
      <div className="toolbar">
        <div className="field"><label>Days to allow<input type="number" min={1} max={90} value={days} onChange={(e) => setDays(e.target.value)} /></label></div>
      </div>
      {message && <p className="alert-warn" role="status">{message}</p>}
      <div className="table-wrap">
        <table>
          <thead><tr><th>Photo owner</th><th>Wants to see</th><th>State</th><th /></tr></thead>
          <tbody>
            {rows.map((g) => {
              const own = ownId === g.photo_owner_id || ownId === g.viewer_id;
              return (
                <tr key={g.id}>
                  <td>{codes[g.photo_owner_id]}</td><td>{codes[g.viewer_id]}</td><td>{state(g)}</td>
                  <td>{own ? <span className="self-tag">You</span> : (
                    <span className="btn-row">
                      {g.owner_consented_at && !g.admin_granted_at && <button className="btn-approve" onClick={() => void act(g, 'grant')}>Allow</button>}
                      <button className="btn-ghost" onClick={() => void act(g, 'revoke')}>Stop</button>
                    </span>
                  )}</td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
      {!rows.length && <p className="muted">No open photo requests.</p>}
    </>
  );
}

interface Report { id: string; reporter_id: string; reported_id: string; category: string; details: string; status: string; created_at: string }

export function Reports({ ownId, onOpenProfile }: { ownId: string; onOpenProfile: (id: string) => void }) {
  const [rows, setRows] = useState<Report[]>([]);
  const [codes, setCodes] = useState<Record<string, string>>({});
  const [note, setNote] = useState<Record<string, string>>({});
  const [showClosed, setShowClosed] = useState(false);
  const [message, setMessage] = useState('');

  const load = useCallback(async () => {
    const { data, error } = await supabase.from('reports').select('*')
      .in('status', showClosed ? ['resolved', 'dismissed'] : ['open', 'reviewing'])
      .order('created_at', { ascending: !showClosed }).limit(100);
    if (error) return setMessage(error.message);
    const list = (data ?? []) as Report[];
    setRows(list);
    setCodes(await codesFor(list.flatMap((r) => [r.reporter_id, r.reported_id])));
  }, [showClosed]);

  useEffect(() => { void load(); }, [load]);

  async function act(report: Report, status: 'reviewing' | 'resolved' | 'dismissed') {
    const { error } = await supabase.rpc('admin_resolve_report', { p_report: report.id, p_status: status, p_note: note[report.id] ?? null });
    setMessage(error ? error.message : `Report marked ${status}.`);
    if (!error) await load();
  }

  return (
    <>
      <div className="toolbar">
        <button className={showClosed ? 'btn-ghost' : 'btn-primary'} onClick={() => setShowClosed(false)}>Open</button>
        <button className={showClosed ? 'btn-primary' : 'btn-ghost'} onClick={() => setShowClosed(true)}>Closed</button>
      </div>
      {message && <p className="alert-warn" role="status">{message}</p>}
      {!rows.length && <p className="muted">No reports here.</p>}
      {rows.map((report) => {
        const own = ownId === report.reporter_id || ownId === report.reported_id;
        return (
          <section className="card" key={report.id}>
            <p><span className={report.category === 'underage_concern' ? 'status-badge status-rejected' : 'status-badge'}>{words(report.category)}</span>{' '}
              {words(report.status)} · {new Date(report.created_at).toLocaleString()}</p>
            <p><strong>{codes[report.reported_id]}</strong> reported by {codes[report.reporter_id]}</p>
            <p style={{ whiteSpace: 'pre-wrap' }}>{report.details}</p>
            <div className="btn-row"><button className="btn-ghost" onClick={() => onOpenProfile(report.reported_id)}>Open reported profile</button></div>
            {!showClosed && (own ? <p className="alert-warn">You are part of this report. Another admin must handle it.</p> : (
              <>
                <div className="field"><label>What was done<textarea value={note[report.id] ?? ''} onChange={(e) => setNote({ ...note, [report.id]: e.target.value })} /></label></div>
                <div className="btn-row">
                  {report.status === 'open' && <button className="btn-ghost" onClick={() => void act(report, 'reviewing')}>Start review</button>}
                  <button className="btn-approve" onClick={() => void act(report, 'resolved')}>Resolved</button>
                  <button className="btn-warn" onClick={() => void act(report, 'dismissed')}>Dismiss</button>
                </div>
              </>
            ))}
          </section>
        );
      })}
    </>
  );
}

interface Ticket {
  id: string; ticket_code: string; user_id: string | null; category: string; subject: string; description: string;
  status: string; assigned_to: string | null; sla_due_at: string; resolution_note: string | null; created_at: string;
}

export function Grievances({ ownId }: { ownId: string }) {
  const [rows, setRows] = useState<Ticket[]>([]);
  const [codes, setCodes] = useState<Record<string, string>>({});
  const [note, setNote] = useState<Record<string, string>>({});
  const [showClosed, setShowClosed] = useState(false);
  const [message, setMessage] = useState('');

  const load = useCallback(async () => {
    const { data, error } = await supabase.from('grievance_tickets').select('*')
      .in('status', showClosed ? ['resolved', 'closed'] : ['open', 'in_progress'])
      .order(showClosed ? 'updated_at' : 'sla_due_at', { ascending: !showClosed }).limit(100);
    if (error) return setMessage(error.message);
    const list = (data ?? []) as Ticket[];
    setRows(list);
    setCodes(await codesFor(list.map((t) => t.user_id).filter((id): id is string => Boolean(id))));
  }, [showClosed]);

  useEffect(() => { void load(); }, [load]);

  async function act(ticket: Ticket, status: 'in_progress' | 'resolved' | 'closed') {
    const { error } = await supabase.rpc('admin_update_grievance', { p_id: ticket.id, p_status: status, p_note: note[ticket.id] ?? null });
    setMessage(error ? error.message : `Ticket ${ticket.ticket_code} marked ${words(status)}.`);
    if (!error) await load();
  }

  const now = Date.now();
  return (
    <>
      <div className="toolbar">
        <button className={showClosed ? 'btn-ghost' : 'btn-primary'} onClick={() => setShowClosed(false)}>Open</button>
        <button className={showClosed ? 'btn-primary' : 'btn-ghost'} onClick={() => setShowClosed(true)}>Closed</button>
      </div>
      {message && <p className="alert-warn" role="status">{message}</p>}
      {!rows.length && <p className="muted">No tickets here.</p>}
      {rows.map((t) => {
        const late = !showClosed && new Date(t.sla_due_at).getTime() < now;
        const own = t.user_id === ownId;
        return (
          <section className="card" key={t.id}>
            <p><strong>{t.ticket_code}</strong> <span className="status-badge">{words(t.category)}</span>{' '}
              <span className={late ? 'status-badge status-rejected' : 'status-badge'}>{late ? 'Past due' : words(t.status)}</span><br />
              From {t.user_id ? codes[t.user_id] ?? 'member without profile' : 'unknown'} · {new Date(t.created_at).toLocaleString()} ·
              {' '}reply due {new Date(t.sla_due_at).toLocaleString()}{t.assigned_to === ownId ? ' · yours' : ''}</p>
            <h3>{t.subject}</h3>
            <p style={{ whiteSpace: 'pre-wrap' }}>{t.description}</p>
            {t.resolution_note && <p className="muted">Reply: {t.resolution_note}</p>}
            {!showClosed && (own ? <p className="alert-warn">This is your own ticket. Another admin must handle it.</p> : (
              <>
                <div className="field"><label>Reply to the member<textarea value={note[t.id] ?? ''} onChange={(e) => setNote({ ...note, [t.id]: e.target.value })} /></label></div>
                <div className="btn-row">
                  {t.status === 'open' && <button className="btn-ghost" onClick={() => void act(t, 'in_progress')}>Start work</button>}
                  <button className="btn-approve" onClick={() => void act(t, 'resolved')}>Resolved</button>
                  <button className="btn-warn" onClick={() => void act(t, 'closed')}>Close</button>
                </div>
              </>
            ))}
          </section>
        );
      })}
    </>
  );
}
