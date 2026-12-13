-- Help and grievance tickets: members open them, staff answer and close them.
ALTER TABLE public.grievance_tickets ADD COLUMN IF NOT EXISTS resolution_note text;
CREATE INDEX IF NOT EXISTS idx_grievances_open ON public.grievance_tickets (sla_due_at) WHERE status IN ('open', 'in_progress');
CREATE INDEX IF NOT EXISTS idx_grievances_user ON public.grievance_tickets (user_id, created_at DESC);

CREATE OR REPLACE FUNCTION public.guard_grievance_insert() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  NEW.ticket_code := public.generate_unique_public_code('GT');
  IF auth.uid() IS NOT NULL AND NOT public.is_staff() THEN
    NEW.user_id := auth.uid();
    NEW.status := 'open';
    NEW.assigned_to := NULL;
    NEW.resolved_at := NULL;
    NEW.resolution_note := NULL;
    IF length(btrim(NEW.subject)) < 3 OR length(btrim(NEW.description)) < 10 THEN
      RAISE EXCEPTION 'details_required: add a subject and describe the problem (at least 10 characters)';
    END IF;
    IF (SELECT count(*) FROM public.grievance_tickets WHERE user_id = auth.uid() AND status IN ('open', 'in_progress')) >= 5 THEN
      RAISE EXCEPTION 'ticket_limit: you already have 5 open tickets';
    END IF;
  END IF;
  NEW.subject := left(btrim(NEW.subject), 120);
  NEW.description := left(btrim(NEW.description), 2000);
  NEW.sla_due_at := now() + make_interval(hours => COALESCE(
    (SELECT target_hours FROM public.sla_policies WHERE key = 'grievance_response'), 48));
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_guard_grievance_insert ON public.grievance_tickets;
CREATE TRIGGER trg_guard_grievance_insert BEFORE INSERT ON public.grievance_tickets
FOR EACH ROW EXECUTE FUNCTION public.guard_grievance_insert();

-- Staff change tickets only through this function, so every change is audited.
DROP POLICY IF EXISTS "grievance_update_staff" ON public.grievance_tickets;

CREATE OR REPLACE FUNCTION public.admin_update_grievance(p_id uuid, p_status text, p_note text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  t public.grievance_tickets;
  v_note text := NULLIF(btrim(COALESCE(p_note, '')), '');
BEGIN
  SELECT * INTO t FROM public.grievance_tickets WHERE id = p_id FOR UPDATE;
  IF NOT public.is_staff() OR t.id IS NULL OR t.user_id = auth.uid() THEN
    RAISE EXCEPTION 'forbidden: you cannot handle this ticket' USING ERRCODE = '42501';
  END IF;
  IF p_status NOT IN ('in_progress', 'resolved', 'closed') THEN RAISE EXCEPTION 'invalid_status'; END IF;
  IF p_status IN ('resolved', 'closed') AND v_note IS NULL THEN
    RAISE EXCEPTION 'note_required: write the answer the member will see';
  END IF;
  UPDATE public.grievance_tickets SET status = p_status, assigned_to = auth.uid(), updated_at = now(),
    resolution_note = COALESCE(left(v_note, 2000), resolution_note),
    resolved_at = CASE WHEN p_status IN ('resolved', 'closed') THEN now() ELSE NULL END
  WHERE id = p_id;
  INSERT INTO public.audit_logs(actor_id, action, entity_type, entity_id, details)
  VALUES (auth.uid(), 'grievance_' || p_status, 'grievance_ticket', p_id, jsonb_build_object('note', v_note));
END $$;
REVOKE ALL ON FUNCTION public.admin_update_grievance(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_grievance(uuid, text, text) TO authenticated;
