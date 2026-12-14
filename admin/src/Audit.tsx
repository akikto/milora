import { useCallback, useEffect, useState } from 'react';
import { supabase } from './lib/supabase';

type View = 'access' | 'actions' | 'consents' | 'tickets';
type Row = Record<string, string | boolean | null>;

const VIEWS: [View, string, string, [string, string][]][] = [
  ['access', 'Private data views', 'audit_pii_access',
    [['created_at', 'Time'], ['staff_role', 'Staff role'], ['staff_code', 'Staff'], ['target_code', 'Member'], ['resource', 'What'], ['reason', 'Reason']]],
  ['actions', 'Staff actions', 'audit_actions',
    [['created_at', 'Time'], ['staff_code', 'Staff'], ['action', 'Action'], ['entity_type', 'On'], ['target_code', 'Member']]],
  ['consents', 'Consents and policies', 'audit_consents',
    [['created_at', 'Time'], ['public_code', 'Member'], ['kind', 'Type'], ['item', 'Item'], ['granted', 'Given'], ['policy_version', 'Version']]],
  ['tickets', 'Help ticket deadlines', 'audit_tickets',
    [['ticket_code', 'Ticket'], ['category', 'Category'], ['status', 'Status'], ['created_at', 'Opened'], ['sla_due_at', 'Due'], ['resolved_at', 'Resolved'], ['sla_missed', 'Late']]],
];

const show = (key: string, value: string | boolean | null) => {
  if (value === null || value === '') return '';
  if (typeof value === 'boolean') return key === 'sla_missed' ? (value ? 'Late' : '') : value ? 'Yes' : 'No';
  if (/_at$/.test(key)) return new Date(value).toLocaleString();
  return value.replace(/_/g, ' ');
};

export function Audit() {
  const [view, setView] = useState<View>('access');
  const [rows, setRows] = useState<Row[]>([]);
  const [error, setError] = useState('');
  const current = VIEWS.find(([key]) => key === view)!;

  const load = useCallback(async () => {
    setError('');
    const { data, error: loadError } = await supabase.rpc(current[2]);
    if (loadError) setError(loadError.message);
    setRows((data ?? []) as Row[]);
  }, [current]);

  useEffect(() => { void load(); }, [load]);

  return (
    <>
      <p className="muted">Read only. Members appear by profile code and staff by a short ID. No names, phone numbers or addresses are shown. Latest 300 entries.</p>
      <div className="toolbar">
        {VIEWS.map(([key, text]) => (
          <button key={key} className={view === key ? 'btn-primary' : 'btn-ghost'} onClick={() => setView(key)}>{text}</button>
        ))}
        <button className="btn-ghost" onClick={() => void load()}>Refresh</button>
      </div>
      {error && <p className="alert-error" role="alert">{error}</p>}
      <div className="table-wrap">
        <table>
          <thead><tr>{current[3].map(([, title]) => <th key={title}>{title}</th>)}</tr></thead>
          <tbody>
            {rows.map((row, i) => (
              <tr key={i}>{current[3].map(([key]) => <td key={key}>{show(key, row[key])}</td>)}</tr>
            ))}
          </tbody>
        </table>
      </div>
      {!rows.length && !error && <p className="muted">No records.</p>}
    </>
  );
}
