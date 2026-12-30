-- T071: real-database probes for cover operations in migration 0030.
-- Wrapped in one transaction and rolled back by the harness. Local/test only.
-- Actors: 101 owner(approved) 102 other(approved) 103 operator 104 unapproved
-- Courses: 201 draft->publish flow 202 published 203 in_review(reject)
-- 204 unapproved draft 205 soft-delete 206 takedown 208 in_review(withdraw)

CREATE OR REPLACE FUNCTION pg_temp.case_pass(p_case text, p_detail text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN RAISE NOTICE 'CASE_RESULT|%|PASS|%', p_case, p_detail; END; $$;

CREATE OR REPLACE FUNCTION pg_temp.assert_true(p_case text, p_condition boolean, p_detail text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_condition IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'CASE_FAIL|%|%', p_case, p_detail;
  END IF;
  PERFORM pg_temp.case_pass(p_case, p_detail);
END; $$;

CREATE OR REPLACE FUNCTION pg_temp.assert_envelope(
  p_case text, p_envelope jsonb, p_ok boolean, p_error_code text DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF (p_envelope ->> 'ok')::boolean IS DISTINCT FROM p_ok THEN
    RAISE EXCEPTION 'CASE_FAIL|%|expected ok=% envelope=%', p_case, p_ok, p_envelope;
  END IF;
  IF p_error_code IS NOT NULL AND p_envelope ->> 'error_code' IS DISTINCT FROM p_error_code THEN
    RAISE EXCEPTION 'CASE_FAIL|%|expected error_code=% envelope=%', p_case, p_error_code, p_envelope;
  END IF;
  PERFORM pg_temp.case_pass(p_case, 'envelope=' || p_envelope::text);
END; $$;

CREATE OR REPLACE FUNCTION pg_temp.act(p_uid text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', COALESCE(p_uid, ''), true);
  PERFORM set_config('request.jwt.claims',
    CASE WHEN p_uid IS NULL THEN '{}'
         ELSE jsonb_build_object('sub', p_uid, 'role', 'authenticated')::text END, true);
END; $$;

CREATE TEMP TABLE pg_temp.ids (key text PRIMARY KEY, id uuid) ON COMMIT DROP;
GRANT SELECT, INSERT, UPDATE, DELETE ON pg_temp.ids TO authenticated, anon;


-- Server-side transition wrapper: routes verify R2, then call as service_role.
CREATE OR REPLACE FUNCTION pg_temp.srv_cover_transition(p_asset uuid, p_state text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v jsonb; v_sub text := current_setting('request.jwt.claim.sub', true);
  v_claims text := current_setting('request.jwt.claims', true);
BEGIN
  PERFORM set_config('role', 'service_role', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claims', '{"role":"service_role"}', true);
  v := public.course_cover_transition_upload(p_asset, p_state);
  PERFORM set_config('role', 'authenticated', true);
  PERFORM set_config('request.jwt.claim.sub', COALESCE(v_sub,''), true);
  PERFORM set_config('request.jwt.claims', COALESCE(v_claims,'{}'), true);
  RETURN v;
END; $$;
CREATE OR REPLACE FUNCTION pg_temp.srv_cover_finish_delete(p_asset uuid)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v jsonb; v_sub text := current_setting('request.jwt.claim.sub', true);
  v_claims text := current_setting('request.jwt.claims', true);
BEGIN
  PERFORM set_config('role', 'service_role', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claims', '{"role":"service_role"}', true);
  v := public.course_cover_finish_delete(p_asset);
  PERFORM set_config('role', 'authenticated', true);
  PERFORM set_config('request.jwt.claim.sub', COALESCE(v_sub,''), true);
  PERFORM set_config('request.jwt.claims', COALESCE(v_claims,'{}'), true);
  RETURN v;
END; $$;

INSERT INTO auth.users (id, email, email_confirmed_at) VALUES
  ('0b000000-0000-4000-8000-000000000101', 'cover-owner@example.test', now()),
  ('0b000000-0000-4000-8000-000000000102', 'cover-other@example.test', now()),
  ('0b000000-0000-4000-8000-000000000103', 'cover-operator@example.test', now()),
  ('0b000000-0000-4000-8000-000000000104', 'cover-unapproved@example.test', now())
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.profiles (id) SELECT id FROM auth.users
WHERE id::text LIKE '0b000000-%' ON CONFLICT (id) DO NOTHING;

INSERT INTO private.user_demographics (user_id, date_of_birth) VALUES
  ('0b000000-0000-4000-8000-000000000101', '1990-01-01'),
  ('0b000000-0000-4000-8000-000000000102', '1990-01-01'),
  ('0b000000-0000-4000-8000-000000000104', '1990-01-01')
ON CONFLICT (user_id) DO UPDATE SET date_of_birth = EXCLUDED.date_of_birth;

INSERT INTO public.teacher_terms_acceptances (teacher_user_id, terms_version) VALUES
  ('0b000000-0000-4000-8000-000000000101', 'placeholder-v1'),
  ('0b000000-0000-4000-8000-000000000102', 'placeholder-v1'),
  ('0b000000-0000-4000-8000-000000000104', 'placeholder-v1')
ON CONFLICT DO NOTHING;

INSERT INTO public.teacher_approvals (teacher_user_id, status, reviewed_at) VALUES
  ('0b000000-0000-4000-8000-000000000101', 'approved', now()),
  ('0b000000-0000-4000-8000-000000000102', 'approved', now()),
  ('0b000000-0000-4000-8000-000000000104', 'pending', NULL)
ON CONFLICT (teacher_user_id) DO UPDATE SET status = EXCLUDED.status;

INSERT INTO public.operator_capabilities (user_id, granted_by)
VALUES ('0b000000-0000-4000-8000-000000000103', NULL)
ON CONFLICT (user_id) DO NOTHING;

INSERT INTO public.configuration (key, value) VALUES
  ('uploads_enabled', 'true'::jsonb),
  ('max_material_bytes', '1024'::jsonb)
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;

INSERT INTO public.courses (id, owner_id, title, price_piasters, access_duration_months, status, first_course_reviewed_at, published_at) VALUES
  ('0b000000-0000-4000-8000-000000000201', '0b000000-0000-4000-8000-000000000101', 'Flow', 1000, 6, 'draft', now(), NULL),
  ('0b000000-0000-4000-8000-000000000202', '0b000000-0000-4000-8000-000000000101', 'Published', 1000, 6, 'published', now(), now()),
  ('0b000000-0000-4000-8000-000000000203', '0b000000-0000-4000-8000-000000000101', 'ReviewReject', 1000, 6, 'in_review', NULL, NULL),
  ('0b000000-0000-4000-8000-000000000204', '0b000000-0000-4000-8000-000000000104', 'Unapproved', 1000, 6, 'draft', NULL, NULL),
  ('0b000000-0000-4000-8000-000000000205', '0b000000-0000-4000-8000-000000000101', 'SoftDelete', 1000, 6, 'draft', now(), NULL),
  ('0b000000-0000-4000-8000-000000000206', '0b000000-0000-4000-8000-000000000101', 'Takedown', 1000, 6, 'published', now(), now()),
  ('0b000000-0000-4000-8000-000000000208', '0b000000-0000-4000-8000-000000000101', 'Withdraw', 1000, 6, 'in_review', NULL, NULL)
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.lessons (course_id, title, position) VALUES
  ('0b000000-0000-4000-8000-000000000201', 'Lesson 1', 0)
ON CONFLICT DO NOTHING;

-- Seeded ready covers: 202 original only; 203/205/206/208 original+derivative.
INSERT INTO public.course_assets (id, course_id, kind, storage_provider, provider_object_key, derived_from_asset_id, content_type, size_bytes, created_by, state) VALUES
  ('0b000000-0000-4000-8000-000000000302', '0b000000-0000-4000-8000-000000000202', 'cover_original', 'r2', 'courses/0b000000-0000-4000-8000-000000000202/cover/22222222-2222-4222-8222-222222222222.jpg', NULL, 'image/jpeg', 500, '0b000000-0000-4000-8000-000000000101', 'ready'),
  ('0b000000-0000-4000-8000-000000000303', '0b000000-0000-4000-8000-000000000203', 'cover_original', 'r2', 'courses/0b000000-0000-4000-8000-000000000203/cover/33333333-3333-4333-8333-333333333333.jpg', NULL, 'image/jpeg', 500, '0b000000-0000-4000-8000-000000000101', 'ready'),
  ('0b000000-0000-4000-8000-000000000403', '0b000000-0000-4000-8000-000000000203', 'cover_public_derivative', 'r2', 'courses/0b000000-0000-4000-8000-000000000203/cover-public/33333333-3333-4333-8333-333333333334.jpg', '0b000000-0000-4000-8000-000000000303', 'image/jpeg', 300, '0b000000-0000-4000-8000-000000000101', 'ready'),
  ('0b000000-0000-4000-8000-000000000305', '0b000000-0000-4000-8000-000000000205', 'cover_original', 'r2', 'courses/0b000000-0000-4000-8000-000000000205/cover/55555555-5555-4555-8555-555555555555.jpg', NULL, 'image/jpeg', 500, '0b000000-0000-4000-8000-000000000101', 'ready'),
  ('0b000000-0000-4000-8000-000000000405', '0b000000-0000-4000-8000-000000000205', 'cover_public_derivative', 'r2', 'courses/0b000000-0000-4000-8000-000000000205/cover-public/55555555-5555-4555-8555-555555555556.jpg', '0b000000-0000-4000-8000-000000000305', 'image/jpeg', 300, '0b000000-0000-4000-8000-000000000101', 'ready'),
  ('0b000000-0000-4000-8000-000000000306', '0b000000-0000-4000-8000-000000000206', 'cover_original', 'r2', 'courses/0b000000-0000-4000-8000-000000000206/cover/66666666-6666-4666-8666-666666666666.jpg', NULL, 'image/jpeg', 500, '0b000000-0000-4000-8000-000000000101', 'ready'),
  ('0b000000-0000-4000-8000-000000000406', '0b000000-0000-4000-8000-000000000206', 'cover_public_derivative', 'r2', 'courses/0b000000-0000-4000-8000-000000000206/cover-public/66666666-6666-4666-8666-666666666667.jpg', '0b000000-0000-4000-8000-000000000306', 'image/jpeg', 300, '0b000000-0000-4000-8000-000000000101', 'ready'),
  ('0b000000-0000-4000-8000-000000000308', '0b000000-0000-4000-8000-000000000208', 'cover_original', 'r2', 'courses/0b000000-0000-4000-8000-000000000208/cover/88888888-8888-4888-8888-888888888888.jpg', NULL, 'image/jpeg', 500, '0b000000-0000-4000-8000-000000000101', 'ready'),
  ('0b000000-0000-4000-8000-000000000408', '0b000000-0000-4000-8000-000000000208', 'cover_public_derivative', 'r2', 'courses/0b000000-0000-4000-8000-000000000208/cover-public/88888888-8888-4888-8888-888888888889.jpg', '0b000000-0000-4000-8000-000000000308', 'image/jpeg', 300, '0b000000-0000-4000-8000-000000000101', 'ready')
ON CONFLICT (id) DO NOTHING;

UPDATE public.courses SET cover_asset_id = '0b000000-0000-4000-8000-000000000302' WHERE id = '0b000000-0000-4000-8000-000000000202';
UPDATE public.courses SET cover_asset_id = '0b000000-0000-4000-8000-000000000303', public_cover_asset_id = '0b000000-0000-4000-8000-000000000403' WHERE id = '0b000000-0000-4000-8000-000000000203';
UPDATE public.courses SET cover_asset_id = '0b000000-0000-4000-8000-000000000305', public_cover_asset_id = '0b000000-0000-4000-8000-000000000405' WHERE id = '0b000000-0000-4000-8000-000000000205';
UPDATE public.courses SET cover_asset_id = '0b000000-0000-4000-8000-000000000306', public_cover_asset_id = '0b000000-0000-4000-8000-000000000406' WHERE id = '0b000000-0000-4000-8000-000000000206';
UPDATE public.courses SET cover_asset_id = '0b000000-0000-4000-8000-000000000308', public_cover_asset_id = '0b000000-0000-4000-8000-000000000408' WHERE id = '0b000000-0000-4000-8000-000000000208';

-- Grants / helpers / forged identity -------------------------------------------

DO $$
DECLARE rpc text;
BEGIN
  FOREACH rpc IN ARRAY ARRAY[
    'public.course_cover_begin_upload(uuid,text,text,text,bigint)',
    'public.course_cover_fail_upload(uuid)',
    'public.course_cover_get_for_completion(uuid)',
    'public.course_cover_get(uuid)',
    'public.course_cover_remove(uuid)',
    'public.course_cover_register_derivative(uuid,text,text,bigint)',
    'public.course_public_cover_get(uuid)'
  ] LOOP
    PERFORM pg_temp.assert_true('T071.grants.cover_rpc_authenticated_only',
      has_function_privilege('authenticated', rpc, 'EXECUTE')
        AND NOT has_function_privilege('anon', rpc, 'EXECUTE')
        AND NOT has_function_privilege('service_role', rpc, 'EXECUTE'),
      rpc || ' is executable by authenticated only');
  END LOOP;
  PERFORM pg_temp.assert_true('T071.grants.cover_helpers_closed',
    NOT has_function_privilege('authenticated', 'private.cover_clear_public(uuid)', 'EXECUTE')
      AND NOT has_function_privilege('service_role', 'private.cover_clear_public(uuid)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'private.cover_detach_all(uuid)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'private.cover_image_extension(text)', 'EXECUTE'),
    'cover private helpers are closed');
  PERFORM pg_temp.assert_true('T071.grants.cleanup_service_role_only',
    has_function_privilege('service_role', 'public.course_material_claim_stale_uploads(timestamptz,integer)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'public.course_material_claim_stale_uploads(timestamptz,integer)', 'EXECUTE')
      AND NOT has_function_privilege('anon', 'public.course_material_claim_stale_uploads(timestamptz,integer)', 'EXECUTE'),
    'stale cleanup remains service_role only');
  PERFORM pg_temp.assert_true('T071.identity.no_actor_parameter',
    NOT EXISTS (
      SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public'
        AND (p.proname LIKE 'course_cover_%' OR p.proname = 'course_public_cover_get')
        AND p.proargnames && ARRAY['p_actor','p_actor_user_id','p_user_id','p_owner_id']),
    'no cover RPC accepts a caller-supplied actor identity');
END $$;

SET LOCAL ROLE anon;
SELECT pg_temp.act(NULL);
DO $$ BEGIN
  BEGIN
    PERFORM public.course_public_cover_get('0b000000-0000-4000-8000-000000000206');
    RAISE EXCEPTION 'CASE_FAIL|T071.anon.public_get_deny|anon executed RPC';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T071.anon.public_get_deny', 'anon lacks EXECUTE');
  END;
END $$;
RESET ROLE;

SET LOCAL ROLE service_role;
DO $$ BEGIN
  BEGIN
    PERFORM public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000202',
      'courses/0b000000-0000-4000-8000-000000000202/cover-public/99999999-9999-4999-8999-999999999999.jpg',
      'image/jpeg', 100);
    RAISE EXCEPTION 'CASE_FAIL|T071.service_role.register_deny|service_role executed RPC';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T071.service_role.register_deny', 'service_role lacks EXECUTE');
  END;
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;

-- Begin-upload validation --------------------------------------------------------

DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act(NULL);
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover/11111111-1111-4111-8111-111111111111.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.unauthenticated.begin_deny', v, false, 'unauthenticated');

  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover/11111111-1111-4111-8111-111111111111.pdf',
    'cover.pdf', 'application/pdf', 500);
  PERFORM pg_temp.assert_envelope('T071.begin.pdf_type_deny', v, false, 'unsupported_cover_type');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover/11111111-1111-4111-8111-111111111111.gif',
    'cover.gif', 'image/gif', 500);
  PERFORM pg_temp.assert_envelope('T071.begin.gif_type_deny', v, false, 'unsupported_cover_type');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover/11111111-1111-4111-8111-111111111111.png',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.begin.extension_mismatch_deny', v, false, 'invalid_object_key');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000202/cover/11111111-1111-4111-8111-111111111111.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.begin.other_course_key_deny', v, false, 'invalid_object_key');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/11111111-1111-4111-8111-111111111111.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.begin.material_prefix_deny', v, false, 'invalid_object_key');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover/11111111-1111-4111-8111-111111111111.jpg',
    'cover.jpg', 'image/jpeg', 2048);
  PERFORM pg_temp.assert_envelope('T071.begin.oversize_deny', v, false, 'cover_too_large');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover/11111111-1111-4111-8111-111111111111.jpg',
    'cover.jpg', 'image/jpeg', 0);
  PERFORM pg_temp.assert_envelope('T071.begin.invalid_size_deny', v, false, 'invalid_cover_size');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000203',
    'courses/0b000000-0000-4000-8000-000000000203/cover/11111111-1111-4111-8111-111111111112.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.begin.in_review_deny', v, false, 'course_in_review');

  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover/11111111-1111-4111-8111-111111111111.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.begin.other_owner_deny', v, false, 'not_course_owner');

  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000104');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000204',
    'courses/0b000000-0000-4000-8000-000000000204/cover/11111111-1111-4111-8111-111111111111.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.begin.unapproved_deny', v, false, 'teacher_not_approved');

  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover/11111111-1111-4111-8111-111111111111.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.begin.owner_allow', v, true);
  INSERT INTO pg_temp.ids VALUES ('cover1', (v ->> 'asset_id')::uuid);
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover/11111111-1111-4111-8111-111111111113.jpg',
    'cover2.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.begin.second_inflight_deny', v, false, 'cover_upload_in_progress');
END $$;

-- Completion + private read -------------------------------------------------------

DO $$
DECLARE v jsonb; v_asset uuid;
BEGIN
  SELECT id INTO v_asset FROM pg_temp.ids WHERE key = 'cover1';
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_cover_get_for_completion(v_asset);
  PERFORM pg_temp.assert_envelope('T071.completion.other_deny', v, false, 'cover_upload_not_allowed');
  PERFORM pg_temp.assert_true('T071.completion.other_no_key_leak',
    v::text NOT LIKE '%11111111-1111%', 'denied completion hides object key');
  BEGIN
    PERFORM public.course_cover_transition_upload(v_asset, 'ready');
    RAISE EXCEPTION 'CASE_FAIL|T071.transition.other_deny|authenticated executed transition';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T071.transition.other_deny', 'authenticated lacks EXECUTE on transition');
  END;

  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_get_for_completion(v_asset);
  PERFORM pg_temp.assert_true('T071.completion.owner_allow',
    (v ->> 'ok')::boolean AND v ->> 'provider_object_key' LIKE '%/cover/11111111%',
    'owner completion returns original key');
  v := pg_temp.srv_cover_transition(v_asset, 'failed');
  PERFORM pg_temp.assert_envelope('T071.transition.invalid_state_deny', v, false, 'cover_finalize_failed');
  v := pg_temp.srv_cover_transition(v_asset, 'ready');
  PERFORM pg_temp.assert_envelope('T071.transition.ready_allow', v, true);
  v := pg_temp.srv_cover_transition(v_asset, 'ready');
  PERFORM pg_temp.assert_envelope('T071.transition.ready_idempotent', v, true);

  v := public.course_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_true('T071.get.owner_original',
    (v ->> 'ok')::boolean AND v -> 'cover' ->> 'provider_object_key' LIKE '%/cover/11111111%',
    'owner reads private original');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_envelope('T071.get.other_deny', v, false, 'cover_access_denied');
  PERFORM pg_temp.assert_true('T071.get.other_no_key_leak',
    v::text NOT LIKE '%11111111-1111%', 'denied private read hides original key');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000103');
  v := public.course_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_true('T071.get.operator_allow',
    (v ->> 'ok')::boolean AND v -> 'cover' ->> 'provider_object_key' LIKE '%/cover/11111111%',
    'operator moderation read of original');

  -- Draft: no public projection, derivative registration denied.
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_envelope('T071.public.draft_deny', v, false, 'public_cover_unavailable');
  PERFORM pg_temp.assert_true('T071.public.draft_no_original_leak',
    v::text NOT LIKE '%11111111-1111%', 'draft public read hides original key');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover-public/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jpg',
    'image/jpeg', 300);
  PERFORM pg_temp.assert_envelope('T071.derivative.draft_register_deny', v, false, 'course_not_published');
END $$;

-- Publish + derivative -------------------------------------------------------------

DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_transition('0b000000-0000-4000-8000-000000000201', 'publish');
  PERFORM pg_temp.assert_envelope('T071.publish.allow', v, true);
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_envelope('T071.public.published_no_derivative_deny', v, false, 'public_cover_unavailable');

  v := public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover-public/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jpg',
    'image/jpeg', 300);
  PERFORM pg_temp.assert_envelope('T071.derivative.other_register_deny', v, false, 'not_course_owner');

  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jpg',
    'image/jpeg', 300);
  PERFORM pg_temp.assert_envelope('T071.derivative.original_prefix_deny', v, false, 'invalid_object_key');
  v := public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover-public/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jpg',
    'image/jpeg', 300);
  PERFORM pg_temp.assert_envelope('T071.derivative.register_allow', v, true);
  INSERT INTO pg_temp.ids VALUES ('deriv1', (v ->> 'asset_id')::uuid);
  v := public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover-public/aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa.jpg',
    'image/jpeg', 300);
  PERFORM pg_temp.assert_true('T071.derivative.register_idempotent',
    (v ->> 'ok')::boolean AND (v ->> 'already_registered')::boolean,
    'same derivative key re-register is idempotent');

  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_true('T071.public.published_derivative_allow',
    (v ->> 'ok')::boolean AND v -> 'cover' ->> 'provider_object_key' LIKE '%/cover-public/aaaaaaaa%',
    'public read returns derivative key');
  PERFORM pg_temp.assert_true('T071.public.original_never_exposed',
    v::text NOT LIKE '%11111111-1111%', 'public read never contains original key');
END $$;

-- Replace original while published ---------------------------------------------------

DO $$
DECLARE v jsonb; v_asset uuid;
BEGIN
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover/bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb.png',
    'cover.png', 'image/png', 600);
  PERFORM pg_temp.assert_envelope('T071.replace.begin_allow', v, true);
  v_asset := (v ->> 'asset_id')::uuid;
  INSERT INTO pg_temp.ids VALUES ('cover2', v_asset);
  v := pg_temp.srv_cover_transition(v_asset, 'ready');
  PERFORM pg_temp.assert_true('T071.replace.ready_swaps',
    (v ->> 'ok')::boolean AND v ->> 'replaced_asset_id' IS NOT NULL,
    'replacement reports replaced original');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_envelope('T071.replace.stale_derivative_cleared', v, false, 'public_cover_unavailable');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover-public/cccccccc-cccc-4ccc-8ccc-cccccccccccc.png',
    'image/png', 350);
  PERFORM pg_temp.assert_envelope('T071.replace.new_derivative_allow', v, true);
  INSERT INTO pg_temp.ids VALUES ('deriv2', (v ->> 'asset_id')::uuid);
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_true('T071.replace.public_new_derivative',
    (v ->> 'ok')::boolean AND v -> 'cover' ->> 'provider_object_key' LIKE '%/cover-public/cccccccc%',
    'public read returns replacement derivative');
END $$;

-- Unpublish / republish ----------------------------------------------------------------

DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_transition('0b000000-0000-4000-8000-000000000201', 'unpublish');
  PERFORM pg_temp.assert_envelope('T071.unpublish.allow', v, true);
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_envelope('T071.public.unpublished_deny', v, false, 'public_cover_unavailable');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover-public/dddddddd-dddd-4ddd-8ddd-dddddddddddd.png',
    'image/png', 350);
  PERFORM pg_temp.assert_envelope('T071.derivative.unpublished_register_deny', v, false, 'course_not_published');
  v := public.course_transition('0b000000-0000-4000-8000-000000000201', 'republish');
  PERFORM pg_temp.assert_envelope('T071.republish.allow', v, true);
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_envelope('T071.public.republish_needs_regeneration', v, false, 'public_cover_unavailable');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000201',
    'courses/0b000000-0000-4000-8000-000000000201/cover-public/dddddddd-dddd-4ddd-8ddd-dddddddddddd.png',
    'image/png', 350);
  PERFORM pg_temp.assert_envelope('T071.derivative.republish_register_allow', v, true);
  INSERT INTO pg_temp.ids VALUES ('deriv3', (v ->> 'asset_id')::uuid);
END $$;

-- Remove + finish delete -----------------------------------------------------------------

DO $$
DECLARE v jsonb; v_cover uuid;
BEGIN
  SELECT id INTO v_cover FROM pg_temp.ids WHERE key = 'cover2';
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_cover_remove('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_envelope('T071.remove.other_deny', v, false, 'not_course_owner');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_remove('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_true('T071.remove.owner_allow_keys',
    (v ->> 'ok')::boolean AND jsonb_array_length(v -> 'provider_object_keys') = 2,
    'remove returns original+derivative keys for provider deletion');
  v := public.course_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_true('T071.remove.cover_gone',
    (v ->> 'ok')::boolean AND v -> 'cover' = 'null'::jsonb, 'no current cover after remove');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_envelope('T071.public.after_remove_deny', v, false, 'public_cover_unavailable');
  v := pg_temp.srv_cover_finish_delete(v_cover);
  PERFORM pg_temp.assert_envelope('T071.finish_delete.server_allow', v, true);
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_remove('0b000000-0000-4000-8000-000000000201');
  PERFORM pg_temp.assert_true('T071.remove.idempotent',
    (v ->> 'ok')::boolean AND NOT (v ->> 'removed')::boolean, 'second remove is a no-op');
  v := pg_temp.srv_cover_finish_delete(v_cover);
  PERFORM pg_temp.assert_envelope('T071.finish_delete.server_idempotent_1', v, true);
  v := pg_temp.srv_cover_finish_delete(v_cover);
  PERFORM pg_temp.assert_envelope('T071.finish_delete.server_idempotent_2', v, true);
END $$;

-- Takedown / reinstate ---------------------------------------------------------------------

DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000206');
  PERFORM pg_temp.assert_true('T071.takedown.public_before_allow',
    (v ->> 'ok')::boolean AND v -> 'cover' ->> 'provider_object_key' LIKE '%/cover-public/66666666%',
    'seeded published derivative is public');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000103');
  v := public.operator_takedown_course('0b000000-0000-4000-8000-000000000206', 'policy');
  PERFORM pg_temp.assert_envelope('T071.takedown.allow', v, true);
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000206');
  PERFORM pg_temp.assert_envelope('T071.public.taken_down_deny', v, false, 'public_cover_unavailable');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_get('0b000000-0000-4000-8000-000000000206');
  PERFORM pg_temp.assert_envelope('T071.get.owner_taken_down_deny', v, false, 'cover_access_denied');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000206',
    'courses/0b000000-0000-4000-8000-000000000206/cover/eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.begin.taken_down_deny', v, false, 'course_unavailable');
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000103');
  v := public.course_cover_get('0b000000-0000-4000-8000-000000000206');
  PERFORM pg_temp.assert_true('T071.get.operator_taken_down_allow',
    (v ->> 'ok')::boolean AND v -> 'cover' ->> 'provider_object_key' LIKE '%/cover/66666666%',
    'operator inspects original of taken-down course');
  v := public.operator_reinstate_course('0b000000-0000-4000-8000-000000000206');
  PERFORM pg_temp.assert_envelope('T071.reinstate.allow', v, true);
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000206');
  PERFORM pg_temp.assert_envelope('T071.public.reinstated_unpublished_deny', v, false, 'public_cover_unavailable');
END $$;

-- Review reject / withdraw / soft delete clear projection -----------------------------------

DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000103');
  v := public.operator_review_course('0b000000-0000-4000-8000-000000000203', 'reject', 'not ready');
  PERFORM pg_temp.assert_envelope('T071.review_reject.allow', v, true);
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_transition('0b000000-0000-4000-8000-000000000208', 'withdraw');
  PERFORM pg_temp.assert_envelope('T071.withdraw.allow', v, true);
  v := public.course_soft_delete('0b000000-0000-4000-8000-000000000205');
  PERFORM pg_temp.assert_envelope('T071.soft_delete.allow', v, true);
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000102');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000205');
  PERFORM pg_temp.assert_envelope('T071.public.deleted_deny', v, false, 'public_cover_unavailable');
  v := public.course_public_cover_get('0b000000-0000-4000-8000-000000000299');
  PERFORM pg_temp.assert_envelope('T071.public.nonexistent_deny', v, false, 'public_cover_unavailable');
END $$;

-- Kill switch --------------------------------------------------------------------------------

RESET ROLE;
UPDATE public.configuration SET value = 'false'::jsonb WHERE key = 'uploads_enabled';
SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000202',
    'courses/0b000000-0000-4000-8000-000000000202/cover/ffffffff-ffff-4fff-8fff-ffffffffffff.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.kill_switch.begin_deny', v, false, 'uploads_disabled');
  v := public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000202',
    'courses/0b000000-0000-4000-8000-000000000202/cover-public/ffffffff-ffff-4fff-8fff-ffffffffffff.jpg',
    'image/jpeg', 300);
  PERFORM pg_temp.assert_envelope('T071.kill_switch.derivative_deny', v, false, 'uploads_disabled');
END $$;
RESET ROLE;
UPDATE public.configuration SET value = 'true'::jsonb WHERE key = 'uploads_enabled';
SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000202',
    'courses/0b000000-0000-4000-8000-000000000202/cover-public/ffffffff-ffff-4fff-8fff-ffffffffffff.jpg',
    'image/jpeg', 300);
  PERFORM pg_temp.assert_envelope('T071.kill_switch.restored_register_allow', v, true);
  INSERT INTO pg_temp.ids VALUES ('deriv202', (v ->> 'asset_id')::uuid);
  -- Fresh in-flight upload must not be claimed by stale cleanup below.
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000202',
    'courses/0b000000-0000-4000-8000-000000000202/cover/12121212-1212-4121-8121-121212121212.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('T071.cleanup.fresh_begin_allow', v, true);
  INSERT INTO pg_temp.ids VALUES ('fresh_upload', (v ->> 'asset_id')::uuid);
END $$;

-- Stale cleanup covers cover kinds --------------------------------------------------------------

RESET ROLE;
INSERT INTO public.course_assets (id, course_id, kind, storage_provider, provider_object_key, derived_from_asset_id, content_type, size_bytes, created_by, state, created_at) VALUES
  ('0b000000-0000-4000-8000-000000000501', '0b000000-0000-4000-8000-000000000202', 'cover_original', 'r2', 'courses/0b000000-0000-4000-8000-000000000202/cover/34343434-3434-4343-8343-343434343434.jpg', NULL, 'image/jpeg', 500, '0b000000-0000-4000-8000-000000000101', 'uploading', now() - interval '2 days'),
  ('0b000000-0000-4000-8000-000000000502', '0b000000-0000-4000-8000-000000000202', 'cover_public_derivative', 'r2', 'courses/0b000000-0000-4000-8000-000000000202/cover-public/56565656-5656-4565-8565-565656565656.jpg', '0b000000-0000-4000-8000-000000000302', 'image/jpeg', 300, '0b000000-0000-4000-8000-000000000101', 'delete_pending', now() - interval '2 days')
ON CONFLICT (id) DO NOTHING;

SET LOCAL ROLE authenticated;
DO $$ BEGIN
  BEGIN
    PERFORM public.course_material_claim_stale_uploads(now() - interval '1 day', 100);
    RAISE EXCEPTION 'CASE_FAIL|T071.cleanup.authenticated_deny|authenticated executed cleanup';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T071.cleanup.authenticated_deny', 'authenticated lacks cleanup EXECUTE');
  END;
END $$;
RESET ROLE;

SET LOCAL ROLE service_role;
DO $$
DECLARE v jsonb; v_ids text;
BEGIN
  v := public.course_material_claim_stale_uploads(now() - interval '1 day', 100);
  v_ids := v::text;
  PERFORM pg_temp.assert_true('T071.cleanup.claims_stale_covers',
    v_ids LIKE '%34343434%' AND v_ids LIKE '%56565656%',
    'stale cover original and derivative are claimed');
  PERFORM pg_temp.assert_true('T071.cleanup.fresh_excluded',
    v_ids NOT LIKE '%12121212%', 'fresh cover upload is not claimed');
  v := public.course_material_finish_stale_cleanup('0b000000-0000-4000-8000-000000000501');
  PERFORM pg_temp.assert_envelope('T071.cleanup.finish_original', v, true);
  v := public.course_material_finish_stale_cleanup('0b000000-0000-4000-8000-000000000502');
  PERFORM pg_temp.assert_envelope('T071.cleanup.finish_derivative', v, true);
END $$;
RESET ROLE;

-- Direct table access + state/audit evidence (owner role) ---------------------------------------

SET LOCAL ROLE authenticated;
DO $$ BEGIN
  BEGIN
    PERFORM 1 FROM public.course_assets LIMIT 1;
    RAISE EXCEPTION 'CASE_FAIL|T071.table.direct_read_deny|authenticated read course_assets';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T071.table.direct_read_deny', 'course_assets closed to authenticated');
  END;
END $$;
RESET ROLE;

DO $$
DECLARE v_cover1 uuid; v_deriv1 uuid; v_deriv2 uuid; v_deriv3 uuid;
BEGIN
  SELECT id INTO v_cover1 FROM pg_temp.ids WHERE key = 'cover1';
  SELECT id INTO v_deriv1 FROM pg_temp.ids WHERE key = 'deriv1';
  SELECT id INTO v_deriv2 FROM pg_temp.ids WHERE key = 'deriv2';
  SELECT id INTO v_deriv3 FROM pg_temp.ids WHERE key = 'deriv3';
  PERFORM pg_temp.assert_true('T071.state.replaced_original_delete_pending',
    (SELECT state FROM public.course_assets WHERE id = v_cover1) = 'delete_pending',
    'replaced original awaits provider deletion');
  PERFORM pg_temp.assert_true('T071.state.derivatives_delete_pending',
    (SELECT count(*) FROM public.course_assets
     WHERE id IN (v_deriv1, v_deriv2, v_deriv3) AND state = 'delete_pending') = 3,
    'superseded/unpublished/removed derivatives await provider deletion');
  PERFORM pg_temp.assert_true('T071.state.takedown_derivative_delete_pending',
    (SELECT state FROM public.course_assets WHERE id = '0b000000-0000-4000-8000-000000000406') = 'delete_pending'
      AND (SELECT public_cover_asset_id FROM public.courses WHERE id = '0b000000-0000-4000-8000-000000000206') IS NULL,
    'takedown cleared public projection');
  PERFORM pg_temp.assert_true('T071.state.reject_withdraw_derivatives_cleared',
    (SELECT count(*) FROM public.course_assets
     WHERE id IN ('0b000000-0000-4000-8000-000000000403', '0b000000-0000-4000-8000-000000000408')
       AND state = 'delete_pending') = 2,
    'review reject and withdraw cleared derivatives');
  PERFORM pg_temp.assert_true('T071.state.soft_delete_detached',
    (SELECT cover_asset_id IS NULL AND public_cover_asset_id IS NULL
     FROM public.courses WHERE id = '0b000000-0000-4000-8000-000000000205')
      AND (SELECT count(*) FROM public.course_assets
           WHERE id IN ('0b000000-0000-4000-8000-000000000305', '0b000000-0000-4000-8000-000000000405')
             AND state = 'delete_pending') = 2,
    'soft delete detached original and derivative');
  PERFORM pg_temp.assert_true('T071.state.cleanup_deleted',
    (SELECT count(*) FROM public.course_assets
     WHERE id IN ('0b000000-0000-4000-8000-000000000501', '0b000000-0000-4000-8000-000000000502')
       AND state = 'deleted') = 2,
    'stale cover assets finished deleted');
  PERFORM pg_temp.assert_true('T071.audit.cover_transitions_recorded',
    (SELECT count(DISTINCT action) FROM public.audit_log
     WHERE action IN ('course_cover_upload_begun', 'course_cover_upload_ready',
       'course_cover_derivative_registered', 'course_cover_removed',
       'course_cover_deleted')) = 5,
    'cover transitions audited');
END $$;

-- Review fixes 0031: cover transitions server-only; suspended writes denied --
RESET ROLE;
UPDATE public.configuration SET value = 'true'::jsonb WHERE key = 'uploads_enabled';
INSERT INTO public.courses (id, owner_id, title, price_piasters, access_duration_months, status, first_course_reviewed_at, published_at)
VALUES ('0b000000-0000-4000-8000-000000000901', '0b000000-0000-4000-8000-000000000101',
        'Fix published', 1000, 6, 'published', now(), now())
ON CONFLICT (id) DO NOTHING;
SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb; v_asset uuid;
BEGIN
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000901',
    'courses/0b000000-0000-4000-8000-000000000901/cover/11111111-1111-4111-8111-111111111191.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('FIX4.owner_cover_begin_allow', v, true);
  v_asset := (v ->> 'asset_id')::uuid;
  BEGIN
    PERFORM public.course_cover_transition_upload(v_asset, 'ready');
    RAISE EXCEPTION 'CASE_FAIL|FIX4.authenticated_cover_transition_deny|owner marked cover ready';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('FIX4.authenticated_cover_transition_deny', 'cover transition is service_role only');
  END;
  BEGIN
    PERFORM public.course_cover_finish_delete(v_asset);
    RAISE EXCEPTION 'CASE_FAIL|FIX4.authenticated_cover_finish_delete_deny|owner finished cover delete';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('FIX4.authenticated_cover_finish_delete_deny', 'cover finish_delete is service_role only');
  END;
  PERFORM pg_temp.assert_true('FIX4.cover_transition_grants_service_only',
    has_function_privilege('service_role', 'public.course_cover_transition_upload(uuid,text)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'public.course_cover_transition_upload(uuid,text)', 'EXECUTE')
      AND has_function_privilege('service_role', 'public.course_cover_finish_delete(uuid)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'public.course_cover_finish_delete(uuid)', 'EXECUTE'),
    'cover transition/finish_delete granted to service_role only');
END $$;
RESET ROLE;
UPDATE public.teacher_approvals SET status = 'suspended'
WHERE teacher_user_id = '0b000000-0000-4000-8000-000000000101';
SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act('0b000000-0000-4000-8000-000000000101');
  v := public.course_cover_begin_upload('0b000000-0000-4000-8000-000000000901',
    'courses/0b000000-0000-4000-8000-000000000901/cover/11111111-1111-4111-8111-111111111192.jpg',
    'cover.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('FIX2.suspended_cover_begin_deny', v, false, 'teacher_suspended');
  v := public.course_cover_register_derivative('0b000000-0000-4000-8000-000000000901',
    'courses/0b000000-0000-4000-8000-000000000901/cover-public/11111111-1111-4111-8111-111111111193.jpg', 'image/jpeg', 500);
  PERFORM pg_temp.assert_envelope('FIX2.suspended_cover_derivative_deny', v, false, 'teacher_suspended');
  v := public.course_cover_remove('0b000000-0000-4000-8000-000000000901');
  PERFORM pg_temp.assert_envelope('FIX2.suspended_cover_remove_deny', v, false, 'teacher_suspended');
END $$;
RESET ROLE;
