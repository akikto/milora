import { Capacitor } from '@capacitor/core';
import { PrivacyScreen } from '@capacitor-community/privacy-screen';

// Blocks screenshots and the recent-apps preview on native builds.
export async function initNativeApp(): Promise<void> {
  if (!Capacitor.isNativePlatform()) return;
  try {
    await PrivacyScreen.enable();
  } catch (error) {
    console.warn('Privacy screen unavailable', error);
  }
}
