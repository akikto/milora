// Lets someone who signed up but never created a profile delete their sign-in account themselves.
// Members with a profile ask for deletion in the app instead, and a super admin erases their data.
// Runs on Supabase servers. The service role key is read from the server environment and never reaches the apps.
import { createClient } from 'npm:@supabase/supabase-js@2.49.4';

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const reply = (status: number, body: Record<string, unknown>) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, 'Content-Type': 'application/json' } });

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return reply(405, { error: 'method_not_allowed' });

  const url = Deno.env.get('SUPABASE_URL')!;
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY')!;
  const serviceKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;

  // 1. Who is asking: read from their own sign-in token.
  const caller = createClient(url, anonKey, { global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } } });
  const { data: who, error: whoError } = await caller.auth.getUser();
  if (whoError || !who.user) return reply(401, { error: 'not_signed_in' });
  const uid = who.user.id;

  // 2. Only accounts with no profile and no staff role can be removed this way.
  const admin = createClient(url, serviceKey, { auth: { persistSession: false } });
  const [profile, role] = await Promise.all([
    admin.from('profiles').select('id').eq('id', uid).maybeSingle(),
    admin.from('user_roles').select('role').eq('user_id', uid).maybeSingle(),
  ]);
  if (profile.error || role.error) return reply(500, { error: (profile.error ?? role.error)!.message });
  if (profile.data) return reply(409, { error: 'profile_exists' });
  if (role.data && role.data.role !== 'member') return reply(403, { error: 'staff_account' });

  // 3. Remove the sign-in account and any half-saved private details.
  await admin.from('user_contacts_private').delete().eq('user_id', uid);
  const { error } = await admin.auth.admin.deleteUser(uid);
  if (error) return reply(500, { error: error.message });
  return reply(200, { ok: true });
});
