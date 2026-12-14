import { useCallback, useEffect, useState } from 'react';
import { supabase } from './lib/supabase';

interface Request {
  id: string; request_code: string; requester_id: string; target_id: string; status: string; version: number;
  preferred_channel: string; preferred_date: string; preferred_time: string; expires_at: string;
}
interface Party {
  id: string; code: string; name: string; phone: string; availability: string;
}
interface CallLog { id: string; profile_id: string; outcome: string; summary: string; called_at: string }

const FINISHED = ['second_party_declined', 'expired', 'closed', 'cancelled', 'introduction_completed', 'marriage_confirmed'];
const words = (value: string) => value.replace(/_/g, ' ');
const NEXT: Record<string, [string, string][]> = {
  submitted: [['start', 'Start review'], ['requester_yes', 'Requester confirmed']],
  pending_admin_review: [['start', 'Start review'], ['requester_yes', 'Requester confirmed']],
  requester_contact_pending: [['requester_yes', 'Requester confirmed']],
  requester_verified: [['ask_second', 'Contacting second party']],
  waiting_for_second_party_consent: [['second_yes', 'Second party accepted'], ['second_no', 'Second party declined']],
  second_party_accepted: [['reconfirmed', 'Requester still agrees']],
  mutual_consent_confirmed: [['schedule', 'Schedule introduction']],
  introduction_scheduled: [['complete', 'Introduction completed']],
};

function Detail({ request, ownId, onDone }: { request: Request; ownId: string; onDone: () => void }) {
  const [current, setCurrent] = useState<Request>(request);
  const [parties, setParties] = useState<Party[]>([]);
  const [logs, setLogs] = useState<CallLog[]>([]);
  const [notes, setNotes] = useState('');
  const [events, setEvents] = useState<{ id: string; from_status: string | null; to_status: string; created_at: string }[]>([]);
  const [followDue, setFollowDue] = useState('');
  const [followNote, setFollowNote] = useState('');
  const [note, setNote] = useState('');
  const [when, setWhen] = useState('');
  const [outcome, setOutcome] = useState('connected');
  const [callee, setCallee] = useState(request.requester_id);
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);
  const own = current.requester_id === ownId || current.target_id === ownId;

  const loadLogs = useCallback(async () => {
    const { data } = await supabase.from('admin_call_logs').select('*').eq('request_id', current.id).order('called_at', { ascending: false });
    setLogs((data ?? []) as CallLog[]);
  }, [current.id]);

  const reloadRequest = useCallback(async () => {
    const { data, error } = await supabase.from('contact_requests').select('*').eq('id', current.id).maybeSingle();
    if (error) setMessage(error.message);
    else if (data) setCurrent(data as Request);
  }, [current.id]);

  useEffect(() => {
    let active = true;
    async function load() {
      const ids = [current.requester_id, current.target_id];
      // Access is logged before any private data is read.
      const access = await supabase.from('admin_pii_access_logs').insert(ids.map((id) => ({
        admin_id: ownId, target_user_id: id, resource: 'contact_request', reason: current.request_code,
      })));
      if (!active) return;
      if (access.error) return setMessage(access.error.message);
      const [profiles, contacts, slots, noteRow] = await Promise.all([
        supabase.from('profiles').select('id, public_code, display_name').in('id', ids),
        supabase.from('user_contacts_private').select('user_id, legal_name, phone').in('user_id', ids),
        supabase.from('user_availability').select('profile_id, days_of_week, time_from, time_to').in('profile_id', ids),
        supabase.from('contact_request_admin_notes').select('*').eq('request_id', current.id).maybeSingle(),
      ]);
      if (!active) return;
      const failed = profiles.error ?? contacts.error ?? slots.error ?? noteRow.error;
      if (failed) return setMessage(failed.message);
      setParties(ids.map((id) => {
        const p = profiles.data?.find((row) => row.id === id);
        const c = contacts.data?.find((row) => row.user_id === id);
        const a = slots.data?.find((row) => row.profile_id === id);
        return {
          id, code: p?.public_code ?? '', name: c?.legal_name ?? p?.display_name ?? '', phone: c?.phone ?? '',
          availability: a ? `${a.days_of_week.join(', ')} ${a.time_from.slice(0, 5)} to ${a.time_to.slice(0, 5)}` : 'Not set',
        };
      }));
      setNotes([noteRow.data?.requester_note && `Member: ${noteRow.data.requester_note}`, noteRow.data?.admin_internal_notes].filter(Boolean).join('\n'));
      void loadLogs();
    }
    void load();
    return () => { active = false; };
  }, [current.id, current.requester_id, current.target_id, current.request_code, ownId, loadLogs]);

  async function act(action: string) {
    if (action === 'schedule' && !when) return setMessage('Choose the introduction date and time.');
    if (action === 'close' && !note.trim()) return setMessage('Write a reason before closing.');
    if (!window.confirm(`Confirm: ${words(action)}?`)) return;
    setBusy(true);
    const { error } = await supabase.rpc('admin_request_action', {
      p_id: current.id, p_version: current.version, p_action: action,
      p_note: note.trim() || null, p_when: when ? new Date(when).toISOString() : null,
    });
    setBusy(false);
    if (error) {
      setMessage(error.message);
      await reloadRequest();
    } else {
      onDone();
    }
  }

  useEffect(() => {
    let active = true;
    void supabase.from('contact_request_events').select('id, from_status, to_status, created_at')
      .eq('request_id', current.id).order('created_at', { ascending: false })
      .then(({ data }) => { if (active) setEvents(data ?? []); });
    return () => { active = false; };
  }, [current.id, current.status]);

  async function addFollowUp() {
    if (!followDue || !followNote.trim()) return setMessage('Choose a due time and write what to follow up.');
    const { error } = await supabase.from('follow_up_tasks').insert({
      request_id: current.id, assigned_admin_id: ownId, due_at: new Date(followDue).toISOString(), note: followNote.trim(),
    });
    setMessage(error ? error.message : 'Follow-up added.');
    if (!error) { setFollowDue(''); setFollowNote(''); }
  }

  async function logCall() {
    if (!note.trim()) return setMessage('Write what was said in the note.');
    const { error } = await supabase.from('admin_call_logs').insert({
      request_id: current.id, profile_id: callee, admin_id: ownId, direction: 'outbound', outcome, summary: note.trim(),
    });
    setMessage(error ? error.message : 'Call saved.');
    if (!error) { setNote(''); void loadLogs(); }
  }

  const expired = new Date(current.expires_at) < new Date() && !FINISHED.includes(current.status);

  return (
    <>
      <div className="btn-row">
        <button className="btn-ghost" onClick={onDone}>Back to requests</button>
        <button className="btn-ghost" onClick={() => void reloadRequest()}>Refresh</button>
      </div>
      <h2>{current.request_code}</h2>
      <p>
        <span className="status-badge">{words(current.status)}</span>{' '}
        {expired && <span className="status-badge status-rejected">Expired</span>}{' '}
        Preferred: {current.preferred_date}, {current.preferred_time.slice(0, 5)}, {current.preferred_channel}
      </p>
      {message && <p className="alert-warn" role="status">{message}</p>}
      <div className="detail-grid">
        {parties.map((party, index) => (
          <section className="card" key={party.id}>
            <h3>{index === 0 ? 'Requester' : 'Second party'}: {party.code}</h3>
            <p>{party.name}<br />Available: {party.availability}</p>
            {party.phone && <a href={`tel:${party.phone}`}>{party.phone}</a>}
          </section>
        ))}
      </div>
      {notes && <section className="card"><h3>Notes</h3><p style={{ whiteSpace: 'pre-wrap' }}>{notes}</p></section>}
      {own ? <p className="alert-warn">You are part of this request. Another admin must handle it.</p> : (
        <section className="card">
          <div className="field"><label>Note<textarea value={note} onChange={(e) => setNote(e.target.value)} /></label></div>
          <div className="field"><label>Call with<select value={callee} onChange={(e) => setCallee(e.target.value)}>
            {parties.map((p) => <option key={p.id} value={p.id}>{p.code}</option>)}
          </select></label></div>
          <div className="field"><label>Call result<select value={outcome} onChange={(e) => setOutcome(e.target.value)}>
            {['connected', 'no_answer', 'busy', 'callback_requested', 'wrong_number'].map((o) => <option key={o} value={o}>{words(o)}</option>)}
          </select></label></div>
          <button className="btn-ghost" onClick={() => void logCall()}>Save call</button>
          {!FINISHED.includes(current.status) && (
            <>
              {current.status === 'mutual_consent_confirmed' && (
                <div className="field"><label>Introduction time<input type="datetime-local" value={when} onChange={(e) => setWhen(e.target.value)} /></label></div>
              )}
              <div className="btn-row">
                {(NEXT[current.status] ?? []).map(([action, text]) => (
                  <button key={action} className={action === 'second_no' ? 'btn-danger' : 'btn-approve'} disabled={busy} onClick={() => void act(action)}>{text}</button>
                ))}
                <button className="btn-warn" disabled={busy} onClick={() => void act('close')}>Close request</button>
              </div>
            </>
          )}
        </section>
      )}
      {!own && (
        <section className="card">
          <h3>Add follow-up</h3>
          <div className="field"><label>Due<input type="datetime-local" value={followDue} onChange={(e) => setFollowDue(e.target.value)} /></label></div>
          <div className="field"><label>What to do<input value={followNote} maxLength={300} onChange={(e) => setFollowNote(e.target.value)} /></label></div>
          <button className="btn-ghost" onClick={() => void addFollowUp()}>Add follow-up</button>
        </section>
      )}
      {events.length > 0 && (
        <section className="card">
          <h3>Status history</h3>
          {events.map((e) => (
            <p key={e.id}>{new Date(e.created_at).toLocaleString()}: {e.from_status ? words(e.from_status) : 'new'} to {words(e.to_status)}</p>
          ))}
        </section>
      )}
      {logs.length > 0 && (
        <section className="card">
          <h3>Call history</h3>
          {logs.map((log) => (
            <p key={log.id}>{new Date(log.called_at).toLocaleString()}: {parties.find((p) => p.id === log.profile_id)?.code}, {words(log.outcome)}. {log.summary}</p>
          ))}
        </section>
      )}
    </>
  );
}

export default function Requests({ ownId }: { ownId: string }) {
  const [rows, setRows] = useState<Request[]>([]);
  const [selected, setSelected] = useState<Request | null>(null);
  const [showAll, setShowAll] = useState(false);
  const [search, setSearch] = useState('');
  const [error, setError] = useState('');

  // Filtering happens in the database, so old finished requests never push new ones off the list.
  const load = useCallback(async () => {
    const term = search.trim().replace(/[%_,()\\]/g, '');
    let query = supabase.from('contact_requests').select('*');
    if (term) {
      query = query.ilike('request_code', `%${term}%`).order('created_at', { ascending: false }).limit(200);
    } else if (!showAll) {
      query = query.not('status', 'in', `(${FINISHED.join(',')})`).order('created_at', { ascending: true }).limit(200);
    } else {
      query = query.order('created_at', { ascending: false }).limit(200);
    }
    const { data, error: loadError } = await query;
    setError(loadError?.message ?? '');
    setRows((data ?? []) as Request[]);
  }, [showAll, search]);

  useEffect(() => { void load(); }, [load]);

  if (selected) return <Detail request={selected} ownId={ownId} onDone={() => { setSelected(null); void load(); }} />;
  return (
    <>
      <div className="toolbar">
        <input aria-label="Request code" placeholder="Search CR code" value={search} onChange={(e) => setSearch(e.target.value)} />
        <label><input type="checkbox" checked={showAll} onChange={(e) => setShowAll(e.target.checked)} /> Show finished</label>
        <button className="btn-ghost" onClick={() => void load()}>Refresh</button>
      </div>
      {error && <p className="alert-error" role="alert">{error}</p>}
      <div className="table-wrap">
        <table>
          <thead><tr><th>Code</th><th>Status</th><th>Preferred</th><th /></tr></thead>
          <tbody>
            {rows.map((r) => (
              <tr key={r.id}>
                <td>{r.request_code}</td><td>{words(r.status)}{new Date(r.expires_at) < new Date() && !FINISHED.includes(r.status) ? ' (expired)' : ''}</td>
                <td>{r.preferred_date} {r.preferred_time.slice(0, 5)}</td>
                <td><button className="btn-ghost" onClick={() => setSelected(r)}>Open</button></td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {!rows.length && <p className="muted">No requests.</p>}
    </>
  );
}
