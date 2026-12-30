-- 008 Courses: enforce the course Markdown policy server-side (review of
-- dfa7daa). Mirrors src/lib/courses/policy/course-markdown.ts: real links,
-- images, autolinks, reference definitions, javascript: URLs and raw HTML
-- outside code are rejected; programming text passes (code spans/fences
-- ignored, plain brackets are not links, quoted tag mentions and bare
-- URLs in prose are plain text). Applied migrations are not edited; the
-- four authoring RPCs are redefined from their latest bodies (0027/0031)
-- with only the marked Markdown check added.

CREATE OR REPLACE FUNCTION private.course_markdown_error(p_text text)
RETURNS text LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_temp
AS $fn$
DECLARE
  v text;
BEGIN
  IF p_text IS NULL OR btrim(p_text) = '' THEN RETURN NULL; END IF;
  v := regexp_replace(p_text, '(?m)^```[^\n]*\n.*?^```[ \t]*$', ' ', 'g');
  v := regexp_replace(v, '(?m)^~~~[^\n]*\n.*?^~~~[ \t]*$', ' ', 'g');
  v := regexp_replace(v, '`[^`]*`', ' ', 'g');
  IF v ~ '(?m)^[ \t]{0,3}\[[^\]]+\]:[ \t]*(https?://|www\.|/|#|mailto:)' THEN
    RETURN 'markdown_links_not_allowed';
  END IF;
  IF v ~ '!\[[^\]]*\]' THEN
    RETURN 'markdown_images_not_allowed';
  END IF;
  IF v ~ '\[[^\]]+\]\s*\([^)]*[./][^)]*\)'
     OR v ~* '<(https?|ftp|mailto):[^>\s]+>'
     OR v ~* 'javascript\s*:' THEN
    RETURN 'markdown_links_not_allowed';
  END IF;
  v := regexp_replace(v, '"[^"\n]*"|''[^''\n]*''', ' ', 'g');
  IF v ~ '<!--|</?[a-zA-Z][a-zA-Z0-9-]*(\s[^>]*)?/?>' THEN
    RETURN 'markdown_html_not_allowed';
  END IF;
  RETURN NULL;
END;
$fn$;

REVOKE ALL ON FUNCTION private.course_markdown_error(text) FROM PUBLIC, anon, authenticated, service_role;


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
  -- Markdown policy (0033): same rules as the client policy module.
  IF auth.uid() IS NOT NULL AND private.course_markdown_error(p_description) IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', private.course_markdown_error(p_description));
  END IF;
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
  v_denial text;
  v_course public.courses%ROWTYPE;
BEGIN
  -- Markdown policy (0033): same rules as the client policy module.
  IF auth.uid() IS NOT NULL AND private.course_markdown_error(p_description) IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', private.course_markdown_error(p_description));
  END IF;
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
  -- Markdown policy (0033): same rules as the client policy module.
  IF auth.uid() IS NOT NULL AND private.course_markdown_error(p_description) IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', private.course_markdown_error(p_description));
  END IF;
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
  -- Markdown policy (0033): same rules as the client policy module.
  IF auth.uid() IS NOT NULL AND private.course_markdown_error(p_description) IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', private.course_markdown_error(p_description));
  END IF;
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
