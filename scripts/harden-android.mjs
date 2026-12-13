import { readFileSync, writeFileSync } from 'node:fs';

const path = 'android/app/src/main/AndroidManifest.xml';
let xml = readFileSync(path, 'utf8');
xml = xml.replace(/android:allowBackup="true"/, 'android:allowBackup="false"\n        android:usesCleartextTraffic="false"');
if (!xml.includes('<queries>')) {
  const intent = (action, data) => `        <intent>\n            <action android:name="android.intent.action.${action}" />\n            <data ${data} />\n        </intent>\n`;
  xml = xml.replace('</manifest>', `    <queries>\n${intent('DIAL', 'android:scheme="tel"')}${intent('SENDTO', 'android:scheme="smsto"')}${intent('VIEW', 'android:scheme="https" android:host="wa.me"')}    </queries>\n</manifest>`);
}
writeFileSync(path, xml);
console.log('AndroidManifest.xml updated');
