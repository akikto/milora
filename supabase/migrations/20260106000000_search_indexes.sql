-- Indexes that support the Discover filters (server-side search with pagination).
CREATE INDEX IF NOT EXISTS idx_profiles_search_location ON public.profiles (state, district) WHERE status = 'approved';
CREATE INDEX IF NOT EXISTS idx_profiles_search_age ON public.profiles (age_years) WHERE status = 'approved';
CREATE INDEX IF NOT EXISTS idx_biodata_height ON public.profile_biodata (height_cm);
CREATE INDEX IF NOT EXISTS idx_biodata_marital ON public.profile_biodata (marital_status);
CREATE INDEX IF NOT EXISTS idx_addresses_pin ON public.profile_addresses (pin_code);
