import { useCallback, useEffect, useState, type FormEvent, type ReactNode } from 'react';
import LegalLink from './Legal';
import { supabase } from '../lib/supabase';
import { AccountActions, MyPhotos, PhotoRequests, ProfilePhotos, SafetyActions } from './Photos';
import HelpTickets from './Help';
import { IdVerification } from './Verify';

interface Card {
  id: string; public_code: string; display_name: string; age_years: number; state: string; district: string; city_town: string;
  height_cm: number | null; occupation: string | null; highest_qualification: string | null;
  marital_status: string | null; mother_tongue: string | null; family_type: string | null; has_approved_photo: boolean; kyc_verified: boolean;
}
interface Request {
  id: string; request_code: string; target_id: string; status: string; preferred_channel: string;
  preferred_date: string; preferred_time: string; expires_at: string;
}

const TABS = ['Discover', 'Shortlist', 'Requests', 'My profile'] as const;
const CLOSED = ['second_party_declined', 'expired', 'closed', 'cancelled', 'introduction_completed', 'marriage_confirmed'];
const PAGE_SIZE = 20;
const EMPTY_FILTERS = { state: '', district: '', minAge: '', maxAge: '', minHeight: '', maxHeight: '', marital: '', education: '', occupation: '', tongue: '', pin: '' };
const words = (value: string) => value.replace(/_/g, ' ');

export default function Member({ userId, children }: { userId: string; children: ReactNode }) {
  const [tab, setTab] = useState<(typeof TABS)[number]>('Discover');
  const [cards, setCards] = useState<Card[]>([]);
  const [results, setResults] = useState<Card[]>([]);
  const [total, setTotal] = useState(0);
  const [searching, setSearching] = useState(false);
  const [filters, setFilters] = useState(EMPTY_FILTERS);
  const [saved, setSaved] = useState<string[]>([]);
  const [myCode, setMyCode] = useState('');
  const [requests, setRequests] = useState<Request[]>([]);
  const [open, setOpen] = useState<Card | null>(null);
  const setFilter = (key: keyof typeof EMPTY_FILTERS, value: string) => setFilters((old) => ({ ...old, [key]: value }));
  const [phone, setPhone] = useState<string | null>(null);
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);
  const [loading, setLoading] = useState(true);

  const load = useCallback(async () => {
    const [shortlist, mine, setting] = await Promise.all([
      supabase.from('shortlists').select('target_id').eq('owner_id', userId),
      supabase.from('contact_requests').select('*').eq('requester_id', userId).order('created_at', { ascending: false }),
      supabase.from('app_settings').select('value').eq('key', 'support_phone').maybeSingle(),
    ]);
    const failed = shortlist.error ?? mine.error;
    if (failed) setMessage(failed.message);
    const savedIds = (shortlist.data ?? []).map((row) => row.target_id as string);
    const requestRows = (mine.data ?? []) as Request[];
    const knownIds = [...new Set([...savedIds, ...requestRows.map((r) => r.target_id)])];
    if (knownIds.length) {
      const known = await supabase.from('public_profile_cards').select('*').in('id', knownIds);
      setCards((known.data ?? []) as Card[]);
    } else setCards([]);
    setSaved(savedIds);
    setRequests(requestRows);
    setPhone(typeof setting.data?.value === 'string' ? setting.data.value : null);
    setLoading(false);
  }, [userId]);

  useEffect(() => { void load(); }, [load]);
  useEffect(() => {
    void supabase.from('profiles').select('public_code').eq('id', userId).maybeSingle()
      .then(({ data }) => setMyCode(data?.public_code ?? ''));
  }, [userId]);

  const runSearch = useCallback(async (from: number, active: () => boolean) => {
    const f = filters;
    setSearching(true);
    let ids: string[] | null = null;
    if (f.pin) {
      if (f.pin.length !== 6) { setResults([]); setTotal(0); setSearching(false); return; }
      const res = await supabase.rpc('profile_ids_by_pin', { p_pin: f.pin });
      if (!active()) return;
      if (res.error) { setMessage(res.error.message); setSearching(false); return; }
      ids = (res.data ?? []) as string[];
    }
    let query = supabase.from('public_profile_cards').select('*', { count: 'exact' }).neq('id', userId);
    if (ids) query = query.in('id', ids.length ? ids : ['00000000-0000-0000-0000-000000000000']);
    const exact = (v: string) => v.trim().replace(/[%_,()\\]/g, '');
    if (exact(f.state)) query = query.ilike('state', exact(f.state));
    if (exact(f.district)) query = query.ilike('district', exact(f.district));
    if (f.minAge) query = query.gte('age_years', Number(f.minAge));
    if (f.maxAge) query = query.lte('age_years', Number(f.maxAge));
    if (f.minHeight) query = query.gte('height_cm', Number(f.minHeight));
    if (f.maxHeight) query = query.lte('height_cm', Number(f.maxHeight));
    if (f.marital) query = query.eq('marital_status', f.marital);
    const clean = (v: string) => v.trim().replace(/[%_,()\\]/g, '');
    if (clean(f.education)) query = query.ilike('highest_qualification', `%${clean(f.education)}%`);
    if (clean(f.occupation)) query = query.ilike('occupation', `%${clean(f.occupation)}%`);
    if (clean(f.tongue)) query = query.ilike('mother_tongue', `%${clean(f.tongue)}%`);
    const { data, error, count } = await query.order('public_code').range(from, from + PAGE_SIZE - 1);
    if (!active()) return;
    if (error) setMessage(error.message);
    else {
      setResults((old) => (from === 0 ? (data ?? []) : [...old, ...(data ?? [])]) as Card[]);
      setTotal(count ?? 0);
    }
    setSearching(false);
  }, [filters, userId]);

  useEffect(() => {
    let live = true;
    const timer = window.setTimeout(() => { void runSearch(0, () => live); }, 300);
    return () => { live = false; window.clearTimeout(timer); };
  }, [runSearch]);

  async function toggleSave(id: string) {
    const { error } = saved.includes(id)
      ? await supabase.from('shortlists').delete().eq('owner_id', userId).eq('target_id', id)
      : await supabase.from('shortlists').insert({ owner_id: userId, target_id: id });
    if (error) setMessage(error.message);
    else await load();
  }

  async function send(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!open) return;
    const form = new FormData(event.currentTarget);
    setBusy(true);
    const { data, error } = await supabase.rpc('send_contact_request', {
      p_target: open.id, p_channel: form.get('channel'), p_date: form.get('date'), p_time: form.get('time'), p_note: form.get('note'),
    });
    setBusy(false);
    if (error) return setMessage(error.message);
    await load();
    setOpen(null);
    setTab('Requests');
    setMessage(`Request ${data} sent to Admin.`);
  }

  async function cancel(id: string) {
    if (!window.confirm('Cancel this request?')) return;
    const { error } = await supabase.rpc('cancel_my_request', { p_id: id });
    setMessage(error ? error.message : 'Request cancelled.');
    await load();
  }

  const show = (card: Card) => (
    <section className="card" key={card.id}>
      <div className="field-header"><strong>{card.public_code}{card.kyc_verified && <span className="badge"> ID verified</span>}</strong><span className="badge">{card.has_approved_photo ? 'Photo on request' : 'No photo'}</span></div>
      <p>{card.display_name}, {card.age_years} years<br />
        <span className="muted">{card.occupation ?? 'Occupation not given'}, {card.city_town}, {card.district}</span></p>
      <div className="btn-row">
        <button type="button" className="btn-primary" onClick={() => { setOpen(card); setMessage(''); window.scrollTo(0, 0); }}>View</button>
        <button type="button" className="btn-secondary" onClick={() => void toggleSave(card.id)}>{saved.includes(card.id) ? 'Remove' : 'Shortlist'}</button>
      </div>
    </section>
  );

  const list = (items: Card[], empty: string) => (items.length ? items.map(show) : <p className="muted">{loading ? 'Loading...' : empty}</p>);
  const hasOpen = open && requests.some((r) => r.target_id === open.id && !CLOSED.includes(r.status) && new Date(r.expires_at) > new Date());
  const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Kolkata' }).format(new Date());

  let body: ReactNode;
  if (open) {
    body = (
      <>
        <button type="button" className="btn-link" onClick={() => setOpen(null)}>Back</button>
        {show(open)}
        <section className="card"><h3>Photos</h3><ProfilePhotos ownerId={open.id} hasPhoto={open.has_approved_photo} userId={userId} viewerCode={myCode} /></section>
        <section className="card">
          {([['Height', open.height_cm && `${open.height_cm} cm`], ['Education', open.highest_qualification],
            ['Marital status', open.marital_status && words(open.marital_status)], ['Mother tongue', open.mother_tongue],
            ['Family', open.family_type]] as const).map(([name, value]) => value ? (
              <div className="summary-row" key={name}><span className="muted">{name}</span><strong>{value}</strong></div>
            ) : null)}
        </section>
        {hasOpen ? <p className="trust-notice">You already have an open request for this profile.</p> : (
          <form className="card" onSubmit={send}>
            <h3>Send contact request</h3>
            <div className="field"><label>Date<input name="date" type="date" min={today} required /></label></div>
            <div className="field"><label>Time<input name="time" type="time" required /></label></div>
            <div className="field"><label>Contact me by<select name="channel">
              <option value="call">Call</option><option value="whatsapp">WhatsApp</option><option value="sms">SMS</option><option value="email">Email</option>
            </select></label></div>
            <div className="field"><label>Message to Admin (optional)<textarea name="note" maxLength={300} /></label></div>
            <button className="btn-primary" disabled={busy}>Send to Admin</button>
          </form>
        )}
        <SafetyActions targetId={open.id} userId={userId} onBlocked={() => {
          setOpen(null); setMessage('Profile blocked.'); setResults((old) => old.filter((c) => c.id !== open.id)); void load();
        }} />
      </>
    );
  } else if (tab === 'Discover') {
    body = (
      <>
        <section className="card">
          <div className="grid-2">
            <div className="field"><label>State<input value={filters.state} onChange={(e) => setFilter('state', e.target.value)} /></label></div>
            <div className="field"><label>District<input value={filters.district} onChange={(e) => setFilter('district', e.target.value)} /></label></div>
          </div>
          <div className="field"><label>PIN code (exact, 6 digits)<input inputMode="numeric" maxLength={6} value={filters.pin} onChange={(e) => setFilter('pin', e.target.value.replace(/\D/g, ''))} /></label>
            {filters.pin.length > 0 && filters.pin.length < 6 && <small className="muted">Enter all 6 digits to search by PIN code.</small>}</div>
          <div className="grid-2">
            <div className="field"><label>Min age<input type="number" min={18} value={filters.minAge} onChange={(e) => setFilter('minAge', e.target.value)} /></label></div>
            <div className="field"><label>Max age<input type="number" value={filters.maxAge} onChange={(e) => setFilter('maxAge', e.target.value)} /></label></div>
          </div>
          <div className="grid-2">
            <div className="field"><label>Min height (cm)<input type="number" value={filters.minHeight} onChange={(e) => setFilter('minHeight', e.target.value)} /></label></div>
            <div className="field"><label>Max height (cm)<input type="number" value={filters.maxHeight} onChange={(e) => setFilter('maxHeight', e.target.value)} /></label></div>
          </div>
          <div className="field"><label>Marital status<select value={filters.marital} onChange={(e) => setFilter('marital', e.target.value)}>
            <option value="">Any</option><option value="never_married">Never married</option><option value="divorced">Divorced</option><option value="widowed">Widowed</option>
          </select></label></div>
          <div className="field"><label>Education<input value={filters.education} onChange={(e) => setFilter('education', e.target.value)} /></label></div>
          <div className="field"><label>Occupation<input value={filters.occupation} onChange={(e) => setFilter('occupation', e.target.value)} /></label></div>
          <div className="field"><label>Mother tongue<input value={filters.tongue} onChange={(e) => setFilter('tongue', e.target.value)} /></label></div>
          <div className="btn-row">
            <button type="button" className="btn-secondary" onClick={() => setFilters(EMPTY_FILTERS)}>Clear all</button>
          </div>
          <p className="muted">{filters.pin.length > 0 && filters.pin.length < 6 ? 'Waiting for a full PIN code.'
            : searching ? 'Searching...' : `${total} profile${total === 1 ? '' : 's'} found`}</p>
        </section>
        {results.length ? results.map(show) : <p className="muted">{searching ? 'Loading...' : 'No matching profiles yet.'}</p>}
        {results.length < total && (
          <button type="button" className="btn-secondary" disabled={searching}
            onClick={() => { void runSearch(results.length, () => true); }}>Load more</button>
        )}
      </>
    );
  } else if (tab === 'Shortlist') {
    body = list(cards.filter((c) => saved.includes(c.id)), 'Your shortlist is empty.');
  } else if (tab === 'Requests') {
    body = <><PhotoRequests />{requests.length ? requests.map((r) => (
      <section className="card" key={r.id}>
        <div className="field-header"><strong>{r.request_code}</strong><span className="badge">{words(r.status)}</span></div>
        <p className="muted">For {cards.find((c) => c.id === r.target_id)?.public_code ?? 'a profile no longer listed'}. {r.preferred_date}, {r.preferred_time.slice(0, 5)}, {r.preferred_channel}</p>
        {!CLOSED.includes(r.status) && (
          <div className="btn-row">
            {phone && <a className="btn-primary" href={phone}>Call Admin</a>}
            <button type="button" className="btn-secondary" onClick={() => void cancel(r.id)}>Cancel request</button>
          </div>
        )}
      </section>
    )) : <p className="muted">No requests yet.</p>}</>;
  } else {
    body = <>{children}<MyPhotos userId={userId} /><IdVerification userId={userId} /><HelpTickets userId={userId} /><AccountActions userId={userId} />
      <p className="muted"><LegalLink section="terms">Terms, privacy and refund policies</LegalLink></p></>;
  }

  return (
    <>
      <nav className="btn-row tabs">
        {TABS.map((t) => (
          <button key={t} type="button" className={t === tab && !open ? 'btn-primary' : 'btn-secondary'}
            onClick={() => { setTab(t); setOpen(null); setMessage(''); void load(); }}>{t}</button>
        ))}
      </nav>
      {message && <p className="alert-success" role="status">{message}</p>}
      {body}
    </>
  );
}
