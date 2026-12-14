import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { supabase } from '../lib/supabase';
import { friendlyError } from '../lib/errors';

const CATEGORIES = [
  ['account', 'Account or login'], ['privacy', 'Privacy'], ['safety', 'Safety'], ['billing', 'Plan or payment'],
  ['kyc', 'Verification'], ['other', 'Something else'],
] as const;

interface Ticket {
  id: string; ticket_code: string; category: string; subject: string; status: string;
  resolution_note: string | null; sla_due_at: string; created_at: string;
}

export default function HelpTickets({ userId }: { userId: string }) {
  const [tickets, setTickets] = useState<Ticket[]>([]);
  const [writing, setWriting] = useState(false);
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);

  const load = useCallback(async () => {
    const { data, error } = await supabase.from('grievance_tickets')
      .select('id, ticket_code, category, subject, status, resolution_note, sla_due_at, created_at')
      .eq('user_id', userId).order('created_at', { ascending: false }).limit(20);
    if (error) setMessage(friendlyError(error.message));
    setTickets((data ?? []) as Ticket[]);
  }, [userId]);

  useEffect(() => { void load(); }, [load]);

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    const subject = String(form.get('subject') ?? '').trim();
    const description = String(form.get('description') ?? '').trim();
    if (subject.length < 3 || description.length < 10) {
      return setMessage('Enter a subject (at least 3 characters) and describe the problem (at least 10 characters).');
    }
    setBusy(true);
    const { error } = await supabase.from('grievance_tickets').insert({
      ticket_code: 'pending', user_id: userId, category: form.get('category'), subject, description,
    });
    setBusy(false);
    if (error) return setMessage(friendlyError(error.message));
    setWriting(false);
    setMessage('Ticket sent. Admin will reply within 48 hours.');
    await load();
  }

  return (
    <section className="card">
      <h3>Help and complaints</h3>
      {message && <p className="trust-notice">{message}</p>}
      {tickets.map((t) => (
        <div className="summary-row" key={t.id}>
          <span>
            <strong>{t.ticket_code}</strong> {t.subject}<br />
            <span className="muted">{t.status.replace(/_/g, ' ')} · {new Date(t.created_at).toLocaleDateString()}</span>
            {t.resolution_note && <><br />Admin reply: {t.resolution_note}</>}
          </span>
        </div>
      ))}
      {writing ? (
        <form onSubmit={submit}>
          <div className="field"><label>Topic<select name="category">
            {CATEGORIES.map(([value, text]) => <option key={value} value={value}>{text}</option>)}
          </select></label></div>
          <div className="field"><label>Subject<input name="subject" minLength={3} maxLength={120} required /></label></div>
          <div className="field"><label>Describe the problem<textarea name="description" minLength={10} maxLength={2000} required /></label></div>
          <p className="muted">Do not write passwords, OTPs or bank details here.</p>
          <div className="btn-row">
            <button className="btn-primary" disabled={busy}>Send</button>
            <button type="button" className="btn-secondary" onClick={() => setWriting(false)}>Cancel</button>
          </div>
        </form>
      ) : <button type="button" className="btn-secondary" onClick={() => setWriting(true)}>Ask for help</button>}
    </section>
  );
}
