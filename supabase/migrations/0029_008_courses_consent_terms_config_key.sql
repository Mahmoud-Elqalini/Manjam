-- Allow the operator to rotate learner_consent_terms_version through
-- operator_set_configuration. 0028 was already applied locally before this
-- key was added to the whitelist, so this is a separate migration.
-- Redefines the function from 0027 with one added whitelist key; the
-- existing 'string' kind rejects empty/whitespace and overlong values.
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

REVOKE ALL ON FUNCTION public.operator_set_configuration(text, jsonb) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.operator_set_configuration(text, jsonb) TO authenticated;
