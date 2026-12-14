-- 1. The profile card shows the full public biodata. New columns are added at the end of the view.
CREATE OR REPLACE VIEW public.public_profile_cards
WITH (security_barrier = true, security_invoker = false) AS
SELECT
  p.id,
  p.public_code,
  p.display_name,
  p.gender,
  p.age_years,
  p.status,
  p.kyc_verified,
  p.country,
  p.state,
  p.district,
  p.city_town,
  p.locality_public,
  p.has_approved_photo,
  b.height_cm,
  b.marital_status,
  b.mother_tongue,
  b.spoken_languages,
  b.highest_qualification,
  b.occupation,
  b.employment_type,
  b.job_location,
  b.family_type,
  b.marriage_timeline,
  CASE WHEN b.show_community THEN b.community_optional ELSE NULL END AS community_public,
  CASE WHEN b.show_astro THEN b.astro_optional ELSE NULL END AS astro_public,
  b.institution,
  b.siblings_summary,
  b.food_preference,
  b.hobbies,
  b.about_me,
  b.future_plans,
  b.expectations
FROM public.profiles p
LEFT JOIN public.profile_biodata b ON b.profile_id = p.id
WHERE auth.uid() IS NOT NULL AND (p.id = auth.uid() OR public.is_staff()
  OR (p.status = 'approved' AND NOT public.is_blocked_between(auth.uid(), p.id)
    AND EXISTS (SELECT 1 FROM public.profiles me WHERE me.id = auth.uid() AND me.status = 'approved' AND me.gender <> p.gender)));

REVOKE ALL ON public.public_profile_cards FROM anon, authenticated;
GRANT SELECT ON public.public_profile_cards TO authenticated;

-- 2. Members cannot put phone numbers, emails or links in text other members can read.
-- Approved members can edit these fields without a new review, so the check runs on every save.
CREATE OR REPLACE FUNCTION public.has_contact_info(p_text text) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = public AS $$
  SELECT p_text IS NOT NULL AND (
    regexp_replace(p_text, '[\s().+-]', '', 'g') ~ '\d{10,}'
    OR p_text ~* '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}'
    OR p_text ~* '(https?://|www\.|wa\.me|t\.me|instagram\.com|facebook\.com)'
  );
$$;

CREATE OR REPLACE FUNCTION public.block_contact_info_in_biodata() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
DECLARE
  v_field text;
  v_value text;
BEGIN
  IF auth.uid() IS NULL OR public.is_staff() THEN RETURN NEW; END IF;
  FOR v_field, v_value IN VALUES
    ('About me', NEW.about_me), ('Hobbies', NEW.hobbies), ('Future plans', NEW.future_plans),
    ('Partner expectations', NEW.expectations), ('Siblings', NEW.siblings_summary),
    ('Food preference', NEW.food_preference), ('Institution', NEW.institution),
    ('Occupation', NEW.occupation), ('Job location', NEW.job_location), ('Family type', NEW.family_type),
    ('Marriage timeline', NEW.marriage_timeline), ('Qualification', NEW.highest_qualification),
    ('Community', NEW.community_optional), ('Astrology', NEW.astro_optional)
  LOOP
    IF public.has_contact_info(v_value) THEN
      RAISE EXCEPTION 'contact_info_not_allowed: Remove phone numbers, emails and links from "%". Contact is shared only through Admin.', v_field;
    END IF;
  END LOOP;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS trg_block_contact_info_biodata ON public.profile_biodata;
CREATE TRIGGER trg_block_contact_info_biodata BEFORE INSERT OR UPDATE ON public.profile_biodata
FOR EACH ROW EXECUTE FUNCTION public.block_contact_info_in_biodata();

CREATE OR REPLACE FUNCTION public.block_contact_info_in_profile() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, auth AS $$
BEGIN
  IF auth.uid() IS NULL OR public.is_staff() THEN RETURN NEW; END IF;
  IF public.has_contact_info(NEW.display_name) OR public.has_contact_info(NEW.locality_public) THEN
    RAISE EXCEPTION 'contact_info_not_allowed: Remove phone numbers, emails and links from your display name and locality.';
  END IF;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS trg_block_contact_info_profile ON public.profiles;
CREATE TRIGGER trg_block_contact_info_profile BEFORE INSERT OR UPDATE OF display_name, locality_public ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.block_contact_info_in_profile();
