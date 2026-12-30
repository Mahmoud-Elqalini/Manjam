-- T007/T010: real-database integration probes for the course-material RPCs in
-- migration 0026. The harness wraps this file in one transaction and rolls it
-- back. Run only against a local/test Supabase database after migrations
-- 0001..0026 have been applied in order. Never run against production.
--
-- Actors:
--   owner      08000000-0000-4000-8000-000000000101 (approved teacher)
--   other      08000000-0000-4000-8000-000000000102 (approved, not owner)
--   operator   08000000-0000-4000-8000-000000000103 (operator capability)
--   unapproved 08000000-0000-4000-8000-000000000104 (pending teacher)

CREATE OR REPLACE FUNCTION pg_temp.case_pass(p_case text, p_detail text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE NOTICE 'CASE_RESULT|%|PASS|%', p_case, p_detail;
END;
$$;

CREATE OR REPLACE FUNCTION pg_temp.assert_true(p_case text, p_condition boolean, p_detail text)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  IF p_condition IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'CASE_FAIL|%|%', p_case, p_detail;
  END IF;
  PERFORM pg_temp.case_pass(p_case, p_detail);
END;
$$;

CREATE OR REPLACE FUNCTION pg_temp.assert_envelope(
  p_case text,
  p_envelope jsonb,
  p_ok boolean,
  p_error_code text DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  IF (p_envelope ->> 'ok')::boolean IS DISTINCT FROM p_ok THEN
    RAISE EXCEPTION 'CASE_FAIL|%|expected ok=% envelope=%', p_case, p_ok, p_envelope;
  END IF;
  IF p_error_code IS NOT NULL AND p_envelope ->> 'error_code' IS DISTINCT FROM p_error_code THEN
    RAISE EXCEPTION 'CASE_FAIL|%|expected error_code=% envelope=%', p_case, p_error_code, p_envelope;
  END IF;
  PERFORM pg_temp.case_pass(p_case, 'envelope=' || p_envelope::text);
END;
$$;

-- ---------------------------------------------------------------------------
-- Fixture (as the migration/test superuser; rolled back by the harness).
-- ---------------------------------------------------------------------------


-- Server-side transition wrapper: routes verify R2, then call as service_role.
CREATE OR REPLACE FUNCTION pg_temp.srv_material_transition(p_asset uuid, p_state text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v jsonb; v_sub text := current_setting('request.jwt.claim.sub', true);
  v_claims text := current_setting('request.jwt.claims', true);
BEGIN
  PERFORM set_config('role', 'service_role', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claims', '{"role":"service_role"}', true);
  v := public.course_material_transition_upload(p_asset, p_state);
  PERFORM set_config('role', 'authenticated', true);
  PERFORM set_config('request.jwt.claim.sub', COALESCE(v_sub,''), true);
  PERFORM set_config('request.jwt.claims', COALESCE(v_claims,'{}'), true);
  RETURN v;
END; $$;
CREATE OR REPLACE FUNCTION pg_temp.srv_material_finish_delete(p_asset uuid)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v jsonb; v_sub text := current_setting('request.jwt.claim.sub', true);
  v_claims text := current_setting('request.jwt.claims', true);
BEGIN
  PERFORM set_config('role', 'service_role', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claims', '{"role":"service_role"}', true);
  v := public.course_material_finish_delete(p_asset);
  PERFORM set_config('role', 'authenticated', true);
  PERFORM set_config('request.jwt.claim.sub', COALESCE(v_sub,''), true);
  PERFORM set_config('request.jwt.claims', COALESCE(v_claims,'{}'), true);
  RETURN v;
END; $$;

INSERT INTO auth.users (id, email) VALUES
  ('08000000-0000-4000-8000-000000000101', 'material-owner@example.test'),
  ('08000000-0000-4000-8000-000000000102', 'material-other@example.test'),
  ('08000000-0000-4000-8000-000000000103', 'material-operator@example.test'),
  ('08000000-0000-4000-8000-000000000104', 'material-unapproved@example.test')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.teacher_approvals (teacher_user_id, status, reviewed_by, reviewed_at) VALUES
  ('08000000-0000-4000-8000-000000000101', 'approved', '08000000-0000-4000-8000-000000000103', now()),
  ('08000000-0000-4000-8000-000000000102', 'approved', '08000000-0000-4000-8000-000000000103', now()),
  ('08000000-0000-4000-8000-000000000104', 'pending', NULL, NULL)
ON CONFLICT (teacher_user_id) DO UPDATE
SET status = EXCLUDED.status, reviewed_by = EXCLUDED.reviewed_by, reviewed_at = EXCLUDED.reviewed_at;

INSERT INTO public.operator_capabilities (user_id, granted_by)
VALUES ('08000000-0000-4000-8000-000000000103', NULL)
ON CONFLICT (user_id) DO NOTHING;

INSERT INTO private.user_demographics (user_id, date_of_birth) VALUES
  ('08000000-0000-4000-8000-000000000101', '1990-01-01'),
  ('08000000-0000-4000-8000-000000000102', '1990-01-01'),
  ('08000000-0000-4000-8000-000000000104', '1990-01-01')
ON CONFLICT (user_id) DO UPDATE SET date_of_birth = EXCLUDED.date_of_birth;
INSERT INTO public.teacher_terms_acceptances (teacher_user_id, terms_version) VALUES
  ('08000000-0000-4000-8000-000000000101', 'placeholder-v1'),
  ('08000000-0000-4000-8000-000000000102', 'placeholder-v1'),
  ('08000000-0000-4000-8000-000000000104', 'placeholder-v1')
ON CONFLICT DO NOTHING;

INSERT INTO public.courses (
  id, owner_id, title, price_piasters, access_duration_months, status, deleted_at
) VALUES
  ('08000000-0000-4000-8000-000000000201', '08000000-0000-4000-8000-000000000101', 'Material owner course', 1000, 6, 'draft', NULL),
  ('08000000-0000-4000-8000-000000000202', '08000000-0000-4000-8000-000000000104', 'Unapproved course', 1000, 6, 'draft', NULL),
  ('08000000-0000-4000-8000-000000000203', '08000000-0000-4000-8000-000000000101', 'Taken down course', 1000, 6, 'taken_down', NULL),
  ('08000000-0000-4000-8000-000000000204', '08000000-0000-4000-8000-000000000101', 'Deleted course', 1000, 6, 'draft', now())
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.configuration (key, value) VALUES
  ('uploads_enabled', 'true'::jsonb),
  ('max_material_bytes', '1024'::jsonb),
  ('max_pending_material_uploads_per_teacher', '2'::jsonb)
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;

-- ---------------------------------------------------------------------------
-- Grant matrix and schema/table closure.
-- ---------------------------------------------------------------------------

DO $$
DECLARE
  user_rpc text;
  cleanup_rpc text;
BEGIN
  FOREACH user_rpc IN ARRAY ARRAY[
    'public.course_material_begin_upload(uuid,text,text,text,bigint,boolean)',
    'public.course_material_fail_upload(uuid)',
    'public.course_material_get_for_completion(uuid)',
    'public.course_material_get_for_download(uuid)',
    'public.course_material_begin_delete(uuid)'
  ] LOOP
    PERFORM pg_temp.assert_true(
      'T007.grants.user_rpc_authenticated_only',
      has_function_privilege('authenticated', user_rpc, 'EXECUTE')
        AND NOT has_function_privilege('anon', user_rpc, 'EXECUTE')
        AND NOT has_function_privilege('service_role', user_rpc, 'EXECUTE'),
      user_rpc || ' is executable by authenticated only');
  END LOOP;

  FOREACH cleanup_rpc IN ARRAY ARRAY[
    'public.course_material_claim_stale_uploads(timestamptz,integer)',
    'public.course_material_finish_stale_cleanup(uuid)',
    'public.course_material_transition_upload(uuid,text)',
    'public.course_material_finish_delete(uuid)'
  ] LOOP
    PERFORM pg_temp.assert_true(
      'T007.grants.cleanup_service_role_only',
      has_function_privilege('service_role', cleanup_rpc, 'EXECUTE')
        AND NOT has_function_privilege('authenticated', cleanup_rpc, 'EXECUTE')
        AND NOT has_function_privilege('anon', cleanup_rpc, 'EXECUTE'),
      cleanup_rpc || ' is executable by service_role only');
  END LOOP;

  PERFORM pg_temp.assert_true(
    'T007.grants.private_schema_usage',
    has_schema_privilege('authenticated', 'private', 'USAGE')
      AND NOT has_schema_privilege('anon', 'private', 'USAGE'),
    'authenticated keeps private-schema USAGE for pre-existing helpers; anon does not');
  PERFORM pg_temp.assert_true(
    'T007.grants.private_helpers_closed',
    NOT has_function_privilege('authenticated', 'private.course_material_config_bigint(text,bigint)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'private.course_material_is_operator(uuid)', 'EXECUTE')
      AND NOT has_function_privilege('service_role', 'private.course_material_config_bigint(text,bigint)', 'EXECUTE')
      AND NOT has_function_privilege('service_role', 'private.course_material_is_operator(uuid)', 'EXECUTE'),
    'material private helpers are not directly executable by client or service roles');
  PERFORM pg_temp.assert_true(
    'T007.grants.phase1_tables_closed',
    NOT has_table_privilege('authenticated', 'public.course_assets', 'SELECT')
      AND NOT has_table_privilege('authenticated', 'public.courses', 'SELECT')
      AND NOT has_table_privilege('authenticated', 'private.user_demographics', 'SELECT')
      AND NOT has_table_privilege('anon', 'public.course_assets', 'SELECT'),
    'Phase 1 tables remain closed to client roles');
  PERFORM pg_temp.assert_true(
    'T007.identity.no_user_id_parameter',
    NOT EXISTS (
      SELECT 1
      FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public'
        AND p.proname LIKE 'course_material_%'
        AND pg_get_function_identity_arguments(p.oid) ILIKE '%user%'
    ),
    'no material RPC accepts a caller-supplied user identity');
END $$;

-- ---------------------------------------------------------------------------
-- Anonymous and unauthenticated denial.
-- ---------------------------------------------------------------------------

SET LOCAL ROLE anon;
SELECT set_config('request.jwt.claim.sub', '', true);
SELECT set_config('request.jwt.claims', '{}', true);
DO $$ BEGIN
  BEGIN
    PERFORM public.course_material_begin_upload(
      '08000000-0000-4000-8000-000000000201',
      'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000301.pdf',
      'lesson.pdf', 'application/pdf', 128, false);
    RAISE EXCEPTION 'CASE_FAIL|T007.anon.begin_deny|anon executed begin_upload';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.anon.begin_deny', 'anon lacks EXECUTE on begin_upload');
  END;
  BEGIN
    PERFORM public.course_material_claim_stale_uploads(now(), 1);
    RAISE EXCEPTION 'CASE_FAIL|T007.anon.cleanup_deny|anon executed cleanup claim';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.anon.cleanup_deny', 'anon lacks EXECUTE on cleanup claim');
  END;
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '', true);
SELECT set_config('request.jwt.claims', '{}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000302.pdf',
    'lesson.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('T007.unauthenticated.begin_deny', v, false, 'unauthenticated');
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- Ownership, approval, and operator-without-ownership denial.
-- ---------------------------------------------------------------------------

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000102', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000102","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; n integer; BEGIN
  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000303.pdf',
    'lesson.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('T007.other.begin_owner_course_deny', v, false, 'not_course_owner');
  BEGIN
    SELECT count(*) INTO n FROM public.course_assets;
    RAISE EXCEPTION 'CASE_FAIL|T007.authenticated.direct_table_deny|direct course_assets select returned % rows', n;
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.authenticated.direct_table_deny', 'direct course_assets select is permission-denied');
  END;
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000104', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000104","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000202',
    'courses/08000000-0000-4000-8000-000000000202/08000000-0000-4000-8000-000000000304.pdf',
    'lesson.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('T007.unapproved.begin_deny', v, false, 'teacher_not_approved');
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000103', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000103","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000305.pdf',
    'lesson.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('T007.operator.begin_without_ownership_deny', v, false, 'not_course_owner');
  BEGIN
    PERFORM public.course_material_claim_stale_uploads(now(), 1);
    RAISE EXCEPTION 'CASE_FAIL|T007.authenticated.cleanup_deny|authenticated executed cleanup claim';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.authenticated.cleanup_deny', 'authenticated lacks EXECUTE on cleanup claim');
  END;
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- Owner validation failures.
-- ---------------------------------------------------------------------------

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000101', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000101","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000306.exe',
    'lesson.exe', 'application/x-msdownload', 128, false);
  PERFORM pg_temp.assert_envelope('T007.owner.unsupported_type_deny', v, false, 'unsupported_material_type');

  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000307.png',
    'lesson.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('T007.owner.extension_mismatch_deny', v, false, 'invalid_object_key');

  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000202',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000308.pdf',
    'lesson.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('T007.owner.key_course_mismatch_deny', v, false, 'invalid_object_key');

  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000309.pdf',
    'lesson.pdf', 'application/pdf', 0, false);
  PERFORM pg_temp.assert_envelope('T007.owner.invalid_size_deny', v, false, 'invalid_material_size');

  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000310.pdf',
    'lesson.pdf', 'application/pdf', 1025, false);
  PERFORM pg_temp.assert_envelope('T007.owner.oversize_deny', v, false, 'material_too_large');
END $$;
RESET ROLE;

UPDATE public.configuration SET value = 'false'::jsonb WHERE key = 'uploads_enabled';
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000101', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000101","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000311.pdf',
    'lesson.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('T007.owner.uploads_disabled_deny', v, false, 'uploads_disabled');
END $$;
RESET ROLE;
UPDATE public.configuration SET value = 'true'::jsonb WHERE key = 'uploads_enabled';

-- ---------------------------------------------------------------------------
-- Owner happy path: begin, completion authorization, ready, download.
-- ---------------------------------------------------------------------------

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000101', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000101","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000312.pdf',
    'lesson.pdf', 'application/pdf', 128, true);
  PERFORM pg_temp.assert_envelope('T007.owner.begin_allow', v, true);
  PERFORM set_config('test_008.asset_a', v ->> 'asset_id', true);
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000102', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000102","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_get_for_completion(current_setting('test_008.asset_a')::uuid);
  PERFORM pg_temp.assert_envelope('T007.other.completion_deny', v, false, 'material_upload_not_allowed');
  PERFORM pg_temp.assert_true('T007.other.completion_key_hidden', NOT (v ? 'provider_object_key'),
    'denied completion response does not expose the object key');
  BEGIN
    PERFORM public.course_material_transition_upload(current_setting('test_008.asset_a')::uuid, 'ready');
    RAISE EXCEPTION 'CASE_FAIL|T007.other.transition_deny|authenticated executed transition';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.other.transition_deny', 'authenticated lacks EXECUTE on transition');
  END;
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000103', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000103","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_get_for_completion(current_setting('test_008.asset_a')::uuid);
  PERFORM pg_temp.assert_envelope('T007.operator.completion_deny', v, false, 'material_upload_not_allowed');
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000101', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000101","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_get_for_completion(current_setting('test_008.asset_a')::uuid);
  PERFORM pg_temp.assert_envelope('T007.owner.completion_allow', v, true);
  PERFORM pg_temp.assert_true('T007.owner.completion_facts',
    v ->> 'provider_object_key' = 'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000312.pdf'
      AND (v ->> 'max_material_bytes')::bigint = 1024,
    'completion returns the authorized key and configured size cap');

  v := pg_temp.srv_material_transition(current_setting('test_008.asset_a')::uuid, 'failed');
  PERFORM pg_temp.assert_envelope('T007.owner.invalid_transition_deny', v, false, 'material_finalize_failed');
  v := pg_temp.srv_material_transition(current_setting('test_008.asset_a')::uuid, 'deleted');
  PERFORM pg_temp.assert_envelope('T007.owner.skip_delete_pending_deny', v, false, 'material_finalize_failed');
  v := pg_temp.srv_material_transition(current_setting('test_008.asset_a')::uuid, 'ready');
  PERFORM pg_temp.assert_envelope('T007.owner.ready_allow', v, true);
  v := pg_temp.srv_material_transition(current_setting('test_008.asset_a')::uuid, 'ready');
  PERFORM pg_temp.assert_envelope('T007.owner.ready_idempotent', v, true);
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000102', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000102","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_get_for_download(current_setting('test_008.asset_a')::uuid);
  PERFORM pg_temp.assert_envelope('T007.other.download_deny', v, false, 'material_access_denied');
  PERFORM pg_temp.assert_true('T007.other.download_key_hidden', NOT (v ? 'provider_object_key'),
    'denied download response does not expose the object key');
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000103', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000103","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_get_for_download(current_setting('test_008.asset_a')::uuid);
  PERFORM pg_temp.assert_envelope('T007.operator.download_allow', v, true);
  PERFORM pg_temp.assert_true('T007.operator.download_facts',
    (v ->> 'is_operator')::boolean AND NOT (v ->> 'is_owner')::boolean,
    'operator download facts identify moderation access, not ownership');
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- Pending-upload cap and fail-upload ownership.
-- ---------------------------------------------------------------------------

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000101', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000101","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000313.pdf',
    'pending-b.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('T007.owner.pending_first_allow', v, true);
  PERFORM set_config('test_008.asset_b', v ->> 'asset_id', true);

  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000314.pdf',
    'pending-c.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('T007.owner.pending_second_allow', v, true);
  PERFORM set_config('test_008.asset_c', v ->> 'asset_id', true);

  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000315.pdf',
    'pending-over.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('T007.owner.pending_cap_deny', v, false, 'pending_material_upload_limit');
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000102', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000102","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_fail_upload(current_setting('test_008.asset_b')::uuid);
  PERFORM pg_temp.assert_envelope('T007.other.fail_upload_noop', v, true);
  PERFORM pg_temp.assert_true('T007.other.fail_upload_not_updated', NOT (v ->> 'updated')::boolean,
    'another user cannot fail the owner upload');
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000101', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000101","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_get_for_completion(current_setting('test_008.asset_b')::uuid);
  PERFORM pg_temp.assert_envelope('T007.owner.upload_survives_other_fail', v, true);
  v := public.course_material_fail_upload(current_setting('test_008.asset_b')::uuid);
  PERFORM pg_temp.assert_envelope('T007.owner.fail_upload_allow', v, true);
  PERFORM pg_temp.assert_true('T007.owner.fail_upload_updated', (v ->> 'updated')::boolean,
    'owner fail-upload transitions the pending asset');
  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000316.pdf',
    'pending-d.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('T007.owner.pending_slot_reused', v, true);
  PERFORM set_config('test_008.asset_d', v ->> 'asset_id', true);
  v := pg_temp.srv_material_transition(current_setting('test_008.asset_c')::uuid, 'delete_pending');
  PERFORM pg_temp.assert_envelope('T007.owner.mismatch_delete_pending_allow', v, true);
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- Retryable delete: other denied, operator begin/repeat/finish/repeat.
-- ---------------------------------------------------------------------------

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000102', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000102","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_begin_delete(current_setting('test_008.asset_a')::uuid);
  PERFORM pg_temp.assert_envelope('T007.other.begin_delete_deny', v, false, 'material_delete_denied');
  BEGIN
    PERFORM public.course_material_finish_delete(current_setting('test_008.asset_a')::uuid);
    RAISE EXCEPTION 'CASE_FAIL|T007.other.finish_delete_deny|authenticated executed finish_delete';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.other.finish_delete_deny', 'authenticated lacks EXECUTE on finish_delete');
  END;
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000103', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000103","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; first_key text; BEGIN
  v := public.course_material_begin_delete(current_setting('test_008.asset_a')::uuid);
  PERFORM pg_temp.assert_envelope('T007.operator.begin_delete_allow', v, true);
  first_key := v ->> 'provider_object_key';
  v := public.course_material_begin_delete(current_setting('test_008.asset_a')::uuid);
  PERFORM pg_temp.assert_envelope('T007.operator.begin_delete_retry', v, true);
  PERFORM pg_temp.assert_true('T007.operator.begin_delete_retry_same_key',
    v ->> 'provider_object_key' = first_key,
    'retrying begin-delete returns the same object key');
  v := pg_temp.srv_material_finish_delete(current_setting('test_008.asset_a')::uuid);
  PERFORM pg_temp.assert_envelope('T007.server.finish_delete_idempotent_1', v, true);
  v := public.course_material_begin_delete(current_setting('test_008.asset_a')::uuid);
  PERFORM pg_temp.assert_envelope('T007.operator.begin_delete_already_deleted', v, true);
  PERFORM pg_temp.assert_true('T007.operator.already_deleted_flag', (v ->> 'already_deleted')::boolean,
    'begin-delete after deletion reports already_deleted');
  v := pg_temp.srv_material_finish_delete(current_setting('test_008.asset_a')::uuid);
  PERFORM pg_temp.assert_envelope('T007.server.finish_delete_idempotent_2', v, true);
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- Taken-down and soft-deleted course download boundaries.
-- ---------------------------------------------------------------------------

INSERT INTO public.course_assets (
  id, course_id, kind, storage_provider, provider_object_key, original_file_name,
  content_type, size_bytes, download_allowed, created_by, state
) VALUES
  ('08000000-0000-4000-8000-000000000401', '08000000-0000-4000-8000-000000000203',
   'material', 'r2', 'courses/08000000-0000-4000-8000-000000000203/08000000-0000-4000-8000-000000000401.pdf',
   'taken-down.pdf', 'application/pdf', 128, true, '08000000-0000-4000-8000-000000000101', 'ready'),
  ('08000000-0000-4000-8000-000000000402', '08000000-0000-4000-8000-000000000204',
   'material', 'r2', 'courses/08000000-0000-4000-8000-000000000204/08000000-0000-4000-8000-000000000402.pdf',
   'deleted.pdf', 'application/pdf', 128, true, '08000000-0000-4000-8000-000000000101', 'ready')
ON CONFLICT (id) DO NOTHING;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000101', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000101","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_get_for_download('08000000-0000-4000-8000-000000000401');
  PERFORM pg_temp.assert_envelope('T007.owner.taken_down_download_deny', v, false, 'material_access_denied');
  v := public.course_material_get_for_download('08000000-0000-4000-8000-000000000402');
  PERFORM pg_temp.assert_envelope('T007.owner.deleted_course_download_deny', v, false, 'material_not_found');
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000103', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000103","role":"authenticated"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_get_for_download('08000000-0000-4000-8000-000000000401');
  PERFORM pg_temp.assert_envelope('T007.operator.taken_down_download_allow', v, true);
  v := public.course_material_get_for_download('08000000-0000-4000-8000-000000000402');
  PERFORM pg_temp.assert_envelope('T007.operator.deleted_course_download_deny', v, false, 'material_not_found');
END $$;
RESET ROLE;

-- ---------------------------------------------------------------------------
-- Stale cleanup: bounded claim, fresh untouched, service-role finish/retry.
-- ---------------------------------------------------------------------------

INSERT INTO public.course_assets (
  id, course_id, kind, storage_provider, provider_object_key, original_file_name,
  content_type, size_bytes, download_allowed, created_by, state, created_at, updated_at
) VALUES
  ('08000000-0000-4000-8000-000000000403', '08000000-0000-4000-8000-000000000201',
   'material', 'r2', 'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000403.pdf',
   'stale-delete-pending.pdf', 'application/pdf', 128, false,
   '08000000-0000-4000-8000-000000000101', 'delete_pending', now() - interval '3 hours', now() - interval '3 hours'),
  ('08000000-0000-4000-8000-000000000404', '08000000-0000-4000-8000-000000000201',
   'material', 'r2', 'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000404.pdf',
   'stale-uploading.pdf', 'application/pdf', 128, false,
   '08000000-0000-4000-8000-000000000101', 'uploading', now() - interval '2 hours', now() - interval '2 hours'),
  ('08000000-0000-4000-8000-000000000405', '08000000-0000-4000-8000-000000000201',
   'material', 'r2', 'courses/08000000-0000-4000-8000-000000000201/08000000-0000-4000-8000-000000000405.pdf',
   'fresh-uploading.pdf', 'application/pdf', 128, false,
   '08000000-0000-4000-8000-000000000101', 'uploading', now(), now())
ON CONFLICT (id) DO NOTHING;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000101', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000101","role":"authenticated"}', true);
DO $$ BEGIN
  BEGIN
    PERFORM public.course_material_finish_stale_cleanup('08000000-0000-4000-8000-000000000403');
    RAISE EXCEPTION 'CASE_FAIL|T007.authenticated.finish_cleanup_deny|authenticated executed finish cleanup';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.authenticated.finish_cleanup_deny',
      'authenticated lacks EXECUTE on finish stale cleanup');
  END;
END $$;
RESET ROLE;

SET LOCAL ROLE service_role;
SELECT set_config('request.jwt.claim.sub', '', true);
SELECT set_config('request.jwt.claims', '{"role":"service_role"}', true);
DO $$ DECLARE v jsonb; BEGIN
  v := public.course_material_claim_stale_uploads(now() - interval '1 hour', 1);
  PERFORM pg_temp.assert_envelope('T007.service_role.claim_first_allow', v, true);
  PERFORM pg_temp.assert_true('T007.service_role.claim_bounded_oldest',
    jsonb_array_length(v -> 'assets') = 1
      AND v -> 'assets' -> 0 ->> 'asset_id' = '08000000-0000-4000-8000-000000000403',
    'bounded claim returns the oldest stale delete-pending asset first');

  v := public.course_material_claim_stale_uploads(now() - interval '1 hour', 10);
  PERFORM pg_temp.assert_envelope('T007.service_role.claim_second_allow', v, true);
  PERFORM pg_temp.assert_true('T007.service_role.claim_retry_and_stale_uploading',
    jsonb_array_length(v -> 'assets') = 2
      AND v -> 'assets' @> '[{"asset_id":"08000000-0000-4000-8000-000000000403"}]'::jsonb
      AND v -> 'assets' @> '[{"asset_id":"08000000-0000-4000-8000-000000000404"}]'::jsonb
      AND NOT (v -> 'assets' @> '[{"asset_id":"08000000-0000-4000-8000-000000000405"}]'::jsonb),
    'second claim retries the unfinished delete and returns the stale uploading asset, not the fresh upload');

  v := public.course_material_finish_stale_cleanup('08000000-0000-4000-8000-000000000403');
  PERFORM pg_temp.assert_envelope('T007.service_role.finish_retry_cleanup_allow', v, true);
  v := public.course_material_finish_stale_cleanup('08000000-0000-4000-8000-000000000404');
  PERFORM pg_temp.assert_envelope('T007.service_role.finish_cleanup_allow', v, true);
  v := public.course_material_finish_stale_cleanup('08000000-0000-4000-8000-000000000404');
  PERFORM pg_temp.assert_envelope('T007.service_role.finish_cleanup_idempotent', v, true);
  v := public.course_material_finish_stale_cleanup('08000000-0000-4000-8000-000000000405');
  PERFORM pg_temp.assert_envelope('T007.service_role.finish_fresh_upload_deny', v, false);
END $$;
RESET ROLE;

DO $$ DECLARE v_state text; v_audit_count integer; BEGIN
  SELECT state INTO v_state FROM public.course_assets
  WHERE id = '08000000-0000-4000-8000-000000000405';
  PERFORM pg_temp.assert_true('T007.cleanup.fresh_untouched', v_state = 'uploading',
    'fresh uploading asset remains uploading after stale cleanup');

  SELECT count(*) INTO v_audit_count FROM public.audit_log
  WHERE target_id = current_setting('test_008.asset_a')::uuid;
  PERFORM pg_temp.assert_true('T007.audit.material_transitions_recorded', v_audit_count >= 3,
    'begin, ready, and delete transitions wrote audit rows');
END $$;

-- Review fixes 0031: transitions server-only; suspended begin denied ---------
RESET ROLE;
UPDATE public.configuration SET value = 'true'::jsonb WHERE key = 'uploads_enabled';
UPDATE public.course_assets SET state = 'failed'
WHERE created_by = '08000000-0000-4000-8000-000000000101' AND state = 'uploading';
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000101', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000101","role":"authenticated"}', true);
DO $$
DECLARE v jsonb; v_asset uuid;
BEGIN
  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/11111111-1111-4111-8111-111111111191.pdf',
    'fix4.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('FIX4.owner_begin_allow', v, true);
  v_asset := (v ->> 'asset_id')::uuid;
  PERFORM set_config('test_008.fix_asset', v_asset::text, false);
  BEGIN
    PERFORM public.course_material_transition_upload(v_asset, 'ready');
    RAISE EXCEPTION 'CASE_FAIL|FIX4.authenticated_transition_ready_deny|owner marked ready without R2 verification';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('FIX4.authenticated_transition_ready_deny', 'transition is service_role only');
  END;
  BEGIN
    PERFORM public.course_material_transition_upload(v_asset, 'deleted');
    RAISE EXCEPTION 'CASE_FAIL|FIX4.authenticated_transition_deleted_deny|owner marked deleted';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('FIX4.authenticated_transition_deleted_deny', 'transition is service_role only');
  END;
  BEGIN
    PERFORM public.course_material_finish_delete(v_asset);
    RAISE EXCEPTION 'CASE_FAIL|FIX4.authenticated_finish_delete_deny|owner finished delete';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('FIX4.authenticated_finish_delete_deny', 'finish_delete is service_role only');
  END;
  PERFORM pg_temp.assert_true('FIX4.transition_grants_service_only',
    has_function_privilege('service_role', 'public.course_material_transition_upload(uuid,text)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'public.course_material_transition_upload(uuid,text)', 'EXECUTE')
      AND has_function_privilege('service_role', 'public.course_material_finish_delete(uuid)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'public.course_material_finish_delete(uuid)', 'EXECUTE'),
    'material transition/finish_delete granted to service_role only');
END $$;
RESET ROLE;
-- Suspended owner cannot begin a material upload.
UPDATE public.teacher_approvals SET status = 'suspended'
WHERE teacher_user_id = '08000000-0000-4000-8000-000000000101';
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '08000000-0000-4000-8000-000000000101', true);
SELECT set_config('request.jwt.claims', '{"sub":"08000000-0000-4000-8000-000000000101","role":"authenticated"}', true);
DO $$
DECLARE v jsonb;
BEGIN
  v := public.course_material_begin_upload(
    '08000000-0000-4000-8000-000000000201',
    'courses/08000000-0000-4000-8000-000000000201/11111111-1111-4111-8111-111111111192.pdf',
    'fix2.pdf', 'application/pdf', 128, false);
  PERFORM pg_temp.assert_envelope('FIX2.suspended_material_begin_deny', v, false, 'teacher_suspended');
  v := public.course_material_begin_delete(current_setting('test_008.fix_asset')::uuid);
  PERFORM pg_temp.assert_envelope('FIX2.suspended_material_begin_delete_deny', v, false, 'teacher_suspended');
END $$;
RESET ROLE;
