import { useCallback, useEffect, useState, type FormEvent } from 'react';
import { supabase } from './lib/supabase';

interface Member { profile_id: string; public_code: string; display_name: string; account_status: string; current_tier: string; ends_at: string | null }
interface Payment { id: string; public_code: string; tier: string; amount_inr: number; refunded_inr: number; payment_ref: string; status: string; created_at: string }
interface Refund { id: string; public_code: string; amount_inr: number; reason: string; refund_ref: string | null; created_at: string }

const words = (value: string) => value.replace(/_/g, ' ');
const rupees = (value: number) => `Rs ${Math.round(Number(value)).toLocaleString('en-IN')}`;

export function Billing({ ownId }: { ownId: string }) {
  const [code, setCode] = useState('');
  const [member, setMember] = useState<Member | null>(null);
  const [prices, setPrices] = useState<Record<string, number>>({});
  const [tier, setTier] = useState<'premium' | 'vip'>('premium');
  const [amount, setAmount] = useState('');
  const [reference, setReference] = useState('');
  const [payments, setPayments] = useState<Payment[]>([]);
  const [refunds, setRefunds] = useState<Refund[]>([]);
  const [refundFor, setRefundFor] = useState<Payment | null>(null);
  const [refundAmount, setRefundAmount] = useState('');
  const [refundReason, setRefundReason] = useState('');
  const [refundRef, setRefundRef] = useState('');
  const [filter, setFilter] = useState('');
  const [message, setMessage] = useState('');
  const [busy, setBusy] = useState(false);

  const loadHistory = useCallback(async () => {
    const [p, r] = await Promise.all([
      supabase.rpc('admin_list_payments', { p_code: filter.trim() || null }),
      supabase.rpc('admin_list_refunds'),
    ]);
    if (p.error ?? r.error) setMessage((p.error ?? r.error)!.message);
    setPayments((p.data ?? []) as Payment[]);
    setRefunds((r.data ?? []) as Refund[]);
  }, [filter]);

  // Waits until typing pauses before asking the server.
  useEffect(() => {
    const timer = window.setTimeout(() => { void loadHistory(); }, 300);
    return () => window.clearTimeout(timer);
  }, [loadHistory]);
  useEffect(() => {
    void supabase.from('membership_plans').select('tier, price_inr')
      .then(({ data }) => setPrices(Object.fromEntries((data ?? []).map((p) => [p.tier as string, p.price_inr as number]))));
  }, []);
  useEffect(() => { if (prices[tier]) setAmount(String(prices[tier])); }, [tier, prices]);

  async function lookup(codeToFind: string) {
    const { data, error } = await supabase.rpc('admin_billing_lookup', { p_code: codeToFind });
    if (error) return setMessage(error.message);
    const row = ((data ?? []) as Member[])[0] ?? null;
    setMember(row);
    if (!row) setMessage('No member has that profile code.');
  }

  async function find(event: FormEvent) {
    event.preventDefault();
    setMessage('');
    if (code.trim()) await lookup(code.trim());
  }

  async function record(event: FormEvent) {
    event.preventDefault();
    if (!member) return;
    const value = Number(amount);
    if (!Number.isInteger(value) || value <= 0) return setMessage('Enter the amount received in whole rupees.');
    if (!reference.trim()) return setMessage('Enter the bank or UPI transaction ID.');
    if (!window.confirm(`Record ${rupees(value)} from ${member.public_code} and activate ${tier.toUpperCase()}?\nCheck the money in your bank or UPI app first. A screenshot is not proof.`)) return;
    setBusy(true);
    const { error } = await supabase.rpc('admin_record_payment', {
      p_profile_id: member.profile_id, p_tier: tier, p_amount_inr: value, p_payment_ref: reference.trim(),
    });
    setBusy(false);
    if (error) return setMessage(error.message);
    setMessage(`Payment recorded. ${member.public_code} is now on ${tier.toUpperCase()}.`);
    setReference('');
    await Promise.all([lookup(member.public_code), loadHistory()]);
  }

  async function refund(event: FormEvent) {
    event.preventDefault();
    if (!refundFor) return;
    const value = Number(refundAmount);
    if (!Number.isInteger(value) || value <= 0) return setMessage('Enter the refund in whole rupees.');
    if (refundReason.trim().length < 3) return setMessage('Write why the money is returned.');
    const full = value === Math.round(Number(refundFor.amount_inr) - Number(refundFor.refunded_inr));
    if (!window.confirm(`Record a refund of ${rupees(value)} to ${refundFor.public_code}?${full ? '\nThis is the full amount, so the plan ends now.' : ''}`)) return;
    setBusy(true);
    const { error } = await supabase.rpc('admin_record_refund', {
      p_payment_id: refundFor.id, p_amount_inr: value, p_reason: refundReason.trim(), p_refund_ref: refundRef.trim() || null,
    });
    setBusy(false);
    if (error) return setMessage(error.message);
    setMessage('Refund recorded.');
    setRefundFor(null);
    setRefundReason('');
    setRefundRef('');
    await loadHistory();
  }

  const own = member?.profile_id === ownId;
  return (
    <>
      {message && <p className="alert-warn" role="status">{message}</p>}
      <section className="card">
        <h2>Record a payment</h2>
        <p className="muted">Members pay outside the app. Check that the money has arrived, then record it here. This also activates the plan.</p>
        <form className="toolbar" onSubmit={(e) => void find(e)}>
          <input aria-label="Profile code" placeholder="Profile code, e.g. BR-123456" value={code} onChange={(e) => setCode(e.target.value)} />
          <button className="btn-primary">Find</button>
        </form>
        {member && (
          <>
            <p><strong>{member.public_code}</strong> · {member.display_name} · <span className="status-badge">{words(member.account_status)}</span><br />
              Current plan: <strong>{member.current_tier.toUpperCase()}</strong>
              {member.ends_at ? ` until ${new Date(member.ends_at).toLocaleDateString()}` : ''}</p>
            {own ? <p className="alert-warn">This is your own account. Another admin must record your payment.</p> : (
              <form onSubmit={(e) => void record(e)}>
                <div className="detail-grid">
                  <div className="field"><label>Plan<select value={tier} onChange={(e) => setTier(e.target.value as 'premium' | 'vip')}>
                    <option value="premium">Premium{prices.premium ? ` (${rupees(prices.premium)})` : ''}</option>
                    <option value="vip">VIP{prices.vip ? ` (${rupees(prices.vip)})` : ''}</option>
                  </select></label></div>
                  <div className="field"><label>Amount received (Rs)<input type="number" min={1} value={amount} onChange={(e) => setAmount(e.target.value)} /></label></div>
                </div>
                <div className="field"><label>Bank or UPI transaction ID<input value={reference} maxLength={80} onChange={(e) => setReference(e.target.value)} /></label></div>
                <button className="btn-approve" disabled={busy}>{busy ? 'Saving...' : 'Record payment and activate'}</button>
              </form>
            )}
          </>
        )}
      </section>

      {refundFor && (
        <section className="card">
          <h2>Refund to {refundFor.public_code}</h2>
          <p className="muted">Send the money back first, then record it here. Paid {rupees(refundFor.amount_inr)}, already refunded {rupees(refundFor.refunded_inr)}.</p>
          <form onSubmit={(e) => void refund(e)}>
            <div className="field"><label>Refund amount (Rs)<input type="number" min={1} value={refundAmount} onChange={(e) => setRefundAmount(e.target.value)} /></label></div>
            <div className="field"><label>Reason<input value={refundReason} maxLength={300} onChange={(e) => setRefundReason(e.target.value)} /></label></div>
            <div className="field"><label>Refund transaction ID (optional)<input value={refundRef} maxLength={80} onChange={(e) => setRefundRef(e.target.value)} /></label></div>
            <div className="btn-row">
              <button className="btn-danger" disabled={busy}>Record refund</button>
              <button type="button" className="btn-ghost" onClick={() => setRefundFor(null)}>Cancel</button>
            </div>
          </form>
        </section>
      )}

      <section className="card">
        <h2>Payments</h2>
        <div className="toolbar">
          <input aria-label="Filter by profile code" placeholder="Filter by profile code" value={filter} onChange={(e) => setFilter(e.target.value)} />
          <button className="btn-ghost" onClick={() => void loadHistory()}>Refresh</button>
        </div>
        <div className="table-wrap">
          <table>
            <thead><tr><th>Date</th><th>Member</th><th>Plan</th><th>Amount</th><th>Refunded</th><th>Reference</th><th>Status</th><th /></tr></thead>
            <tbody>
              {payments.map((p) => (
                <tr key={p.id}>
                  <td>{new Date(p.created_at).toLocaleDateString()}</td><td>{p.public_code}</td><td>{p.tier.toUpperCase()}</td>
                  <td>{rupees(p.amount_inr)}</td><td>{Number(p.refunded_inr) ? rupees(p.refunded_inr) : ''}</td>
                  <td>{p.payment_ref}</td><td>{words(p.status)}</td>
                  <td>{p.status !== 'refunded' && (
                    <button className="btn-ghost" onClick={() => {
                      setRefundFor(p);
                      setRefundAmount(String(Math.round(Number(p.amount_inr) - Number(p.refunded_inr))));
                      window.scrollTo(0, 0);
                    }}>Refund</button>
                  )}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
        {!payments.length && <p className="muted">No payments recorded.</p>}
      </section>

      <section className="card">
        <h2>Refunds</h2>
        <div className="table-wrap">
          <table>
            <thead><tr><th>Date</th><th>Member</th><th>Amount</th><th>Reason</th><th>Reference</th></tr></thead>
            <tbody>
              {refunds.map((r) => (
                <tr key={r.id}><td>{new Date(r.created_at).toLocaleDateString()}</td><td>{r.public_code}</td>
                  <td>{rupees(r.amount_inr)}</td><td>{r.reason}</td><td>{r.refund_ref ?? ''}</td></tr>
              ))}
            </tbody>
          </table>
        </div>
        {!refunds.length && <p className="muted">No refunds recorded.</p>}
      </section>
    </>
  );
}
