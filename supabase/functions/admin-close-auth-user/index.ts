// Closes the sign-in account of a member whose data was already erased by admin_process_deletion.
// Runs on Supabase servers. The service role key is read from the server environment and never reaches the apps.
// Deploy: npx supabase functions deploy admin-close-auth-user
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
  const authHeader = req.headers.get('Authorization') ?? '';

  // 1. Check the caller with their own token: must be a super admin (with two-factor when required).
  const caller = createClient(url, anonKey, { global: { headers: { Authorization: authHeader } } });
  const { data: isSuper, error: roleError } = await caller.rpc('is_super_admin');
  if (roleError || isSuper !== true) return reply(403, { error: 'forbidden' });

  let profileId = '';
  try {
    profileId = String((await req.json()).profile_id ?? '');
  } catch {
    return reply(400, { error: 'invalid_body' });
  }
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(profileId)) {
    return reply(400, { error: 'invalid_profile_id' });
  }

  // 2. Only accounts already erased in the database can be closed.
  const admin = createClient(url, serviceKey, { auth: { persistSession: false } });
  const { data: profile, error: profileError } = await admin.from('profiles').select('status').eq('id', profileId).maybeSingle();
  if (profileError) return reply(500, { error: profileError.message });
  if (profile?.status !== 'deleted') return reply(409, { error: 'not_erased' });

  // 3. Replace the email and block the sign-in account. The row stays so history keeps its links.
  const { error } = await admin.auth.admin.updateUserById(profileId, {
    email: `deleted-${profileId}@invalid.milora`,
    user_metadata: {},
    ban_duration: '876000h',
  });
  if (error) return reply(500, { error: error.message });
  // 4. Auth ignores an empty phone, so the number is removed in the database.
  const cleared = await admin.rpc('clear_deleted_auth_phone', { p_profile: profileId });
  if (cleared.error) return reply(500, { error: cleared.error.message });
  return reply(200, { ok: true });
});
