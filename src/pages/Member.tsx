import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactNode } from 'react';
import LegalLink from './Legal';
import { supabase } from '../lib/supabase';
import { AccountActions, MyPhotos, PhotoRequests, ProfilePhotos, SafetyActions } from './Photos';
import HelpTickets from './Help';
import { IdVerification } from './Verify';
import BiodataPdf from './BiodataPdf';
import Preferences, { type PartnerPrefs } from './Preferences';
import { NOTIFICATIONS_CHANGED } from './Notifications';
import Availability, { CHANNELS, type AvailabilityRow } from './Availability';
import ProfileStrength from './ProfileStrength';
import { friendlyError } from '../lib/errors';

interface Card {
  id: string; public_code: string; display_name: string; age_years: number;
  state: string; district: string; city_town: string; locality_public?: string | null;
  height_cm: number | null; occupation: string | null; highest_qualification: string | null;
  institution?: string | null; employment_type?: string | null; job_location?: string | null;
  marital_status: string | null; mother_tongue: string | null; spoken_languages?: string[] | null;
  family_type: string | null; siblings_summary?: string | null; food_preference?: string | null;
  hobbies?: string | null; about_me?: string | null; future_plans?: string | null;
  marriage_timeline?: string | null; expectations?: string | null;
  community_public?: string | null; astro_public?: string | null;
  has_approved_photo: boolean; kyc_verified: boolean; approved_at?: string | null;
}
interface SavedSearch { id: string; name: string; filters: Partial<typeof EMPTY_FILTERS> }
interface Request {
  id: string; request_code: string; target_id: string; status: string; preferred_channel: string;
  preferred_date: string; preferred_time: string; expires_at: string;
}

const TABS = ['Discover', 'Shortlist', 'Requests', 'My profile'] as const;
const CLOSED = ['second_party_declined', 'expired', 'closed', 'cancelled', 'introduction_completed', 'marriage_confirmed'];
const PAGE_SIZE = 20;
const EMPTY_FILTERS = { state: '', district: '', minAge: '', maxAge: '', minHeight: '', maxHeight: '', marital: '', education: '', occupation: '', tongue: '', pin: '' };
const words = (value: string) => value.replace(/_/g, ' ');
const NEW_DAYS = 7;
const isNew = (card: Card) => Boolean(card.approved_at) && Date.now() - new Date(card.approved_at as string).getTime() < NEW_DAYS * 86400000;
// A request past its expiry is finished even before Admin closes it.
const shownStatus = (r: Request) => (!CLOSED.includes(r.status) && new Date(r.expires_at) <= new Date() ? 'expired' : r.status);
type Sort = 'code' | 'newest';

export default function Member({ userId, onProfileChanged, children }: { userId: string; onProfileChanged: () => void; children: ReactNode }) {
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
  const activeFilters = Object.values(filters).filter((v) => v.trim() !== '').length;
  const [phone, setPhone] = useState<string | null>(null);
  const [message, setMessageText] = useState('');
  const [messageIsError, setMessageIsError] = useState(false);
  // Errors from the database are shown in plain words and in the error style.
  const setMessage = useCallback((text: string, isError = false) => {
    setMessageText(isError ? friendlyError(text) : text);
    setMessageIsError(isError);
  }, []);
  const [busy, setBusy] = useState(false);
  const [savingId, setSavingId] = useState<string | null>(null);
  const [cancellingId, setCancellingId] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [searches, setSearches] = useState<SavedSearch[]>([]);
  const [unread, setUnread] = useState(0);
  const [prefs, setPrefs] = useState<PartnerPrefs | null>(null);
  const [usePrefs, setUsePrefs] = useState(false);
  const [sort, setSort] = useState<Sort>('newest');
  const [notes, setNotes] = useState<Record<string, string>>({});
  const [noteDraft, setNoteDraft] = useState<Record<string, string>>({});
  const [myChannel, setMyChannel] = useState<string>('call');
  const [strengthKey, setStrengthKey] = useState(0);
  const searchId = useRef(0);

  const load = useCallback(async () => {
    const [shortlist, mine, setting, savedSearches, notices, preferences, slots] = await Promise.all([
      supabase.from('shortlists').select('target_id, private_note').eq('owner_id', userId),
      supabase.from('contact_requests').select('*').eq('requester_id', userId).order('created_at', { ascending: false }),
      supabase.from('app_settings').select('value').eq('key', 'support_phone').maybeSingle(),
      supabase.from('saved_searches').select('id, name, filters').eq('profile_id', userId).order('created_at'),
      supabase.from('notifications').select('id', { count: 'exact', head: true }).eq('user_id', userId).is('read_at', null),
      supabase.from('partner_preferences').select('*').eq('profile_id', userId).maybeSingle(),
      supabase.from('user_availability').select('preferred_channel').eq('profile_id', userId).maybeSingle(),
    ]);
    if (slots.data?.preferred_channel) setMyChannel(slots.data.preferred_channel as string);
    setPrefs((preferences.data as PartnerPrefs | null) ?? null);
    setSearches((savedSearches.data ?? []) as SavedSearch[]);
    setUnread(notices.count ?? 0);
    const failed = shortlist.error ?? mine.error;
    if (failed) setMessage(failed.message, true);
    const savedIds = (shortlist.data ?? []).map((row) => row.target_id as string);
    setNotes(Object.fromEntries((shortlist.data ?? []).map((row) => [row.target_id as string, (row.private_note as string | null) ?? ''])));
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
  }, [userId, setMessage]);

  useEffect(() => { void load(); }, [load]);
  useEffect(() => {
    const recount = () => {
      void supabase.from('notifications').select('id', { count: 'exact', head: true }).eq('user_id', userId).is('read_at', null)
        .then(({ count }) => setUnread(count ?? 0));
    };
    window.addEventListener(NOTIFICATIONS_CHANGED, recount);
    return () => window.removeEventListener(NOTIFICATIONS_CHANGED, recount);
  }, [userId]);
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
      if (res.error) { setMessage(res.error.message, true); setSearching(false); return; }
      ids = (res.data ?? []) as string[];
    }
    let query = supabase.from('public_profile_cards').select('*', { count: 'exact' }).neq('id', userId);
    if (ids) query = query.in('id', ids.length ? ids : ['00000000-0000-0000-0000-000000000000']);
    const clean = (v: string) => v.trim().replace(/[%_,()\\]/g, '');
    // State and district match from the start of the name, so 'Kol' finds 'Kolkata'.
    if (clean(f.state)) query = query.ilike('state', `${clean(f.state)}%`);
    if (clean(f.district)) query = query.ilike('district', `${clean(f.district)}%`);
    if (f.minAge) query = query.gte('age_years', Number(f.minAge));
    if (f.maxAge) query = query.lte('age_years', Number(f.maxAge));
    if (f.minHeight) query = query.gte('height_cm', Number(f.minHeight));
    if (f.maxHeight) query = query.lte('height_cm', Number(f.maxHeight));
    if (f.marital) query = query.eq('marital_status', f.marital);
    if (clean(f.education)) query = query.ilike('highest_qualification', `%${clean(f.education)}%`);
    if (clean(f.occupation)) query = query.ilike('occupation', `%${clean(f.occupation)}%`);
    if (clean(f.tongue)) query = query.ilike('mother_tongue', `%${clean(f.tongue)}%`);
    // Partner preferences narrow the list further. Nothing is scored or ranked.
    if (usePrefs && prefs) {
      query = query.gte('age_years', prefs.min_age).lte('age_years', prefs.max_age);
      if (prefs.min_height_cm) query = query.gte('height_cm', prefs.min_height_cm);
      if (prefs.max_height_cm) query = query.lte('height_cm', prefs.max_height_cm);
      if (prefs.preferred_marital_statuses.length) query = query.in('marital_status', prefs.preferred_marital_statuses);
      const anyOf = (column: string, values: string[]) =>
        values.map((v) => v.replace(/["\\]/g, '').trim()).filter(Boolean).map((v) => `${column}.ilike."${v}"`).join(',');
      const groups = [anyOf('district', prefs.preferred_districts), anyOf('mother_tongue', prefs.preferred_languages)].filter(Boolean);
      if (groups.length === 1) query = query.or(groups[0]);
      if (groups.length === 2) query = query.or(`and(or(${groups[0]}),or(${groups[1]}))`);
    }
    query = sort === 'newest'
      ? query.order('approved_at', { ascending: false, nullsFirst: false }).order('public_code')
      : query.order('public_code');
    const { data, error, count } = await query.range(from, from + PAGE_SIZE - 1);
    if (!active()) return;
    if (error) setMessage(error.message, true);
    else {
      setResults((old) => (from === 0 ? (data ?? []) : [...old, ...(data ?? [])]) as Card[]);
      setTotal(count ?? 0);
    }
    setSearching(false);
  }, [filters, userId, usePrefs, prefs, sort, setMessage]);

  // Each new search gets an id; "Load more" only adds results while its search is still the latest one.
  useEffect(() => {
    const id = ++searchId.current;
    const timer = window.setTimeout(() => { void runSearch(0, () => searchId.current === id); }, 300);
    return () => { searchId.current += 1; window.clearTimeout(timer); };
  }, [runSearch]);

  function loadMore() {
    const id = searchId.current;
    void runSearch(results.length, () => searchId.current === id);
  }

  async function saveSearch() {
    const name = window.prompt('Name this search, for example "Kolkata engineers"');
    if (!name?.trim()) return;
    const { error } = await supabase.from('saved_searches').insert({ profile_id: userId, name: name.trim().slice(0, 60), filters });
    setMessage(error ? error.message : 'Search saved.', Boolean(error));
    if (!error) await load();
  }

  async function deleteSearch(search: SavedSearch) {
    if (!window.confirm(`Delete the saved search "${search.name}"?`)) return;
    const { error } = await supabase.from('saved_searches').delete().eq('id', search.id);
    if (error) setMessage(error.message, true);
    else await load();
  }

  async function toggleSave(id: string) {
    setSavingId(id);
    const { error } = saved.includes(id)
      ? await supabase.from('shortlists').delete().eq('owner_id', userId).eq('target_id', id)
      : await supabase.from('shortlists').insert({ owner_id: userId, target_id: id });
    setSavingId(null);
    if (error) setMessage(error.message, true);
    else await load();
  }

  async function saveNote(id: string) {
    const text = (noteDraft[id] ?? '').trim().slice(0, 200);
    const { error } = await supabase.from('shortlists').update({ private_note: text || null }).eq('owner_id', userId).eq('target_id', id);
    if (error) return setMessage(error.message, true);
    setNotes((old) => ({ ...old, [id]: text }));
    setNoteDraft((old) => { const next = { ...old }; delete next[id]; return next; });
    setMessage('Note saved. Only you can see it.');
  }

  async function send(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!open) return;
    const form = new FormData(event.currentTarget);
    const date = String(form.get('date') ?? '');
    const time = String(form.get('time') ?? '');
    const istToday = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Kolkata' }).format(new Date());
    const istNowTime = new Intl.DateTimeFormat('en-GB', { timeZone: 'Asia/Kolkata', hour: '2-digit', minute: '2-digit', hour12: false }).format(new Date());
    if (!date || date < istToday || (date === istToday && time <= istNowTime)) {
      return setMessage('Choose a future date and time.', true);
    }
    setBusy(true);
    const { data, error } = await supabase.rpc('send_contact_request', {
      p_target: open.id, p_channel: form.get('channel'), p_date: date, p_time: time, p_note: form.get('note'),
    });
    setBusy(false);
    if (error) return setMessage(error.message, true);
    await load();
    setOpen(null);
    setTab('Requests');
    setMessage(`Request ${data} sent to Admin.`);
  }

  async function cancel(id: string) {
    if (!window.confirm('Cancel this request?')) return;
    setCancellingId(id);
    const { error } = await supabase.rpc('cancel_my_request', { p_id: id });
    setCancellingId(null);
    setMessage(error ? error.message : 'Request cancelled.', Boolean(error));
    await load();
  }

  const show = (card: Card, extra?: ReactNode) => (
    <section className="card" key={card.id}>
      <div className="field-header"><strong>{card.public_code}{card.kyc_verified && <span className="badge"> ID verified</span>}{isNew(card) && <span className="badge badge-new">New</span>}</strong><span className="badge">{card.has_approved_photo ? 'Photo on request' : 'No photo'}</span></div>
      <p>{card.display_name}, {card.age_years} years<br />
        <span className="muted">{card.occupation ?? 'Occupation not given'}, {card.locality_public ? `${card.locality_public}, ` : ''}{card.city_town}, {card.district}</span></p>
      <div className="btn-row">
        <button type="button" className="btn-primary" onClick={() => { setOpen(card); setMessage(''); window.scrollTo(0, 0); }}>View</button>
        <button type="button" className="btn-secondary" disabled={savingId === card.id} onClick={() => void toggleSave(card.id)}>{saved.includes(card.id) ? 'Remove' : 'Shortlist'}</button>
      </div>
      {extra}
    </section>
  );

  const hasOpen = open && requests.some((r) => r.target_id === open.id && !CLOSED.includes(r.status) && new Date(r.expires_at) > new Date());
  const today = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Kolkata' }).format(new Date());

  let body: ReactNode;
  if (open) {
    const detailsList: ReadonlyArray<readonly [string, string | null | undefined]> = [
      ['Height', open.height_cm ? `${open.height_cm} cm` : null],
      ['Marital status', open.marital_status ? words(open.marital_status) : null],
      ['Mother tongue', open.mother_tongue],
      ['Spoken languages', open.spoken_languages?.length ? open.spoken_languages.join(', ') : null],
      ['Education', open.highest_qualification],
      ['Institution', open.institution],
      ['Occupation', open.occupation],
      ['Employment', open.employment_type],
      ['Job location', open.job_location],
      ['Family', open.family_type],
      ['Siblings', open.siblings_summary],
      ['Food', open.food_preference],
      ['Hobbies', open.hobbies],
      ['Marriage timeline', open.marriage_timeline],
      ['About', open.about_me],
      ['Future plans', open.future_plans],
      ['Expectations', open.expectations],
      ['Community', open.community_public],
      ['Astrology', open.astro_public],
    ];
    body = (
      <>
        <button type="button" className="btn-link" onClick={() => setOpen(null)}>Back</button>
        {show(open)}
        <section className="card"><h3>Photos</h3><ProfilePhotos ownerId={open.id} hasPhoto={open.has_approved_photo} userId={userId} viewerCode={myCode} /></section>
        <section className="card">
          <h3>Details</h3>
          {detailsList.map(([name, value]) => value ? (
            <div className="summary-row" key={name}><span className="muted">{name}</span><strong>{value}</strong></div>
          ) : null)}
        </section>
        {hasOpen ? <p className="trust-notice">You already have an open request for this profile.</p> : (
          <form className="card" onSubmit={send}>
            <h3>Send contact request</h3>
            <div className="field"><label>Date<input name="date" type="date" min={today} required /></label></div>
            <div className="field"><label>Time<input name="time" type="time" required /></label></div>
            <div className="field"><label>Contact me by<select name="channel" defaultValue={myChannel} key={myChannel}>
              {CHANNELS.map(([value, text]) => <option key={value} value={value}>{text}</option>)}
            </select></label></div>
            <div className="field"><label>Message to Admin (optional)<textarea name="note" maxLength={300} /></label></div>
            <button className="btn-primary" disabled={busy}>Send to Admin</button>
          </form>
        )}
        <SafetyActions targetId={open.id} userId={userId} onBlocked={() => {
          setOpen(null); setMessage('Profile blocked. Any open request between you was closed.'); setResults((old) => old.filter((c) => c.id !== open.id)); void load();
        }} />
      </>
    );
  } else if (tab === 'Discover') {
    body = (
      <>
        <section className="card filter-card">
          {prefs ? (
            <label className="checkbox-row prefs-toggle">
              <input type="checkbox" checked={usePrefs} onChange={(e) => setUsePrefs(e.target.checked)} />
              <span>Match my partner preferences</span>
            </label>
          ) : (
            <p className="muted">Set your partner preferences in My profile to filter in one tap.</p>
          )}
          <details className="filters">
          <summary>Filters{activeFilters > 0 ? ` (${activeFilters} on)` : ''}</summary>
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
          </details>
          <div className="field sort-field"><label>Sort by<select value={sort} onChange={(e) => setSort(e.target.value as Sort)}>
            <option value="newest">Newest first</option><option value="code">Profile code</option>
          </select></label></div>
          <div className="filter-foot">
          <p className="muted">{filters.pin.length > 0 && filters.pin.length < 6 ? 'Waiting for a full PIN code.'
            : searching ? 'Searching...' : `${total} profile${total === 1 ? '' : 's'} found`}</p>
          {activeFilters > 0 && (
            <span className="link-row">
              <button type="button" className="btn-link" onClick={() => void saveSearch()}>Save search</button>
              <button type="button" className="btn-link" onClick={() => setFilters(EMPTY_FILTERS)}>Clear all</button>
            </span>
          )}
          </div>
          {searches.length > 0 && (
            <div className="saved-searches">
              <span className="muted">Saved:</span>
              {searches.map((s) => (
                <span className="chip" key={s.id}>
                  <button type="button" className="chip-main" onClick={() => setFilters({ ...EMPTY_FILTERS, ...s.filters })}>{s.name}</button>
                  <button type="button" className="chip-x" aria-label={`Delete ${s.name}`} onClick={() => void deleteSearch(s)}>×</button>
                </span>
              ))}
            </div>
          )}
        </section>
        {results.length ? results.map((c) => show(c)) : <p className="muted">{searching ? 'Loading...' : 'No matching profiles yet.'}</p>}
        {results.length < total && (
          <button type="button" className="btn-secondary" disabled={searching}
            onClick={loadMore}>Load more</button>
        )}
      </>
    );
  } else if (tab === 'Shortlist') {
    const mine = cards.filter((c) => saved.includes(c.id));
    body = mine.length ? mine.map((card) => {
      const editing = noteDraft[card.id] !== undefined;
      return show(card, (
          <div className="shortlist-note">
            {editing ? (
              <>
                <textarea aria-label={`Private note for ${card.public_code}`} maxLength={200} value={noteDraft[card.id]}
                  onChange={(e) => setNoteDraft((old) => ({ ...old, [card.id]: e.target.value }))} />
                <span className="link-row">
                  <button type="button" className="btn-link" onClick={() => void saveNote(card.id)}>Save note</button>
                  <button type="button" className="btn-link" onClick={() => setNoteDraft((old) => { const next = { ...old }; delete next[card.id]; return next; })}>Cancel</button>
                </span>
              </>
            ) : (
              <p className="muted">
                {notes[card.id] ? <>Your note: {notes[card.id]} </> : null}
                <button type="button" className="btn-link" onClick={() => setNoteDraft((old) => ({ ...old, [card.id]: notes[card.id] ?? '' }))}>
                  {notes[card.id] ? 'Edit note' : 'Add a private note'}
                </button>
              </p>
            )}
          </div>
      ));
    }) : <p className="muted">{loading ? 'Loading...' : 'Your shortlist is empty.'}</p>;
  } else if (tab === 'Requests') {
    body = <><PhotoRequests />{requests.length ? requests.map((r) => {
      const state = shownStatus(r);
      return (
      <section className="card" key={r.id}>
        <div className="field-header"><strong>{r.request_code}</strong><span className="badge">{words(state)}</span></div>
        <p className="muted">For {cards.find((c) => c.id === r.target_id)?.public_code ?? 'a profile no longer listed'}. {r.preferred_date}, {r.preferred_time.slice(0, 5)}, {r.preferred_channel}</p>
        {state === 'expired' && r.status !== 'expired' && <p className="muted">This request passed its 14-day limit. You can send a new one from the profile.</p>}
        {!CLOSED.includes(state) && (
          <div className="btn-row">
            {phone && <a className="btn-primary" href={phone}>Call Admin</a>}
            <button type="button" className="btn-secondary" disabled={cancellingId === r.id} onClick={() => void cancel(r.id)}>Cancel request</button>
          </div>
        )}
      </section>
      );
    }) : <p className="muted">No requests yet.</p>}</>;
  } else {
    const bump = () => setStrengthKey((k) => k + 1);
    body = <>{children}<ProfileStrength userId={userId} refreshKey={strengthKey} />
      <Preferences userId={userId} onSaved={() => { bump(); void load(); }} />
      <Availability userId={userId} onSaved={(row: AvailabilityRow) => { setMyChannel(row.preferred_channel); bump(); }} /><BiodataPdf userId={userId} /><MyPhotos userId={userId} /><IdVerification userId={userId} /><HelpTickets userId={userId} /><AccountActions userId={userId} onStatusUpdated={onProfileChanged} />
      <p className="muted"><LegalLink section="terms">Terms, privacy and refund policies</LegalLink></p></>;
  }

  return (
    <>
      <nav className="btn-row tabs">
        {TABS.map((t) => (
          <button key={t} type="button" className={t === tab && !open ? 'btn-primary' : 'btn-secondary'}
            onClick={() => { setTab(t); setOpen(null); setMessage(''); void load(); }}>
            {t === 'My profile' && unread > 0 ? `${t} (${unread})` : t}
          </button>
        ))}
      </nav>
      {message && <p className={messageIsError ? 'alert-error' : 'alert-success'} role={messageIsError ? 'alert' : 'status'}>{message}</p>}
      {body}
    </>
  );
}
