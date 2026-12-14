import { useEffect, useState } from 'react';
import { supabase } from '../lib/supabase';

interface Paid { id: string; tier: string | null; amount_minor: number; provider_payment_id: string; status: string; created_at: string }
interface Refund { amount_inr: number; refund_ref: string | null; created_at: string }

export default function Plan({ userId, profileCode }: { userId: string; profileCode: string }) {
  const [current, setCurrent] = useState('free');
  const [chosen, setChosen] = useState<'Premium' | 'VIP' | null>(null);
  const [phone, setPhone] = useState<string | null>(null);
  const [endsAt, setEndsAt] = useState<string | null>(null);
  const [paid, setPaid] = useState<Paid[]>([]);
  const [refunds, setRefunds] = useState<Refund[]>([]);

  useEffect(() => {
    void supabase.from('subscriptions').select('tier, ends_at').eq('user_id', userId).eq('status', 'active')
      .gt('ends_at', new Date().toISOString()).order('ends_at', { ascending: false }).limit(1).maybeSingle()
      .then(({ data }) => { setCurrent(data?.tier ?? 'free'); setEndsAt(data?.ends_at ?? null); });
    void supabase.from('payments').select('id, tier, amount_minor, provider_payment_id, status, created_at')
      .eq('user_id', userId).order('created_at', { ascending: false }).limit(10)
      .then(({ data }) => setPaid((data ?? []) as Paid[]));
    void supabase.rpc('my_refunds').then(({ data }) => setRefunds((data ?? []) as Refund[]));
    void supabase.from('app_settings').select('value').eq('key', 'support_phone').maybeSingle()
      .then(({ data }) => setPhone(typeof data?.value === 'string' ? data.value : null));
  }, [userId]);

  return (
    <section className="card">
      <h3>Membership plan</h3>
      <p className="muted">Current plan: <strong>{current.toUpperCase()}</strong>
        {endsAt ? `, valid until ${new Date(endsAt).toLocaleDateString()}.` : '. The Free plan needs no payment.'}</p>
      {current === 'free' && (
        <div className="btn-row">
          {(['Premium', 'VIP'] as const).map((name) => (
            <button key={name} type="button" className="btn-secondary" onClick={() => setChosen(name)}>{name}</button>
          ))}
        </div>
      )}
      {chosen && current === 'free' && (
        <div className="trust-notice">
          <p>{chosen} requires payment. Call Admin to get the payment details (QR code, PhonePe number or bank account).</p>
          <p>Quote your code <strong>{profileCode}</strong>. Pay only to details given from the official number. Never share your OTP or UPI PIN.</p>
          {phone && <a className="btn-primary" href={phone}>Call Admin</a>}
        </div>
      )}
      {paid.length > 0 && (
        <>
          <h4>Payments</h4>
          {paid.map((p) => (
            <div className="summary-row" key={p.id}>
              <span className="muted">{new Date(p.created_at).toLocaleDateString()} · {(p.tier ?? '').toUpperCase()} · Ref {p.provider_payment_id}</span>
              <strong>Rs {Math.round(p.amount_minor / 100)}{p.status === 'captured' ? '' : ` (${p.status.replace(/_/g, ' ')})`}</strong>
            </div>
          ))}
        </>
      )}
      {refunds.length > 0 && (
        <>
          <h4>Refunds</h4>
          {refunds.map((r, i) => (
            <div className="summary-row" key={`${r.created_at}-${i}`}>
              <span className="muted">{new Date(r.created_at).toLocaleDateString()}{r.refund_ref ? ` · Ref ${r.refund_ref}` : ''}</span>
              <strong>Rs {Math.round(Number(r.amount_inr))}</strong>
            </div>
          ))}
        </>
      )}
    </section>
  );
}
