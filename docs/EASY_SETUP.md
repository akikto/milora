# MiLora — সহজ উপায়ে চালানো (Android Studio লাগবে না)

## ধাপ ১ — Database (একবারই)
1. supabase.com → New project বানান।
2. বাঁদিকে **SQL Editor** → **New query**।
3. `supabase/ALL_IN_ONE.sql` ফাইলটা খুলে পুরোটা কপি করে paste করুন → **Run**।
4. **Project Settings → API** থেকে দুটো জিনিস কপি করে রাখুন:
   - **Project URL**
   - **anon / publishable key** (service_role বা secret key নয়)

## ধাপ ২ — GitHub-এ তোলা
1. github.com → **New repository** → নাম দিন (যেমন `milora`)।
   - Admin app ওয়েবে চালাতে চাইলে repo **Public** রাখুন (ফ্রি GitHub-এ Pages শুধু Public repo-তে চলে)। কোডে কোনো গোপন key নেই।
2. জিপ খুলে `milora` ফোল্ডারের **ভেতরের** সব ফাইল upload করুন।
   - `.github` ফোল্ডারটাও যেন যায়। না গেলে: **Add file → Create new file** → নাম লিখুন `.github/workflows/build.yml` → জিপের ওই ফাইলের লেখা paste করুন → Commit।
3. Repo → **Settings → Secrets and variables → Actions → New repository secret**, দুটো বানান:
   - `VITE_SUPABASE_URL` = Project URL
   - `VITE_SUPABASE_ANON_KEY` = anon key
4. Repo → **Settings → Pages → Source: GitHub Actions**।

## ধাপ ৩ — APK নামানো
1. Repo → **Actions** → **Build MiLora** → **Run workflow** (প্রথমবার নিজে চালু না হলে)।
2. ১০–১৫ মিনিট পর সবুজ ✓ হলে ওই run খুলুন → নিচে **Artifacts → MiLora-apk** নামান।
3. জিপ খুলে `app-debug.apk` ফোনে পাঠান → install করুন (ফোন "unknown app" অনুমতি চাইবে, দিন)।

Admin app খুলবে: `https://আপনার-username.github.io/milora/`

## ধাপ ৪ — প্রথম Admin
1. ফোনের app-এ নিজের email দিয়ে sign up করুন → email-এর link-এ চাপুন।
   - Link-এর পর ব্রাউজারে "page not found" দেখালে চিন্তা নেই, email confirm হয়ে গেছে। App-এ ফিরে login করুন।
2. Supabase **SQL Editor**-এ নিজের email বসিয়ে চালান:
   ```sql
   INSERT INTO public.user_roles (user_id, role) SELECT id, 'super_admin' FROM auth.users WHERE email = 'YOUR_EMAIL';
   ```
3. Admin app খুলে login → QR code ফোনের Google Authenticator দিয়ে scan → code দিন।

## কোড বদলালে
GitHub-এ ফাইল বদলে commit করলেই নতুন APK আর Admin app নিজে থেকে তৈরি হবে। ধাপ ৩ থেকে নতুন APK নামান।

## কিছু ভুল হলে
- Actions-এ লাল ✗ → ওই run খুলে লাল ধাপটা খুলুন → লেখাটা কপি করে Claude-কে পাঠান।
- "Add VITE_SUPABASE_URL..." লেখা এলে ধাপ ২-এর ৩ নম্বর বাকি আছে।
