import { useEffect, useState, type FormEvent } from 'react';
import { supabase } from '../lib/supabase';
import { friendlyError } from '../lib/errors';

export const DAYS = [['mon', 'Mon'], ['tue', 'Tue'], ['wed', 'Wed'], ['thu', 'Thu'], ['fri', 'Fri'], ['sat', 'Sat'], ['sun', 'Sun']] as const;
export const CHANNELS = [['call', 'Call'], ['whatsapp', 'WhatsApp'], ['sms', 'SMS'], ['email', 'Email']] as const;
export type Channel = (typeof CHANNELS)[number][0];

export interface AvailabilityRow {
  days_of_week: string[];
  time_from: string;
  time_to: string;
  preferred_channel: Channel;
  message_before_call: boolean;
  note: string | null;
}

// When Admin may call the member, and how. Only Admin sees this.
export default function Availability({ userId, onSaved }: { userId: string; onSaved?: (row: AvailabilityRow) => void }) {
  const [days, setDays] = useState<string[]>([]);
  const [from, setFrom] = useState('10:00');
  const [to, setTo] = useState('19:00');
  const [channel, setChannel] = useState<Channel>('call');
  const [messageFirst, setMessageFirst] = useState(true);
  const [note, setNote] = useState('');
  const [saved, setSaved] = useState(false);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<{ text: string; error: boolean } | null>(null);

  useEffect(() => {
    void supabase.from('user_availability')
      .select('days_of_week, time_from, time_to, preferred_channel, message_before_call, note')
      .eq('profile_id', userId).maybeSingle()
      .then(({ data }) => {
        if (!data) return;
        const row = data as AvailabilityRow;
        setDays(row.days_of_week ?? []);
        setFrom(row.time_from.slice(0, 5));
        setTo(row.time_to.slice(0, 5));
        setChannel(row.preferred_channel);
        setMessageFirst(row.message_before_call);
        setNote(row.note ?? '');
        setSaved(true);
      });
  }, [userId]);

  async function save(event: FormEvent) {
    event.preventDefault();
    if (!days.length) return setMessage({ text: 'Tick at least one day.', error: true });
    if (!from || !to || from >= to) return setMessage({ text: 'The end time must be after the start time.', error: true });
    setBusy(true);
    const row: AvailabilityRow = {
      days_of_week: DAYS.map(([d]) => d).filter((d) => days.includes(d)),
      time_from: from, time_to: to, preferred_channel: channel, message_before_call: messageFirst,
      note: note.trim() || null,
    };
    const { error } = await supabase.from('user_availability').upsert(
      { profile_id: userId, ...row, timezone_iana: 'Asia/Kolkata', updated_at: new Date().toISOString() },
      { onConflict: 'profile_id' },
    );
    setBusy(false);
    if (error) return setMessage({ text: friendlyError(error.message), error: true });
    setSaved(true);
    setMessage({ text: 'Saved. Admin will try to reach you at these times.', error: false });
    onSaved?.(row);
  }

  return (
    <section className="card">
      <h3>When can Admin contact you?</h3>
      <p className="muted">Only Admin sees this. It helps Admin call you at a good time about your requests.</p>
      {message && <p className={message.error ? 'alert-error' : 'trust-notice'} role="status">{message.text}</p>}
      <form onSubmit={(e) => void save(e)}>
        <fieldset className="field check-group">
          <legend>Days</legend>
          <div className="day-picks">
            {DAYS.map(([value, text]) => (
              <label key={value} className={`day-pick${days.includes(value) ? ' is-on' : ''}`}>
                <input type="checkbox" checked={days.includes(value)}
                  onChange={(e) => setDays((old) => (e.target.checked ? [...old, value] : old.filter((d) => d !== value)))} />
                {text}
              </label>
            ))}
          </div>
        </fieldset>
        <div className="grid-2">
          <div className="field"><label>From (India time)<input type="time" value={from} onChange={(e) => setFrom(e.target.value)} required /></label></div>
          <div className="field"><label>To (India time)<input type="time" value={to} onChange={(e) => setTo(e.target.value)} required /></label></div>
        </div>
        <div className="field"><label>Best way to reach me<select value={channel} onChange={(e) => setChannel(e.target.value as Channel)}>
          {CHANNELS.map(([value, text]) => <option key={value} value={value}>{text}</option>)}
        </select></label></div>
        <label className="checkbox-row">
          <input type="checkbox" checked={messageFirst} onChange={(e) => setMessageFirst(e.target.checked)} />
          <span>Send me a message before calling</span>
        </label>
        <div className="field"><label>Note for Admin (optional)<input value={note} maxLength={200} placeholder="e.g. Not on Friday evenings"
          onChange={(e) => setNote(e.target.value)} /></label></div>
        <button className="btn-secondary" disabled={busy}>{busy ? 'Saving...' : saved ? 'Update times' : 'Save times'}</button>
      </form>
    </section>
  );
}
