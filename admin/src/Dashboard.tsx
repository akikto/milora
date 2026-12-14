import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { supabase, ALL_ACCOUNT_STATUSES, type AccountStatus, type ProfileListItem } from './lib/supabase';

const words = (value: string) => value.replace(/_/g, ' ');
const indiaToday = () => new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Kolkata' }).format(new Date());
const daysAgo = (days: number) => {
  const date = new Date(`${indiaToday()}T00:00:00Z`);
  date.setUTCDate(date.getUTCDate() - days);
  return date.toISOString().slice(0, 10);
};

type Stats = Record<string, number | string | Record<string, number>>;

function Tile({ label, value, hint, tone }: { label: string; value: number; hint: string; tone?: 'warn' | 'danger' }) {
  return (
    <div className={`stat-tile${tone && value > 0 ? ` stat-${tone}` : ''}`} title={hint}>
      <span className="muted">{label}</span>
      <strong>{value}</strong>
      <small className="muted">{hint}</small>
    </div>
  );
}

export function Dashboard({ onOpenStatus }: { onOpenStatus: (status: AccountStatus) => void }) {
  const [from, setFrom] = useState(daysAgo(29));
  const [to, setTo] = useState(indiaToday());
  const [stats, setStats] = useState<Stats | null>(null);
  const [error, setError] = useState('');
  const [notice, setNotice] = useState('');
  const [closing, setClosing] = useState(false);

  const load = useCallback(async () => {
    // Keeps stored ages current for Admin search (members already see today's age). Errors here are not shown.
    await supabase.rpc('refresh_member_ages');
    const { data, error: rpcError } = await supabase.rpc('admin_dashboard_stats', { p_from: from || null, p_to: to || null });
    setError(rpcError?.message ?? '');
    if (!rpcError) setStats(data as Stats);
  }, [from, to]);

  useEffect(() => { void load(); }, [load]);

  async function closeExpired() {
    if (!window.confirm('Mark every request that is past its 14-day limit as expired? Members are told in the app.')) return;
    setClosing(true);
    const { data, error: rpcError } = await supabase.rpc('admin_expire_requests');
    setClosing(false);
    if (rpcError) return setError(rpcError.message);
    setNotice(`${Number(data ?? 0)} request(s) marked expired.`);
    await load();
  }

  const n = (key: string) => Number(stats?.[key] ?? 0);
  const group = (key: string) => (stats?.[key] ?? {}) as Record<string, number>;
  const byStatus = group('by_status');
  const plans = group('active_plans');

  return (
    <>
      <div className="toolbar">
        <div className="field"><label>From<input type="date" value={from} max={to} onChange={(e) => setFrom(e.target.value)} /></label></div>
        <div className="field"><label>To<input type="date" value={to} min={from} max={indiaToday()} onChange={(e) => setTo(e.target.value)} /></label></div>
        <button className="btn-ghost" onClick={() => void load()}>Refresh</button>
      </div>
      {error && <p className="alert-error" role="alert">{error}</p>}
      {notice && <p className="alert-success" role="status">{notice}</p>}
      {stats && (
        <>
          <h2>Members</h2>
          <div className="stat-grid">
            <Tile label="Total members" value={n('members_total')} hint="All accounts except deleted ones, any date" />
            <Tile label="Approved" value={byStatus.approved ?? 0} hint="Currently approved, any date" />
            <Tile label="Waiting for review" value={(byStatus.submitted_for_review ?? 0) + (byStatus.under_admin_review ?? 0)} hint="Submitted or under review now" tone="warn" />
            <Tile label="Changes requested" value={byStatus.changes_requested ?? 0} hint="Waiting for the member to edit" />
            <Tile label="Rejected" value={byStatus.rejected ?? 0} hint="Currently rejected" />
            <Tile label="Suspended" value={byStatus.suspended ?? 0} hint="Currently suspended" />
            <Tile label="Deletion requests" value={byStatus.deletion_requested ?? 0} hint="Members waiting for a super admin to erase their account" tone="danger" />
            <Tile label="New registrations" value={n('new_registrations')} hint="Accounts created in the selected dates" />
            <Tile label="Approved in range" value={n('approved_in_range')} hint="Approved in the selected dates" />
          </div>
          <h2>Membership</h2>
          <div className="stat-grid">
            <Tile label="Premium active" value={plans.premium ?? 0} hint="Active Premium plans today" />
            <Tile label="VIP active" value={plans.vip ?? 0} hint="Active VIP plans today" />
          </div>
          <h2>Work queues</h2>
          <div className="stat-grid">
            <Tile label="Open requests" value={n('requests_open')} hint="Contact requests not finished and not expired" />
            <Tile label="Unassigned requests" value={n('requests_unassigned')} hint="Open requests no admin has picked up" tone="warn" />
            <Tile label="Past expiry" value={n('requests_past_expiry')} hint="Expired but not closed; close them" tone="danger" />
            {n('requests_past_expiry') > 0 && (
              <button className="btn-warn" disabled={closing} onClick={() => void closeExpired()}>
                {closing ? 'Closing...' : `Mark ${n('requests_past_expiry')} expired`}
              </button>
            )}
            <Tile label="New requests" value={n('requests_new')} hint="Requests sent in the selected dates" />
            <Tile label="Introductions done" value={n('introductions_in_range')} hint="Completed in the selected dates" />
            <Tile label="Follow-ups due today" value={n('followups_due_today')} hint="Open follow-ups due today" tone="warn" />
            <Tile label="Overdue follow-ups" value={n('followups_overdue')} hint="Open follow-ups past their due time" tone="danger" />
            <Tile label="Open reports" value={n('reports_open')} hint="Member reports open or under review" tone="warn" />
            <Tile label="Open grievances" value={n('grievances_open')} hint="Support tickets open or in progress" />
            <Tile label="Grievances past SLA" value={n('grievances_past_sla')} hint="Open tickets past their due time" tone="danger" />
          </div>
          <h2>All statuses</h2>
          <div className="btn-row">
            {ALL_ACCOUNT_STATUSES.filter((s) => byStatus[s]).map((s) => (
              <button key={s} className="btn-ghost" onClick={() => onOpenStatus(s)}>{words(s)}: {byStatus[s]}</button>
            ))}
          </div>
        </>
      )}
    </>
  );
}

const FIELDS = [
  ['code', 'Profile code', false], ['name', 'Name', false], ['district', 'District or town', false],
  ['phone', 'Phone number', true], ['email', 'Email', true], ['pin', 'PIN code', true],
] as const;
const PAGE = 25;
type Hit = Pick<ProfileListItem, 'id' | 'public_code' | 'display_name' | 'gender' | 'age_years' | 'district' | 'city_town' | 'status'> & { total_count: number };

export function MemberSearch({ isSuper, ownId, onOpen }: { isSuper: boolean; ownId: string; onOpen: (id: string) => void }) {
  const [field, setField] = useState<(typeof FIELDS)[number][0]>('code');
  const [term, setTerm] = useState('');
  const [status, setStatus] = useState<AccountStatus | ''>('');
  const [rows, setRows] = useState<Hit[]>([]);
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const [offset, setOffset] = useState(0);

  async function search(start: number) {
    setBusy(true);
    const { data, error: rpcError } = await supabase.rpc('admin_search_members', {
      p_field: field, p_term: term, p_status: status || null, p_limit: PAGE, p_offset: start,
    });
    setBusy(false);
    setError(rpcError?.message ?? '');
    const hits = (data ?? []) as Hit[];
    setRows(start === 0 ? hits : [...rows, ...hits]);
    setOffset(start + hits.length);
  }

  function submit(event: FormEvent) {
    event.preventDefault();
    void search(0);
  }

  const total = rows[0]?.total_count ?? 0;
  const privateField = FIELDS.find(([key]) => key === field)?.[2];
  return (
    <>
      <form className="toolbar" onSubmit={submit}>
        <select aria-label="Search by" value={field} onChange={(e) => { setField(e.target.value as typeof field); setRows([]); setOffset(0); }}>
          {FIELDS.filter(([, , restricted]) => isSuper || !restricted).map(([key, text]) => <option key={key} value={key}>{text}</option>)}
        </select>
        <input aria-label="Search term" placeholder="Search" value={term} onChange={(e) => { setTerm(e.target.value); setRows([]); setOffset(0); }} />
        <select aria-label="Status" value={status} onChange={(e) => { setStatus(e.target.value as AccountStatus | ''); setRows([]); setOffset(0); }}>
          <option value="">Any status</option>
          {ALL_ACCOUNT_STATUSES.map((s) => <option key={s} value={s}>{words(s)}</option>)}
        </select>
        <button className="btn-primary" disabled={busy}>Search</button>
      </form>
      {privateField && <p className="alert-warn">Searches by phone, email or PIN are recorded in the private-data access log.</p>}
      {error && <p className="alert-error" role="alert">{error}</p>}
      {rows.length > 0 && <p className="muted">{total} found</p>}
      <div className="table-wrap">
        <table>
          <thead><tr><th>Code</th><th>Name</th><th>Age</th><th>Place</th><th>Status</th><th /></tr></thead>
          <tbody>
            {rows.map((row) => (
              <tr key={row.id}>
                <td>{row.public_code}{row.id === ownId && <span className="self-tag"> You</span>}</td>
                <td>{row.display_name}</td><td>{row.age_years}</td><td>{row.city_town}, {row.district}</td>
                <td>{words(row.status)}</td>
                <td><button className="btn-ghost" onClick={() => onOpen(row.id)}>Open</button></td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {offset < total && <button className="btn-ghost" disabled={busy} onClick={() => void search(offset)}>Load more</button>}
    </>
  );
}

interface Task { id: string; request_id: string | null; profile_id: string | null; due_at: string; status: string; note: string; assigned_admin_id: string | null }

export function FollowUps({ ownId }: { ownId: string }) {
  const [view, setView] = useState<'due' | 'upcoming' | 'completed'>('due');
  const [mine, setMine] = useState(true);
  const [tasks, setTasks] = useState<Task[]>([]);
  const [codes, setCodes] = useState<Record<string, string>>({});
  const [error, setError] = useState('');

  const load = useCallback(async () => {
    const endOfToday = new Date(`${indiaToday()}T23:59:59+05:30`).toISOString();
    let query = supabase.from('follow_up_tasks').select('*').limit(100);
    if (view === 'completed') query = query.eq('status', 'completed').order('completed_at', { ascending: false });
    else if (view === 'due') query = query.eq('status', 'open').lte('due_at', endOfToday).order('due_at');
    else query = query.eq('status', 'open').gt('due_at', endOfToday).order('due_at');
    if (mine) query = query.eq('assigned_admin_id', ownId);
    const { data, error: loadError } = await query;
    setError(loadError?.message ?? '');
    const rows = (data ?? []) as Task[];
    setTasks(rows);
    const ids = rows.map((t) => t.request_id).filter((id): id is string => Boolean(id));
    const profileIds = rows.map((t) => t.profile_id).filter((id): id is string => Boolean(id));
    const [reqs, profiles] = await Promise.all([
      ids.length ? supabase.from('contact_requests').select('id, request_code').in('id', ids) : Promise.resolve({ data: [] }),
      profileIds.length ? supabase.from('profiles').select('id, public_code').in('id', profileIds) : Promise.resolve({ data: [] }),
    ]);
    setCodes(Object.fromEntries([
      ...((reqs.data ?? []) as { id: string; request_code: string }[]).map((r) => [r.id, r.request_code]),
      ...((profiles.data ?? []) as { id: string; public_code: string }[]).map((p) => [p.id, p.public_code]),
    ]));
  }, [view, mine, ownId]);

  useEffect(() => { void load(); }, [load]);

  async function setStatus(task: Task, status: 'completed' | 'cancelled' | 'open') {
    const { error: saveError } = await supabase.from('follow_up_tasks').update({ status }).eq('id', task.id);
    if (saveError) setError(saveError.message);
    else void load();
  }

  async function takeOver(task: Task) {
    const { error: saveError } = await supabase.from('follow_up_tasks').update({ assigned_admin_id: ownId }).eq('id', task.id);
    if (saveError) setError(saveError.message);
    else void load();
  }

  const now = Date.now();
  return (
    <>
      <div className="toolbar">
        {(['due', 'upcoming', 'completed'] as const).map((v) => (
          <button key={v} className={view === v ? 'btn-primary' : 'btn-ghost'} onClick={() => setView(v)}>
            {v === 'due' ? 'Due and overdue' : v === 'upcoming' ? 'Upcoming' : 'Completed'}
          </button>
        ))}
        <label><input type="checkbox" checked={mine} onChange={(e) => setMine(e.target.checked)} /> Only mine</label>
      </div>
      {error && <p className="alert-error" role="alert">{error}</p>}
      {!tasks.length && <p className="muted">No follow-ups here.</p>}
      {tasks.map((task) => {
        const overdue = task.status === 'open' && new Date(task.due_at).getTime() < now;
        return (
          <section className="card" key={task.id}>
            <p>
              <strong>{task.request_id ? codes[task.request_id] ?? 'Request' : (task.profile_id && codes[task.profile_id]) || 'Member'}</strong>{' '}
              <span className={overdue ? 'status-badge status-rejected' : 'status-badge'}>{overdue ? 'Overdue' : words(task.status)}</span><br />
              Due {new Date(task.due_at).toLocaleString()}{task.assigned_admin_id === ownId ? ' (yours)' : ''}
            </p>
            <p>{task.note}</p>
            <div className="btn-row">
              {task.status === 'open' ? (
                <>
                  <button className="btn-approve" onClick={() => void setStatus(task, 'completed')}>Mark done</button>
                  {task.assigned_admin_id !== ownId && <button className="btn-ghost" onClick={() => void takeOver(task)}>Assign to me</button>}
                  <button className="btn-ghost" onClick={() => void setStatus(task, 'cancelled')}>Cancel</button>
                </>
              ) : <button className="btn-ghost" onClick={() => void setStatus(task, 'open')}>Reopen</button>}
            </div>
          </section>
        );
      })}
    </>
  );
}
