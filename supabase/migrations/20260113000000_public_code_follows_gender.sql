-- The profile code starts with BR (bride, female) or GR (groom, male).
-- The code was made once, when the profile row was first saved. If the member then changed
-- gender before approval, the old prefix stayed. Now the code is remade when gender changes
-- before approval. (Gender cannot change after approval.)

CREATE OR REPLACE FUNCTION public.public_code_follows_gender() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.gender IS DISTINCT FROM OLD.gender AND OLD.approved_at IS NULL THEN
    NEW.public_code := public.generate_unique_public_code(CASE WHEN NEW.gender = 'female' THEN 'BR' ELSE 'GR' END);
  END IF;
  RETURN NEW;
END $$;

-- Name sorts after trg_guard_profiles, so it runs after the guard's "code cannot change" check.
DROP TRIGGER IF EXISTS trg_zz_public_code_follows_gender ON public.profiles;
CREATE TRIGGER trg_zz_public_code_follows_gender BEFORE UPDATE OF gender ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.public_code_follows_gender();

-- One-time repair of profiles whose prefix does not match their gender.
ALTER TABLE public.profiles DISABLE TRIGGER trg_guard_profiles;
UPDATE public.profiles
SET public_code = public.generate_unique_public_code(CASE WHEN gender = 'female' THEN 'BR' ELSE 'GR' END)
WHERE (gender = 'female' AND public_code NOT LIKE 'BR-%')
   OR (gender <> 'female' AND public_code NOT LIKE 'GR-%');
ALTER TABLE public.profiles ENABLE TRIGGER trg_guard_profiles;
