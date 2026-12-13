import { useEffect, useState } from 'react';
import { supabase } from '../lib/supabase';

export default function Plan({ userId, profileCode }: { userId: string; profileCode: string }) {
  const [current, setCurrent] = useState('free');
  const [chosen, setChosen] = useState<'Premium' | 'VIP' | null>(null);
  const [phone, setPhone] = useState<string | null>(null);

  useEffect(() => {
    void supabase.from('subscriptions').select('tier').eq('user_id', userId).eq('status', 'active')
      .gt('ends_at', new Date().toISOString()).maybeSingle()
      .then(({ data }) => setCurrent(data?.tier ?? 'free'));
    void supabase.from('app_settings').select('value').eq('key', 'support_phone').maybeSingle()
      .then(({ data }) => setPhone(typeof data?.value === 'string' ? data.value : null));
  }, [userId]);

  return (
    <section className="card">
      <h3>Membership plan</h3>
      <p className="muted">Current plan: <strong>{current.toUpperCase()}</strong>. The Free plan needs no payment.</p>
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
    </section>
  );
}
