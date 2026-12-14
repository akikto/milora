import { useCallback, useEffect, useState } from 'react';
import { supabase } from '../lib/supabase';

interface NotificationRow {
  id: string;
  title_key: string;
  reference_code: string | null;
  read_at: string | null;
  created_at: string;
}

export const NOTIFICATIONS_CHANGED = 'milora:notifications-changed';

const words = (value: string) => value.replace(/_/g, ' ');

// The database stores message keys only. The text lives here so it can change without touching old rows.
const MESSAGES: Record<string, [string, string]> = {
  'profile.approved': ['Profile approved', 'Your profile is live. You can now search and send requests.'],
  'profile.changes_requested': ['Changes requested', "Admin asked you to update your profile. Open your profile to see Admin's note."],
  'profile.rejected': ['Profile not approved', "Open your profile to see Admin's note. Call Admin if you want to appeal."],
  'profile.suspended': ['Account suspended', 'Call Admin if you think this is a mistake.'],
  'request.received': ['Request received', 'Admin has your contact request and will call you.'],
  'photo.requested': ['Photo request', 'A member asked to see your photos. Open Requests to agree or decline.'],
  'photo.granted': ['Photos allowed', 'Admin allowed your photo request. Open the profile to see the photos.'],
  'ticket.in_progress': ['Help ticket update', 'Admin is working on your help ticket.'],
  'ticket.resolved': ['Help ticket resolved', 'Open Help to read the reply.'],
  'ticket.closed': ['Help ticket closed', 'Your help ticket is closed.'],
  'kyc.verified': ['ID verified', 'Your profile now shows the ID verified mark.'],
  'kyc.rejected': ['ID not accepted', 'Open ID verification to see why and try again.'],
  'plan.premium': ['Premium active', 'Your Premium plan is now active.'],
  'plan.vip': ['VIP active', 'Your VIP plan is now active.'],
};

export function messageFor(key: string): [string, string] {
  if (MESSAGES[key]) return MESSAGES[key];
  if (key.startsWith('request.status.')) {
    return ['Request update', `Your request is now: ${words(key.slice('request.status.'.length))}.`];
  }
  return ['Update', 'Open the app for details.'];
}

export default function Notifications({ userId }: { userId: string }) {
  const [rows, setRows] = useState<NotificationRow[]>([]);
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);

  const load = useCallback(async () => {
    const { data, error } = await supabase.from('notifications')
      .select('id, title_key, reference_code, read_at, created_at')
      .eq('user_id', userId).order('created_at', { ascending: false }).limit(30);
    if (error) return setMessage(error.message);
    setRows((data ?? []) as NotificationRow[]);
  }, [userId]);

  useEffect(() => { void load(); }, [load]);

  async function markRead(id: string | null) {
    setBusy(true);
    const { error } = await supabase.rpc('mark_notifications_read', { p_id: id });
    setBusy(false);
    if (error) setMessage(error.message);
    else {
      await load();
      // Lets the tab bar update its unread count straight away.
      window.dispatchEvent(new Event(NOTIFICATIONS_CHANGED));
    }
  }

  const unread = rows.filter((r) => !r.read_at).length;
  if (!rows.length && !message) return null;
  return (
    <section className="card">
      <div className="field-header">
        <h3>Notifications{unread > 0 ? ` (${unread} new)` : ''}</h3>
        {unread > 0 && <button type="button" className="btn-link" disabled={busy} onClick={() => void markRead(null)}>Mark all read</button>}
      </div>
      {message && <p className="trust-notice">{message}</p>}
      {rows.map((n) => {
        const [title, body] = messageFor(n.title_key);
        return (
          <div className={`summary-row notice-row${n.read_at ? ' is-read' : ''}`} key={n.id}>
            <span>
              <strong>{title}</strong>{n.reference_code ? ` · ${n.reference_code}` : ''}<br />
              <span>{body}</span><br />
              <small className="muted">{new Date(n.created_at).toLocaleString()}</small>
            </span>
            {!n.read_at && <button type="button" className="btn-link" disabled={busy} onClick={() => void markRead(n.id)}>Mark read</button>}
          </div>
        );
      })}
    </section>
  );
}
