-- Lets a super admin switch off screenshot blocking while testing. On by default.
INSERT INTO public.feature_flags (key, enabled) VALUES ('screenshot_protection', true)
ON CONFLICT (key) DO NOTHING;
