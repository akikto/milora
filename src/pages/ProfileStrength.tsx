import { useEffect, useState } from 'react';
import { supabase } from '../lib/supabase';

interface Check { label: string; done: boolean; hint: string }

// A simple checklist of what makes a profile easier for Admin to match. Nothing here is shown to other members.
export default function ProfileStrength({ userId, refreshKey }: { userId: string; refreshKey: number }) {
  const [checks, setChecks] = useState<Check[] | null>(null);

  useEffect(() => {
    let active = true;
    void Promise.all([
      supabase.from('profiles').select('kyc_verified, has_approved_photo').eq('id', userId).maybeSingle(),
      supabase.from('user_contacts_private').select('phone_verified_at').eq('user_id', userId).maybeSingle(),
      supabase.from('profile_biodata').select('about_me, hobbies, family_type, expectations').eq('profile_id', userId).maybeSingle(),
      supabase.from('profile_photos').select('id', { count: 'exact', head: true }).eq('profile_id', userId).is('deleted_at', null),
      supabase.from('partner_preferences').select('profile_id').eq('profile_id', userId).maybeSingle(),
      supabase.from('user_availability').select('profile_id').eq('profile_id', userId).maybeSingle(),
    ]).then(([profile, contact, bio, photos, prefs, slots]) => {
      if (!active) return;
      const filled = (value: unknown, min = 1) => typeof value === 'string' && value.trim().length >= min;
      setChecks([
        { label: 'Phone number verified', done: Boolean(contact.data?.phone_verified_at), hint: 'Verify it with the OTP at the top of this page.' },
        { label: 'Photo added', done: (photos.count ?? 0) > 0, hint: 'Add a photo in My photos. It stays hidden until you allow it.' },
        { label: 'Photo approved by Admin', done: Boolean(profile.data?.has_approved_photo), hint: 'Admin checks each photo. This usually takes a day.' },
        { label: 'ID verified', done: Boolean(profile.data?.kyc_verified), hint: 'Upload an ID in ID verification to get the ID verified mark.' },
        { label: 'About me (50+ characters)', done: filled(bio.data?.about_me, 50), hint: 'Tap Edit profile and write a few lines about yourself.' },
        { label: 'Hobbies and family details', done: filled(bio.data?.hobbies) && filled(bio.data?.family_type), hint: 'Add them with Edit profile.' },
        { label: 'Partner expectations', done: filled(bio.data?.expectations), hint: 'Add them with Edit profile.' },
        { label: 'Partner preferences', done: Boolean(prefs.data), hint: 'Fill in Partner preferences below.' },
        { label: 'Times Admin can contact you', done: Boolean(slots.data), hint: 'Fill in "When can Admin contact you?" below.' },
      ]);
    });
    return () => { active = false; };
  }, [userId, refreshKey]);

  if (!checks) return null;
  const done = checks.filter((c) => c.done).length;
  const percent = Math.round((done / checks.length) * 100);
  const todo = checks.filter((c) => !c.done);
  return (
    <section className="card">
      <div className="field-header"><h3>Profile strength</h3><strong>{percent}%</strong></div>
      <div className="meter" role="progressbar" aria-valuenow={percent} aria-valuemin={0} aria-valuemax={100} aria-label="Profile strength">
        <span style={{ width: `${percent}%` }} />
      </div>
      {todo.length === 0 ? (
        <p className="muted">Your profile is complete. Well done.</p>
      ) : (
        <>
          <p className="muted">Next steps ({todo.length} left):</p>
          <ul className="todo-list">
            {todo.slice(0, 3).map((c) => <li key={c.label}><strong>{c.label}</strong><br /><span className="muted">{c.hint}</span></li>)}
          </ul>
        </>
      )}
    </section>
  );
}
