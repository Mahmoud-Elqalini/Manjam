-- 008-courses Phase 1 review fixes (0031). Applied migrations 0025-0030 are
-- unchanged; functions below are redefined from their latest bodies with
-- minimal marked changes.
-- 1. Reinstate/republish cannot publish a never-reviewed or lesson-less course.
-- 2. Every authoring write requires an approved publisher (approved status,
--    verified adult, current teacher terms) -- suspended teachers are read-only.
-- 3. Guardian links require a learner-issued single-use link code; no age
--    data leaks to unrelated users.
-- 4. Material/cover ready/deleted transitions are service_role-only (server
--    verifies the R2 object first); authenticated owners cannot self-finalize.
-- 5. Guardian-granted consent stops counting when the guardian link is revoked.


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
      published_at = CASE WHEN v_next = 'published'
        THEN COALESCE(published_at, now()) ELSE published_at END,
      updated_at = now()
  WHERE id = v_course.id RETURNING * INTO v_course;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'course_' || p_action, 'course', v_course.id,
    jsonb_build_object('status', v_next));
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
  -- FIX1: reinstate restores a safe state. A course that was reviewed or
  -- previously published lands in unpublished (owner explicitly republishes);
  -- a never-reviewed, never-published course returns to draft so it must go
  -- through submit/review like any new course.
  PERFORM private.cover_clear_public(v_course.id);
  UPDATE public.courses
  SET status = CASE WHEN v_course.first_course_reviewed_at IS NOT NULL
                      OR v_course.published_at IS NOT NULL
                    THEN 'unpublished' ELSE 'draft' END, taken_down_at = NULL, taken_down_by = NULL,
      takedown_reason = NULL, updated_at = now()
  WHERE id = v_course.id RETURNING * INTO v_course;
  PERFORM private.authoring_audit(v_uid, 'operator', 'course_reinstated', 'course', v_course.id,
    jsonb_build_object('owner_id', v_course.owner_id, 'status', v_course.status));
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
  v_denial text;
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
  v_denial := private.authoring_publisher_denial(v_uid);
  IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;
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

CREATE OR REPLACE FUNCTION public.lesson_create(p_course_id uuid, p_title text, p_description text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_denial text;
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
  v_denial := private.authoring_publisher_denial(v_uid);
  IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;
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
  v_denial text;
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
  v_denial := private.authoring_publisher_denial(v_uid);
  IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;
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
  v_denial text;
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
  v_denial := private.authoring_publisher_denial(v_uid);
  IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;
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
  v_denial text;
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
  v_denial := private.authoring_publisher_denial(v_uid);
  IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;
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

CREATE OR REPLACE FUNCTION public.course_soft_delete(p_course_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_denial text;
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_found'); END IF;
  IF v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;
  v_denial := private.authoring_publisher_denial(v_uid);
  IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;
  IF v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', true, 'deleted', true, 'course_id', v_course.id);
  END IF;
  IF v_course.status = 'published' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_published_unpublish_first');
  END IF;
  PERFORM private.cover_detach_all(v_course.id);
  UPDATE public.courses SET deleted_at = now(), updated_at = now()
  WHERE id = v_course.id RETURNING * INTO v_course;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'course_soft_deleted', 'course', v_course.id,
    jsonb_build_object('status', v_course.status,
      'price_piasters', v_course.price_piasters));
  RETURN jsonb_build_object('ok', true, 'deleted', true, 'course_id', v_course.id);
END;
$$;

CREATE OR REPLACE FUNCTION public.course_cover_remove(p_course_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_denial text;
  v_course public.courses%ROWTYPE;
  v_keys jsonb;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated');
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
  IF v_course.status = 'taken_down' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_unavailable');
  END IF;
  IF v_course.status = 'in_review' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_in_review');
  END IF;

  SELECT COALESCE(jsonb_agg(a.provider_object_key), '[]'::jsonb) INTO v_keys
  FROM public.course_assets a
  WHERE a.id IN (v_course.cover_asset_id, v_course.public_cover_asset_id)
    AND a.kind IN ('cover_original', 'cover_public_derivative')
    AND a.state IN ('uploading', 'processing', 'ready');

  PERFORM private.cover_detach_all(v_course.id);

  PERFORM private.authoring_audit(v_uid, 'teacher', 'course_cover_removed',
    'course', v_course.id,
    jsonb_build_object('cover_asset_id', v_course.cover_asset_id,
                       'public_cover_asset_id', v_course.public_cover_asset_id));

  RETURN jsonb_build_object('ok', true, 'removed', v_keys <> '[]'::jsonb,
    'provider_object_keys', v_keys);
END;
$$;

CREATE OR REPLACE FUNCTION public.course_cover_register_derivative(
  p_course_id uuid,
  p_object_key text,
  p_content_type text,
  p_size_bytes bigint
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_denial text;
  v_course public.courses%ROWTYPE;
  v_original public.course_assets%ROWTYPE;
  v_existing public.course_assets%ROWTYPE;
  v_max_bytes bigint;
  v_asset_id uuid;
  v_expected_extension text;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated');
  END IF;

  v_expected_extension := private.cover_image_extension(p_content_type);
  IF v_expected_extension IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unsupported_cover_type');
  END IF;
  IF p_course_id IS NULL OR p_object_key IS NULL
     OR p_object_key !~ ('^courses/' || p_course_id::text || '/cover-public/[0-9a-fA-F-]{36}\.' || v_expected_extension || '$') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_object_key');
  END IF;
  IF EXISTS (SELECT 1 FROM public.configuration c
             WHERE c.key = 'uploads_enabled' AND c.value = 'false'::jsonb) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'uploads_disabled');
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
  IF v_course.status <> 'published' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_not_published');
  END IF;
  IF v_course.cover_asset_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_not_found');
  END IF;
  SELECT * INTO v_original FROM public.course_assets a WHERE a.id = v_course.cover_asset_id;
  IF NOT FOUND OR v_original.kind <> 'cover_original' OR v_original.state <> 'ready' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_not_ready');
  END IF;

  v_max_bytes := private.course_material_config_bigint('max_material_bytes', 52428800);
  IF p_size_bytes IS NULL OR p_size_bytes <= 0 THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_cover_size');
  END IF;
  IF p_size_bytes > v_max_bytes THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_too_large');
  END IF;

  SELECT * INTO v_existing FROM public.course_assets a
  WHERE a.provider_object_key = p_object_key;
  IF FOUND THEN
    IF v_existing.id = v_course.public_cover_asset_id
       AND v_existing.kind = 'cover_public_derivative'
       AND v_existing.derived_from_asset_id = v_original.id
       AND v_existing.state = 'ready' THEN
      RETURN jsonb_build_object('ok', true, 'asset_id', v_existing.id,
        'already_registered', true);
    END IF;
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_record_create_failed');
  END IF;

  PERFORM private.cover_clear_public(v_course.id);

  INSERT INTO public.course_assets (
    course_id, kind, storage_provider, provider_object_key, derived_from_asset_id,
    content_type, size_bytes, download_allowed, created_by, state
  ) VALUES (
    p_course_id, 'cover_public_derivative', 'r2', p_object_key, v_original.id,
    p_content_type, p_size_bytes, false, v_uid, 'ready'
  )
  RETURNING id INTO v_asset_id;

  UPDATE public.courses
  SET public_cover_asset_id = v_asset_id, updated_at = now()
  WHERE id = v_course.id;

  PERFORM private.authoring_audit(v_uid, 'teacher',
    'course_cover_derivative_registered', 'course_asset', v_asset_id,
    jsonb_build_object('course_id', p_course_id,
                       'derived_from_asset_id', v_original.id,
                       'content_type', p_content_type,
                       'size_bytes', p_size_bytes));

  RETURN jsonb_build_object('ok', true, 'asset_id', v_asset_id,
    'already_registered', false);
EXCEPTION
  WHEN unique_violation THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_record_create_failed');
END;
$$;

CREATE OR REPLACE FUNCTION public.course_material_begin_upload(
  p_course_id uuid,
  p_object_key text,
  p_file_name text,
  p_content_type text,
  p_size_bytes bigint,
  p_download_allowed boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_denial text;
  v_course public.courses%ROWTYPE;
  v_max_bytes bigint;
  v_pending_limit bigint;
  v_pending_count bigint;
  v_asset_id uuid;
  v_expected_extension text;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated');
  END IF;

  v_expected_extension := CASE p_content_type
    WHEN 'application/pdf' THEN 'pdf'
    WHEN 'image/jpeg' THEN 'jpg'
    WHEN 'image/png' THEN 'png'
    WHEN 'image/webp' THEN 'webp'
    WHEN 'image/gif' THEN 'gif'
    WHEN 'image/avif' THEN 'avif'
    ELSE NULL
  END;
  IF v_expected_extension IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unsupported_material_type');
  END IF;

  IF p_file_name IS NULL OR length(p_file_name) < 1 OR length(p_file_name) > 255
     OR p_file_name ~ '[\x00-\x1f\x7f]' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_file_name');
  END IF;

  IF p_course_id IS NULL OR p_object_key IS NULL
     OR p_object_key !~ ('^courses/' || p_course_id::text || '/[0-9a-fA-F-]{36}\.' || v_expected_extension || '$') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_object_key');
  END IF;

  IF EXISTS (SELECT 1 FROM public.configuration c
             WHERE c.key = 'uploads_enabled' AND c.value = 'false'::jsonb) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'uploads_disabled');
  END IF;

  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id;
  IF NOT FOUND OR v_course.deleted_at IS NOT NULL OR v_course.status = 'taken_down' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_unavailable');
  END IF;

  IF v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;

  -- FIX2: full approved-publisher gate (status + adult + current terms).
  v_denial := private.authoring_publisher_denial(v_uid);
  IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;

  v_max_bytes := private.course_material_config_bigint('max_material_bytes', 52428800);
  IF p_size_bytes IS NULL OR p_size_bytes <= 0 THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_material_size');
  END IF;
  IF p_size_bytes > v_max_bytes THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'material_too_large');
  END IF;

  -- Serialize pending-cap checks per teacher for the rest of the transaction.
  PERFORM pg_advisory_xact_lock(hashtextextended('course_material_pending:' || v_uid::text, 0));

  v_pending_limit := private.course_material_config_bigint('max_pending_material_uploads_per_teacher', 20);
  SELECT count(*) INTO v_pending_count
  FROM public.course_assets a
  WHERE a.created_by = v_uid AND a.kind = 'material' AND a.state = 'uploading';
  IF v_pending_count >= v_pending_limit THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'pending_material_upload_limit');
  END IF;

  INSERT INTO public.course_assets (
    course_id, kind, storage_provider, provider_object_key, original_file_name,
    content_type, size_bytes, download_allowed, created_by, state
  ) VALUES (
    p_course_id, 'material', 'r2', p_object_key, p_file_name,
    p_content_type, p_size_bytes, COALESCE(p_download_allowed, false), v_uid, 'uploading'
  )
  RETURNING id INTO v_asset_id;

  INSERT INTO public.audit_log (actor_user_id, action, target_type, target_id, metadata)
  VALUES (v_uid, 'course_material_upload_begun', 'course_asset', v_asset_id,
          jsonb_build_object('course_id', p_course_id, 'size_bytes', p_size_bytes,
                             'content_type', p_content_type));

  RETURN jsonb_build_object('ok', true, 'asset_id', v_asset_id);
EXCEPTION
  WHEN unique_violation THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'material_record_create_failed');
END;
$$;

CREATE OR REPLACE FUNCTION public.course_cover_begin_upload(
  p_course_id uuid,
  p_object_key text,
  p_file_name text,
  p_content_type text,
  p_size_bytes bigint
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_denial text;
  v_course public.courses%ROWTYPE;
  v_max_bytes bigint;
  v_asset_id uuid;
  v_expected_extension text;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated');
  END IF;

  v_expected_extension := private.cover_image_extension(p_content_type);
  IF v_expected_extension IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unsupported_cover_type');
  END IF;

  IF p_file_name IS NULL OR length(p_file_name) < 1 OR length(p_file_name) > 255
     OR p_file_name ~ '[\x00-\x1f\x7f]' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_file_name');
  END IF;

  IF p_course_id IS NULL OR p_object_key IS NULL
     OR p_object_key !~ ('^courses/' || p_course_id::text || '/cover/[0-9a-fA-F-]{36}\.' || v_expected_extension || '$') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_object_key');
  END IF;

  IF EXISTS (SELECT 1 FROM public.configuration c
             WHERE c.key = 'uploads_enabled' AND c.value = 'false'::jsonb) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'uploads_disabled');
  END IF;

  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id;
  IF NOT FOUND OR v_course.deleted_at IS NOT NULL OR v_course.status = 'taken_down' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_unavailable');
  END IF;
  IF v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;
  IF v_course.status = 'in_review' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_in_review');
  END IF;
  -- FIX2: full approved-publisher gate (status + adult + current terms).
  v_denial := private.authoring_publisher_denial(v_uid);
  IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;

  v_max_bytes := private.course_material_config_bigint('max_material_bytes', 52428800);
  IF p_size_bytes IS NULL OR p_size_bytes <= 0 THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_cover_size');
  END IF;
  IF p_size_bytes > v_max_bytes THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_too_large');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('course_cover_upload:' || p_course_id::text, 0));
  IF EXISTS (SELECT 1 FROM public.course_assets a
             WHERE a.course_id = p_course_id AND a.kind = 'cover_original'
               AND a.state = 'uploading') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_upload_in_progress');
  END IF;

  INSERT INTO public.course_assets (
    course_id, kind, storage_provider, provider_object_key, original_file_name,
    content_type, size_bytes, download_allowed, created_by, state
  ) VALUES (
    p_course_id, 'cover_original', 'r2', p_object_key, p_file_name,
    p_content_type, p_size_bytes, false, v_uid, 'uploading'
  )
  RETURNING id INTO v_asset_id;

  PERFORM private.authoring_audit(v_uid, 'teacher', 'course_cover_upload_begun',
    'course_asset', v_asset_id,
    jsonb_build_object('course_id', p_course_id, 'size_bytes', p_size_bytes,
                       'content_type', p_content_type));

  RETURN jsonb_build_object('ok', true, 'asset_id', v_asset_id);
EXCEPTION
  WHEN unique_violation THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_record_create_failed');
END;
$$;

CREATE OR REPLACE FUNCTION public.course_material_begin_delete(p_asset_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_denial text;
  v_asset public.course_assets%ROWTYPE;
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated');
  END IF;

  SELECT * INTO v_asset FROM public.course_assets a WHERE a.id = p_asset_id FOR UPDATE;
  IF NOT FOUND OR v_asset.kind <> 'material' OR v_asset.storage_provider <> 'r2' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'material_not_found');
  END IF;

  SELECT * INTO v_course FROM public.courses c WHERE c.id = v_asset.course_id;
  IF NOT FOUND OR (v_course.owner_id <> v_uid AND NOT private.course_material_is_operator(v_uid)) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'material_delete_denied');
  END IF;
  IF v_course.owner_id = v_uid AND NOT private.course_material_is_operator(v_uid) THEN
    v_denial := private.authoring_publisher_denial(v_uid);
    IF v_denial IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', v_denial); END IF;
  END IF;

  IF v_asset.state = 'deleted' THEN
    RETURN jsonb_build_object('ok', true, 'already_deleted', true);
  END IF;

  UPDATE public.course_assets a
  SET state = 'delete_pending', updated_at = now()
  WHERE a.id = p_asset_id;

  RETURN jsonb_build_object(
    'ok', true,
    'already_deleted', false,
    'provider_object_key', v_asset.provider_object_key
  );
END;
$$;

CREATE OR REPLACE FUNCTION private.consent_is_active(p_learner uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
  SELECT COALESCE((
    SELECT r.record_type = 'grant'
      AND r.terms_version = private.consent_terms_version()
      -- FIX5: guardian-granted consent counts only while that guardian's
      -- link is still active; learner self-grants are unaffected.
      AND (r.guardian_user_id IS NULL
           OR EXISTS (SELECT 1 FROM public.guardian_learner_links l
                      WHERE l.guardian_user_id = r.guardian_user_id
                        AND l.learner_user_id = r.learner_user_id
                        AND l.status = 'active'))
    FROM public.consent_records r
    WHERE r.learner_user_id = p_learner
    ORDER BY r.evidence_seq DESC
    LIMIT 1
  ), false)
$$;

CREATE OR REPLACE FUNCTION public.payment_eligibility(p_learner_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_band text;
  v_consent boolean;
  v_is_guardian boolean;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF p_learner_user_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'learner_required');
  END IF;
  -- FIX3: authorization first, so an unrelated actor cannot use distinct
  -- error codes as an oracle for whether demographics exist.
  v_is_guardian := (private.active_guardian_link(v_uid, p_learner_user_id)).id IS NOT NULL;
  IF v_uid <> p_learner_user_id AND NOT v_is_guardian THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'payer_not_authorized');
  END IF;
  v_band := private.user_age_band(p_learner_user_id);
  IF v_band IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'learner_age_unverified');
  END IF;
  v_consent := private.consent_is_active(p_learner_user_id);

  IF v_band = 'age_4_14' THEN
    IF NOT v_is_guardian OR NOT private.is_verified_adult(v_uid) THEN
      RETURN jsonb_build_object('ok', true, 'eligible', false,
        'reason', 'guardian_payer_required', 'learner_age_band', v_band,
        'consent_active', v_consent, 'payer_role', NULL);
    END IF;
    RETURN jsonb_build_object('ok', true, 'eligible', v_consent,
      'reason', CASE WHEN v_consent THEN NULL ELSE 'consent_required' END,
      'learner_age_band', v_band, 'consent_active', v_consent,
      'payer_role', 'guardian');
  END IF;
  IF v_band = 'age_15_17' THEN
    IF v_is_guardian AND NOT private.is_verified_adult(v_uid) THEN
      RETURN jsonb_build_object('ok', true, 'eligible', false,
        'reason', 'guardian_not_verified_adult', 'learner_age_band', v_band,
        'consent_active', v_consent, 'payer_role', NULL);
    END IF;
    RETURN jsonb_build_object('ok', true, 'eligible', v_consent,
      'reason', CASE WHEN v_consent THEN NULL ELSE 'consent_required' END,
      'learner_age_band', v_band, 'consent_active', v_consent,
      'payer_role', CASE WHEN v_uid = p_learner_user_id THEN 'learner' ELSE 'guardian' END);
  END IF;
  -- Adult: self-pay only (guardian link cannot exist for adults via RPCs;
  -- a stale link from when the learner was a minor confers no payer right).
  IF v_uid <> p_learner_user_id THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'payer_not_authorized');
  END IF;
  RETURN jsonb_build_object('ok', true, 'eligible', true, 'reason', NULL,
    'learner_age_band', v_band, 'consent_active', v_consent,
    'payer_role', 'learner');
END;
$$;

CREATE OR REPLACE FUNCTION private.consent_actor_denial(p_actor uuid, p_learner uuid)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE v_band text;
BEGIN
  -- FIX3: unrelated actors get one uniform denial before any band lookup.
  IF p_actor <> p_learner
     AND (private.active_guardian_link(p_actor, p_learner)).id IS NULL THEN
    RETURN 'guardian_link_required';
  END IF;
  v_band := private.user_age_band(p_learner);
  IF v_band IS NULL THEN RETURN 'learner_age_unverified'; END IF;
  IF p_actor = p_learner THEN
    IF v_band = 'age_4_14' THEN RETURN 'guardian_consent_required'; END IF;
    RETURN NULL;
  END IF;
  IF v_band = 'adult' THEN RETURN 'consent_actor_not_authorized'; END IF;
  IF (private.active_guardian_link(p_actor, p_learner)).id IS NULL THEN
    RETURN 'guardian_link_required';
  END IF;
  IF NOT private.is_verified_adult(p_actor) THEN
    RETURN 'guardian_not_verified_adult';
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.guardian_list_learners()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  RETURN jsonb_build_object('ok', true, 'learners', COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
      'link_id', l.id, 'learner_user_id', l.learner_user_id,
      'status', l.status, 'relationship_type', l.relationship_type,
      'learner_age_band', CASE WHEN l.status = 'active' THEN private.user_age_band(l.learner_user_id) END,
      'login_alias', CASE WHEN l.status = 'active' THEN l.login_alias END,
      'consent_active', CASE WHEN l.status = 'active' THEN private.consent_is_active(l.learner_user_id) ELSE false END,
      'created_at', l.created_at, 'activated_at', l.activated_at)
      ORDER BY l.created_at)
    FROM public.guardian_learner_links l WHERE l.guardian_user_id = v_uid
  ), '[]'::jsonb));
END;
$$;

-- FIX3: learner-issued guardian link codes. Only the SHA-256 hash is stored
-- (reusing the group-invitation crypto helpers from 0007); codes are
-- single-use and expire after 30 minutes. Failed attempts are rate-limited
-- per guardian/learner pair: 5 failures lock the pair for 15 minutes.
CREATE TABLE private.guardian_link_codes (
  learner_user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  code_hash bytea NOT NULL,
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE private.guardian_link_codes ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.guardian_link_codes FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.guardian_link_codes FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE private.guardian_link_attempts (
  -- No FKs: attempts against nonexistent learner ids must be recorded too,
  -- so error behavior stays uniform.
  guardian_user_id uuid NOT NULL,
  learner_user_id uuid NOT NULL,
  failed_attempts integer NOT NULL DEFAULT 0 CHECK (failed_attempts >= 0),
  window_started_at timestamptz NOT NULL DEFAULT now(),
  locked_until timestamptz,
  PRIMARY KEY (guardian_user_id, learner_user_id)
);
ALTER TABLE private.guardian_link_attempts ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.guardian_link_attempts FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.guardian_link_attempts FROM PUBLIC, anon, authenticated, service_role;

-- The learner issues a code from their own session. For under-15 setup the
-- guardian creates the child account first (alias email), the setup session
-- signs in as the child and issues the code, shows it once to the guardian,
-- who then redeems it from the guardian account. Issuing a new code
-- replaces (invalidates) any previous one.
CREATE OR REPLACE FUNCTION public.learner_issue_guardian_link_code()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_band text;
  v_code text;
  v_expires timestamptz := now() + interval '30 minutes';
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  v_band := private.user_age_band(v_uid);
  IF v_band IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'learner_age_unverified');
  END IF;
  IF v_band = 'adult' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_not_required');
  END IF;
  v_code := private.group_invitation_new_code();
  INSERT INTO private.guardian_link_codes (learner_user_id, code_hash, expires_at)
  VALUES (v_uid, private.group_invitation_code_hash(v_code), v_expires)
  ON CONFLICT (learner_user_id) DO UPDATE
    SET code_hash = EXCLUDED.code_hash, expires_at = EXCLUDED.expires_at, created_at = now();
  PERFORM private.age_audit(v_uid, 'learner', 'guardian_link_code_issued',
    'guardian_learner_link', NULL, jsonb_build_object('learner_age_band', v_band));
  RETURN jsonb_build_object('ok', true, 'link_code', v_code, 'expires_at', v_expires);
END;
$$;

-- Old two-argument form must not remain callable.
DROP FUNCTION public.guardian_create_link(uuid, text);

CREATE OR REPLACE FUNCTION public.guardian_create_link(
  p_learner_user_id uuid, p_relationship_type text, p_link_code text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_existing public.guardian_learner_links%ROWTYPE;
  v_row public.guardian_learner_links%ROWTYPE;
  v_attempts private.guardian_link_attempts%ROWTYPE;
  v_code_ok boolean := false;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF p_learner_user_id IS NULL OR p_learner_user_id = v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_self_link_denied');
  END IF;
  IF NOT private.is_verified_adult(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_not_verified_adult');
  END IF;
  IF p_relationship_type IS NULL
     OR length(btrim(p_relationship_type)) NOT BETWEEN 1 AND 60 THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_relationship_type');
  END IF;

  -- The guardian's own existing pending/active link is not secret from
  -- them; report it without consuming a code.
  SELECT l.* INTO v_existing FROM public.guardian_learner_links l
  WHERE l.guardian_user_id = v_uid AND l.learner_user_id = p_learner_user_id
  FOR UPDATE;
  IF FOUND AND v_existing.status IN ('pending', 'active') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_exists',
      'link_id', v_existing.id, 'status', v_existing.status);
  END IF;

  -- Rate limit per guardian/learner pair.
  SELECT a.* INTO v_attempts FROM private.guardian_link_attempts a
  WHERE a.guardian_user_id = v_uid AND a.learner_user_id = p_learner_user_id FOR UPDATE;
  IF FOUND AND v_attempts.locked_until IS NOT NULL AND v_attempts.locked_until > now() THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_code_rate_limited');
  END IF;

  -- Proof of relationship: a valid, unexpired learner-issued code. Every
  -- failure (wrong/expired/reused code, adult, unverified, nonexistent
  -- learner) returns the same error with no age data.
  IF p_link_code IS NOT NULL AND length(btrim(p_link_code)) > 0 THEN
    SELECT EXISTS (
      SELECT 1 FROM private.guardian_link_codes c
      WHERE c.learner_user_id = p_learner_user_id
        AND c.code_hash = private.group_invitation_code_hash(btrim(p_link_code))
        AND c.expires_at > now()
    ) INTO v_code_ok;
  END IF;
  IF NOT v_code_ok THEN
    INSERT INTO private.guardian_link_attempts AS a
      (guardian_user_id, learner_user_id, failed_attempts, window_started_at, locked_until)
    VALUES (v_uid, p_learner_user_id, 1, now(), NULL)
    ON CONFLICT (guardian_user_id, learner_user_id) DO UPDATE SET
      failed_attempts = CASE WHEN a.window_started_at < now() - interval '15 minutes'
                             THEN 1 ELSE a.failed_attempts + 1 END,
      window_started_at = CASE WHEN a.window_started_at < now() - interval '15 minutes'
                               THEN now() ELSE a.window_started_at END,
      locked_until = CASE WHEN a.window_started_at >= now() - interval '15 minutes'
                               AND a.failed_attempts + 1 >= 5
                          THEN now() + interval '15 minutes' ELSE a.locked_until END;
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_code_invalid');
  END IF;

  -- Single use: consume the code and clear the pair's attempt counter.
  DELETE FROM private.guardian_link_codes WHERE learner_user_id = p_learner_user_id;
  DELETE FROM private.guardian_link_attempts
  WHERE guardian_user_id = v_uid AND learner_user_id = p_learner_user_id;

  IF v_existing.id IS NOT NULL THEN
    UPDATE public.guardian_learner_links
    SET status = 'pending', relationship_type = btrim(p_relationship_type),
        activated_at = NULL, revoked_at = NULL, login_alias = NULL
    WHERE id = v_existing.id RETURNING * INTO v_row;
  ELSE
    INSERT INTO public.guardian_learner_links
      (guardian_user_id, learner_user_id, status, relationship_type)
    VALUES (v_uid, p_learner_user_id, 'pending', btrim(p_relationship_type))
    RETURNING * INTO v_row;
  END IF;

  PERFORM private.age_audit(v_uid, 'guardian', 'guardian_link_created',
    'guardian_learner_link', v_row.id,
    jsonb_build_object('learner_user_id', p_learner_user_id));
  RETURN jsonb_build_object('ok', true, 'link_id', v_row.id, 'status', v_row.status);
END;
$$;


CREATE OR REPLACE FUNCTION public.course_material_transition_upload(
  p_asset_id uuid,
  p_to_state text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_asset public.course_assets%ROWTYPE;
  v_allowed boolean;
BEGIN
  -- FIX4: server-only. The route verifies the R2 object, then calls this
  -- with a service-role client; authenticated owners cannot self-finalize.
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'server_only_operation');
  END IF;

  SELECT * INTO v_asset FROM public.course_assets a WHERE a.id = p_asset_id FOR UPDATE;
  IF NOT FOUND OR v_asset.kind <> 'material' OR v_asset.storage_provider <> 'r2' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'material_not_found');
  END IF;

  v_allowed := (v_asset.state = 'uploading' AND p_to_state IN ('ready', 'delete_pending'))
            OR (v_asset.state = 'delete_pending' AND p_to_state = 'deleted')
            OR (v_asset.state = p_to_state AND p_to_state IN ('ready', 'deleted'));
  IF NOT v_allowed THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'material_finalize_failed');
  END IF;

  UPDATE public.course_assets a
  SET state = p_to_state, updated_at = now()
  WHERE a.id = p_asset_id;

  INSERT INTO public.audit_log (actor_user_id, action, target_type, target_id, metadata)
  VALUES (v_asset.created_by, 'course_material_upload_' || p_to_state, 'course_asset', p_asset_id,
          jsonb_build_object('course_id', v_asset.course_id, 'from_state', v_asset.state));

  RETURN jsonb_build_object('ok', true, 'asset_id', p_asset_id, 'state', p_to_state);
END;
$$;

CREATE OR REPLACE FUNCTION public.course_material_finish_delete(p_asset_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_asset public.course_assets%ROWTYPE;
  v_course public.courses%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'server_only_operation');
  END IF;

  SELECT * INTO v_asset FROM public.course_assets a WHERE a.id = p_asset_id FOR UPDATE;
  IF NOT FOUND OR v_asset.kind <> 'material' OR v_asset.storage_provider <> 'r2' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'material_not_found');
  END IF;


  IF v_asset.state NOT IN ('delete_pending', 'deleted') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'material_delete_pending');
  END IF;

  UPDATE public.course_assets a
  SET state = 'deleted', updated_at = now()
  WHERE a.id = p_asset_id;

  INSERT INTO public.audit_log (actor_user_id, action, target_type, target_id, metadata)
  VALUES (v_asset.created_by, 'course_material_deleted', 'course_asset', p_asset_id,
          jsonb_build_object('course_id', v_asset.course_id));

  RETURN jsonb_build_object('ok', true, 'deleted', true);
END;
$$;

CREATE OR REPLACE FUNCTION public.course_cover_transition_upload(
  p_asset_id uuid,
  p_to_state text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_asset public.course_assets%ROWTYPE;
  v_course public.courses%ROWTYPE;
  v_allowed boolean;
  v_replaced_asset_id uuid;
BEGIN
  -- FIX4: server-only. The route verifies the R2 object, then calls this
  -- with a service-role client; authenticated owners cannot self-finalize.
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'server_only_operation');
  END IF;

  SELECT * INTO v_asset FROM public.course_assets a WHERE a.id = p_asset_id FOR UPDATE;
  IF NOT FOUND OR v_asset.kind <> 'cover_original' OR v_asset.storage_provider <> 'r2' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_not_found');
  END IF;

  v_allowed := (v_asset.state = 'uploading' AND p_to_state IN ('ready', 'delete_pending'))
            OR (v_asset.state = 'delete_pending' AND p_to_state = 'deleted')
            OR (v_asset.state = p_to_state AND p_to_state IN ('ready', 'deleted'));
  IF NOT v_allowed THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_finalize_failed');
  END IF;

  IF p_to_state = 'ready' AND v_asset.state = 'uploading' THEN
    SELECT * INTO v_course FROM public.courses c WHERE c.id = v_asset.course_id FOR UPDATE;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
    END IF;
    IF v_course.deleted_at IS NOT NULL OR v_course.status = 'taken_down' THEN
      RETURN jsonb_build_object('ok', false, 'error_code', 'course_unavailable');
    END IF;
    v_replaced_asset_id := v_course.cover_asset_id;
    -- A derivative of the replaced original must not stay public.
    PERFORM private.cover_clear_public(v_course.id);
    UPDATE public.courses
    SET cover_asset_id = p_asset_id, updated_at = now()
    WHERE id = v_course.id;
    IF v_replaced_asset_id IS NOT NULL AND v_replaced_asset_id <> p_asset_id THEN
      UPDATE public.course_assets a
      SET state = 'delete_pending', updated_at = now()
      WHERE a.id = v_replaced_asset_id AND a.kind = 'cover_original'
        AND a.state IN ('uploading', 'processing', 'ready');
    END IF;
  END IF;

  UPDATE public.course_assets a
  SET state = p_to_state, updated_at = now()
  WHERE a.id = p_asset_id;

  PERFORM private.authoring_audit(v_asset.created_by, 'teacher',
    'course_cover_upload_' || p_to_state, 'course_asset', p_asset_id,
    jsonb_build_object('course_id', v_asset.course_id, 'from_state', v_asset.state,
                       'replaced_asset_id', v_replaced_asset_id));

  RETURN jsonb_build_object('ok', true, 'asset_id', p_asset_id, 'state', p_to_state,
    'replaced_asset_id', v_replaced_asset_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.course_cover_finish_delete(p_asset_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_asset public.course_assets%ROWTYPE;
  v_course public.courses%ROWTYPE;
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'server_only_operation');
  END IF;
  SELECT * INTO v_asset FROM public.course_assets a WHERE a.id = p_asset_id FOR UPDATE;
  IF NOT FOUND OR v_asset.kind NOT IN ('cover_original', 'cover_public_derivative')
     OR v_asset.storage_provider <> 'r2' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_not_found');
  END IF;
  IF v_asset.state NOT IN ('delete_pending', 'deleted') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_delete_pending');
  END IF;
  UPDATE public.course_assets a
  SET state = 'deleted', updated_at = now()
  WHERE a.id = p_asset_id;
  PERFORM private.authoring_audit(v_asset.created_by, 'teacher',
    'course_cover_deleted', 'course_asset', p_asset_id,
    jsonb_build_object('course_id', v_asset.course_id, 'kind', v_asset.kind));
  RETURN jsonb_build_object('ok', true, 'deleted', true);
END;
$$;

-- Grants ----------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.learner_issue_guardian_link_code() FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.learner_issue_guardian_link_code() TO authenticated;
REVOKE ALL ON FUNCTION public.guardian_create_link(uuid, text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.guardian_create_link(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.course_material_transition_upload(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.course_material_transition_upload(uuid, text) TO service_role;
REVOKE ALL ON FUNCTION public.course_material_finish_delete(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.course_material_finish_delete(uuid) TO service_role;
REVOKE ALL ON FUNCTION public.course_cover_transition_upload(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.course_cover_transition_upload(uuid, text) TO service_role;
REVOKE ALL ON FUNCTION public.course_cover_finish_delete(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.course_cover_finish_delete(uuid) TO service_role;

