# MiLora — লোকাল বিল্ড ও Supabase টেস্ট চেকলিস্ট

প্রতিটা ঘর টিক দিতে দিতে এগোন। কোনো ধাপে ভুল এলে পরের ধাপে যাবেন না, error-টা লিখে রাখুন।

## ০. যা লাগবে
- [ ] Node.js 24 বা নতুন (`node -v`)
- [ ] Android Studio (APK-এর জন্য)
- [ ] একটা **আলাদা টেস্ট** Supabase project (আসল project-এ প্রথমবার টেস্ট করবেন না)
- [ ] ফোনে একটা authenticator app (Google Authenticator বা Microsoft Authenticator)
- [ ] টেস্টের জন্য ৪টা email: ১ পুরুষ member, ১ মহিলা member, ১ reviewer, ১ super admin

## ১. লোকাল বিল্ড
```bash
cd milora
npm install
npm run typecheck        # কোনো error থাকবে না
npm run build            # শেষে "built" দেখাবে
cd admin
npm install
npm run typecheck
npm run build
cd ..
```
- [ ] চারটা কমান্ডই error ছাড়া শেষ হয়েছে

## ২. Supabase project তৈরি ও database তোলা
```bash
npx supabase login
npx supabase link --project-ref YOUR_TEST_PROJECT_REF
npx supabase db push               # ১১টা migration চলবে
npx supabase test db               # ১১টা test ফাইল, সব "ok" হওয়া উচিত
npx supabase functions deploy admin-close-auth-user
```
- [ ] `db push` কোনো error ছাড়া শেষ
- [ ] `test db`: সব test পাস (আমার লোকাল database-এ ১১৭টা পাস করেছে)
- [ ] Storage-এ দুটো **private** bucket দেখা যাচ্ছে: `profile-photos`, `kyc-documents`
- [ ] Edge Function `admin-close-auth-user` deploy হয়েছে

## ৩. Supabase Dashboard সেটিং
**Authentication → Sign In / Providers → Email**
- [ ] Confirm email: **চালু**

**Authentication → URL Configuration**
- [ ] Site URL: আপনার member app-এর ঠিকানা (লোকালে `http://localhost:5173`)
- [ ] Redirect URLs-এ যোগ করুন: `http://localhost:5173`, `http://localhost:5174`, আর Android-এর জন্য `capacitor://localhost` ও `https://localhost`

**Authentication → Multi-Factor**
- [ ] TOTP (App Authenticator): **চালু**

**Authentication → Sign In / Providers → Phone** (phone OTP চাইলে)
- [ ] SMS provider বসানো (Twilio, MessageBird, Vonage বা Textlocal; MSG91 হলে "Send SMS hook")
- [ ] তারপর Admin app → Settings → "Phone OTP required" চালু করুন। Provider ছাড়া এটা চালু করলে কেউ review-এ profile পাঠাতে পারবে না।

## ৪. দুটো app চালানো
```bash
cp .env.example .env              # VITE_SUPABASE_URL আর VITE_SUPABASE_ANON_KEY বসান
npm run dev                       # member app: http://localhost:5173
cd admin && cp .env.example .env && npm run dev   # admin app: http://localhost:5174
```
- [ ] `.env`-এ শুধু **anon** key, কখনো service_role key নয়

## ৫. প্রথম super admin
1. Member app-এ super admin-এর email দিয়ে sign up করে email confirm করুন।
2. Supabase SQL Editor-এ:
```sql
INSERT INTO public.user_roles (user_id, role)
SELECT id, 'super_admin' FROM auth.users WHERE email = 'YOUR_EMAIL';
```
3. Admin app-এ login → QR code scan → ৬ অঙ্কের code দিন।
- [ ] Two-factor ছাড়া কোনো Admin পাতা খোলেনি
- [ ] Two-factor-এর পর Dashboard খুলেছে
- [ ] Settings → Staff থেকে reviewer email-কে `reviewer admin` role দিয়েছেন

## ৬. Member যাত্রা (পুরুষ ও মহিলা দুটো account দিয়েই)
- [ ] Sign up → confirm email না করে login করলে "Resend verification email" বোতাম আসে
- [ ] Email confirm → login → registration ফর্ম পূরণ
- [ ] পুরুষের বয়স ২১-এর কম দিলে আটকায়, মহিলার ১৮-এর কম দিলে আটকায়
- [ ] Policy লিঙ্কে চাপলে app-এর ভেতরেই পাতা খোলে, Close চাপলে ফর্মের লেখা থাকে
- [ ] (OTP চালু থাকলে) "Verify your phone number" → code আসে → verify হয়
- [ ] Profile review-এ যায়, status পাতা দেখায়

## ৭. Admin review
- [ ] Reviewer দিয়ে login (two-factor সহ) → Review queue-এ দুটো profile
- [ ] Profile খুললে Contact, Address, Biodata আর "Checks" (phone/ID) দেখায়
- [ ] Reason ছাড়া Reject করা যায় না; দুটোকেই Approve
- [ ] Reviewer নিজের profile approve করতে পারে না

## ৮. খোঁজা ও contact request
- [ ] পুরুষ member শুধু মহিলা profile দেখে, উল্টোটাও
- [ ] District "nadia" (ছোট হাতে) লিখলেও পাওয়া যায়
- [ ] PIN-এ ৫ অঙ্ক লিখলে "Enter all 6 digits"; ৬ অঙ্ক দিলে ঠিক ফল; ভুল PIN-এ ০
- [ ] কোনো কার্ডে phone, email, ঠিকানা বা PIN দেখায় না
- [ ] Contact request পাঠানো → একই profile-এ দ্বিতীয়বার পাঠানো যায় না
- [ ] Free plan-এ সীমার বেশি request আটকায়
- [ ] Super admin → Contact requests → ধাপে ধাপে: Start → প্রথম পক্ষ রাজি → দ্বিতীয় পক্ষকে জিজ্ঞাসা → রাজি → নিশ্চিত → সময় ঠিক → সম্পন্ন
- [ ] ধাপ টপকানো যায় না; call log ও follow-up যোগ হয়; Status history দেখায়

## ৯. ছবি
- [ ] মহিলা member ছবি আপলোড করে → "pending"
- [ ] Admin → Photo review → Approve
- [ ] পুরুষ member profile খুলে "Ask to see photos"
- [ ] মহিলা member → Requests → "Agree"
- [ ] Matchmaker/super admin → Photo access → Allow (যেমন ৭ দিন)
- [ ] পুরুষ member ছবি দেখে, ছবির ওপর নিজের code আর সময় লেখা
- [ ] মহিলা member "Stop access" চাপলে ১ মিনিটের মধ্যে ছবি আর খোলে না
- [ ] Block করলে দুজনেই দুজনকে দেখে না, ছবির অনুমতিও বন্ধ

## ১০. Report, Help, ID, Account
- [ ] Report পাঠানো → Admin → Reports-এ আসে → note লিখে Resolved
- [ ] Help ticket খোলা → Admin → Help tickets → উত্তর → member উত্তর দেখে
- [ ] ID upload (masked Aadhaar) → Admin → ID checks → Open document → Verified → ফাইল Storage থেকে মুছে যায় → কার্ডে "ID verified"
- [ ] Pause → অন্যরা দেখে না → Resume
- [ ] Delete my account → Admin profile খুলে "Erase account" → ছবি ও ID ফাইল মুছে যায়, Supabase Authentication-এ user-টি banned ও email বদলানো

## ১১. Plan
- [ ] Member → Premium চাপলে "Call Admin" দেখায়, কোনো টাকা নেওয়ার পাতা নেই
- [ ] Super admin → profile → transaction ID ছাড়া Activate করা যায় না; ID দিলে হয়
- [ ] Dashboard-এ Premium সংখ্যা বাড়ে

## ১২. নিরাপত্তা যাচাই (Supabase SQL Editor বা REST দিয়ে)
- [ ] Member token দিয়ে `user_contacts_private` অন্যের row পড়া যায় না
- [ ] Member token দিয়ে অন্যের `profile_addresses` পড়া যায় না
- [ ] Two-factor ছাড়া admin token দিয়ে `admin_dashboard_stats` → forbidden
- [ ] Admin → Settings-এ "Admins must use two-factor login" চালু আছে

## ১৩. Android
```bash
npm run build
npm run android:add      # একবারই
npm run android:sync
npm run android:open     # Android Studio খুলবে → Run
```
- [ ] Screenshot নিলে কালো আসে (privacy screen)
- [ ] Recent apps-এ app-এর ছবি দেখায় না
- [ ] Call Admin চাপলে ডায়ালার খোলে, নম্বর বসানো থাকে
- [ ] ছবি ও ID upload ফোনের gallery থেকে কাজ করে
- [ ] App background থেকে ফিরলে login থাকে

## ১৪. প্রকাশের আগে
- [ ] `legal.html`-এর refund নিয়ম (৭ দিন) আর grievance সময় আপনার ব্যবসার সাথে মেলে; একজন আইনজীবীকে দেখিয়ে নিন
- [ ] Play Store: app-এর ভেতরে "Admin-কে ফোন করে টাকা দিন" Google Play-এর billing নিয়মে আটকাতে পারে, জমা দেওয়ার আগে দেখে নিন
- [ ] Play Console-এর Data safety ফর্ম: name, phone, email, photos, ID collect করা হয়
- [ ] Supabase backup চালু (Pro plan) আর একবার restore করে দেখা
- [ ] আসল project-এ আলাদা করে `db push` আর ধাপ ৩–৫

## ১৫. ডিসেম্বর ২০২৬-এর সংশোধন ও নতুন ফিচার
পুরোনো database-এ শুধু `supabase/setup-parts/part5.sql` একবার চালান (বা `npx supabase db push`)।
- [ ] Admin: deleted বা deletion requested profile খুললে Approve/Reject বোতাম নেই, সতর্কবার্তা দেখায়
- [ ] Member B, member A-কে block করলে A-র খোলা request "closed" হয়ে যায়
- [ ] Suspend করা member-এর request-এ Admin "Start review" চাপলে আটকায়, শুধু Close চলে
- [ ] Discover-এ বয়স আজকের তারিখে জন্মতারিখ থেকে আসে; "Sort by: Newest first" কাজ করে; ৭ দিনের নতুন profile-এ "New" লেখা
- [ ] Shortlist-এ "Add a private note" → লিখে Save → আবার খুললে দেখায়
- [ ] My profile → "When can Admin contact you?" ভরে Save → Admin-এর Contact request-এ "Availability" দেখায়
- [ ] Request পাঠানোর ফর্মে "Contact me by" আগে থেকে ওই পছন্দ নিয়ে আসে
- [ ] My profile-এ "Profile strength" শতাংশ আর পরের ৩টে কাজ দেখায়
- [ ] ১৪ দিন পেরোনো request member-এর Requests-এ "expired" দেখায়, Call/Cancel বোতাম থাকে না
- [ ] Admin Dashboard-এ "Past expiry" > 0 হলে "Mark N expired" বোতাম → চাপলে সংখ্যা ০ হয়, member notification পায়
- [ ] ভুল হলে লাল বাক্সে সহজ ভাষায় লেখা আসে (যেমন "You already have an open request for this profile.")
