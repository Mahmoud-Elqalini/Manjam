-- 008 Courses Phase 1 (T071, database slice): private original cover
-- lifecycle + sanitized public derivative registration/projection.
--
-- Spec OQ15 / data-model: the original cover and drafts are private; a
-- sanitized public derivative is generated only when the course is
-- published; unpublish/takedown removes the derivative from the public
-- projection. Image sanitization/derivative generation itself is app-layer;
-- this migration makes the lifecycle enforceable in the database:
--   * originals upload through the same narrow RPC pattern as materials
--     (0026): actor from auth.uid(), no caller-supplied identity, pinned
--     search_path, jsonb envelopes, audit rows, EXECUTE authenticated only;
--   * one current original per course (courses.cover_asset_id); finishing a
--     replacement atomically swaps the pointer, marks the old original
--     delete_pending, and clears any public derivative derived from it;
--   * a derivative can be registered only while the course is published and
--     must derive from the current ready original;
--   * the public read returns the derivative key only while the course is
--     published, not deleted/taken down, and the derivative still derives
--     from the current original. The original key is never returned there.
-- No new configuration key: covers reuse the uploads_enabled kill switch and
-- the max_material_bytes size cap (operator-tunable already). A cover upload
-- is additionally limited to one in-flight original per course.
--
-- Object keys are server-generated (TypeScript) and re-validated here:
--   original:   courses/<course_id>/cover/<uuid>.<ext>
--   derivative: courses/<course_id>/cover-public/<uuid>.<ext>
-- with extension/content-type agreement, image types only.

-- ---------------------------------------------------------------------------
-- Private helpers (closed to every client/service role).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION private.cover_image_extension(p_content_type text)
RETURNS text LANGUAGE sql IMMUTABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT CASE p_content_type
    WHEN 'image/jpeg' THEN 'jpg'
    WHEN 'image/png' THEN 'png'
    WHEN 'image/webp' THEN 'webp'
    WHEN 'image/avif' THEN 'avif'
    ELSE NULL
  END
$$;

-- Remove the public projection: derivative (if any) goes delete_pending for
-- provider cleanup and the pointer is nulled. Idempotent.
CREATE OR REPLACE FUNCTION private.cover_clear_public(p_course_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  UPDATE public.course_assets a
  SET state = 'delete_pending', updated_at = now()
  FROM public.courses c
  WHERE c.id = p_course_id AND a.id = c.public_cover_asset_id
    AND a.kind = 'cover_public_derivative'
    AND a.state IN ('uploading', 'processing', 'ready');
  UPDATE public.courses SET public_cover_asset_id = NULL WHERE id = p_course_id;
END;
$$;

-- Detach both cover pointers (soft delete): original and derivative go
-- delete_pending for provider cleanup. Idempotent.
CREATE OR REPLACE FUNCTION private.cover_detach_all(p_course_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  UPDATE public.course_assets a
  SET state = 'delete_pending', updated_at = now()
  FROM public.courses c
  WHERE c.id = p_course_id
    AND a.id IN (c.cover_asset_id, c.public_cover_asset_id)
    AND a.kind IN ('cover_original', 'cover_public_derivative')
    AND a.state IN ('uploading', 'processing', 'ready');
  UPDATE public.courses
  SET cover_asset_id = NULL, public_cover_asset_id = NULL
  WHERE id = p_course_id;
END;
$$;

REVOKE ALL ON FUNCTION private.cover_image_extension(text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.cover_clear_public(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.cover_detach_all(uuid) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Begin original upload: approved owner only, kill switch, size cap, one
-- in-flight original per course (advisory-locked per course). The asset is
-- not the course cover until the upload finishes ready.
-- ---------------------------------------------------------------------------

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
  IF NOT EXISTS (SELECT 1 FROM public.teacher_approvals ta
                 WHERE ta.teacher_user_id = v_uid AND ta.status = 'approved') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'teacher_not_approved');
  END IF;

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

CREATE OR REPLACE FUNCTION public.course_cover_fail_upload(p_asset_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_updated integer;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated');
  END IF;
  UPDATE public.course_assets a
  SET state = 'failed', updated_at = now()
  WHERE a.id = p_asset_id AND a.kind = 'cover_original' AND a.storage_provider = 'r2'
    AND a.created_by = v_uid AND a.state = 'uploading';
  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN jsonb_build_object('ok', true, 'updated', v_updated > 0);
END;
$$;

CREATE OR REPLACE FUNCTION public.course_cover_get_for_completion(p_asset_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_asset public.course_assets%ROWTYPE;
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated');
  END IF;
  SELECT * INTO v_asset FROM public.course_assets a WHERE a.id = p_asset_id;
  IF NOT FOUND OR v_asset.kind <> 'cover_original' OR v_asset.storage_provider <> 'r2' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_not_found');
  END IF;
  IF v_asset.created_by <> v_uid OR v_asset.state <> 'uploading' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_upload_not_allowed');
  END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = v_asset.course_id;
  IF NOT FOUND OR v_course.owner_id <> v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'not_course_owner');
  END IF;
  IF v_course.deleted_at IS NOT NULL OR v_course.status = 'taken_down' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'course_unavailable');
  END IF;
  RETURN jsonb_build_object(
    'ok', true,
    'asset_id', v_asset.id,
    'course_id', v_asset.course_id,
    'provider_object_key', v_asset.provider_object_key,
    'content_type', v_asset.content_type,
    'size_bytes', v_asset.size_bytes,
    'state', v_asset.state,
    'max_cover_bytes', private.course_material_config_bigint('max_material_bytes', 52428800)
  );
END;
$$;

-- ---------------------------------------------------------------------------
-- Completion transitions, owner/creator only:
--   uploading -> ready           verified object; becomes the current cover,
--                                old original + its derivative delete_pending
--   uploading -> delete_pending  verified object mismatched
--   delete_pending -> deleted    cleanup finished
-- Idempotent on ready (already current) and deleted.
-- ---------------------------------------------------------------------------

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
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated');
  END IF;

  SELECT * INTO v_asset FROM public.course_assets a WHERE a.id = p_asset_id FOR UPDATE;
  IF NOT FOUND OR v_asset.kind <> 'cover_original' OR v_asset.storage_provider <> 'r2'
     OR v_asset.created_by <> v_uid THEN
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
    IF NOT FOUND OR v_course.owner_id <> v_uid THEN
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

  PERFORM private.authoring_audit(v_uid, 'teacher',
    'course_cover_upload_' || p_to_state, 'course_asset', p_asset_id,
    jsonb_build_object('course_id', v_asset.course_id, 'from_state', v_asset.state,
                       'replaced_asset_id', v_replaced_asset_id));

  RETURN jsonb_build_object('ok', true, 'asset_id', p_asset_id, 'state', p_to_state,
    'replaced_asset_id', v_replaced_asset_id);
END;
$$;

-- ---------------------------------------------------------------------------
-- Owner/operator read of the current private original (preview/moderation).
-- The key is returned only to the owner or an operator, never publicly;
-- a taken-down course denies the owner, an operator may still inspect.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.course_cover_get(p_course_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_course public.courses%ROWTYPE;
  v_asset public.course_assets%ROWTYPE;
  v_is_owner boolean;
  v_is_operator boolean;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated');
  END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = p_course_id;
  IF NOT FOUND OR v_course.deleted_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_not_found');
  END IF;
  v_is_owner := v_course.owner_id = v_uid;
  v_is_operator := private.authoring_is_operator(v_uid);
  IF NOT v_is_owner AND NOT v_is_operator THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_access_denied');
  END IF;
  IF v_course.status = 'taken_down' AND NOT v_is_operator THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_access_denied');
  END IF;
  IF v_course.cover_asset_id IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'cover', NULL,
      'has_public_cover', v_course.public_cover_asset_id IS NOT NULL);
  END IF;
  SELECT * INTO v_asset FROM public.course_assets a WHERE a.id = v_course.cover_asset_id;
  IF NOT FOUND OR v_asset.kind <> 'cover_original' OR v_asset.state <> 'ready' THEN
    RETURN jsonb_build_object('ok', true, 'cover', NULL,
      'has_public_cover', v_course.public_cover_asset_id IS NOT NULL);
  END IF;
  RETURN jsonb_build_object('ok', true, 'cover', jsonb_build_object(
      'asset_id', v_asset.id,
      'provider_object_key', v_asset.provider_object_key,
      'content_type', v_asset.content_type,
      'original_file_name', v_asset.original_file_name,
      'size_bytes', v_asset.size_bytes,
      'state', v_asset.state),
    'has_public_cover', v_course.public_cover_asset_id IS NOT NULL);
END;
$$;

-- ---------------------------------------------------------------------------
-- Remove the cover: clears both pointers, original + derivative go
-- delete_pending, keys returned so TypeScript deletes the R2 objects.
-- Owner only; idempotent when there is no cover.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.course_cover_remove(p_course_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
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

-- Finish provider deletion of a detached original/derivative.
CREATE OR REPLACE FUNCTION public.course_cover_finish_delete(p_asset_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_asset public.course_assets%ROWTYPE;
  v_course public.courses%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated');
  END IF;
  SELECT * INTO v_asset FROM public.course_assets a WHERE a.id = p_asset_id FOR UPDATE;
  IF NOT FOUND OR v_asset.kind NOT IN ('cover_original', 'cover_public_derivative')
     OR v_asset.storage_provider <> 'r2' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_not_found');
  END IF;
  SELECT * INTO v_course FROM public.courses c WHERE c.id = v_asset.course_id;
  IF NOT FOUND OR (v_course.owner_id <> v_uid AND NOT private.authoring_is_operator(v_uid)) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_delete_denied');
  END IF;
  IF v_asset.state NOT IN ('delete_pending', 'deleted') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'cover_delete_pending');
  END IF;
  UPDATE public.course_assets a
  SET state = 'deleted', updated_at = now()
  WHERE a.id = p_asset_id;
  PERFORM private.authoring_audit(v_uid,
    CASE WHEN v_course.owner_id = v_uid THEN 'teacher' ELSE 'operator' END,
    'course_cover_deleted', 'course_asset', p_asset_id,
    jsonb_build_object('course_id', v_asset.course_id, 'kind', v_asset.kind));
  RETURN jsonb_build_object('ok', true, 'deleted', true);
END;
$$;

-- ---------------------------------------------------------------------------
-- Register the sanitized public derivative. App-layer generates and uploads
-- the sanitized object, then the owner registers it here. Only while the
-- course is published, only derived from the current ready original. The
-- previous derivative (if any) goes delete_pending. Re-registering the same
-- key is idempotent.
-- ---------------------------------------------------------------------------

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

-- ---------------------------------------------------------------------------
-- Public projection read. Any authenticated user; returns the derivative
-- key only while the course is published, not deleted/taken down, and the
-- derivative derives from the current ready original. Every other state is
-- the same denial, and the original key is never returned.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.course_public_cover_get(p_course_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_derivative public.course_assets%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated');
  END IF;
  SELECT a.* INTO v_derivative
  FROM public.courses c
  JOIN public.course_assets a ON a.id = c.public_cover_asset_id
  JOIN public.course_assets o ON o.id = c.cover_asset_id
  WHERE c.id = p_course_id
    AND c.status = 'published'
    AND c.deleted_at IS NULL
    AND a.kind = 'cover_public_derivative' AND a.state = 'ready'
    AND a.derived_from_asset_id = o.id
    AND o.kind = 'cover_original' AND o.state = 'ready';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'public_cover_unavailable');
  END IF;
  RETURN jsonb_build_object('ok', true, 'cover', jsonb_build_object(
    'asset_id', v_derivative.id,
    'provider_object_key', v_derivative.provider_object_key,
    'content_type', v_derivative.content_type,
    'size_bytes', v_derivative.size_bytes));
END;
$$;

-- ---------------------------------------------------------------------------
-- Integration: lifecycle transitions clear the public projection.
-- Redefinitions below copy the 0027 bodies verbatim plus the marked
-- cover_clear_public / cover_detach_all calls.
-- ---------------------------------------------------------------------------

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
    PERFORM private.cover_clear_public(v_course.id);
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
    PERFORM private.cover_clear_public(v_course.id);
    SELECT * INTO v_course FROM public.courses c WHERE c.id = v_course.id;
    RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course));
  END IF;
  PERFORM private.cover_clear_public(v_course.id);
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
  PERFORM private.cover_clear_public(v_course.id);
  UPDATE public.courses
  SET status = 'unpublished', taken_down_at = NULL, taken_down_by = NULL,
      takedown_reason = NULL, updated_at = now()
  WHERE id = v_course.id RETURNING * INTO v_course;
  PERFORM private.authoring_audit(v_uid, 'operator', 'course_reinstated', 'course', v_course.id,
    jsonb_build_object('owner_id', v_course.owner_id, 'status', v_course.status));
  RETURN jsonb_build_object('ok', true, 'course', private.authoring_course_json(v_course));
END;
$$;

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
  PERFORM private.cover_detach_all(v_course.id);
  UPDATE public.courses SET deleted_at = now(), updated_at = now()
  WHERE id = v_course.id RETURNING * INTO v_course;
  PERFORM private.authoring_audit(v_uid, 'teacher', 'course_soft_deleted', 'course', v_course.id,
    jsonb_build_object('status', v_course.status,
      'price_piasters', v_course.price_piasters));
  RETURN jsonb_build_object('ok', true, 'deleted', true, 'course_id', v_course.id);
END;
$$;

-- ---------------------------------------------------------------------------
-- Cleanup compatibility: the 0026 stale-upload claim/finish filtered
-- kind='material' only, so cover originals/derivatives in uploading or
-- delete_pending were never claimed. Redefined verbatim plus the widened
-- kind filter and pointer clearing for claimed assets.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.course_material_claim_stale_uploads(
  p_cutoff timestamptz,
  p_limit integer DEFAULT 100
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_assets jsonb;
BEGIN
  WITH claimed AS (
    SELECT a.id
    FROM public.course_assets a
    WHERE a.kind IN ('material', 'cover_original', 'cover_public_derivative') AND a.storage_provider = 'r2'
      AND a.state IN ('uploading', 'delete_pending')
      AND a.created_at < p_cutoff
    ORDER BY a.created_at
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 100), 1), 500)
    FOR UPDATE SKIP LOCKED
  ),
  marked AS (
    UPDATE public.course_assets a
    SET state = 'delete_pending', updated_at = now()
    FROM claimed c
    WHERE a.id = c.id
    RETURNING a.id, a.provider_object_key
  ),
  cleared AS (
    UPDATE public.courses c
    SET cover_asset_id = CASE WHEN c.cover_asset_id IN (SELECT id FROM marked)
                              THEN NULL ELSE c.cover_asset_id END,
        public_cover_asset_id = CASE WHEN c.public_cover_asset_id IN (SELECT id FROM marked)
                                     THEN NULL ELSE c.public_cover_asset_id END
    WHERE c.cover_asset_id IN (SELECT id FROM marked)
       OR c.public_cover_asset_id IN (SELECT id FROM marked)
    RETURNING c.id
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'asset_id', m.id, 'provider_object_key', m.provider_object_key
         )), '[]'::jsonb)
  INTO v_assets
  FROM marked m;

  RETURN jsonb_build_object('ok', true, 'assets', v_assets);
END;
$$;

CREATE OR REPLACE FUNCTION public.course_material_finish_stale_cleanup(p_asset_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_updated integer;
BEGIN
  UPDATE public.course_assets a
  SET state = 'deleted', updated_at = now()
  WHERE a.id = p_asset_id AND a.kind IN ('material', 'cover_original', 'cover_public_derivative') AND a.storage_provider = 'r2'
    AND a.state IN ('delete_pending', 'deleted');
  GET DIAGNOSTICS v_updated = ROW_COUNT;

  RETURN jsonb_build_object('ok', v_updated > 0, 'deleted', v_updated > 0);
END;
$$;

-- ---------------------------------------------------------------------------
-- Grants: authenticated only for cover operations; cleanup stays
-- service_role only. Nothing for PUBLIC/anon.
-- ---------------------------------------------------------------------------

REVOKE ALL ON FUNCTION public.course_cover_begin_upload(uuid, text, text, text, bigint) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_cover_fail_upload(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_cover_get_for_completion(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_cover_transition_upload(uuid, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_cover_get(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_cover_remove(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_cover_finish_delete(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_cover_register_derivative(uuid, text, text, bigint) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_public_cover_get(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_review_course(uuid, text, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_takedown_course(uuid, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.operator_reinstate_course(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_transition(uuid, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_soft_delete(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.course_material_claim_stale_uploads(timestamptz, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.course_material_finish_stale_cleanup(uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.course_cover_begin_upload(uuid, text, text, text, bigint) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_cover_fail_upload(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_cover_get_for_completion(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_cover_transition_upload(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_cover_get(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_cover_remove(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_cover_finish_delete(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_cover_register_derivative(uuid, text, text, bigint) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_public_cover_get(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_review_course(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_takedown_course(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.operator_reinstate_course(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_transition(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_soft_delete(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.course_material_claim_stale_uploads(timestamptz, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.course_material_finish_stale_cleanup(uuid) TO service_role;
