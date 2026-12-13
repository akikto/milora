-- Plans are paid outside the app. A super admin activates them after verifying the payment.
CREATE OR REPLACE FUNCTION public.admin_set_plan(p_profile_id uuid, p_tier public.membership_tier, p_payment_ref text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_days int;
  v_ref text := NULLIF(btrim(COALESCE(p_payment_ref, '')), '');
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_super_admin() OR auth.uid() = p_profile_id THEN
    RAISE EXCEPTION 'forbidden: only a super admin can set another member''s plan' USING ERRCODE = '42501';
  END IF;
  IF p_tier <> 'free' AND v_ref IS NULL THEN
    RAISE EXCEPTION 'reference_required: enter the payment transaction ID';
  END IF;
  SELECT validity_days INTO v_days FROM public.membership_plans WHERE tier = p_tier;
  UPDATE public.subscriptions SET status = 'cancelled' WHERE user_id = p_profile_id AND status = 'active';
  IF p_tier <> 'free' THEN
    INSERT INTO public.subscriptions(user_id, tier, status, source, ends_at)
    VALUES (p_profile_id, p_tier, 'active', 'admin_grant', now() + make_interval(days => v_days));
  END IF;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'plan_set', 'profile', p_profile_id, jsonb_build_object('tier', p_tier, 'payment_ref', v_ref));
END $$;
REVOKE ALL ON FUNCTION public.admin_set_plan(uuid, public.membership_tier, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_set_plan(uuid, public.membership_tier, text) TO authenticated;
