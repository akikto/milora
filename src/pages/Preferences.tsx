import { useEffect, useState, type FormEvent } from 'react';
import { supabase } from '../lib/supabase';
import { friendlyError } from '../lib/errors';

export interface PartnerPrefs {
  min_age: number;
  max_age: number;
  min_height_cm: number | null;
  max_height_cm: number | null;
  preferred_districts: string[];
  preferred_marital_statuses: string[];
  preferred_languages: string[];
  notes: string | null;
}

const MARITAL = [['never_married', 'Never married'], ['divorced', 'Divorced'], ['widowed', 'Widowed']] as const;
const list = (value: string) => [...new Set(value.split(',').map((v) => v.trim()).filter(Boolean))];

export default function Preferences({ userId, onSaved }: { userId: string; onSaved?: () => void }) {
  const [minAge, setMinAge] = useState('18');
  const [maxAge, setMaxAge] = useState('60');
  const [minHeight, setMinHeight] = useState('');
  const [maxHeight, setMaxHeight] = useState('');
  const [districts, setDistricts] = useState('');
  const [languages, setLanguages] = useState('');
  const [marital, setMarital] = useState<string[]>([]);
  const [notes, setNotes] = useState('');
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState('');

  useEffect(() => {
    void supabase.from('partner_preferences').select('*').eq('profile_id', userId).maybeSingle()
      .then(({ data }) => {
        if (!data) return;
        const p = data as PartnerPrefs;
        setMinAge(String(p.min_age));
        setMaxAge(String(p.max_age));
        setMinHeight(p.min_height_cm ? String(p.min_height_cm) : '');
        setMaxHeight(p.max_height_cm ? String(p.max_height_cm) : '');
        setDistricts(p.preferred_districts.join(', '));
        setLanguages(p.preferred_languages.join(', '));
        setMarital(p.preferred_marital_statuses);
        setNotes(p.notes ?? '');
      });
  }, [userId]);

  async function save(event: FormEvent) {
    event.preventDefault();
    const lo = Number(minAge);
    const hi = Number(maxAge);
    if (!Number.isInteger(lo) || !Number.isInteger(hi) || lo < 18 || hi > 99 || lo > hi) {
      return setMessage('Enter an age range between 18 and 99, with the smaller number first.');
    }
    const hLo = minHeight ? Number(minHeight) : null;
    const hHi = maxHeight ? Number(maxHeight) : null;
    if ((hLo !== null && (hLo < 120 || hLo > 230)) || (hHi !== null && (hHi < 120 || hHi > 230)) || (hLo && hHi && hLo > hHi)) {
      return setMessage('Enter a height range between 120 and 230 cm, with the smaller number first.');
    }
    setBusy(true);
    const { error } = await supabase.from('partner_preferences').upsert({
      profile_id: userId, min_age: lo, max_age: hi, min_height_cm: hLo, max_height_cm: hHi,
      preferred_districts: list(districts).slice(0, 20), preferred_languages: list(languages).slice(0, 10),
      preferred_marital_statuses: marital, notes: notes.trim() || null, updated_at: new Date().toISOString(),
    }, { onConflict: 'profile_id' });
    setBusy(false);
    setMessage(error ? friendlyError(error.message) : 'Preferences saved. Use "Match my preferences" in Discover.');
    if (!error) onSaved?.();
  }

  return (
    <section className="card">
      <h3>Partner preferences</h3>
      <p className="muted">Private. They help you filter Discover and help Admin suggest matches. There is no match score.</p>
      {message && <p className="trust-notice">{message}</p>}
      <form onSubmit={(e) => void save(e)}>
        <div className="grid-2">
          <div className="field"><label>Age from<input type="number" min={18} max={99} value={minAge} onChange={(e) => setMinAge(e.target.value)} /></label></div>
          <div className="field"><label>Age to<input type="number" min={18} max={99} value={maxAge} onChange={(e) => setMaxAge(e.target.value)} /></label></div>
        </div>
        <div className="grid-2">
          <div className="field"><label>Height from (cm)<input type="number" min={120} max={230} value={minHeight} onChange={(e) => setMinHeight(e.target.value)} /></label></div>
          <div className="field"><label>Height to (cm)<input type="number" min={120} max={230} value={maxHeight} onChange={(e) => setMaxHeight(e.target.value)} /></label></div>
        </div>
        <fieldset className="field check-group">
          <legend>Marital status (leave all unticked for any)</legend>
          {MARITAL.map(([value, text]) => (
            <label key={value} className="checkbox-row">
              <input type="checkbox" checked={marital.includes(value)}
                onChange={(e) => setMarital((old) => e.target.checked ? [...old, value] : old.filter((v) => v !== value))} />
              <span>{text}</span>
            </label>
          ))}
        </fieldset>
        <div className="field"><label>Districts<input value={districts} placeholder="e.g. Kolkata, Nadia, Hooghly" onChange={(e) => setDistricts(e.target.value)} /></label>
          <p className="field-hint">Separate with commas. Leave empty for anywhere.</p></div>
        <div className="field"><label>Mother tongue<input value={languages} placeholder="e.g. Bengali, Hindi" onChange={(e) => setLanguages(e.target.value)} /></label>
          <p className="field-hint">Separate with commas. Leave empty for any.</p></div>
        <div className="field"><label>Note for Admin (optional)<textarea value={notes} maxLength={500} onChange={(e) => setNotes(e.target.value)}
          placeholder="Anything else Admin should know when suggesting matches" /></label></div>
        <button className="btn-secondary" disabled={busy}>{busy ? 'Saving...' : 'Save preferences'}</button>
      </form>
    </section>
  );
}
