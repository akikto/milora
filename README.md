# MiLora

## চালানোর ধাপ
দরকার: Node.js 24 বা নতুন (Android-এর Capacitor CLI-র জন্য)। Database-এর জন্য Supabase project।

১. `.env.example` কপি করে `.env` বানান, Supabase URL আর anon key বসান।

২. Database তুলুন:

```bash
npx supabase init
npx supabase login
npx supabase link --project-ref YOUR_PROJECT_REF
npx supabase db push
```

৩. অ্যাপ চালান:

```bash
npm install
npm run dev
```

৪. Android:

```bash
npm run android:add    # একবারই
npm run android:sync
npm run android:open
```

## Admin Dashboard

```bash
cd admin
cp .env.example .env    # URL ও anon key বসান
npm install
npm run dev             # http://localhost:5174
```

প্রথম Admin: অ্যাপে sign up করার পর Supabase SQL Editor-এ:

```sql
INSERT INTO public.user_roles (user_id, role)
SELECT id, 'super_admin' FROM auth.users WHERE email = 'YOUR_EMAIL';
```

## এখন যা আছে
Sign up, login, registration, review status, plan বাছাই (Call Admin), Admin profile review, Admin-এর হাতে plan চালু, Android screenshot আটকানো, profile খোঁজা (State, District, PIN, বয়স, উচ্চতা, বৈবাহিক অবস্থা, শিক্ষা, পেশা, মাতৃভাষা; ২০টা করে), Shortlist, Contact Request, Call Admin, ছবি আপলোড (Admin review-এর পর, অনুমতি ছাড়া কেউ দেখতে পায় না), ছবি দেখার অনুরোধ (মালিক রাজি + Admin অনুমতি, যেকোনো সময় বন্ধ করা যায়), Report, Block/Unblock, profile pause/resume, account মোছার অনুরোধ, Help ticket (Admin-এর উত্তর member দেখতে পায়), phone OTP যাচাই, ID যাচাই, policy পাতা (`public/legal.html`), confirm-না-হওয়া email-এ আবার link পাঠানো।

Admin: Dashboard (সংখ্যা ও কাজের তালিকা), Review queue, Member search (phone/email/PIN দিয়ে খোঁজা শুধু super_admin, log হয়), Contact requests (ধাপে ধাপে সম্মতি, call log, status history), Follow-ups, Photo review, Photo access, Reports, Help tickets (৪৮ ঘণ্টার SLA), ID checks, account মোছা, Settings (switch, Admin-এর নম্বর, staff role)। সব Admin-কে two-factor login (authenticator app) করতে হয়।

নতুন (ডিসেম্বর ২০২৬): Admin কখন ফোন করবে তার দিন-সময় ও পছন্দের মাধ্যম, Profile strength চেকলিস্ট, Shortlist-এ নিজের গোপন note, Discover-এ "Newest first" ও "New" চিহ্ন, Admin Dashboard থেকে মেয়াদ পেরোনো সব request একসাথে বন্ধ করা। In-app notification, saved search, partner preference ফিল্টার, payment ও refund ইতিহাস আগেই আছে।

## Plan চালু করা
টাকা bank/UPI app-এ যাচাই করে Admin Dashboard-এ profile খুলুন, transaction ID লিখে Activate চাপুন (শুধু super_admin)।

## এখনো যা নেই
Push বা SMS notification (Firebase/SMS service লাগবে), match score (ইচ্ছে করেই রাখা হয়নি)।
`docs/pending-modules/` এর পুরোনো Razorpay file চালাবেন না।

## আপডেট করা (আগে থেকে database চালু থাকলে)
`npx supabase db push` চালান, অথবা Supabase SQL Editor-এ শুধু `supabase/setup-parts/part5.sql` একবার চালান। নতুন project-এ আগের মতো `ALL_IN_ONE.sql` বা part 1–5।
বয়স প্রতিদিন নিজে থেকে ঠিক রাখতে চাইলে Supabase → Database → Extensions থেকে `pg_cron` চালু করে part5 আবার চালান (না করলেও Discover-এ বয়স ঠিক দেখায়; Admin Dashboard খুললেও ঠিক হয়)।

## ছবি
Migration `20260108000000_photos_reports_blocks.sql` নিজেই private bucket `profile-photos` বানায় (৫ MB, jpg/png/webp)। Bucket কখনো public করবেন না। দেখার link ৬০ সেকেন্ড পরে কাজ করে না, তাই অনুমতি বন্ধ করলে এক মিনিটের মধ্যে ছবি আর খোলে না। দেখার সময় ছবির ওপর দর্শকের code ও সময় লেখা থাকে; এটা পর্দায় বসানো, ছবির ফাইলে নয়। ফাইলেই watermark আর server-এ hash চাইলে পরে একটা Supabase Edge Function লাগবে।

## পরীক্ষা
পুরো চেকলিস্ট: `docs/TESTING_CHECKLIST.md`। Account বন্ধ করার জন্য একবার চালান: `npx supabase functions deploy admin-close-auth-user`।

## মনে রাখবেন
- Supabase-এর `service_role` key কখনো অ্যাপে বসাবেন না।
- অ্যাপে payment gateway নেই।
- Play Store-এ দিলে বাইরে payment করানো নীতিতে আটকাতে পারে।
