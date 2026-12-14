-- Supabase Auth ignores an empty phone in an admin update, so the closed account would keep the number.
-- The close-account Edge Function calls this with the service role after the data was erased.
CREATE OR REPLACE FUNCTION public.clear_deleted_auth_phone(p_profile uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_profile AND status = 'deleted') THEN
    RAISE EXCEPTION 'not_erased: erase the member data first';
  END IF;
  UPDATE auth.users SET phone = NULL, phone_confirmed_at = NULL WHERE id = p_profile;
END $$;
REVOKE ALL ON FUNCTION public.clear_deleted_auth_phone(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.clear_deleted_auth_phone(uuid) TO service_role;
