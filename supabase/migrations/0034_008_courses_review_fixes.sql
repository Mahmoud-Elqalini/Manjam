-- 008 Courses review fixes (88f493a). Applied migrations unchanged.
-- 1. Markdown policy parity with src/lib/courses/policy/course-markdown.ts
--    (shared case table: tests/fixtures/course-markdown-cases.json).
-- 2. operator_list_plans: operator-only, includes deactivated plans.
-- 3. operator_set_configuration accepts SQL NULL (PostgREST JSON null) for
--    nullable_nonneg_int keys only, stored as jsonb 'null'.
-- 4. courses.first_course_rejection_reason: set on operator reject, shown
--    to the owner via authoring_course_json, cleared on resubmit/approve.
--    Operator queue/detail responses strip it (owner-only field).
-- 5. Operator queues return applicant/owner display name + email only.

ALTER TABLE public.courses
  ADD COLUMN IF NOT EXISTS first_course_rejection_reason text;

-- 1. Markdown parity -------------------------------------------------------
CREATE OR REPLACE FUNCTION private.course_markdown_error(p_text text)
RETURNS text LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_temp
AS $fn$
DECLARE
  v text;
  m text[];
  v_target text;
  v_defs text[] := '{}';
BEGIN
  IF p_text IS NULL OR btrim(p_text) = '' THEN RETURN NULL; END IF;
  -- Fences span lines: [\s\S] not .*? under (?m).
  v := regexp_replace(p_text, '(?m)^```[^\n]*\n[\s\S]*?^```[ \t]*$', ' ', 'g');
  v := regexp_replace(v, '(?m)^~~~[^\n]*\n[\s\S]*?^~~~[ \t]*$', ' ', 'g');
  v := regexp_replace(v, '`[^`]*`', ' ', 'g');
  -- Reference definitions with URL-like targets.
  FOR m IN SELECT regexp_matches(v, '(?m)^[ \t]{0,3}\[([^\]]+)\]:[ \t]*(\S+)', 'g') LOOP
    IF private.course_markdown_url_like(m[2]) THEN
      v_defs := array_append(v_defs, lower(btrim(m[1])));
    END IF;
  END LOOP;
  IF array_length(v_defs, 1) IS NOT NULL THEN RETURN 'markdown_links_not_allowed'; END IF;
  -- Images: any ![..](..), ![..][..] or bare ![..].
  IF v ~ '!\[[^\]]*\]' THEN RETURN 'markdown_images_not_allowed'; END IF;
  -- Links: [text](target) / [text][ref], but a bracket glued to an
  -- identifier or bracket is code (handlers[name](event.target)).
  FOR m IN SELECT regexp_matches(v, '(^|[^A-Za-z0-9_$\])])\[([^\]]+)\]\s*(?:\(([^)]*)\)|\[([^\]]+)\])', 'g') LOOP
    IF m[3] IS NOT NULL AND private.course_markdown_url_like(m[3]) THEN
      RETURN 'markdown_links_not_allowed';
    END IF;
    IF m[4] IS NOT NULL AND lower(btrim(m[4])) = ANY (v_defs) THEN
      RETURN 'markdown_links_not_allowed';
    END IF;
  END LOOP;
  IF v ~* '<(https?|ftp|mailto):[^>\s]+>' OR v ~* 'javascript\s*:' THEN
    RETURN 'markdown_links_not_allowed';
  END IF;
  v := regexp_replace(v, '"[^"\n]*"|''[^''\n]*''', ' ', 'g');
  IF v ~ '<!--|</?[a-zA-Z][a-zA-Z0-9-]*(\s[^>]*)?/?>' THEN
    RETURN 'markdown_html_not_allowed';
  END IF;
  RETURN NULL;
END;
$fn$;

CREATE OR REPLACE FUNCTION private.course_markdown_url_like(p_target text)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_temp
AS $fn$
DECLARE v text;
BEGIN
  v := split_part(btrim(regexp_replace(COALESCE(p_target, ''), '^<|>$', '', 'g')), ' ', 1);
  v := split_part(v, E'\t', 1);
  IF v = '' THEN RETURN false; END IF;
  RETURN v ~ '^[a-zA-Z][a-zA-Z0-9+.-]*:'
      OR v LIKE 'www.%' OR v LIKE '/%' OR v LIKE '#%'
      OR position('/' in v) > 0
      OR v ~ '\.[a-zA-Z]+($|[/?#])';
END;
$fn$;

REVOKE ALL ON FUNCTION private.course_markdown_error(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.course_markdown_url_like(text) FROM PUBLIC, anon, authenticated, service_role;


-- 4. Owner-visible rejection reason in course json -------------------------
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
    'first_course_rejection_reason', p_course.first_course_rejection_reason,
    'published_at', p_course.published_at,
    'taken_down_at', p_course.taken_down_at,
    'takedown_reason', p_course.takedown_reason,
    'deleted_at', p_course.deleted_at,
    'created_at', p_course.created_at, 'updated_at', p_course.updated_at)
$$;
REVOKE ALL ON FUNCTION private.authoring_course_json(public.courses) FROM PUBLIC, anon, authenticated, service_role;


-- 5. Applicant name/email ---------------------------------------------------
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
        'reviewed_at', a.reviewed_at, 'decision_reason', a.decision_reason,
        'applicant_display_name', NULLIF(btrim(COALESCE(p.full_name, '')), ''),
        'applicant_email', u.email)
      ORDER BY a.requested_at)
    FROM public.teacher_approvals a
    LEFT JOIN public.profiles p ON p.id = a.teacher_user_id
    LEFT JOIN auth.users u ON u.id = a.teacher_user_id
    WHERE p_status IS NULL OR a.status = p_status
  ), '[]'::jsonb));
END;
$$;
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
    SELECT jsonb_agg((private.authoring_course_json(c) - 'first_course_rejection_reason')
        || jsonb_build_object(
             'owner_display_name', NULLIF(btrim(COALESCE(p.full_name, '')), ''),
             'owner_email', u.email) ORDER BY c.updated_at)
    FROM public.courses c
    LEFT JOIN public.profiles p ON p.id = c.owner_id
    LEFT JOIN auth.users u ON u.id = c.owner_id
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
  RETURN jsonb_build_object('ok', true, 'course',
    (private.authoring_course_json(v_course) - 'first_course_rejection_reason')
    || jsonb_build_object(
         'owner_display_name', (SELECT NULLIF(btrim(COALESCE(p.full_name, '')), '')
                                FROM public.profiles p WHERE p.id = v_course.owner_id),
         'owner_email', (SELECT u.email FROM auth.users u WHERE u.id = v_course.owner_id)),
    'lessons', private.authoring_lessons_json(v_course.id));
END;
$$;

-- 4. Reject sets reason, approve clears ------------------------------------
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
        first_course_rejection_reason = NULL,
        updated_at = now()
    WHERE id = v_course.id RETURNING * INTO v_course;
  ELSE
    -- Rejection returns the course to draft; reason shown to owner only.
    PERFORM private.cover_clear_public(v_course.id);
    UPDATE public.courses
    SET status = 'draft', first_course_rejection_reason = btrim(p_reason), updated_at = now()
    WHERE id = v_course.id RETURNING * INTO v_course;
  END IF;
  PERFORM private.authoring_audit(v_uid, 'operator', 'course_review_' || p_decision,
    'course', v_course.id,
    jsonb_build_object('owner_id', v_course.owner_id, 'status', v_course.status,
      'reason', NULLIF(btrim(COALESCE(p_reason, '')), '')));
  RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course) - 'first_course_rejection_reason');
END;
$$;

-- 4. Resubmission clears reason ---------------------------------------------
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
  v_denial := private.authoring_publisher_denial(v_uid);
  IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;

  IF p_action IN ('submit', 'publish') AND v_course.status = 'draft' THEN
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
    -- FIX1: republish only a course that was reviewed or previously
    -- published, and only with at least one lesson.
    IF v_course.first_course_reviewed_at IS NULL AND v_course.published_at IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'error_code', 'course_review_required');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.lessons l WHERE l.course_id = v_course.id) THEN
      RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_publish_ready');
    END IF;
    v_next := 'published';
  ELSIF p_action = 'withdraw' AND v_course.status = 'in_review' THEN
    v_next := 'draft';
  ELSE
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_status_transition',
      'status', v_course.status, 'action', p_action);
  END IF;

  IF v_next IN ('unpublished', 'draft') THEN
    PERFORM private.cover_clear_public(v_course.id);
  END IF;
  UPDATE public.courses
  SET status = v_next,
      first_course_rejection_reason = CASE
        WHEN v_next IN ('in_review', 'published') THEN NULL
        ELSE first_course_rejection_reason END,
      published_at = CASE WHEN v_next = 'published'
        THEN COALESCE(published_at, now()) ELSE published_at END,
      updated_at = now()
  WHERE id = v_course.id RETURNING * INTO v_course;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'course_' || p_action, 'course', v_course.id,
    jsonb_build_object('status', v_next));
  RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course));
END;
$$;

-- 3. Nullable configuration clearing ----------------------------------------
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
    WHEN 'learner_consent_terms_version' THEN 'string'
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
  -- PostgREST sends JSON null as SQL NULL: accept for nullable keys only.
  IF p_value IS NULL AND v_kind = 'nullable_nonneg_int' THEN
    p_value := 'null'::jsonb;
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

-- 2. Operator-only all-plans list (course_list_plans unchanged) --------------
CREATE OR REPLACE FUNCTION public.operator_list_plans()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF NOT private.authoring_is_operator(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'operator_required');
  END IF;
  RETURN jsonb_build_object('ok', true, 'plans', COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
        'code', p.code, 'monthly_price_piasters', p.monthly_price_piasters,
        'paid_course_limit', p.paid_course_limit,
        'video_hour_cap_hours', p.video_hour_cap_hours,
        'commission_rate_basis_points', p.commission_rate_basis_points,
        'is_active', p.is_active) ORDER BY p.monthly_price_piasters)
    FROM public.plans p
  ), '[]'::jsonb));
END;
$$;

REVOKE ALL ON FUNCTION public.operator_list_plans() FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.operator_list_plans() TO authenticated;
REVOKE ALL ON FUNCTION public.operator_list_teacher_applications(text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.operator_list_teacher_applications(text) TO authenticated;
REVOKE ALL ON FUNCTION public.operator_list_course_reviews() FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.operator_list_course_reviews() TO authenticated;
REVOKE ALL ON FUNCTION public.operator_get_course(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.operator_get_course(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.operator_review_course(uuid, text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.operator_review_course(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.course_transition(uuid, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.course_transition(uuid, text) TO authenticated;
REVOKE ALL ON FUNCTION public.operator_set_configuration(text, jsonb) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.operator_set_configuration(text, jsonb) TO authenticated;
