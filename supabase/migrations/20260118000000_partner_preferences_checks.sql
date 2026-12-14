-- Partner preferences already exist (phase 1). They only filter Discover; there is never a match score.
-- Sanity limits so saved ranges always make sense. NOT VALID keeps any older rows untouched.
ALTER TABLE public.partner_preferences DROP CONSTRAINT IF EXISTS partner_prefs_ranges;
ALTER TABLE public.partner_preferences ADD CONSTRAINT partner_prefs_ranges CHECK (
  min_age BETWEEN 18 AND 99 AND max_age BETWEEN 18 AND 99 AND min_age <= max_age
  AND (min_height_cm IS NULL OR min_height_cm BETWEEN 120 AND 230)
  AND (max_height_cm IS NULL OR max_height_cm BETWEEN 120 AND 230)
  AND (min_height_cm IS NULL OR max_height_cm IS NULL OR min_height_cm <= max_height_cm)
  AND cardinality(preferred_districts) <= 20 AND cardinality(preferred_languages) <= 10
  AND (notes IS NULL OR length(notes) <= 500)
) NOT VALID;
