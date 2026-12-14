import { useCallback, useEffect, useState } from 'react';
import type { Session } from '@supabase/supabase-js';
import { supabase, type ProfileSummary } from './lib/supabase';
import Login from './pages/Login';
import SignUp from './pages/SignUp';
import ResetPassword from './pages/ResetPassword';
import Register from './pages/Register';
import ReviewStatus from './pages/ReviewStatus';
import Member from './pages/Member';
import { VerifyPhone } from './pages/Verify';
import Notifications from './pages/Notifications';

export default function App() {
  const [session, setSession] = useState<Session | null>(null);
  const [authReady, setAuthReady] = useState(false);
  const [screen, setScreen] = useState<'login' | 'signup' | 'reset'>('login');
  const [recovery, setRecovery] = useState(false);
  const [profile, setProfile] = useState<ProfileSummary | null>(null);
  const [loadedFor, setLoadedFor] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [editing, setEditing] = useState(false);
  const userId = session?.user.id;

  const loadProfile = useCallback(async (id: string) => {
    setError(null);
    const { data, error: loadError } = await supabase
      .from('profiles')
      .select('id, public_code, display_name, gender, age_years, status, kyc_verified, country, state, district, city_town, locality_public, approved_at, updated_at')
      .eq('id', id)
      .maybeSingle<ProfileSummary>();
    if (loadError) setError(loadError.message);
    else setProfile(data);
    setLoadedFor(id);
  }, []);

  useEffect(() => {
    supabase.auth.getSession().then(({ data }) => { setSession(data.session); setAuthReady(true); });
    const { data } = supabase.auth.onAuthStateChange((event, next) => {
      setSession(next);
      if (event === 'PASSWORD_RECOVERY') setRecovery(true);
      if (event === 'SIGNED_OUT') { setError(null); setProfile(null); setLoadedFor(null); setEditing(false); setRecovery(false); setScreen('login'); }
    });
    return () => data.subscription.unsubscribe();
  }, []);

  useEffect(() => { if (userId && !recovery) void loadProfile(userId); }, [userId, recovery, loadProfile]);

  const signOut = () => void supabase.auth.signOut();
  const toLogin = () => { setRecovery(false); setScreen('login'); };

  function body() {
    if (!authReady) return <section className="card"><p className="muted">Checking your session...</p></section>;
    if (recovery) return <ResetPassword isRecoveryFlow onBackToLogin={toLogin} onRecoveryComplete={toLogin} />;
    if (!session) {
      if (screen === 'signup') return <SignUp onGoToLogin={toLogin} />;
      if (screen === 'reset') return <ResetPassword isRecoveryFlow={false} onBackToLogin={toLogin} onRecoveryComplete={toLogin} />;
      return <Login onGoToSignUp={() => setScreen('signup')} onGoToReset={() => setScreen('reset')} />;
    }
    if (error) return (
      <section className="card">
        <p className="alert-error" role="alert">{error}</p>
        <button type="button" className="btn-primary" onClick={() => void loadProfile(session.user.id)}>Retry</button>
      </section>
    );
    if (loadedFor !== session.user.id) return <section className="card"><p className="muted">Loading your profile...</p></section>;
    if (!profile || editing || profile.status === 'profile_incomplete') {
      return (
        <>
          <VerifyPhone key={profile?.updated_at ?? 'new'} userId={session.user.id} />
          <Register
            user={session.user}
            existingStatus={profile?.status ?? null}
            onCancel={profile && profile.status !== 'profile_incomplete' ? () => setEditing(false) : undefined}
            onSubmitted={() => { setEditing(false); void loadProfile(session.user.id); }}
          />
        </>
      );
    }
    if (profile.status === 'deleted') {
      return (
        <section className="card">
          <h2>Account deleted</h2>
          <p className="muted">This account has been erased and closed. Thank you for using MiLora.</p>
          <button type="button" className="btn-primary" onClick={signOut}>Sign out</button>
        </section>
      );
    }
    const refresh = () => void loadProfile(session.user.id);
    const status = (
      <>
        <VerifyPhone key={profile?.updated_at ?? 'new'} userId={session.user.id} onVerified={refresh} />
        <ReviewStatus profile={profile} userEmail={session.user.email ?? ''}
          onRefresh={refresh} onEditProfile={() => setEditing(true)} onSignOut={signOut} />
        <Notifications userId={session.user.id} />
      </>
    );
    if (profile.status === 'paused') {
      const resume = async () => {
        const { error: resumeError } = await supabase.from('profiles').update({ status: 'approved' }).eq('id', session.user.id);
        if (resumeError) setError(resumeError.message);
        else refresh();
      };
      return (
        <>
          <section className="card">
            <p>Your profile is paused. Other members cannot see you.</p>
            <button type="button" className="btn-primary" onClick={() => void resume()}>Resume my profile</button>
          </section>
          {status}
        </>
      );
    }
    return profile.status === 'approved'
      ? <Member userId={session.user.id} onProfileChanged={refresh}>{status}</Member>
      : status;
  }

  return (
    <>
      <header className="app-header">
        <h1 className="brand-title">Mi<span>Lora</span></h1>
        {session && !recovery && <button type="button" className="header-action" onClick={signOut}>Sign out</button>}
      </header>
      <main className="app-main">{body()}</main>
    </>
  );
}
