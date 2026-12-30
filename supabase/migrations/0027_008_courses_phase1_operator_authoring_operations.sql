-- 008 Courses Phase 1 (T007, operator + authoring slice): narrow database
-- operations for teacher application intake/review, operator course review,
-- takedown/reinstate, operator configuration/plans, and owner course/lesson
-- authoring. Same contract as 0026: SECURITY DEFINER, actor only from
-- auth.uid() (no caller-supplied user id anywhere), pinned search_path,
-- jsonb envelopes {ok:true,...} / {ok:false,error_code:...}, EXECUTE revoked
-- from PUBLIC/anon/service_role (Supabase default ACLs grant service_role,
-- so it is revoked explicitly) and granted to authenticated only. Private
-- helpers are closed to every client/service role. Every state transition
-- writes an audit_log row in the same transaction. Private date of birth is
-- read only inside these functions to compute publisher age; it is never
-- returned. Age/consent registration operations are a later T007 slice.

-- Placeholder teacher terms version (spec OQ4/OQ32): development only, final
-- legal text gates live launch. Operator may rotate it via configuration.
INSERT INTO public.configuration (key, value)
VALUES ('teacher_terms_version', '"placeholder-v1"'::jsonb)
ON CONFLICT (key) DO NOTHING;

-- ---------------------------------------------------------------------------
-- Private helpers (not exposed by PostgREST, no client/service grants).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION private.authoring_is_operator(p_actor uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$ SELECT EXISTS (SELECT 1 FROM public.operator_capabilities oc WHERE oc.user_id = p_actor) $$;

-- Returns NULL when the actor may publish, else the denial error_code.
-- Publisher must be a verified adult (private DOB on file, age >= 18),
-- have accepted the current placeholder terms version, and be approved.
CREATE OR REPLACE FUNCTION private.authoring_publisher_denial(p_actor uuid)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_dob date;
  v_terms text;
  v_status text;
BEGIN
  SELECT d.date_of_birth INTO v_dob FROM private.user_demographics d WHERE d.user_id = p_actor;
  IF v_dob IS NULL THEN RETURN 'publisher_age_unverified'; END IF;
  IF v_dob > (CURRENT_DATE - interval '18 years')::date THEN RETURN 'publisher_under_18'; END IF;
  SELECT c.value #>> '{}' INTO v_terms FROM public.configuration c WHERE c.key = 'teacher_terms_version';
  IF v_terms IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.teacher_terms_acceptances t
    WHERE t.teacher_user_id = p_actor AND t.terms_version = v_terms
  ) THEN RETURN 'teacher_terms_not_accepted'; END IF;
  SELECT a.status INTO v_status FROM public.teacher_approvals a WHERE a.teacher_user_id = p_actor;
  IF v_status IS NULL OR v_status <> 'approved' THEN
    IF v_status = 'suspended' THEN RETURN 'teacher_suspended'; END IF;
    RETURN 'teacher_not_approved';
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION private.authoring_audit(
  p_actor uuid, p_capability text, p_action text,
  p_target_type text, p_target_id uuid, p_metadata jsonb DEFAULT '{}'::jsonb
) RETURNS void LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  INSERT INTO public.audit_log (actor_user_id, actor_capability, action, target_type, target_id, metadata)
  VALUES (p_actor, p_capability, p_action, p_target_type, p_target_id, COALESCE(p_metadata, '{}'::jsonb))
$$;

CREATE OR REPLACE FUNCTION private.authoring_course_json(p_course public.courses)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_build_object(
    'course_id', p_course.id, 'owner_id', p_course.owner_id,
    'linked_group_id', p_course.linked_group_id,
    'title', p_course.title, 'description', p_course.description,
    'price_piasters', p_course.price_piasters, 'currency', p_course.currency,
    'access_duration_months', p_course.access_duration_months,
    'unlimited_access', p_course.unlimited_access,
    'status', p_course.status,
    'first_course_reviewed_at', p_course.first_course_reviewed_at,
    'published_at', p_course.published_at,
    'taken_down_at', p_course.taken_down_at,
    'takedown_reason', p_course.takedown_reason,
    'deleted_at', p_course.deleted_at,
    'created_at', p_course.created_at, 'updated_at', p_course.updated_at)
$$;

CREATE OR REPLACE FUNCTION private.authoring_lessons_json(p_course_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'lesson_id', l.id, 'course_id', l.course_id, 'title', l.title,
      'description', l.description, 'position', l.position,
      'created_at', l.created_at, 'updated_at', l.updated_at)
    ORDER BY l.position), '[]'::jsonb)
  FROM public.lessons l WHERE l.course_id = p_course_id
$$;

REVOKE ALL ON FUNCTION private.authoring_is_operator(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.authoring_publisher_denial(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.authoring_audit(uuid, text, text, text, uuid, jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.authoring_course_json(public.courses) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.authoring_lessons_json(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Teacher application intake and own status.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.teacher_apply(p_terms_version text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_dob date;
  v_current_terms text;
  v_existing public.teacher_approvals%ROWTYPE;
  v_row public.teacher_approvals%ROWTYPE;
  v_had_existing boolean := false;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT d.date_of_birth INTO v_dob FROM private.user_demographics d WHERE d.user_id = v_uid;
  IF v_dob IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'publisher_age_unverified'); END IF;
  IF v_dob > (CURRENT_DATE - interval '18 years')::date THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'publisher_under_18');
  END IF;
  SELECT c.value #>> '{}' INTO v_current_terms FROM public.configuration c WHERE c.key = 'teacher_terms_version';
  IF p_terms_version IS NULL OR v_current_terms IS NULL OR p_terms_version <> v_current_terms THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'teacher_terms_version_mismatch',
      'current_terms_version', v_current_terms);
  END IF;

  SELECT * INTO v_existing FROM public.teacher_approvals a WHERE a.teacher_user_id = v_uid FOR UPDATE;
  v_had_existing := FOUND;
  IF v_had_existing AND v_existing.status IN ('approved', 'pending', 'suspended') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'teacher_application_exists',
      'status', v_existing.status);
  END IF;

  INSERT INTO public.teacher_terms_acceptances (teacher_user_id, terms_version)
  VALUES (v_uid, p_terms_version)
  ON CONFLICT (teacher_user_id, terms_version) DO NOTHING;

  IF v_had_existing THEN
    -- Re-application after rejection returns to pending for a fresh review.
    UPDATE public.teacher_approvals
    SET status = 'pending', requested_at = now(), reviewed_at = NULL,
        reviewed_by = NULL, decision_reason = NULL, updated_at = now()
    WHERE id = v_existing.id RETURNING * INTO v_row;
  ELSE
    INSERT INTO public.teacher_approvals (teacher_user_id, status)
    VALUES (v_uid, 'pending') RETURNING * INTO v_row;
  END IF;

  PERFORM private.authoring_audit(v_uid, 'teacher', 'teacher_application_submitted',
    'teacher_approval', v_row.id, jsonb_build_object('terms_version', p_terms_version));
  RETURN jsonb_build_object('ok', true, 'application_id', v_row.id, 'status', v_row.status);
END;
$$;

CREATE OR REPLACE FUNCTION public.teacher_application_status()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_row public.teacher_approvals%ROWTYPE;
  v_terms text;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT c.value #>> '{}' INTO v_terms FROM public.configuration c WHERE c.key = 'teacher_terms_version';
  SELECT * INTO v_row FROM public.teacher_approvals a WHERE a.teacher_user_id = v_uid;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', true, 'status', 'none', 'current_terms_version', v_terms);
  END IF;
  RETURN jsonb_build_object('ok', true, 'application_id', v_row.id, 'status', v_row.status,
    'requested_at', v_row.requested_at, 'reviewed_at', v_row.reviewed_at,
    'decision_reason', v_row.decision_reason, 'current_terms_version', v_terms);
END;
$$;

-- ---------------------------------------------------------------------------
-- Operator: teacher application queue and review (no self-review).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.operator_list_teacher_applications(p_status text DEFAULT 'pending')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF NOT private.authoring_is_operator(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_required');
  END IF;
  IF p_status IS NOT NULL AND p_status NOT IN ('pending', 'approved', 'rejected', 'suspended') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_status');
  END IF;
  RETURN jsonb_build_object('ok', true, 'applications', COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
        'application_id', a.id, 'teacher_user_id', a.teacher_user_id,
        'status', a.status, 'requested_at', a.requested_at,
        'reviewed_at', a.reviewed_at, 'decision_reason', a.decision_reason)
      ORDER BY a.requested_at)
    FROM public.teacher_approvals a
    WHERE p_status IS NULL OR a.status = p_status
  ), '[]'::jsonb));
END;
$$;

CREATE OR REPLACE FUNCTION public.operator_review_teacher_application(
  p_application_id uuid, p_decision text, p_reason text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_row public.teacher_approvals%ROWTYPE;
  v_next text;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF NOT private.authoring_is_operator(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_required');
  END IF;
  IF p_decision IS NULL OR p_decision NOT IN ('approve', 'reject', 'suspend', 'reinstate') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_decision');
  END IF;
  SELECT * INTO v_row FROM public.teacher_approvals a WHERE a.id = p_application_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error_code', 'application_not_found'); END IF;
  IF v_row.teacher_user_id = v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_self_review_denied');
  END IF;
  v_next := CASE
    WHEN p_decision = 'approve' AND v_row.status = 'pending' THEN 'approved'
    WHEN p_decision = 'reject' AND v_row.status = 'pending' THEN 'rejected'
    WHEN p_decision = 'suspend' AND v_row.status = 'approved' THEN 'suspended'
    WHEN p_decision = 'reinstate' AND v_row.status = 'suspended' THEN 'approved'
    ELSE NULL END;
  IF v_next IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_status_transition', 'status', v_row.status);
  END IF;
  IF p_decision IN ('reject', 'suspend') AND (p_reason IS NULL OR length(btrim(p_reason)) = 0) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'decision_reason_required');
  END IF;
  UPDATE public.teacher_approvals
  SET status = v_next, reviewed_at = now(), reviewed_by = v_uid,
      decision_reason = CASE WHEN p_decision IN ('reject', 'suspend') THEN btrim(p_reason) ELSE NULL END,
      updated_at = now()
  WHERE id = v_row.id RETURNING * INTO v_row;
  PERFORM private.authoring_audit(v_uid, 'operator', 'teacher_application_' || p_decision,
    'teacher_approval', v_row.id,
    jsonb_build_object('teacher_user_id', v_row.teacher_user_id, 'status', v_next,
      'reason', v_row.decision_reason));
  RETURN jsonb_build_object('ok', true, 'application_id', v_row.id, 'status', v_row.status);
END;
$$;

-- ---------------------------------------------------------------------------
-- Operator: first-course review queue, review, takedown, reinstate.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.operator_list_course_reviews()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF NOT private.authoring_is_operator(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_required');
  END IF;
  RETURN jsonb_build_object('ok', true, 'courses', COALESCE((
    SELECT jsonb_agg(private.authoring_course_json(c) ORDER BY c.updated_at)
    FROM public.courses c
    WHERE c.status = 'in_review' AND c.deleted_at IS NULL
  ), '[]'::jsonb));
END;
$$;

CREATE OR REPLACE FUNCTION public.operator_get_course(p_course_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF NOT private.authoring_is_operator(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_required');
  END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found'); END IF;
  RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course),
    'lessons', private.authoring_lessons_json(v_course.id));
END;
$$;

CREATE OR REPLACE FUNCTION public.operator_review_course(
  p_course_id uuid, p_decision text, p_reason text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF NOT private.authoring_is_operator(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_required');
  END IF;
  IF p_decision IS NULL OR p_decision NOT IN ('approve', 'reject') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_decision');
  END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id FOR UPDATE;
  IF NOT FOUND OR v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found');
  END IF;
  IF v_course.owner_id = v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_self_review_denied');
  END IF;
  IF v_course.status <> 'in_review' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_status_transition', 'status', v_course.status);
  END IF;
  IF p_decision = 'reject' AND (p_reason IS NULL OR length(btrim(p_reason)) = 0) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'decision_reason_required');
  END IF;
  IF p_decision = 'approve' THEN
    UPDATE public.courses
    SET status = 'published', published_at = COALESCE(published_at, now()),
        first_course_reviewed_at = COALESCE(first_course_reviewed_at, now()),
        updated_at = now()
    WHERE id = v_course.id RETURNING * INTO v_course;
  ELSE
    -- Rejection returns the course to draft; the reason lives in the audit
    -- record (schema has no course review-reason column).
    UPDATE public.courses SET status = 'draft', updated_at = now()
    WHERE id = v_course.id RETURNING * INTO v_course;
  END IF;
  PERFORM private.authoring_audit(v_uid, 'operator', 'course_review_' || p_decision,
    'course', v_course.id,
    jsonb_build_object('owner_id', v_course.owner_id, 'status', v_course.status,
      'reason', NULLIF(btrim(COALESCE(p_reason, '')), '')));
  RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course));
END;
$$;

CREATE OR REPLACE FUNCTION public.operator_takedown_course(p_course_id uuid, p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF NOT private.authoring_is_operator(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_required');
  END IF;
  IF p_reason IS NULL OR length(btrim(p_reason)) = 0 THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'decision_reason_required');
  END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id FOR UPDATE;
  IF NOT FOUND OR v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found');
  END IF;
  IF v_course.status = 'taken_down' THEN
    RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course));
  END IF;
  UPDATE public.courses
  SET status = 'taken_down', taken_down_at = now(), taken_down_by = v_uid,
      takedown_reason = btrim(p_reason), updated_at = now()
  WHERE id = v_course.id RETURNING * INTO v_course;
  PERFORM private.authoring_audit(v_uid, 'operator', 'course_taken_down', 'course', v_course.id,
    jsonb_build_object('owner_id', v_course.owner_id, 'reason', v_course.takedown_reason));
  RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course));
END;
$$;

CREATE OR REPLACE FUNCTION public.operator_reinstate_course(p_course_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF NOT private.authoring_is_operator(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_required');
  END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id FOR UPDATE;
  IF NOT FOUND OR v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found');
  END IF;
  IF v_course.status <> 'taken_down' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_status_transition', 'status', v_course.status);
  END IF;
  -- Reinstate lands in unpublished: the owner explicitly republishes, so a
  -- takedown is never silently undone into the public catalog.
  UPDATE public.courses
  SET status = 'unpublished', taken_down_at = NULL, taken_down_by = NULL,
      takedown_reason = NULL, updated_at = now()
  WHERE id = v_course.id RETURNING * INTO v_course;
  PERFORM private.authoring_audit(v_uid, 'operator', 'course_reinstated', 'course', v_course.id,
    jsonb_build_object('owner_id', v_course.owner_id, 'status', v_course.status));
  RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course));
END;
$$;

-- ---------------------------------------------------------------------------
-- Operator: configuration (whitelisted keys, typed values) and plans.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.operator_list_configuration()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF NOT private.authoring_is_operator(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_required');
  END IF;
  RETURN jsonb_build_object('ok', true, 'configuration', COALESCE((
    SELECT jsonb_object_agg(c.key, c.value) FROM public.configuration c
  ), '{}'::jsonb));
END;
$$;

CREATE OR REPLACE FUNCTION public.operator_set_configuration(p_key text, p_value jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_kind text;
  v_old jsonb;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF NOT private.authoring_is_operator(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_required');
  END IF;
  v_kind := CASE p_key
    WHEN 'payments_enabled' THEN 'boolean'
    WHEN 'uploads_enabled' THEN 'boolean'
    WHEN 'payouts_enabled' THEN 'boolean'
    WHEN 'payout_schedule' THEN 'string'
    WHEN 'teacher_terms_version' THEN 'string'
    WHEN 'gateway_fee_rate_basis_points' THEN 'nullable_nonneg_int'
    WHEN 'gateway_fee_fixed_piasters' THEN 'nullable_nonneg_int'
    WHEN 'teacher_debit_write_off_trigger' THEN 'nullable_nonneg_int'
    WHEN 'refund_review_buffer' THEN 'nonneg_int'
    WHEN 'payment_fulfillment_retry_limit' THEN 'nonneg_int'
    WHEN 'refund_command_retry_limit' THEN 'nonneg_int'
    WHEN 'video_upload_attempt_limit' THEN 'nonneg_int'
    WHEN 'max_concurrent_video_processing' THEN 'nonneg_int'
    WHEN 'upload_session_ttl_seconds' THEN 'nonneg_int'
    WHEN 'payout_daily_cap_piasters' THEN 'nonneg_int'
    WHEN 'teacher_debit_reserve_cap_piasters' THEN 'nonneg_int'
    WHEN 'max_material_bytes' THEN 'nonneg_int'
    WHEN 'max_video_bytes' THEN 'nonneg_int'
    WHEN 'minimum_payout_piasters' THEN 'nonneg_int'
    WHEN 'max_pending_material_uploads_per_teacher' THEN 'nonneg_int'
    ELSE NULL END;
  IF v_kind IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'configuration_key_not_allowed');
  END IF;
  IF p_value IS NULL
     OR (v_kind = 'boolean' AND jsonb_typeof(p_value) <> 'boolean')
     OR (v_kind = 'string' AND (jsonb_typeof(p_value) <> 'string'
          OR length(btrim(p_value #>> '{}')) = 0 OR length(p_value #>> '{}') > 200))
     OR (v_kind IN ('nonneg_int', 'nullable_nonneg_int')
          AND NOT (jsonb_typeof(p_value) = 'number'
            AND (p_value #>> '{}')::numeric >= 0
            AND (p_value #>> '{}')::numeric = trunc((p_value #>> '{}')::numeric)
            AND (p_value #>> '{}')::numeric <= 9007199254740991)
          AND NOT (v_kind = 'nullable_nonneg_int' AND p_value = 'null'::jsonb))
  THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_configuration_value');
  END IF;
  SELECT c.value INTO v_old FROM public.configuration c WHERE c.key = p_key FOR UPDATE;
  INSERT INTO public.configuration (key, value, updated_at, updated_by)
  VALUES (p_key, p_value, now(), v_uid)
  ON CONFLICT (key) DO UPDATE
    SET value = EXCLUDED.value, updated_at = now(), updated_by = v_uid;
  PERFORM private.authoring_audit(v_uid, 'operator', 'configuration_updated', 'configuration', NULL,
    jsonb_build_object('key', p_key, 'old_value', v_old, 'new_value', p_value));
  RETURN jsonb_build_object('ok', true, 'key', p_key, 'value', p_value);
END;
$$;

CREATE OR REPLACE FUNCTION public.course_list_plans()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  RETURN jsonb_build_object('ok', true, 'plans', COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
        'code', p.code, 'monthly_price_piasters', p.monthly_price_piasters,
        'paid_course_limit', p.paid_course_limit,
        'video_hour_cap_hours', p.video_hour_cap_hours,
        'commission_rate_basis_points', p.commission_rate_basis_points,
        'is_active', p.is_active) ORDER BY p.monthly_price_piasters)
    FROM public.plans p WHERE p.is_active
  ), '[]'::jsonb));
END;
$$;

CREATE OR REPLACE FUNCTION public.operator_update_plan(
  p_code text, p_monthly_price_piasters bigint, p_paid_course_limit integer,
  p_video_hour_cap_hours integer, p_commission_rate_basis_points integer,
  p_is_active boolean
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_plan public.plans%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF NOT private.authoring_is_operator(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_required');
  END IF;
  IF p_code IS NULL OR p_code NOT IN ('free', 'pro', 'ultra')
     OR p_monthly_price_piasters IS NULL OR p_monthly_price_piasters < 0
     OR p_paid_course_limit IS NULL OR p_paid_course_limit < 0
     OR p_video_hour_cap_hours IS NULL OR p_video_hour_cap_hours < 0
     OR p_commission_rate_basis_points IS NULL
     OR p_commission_rate_basis_points NOT BETWEEN 0 AND 10000
     OR p_is_active IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_plan_values');
  END IF;
  UPDATE public.plans
  SET monthly_price_piasters = p_monthly_price_piasters,
      paid_course_limit = p_paid_course_limit,
      video_hour_cap_hours = p_video_hour_cap_hours,
      commission_rate_basis_points = p_commission_rate_basis_points,
      is_active = p_is_active, updated_at = now()
  WHERE code = p_code RETURNING * INTO v_plan;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error_code', 'plan_not_found'); END IF;
  PERFORM private.authoring_audit(v_uid, 'operator', 'plan_updated', 'plan', v_plan.id,
    jsonb_build_object('code', v_plan.code,
      'monthly_price_piasters', v_plan.monthly_price_piasters,
      'paid_course_limit', v_plan.paid_course_limit,
      'video_hour_cap_hours', v_plan.video_hour_cap_hours,
      'commission_rate_basis_points', v_plan.commission_rate_basis_points,
      'is_active', v_plan.is_active));
  RETURN jsonb_build_object('ok', true, 'plan', jsonb_build_object(
    'code', v_plan.code, 'monthly_price_piasters', v_plan.monthly_price_piasters,
    'paid_course_limit', v_plan.paid_course_limit,
    'video_hour_cap_hours', v_plan.video_hour_cap_hours,
    'commission_rate_basis_points', v_plan.commission_rate_basis_points,
    'is_active', v_plan.is_active));
END;
$$;

-- ---------------------------------------------------------------------------
-- Owner authoring: courses.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.course_create(
  p_title text, p_description text, p_price_piasters bigint,
  p_access_duration_months integer, p_unlimited_access boolean,
  p_linked_group_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_denial text;
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  v_denial := private.authoring_publisher_denial(v_uid);
  IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;
  IF p_title IS NULL OR length(btrim(p_title)) = 0 OR length(p_title) > 300
     OR p_price_piasters IS NULL OR p_price_piasters < 0
     OR COALESCE(p_unlimited_access, false) = false
        AND (p_access_duration_months IS NULL OR p_access_duration_months <= 0) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_course_values');
  END IF;
  IF p_linked_group_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.groups g WHERE g.id = p_linked_group_id AND g.owner_id = v_uid
  ) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'linked_group_not_owned');
  END IF;
  BEGIN
    INSERT INTO public.courses (owner_id, linked_group_id, title, description,
      price_piasters, access_duration_months, unlimited_access, status)
    VALUES (v_uid, p_linked_group_id, btrim(p_title), p_description,
      p_price_piasters,
      CASE WHEN COALESCE(p_unlimited_access, false) THEN NULL ELSE p_access_duration_months END,
      COALESCE(p_unlimited_access, false), 'draft')
    RETURNING * INTO v_course;
  EXCEPTION WHEN unique_violation THEN
    -- courses_one_free_priced_course_per_owner_idx (soft-deleted free courses
    -- keep counting, per FR-024).
    RETURN jsonb_build_object('ok', false, 'error_code', 'free_course_limit');
  END;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'course_created', 'course', v_course.id,
    jsonb_build_object('status', 'draft', 'price_piasters', v_course.price_piasters));
  RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course));
END;
$$;

CREATE OR REPLACE FUNCTION public.course_update(
  p_course_id uuid, p_title text, p_description text, p_price_piasters bigint,
  p_access_duration_months integer, p_unlimited_access boolean,
  p_linked_group_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id FOR UPDATE;
  IF NOT FOUND OR v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found');
  END IF;
  IF v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;
  IF v_course.status IN ('in_review', 'taken_down') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_editable', 'status', v_course.status);
  END IF;
  IF p_title IS NULL OR length(btrim(p_title)) = 0 OR length(p_title) > 300
     OR p_price_piasters IS NULL OR p_price_piasters < 0
     OR COALESCE(p_unlimited_access, false) = false
        AND (p_access_duration_months IS NULL OR p_access_duration_months <= 0) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_course_values');
  END IF;
  IF p_linked_group_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.groups g WHERE g.id = p_linked_group_id AND g.owner_id = v_uid
  ) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'linked_group_not_owned');
  END IF;
  BEGIN
    UPDATE public.courses
    SET title = btrim(p_title), description = p_description,
        price_piasters = p_price_piasters,
        access_duration_months = CASE WHEN COALESCE(p_unlimited_access, false)
          THEN NULL ELSE p_access_duration_months END,
        unlimited_access = COALESCE(p_unlimited_access, false),
        linked_group_id = p_linked_group_id, updated_at = now()
    WHERE id = v_course.id RETURNING * INTO v_course;
  EXCEPTION WHEN unique_violation THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'free_course_limit');
  END;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'course_updated', 'course', v_course.id,
    jsonb_build_object('status', v_course.status, 'price_piasters', v_course.price_piasters));
  RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course));
END;
$$;

CREATE OR REPLACE FUNCTION public.course_list_mine()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  RETURN jsonb_build_object('ok', true, 'courses', COALESCE((
    SELECT jsonb_agg(private.authoring_course_json(c) ORDER BY c.updated_at DESC)
    FROM public.courses c WHERE c.owner_id = v_uid AND c.deleted_at IS NULL
  ), '[]'::jsonb));
END;
$$;

CREATE OR REPLACE FUNCTION public.course_get_mine(p_course_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id;
  IF NOT FOUND OR v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found');
  END IF;
  IF v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;
  RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course),
    'lessons', private.authoring_lessons_json(v_course.id));
END;
$$;

-- Lifecycle: submit/publish (first course -> in_review, later -> published),
-- unpublish, republish, withdraw. Taken-down courses accept no owner action.
CREATE OR REPLACE FUNCTION public.course_transition(p_course_id uuid, p_action text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_course public.courses%ROWTYPE;
  v_denial text;
  v_next text;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF p_action IS NULL OR p_action NOT IN ('submit', 'publish', 'unpublish', 'republish', 'withdraw') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_action');
  END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id FOR UPDATE;
  IF NOT FOUND OR v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found');
  END IF;
  IF v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;

  IF p_action IN ('submit', 'publish') AND v_course.status = 'draft' THEN
    v_denial := private.authoring_publisher_denial(v_uid);
    IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;
    IF NOT EXISTS (SELECT 1 FROM public.lessons l WHERE l.course_id = v_course.id) THEN
      RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_publish_ready');
    END IF;
    -- First course ever submitted goes to operator review; once any course
    -- of this teacher has been reviewed, later courses publish directly.
    IF v_course.first_course_reviewed_at IS NULL AND NOT EXISTS (
      SELECT 1 FROM public.courses c
      WHERE c.owner_id = v_uid AND c.first_course_reviewed_at IS NOT NULL
    ) THEN
      v_next := 'in_review';
    ELSE
      v_next := 'published';
    END IF;
  ELSIF p_action = 'unpublish' AND v_course.status = 'published' THEN
    v_next := 'unpublished';
  ELSIF p_action = 'republish' AND v_course.status = 'unpublished' THEN
    v_denial := private.authoring_publisher_denial(v_uid);
    IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;
    v_next := 'published';
  ELSIF p_action = 'withdraw' AND v_course.status = 'in_review' THEN
    v_next := 'draft';
  ELSE
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_status_transition',
      'status', v_course.status, 'action', p_action);
  END IF;

  UPDATE public.courses
  SET status = v_next,
      published_at = CASE WHEN v_next = 'published'
        THEN COALESCE(published_at, now()) ELSE published_at END,
      updated_at = now()
  WHERE id = v_course.id RETURNING * INTO v_course;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'course_' || p_action, 'course', v_course.id,
    jsonb_build_object('status', v_next));
  RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course));
END;
$$;

-- Soft delete only; there is deliberately no hard-delete operation.
CREATE OR REPLACE FUNCTION public.course_soft_delete(p_course_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found'); END IF;
  IF v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;
  IF v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', true, 'deleted', true, 'course_id', v_course.id);
  END IF;
  IF v_course.status = 'published' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_published_unpublish_first');
  END IF;
  UPDATE public.courses SET deleted_at = now(), updated_at = now()
  WHERE id = v_course.id RETURNING * INTO v_course;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'course_soft_deleted', 'course', v_course.id,
    jsonb_build_object('status', v_course.status,
      'price_piasters', v_course.price_piasters));
  RETURN jsonb_build_object('ok', true, 'deleted', true, 'course_id', v_course.id);
END;
$$;

-- ---------------------------------------------------------------------------
-- Owner authoring: lessons (draft/unpublished courses only).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.lesson_create(p_course_id uuid, p_title text, p_description text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_course public.courses%ROWTYPE;
  v_lesson public.lessons%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id FOR UPDATE;
  IF NOT FOUND OR v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found');
  END IF;
  IF v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;
  IF v_course.status NOT IN ('draft', 'unpublished') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_editable', 'status', v_course.status);
  END IF;
  IF p_title IS NULL OR length(btrim(p_title)) = 0 OR length(p_title) > 300 THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_lesson_values');
  END IF;
  INSERT INTO public.lessons (course_id, title, description, position)
  VALUES (v_course.id, btrim(p_title), p_description,
    COALESCE((SELECT max(l.position) + 1 FROM public.lessons l WHERE l.course_id = v_course.id), 0))
  RETURNING * INTO v_lesson;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'lesson_created', 'lesson', v_lesson.id,
    jsonb_build_object('course_id', v_course.id, 'position', v_lesson.position));
  RETURN jsonb_build_object('ok', true, 'lesson', jsonb_build_object(
    'lesson_id', v_lesson.id, 'course_id', v_lesson.course_id,
    'title', v_lesson.title, 'description', v_lesson.description,
    'position', v_lesson.position));
END;
$$;

CREATE OR REPLACE FUNCTION public.lesson_update(p_lesson_id uuid, p_title text, p_description text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_lesson public.lessons%ROWTYPE;
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT * INTO v_lesson FROM public.lessons l WHERE l.id = p_lesson_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error_code', 'lesson_not_found'); END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = v_lesson.course_id;
  IF v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found');
  END IF;
  IF v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;
  IF v_course.status NOT IN ('draft', 'unpublished') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_editable', 'status', v_course.status);
  END IF;
  IF p_title IS NULL OR length(btrim(p_title)) = 0 OR length(p_title) > 300 THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_lesson_values');
  END IF;
  UPDATE public.lessons SET title = btrim(p_title), description = p_description, updated_at = now()
  WHERE id = v_lesson.id RETURNING * INTO v_lesson;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'lesson_updated', 'lesson', v_lesson.id,
    jsonb_build_object('course_id', v_course.id));
  RETURN jsonb_build_object('ok', true, 'lesson', jsonb_build_object(
    'lesson_id', v_lesson.id, 'course_id', v_lesson.course_id,
    'title', v_lesson.title, 'description', v_lesson.description,
    'position', v_lesson.position));
END;
$$;

CREATE OR REPLACE FUNCTION public.lesson_delete(p_lesson_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_lesson public.lessons%ROWTYPE;
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT * INTO v_lesson FROM public.lessons l WHERE l.id = p_lesson_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error_code', 'lesson_not_found'); END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = v_lesson.course_id FOR UPDATE;
  IF v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found');
  END IF;
  IF v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;
  IF v_course.status NOT IN ('draft', 'unpublished') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_editable', 'status', v_course.status);
  END IF;
  DELETE FROM public.lessons WHERE id = v_lesson.id;
  -- Renumber to a dense 0..n-1 order (offset first to dodge the unique index).
  UPDATE public.lessons SET position = position + 1000000 WHERE course_id = v_course.id;
  UPDATE public.lessons l SET position = ranked.rn - 1, updated_at = now()
  FROM (SELECT id, row_number() OVER (ORDER BY position) AS rn
        FROM public.lessons WHERE course_id = v_course.id) ranked
  WHERE l.id = ranked.id;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'lesson_deleted', 'lesson', v_lesson.id,
    jsonb_build_object('course_id', v_course.id));
  RETURN jsonb_build_object('ok', true, 'deleted', true, 'lesson_id', v_lesson.id,
    'lessons', private.authoring_lessons_json(v_course.id));
END;
$$;

CREATE OR REPLACE FUNCTION public.lesson_reorder(p_course_id uuid, p_lesson_ids uuid[])
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_course public.courses%ROWTYPE;
  v_existing integer;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id FOR UPDATE;
  IF NOT FOUND OR v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found');
  END IF;
  IF v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;
  IF v_course.status NOT IN ('draft', 'unpublished') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_editable', 'status', v_course.status);
  END IF;
  SELECT count(*) INTO v_existing FROM public.lessons l WHERE l.course_id = v_course.id;
  IF p_lesson_ids IS NULL
     OR cardinality(p_lesson_ids) <> v_existing
     OR (SELECT count(DISTINCT x) FROM unnest(p_lesson_ids) AS x) <> v_existing
     OR EXISTS (SELECT 1 FROM unnest(p_lesson_ids) AS x
                WHERE NOT EXISTS (SELECT 1 FROM public.lessons l
                                  WHERE l.id = x AND l.course_id = v_course.id)) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_lesson_order');
  END IF;
  UPDATE public.lessons SET position = position + 1000000 WHERE course_id = v_course.id;
  UPDATE public.lessons l SET position = ord.idx - 1, updated_at = now()
  FROM unnest(p_lesson_ids) WITH ORDINALITY AS ord(id, idx)
  WHERE l.id = ord.id;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'lessons_reordered', 'course', v_course.id,
    jsonb_build_object('lesson_count', v_existing));
  RETURN jsonb_build_object('ok', true, 'lessons', private.authoring_lessons_json(v_course.id));
END;
$$;

-- ---------------------------------------------------------------------------
-- Grants: authenticated only. Supabase default ACLs also grant service_role,
-- so it is revoked explicitly on every function.
-- ---------------------------------------------------------------------------

REVOKE ALL ON FUNCTION public.teacher_apply(text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.teacher_application_status() FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_list_teacher_applications(text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_review_teacher_application(uuid, text, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_list_course_reviews() FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_get_course(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_review_course(uuid, text, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_takedown_course(uuid, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_reinstate_course(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_list_configuration() FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_set_configuration(text, jsonb) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_list_plans() FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_update_plan(text, bigint, integer, integer, integer, boolean) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_create(text, text, bigint, integer, boolean, uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_update(uuid, text, text, bigint, integer, boolean, uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_list_mine() FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_get_mine(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_transition(uuid, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_soft_delete(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.lesson_create(uuid, text, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.lesson_update(uuid, text, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.lesson_delete(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.lesson_reorder(uuid, uuid[]) FROM PUBLIC, anon, service_role;

GRANT EXECUTE ON FUNCTION public.teacher_apply(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.teacher_application_status() TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_list_teacher_applications(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_review_teacher_application(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_list_course_reviews() TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_get_course(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_review_course(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_takedown_course(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_reinstate_course(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_list_configuration() TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_set_configuration(text, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_list_plans() TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_update_plan(text, bigint, integer, integer, integer, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_create(text, text, bigint, integer, boolean, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_update(uuid, text, text, bigint, integer, boolean, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_list_mine() TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_get_mine(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_transition(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_soft_delete(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.lesson_create(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.lesson_update(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.lesson_delete(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.lesson_reorder(uuid, uuid[]) TO authenticated;
