import { Capacitor } from '@capacitor/core';
import { PrivacyScreen } from '@capacitor-community/privacy-screen';
import { supabase } from './supabase';

// Blocks screenshots and the recent-apps preview on native builds.
// A super admin can switch this off for testing (Admin > Settings > "Block screenshots in the app").
// If the setting cannot be read, protection stays on.
export async function initNativeApp(): Promise<void> {
  if (!Capacitor.isNativePlatform()) return;
  let protect = true;
  try {
    const { data, error } = await supabase.from('feature_flags').select('enabled').eq('key', 'screenshot_protection').maybeSingle();
    if (!error && data) protect = Boolean(data.enabled);
  } catch {
    protect = true;
  }
  try {
    if (protect) await PrivacyScreen.enable();
    else await PrivacyScreen.disable();
  } catch (error) {
    console.warn('Privacy screen unavailable', error);
  }
}
