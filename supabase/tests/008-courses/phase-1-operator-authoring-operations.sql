-- T007/T010: real-database integration probes for the operator + authoring
-- RPCs in migration 0027. The harness wraps this file in one transaction and
-- rolls it back. Run only against a local/test Supabase database after
-- migrations 0001..0027. Never run against production.
--
-- Actors (suffix): 101 owner(approved) 102 other(approved) 103 operator
-- 104 applicant 105 under-18 106 no-demographics 107 operator+approved
-- 108 operator+pending-applicant 109 rejected 110 suspended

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

-- Fixture ---------------------------------------------------------------------

CREATE TEMP TABLE pg_temp.ids (key text PRIMARY KEY, id uuid) ON COMMIT DROP;
GRANT SELECT, INSERT, UPDATE, DELETE ON pg_temp.ids TO authenticated, anon;

INSERT INTO auth.users (id, email) VALUES
  ('09000000-0000-4000-8000-000000000101', 'auth-owner@example.test'),
  ('09000000-0000-4000-8000-000000000102', 'auth-other@example.test'),
  ('09000000-0000-4000-8000-000000000103', 'auth-operator@example.test'),
  ('09000000-0000-4000-8000-000000000104', 'auth-applicant@example.test'),
  ('09000000-0000-4000-8000-000000000105', 'auth-under18@example.test'),
  ('09000000-0000-4000-8000-000000000106', 'auth-nodemo@example.test'),
  ('09000000-0000-4000-8000-000000000107', 'auth-opteacher@example.test'),
  ('09000000-0000-4000-8000-000000000108', 'auth-opapplicant@example.test'),
  ('09000000-0000-4000-8000-000000000109', 'auth-rejected@example.test'),
  ('09000000-0000-4000-8000-000000000110', 'auth-suspended@example.test')
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.profiles (id) SELECT id FROM auth.users
WHERE id::text LIKE '09000000-%' ON CONFLICT (id) DO NOTHING;

INSERT INTO private.user_demographics (user_id, date_of_birth) VALUES
  ('09000000-0000-4000-8000-000000000101', '1990-01-01'),
  ('09000000-0000-4000-8000-000000000102', '1990-01-01'),
  ('09000000-0000-4000-8000-000000000103', '1990-01-01'),
  ('09000000-0000-4000-8000-000000000104', '1990-01-01'),
  ('09000000-0000-4000-8000-000000000105', (CURRENT_DATE - interval '17 years')::date),
  ('09000000-0000-4000-8000-000000000107', '1990-01-01'),
  ('09000000-0000-4000-8000-000000000108', '1990-01-01'),
  ('09000000-0000-4000-8000-000000000109', '1990-01-01'),
  ('09000000-0000-4000-8000-000000000110', '1990-01-01')
ON CONFLICT (user_id) DO UPDATE SET date_of_birth = EXCLUDED.date_of_birth;

INSERT INTO public.teacher_terms_acceptances (teacher_user_id, terms_version) VALUES
  ('09000000-0000-4000-8000-000000000101', 'placeholder-v1'),
  ('09000000-0000-4000-8000-000000000102', 'placeholder-v1'),
  ('09000000-0000-4000-8000-000000000107', 'placeholder-v1'),
  ('09000000-0000-4000-8000-000000000110', 'placeholder-v1')
ON CONFLICT DO NOTHING;

INSERT INTO public.teacher_approvals (id, teacher_user_id, status, reviewed_by, reviewed_at, decision_reason) VALUES
  ('09000000-0000-4000-8000-000000000301', '09000000-0000-4000-8000-000000000101', 'approved', '09000000-0000-4000-8000-000000000103', now(), NULL),
  ('09000000-0000-4000-8000-000000000302', '09000000-0000-4000-8000-000000000102', 'approved', '09000000-0000-4000-8000-000000000103', now(), NULL),
  ('09000000-0000-4000-8000-000000000307', '09000000-0000-4000-8000-000000000107', 'approved', '09000000-0000-4000-8000-000000000103', now(), NULL),
  ('09000000-0000-4000-8000-000000000308', '09000000-0000-4000-8000-000000000108', 'pending', NULL, NULL, NULL),
  ('09000000-0000-4000-8000-000000000309', '09000000-0000-4000-8000-000000000109', 'rejected', '09000000-0000-4000-8000-000000000103', now(), 'incomplete'),
  ('09000000-0000-4000-8000-000000000310', '09000000-0000-4000-8000-000000000110', 'suspended', '09000000-0000-4000-8000-000000000103', now(), 'policy')
ON CONFLICT (teacher_user_id) DO UPDATE
SET status = EXCLUDED.status, reviewed_by = EXCLUDED.reviewed_by,
    reviewed_at = EXCLUDED.reviewed_at, decision_reason = EXCLUDED.decision_reason;

INSERT INTO public.operator_capabilities (user_id, granted_by) VALUES
  ('09000000-0000-4000-8000-000000000103', NULL),
  ('09000000-0000-4000-8000-000000000107', NULL),
  ('09000000-0000-4000-8000-000000000108', NULL)
ON CONFLICT (user_id) DO NOTHING;

INSERT INTO public.groups (id, name, owner_id) VALUES
  ('09000000-0000-4000-8000-000000000401', 'Owner group', '09000000-0000-4000-8000-000000000101'),
  ('09000000-0000-4000-8000-000000000402', 'Other group', '09000000-0000-4000-8000-000000000102')
ON CONFLICT (id) DO NOTHING;

-- Grants and forged-identity surface -------------------------------------------

DO $$
DECLARE rpc text;
BEGIN
  FOREACH rpc IN ARRAY ARRAY[
    'public.teacher_apply(text)',
    'public.teacher_application_status()',
    'public.operator_list_teacher_applications(text)',
    'public.operator_review_teacher_application(uuid,text,text)',
    'public.operator_list_course_reviews()',
    'public.operator_get_course(uuid)',
    'public.operator_review_course(uuid,text,text)',
    'public.operator_takedown_course(uuid,text)',
    'public.operator_reinstate_course(uuid)',
    'public.operator_list_configuration()',
    'public.operator_set_configuration(text,jsonb)',
    'public.course_list_plans()',
    'public.operator_update_plan(text,bigint,integer,integer,integer,boolean)',
    'public.course_create(text,text,bigint,integer,boolean,uuid)',
    'public.course_update(uuid,text,text,bigint,integer,boolean,uuid)',
    'public.course_list_mine()',
    'public.course_get_mine(uuid)',
    'public.course_transition(uuid,text)',
    'public.course_soft_delete(uuid)',
    'public.lesson_create(uuid,text,text)',
    'public.lesson_update(uuid,text,text)',
    'public.lesson_delete(uuid)',
    'public.lesson_reorder(uuid,uuid[])'
  ] LOOP
    PERFORM pg_temp.assert_true('T007.grants.authoring_rpc_authenticated_only',
      has_function_privilege('authenticated', rpc, 'EXECUTE')
        AND NOT has_function_privilege('anon', rpc, 'EXECUTE')
        AND NOT has_function_privilege('service_role', rpc, 'EXECUTE'),
      rpc || ' is executable by authenticated only');
  END LOOP;
  PERFORM pg_temp.assert_true('T007.grants.authoring_helpers_closed',
    NOT has_function_privilege('authenticated', 'private.authoring_publisher_denial(uuid)', 'EXECUTE')
      AND NOT has_function_privilege('service_role', 'private.authoring_publisher_denial(uuid)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'private.authoring_audit(uuid,text,text,text,uuid,jsonb)', 'EXECUTE')
      AND NOT has_function_privilege('service_role', 'private.authoring_audit(uuid,text,text,text,uuid,jsonb)', 'EXECUTE'),
    'authoring private helpers are closed to client and service roles');
  PERFORM pg_temp.assert_true('T007.identity.no_user_id_parameter',
    NOT EXISTS (
      SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public'
        AND (p.proname LIKE 'teacher_%' OR p.proname LIKE 'operator_%'
             OR p.proname LIKE 'course_%' OR p.proname LIKE 'lesson_%')
        AND pg_get_function_identity_arguments(p.oid) ILIKE '%user%'),
    'no operator/authoring RPC accepts a caller-supplied user identity');
  PERFORM pg_temp.assert_true('T007.grants.no_hard_delete_rpc',
    NOT EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public' AND p.proname LIKE '%hard%delete%'),
    'no hard-delete operation exists');
END $$;

SET LOCAL ROLE anon;
SELECT pg_temp.act(NULL);
DO $$ BEGIN
  BEGIN
    PERFORM public.course_create('X', NULL, 1000, 6, false, NULL);
    RAISE EXCEPTION 'CASE_FAIL|T007.anon.course_create_deny|anon executed course_create';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.anon.course_create_deny', 'anon lacks EXECUTE');
  END;
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;

-- Application intake ------------------------------------------------------------

DO $$ DECLARE v jsonb; BEGIN
  PERFORM pg_temp.act(NULL);
  v := public.teacher_apply('placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.unauthenticated.apply_deny', v, false, 'unauthenticated');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000105');
  v := public.teacher_apply('placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.under18.apply_deny', v, false, 'publisher_under_18');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000106');
  v := public.teacher_apply('placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.nodemo.apply_deny', v, false, 'publisher_age_unverified');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000104');
  v := public.teacher_apply('wrong-version');
  PERFORM pg_temp.assert_envelope('T007.applicant.terms_mismatch_deny', v, false, 'teacher_terms_version_mismatch');
  v := public.teacher_apply('placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.applicant.apply_allow', v, true);
  PERFORM pg_temp.assert_true('T007.applicant.apply_pending',
    v ->> 'status' = 'pending', 'application is pending');
  INSERT INTO pg_temp.ids VALUES ('applicant_application', (v ->> 'application_id')::uuid);
  v := public.teacher_apply('placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.applicant.reapply_pending_deny', v, false, 'teacher_application_exists');
  v := public.teacher_application_status();
  PERFORM pg_temp.assert_true('T007.applicant.status_visible',
    (v ->> 'ok')::boolean AND v ->> 'status' = 'pending', 'own status visible in product');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000109');
  v := public.teacher_apply('placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.rejected.reapply_allow', v, true);
END $$;

-- Operator application review -----------------------------------------------------

DO $$ DECLARE v jsonb; v_app uuid; BEGIN
  SELECT id INTO v_app FROM pg_temp.ids WHERE key = 'applicant_application';

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000101');
  v := public.operator_list_teacher_applications('pending');
  PERFORM pg_temp.assert_envelope('T007.nonoperator.list_applications_deny', v, false, 'operator_required');
  v := public.operator_review_teacher_application(v_app, 'approve', NULL);
  PERFORM pg_temp.assert_envelope('T007.nonoperator.review_deny', v, false, 'operator_required');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000108');
  v := public.operator_review_teacher_application(
    '09000000-0000-4000-8000-000000000308', 'approve', NULL);
  PERFORM pg_temp.assert_envelope('T007.operator.self_review_deny', v, false, 'operator_self_review_denied');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000103');
  v := public.operator_list_teacher_applications('pending');
  PERFORM pg_temp.assert_true('T007.operator.list_applications_allow',
    (v ->> 'ok')::boolean AND jsonb_array_length(v -> 'applications') >= 3,
    'operator sees pending queue');
  v := public.operator_review_teacher_application(v_app, 'reject', NULL);
  PERFORM pg_temp.assert_envelope('T007.operator.reject_reason_required', v, false, 'decision_reason_required');
  v := public.operator_review_teacher_application(v_app, 'approve', NULL);
  PERFORM pg_temp.assert_envelope('T007.operator.approve_allow', v, true);
  v := public.operator_review_teacher_application(v_app, 'approve', NULL);
  PERFORM pg_temp.assert_envelope('T007.operator.reapprove_deny', v, false, 'invalid_status_transition');
  v := public.operator_review_teacher_application(v_app, 'suspend', 'policy');
  PERFORM pg_temp.assert_envelope('T007.operator.suspend_allow', v, true);
  v := public.operator_review_teacher_application(v_app, 'reinstate', NULL);
  PERFORM pg_temp.assert_envelope('T007.operator.reinstate_allow', v, true);
END $$;

-- Course creation eligibility ------------------------------------------------------

DO $$ DECLARE v jsonb; BEGIN
  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000105');
  v := public.course_create('Under18 course', NULL, 1000, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('T007.under18.course_create_deny', v, false, 'publisher_under_18');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000110');
  v := public.course_create('Suspended course', NULL, 1000, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('T007.suspended.course_create_deny', v, false, 'teacher_suspended');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000101');
  v := public.course_create('  ', NULL, 1000, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('T007.owner.invalid_title_deny', v, false, 'invalid_course_values');
  v := public.course_create('Linked wrong', NULL, 1000, 6, false,
    '09000000-0000-4000-8000-000000000402');
  PERFORM pg_temp.assert_envelope('T007.owner.other_group_link_deny', v, false, 'linked_group_not_owned');
  v := public.course_create('First course', 'desc', 1000, 6, false,
    '09000000-0000-4000-8000-000000000401');
  PERFORM pg_temp.assert_envelope('T007.owner.course_create_allow', v, true);
  PERFORM pg_temp.assert_true('T007.owner.course_starts_draft',
    v -> 'course' ->> 'status' = 'draft', 'new course is a private draft');
  INSERT INTO pg_temp.ids VALUES ('course1', (v -> 'course' ->> 'course_id')::uuid);

  v := public.course_create('Free one', NULL, 0, NULL, true, NULL);
  PERFORM pg_temp.assert_envelope('T007.owner.free_course_allow', v, true);
  INSERT INTO pg_temp.ids VALUES ('free_course', (v -> 'course' ->> 'course_id')::uuid);
  v := public.course_create('Free two', NULL, 0, NULL, true, NULL);
  PERFORM pg_temp.assert_envelope('T007.owner.second_free_course_deny', v, false, 'free_course_limit');
END $$;

-- Lessons and ownership ---------------------------------------------------------------

DO $$ DECLARE v jsonb; c1 uuid; l1 uuid; l2 uuid; l3 uuid; BEGIN
  SELECT id INTO c1 FROM pg_temp.ids WHERE key = 'course1';

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000102');
  v := public.lesson_create(c1, 'Hijack', NULL);
  PERFORM pg_temp.assert_envelope('T007.other.lesson_create_deny', v, false, 'not_course_owner');
  v := public.course_get_mine(c1);
  PERFORM pg_temp.assert_envelope('T007.other.course_read_deny', v, false, 'not_course_owner');
  v := public.course_update(c1, 'Hijack', NULL, 1, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('T007.other.course_update_deny', v, false, 'not_course_owner');
  v := public.course_transition(c1, 'submit');
  PERFORM pg_temp.assert_envelope('T007.other.transition_deny', v, false, 'not_course_owner');
  v := public.course_soft_delete(c1);
  PERFORM pg_temp.assert_envelope('T007.other.soft_delete_deny', v, false, 'not_course_owner');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000103');
  v := public.course_update(c1, 'Operator edit', NULL, 1, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('T007.operator.course_update_deny', v, false, 'not_course_owner');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000101');
  v := public.course_transition(c1, 'submit');
  PERFORM pg_temp.assert_envelope('T007.owner.submit_without_lessons_deny', v, false, 'course_not_publish_ready');

  v := public.lesson_create(c1, 'Lesson A', NULL);
  PERFORM pg_temp.assert_envelope('T007.owner.lesson_create_allow', v, true);
  l1 := (v -> 'lesson' ->> 'lesson_id')::uuid;
  v := public.lesson_create(c1, 'Lesson B', NULL);
  l2 := (v -> 'lesson' ->> 'lesson_id')::uuid;
  v := public.lesson_create(c1, 'Lesson C', NULL);
  l3 := (v -> 'lesson' ->> 'lesson_id')::uuid;
  INSERT INTO pg_temp.ids VALUES ('lesson1', l1), ('lesson2', l2), ('lesson3', l3);

  v := public.lesson_reorder(c1, ARRAY[l3, l1, l2]);
  PERFORM pg_temp.assert_envelope('T007.owner.lesson_reorder_allow', v, true);
  PERFORM pg_temp.assert_true('T007.owner.lesson_order_applied',
    v -> 'lessons' -> 0 ->> 'title' = 'Lesson C'
      AND (v -> 'lessons' -> 0 ->> 'position')::int = 0,
    'reorder applied with dense positions');
  v := public.lesson_reorder(c1, ARRAY[l1, l2]);
  PERFORM pg_temp.assert_envelope('T007.owner.lesson_reorder_partial_deny', v, false, 'invalid_lesson_order');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000102');
  v := public.lesson_update(l1, 'Hijack', NULL);
  PERFORM pg_temp.assert_envelope('T007.other.lesson_update_deny', v, false, 'not_course_owner');
  v := public.lesson_delete(l1);
  PERFORM pg_temp.assert_envelope('T007.other.lesson_delete_deny', v, false, 'not_course_owner');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000101');
  v := public.lesson_update(l1, 'Lesson A2', 'd');
  PERFORM pg_temp.assert_envelope('T007.owner.lesson_update_allow', v, true);
  v := public.lesson_delete(l2);
  PERFORM pg_temp.assert_envelope('T007.owner.lesson_delete_allow', v, true);
  PERFORM pg_temp.assert_true('T007.owner.lesson_positions_dense',
    jsonb_array_length(v -> 'lessons') = 2
      AND (v -> 'lessons' -> 1 ->> 'position')::int = 1,
    'positions renumbered after delete');
END $$;

-- First-course review flow ---------------------------------------------------------------

DO $$ DECLARE v jsonb; c1 uuid; c2 uuid; BEGIN
  SELECT id INTO c1 FROM pg_temp.ids WHERE key = 'course1';
  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000101');
  v := public.course_transition(c1, 'publish');
  PERFORM pg_temp.assert_envelope('T007.owner.first_submit_allow', v, true);
  PERFORM pg_temp.assert_true('T007.owner.first_course_in_review',
    v -> 'course' ->> 'status' = 'in_review', 'first course waits for operator review');
  v := public.course_update(c1, 'Edit in review', NULL, 1000, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('T007.owner.edit_in_review_deny', v, false, 'course_not_editable');
  v := public.course_transition(c1, 'unpublish');
  PERFORM pg_temp.assert_envelope('T007.owner.unpublish_in_review_deny', v, false, 'invalid_status_transition');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000102');
  v := public.operator_review_course(c1, 'approve', NULL);
  PERFORM pg_temp.assert_envelope('T007.nonoperator.course_review_deny', v, false, 'operator_required');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000103');
  v := public.operator_list_course_reviews();
  PERFORM pg_temp.assert_true('T007.operator.review_queue_allow',
    (v ->> 'ok')::boolean AND EXISTS (
      SELECT 1 FROM jsonb_array_elements(v -> 'courses') e
      WHERE e ->> 'course_id' = c1::text),
    'first course appears in operator queue');
  v := public.operator_review_course(c1, 'reject', NULL);
  PERFORM pg_temp.assert_envelope('T007.operator.course_reject_reason_required', v, false, 'decision_reason_required');
  v := public.operator_review_course(c1, 'reject', 'needs work');
  PERFORM pg_temp.assert_envelope('T007.operator.course_reject_allow', v, true);
  PERFORM pg_temp.assert_true('T007.operator.rejected_back_to_draft',
    v -> 'course' ->> 'status' = 'draft', 'rejected course returns to draft');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000101');
  v := public.course_transition(c1, 'submit');
  PERFORM pg_temp.assert_true('T007.owner.resubmit_in_review',
    v -> 'course' ->> 'status' = 'in_review', 'resubmission still needs first review');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000103');
  v := public.operator_review_course(c1, 'approve', NULL);
  PERFORM pg_temp.assert_envelope('T007.operator.course_approve_allow', v, true);
  PERFORM pg_temp.assert_true('T007.operator.first_course_published',
    v -> 'course' ->> 'status' = 'published'
      AND v -> 'course' ->> 'first_course_reviewed_at' IS NOT NULL,
    'approved first course is published and marked reviewed');

  -- Later course publishes directly.
  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000101');
  v := public.course_create('Second course', NULL, 2000, 3, false, NULL);
  c2 := (v -> 'course' ->> 'course_id')::uuid;
  INSERT INTO pg_temp.ids VALUES ('course2', c2);
  v := public.lesson_create(c2, 'Only lesson', NULL);
  v := public.course_transition(c2, 'publish');
  PERFORM pg_temp.assert_true('T007.owner.second_course_direct_publish',
    (v ->> 'ok')::boolean AND v -> 'course' ->> 'status' = 'published',
    'later course publishes without operator review');

  v := public.course_transition(c2, 'unpublish');
  PERFORM pg_temp.assert_true('T007.owner.unpublish_allow',
    v -> 'course' ->> 'status' = 'unpublished', 'owner unpublishes');
  v := public.course_transition(c2, 'republish');
  PERFORM pg_temp.assert_true('T007.owner.republish_allow',
    v -> 'course' ->> 'status' = 'published', 'owner republishes');
  v := public.course_soft_delete(c2);
  PERFORM pg_temp.assert_envelope('T007.owner.soft_delete_published_deny', v, false, 'course_published_unpublish_first');
  v := public.course_transition(c2, 'unpublish');
  v := public.course_soft_delete(c2);
  PERFORM pg_temp.assert_envelope('T007.owner.soft_delete_allow', v, true);
  v := public.course_soft_delete(c2);
  PERFORM pg_temp.assert_envelope('T007.owner.soft_delete_idempotent', v, true);
  v := public.course_get_mine(c2);
  PERFORM pg_temp.assert_envelope('T007.owner.deleted_course_hidden', v, false, 'course_not_found');
END $$;

-- Operator self-review, takedown, reinstate ------------------------------------------------

DO $$ DECLARE v jsonb; c uuid; BEGIN
  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000107');
  v := public.course_create('Operator own course', NULL, 1000, 6, false, NULL);
  c := (v -> 'course' ->> 'course_id')::uuid;
  v := public.lesson_create(c, 'L', NULL);
  v := public.course_transition(c, 'submit');
  PERFORM pg_temp.assert_true('T007.opteacher.first_course_in_review',
    v -> 'course' ->> 'status' = 'in_review', 'operator-teacher first course in review');
  v := public.operator_review_course(c, 'approve', NULL);
  PERFORM pg_temp.assert_envelope('T007.operator.course_self_review_deny', v, false, 'operator_self_review_denied');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000103');
  v := public.operator_review_course(c, 'approve', NULL);
  PERFORM pg_temp.assert_envelope('T007.operator.other_operator_approve_allow', v, true);
  v := public.operator_takedown_course(c, NULL);
  PERFORM pg_temp.assert_envelope('T007.operator.takedown_reason_required', v, false, 'decision_reason_required');
  v := public.operator_takedown_course(c, 'policy violation');
  PERFORM pg_temp.assert_true('T007.operator.takedown_allow',
    (v ->> 'ok')::boolean AND v -> 'course' ->> 'status' = 'taken_down', 'course taken down');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000107');
  v := public.course_transition(c, 'republish');
  PERFORM pg_temp.assert_envelope('T007.owner.taken_down_transition_deny', v, false, 'invalid_status_transition');
  v := public.course_update(c, 'Edit taken down', NULL, 1000, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('T007.owner.taken_down_edit_deny', v, false, 'course_not_editable');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000101');
  v := public.operator_takedown_course(c, 'x');
  PERFORM pg_temp.assert_envelope('T007.nonoperator.takedown_deny', v, false, 'operator_required');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000103');
  v := public.operator_reinstate_course(c);
  PERFORM pg_temp.assert_true('T007.operator.reinstate_to_unpublished',
    (v ->> 'ok')::boolean AND v -> 'course' ->> 'status' = 'unpublished',
    'reinstate lands unpublished, owner must republish');
  v := public.operator_reinstate_course(c);
  PERFORM pg_temp.assert_envelope('T007.operator.reinstate_again_deny', v, false, 'invalid_status_transition');
END $$;

-- Configuration and plans ----------------------------------------------------------------------

DO $$ DECLARE v jsonb; BEGIN
  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000101');
  v := public.operator_set_configuration('max_material_bytes', '1024'::jsonb);
  PERFORM pg_temp.assert_envelope('T007.nonoperator.config_write_deny', v, false, 'operator_required');
  v := public.operator_list_configuration();
  PERFORM pg_temp.assert_envelope('T007.nonoperator.config_read_deny', v, false, 'operator_required');
  v := public.operator_update_plan('pro', 50000, 15, 100, 1000, true);
  PERFORM pg_temp.assert_envelope('T007.nonoperator.plan_write_deny', v, false, 'operator_required');
  v := public.course_list_plans();
  PERFORM pg_temp.assert_true('T007.authenticated.plans_read_allow',
    (v ->> 'ok')::boolean AND jsonb_array_length(v -> 'plans') = 3,
    'public-safe plan projection readable');

  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000103');
  v := public.operator_set_configuration('not_a_real_key', '1'::jsonb);
  PERFORM pg_temp.assert_envelope('T007.operator.config_whitelist_deny', v, false, 'configuration_key_not_allowed');
  v := public.operator_set_configuration('max_material_bytes', '"big"'::jsonb);
  PERFORM pg_temp.assert_envelope('T007.operator.config_type_deny', v, false, 'invalid_configuration_value');
  v := public.operator_set_configuration('max_material_bytes', '-5'::jsonb);
  PERFORM pg_temp.assert_envelope('T007.operator.config_negative_deny', v, false, 'invalid_configuration_value');
  v := public.operator_set_configuration('gateway_fee_rate_basis_points', '275'::jsonb);
  PERFORM pg_temp.assert_envelope('T007.operator.gateway_fee_allow', v, true);
  v := public.operator_set_configuration('gateway_fee_rate_basis_points', 'null'::jsonb);
  PERFORM pg_temp.assert_envelope('T007.operator.gateway_fee_null_allow', v, true);
  v := public.operator_set_configuration('uploads_enabled', 'false'::jsonb);
  PERFORM pg_temp.assert_envelope('T007.operator.kill_switch_allow', v, true);
  v := public.operator_set_configuration('uploads_enabled', 'true'::jsonb);
  v := public.operator_list_configuration();
  PERFORM pg_temp.assert_true('T007.operator.config_read_allow',
    (v ->> 'ok')::boolean AND v -> 'configuration' ? 'teacher_terms_version',
    'operator reads configuration including terms version');

  v := public.operator_update_plan('pro', -1, 15, 100, 1000, true);
  PERFORM pg_temp.assert_envelope('T007.operator.plan_invalid_deny', v, false, 'invalid_plan_values');
  v := public.operator_update_plan('pro', 50000, 15, 100, 1000, true);
  PERFORM pg_temp.assert_envelope('T007.operator.plan_update_allow', v, true);
END $$;

-- Reads, direct-table denial, audit --------------------------------------------------------------

DO $$ DECLARE v jsonb; n integer; BEGIN
  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000101');
  v := public.course_list_mine();
  PERFORM pg_temp.assert_true('T007.owner.list_mine_allow',
    (v ->> 'ok')::boolean AND jsonb_array_length(v -> 'courses') >= 2,
    'owner lists own non-deleted courses');
  BEGIN
    SELECT count(*) INTO n FROM public.courses;
    RAISE EXCEPTION 'CASE_FAIL|T007.authenticated.direct_table_deny|direct courses select returned %', n;
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.authenticated.direct_table_deny', 'direct courses select denied');
  END;
  BEGIN
    DELETE FROM public.courses WHERE id = (SELECT id FROM pg_temp.ids WHERE key = 'course1');
    RAISE EXCEPTION 'CASE_FAIL|T007.authenticated.hard_delete_deny|hard delete executed';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.authenticated.hard_delete_deny', 'hard delete denied');
  END;
END $$;

RESET ROLE;
DO $$ DECLARE n integer; BEGIN
  SELECT count(DISTINCT action) INTO n FROM public.audit_log
  WHERE action IN ('teacher_application_submitted', 'teacher_application_approve',
    'course_created', 'course_submit', 'course_review_approve', 'course_review_reject',
    'course_taken_down', 'course_reinstated', 'course_soft_deleted',
    'configuration_updated', 'plan_updated', 'lesson_created', 'lessons_reordered');
  PERFORM pg_temp.assert_true('T007.audit.transitions_recorded', n >= 12,
    'auditable transitions recorded, distinct actions=' || n);
  PERFORM pg_temp.assert_true('T007.audit.no_dob_in_metadata',
    NOT EXISTS (SELECT 1 FROM public.audit_log WHERE metadata::text ILIKE '%date_of_birth%'),
    'audit metadata carries no date of birth');
END $$;

-- Review fixes 0031: reinstate/republish safety + suspended authoring writes --
RESET ROLE;
INSERT INTO auth.users (id, email) VALUES
  ('09000000-0000-4000-8000-000000000901', 'fix-teacher@example.test'),
  ('09000000-0000-4000-8000-000000000902', 'fix-operator@example.test'),
  ('09000000-0000-4000-8000-000000000903', 'fix-suspended@example.test')
ON CONFLICT (id) DO NOTHING;
INSERT INTO public.profiles (id) SELECT id FROM auth.users
WHERE id::text LIKE '09000000-%00000000090%' ON CONFLICT (id) DO NOTHING;
INSERT INTO private.user_demographics (user_id, date_of_birth) VALUES
  ('09000000-0000-4000-8000-000000000901', '1990-01-01'),
  ('09000000-0000-4000-8000-000000000902', '1990-01-01'),
  ('09000000-0000-4000-8000-000000000903', '1990-01-01')
ON CONFLICT (user_id) DO UPDATE SET date_of_birth = EXCLUDED.date_of_birth;
INSERT INTO public.teacher_terms_acceptances (teacher_user_id, terms_version) VALUES
  ('09000000-0000-4000-8000-000000000901', 'placeholder-v1'),
  ('09000000-0000-4000-8000-000000000903', 'placeholder-v1')
ON CONFLICT DO NOTHING;
INSERT INTO public.teacher_approvals (teacher_user_id, status, reviewed_by, reviewed_at, decision_reason) VALUES
  ('09000000-0000-4000-8000-000000000901', 'approved', '09000000-0000-4000-8000-000000000902', now(), NULL),
  ('09000000-0000-4000-8000-000000000903', 'suspended', '09000000-0000-4000-8000-000000000902', now(), 'policy')
ON CONFLICT (teacher_user_id) DO UPDATE SET status = EXCLUDED.status;
INSERT INTO public.operator_capabilities (user_id, granted_by)
VALUES ('09000000-0000-4000-8000-000000000902', NULL) ON CONFLICT (user_id) DO NOTHING;
INSERT INTO public.courses (id, owner_id, title, price_piasters, access_duration_months, status) VALUES
  ('09000000-0000-4000-8000-000000000911', '09000000-0000-4000-8000-000000000901', 'Never reviewed draft', 1000, 6, 'draft'),
  ('09000000-0000-4000-8000-000000000912', '09000000-0000-4000-8000-000000000901', 'Unpublished never reviewed', 1000, 6, 'unpublished'),
  ('09000000-0000-4000-8000-000000000913', '09000000-0000-4000-8000-000000000901', 'Reviewed no lessons', 1000, 6, 'unpublished'),
  ('09000000-0000-4000-8000-000000000914', '09000000-0000-4000-8000-000000000903', 'Suspended published', 1000, 6, 'published'),
  ('09000000-0000-4000-8000-000000000915', '09000000-0000-4000-8000-000000000903', 'Suspended unpublished', 1000, 6, 'unpublished'),
  ('09000000-0000-4000-8000-000000000916', '09000000-0000-4000-8000-000000000903', 'Suspended draft', 1000, 6, 'draft')
ON CONFLICT (id) DO NOTHING;
UPDATE public.courses SET first_course_reviewed_at = now(), published_at = now()
WHERE id = '09000000-0000-4000-8000-000000000913';
UPDATE public.courses SET published_at = now()
WHERE id = '09000000-0000-4000-8000-000000000914';
INSERT INTO public.lessons (id, course_id, title, position) VALUES
  ('09000000-0000-4000-8000-000000000921', '09000000-0000-4000-8000-000000000914', 'L1', 0),
  ('09000000-0000-4000-8000-000000000922', '09000000-0000-4000-8000-000000000915', 'L1', 0)
ON CONFLICT (id) DO NOTHING;

SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000902');
  v := public.operator_takedown_course('09000000-0000-4000-8000-000000000911', 'review');
  PERFORM pg_temp.assert_envelope('FIX1.takedown_draft_allow', v, true);
  v := public.operator_reinstate_course('09000000-0000-4000-8000-000000000911');
  PERFORM pg_temp.assert_true('FIX1.reinstate_never_reviewed_to_draft',
    (v -> 'course' ->> 'status') = 'draft', 'reinstate of never-reviewed course lands in draft: ' || v::text);
  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000901');
  v := public.course_transition('09000000-0000-4000-8000-000000000911', 'republish');
  PERFORM pg_temp.assert_envelope('FIX1.republish_after_reinstate_deny', v, false);
  v := public.course_transition('09000000-0000-4000-8000-000000000912', 'republish');
  PERFORM pg_temp.assert_envelope('FIX1.republish_never_reviewed_deny', v, false, 'course_review_required');
  v := public.course_transition('09000000-0000-4000-8000-000000000913', 'republish');
  PERFORM pg_temp.assert_envelope('FIX1.republish_zero_lessons_deny', v, false, 'course_not_publish_ready');
  -- Suspended teacher: every authoring write denied.
  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000903');
  v := public.course_update('09000000-0000-4000-8000-000000000914', 'Hijack', NULL, 1000, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('FIX2.suspended_course_update_published_deny', v, false, 'teacher_suspended');
  v := public.lesson_create('09000000-0000-4000-8000-000000000915', 'New', NULL);
  PERFORM pg_temp.assert_envelope('FIX2.suspended_lesson_create_deny', v, false, 'teacher_suspended');
  v := public.lesson_update('09000000-0000-4000-8000-000000000922', 'Renamed', NULL);
  PERFORM pg_temp.assert_envelope('FIX2.suspended_lesson_update_deny', v, false, 'teacher_suspended');
  v := public.lesson_delete('09000000-0000-4000-8000-000000000922');
  PERFORM pg_temp.assert_envelope('FIX2.suspended_lesson_delete_deny', v, false, 'teacher_suspended');
  v := public.lesson_reorder('09000000-0000-4000-8000-000000000915',
    ARRAY['09000000-0000-4000-8000-000000000922']::uuid[]);
  PERFORM pg_temp.assert_envelope('FIX2.suspended_lesson_reorder_deny', v, false, 'teacher_suspended');
  v := public.course_transition('09000000-0000-4000-8000-000000000914', 'unpublish');
  PERFORM pg_temp.assert_envelope('FIX2.suspended_transition_deny', v, false, 'teacher_suspended');
  v := public.course_soft_delete('09000000-0000-4000-8000-000000000916');
  PERFORM pg_temp.assert_envelope('FIX2.suspended_soft_delete_deny', v, false, 'teacher_suspended');
END $$;
RESET ROLE;

-- Markdown policy enforced server-side (0033, review of dfa7daa).
SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb; v_course uuid;
BEGIN
  PERFORM pg_temp.act('09000000-0000-4000-8000-000000000901');
  v := public.course_create('MD link', '[x](https://example.com)', 1000, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('MD.course_create_link_deny', v, false, 'markdown_links_not_allowed');
  v := public.course_create('MD code', 'arr[i][j] and `List<int>` at http://localhost:3000', 1000, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('MD.course_create_programming_allow', v, true);
  v_course := (v -> 'course' ->> 'course_id')::uuid;
  v := public.course_update(v_course, 'MD code', '![x](https://example.com/a.png)', 1000, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('MD.course_update_image_deny', v, false, 'markdown_images_not_allowed');
  v := public.lesson_create(v_course, 'L', '<b>bold</b>');
  PERFORM pg_temp.assert_envelope('MD.lesson_create_html_deny', v, false, 'markdown_html_not_allowed');
  v := public.lesson_create(v_course, 'L', 'handlers[name](event) and "<div>"');
  PERFORM pg_temp.assert_envelope('MD.lesson_create_programming_allow', v, true);
  v := public.lesson_update((v -> 'lesson' ->> 'lesson_id')::uuid, 'L', '[x](https://example.com)');
  PERFORM pg_temp.assert_envelope('MD.lesson_update_link_deny', v, false, 'markdown_links_not_allowed');
END $$;
RESET ROLE;
