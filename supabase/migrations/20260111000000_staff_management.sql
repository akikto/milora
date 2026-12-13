-- Staff management for the super admin: list staff, give or remove a role by email.

CREATE OR REPLACE FUNCTION public.admin_list_staff() RETURNS TABLE (user_id uuid, email text, role public.app_role, assigned_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF NOT public.is_super_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  RETURN QUERY SELECT r.user_id, u.email::text, r.role, r.updated_at
    FROM public.user_roles r JOIN auth.users u ON u.id = r.user_id
    WHERE r.role <> 'member' ORDER BY r.role, u.email;
END $$;

CREATE OR REPLACE FUNCTION public.admin_set_role(p_email text, p_role public.app_role) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_user uuid;
BEGIN
  IF NOT public.is_super_admin() THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT id INTO v_user FROM auth.users WHERE lower(email) = lower(btrim(p_email));
  IF v_user IS NULL THEN RAISE EXCEPTION 'not_found: no account with this email; ask the person to sign up first'; END IF;
  IF v_user = auth.uid() THEN RAISE EXCEPTION 'forbidden: you cannot change your own role' USING ERRCODE = '42501'; END IF;
  IF p_role = 'member' THEN
    DELETE FROM public.user_roles WHERE user_id = v_user;
  ELSE
    INSERT INTO public.user_roles(user_id, role, assigned_by) VALUES (v_user, p_role, auth.uid())
    ON CONFLICT (user_id) DO UPDATE SET role = excluded.role, assigned_by = excluded.assigned_by, updated_at = now();
  END IF;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'role_set', 'user', v_user, jsonb_build_object('role', p_role));
END $$;

REVOKE ALL ON FUNCTION public.admin_list_staff() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_list_staff() TO authenticated;
REVOKE ALL ON FUNCTION public.admin_set_role(text, public.app_role) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_set_role(text, public.app_role) TO authenticated;
