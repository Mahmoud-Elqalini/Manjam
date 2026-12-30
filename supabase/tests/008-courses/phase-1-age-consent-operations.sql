-- T007: real-database probes for age/consent RPCs in migration 0028.
-- Wrapped in one transaction and rolled back by the harness. Local/test only.
-- Actors: 101 guardian(adult) 102 child10 103 teen16 104 adult
-- 105 minor-guardian17 106 nodemo 107 child-unverified 108 teacher-nodemo
-- 201..208 boundary registrations.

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

INSERT INTO auth.users (id, email, email_confirmed_at) VALUES
  ('0a000000-0000-4000-8000-000000000101', 'guardian@example.test', now()),
  ('0a000000-0000-4000-8000-000000000102', 'guardian+child-one@example.test', now()),
  ('0a000000-0000-4000-8000-000000000103', 'teen@example.test', now()),
  ('0a000000-0000-4000-8000-000000000104', 'adult@example.test', now()),
  ('0a000000-0000-4000-8000-000000000105', 'minor-guardian@example.test', now()),
  ('0a000000-0000-4000-8000-000000000106', 'nodemo@example.test', now()),
  ('0a000000-0000-4000-8000-000000000107', 'other-child@example.test', NULL),
  ('0a000000-0000-4000-8000-000000000108', 'teacher@example.test', now()),
  ('0a000000-0000-4000-8000-000000000201', 'b201@example.test', now()),
  ('0a000000-0000-4000-8000-000000000202', 'b202@example.test', now()),
  ('0a000000-0000-4000-8000-000000000203', 'b203@example.test', now()),
  ('0a000000-0000-4000-8000-000000000204', 'b204@example.test', now()),
  ('0a000000-0000-4000-8000-000000000205', 'b205@example.test', now()),
  ('0a000000-0000-4000-8000-000000000206', 'b206@example.test', now()),
  ('0a000000-0000-4000-8000-000000000207', 'b207@example.test', now()),
  ('0a000000-0000-4000-8000-000000000208', 'b208@example.test', now())
ON CONFLICT (id) DO UPDATE SET email = EXCLUDED.email,
  email_confirmed_at = EXCLUDED.email_confirmed_at;

INSERT INTO public.profiles (id) SELECT id FROM auth.users
WHERE id::text LIKE '0a000000-%' ON CONFLICT (id) DO NOTHING;

INSERT INTO public.teacher_terms_acceptances (teacher_user_id, terms_version)
VALUES ('0a000000-0000-4000-8000-000000000108', 'placeholder-v1')
ON CONFLICT DO NOTHING;
INSERT INTO public.teacher_approvals (teacher_user_id, status, reviewed_at)
VALUES ('0a000000-0000-4000-8000-000000000108', 'approved', now())
ON CONFLICT (teacher_user_id) DO UPDATE SET status = 'approved';

-- Grants / helpers / forged identity -------------------------------------------

DO $$
DECLARE rpc text;
BEGIN
  FOREACH rpc IN ARRAY ARRAY[
    'public.registration_register_demographics(date)',
    'public.registration_age_status()',
    'public.guardian_create_link(uuid,text,text)',
    'public.learner_issue_guardian_link_code()',
    'public.guardian_set_login_alias(uuid,text)',
    'public.guardian_activate_link(uuid)',
    'public.learner_accept_guardian_link(uuid)',
    'public.guardian_link_revoke(uuid)',
    'public.guardian_list_learners()',
    'public.learner_guardian_status()',
    'public.consent_grant(uuid,text)',
    'public.consent_withdraw(uuid,text)',
    'public.consent_status(uuid)',
    'public.payment_eligibility(uuid)',
    'public.guardian_watermark_identity(uuid)'
  ] LOOP
    PERFORM pg_temp.assert_true('T007.grants.age_consent_rpc_authenticated_only',
      has_function_privilege('authenticated', rpc, 'EXECUTE')
        AND NOT has_function_privilege('anon', rpc, 'EXECUTE')
        AND NOT has_function_privilege('service_role', rpc, 'EXECUTE'),
      rpc || ' is executable by authenticated only');
  END LOOP;
  PERFORM pg_temp.assert_true('T007.grants.age_helpers_closed',
    NOT has_function_privilege('authenticated', 'private.user_age_band(uuid)', 'EXECUTE')
      AND NOT has_function_privilege('service_role', 'private.user_age_band(uuid)', 'EXECUTE')
      AND NOT has_function_privilege('authenticated', 'private.consent_actor_denial(uuid,uuid)', 'EXECUTE')
      AND NOT has_function_privilege('service_role', 'private.consent_actor_denial(uuid,uuid)', 'EXECUTE'),
    'age/consent private helpers are closed');
  PERFORM pg_temp.assert_true('T007.identity.no_actor_parameter',
    NOT EXISTS (
      SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
      WHERE n.nspname = 'public'
        AND p.proname IN ('registration_register_demographics','registration_age_status',
          'guardian_create_link','learner_issue_guardian_link_code','guardian_set_login_alias','guardian_activate_link',
          'learner_accept_guardian_link','guardian_link_revoke','guardian_list_learners',
          'learner_guardian_status','consent_grant','consent_withdraw','consent_status',
          'payment_eligibility','guardian_watermark_identity')
        AND p.proargnames && ARRAY['p_actor','p_actor_user_id','p_user_id','p_guardian_user_id']),
    'no age/consent RPC accepts a caller-supplied actor identity');
END $$;

SET LOCAL ROLE anon;
SELECT pg_temp.act(NULL);
DO $$ BEGIN
  BEGIN
    PERFORM public.registration_age_status();
    RAISE EXCEPTION 'CASE_FAIL|T007.anon.age_status_deny|anon executed RPC';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.anon.age_status_deny', 'anon lacks EXECUTE');
  END;
END $$;
RESET ROLE;

SET LOCAL ROLE service_role;
DO $$ BEGIN
  BEGIN
    PERFORM public.consent_grant('0a000000-0000-4000-8000-000000000102', 'placeholder-v1');
    RAISE EXCEPTION 'CASE_FAIL|T007.service_role.consent_deny|service_role executed RPC';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.service_role.consent_deny', 'service_role lacks EXECUTE');
  END;
END $$;
RESET ROLE;

SET LOCAL ROLE authenticated;

DO $$ BEGIN
  BEGIN
    PERFORM 1 FROM private.user_demographics LIMIT 1;
    RAISE EXCEPTION 'CASE_FAIL|T007.demographics.direct_read_deny|authenticated read DOB table';
  EXCEPTION WHEN insufficient_privilege THEN
    PERFORM pg_temp.case_pass('T007.demographics.direct_read_deny', 'DOB table closed to authenticated');
  END;
END $$;

-- Registration boundaries -------------------------------------------------------

DO $$ DECLARE v jsonb; v_dob date; BEGIN
  PERFORM pg_temp.act(NULL);
  v := public.registration_register_demographics('1990-01-01');
  PERFORM pg_temp.assert_envelope('T007.unauthenticated.register_deny', v, false, 'unauthenticated');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000202');
  v_dob := (CURRENT_DATE - interval '4 years' + interval '1 day')::date;
  v := public.registration_register_demographics(v_dob);
  PERFORM pg_temp.assert_envelope('T007.register.under_4_deny', v, false, 'registration_age_below_minimum');
  v := public.registration_age_status();
  PERFORM pg_temp.assert_true('T007.register.under_4_not_stored',
    NOT (v ->> 'demographics_registered')::boolean, 'under-4 DOB was not stored');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000208');
  v := public.registration_register_demographics((CURRENT_DATE + 1)::date);
  PERFORM pg_temp.assert_envelope('T007.register.future_dob_deny', v, false, 'invalid_date_of_birth');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000201');
  v_dob := (CURRENT_DATE - interval '4 years')::date;
  v := public.registration_register_demographics(v_dob);
  PERFORM pg_temp.assert_envelope('T007.register.exactly_4_allow', v, true);
  PERFORM pg_temp.assert_true('T007.register.exactly_4_band',
    v ->> 'age_band' = 'age_4_14' AND (v ->> 'requires_guardian')::boolean,
    'exactly 4 requires guardian');
  PERFORM pg_temp.assert_true('T007.register.dob_never_returned',
    position(v_dob::text in v::text) = 0 AND NOT (v ? 'date_of_birth'),
    'envelope contains no DOB');
  v := public.registration_register_demographics(v_dob);
  PERFORM pg_temp.assert_true('T007.register.idempotent_same_dob',
    (v ->> 'ok')::boolean AND (v ->> 'already_registered')::boolean, 'same DOB idempotent');
  v := public.registration_register_demographics((CURRENT_DATE - interval '20 years')::date);
  PERFORM pg_temp.assert_envelope('T007.register.dob_immutable', v, false, 'demographics_already_registered');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000203');
  v := public.registration_register_demographics((CURRENT_DATE - interval '14 years')::date);
  PERFORM pg_temp.assert_true('T007.register.exactly_14_band',
    v ->> 'age_band' = 'age_4_14', 'exactly 14 still guardian band');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000204');
  v := public.registration_register_demographics((CURRENT_DATE - interval '15 years')::date);
  PERFORM pg_temp.assert_true('T007.register.exactly_15_band',
    v ->> 'age_band' = 'age_15_17' AND (v ->> 'can_consent_self')::boolean
      AND (v ->> 'can_pay_self')::boolean AND NOT (v ->> 'requires_guardian')::boolean,
    'exactly 15 may consent and pay');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000205');
  v := public.registration_register_demographics((CURRENT_DATE - interval '17 years')::date);
  PERFORM pg_temp.assert_true('T007.register.exactly_17_band',
    v ->> 'age_band' = 'age_15_17' AND NOT (v ->> 'publisher_age_eligible')::boolean,
    'exactly 17 not publisher eligible');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000207');
  v := public.registration_register_demographics((CURRENT_DATE - interval '18 years' + interval '1 day')::date);
  PERFORM pg_temp.assert_true('T007.register.day_before_18_band',
    v ->> 'age_band' = 'age_15_17', 'day before 18th birthday is still minor');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000206');
  v := public.registration_register_demographics((CURRENT_DATE - interval '18 years')::date);
  PERFORM pg_temp.assert_true('T007.register.exactly_18_band',
    v ->> 'age_band' = 'adult' AND (v ->> 'is_adult')::boolean
      AND (v ->> 'publisher_age_eligible')::boolean, 'exactly 18 is adult');

  -- Main actors.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000101');
  PERFORM public.registration_register_demographics('1990-01-01');
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000102');
  PERFORM public.registration_register_demographics((CURRENT_DATE - interval '10 years')::date);
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000103');
  PERFORM public.registration_register_demographics((CURRENT_DATE - interval '16 years')::date);
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000104');
  PERFORM public.registration_register_demographics('1995-01-01');
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000105');
  PERFORM public.registration_register_demographics((CURRENT_DATE - interval '17 years')::date);
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000107');
  PERFORM public.registration_register_demographics((CURRENT_DATE - interval '9 years')::date);
  PERFORM pg_temp.case_pass('T007.register.main_actors', 'guardian/child/teen/adult/minor registered');
END $$;

-- Guardian links ----------------------------------------------------------------

DO $$ DECLARE v jsonb; v_link uuid; v_code text; BEGIN
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000105');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000102', 'parent', 'code');
  PERFORM pg_temp.assert_envelope('T007.guardian.minor_guardian_deny', v, false, 'guardian_not_verified_adult');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000106');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000102', 'parent', 'code');
  PERFORM pg_temp.assert_envelope('T007.guardian.unverified_guardian_deny', v, false, 'guardian_not_verified_adult');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000101');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000101', 'parent', 'code');
  PERFORM pg_temp.assert_envelope('T007.guardian.self_link_deny', v, false, 'guardian_self_link_denied');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000104', 'parent', 'code');
  PERFORM pg_temp.assert_envelope('T007.guardian.adult_learner_deny', v, false, 'guardian_link_code_invalid');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000106', 'parent', 'code');
  PERFORM pg_temp.assert_envelope('T007.guardian.unverified_learner_deny', v, false, 'guardian_link_code_invalid');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000102');
  v_code := public.learner_issue_guardian_link_code() ->> 'link_code';
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000101');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000102', 'parent', v_code);
  PERFORM pg_temp.assert_envelope('T007.guardian.child_link_create', v, true);
  v_link := (v ->> 'link_id')::uuid;
  INSERT INTO pg_temp.ids VALUES ('child_link', v_link);
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000102', 'parent', 'code');
  PERFORM pg_temp.assert_envelope('T007.guardian.duplicate_link_deny', v, false, 'guardian_link_exists');

  v := public.guardian_activate_link(v_link);
  PERFORM pg_temp.assert_envelope('T007.guardian.activate_without_alias_deny', v, false, 'login_alias_required');
  v := public.guardian_set_login_alias(v_link, 'Bad Tag!');
  PERFORM pg_temp.assert_envelope('T007.guardian.invalid_child_tag_deny', v, false, 'invalid_child_tag');
  v := public.guardian_set_login_alias(v_link, 'child-one');
  PERFORM pg_temp.assert_true('T007.guardian.alias_derived',
    (v ->> 'ok')::boolean AND v ->> 'login_alias' = 'guardian+child-one@example.test',
    'alias derived from guardian verified email');
  v := public.guardian_activate_link(v_link);
  PERFORM pg_temp.assert_true('T007.guardian.child_link_activate',
    (v ->> 'ok')::boolean AND v ->> 'status' = 'active', 'verified alias activates link');

  -- Unverified alias cannot activate.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000107');
  v_code := public.learner_issue_guardian_link_code() ->> 'link_code';
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000101');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000107', 'parent', v_code);
  v_link := (v ->> 'link_id')::uuid;
  INSERT INTO pg_temp.ids VALUES ('unverified_link', v_link);
  v := public.guardian_set_login_alias(v_link, 'child-two');
  PERFORM pg_temp.assert_envelope('T007.guardian.second_alias_set', v, true);
  v := public.guardian_activate_link(v_link);
  PERFORM pg_temp.assert_envelope('T007.guardian.unverified_alias_activate_deny', v, false, 'login_alias_unverified');
  v := public.guardian_set_login_alias(v_link, 'child-one');
  PERFORM pg_temp.assert_envelope('T007.guardian.alias_taken_deny', v, false, 'login_alias_taken');

  -- Teen link: learner accepts.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000103');
  v_code := public.learner_issue_guardian_link_code() ->> 'link_code';
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000101');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000103', 'parent', v_code);
  v_link := (v ->> 'link_id')::uuid;
  INSERT INTO pg_temp.ids VALUES ('teen_link', v_link);
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000102');
  v := public.learner_accept_guardian_link(v_link);
  PERFORM pg_temp.assert_envelope('T007.guardian.other_learner_accept_deny', v, false, 'guardian_link_not_found');
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000103');
  v := public.learner_accept_guardian_link(v_link);
  PERFORM pg_temp.assert_true('T007.guardian.teen_accept_allow',
    (v ->> 'ok')::boolean AND v ->> 'status' = 'active', 'teen accepts guardian link');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000101');
  v := public.guardian_list_learners();
  PERFORM pg_temp.assert_true('T007.guardian.list_learners_no_dob',
    (v ->> 'ok')::boolean AND jsonb_array_length(v -> 'learners') = 3
      AND position('date_of_birth' in v::text) = 0,
    'guardian list has bands, no DOB');
END $$;

-- Consent + payment + watermark ---------------------------------------------------

DO $$ DECLARE v jsonb; BEGIN
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000102');
  v := public.consent_grant('0a000000-0000-4000-8000-000000000102', 'placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.consent.child_self_deny', v, false, 'guardian_consent_required');
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000102');
  PERFORM pg_temp.assert_true('T007.payment.child_self_ineligible',
    (v ->> 'ok')::boolean AND NOT (v ->> 'eligible')::boolean
      AND v ->> 'reason' = 'guardian_payer_required', 'child cannot pay self');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000104');
  v := public.consent_grant('0a000000-0000-4000-8000-000000000102', 'placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.consent.unrelated_deny', v, false, 'guardian_link_required');
  v := public.consent_status('0a000000-0000-4000-8000-000000000102');
  PERFORM pg_temp.assert_envelope('T007.consent.unrelated_status_deny', v, false, 'consent_status_not_authorized');
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000102');
  PERFORM pg_temp.assert_envelope('T007.payment.unrelated_deny', v, false, 'payer_not_authorized');
  v := public.guardian_watermark_identity('0a000000-0000-4000-8000-000000000102');
  PERFORM pg_temp.assert_envelope('T007.watermark.unrelated_deny', v, false, 'watermark_identity_not_authorized');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000101');
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000102');
  PERFORM pg_temp.assert_true('T007.payment.guardian_needs_consent',
    NOT (v ->> 'eligible')::boolean AND v ->> 'reason' = 'consent_required',
    'guardian payer blocked until consent');
  v := public.consent_grant('0a000000-0000-4000-8000-000000000102', 'wrong-version');
  PERFORM pg_temp.assert_envelope('T007.consent.version_mismatch_deny', v, false, 'consent_terms_version_mismatch');
  v := public.consent_grant('0a000000-0000-4000-8000-000000000102', 'placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.consent.guardian_grant_child', v, true);
  v := public.consent_grant('0a000000-0000-4000-8000-000000000102', 'placeholder-v1');
  PERFORM pg_temp.assert_true('T007.consent.grant_idempotent',
    (v ->> 'already_consented')::boolean, 'repeat grant idempotent');
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000102');
  PERFORM pg_temp.assert_true('T007.payment.guardian_eligible_child',
    (v ->> 'eligible')::boolean AND v ->> 'payer_role' = 'guardian',
    'guardian may pay for child with consent');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000102');
  v := public.guardian_watermark_identity('0a000000-0000-4000-8000-000000000102');
  PERFORM pg_temp.assert_true('T007.watermark.child_guardian_email',
    v ->> 'watermark_email' = 'guardian@example.test'
      AND v ->> 'identity_source' = 'guardian', 'under-15 watermark is guardian primary email');
  v := public.registration_age_status();
  PERFORM pg_temp.assert_true('T007.status.child_consent_and_guardian',
    (v ->> 'consent_active')::boolean AND (v ->> 'has_active_guardian')::boolean
      AND position('date_of_birth' in v::text) = 0, 'child status flags only');

  -- Teen consent/payment, withdrawal, re-grant.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000103');
  v := public.consent_grant('0a000000-0000-4000-8000-000000000103', 'placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.consent.teen_self_grant', v, true);
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000103');
  PERFORM pg_temp.assert_true('T007.payment.teen_self_eligible',
    (v ->> 'eligible')::boolean AND v ->> 'payer_role' = 'learner', 'teen may pay self');
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000101');
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000103');
  PERFORM pg_temp.assert_true('T007.payment.guardian_eligible_teen',
    (v ->> 'eligible')::boolean AND v ->> 'payer_role' = 'guardian', 'guardian may pay for teen');
  v := public.consent_withdraw('0a000000-0000-4000-8000-000000000103', 'placeholder-v1');
  PERFORM pg_temp.assert_true('T007.consent.guardian_withdraw_teen',
    (v ->> 'ok')::boolean AND NOT (v ->> 'consent_active')::boolean, 'withdrawal appends evidence');
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000103');
  PERFORM pg_temp.assert_true('T007.payment.withdrawn_consent_blocks',
    NOT (v ->> 'eligible')::boolean AND v ->> 'reason' = 'consent_required',
    'withdrawn consent blocks payment');
  v := public.consent_withdraw('0a000000-0000-4000-8000-000000000103', 'placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.consent.double_withdraw_deny', v, false, 'consent_not_active');
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000103');
  v := public.consent_grant('0a000000-0000-4000-8000-000000000103', 'placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.consent.teen_regrant_after_withdraw', v, true);
  v := public.guardian_watermark_identity('0a000000-0000-4000-8000-000000000103');
  PERFORM pg_temp.assert_true('T007.watermark.teen_own_email',
    v ->> 'watermark_email' = 'teen@example.test' AND v ->> 'identity_source' = 'learner',
    'teen watermark is own email');

  -- Adult self consent/payment.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000104');
  v := public.consent_grant('0a000000-0000-4000-8000-000000000104', 'placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.consent.adult_self_grant', v, true);
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000104');
  PERFORM pg_temp.assert_true('T007.payment.adult_self_eligible',
    (v ->> 'eligible')::boolean AND v ->> 'payer_role' = 'learner', 'adult pays self');
END $$;

-- Revoke lifecycle ----------------------------------------------------------------

DO $$ DECLARE v jsonb; v_link uuid; v_code text; BEGIN
  SELECT id INTO v_link FROM pg_temp.ids WHERE key = 'child_link';
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000102');
  v := public.guardian_link_revoke(v_link);
  PERFORM pg_temp.assert_envelope('T007.revoke.child_learner_deny', v, false, 'guardian_link_revoke_not_allowed');

  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000101');
  v := public.guardian_link_revoke(v_link);
  PERFORM pg_temp.assert_true('T007.revoke.guardian_allow',
    (v ->> 'ok')::boolean AND v ->> 'status' = 'revoked', 'guardian revokes link');
  v := public.consent_withdraw('0a000000-0000-4000-8000-000000000102', 'placeholder-v1');
  PERFORM pg_temp.assert_envelope('T007.revoke.consent_after_revoke_deny', v, false, 'guardian_link_required');
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000102');
  PERFORM pg_temp.assert_envelope('T007.revoke.payment_after_revoke_deny', v, false, 'payer_not_authorized');
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000102');
  v_code := public.learner_issue_guardian_link_code() ->> 'link_code';
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000101');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000102', 'parent', v_code);
  PERFORM pg_temp.assert_true('T007.revoke.recreate_pending',
    (v ->> 'ok')::boolean AND v ->> 'status' = 'pending', 'revoked pair can re-link as pending');

  SELECT id INTO v_link FROM pg_temp.ids WHERE key = 'teen_link';
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000103');
  v := public.guardian_link_revoke(v_link);
  PERFORM pg_temp.assert_true('T007.revoke.teen_learner_allow',
    (v ->> 'ok')::boolean AND v ->> 'status' = 'revoked', 'teen may revoke own link');
  v := public.learner_guardian_status();
  PERFORM pg_temp.assert_true('T007.revoke.learner_status_visible',
    (v ->> 'ok')::boolean AND jsonb_array_length(v -> 'guardians') = 1
      AND v -> 'guardians' -> 0 ->> 'status' = 'revoked', 'learner sees revoked link');
END $$;

-- Publisher-age integration with 0027 ----------------------------------------------

DO $$ DECLARE v jsonb; BEGIN
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000108');
  v := public.course_create('Age Course', NULL, 1000, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('T007.publisher.no_demographics_deny', v, false, 'publisher_age_unverified');
  v := public.registration_register_demographics('1990-01-01');
  PERFORM pg_temp.assert_envelope('T007.publisher.register_adult', v, true);
  v := public.course_create('Age Course', NULL, 1000, 6, false, NULL);
  PERFORM pg_temp.assert_envelope('T007.publisher.demographics_satisfies_authoring', v, true);
END $$;

-- Audit evidence (as table owner role) ----------------------------------------------

RESET ROLE;
DO $$ BEGIN
  PERFORM pg_temp.assert_true('T007.audit.age_consent_transitions_recorded',
    (SELECT count(DISTINCT action) FROM public.audit_log
     WHERE action IN ('demographics_registered','guardian_link_created',
       'guardian_login_alias_set','guardian_link_activated','guardian_link_accepted',
       'guardian_link_revoked','consent_granted','consent_withdrawn')) = 8,
    'all age/consent transitions audited');
  PERFORM pg_temp.assert_true('T007.audit.no_dob_in_metadata',
    NOT EXISTS (SELECT 1 FROM public.audit_log
                WHERE (action LIKE 'demographics%' OR action LIKE 'consent%'
                  OR action LIKE 'guardian_%')
                  AND metadata::text ~ '\d{4}-\d{2}-\d{2}'),
    'audit metadata carries no DOB');
  PERFORM pg_temp.assert_true('T007.consent.append_only_evidence',
    (SELECT count(*) FROM public.consent_records
     WHERE learner_user_id = '0a000000-0000-4000-8000-000000000103') >= 3,
    'grant/withdraw/re-grant kept as separate evidence rows');
END $$;

-- Consent terms version rotation (operator whitelist) -------------------------

INSERT INTO auth.users (id, email, email_confirmed_at)
VALUES ('0a000000-0000-4000-8000-000000000109', 'operator@example.test', now())
ON CONFLICT (id) DO NOTHING;
INSERT INTO public.profiles (id) VALUES ('0a000000-0000-4000-8000-000000000109')
ON CONFLICT (id) DO NOTHING;
INSERT INTO public.operator_capabilities (user_id, granted_by)
VALUES ('0a000000-0000-4000-8000-000000000109', NULL)
ON CONFLICT (user_id) DO NOTHING;

SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000109');
  v := public.operator_set_configuration('learner_consent_terms_version', '"placeholder-v2"'::jsonb);
  PERFORM pg_temp.assert_envelope('T007.config.operator_rotates_consent_terms', v, true);
  v := public.operator_set_configuration('learner_consent_terms_version', '""'::jsonb);
  PERFORM pg_temp.assert_envelope('T007.config.empty_consent_terms_rejected', v, false, 'invalid_configuration_value');
  v := public.operator_set_configuration('learner_consent_terms_version', '"   "'::jsonb);
  PERFORM pg_temp.assert_envelope('T007.config.blank_consent_terms_rejected', v, false, 'invalid_configuration_value');
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000104');
  v := public.operator_set_configuration('learner_consent_terms_version', '"placeholder-v3"'::jsonb);
  PERFORM pg_temp.assert_envelope('T007.config.non_operator_consent_terms_deny', v, false, 'operator_required');
END $$;
RESET ROLE;

-- Review fixes 0031: consent after revoke, oracles, link-code proof ----------
RESET ROLE;
INSERT INTO auth.users (id, email, email_confirmed_at) VALUES
  ('0a000000-0000-4000-8000-000000000901', 'fix-guardian@example.test', now()),
  ('0a000000-0000-4000-8000-000000000902', 'fix-teen@example.test', now()),
  ('0a000000-0000-4000-8000-000000000903', 'fix-guardian+child@example.test', now()),
  ('0a000000-0000-4000-8000-000000000904', 'fix-stranger@example.test', now()),
  ('0a000000-0000-4000-8000-000000000905', 'fix-nodemo@example.test', now()),
  ('0a000000-0000-4000-8000-000000000906', 'fix-adult@example.test', now())
ON CONFLICT (id) DO NOTHING;
INSERT INTO public.profiles (id) SELECT id FROM auth.users
WHERE id::text LIKE '0a000000-%00000000090%' ON CONFLICT (id) DO NOTHING;
INSERT INTO private.user_demographics (user_id, date_of_birth) VALUES
  ('0a000000-0000-4000-8000-000000000901', '1990-01-01'),
  ('0a000000-0000-4000-8000-000000000902', (CURRENT_DATE - interval '16 years')::date),
  ('0a000000-0000-4000-8000-000000000903', (CURRENT_DATE - interval '10 years')::date),
  ('0a000000-0000-4000-8000-000000000904', '1990-01-01'),
  ('0a000000-0000-4000-8000-000000000906', '1990-01-01')
ON CONFLICT (user_id) DO UPDATE SET date_of_birth = EXCLUDED.date_of_birth;
INSERT INTO public.guardian_learner_links (guardian_user_id, learner_user_id, status, relationship_type, activated_at)
VALUES ('0a000000-0000-4000-8000-000000000901', '0a000000-0000-4000-8000-000000000902', 'active', 'parent', now())
ON CONFLICT (guardian_user_id, learner_user_id) DO UPDATE SET status = 'active', revoked_at = NULL;
INSERT INTO public.guardian_learner_links (guardian_user_id, learner_user_id, status, relationship_type)
VALUES ('0a000000-0000-4000-8000-000000000904', '0a000000-0000-4000-8000-000000000903', 'pending', 'parent')
ON CONFLICT (guardian_user_id, learner_user_id) DO UPDATE SET status = 'pending', revoked_at = NULL;

SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb; v_terms text; v_link uuid;
BEGIN
  -- FIX5: guardian consent stops counting when the link is revoked.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000902');
  v := public.registration_age_status();
  v_terms := v ->> 'consent_terms_version';
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000901');
  v := public.consent_grant('0a000000-0000-4000-8000-000000000902', v_terms);
  PERFORM pg_temp.assert_envelope('FIX5.guardian_grant_allow', v, true);
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000902');
  PERFORM pg_temp.assert_true('FIX5.eligible_before_revoke', (v ->> 'eligible')::boolean, 'eligible with active link+consent');
  SELECT l.id INTO v_link FROM public.guardian_list_learners() AS t(x),
    LATERAL (SELECT (e ->> 'link_id')::uuid AS id FROM jsonb_array_elements(t.x -> 'learners') e
             WHERE e ->> 'learner_user_id' = '0a000000-0000-4000-8000-000000000902') l;
  v := public.guardian_link_revoke(v_link);
  PERFORM pg_temp.assert_envelope('FIX5.revoke_allow', v, true);
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000902');
  v := public.consent_status('0a000000-0000-4000-8000-000000000902');
  PERFORM pg_temp.assert_true('FIX5.consent_inactive_after_revoke',
    (v ->> 'consent_active')::boolean = false, 'guardian consent inactive after revoke: ' || v::text);
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000902');
  PERFORM pg_temp.assert_true('FIX5.payment_blocked_after_revoke',
    (v ->> 'eligible')::boolean = false, 'payment blocked after revoke');
  -- FIX3 oracle: unrelated actor gets uniform denial, no band/consent leak.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000904');
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000905');
  PERFORM pg_temp.assert_envelope('FIX3.payment_oracle_nodemo_uniform', v, false, 'payer_not_authorized');
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000902');
  PERFORM pg_temp.assert_true('FIX3.payment_oracle_no_leak',
    v ->> 'error_code' = 'payer_not_authorized' AND NOT (v ? 'learner_age_band') AND NOT (v ? 'consent_active'),
    'unrelated payer denial leaks nothing: ' || v::text);
  v := public.guardian_list_learners();
  PERFORM pg_temp.assert_true('FIX3.pending_link_list_no_band',
    NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v -> 'learners') e
                WHERE e ->> 'status' = 'pending'
                  AND (e ->> 'learner_age_band') IS NOT NULL),
    'pending links expose no age band: ' || v::text);
END $$;
RESET ROLE;

-- FIX3 link-code flow ---------------------------------------------------------
SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb; v_code text; i integer;
BEGIN
  -- Uniform denial: no code / wrong code / adult / nodemo / nonexistent.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000904');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000902', 'parent', 'wrong-code');
  PERFORM pg_temp.assert_true('FIX3.create_link_wrong_code_uniform',
    v ->> 'error_code' = 'guardian_link_code_invalid' AND NOT (v ? 'learner_age_band'),
    'wrong code uniform, no band: ' || v::text);
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000906', 'parent', 'wrong-code');
  PERFORM pg_temp.assert_envelope('FIX3.create_link_adult_uniform', v, false, 'guardian_link_code_invalid');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000905', 'parent', 'wrong-code');
  PERFORM pg_temp.assert_envelope('FIX3.create_link_nodemo_uniform', v, false, 'guardian_link_code_invalid');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000999', 'parent', 'wrong-code');
  PERFORM pg_temp.assert_envelope('FIX3.create_link_nonexistent_uniform', v, false, 'guardian_link_code_invalid');
  -- Adult cannot issue a code.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000906');
  v := public.learner_issue_guardian_link_code();
  PERFORM pg_temp.assert_envelope('FIX3.adult_issue_code_deny', v, false, 'guardian_link_not_required');
  -- Rate limit: 5 wrong attempts lock the guardian/learner pair.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000902');
  v := public.learner_issue_guardian_link_code();
  PERFORM pg_temp.assert_envelope('FIX3.teen_issue_code_allow', v, true);
  v_code := v ->> 'link_code';
  PERFORM pg_temp.assert_true('FIX3.code_shape', length(v_code) >= 16 AND (v ->> 'expires_at') IS NOT NULL,
    'code issued with expiry');
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000904');
  FOR i IN 1..5 LOOP
    v := public.guardian_create_link('0a000000-0000-4000-8000-000000000902', 'parent', 'wrong-' || i);
  END LOOP;
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000902', 'parent', v_code);
  PERFORM pg_temp.assert_envelope('FIX3.rate_limit_locks_pair', v, false, 'guardian_link_code_rate_limited');
  -- A different guardian is not locked out by the stranger's attempts, but
  -- the code was not consumed by failed attempts.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000901');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000902', 'parent', v_code);
  PERFORM pg_temp.assert_true('FIX3.teen_relink_with_code_allow',
    (v ->> 'ok')::boolean AND NOT (v ? 'learner_age_band'), 'relink ok, no band: ' || v::text);
  -- Single use: same code again (another guardian) is invalid.
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000906');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000902', 'parent', v_code);
  PERFORM pg_temp.assert_envelope('FIX3.code_reuse_deny', v, false, 'guardian_link_code_invalid');
END $$;
RESET ROLE;
-- Expired code denied.
SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000902');
  v := public.learner_issue_guardian_link_code();
  PERFORM pg_temp.assert_envelope('FIX3.reissue_code_allow', v, true);
  PERFORM set_config('test_008.link_code', v ->> 'link_code', false);
END $$;
RESET ROLE;
UPDATE private.guardian_link_codes SET expires_at = now() - interval '1 minute'
WHERE learner_user_id = '0a000000-0000-4000-8000-000000000902';
SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000906');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000902', 'parent',
    current_setting('test_008.link_code'));
  PERFORM pg_temp.assert_envelope('FIX3.expired_code_deny', v, false, 'guardian_link_code_invalid');
END $$;
RESET ROLE;
-- Under-15 guardian-setup happy path: child account exists (alias email),
-- code issued from the child session, guardian creates link, sets alias,
-- activates, grants consent, payment eligible.
SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb; v_code text; v_link uuid; v_terms text;
BEGIN
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000903');
  v := public.learner_issue_guardian_link_code();
  PERFORM pg_temp.assert_envelope('FIX3.child_issue_code_allow', v, true);
  v_code := v ->> 'link_code';
  v := public.registration_age_status();
  v_terms := v ->> 'consent_terms_version';
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000901');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000903', 'parent', v_code);
  PERFORM pg_temp.assert_envelope('FIX3.child_link_create_allow', v, true);
  v_link := (v ->> 'link_id')::uuid;
  v := public.guardian_set_login_alias(v_link, 'child');
  PERFORM pg_temp.assert_envelope('FIX3.child_alias_set_allow', v, true);
  v := public.guardian_activate_link(v_link);
  PERFORM pg_temp.assert_envelope('FIX3.child_link_activate_allow', v, true);
  v := public.consent_grant('0a000000-0000-4000-8000-000000000903', v_terms);
  PERFORM pg_temp.assert_envelope('FIX3.child_consent_grant_allow', v, true);
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000903');
  PERFORM pg_temp.assert_true('FIX3.child_payment_eligible', (v ->> 'eligible')::boolean,
    'guardian may pay for child after setup');
END $$;
RESET ROLE;
-- Revoke -> re-link must NOT revive the old guardian consent; a fresh grant
-- after re-activation is required.
SET LOCAL ROLE authenticated;
DO $$
DECLARE v jsonb; v_code text; v_link uuid; v_terms text;
BEGIN
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000901');
  v := public.guardian_list_learners();
  SELECT (e ->> 'link_id')::uuid INTO v_link
  FROM jsonb_array_elements(v -> 'learners') e
  WHERE e ->> 'learner_user_id' = '0a000000-0000-4000-8000-000000000903';
  v := public.guardian_link_revoke(v_link);
  PERFORM pg_temp.assert_envelope('FIX6.revoke_allow', v, true);
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000903');
  v := public.learner_issue_guardian_link_code();
  v_code := v ->> 'link_code';
  v := public.registration_age_status();
  v_terms := v ->> 'consent_terms_version';
  PERFORM pg_temp.act('0a000000-0000-4000-8000-000000000901');
  v := public.guardian_create_link('0a000000-0000-4000-8000-000000000903', 'parent', v_code);
  PERFORM pg_temp.assert_envelope('FIX6.relink_create_allow', v, true);
  v_link := (v ->> 'link_id')::uuid;
  v := public.guardian_set_login_alias(v_link, 'child');
  PERFORM pg_temp.assert_envelope('FIX6.relink_alias_set_allow', v, true);
  v := public.guardian_activate_link(v_link);
  PERFORM pg_temp.assert_envelope('FIX6.relink_activate_allow', v, true);
  v := public.consent_status('0a000000-0000-4000-8000-000000000903');
  PERFORM pg_temp.assert_true('FIX6.old_consent_not_revived',
    NOT (v ->> 'consent_active')::boolean,
    'consent granted before revoke stays inactive after re-link');
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000903');
  PERFORM pg_temp.assert_true('FIX6.payment_blocked_until_new_grant',
    NOT (v ->> 'eligible')::boolean,
    'payment blocked until a fresh grant after re-link');
  v := public.consent_grant('0a000000-0000-4000-8000-000000000903', v_terms);
  PERFORM pg_temp.assert_envelope('FIX6.new_grant_allow', v, true);
  v := public.payment_eligibility('0a000000-0000-4000-8000-000000000903');
  PERFORM pg_temp.assert_true('FIX6.payment_eligible_after_new_grant',
    (v ->> 'eligible')::boolean, 'fresh grant after re-link restores eligibility');
END $$;
RESET ROLE;
