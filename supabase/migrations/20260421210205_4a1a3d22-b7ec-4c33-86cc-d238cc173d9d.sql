-- 1) Tighten profile_monthly_points: remove anon/public broad SELECT.
-- Leaderboard uses get_leaderboard() SECURITY DEFINER which bypasses RLS, so UI is unaffected.
DROP POLICY IF EXISTS "allow anon select monthly points" ON public.profile_monthly_points;
DROP POLICY IF EXISTS "enable read access for all users" ON public.profile_monthly_points;

-- Keep the existing "users can view own monthly points" policy (already present).

-- 2) Private 'images' bucket: explicit deny for non-service-role.
-- Service role bypasses RLS, so the external scraper continues to work.
DROP POLICY IF EXISTS "Block client read on images bucket" ON storage.objects;
CREATE POLICY "Block client read on images bucket"
ON storage.objects
FOR SELECT
TO authenticated, anon
USING (bucket_id <> 'images');

DROP POLICY IF EXISTS "Block client write on images bucket" ON storage.objects;
CREATE POLICY "Block client write on images bucket"
ON storage.objects
FOR INSERT
TO authenticated, anon
WITH CHECK (bucket_id <> 'images');

DROP POLICY IF EXISTS "Block client update on images bucket" ON storage.objects;
CREATE POLICY "Block client update on images bucket"
ON storage.objects
FOR UPDATE
TO authenticated, anon
USING (bucket_id <> 'images');

DROP POLICY IF EXISTS "Block client delete on images bucket" ON storage.objects;
CREATE POLICY "Block client delete on images bucket"
ON storage.objects
FOR DELETE
TO authenticated, anon
USING (bucket_id <> 'images');

-- 3) Lock search_path on functions missing it (linter fix, no behavior change).
-- Omitir cualquier función que no esté presente localmente.
DO $$
DECLARE
  fn TEXT;
  signatures TEXT[] := ARRAY[
    'public.setup_cron_extensions()',
    'public.get_week_start(date)',
    'public.ensure_user_streak(uuid)',
    'public.handle_updated_at()',
    'public.create_publish_posts_cron_job()',
    'public.trigger_daily_streak_checker()',
    'public.schedule_linkedin_token_maintenance()',
    'public.enable_push_notifications(uuid)',
    'public.disable_push_notifications(uuid)',
    'public.get_push_registration_status(uuid)',
    'public."trigger-fetch-ses-news"()',
    'public.trigger_publish_scheduled_posts()',
    'public.publish_scheduled_posts()',
    'public.trigger_delete_old_articles()',
    'public.ensure_user_goal(uuid)',
    'public.touch_updated_at()',
    'public.update_profile_current_month_points()',
    'public.trigger_extract_sources()',
    'public.trigger_specialized_fetch()',
    'public.schedule_publish_posts_cron()',
    'public.trigger_fetch_trusted_articles()'
  ];
BEGIN
  FOREACH fn IN ARRAY signatures LOOP
    BEGIN
      EXECUTE format('ALTER FUNCTION %s SET search_path = public;', fn);
    EXCEPTION
      WHEN undefined_function THEN
        RAISE NOTICE 'Se omite el ajuste de search_path; función inexistente %', fn;
    END;
  END LOOP;
END $$;