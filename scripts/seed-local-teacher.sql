-- ============================================================================
-- LOCAL-ONLY seed: make an existing local test account an approved adult
-- teacher + operator, so the authoring/operator screens can be tried
-- before age registration (T060) and teacher application flows are live.
--
-- NEVER run this against production. It refuses to run unless BOTH:
--   1. the session flag manjam.local_seed is set to '1', and
--   2. the database server address is local (unix socket / loopback /
--      docker bridge), which a hosted production database is not.
--
-- Usage (local Supabase from `npx supabase start`, account already signed
-- up in the app with this email):
--
--   docker exec -i supabase_db_manjam psql -U postgres -d postgres \
--     -v email='you@example.com' -v dob='2000-01-01' \
--     -c "SET manjam.local_seed = '1'" \
--     -f - < scripts/seed-local-teacher.sql
--
-- Idempotent: safe to re-run. DOB is only written if none exists yet
-- (demographics are immutable in the real flow).
-- ============================================================================

SELECT set_config('manjam.seed_email', :'email', false);
SELECT set_config('manjam.seed_dob', :'dob', false);

DO $$
DECLARE
  v_addr inet := inet_server_addr();
BEGIN
  IF current_setting('manjam.local_seed', true) IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'seed-local-teacher: refusing to run without SET manjam.local_seed = ''1'' (local only)';
  END IF;
  IF v_addr IS NOT NULL
     AND v_addr::text NOT LIKE '127.%'
     AND v_addr::text NOT LIKE '172.%'
     AND v_addr::text NOT LIKE '192.168.%'
     AND v_addr <> '::1'::inet THEN
    RAISE EXCEPTION 'seed-local-teacher: refusing to run against non-local database server %', v_addr;
  END IF;
END $$;

DO $$
DECLARE
  v_user_id uuid;
  v_terms text;
BEGIN
  SELECT id INTO v_user_id FROM auth.users WHERE lower(email) = lower(current_setting('manjam.seed_email'));
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'seed-local-teacher: no auth user with email % — sign up in the local app first', current_setting('manjam.seed_email');
  END IF;
  IF current_setting('manjam.seed_dob')::date > CURRENT_DATE - interval '18 years' THEN
    RAISE EXCEPTION 'seed-local-teacher: dob % is not an adult', current_setting('manjam.seed_dob');
  END IF;

  INSERT INTO private.user_demographics (user_id, date_of_birth)
  VALUES (v_user_id, current_setting('manjam.seed_dob')::date)
  ON CONFLICT (user_id) DO NOTHING;

  SELECT value #>> '{}' INTO v_terms FROM public.configuration
  WHERE key = 'teacher_terms_version';
  INSERT INTO public.teacher_terms_acceptances (teacher_user_id, terms_version)
  VALUES (v_user_id, COALESCE(v_terms, 'placeholder-v1'))
  ON CONFLICT DO NOTHING;

  INSERT INTO public.teacher_approvals (teacher_user_id, status, reviewed_at)
  VALUES (v_user_id, 'approved', now())
  ON CONFLICT (teacher_user_id) DO UPDATE
    SET status = 'approved', reviewed_at = now(), decision_reason = NULL;

  INSERT INTO public.operator_capabilities (user_id)
  VALUES (v_user_id)
  ON CONFLICT DO NOTHING;

  RAISE NOTICE 'seed-local-teacher: % is now an approved adult teacher + operator (local only)', current_setting('manjam.seed_email');
END $$;
