import { useCallback, useEffect, useState, type FormEvent } from 'react';
import type { Session } from '@supabase/supabase-js';
import {
  supabase, isAllowedReviewRole, ALL_ACCOUNT_STATUSES,
  type AccountStatus, type ProfileListItem, type ReviewDecision,
} from './lib/supabase';
import Requests from './Requests';
import { Dashboard, FollowUps, MemberSearch } from './Dashboard';
import { Grievances, PhotoAccess, PhotoReview, Reports } from './Safety';
import { DeletionControl, KycReview, MfaGate, Settings } from './Security';

const label = (value: string) => value.replace(/_/g, ' ');
type Row = Record<string, unknown>;

function Fields({ title, data }: { title: string; data: Row | null }) {
  return (
    <section className="card">
      <h2>{title}</h2>
      {!data && <p className="muted">Not provided.</p>}
      <div className="kv-list">
        {data && Object.entries(data)
          .filter(([key, value]) => !/(^id$|_id$|_at$)/.test(key) && value !== null && value !== '')
          .map(([key, value]) => (
            <div className="kv-row" key={key}><span className="muted">{label(key)}</span><strong>{String(value)}</strong></div>
          ))}
      </div>
    </section>
  );
}

function Login() {
  const [error, setError] = useState('');
  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    const result = await supabase.auth.signInWithPassword({ email: String(form.get('email')), password: String(form.get('password')) });
    setError(result.error?.message ?? '');
  }
  return (
    <div className="login-wrap">
      <form className="card" onSubmit={submit}>
        <h2>MiLora Admin</h2>
        <div className="field"><label>Email<input name="email" type="email" required /></label></div>
        <div className="field"><label>Password<input name="password" type="password" required /></label></div>
        {error && <p className="alert-error" role="alert">{error}</p>}
        <button className="btn-primary">Sign in</button>
      </form>
    </div>
  );
}

function PlanControl({ profileId }: { profileId: string }) {
  const [reference, setReference] = useState('');
  const [message, setMessage] = useState('');

  async function setPlan(tier: 'free' | 'premium' | 'vip') {
    if (!window.confirm(`Set this member to the ${tier} plan?`)) return;
    const { error } = await supabase.rpc('admin_set_plan', { p_profile_id: profileId, p_tier: tier, p_payment_ref: reference.trim() || null });
    setMessage(error ? error.message : `Plan set to ${tier}.`);
  }

  return (
    <section className="card">
      <h2>Membership plan</h2>
      <p className="muted">Check the money in your bank or UPI app before activating. A screenshot is not proof.</p>
      <div className="field"><label>Payment transaction ID<input value={reference} onChange={(e) => setReference(e.target.value)} /></label></div>
      <div className="btn-row">
        <button className="btn-approve" onClick={() => void setPlan('premium')}>Activate Premium</button>
        <button className="btn-approve" onClick={() => void setPlan('vip')}>Activate VIP</button>
        <button className="btn-warn" onClick={() => void setPlan('free')}>Back to Free</button>
      </div>
      {message && <p role="status">{message}</p>}
    </section>
  );
}

function Detail({ profile, ownId, isSuper, onDone }: { profile: ProfileListItem; ownId: string; isSuper: boolean; onDone: () => void }) {
  const [data, setData] = useState<{ contact: Row | null; address: Row | null; biodata: Row | null } | null>(null);
  const [reason, setReason] = useState('');
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    let active = true;
    setData(null);
    setError('');
    setReason('');
    async function load() {
      // The access log must be written before any private data is read.
      const log = await supabase.from('admin_pii_access_logs').insert({
        admin_id: ownId, target_user_id: profile.id, resource: 'profile_review_contact_and_address', reason: 'profile_review',
      });
      if (!active) return;
      if (log.error) return setError(log.error.message);
      const [contact, address, biodata] = await Promise.all([
        supabase.from('user_contacts_private').select('*').eq('user_id', profile.id).maybeSingle(),
        supabase.from('profile_addresses').select('*').eq('profile_id', profile.id).maybeSingle(),
        supabase.from('profile_biodata').select('*').eq('profile_id', profile.id).maybeSingle(),
      ]);
      if (!active) return;
      const failed = contact.error ?? address.error ?? biodata.error;
      if (failed) return setError(failed.message);
      setData({ contact: contact.data, address: address.data, biodata: biodata.data });
    }
    void load();
    return () => { active = false; };
  }, [profile.id, ownId]);

  async function decide(decision: ReviewDecision) {
    if (decision !== 'approved' && !reason.trim()) return setError('Enter a reason first.');
    if (!window.confirm(`Set this profile to "${label(decision)}"?`)) return;
    setBusy(true);
    const { error: rpcError } = await supabase.rpc('admin_review_profile', {
      p_profile_id: profile.id, p_decision: decision, p_reason: reason.trim() || null,
    });
    setBusy(false);
    if (rpcError) setError(rpcError.message);
    else onDone();
  }

  return (
    <>
      <button className="btn-ghost" onClick={onDone}>Back to list</button>
      <h2>{profile.public_code}: {profile.display_name}</h2>
      <p><span className={`status-badge status-${profile.status}`}>{label(profile.status)}</span></p>
      {error && <p className="alert-error" role="alert">{error}</p>}
      {data && (
        <div className="detail-grid">
          <Fields title="Contact" data={data.contact} />
          <section className="card"><h2>Checks</h2>
            <p>Phone: {data.contact?.phone_verified_at ? `verified ${new Date(String(data.contact.phone_verified_at)).toLocaleDateString()}` : 'not verified'}<br />
              ID: {profile.kyc_verified ? 'verified' : 'not verified'}</p></section>
          <Fields title="Address" data={data.address} />
          <Fields title="Biodata" data={data.biodata} />
        </div>
      )}
      {isSuper && profile.id !== ownId && <PlanControl profileId={profile.id} />}
      {isSuper && profile.id !== ownId && <DeletionControl profileId={profile.id} status={profile.status} onDone={onDone} />}
      {profile.id === ownId ? <p className="alert-warn">This is your own profile. Another admin must review it.</p> : data && (
        <section className="card">
          <div className="field"><label>Reason (required except for approval)<textarea value={reason} onChange={(e) => setReason(e.target.value)} /></label></div>
          <div className="btn-row">
            <button className="btn-approve" disabled={busy} onClick={() => void decide('approved')}>Approve</button>
            <button className="btn-warn" disabled={busy} onClick={() => void decide('changes_requested')}>Request changes</button>
            <button className="btn-danger" disabled={busy} onClick={() => void decide('rejected')}>Reject</button>
            <button className="btn-danger" disabled={busy} onClick={() => void decide('suspended')}>Suspend</button>
          </div>
        </section>
      )}
    </>
  );
}

function Profiles({ ownId, isSuper, initialStatus }: { ownId: string; isSuper: boolean; initialStatus: AccountStatus }) {
  const [status, setStatus] = useState<AccountStatus>(initialStatus);
  const [code, setCode] = useState('');
  const [rows, setRows] = useState<ProfileListItem[]>([]);
  const [selected, setSelected] = useState<ProfileListItem | null>(null);
  const [error, setError] = useState('');

  const load = useCallback(async () => {
    let query = supabase.from('profiles').select('*').order('updated_at').limit(100);
    // A code search looks across every status.
    query = code.trim() ? query.ilike('public_code', `%${code.trim()}%`) : query.eq('status', status);
    const { data, error: loadError } = await query;
    setError(loadError?.message ?? '');
    setRows((data ?? []) as ProfileListItem[]);
  }, [status, code]);

  useEffect(() => { void load(); }, [load]);

  if (selected) return <Detail profile={selected} ownId={ownId} isSuper={isSuper} onDone={() => { setSelected(null); void load(); }} />;
  return (
    <>
      <div className="toolbar">
        <select aria-label="Status" value={status} onChange={(e) => setStatus(e.target.value as AccountStatus)}>
          {ALL_ACCOUNT_STATUSES.map((s) => <option key={s} value={s}>{label(s)}</option>)}
        </select>
        <input aria-label="Profile code" placeholder="Search by code" value={code} onChange={(e) => setCode(e.target.value)} />
        <button className="btn-ghost" onClick={() => void load()}>Refresh</button>
      </div>
      {error && <p className="alert-error" role="alert">{error}</p>}
      <div className="table-wrap">
        <table>
          <thead><tr><th>Code</th><th>Name</th><th>District</th><th>Status</th><th /></tr></thead>
          <tbody>
            {rows.map((row) => (
              <tr key={row.id}>
                <td>{row.public_code}{row.id === ownId && <span className="self-tag"> You</span>}</td>
                <td>{row.display_name}</td><td>{row.district}</td><td>{label(row.status)}</td>
                <td><button className="btn-ghost" onClick={() => setSelected(row)}>Open</button></td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {!rows.length && <p className="muted">No profiles found.</p>}
    </>
  );
}

type Tab = 'dashboard' | 'profiles' | 'members' | 'requests' | 'followups' | 'photos' | 'photoAccess' | 'reports' | 'grievances' | 'kyc' | 'settings';

function OpenProfile({ id, ownId, isSuper, onDone }: { id: string; ownId: string; isSuper: boolean; onDone: () => void }) {
  const [profile, setProfile] = useState<ProfileListItem | null>(null);
  const [error, setError] = useState('');
  useEffect(() => {
    void supabase.from('profiles').select('*').eq('id', id).maybeSingle()
      .then(({ data, error: loadError }) => { setError(loadError?.message ?? ''); setProfile(data as ProfileListItem | null); });
  }, [id]);
  if (error) return <p className="alert-error" role="alert">{error}</p>;
  if (!profile) return <p className="muted">Loading...</p>;
  return <Detail profile={profile} ownId={ownId} isSuper={isSuper} onDone={onDone} />;
}

function Home({ ownId, role }: { ownId: string; role: string }) {
  const [tab, setTab] = useState<Tab>('dashboard');
  const [status, setStatus] = useState<AccountStatus>('submitted_for_review');
  const [visit, setVisit] = useState(0);
  const [openId, setOpenId] = useState<string | null>(null);
  const isSuper = role === 'super_admin';
  const matchmaker = isSuper || role === 'matchmaker_admin';
  const tabs: [Tab, string][] = [
    ['dashboard', 'Dashboard'], ['profiles', 'Review queue'], ['members', 'Member search'],
    ...(matchmaker ? [['requests', 'Contact requests'] as [Tab, string]] : []), ['followups', 'Follow-ups'],
    ['photos', 'Photo review'], ...(matchmaker ? [['photoAccess', 'Photo access'] as [Tab, string]] : []), ['reports', 'Reports'], ['grievances', 'Help tickets'], ['kyc', 'ID checks'],
    ...(isSuper ? [['settings', 'Settings'] as [Tab, string]] : []),
  ];
  const go = (next: Tab) => { setOpenId(null); setTab(next); };
  return (
    <>
      <nav className="toolbar" aria-label="Sections">
        {tabs.map(([key, text]) => (
          <button key={key} className={tab === key ? 'btn-primary' : 'btn-ghost'} onClick={() => go(key)}>{text}</button>
        ))}
      </nav>
      {tab === 'dashboard' && <Dashboard onOpenStatus={(s) => { setStatus(s); setVisit((v) => v + 1); go('profiles'); }} />}
      {tab === 'profiles' && <Profiles key={`${status}-${visit}`} ownId={ownId} isSuper={isSuper} initialStatus={status} />}
      {(tab === 'members' || tab === 'reports') && (openId
        ? <OpenProfile id={openId} ownId={ownId} isSuper={isSuper} onDone={() => setOpenId(null)} />
        : null)}
      {tab === 'members' && <div hidden={Boolean(openId)}><MemberSearch isSuper={isSuper} ownId={ownId} onOpen={setOpenId} /></div>}
      {tab === 'requests' && matchmaker && <Requests ownId={ownId} />}
      {tab === 'followups' && <FollowUps ownId={ownId} />}
      {tab === 'photos' && <PhotoReview ownId={ownId} />}
      {tab === 'grievances' && <Grievances ownId={ownId} />}
      {tab === 'kyc' && <KycReview ownId={ownId} />}
      {tab === 'settings' && isSuper && <Settings />}
      {tab === 'photoAccess' && matchmaker && <PhotoAccess ownId={ownId} />}
      {tab === 'reports' && <div hidden={Boolean(openId)}><Reports ownId={ownId} onOpenProfile={setOpenId} /></div>}
    </>
  );
}

export default function App() {
  const [session, setSession] = useState<Session | null>(null);
  const [role, setRole] = useState<{ userId: string; value: string; error?: string } | null>(null);
  const userId = session?.user.id;

  useEffect(() => {
    void supabase.auth.getSession().then(({ data }) => setSession(data.session));
    const { data } = supabase.auth.onAuthStateChange((_event, next) => setSession(next));
    return () => data.subscription.unsubscribe();
  }, []);

  useEffect(() => {
    if (!userId) return;
    void supabase.from('user_roles').select('role').eq('user_id', userId).maybeSingle()
      .then(({ data, error }) => setRole({ userId, value: data?.role ?? 'member', error: error?.message }));
  }, [userId]);

  if (!userId) return <Login />;
  const signOut = <button className="btn-ghost" onClick={() => void supabase.auth.signOut()}>Sign out</button>;
  if (role?.userId !== userId) return <main className="admin-main">Checking access...</main>;
  if (role.error) return <main className="admin-main"><p className="alert-error">{role.error}</p>{signOut}</main>;
  if (!isAllowedReviewRole(role.value)) {
    return <main className="admin-main"><p className="alert-error">This account cannot review profiles.</p>{signOut}</main>;
  }
  return (
    <div className="admin-shell">
      <header className="admin-header">
        <strong className="admin-brand">MiLora Admin</strong>
        <div className="admin-meta"><span className="role-pill">{label(role.value)}</span>{signOut}</div>
      </header>
      <main className="admin-main"><MfaGate><Home ownId={userId} role={role.value} /></MfaGate></main>
    </div>
  );
}
