-- Members cannot read the review-notes table (it holds reviewer details).
-- This returns only the latest reason for the caller's own profile, so the member knows what to change.
CREATE OR REPLACE FUNCTION public.my_latest_review_note() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, auth AS $$
  SELECT n.reason FROM public.profile_review_notes n
  JOIN public.profiles p ON p.id = n.profile_id
  WHERE n.profile_id = auth.uid() AND p.status IN ('changes_requested', 'rejected') AND n.reason IS NOT NULL
  ORDER BY n.created_at DESC LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.my_latest_review_note() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_latest_review_note() TO authenticated;
