-- 008 Courses Phase 1 (T007, age/consent slice): narrow database operations
-- for private date-of-birth registration, guardian-learner linking (spec G2),
-- consent evidence, and payer/watermark eligibility flags. Same contract as
-- 0026/0027: SECURITY DEFINER, actor only from auth.uid() (target learner ids
-- are subjects, never authorization identity), pinned search_path, jsonb
-- envelopes, EXECUTE revoked from PUBLIC/anon/service_role and granted to
-- authenticated only. Date of birth is read only inside these functions and
-- is NEVER returned; clients receive age band and eligibility flags only.
-- Auth account creation / confirmation-email delivery stay app-layer (T060);
-- this slice owns the database-side rules those flows must call.

-- Placeholder learner-consent terms version (development only; final legal
-- text and retention gate live launch per spec OQ21/OQ32).
INSERT INTO public.configuration (key, value)
VALUES ('learner_consent_terms_version', '"placeholder-v1"'::jsonb)
ON CONFLICT (key) DO NOTHING;

-- Consent withdrawal is append-only evidence, not an update: a withdrawal is
-- a new record. Existing rows are grants.
ALTER TABLE public.consent_records
  ADD COLUMN IF NOT EXISTS record_type text NOT NULL DEFAULT 'grant'
  CHECK (record_type IN ('grant', 'withdraw'));
-- Deterministic evidence ordering: grant/withdraw can share a timestamp.
ALTER TABLE public.consent_records
  ADD COLUMN IF NOT EXISTS evidence_seq bigint GENERATED ALWAYS AS IDENTITY;

-- G2 under-15 login alias, derived from the guardian's verified primary
-- email. Stored on the link; unique across links (case-insensitive).
ALTER TABLE public.guardian_learner_links
  ADD COLUMN IF NOT EXISTS login_alias text;
CREATE UNIQUE INDEX IF NOT EXISTS guardian_learner_login_alias_unique_idx
  ON public.guardian_learner_links (lower(login_alias))
  WHERE login_alias IS NOT NULL;

-- ---------------------------------------------------------------------------
-- Private helpers (closed to every client/service role).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION private.age_years(p_dob date)
RETURNS integer LANGUAGE sql STABLE
SET search_path = pg_temp
AS $$ SELECT EXTRACT(YEAR FROM age(CURRENT_DATE, p_dob))::integer $$;

CREATE OR REPLACE FUNCTION private.age_band(p_dob date)
RETURNS text LANGUAGE sql STABLE
SET search_path = private, pg_temp
AS $$
  SELECT CASE
    WHEN private.age_years(p_dob) < 4 THEN 'under_4'
    WHEN private.age_years(p_dob) < 15 THEN 'age_4_14'
    WHEN private.age_years(p_dob) < 18 THEN 'age_15_17'
    ELSE 'adult'
  END
$$;

CREATE OR REPLACE FUNCTION private.user_age_band(p_user uuid)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
  SELECT private.age_band(d.date_of_birth)
  FROM private.user_demographics d WHERE d.user_id = p_user
$$;

CREATE OR REPLACE FUNCTION private.is_verified_adult(p_user uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$ SELECT COALESCE(private.user_age_band(p_user) = 'adult', false) $$;

CREATE OR REPLACE FUNCTION private.consent_terms_version()
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT c.value #>> '{}' FROM public.configuration c
  WHERE c.key = 'learner_consent_terms_version'
$$;

-- Latest consent record decides: active only when the newest evidence for the
-- current terms version is a grant.
CREATE OR REPLACE FUNCTION private.consent_is_active(p_learner uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
  SELECT COALESCE((
    SELECT r.record_type = 'grant'
      AND r.terms_version = private.consent_terms_version()
    FROM public.consent_records r
    WHERE r.learner_user_id = p_learner
    ORDER BY r.evidence_seq DESC
    LIMIT 1
  ), false)
$$;

CREATE OR REPLACE FUNCTION private.active_guardian_link(p_guardian uuid, p_learner uuid)
RETURNS public.guardian_learner_links LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT l.* FROM public.guardian_learner_links l
  WHERE l.guardian_user_id = p_guardian AND l.learner_user_id = p_learner
    AND l.status = 'active'
$$;

CREATE OR REPLACE FUNCTION private.age_audit(
  p_actor uuid, p_capability text, p_action text,
  p_target_type text, p_target_id uuid, p_metadata jsonb DEFAULT '{}'::jsonb
) RETURNS void LANGUAGE sql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  INSERT INTO public.audit_log (actor_user_id, actor_capability, action, target_type, target_id, metadata)
  VALUES (p_actor, p_capability, p_action, p_target_type, p_target_id, COALESCE(p_metadata, '{}'::jsonb))
$$;

CREATE OR REPLACE FUNCTION private.age_flags_json(p_band text)
RETURNS jsonb LANGUAGE sql STABLE
SET search_path = pg_temp
AS $$
  SELECT jsonb_build_object(
    'age_band', p_band,
    'requires_guardian', p_band = 'age_4_14',
    'can_consent_self', p_band IN ('age_15_17', 'adult'),
    'can_pay_self', p_band IN ('age_15_17', 'adult'),
    'is_adult', p_band = 'adult',
    'publisher_age_eligible', p_band = 'adult')
$$;

REVOKE ALL ON FUNCTION private.age_years(date) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.age_band(date) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.user_age_band(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.is_verified_adult(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.consent_terms_version() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.consent_is_active(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.active_guardian_link(uuid, uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.age_audit(uuid, text, text, text, uuid, jsonb) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.age_flags_json(text) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Demographics registration and own age status.
-- ---------------------------------------------------------------------------

-- One-time, immutable: the same DOB re-registered is idempotent; a different
-- DOB is denied (correction is an operator/legal process, not self-service,
-- so age cannot be gamed after the fact). Under-4 registration is denied
-- and nothing is stored.
CREATE OR REPLACE FUNCTION public.registration_register_demographics(p_date_of_birth date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_existing date;
  v_band text;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF p_date_of_birth IS NULL OR p_date_of_birth > CURRENT_DATE
     OR private.age_years(p_date_of_birth) > 120 THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_date_of_birth');
  END IF;
  v_band := private.age_band(p_date_of_birth);
  IF v_band = 'under_4' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'registration_age_below_minimum',
      'age_band', v_band);
  END IF;

  SELECT d.date_of_birth INTO v_existing
  FROM private.user_demographics d WHERE d.user_id = v_uid FOR UPDATE;
  IF FOUND THEN
    IF v_existing <> p_date_of_birth THEN
      RETURN jsonb_build_object('ok', false, 'error_code', 'demographics_already_registered');
    END IF;
    RETURN jsonb_build_object('ok', true, 'already_registered', true)
      || private.age_flags_json(v_band);
  END IF;

  INSERT INTO private.user_demographics (user_id, date_of_birth)
  VALUES (v_uid, p_date_of_birth);
  PERFORM private.age_audit(v_uid, 'learner', 'demographics_registered',
    'user', v_uid, jsonb_build_object('age_band', v_band));
  RETURN jsonb_build_object('ok', true, 'already_registered', false)
    || private.age_flags_json(v_band);
END;
$$;

CREATE OR REPLACE FUNCTION public.registration_age_status()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_band text;
  v_link public.guardian_learner_links%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  v_band := private.user_age_band(v_uid);
  SELECT l.* INTO v_link FROM public.guardian_learner_links l
  WHERE l.learner_user_id = v_uid AND l.status = 'active'
  ORDER BY l.activated_at DESC NULLS LAST LIMIT 1;
  RETURN jsonb_build_object(
    'ok', true,
    'demographics_registered', v_band IS NOT NULL,
    'consent_active', private.consent_is_active(v_uid),
    'consent_terms_version', private.consent_terms_version(),
    'has_active_guardian', v_link.id IS NOT NULL,
    'guardian_user_id', v_link.guardian_user_id)
    || CASE WHEN v_band IS NULL THEN '{}'::jsonb ELSE private.age_flags_json(v_band) END;
END;
$$;

-- ---------------------------------------------------------------------------
-- Guardian-learner links (G2/G21).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.guardian_create_link(
  p_learner_user_id uuid, p_relationship_type text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_learner_band text;
  v_existing public.guardian_learner_links%ROWTYPE;
  v_row public.guardian_learner_links%ROWTYPE;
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
  v_learner_band := private.user_age_band(p_learner_user_id);
  IF v_learner_band IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'learner_age_unverified');
  END IF;
  IF v_learner_band = 'adult' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_not_required');
  END IF;

  SELECT l.* INTO v_existing FROM public.guardian_learner_links l
  WHERE l.guardian_user_id = v_uid AND l.learner_user_id = p_learner_user_id
  FOR UPDATE;
  IF FOUND AND v_existing.status IN ('pending', 'active') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_exists',
      'link_id', v_existing.id, 'status', v_existing.status);
  END IF;
  IF FOUND THEN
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
    jsonb_build_object('learner_user_id', p_learner_user_id, 'learner_age_band', v_learner_band));
  RETURN jsonb_build_object('ok', true, 'link_id', v_row.id, 'status', v_row.status,
    'learner_age_band', v_learner_band);
END;
$$;

-- Derive and store the G2 plus-address alias from the guardian's verified
-- primary email. The app layer then creates/confirms the Auth account with
-- this alias; activation below re-checks Auth state in the database.
CREATE OR REPLACE FUNCTION public.guardian_set_login_alias(
  p_link_id uuid, p_child_tag text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_link public.guardian_learner_links%ROWTYPE;
  v_email text;
  v_confirmed timestamptz;
  v_alias text;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT l.* INTO v_link FROM public.guardian_learner_links l
  WHERE l.id = p_link_id AND l.guardian_user_id = v_uid FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_not_found'); END IF;
  IF v_link.status <> 'pending' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_not_pending', 'status', v_link.status);
  END IF;
  IF private.user_age_band(v_link.learner_user_id) <> 'age_4_14' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'login_alias_not_required');
  END IF;
  IF p_child_tag IS NULL OR lower(p_child_tag) !~ '^[a-z0-9][a-z0-9-]{2,30}$' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'invalid_child_tag');
  END IF;
  SELECT u.email, u.email_confirmed_at INTO v_email, v_confirmed
  FROM auth.users u WHERE u.id = v_uid;
  IF v_email IS NULL OR v_confirmed IS NULL OR position('@' in v_email) < 2 THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_email_unverified');
  END IF;
  v_alias := split_part(v_email, '@', 1) || '+' || lower(p_child_tag)
    || '@' || split_part(v_email, '@', 2);
  IF EXISTS (SELECT 1 FROM auth.users u WHERE lower(u.email) = lower(v_alias)
             AND u.id <> v_link.learner_user_id)
     OR EXISTS (SELECT 1 FROM public.guardian_learner_links l
                WHERE lower(l.login_alias) = lower(v_alias) AND l.id <> v_link.id) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'login_alias_taken');
  END IF;

  UPDATE public.guardian_learner_links SET login_alias = v_alias WHERE id = v_link.id;
  PERFORM private.age_audit(v_uid, 'guardian', 'guardian_login_alias_set',
    'guardian_learner_link', v_link.id, '{}'::jsonb);
  RETURN jsonb_build_object('ok', true, 'link_id', v_link.id, 'login_alias', v_alias);
END;
$$;

-- Under-15 activation: guardian confirms after the alias account exists in
-- Auth with exactly the stored alias and a confirmed email (G2 verification).
CREATE OR REPLACE FUNCTION public.guardian_activate_link(p_link_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_link public.guardian_learner_links%ROWTYPE;
  v_learner_email text;
  v_learner_confirmed timestamptz;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT l.* INTO v_link FROM public.guardian_learner_links l
  WHERE l.id = p_link_id AND l.guardian_user_id = v_uid FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_not_found'); END IF;
  IF v_link.status = 'active' THEN
    RETURN jsonb_build_object('ok', true, 'link_id', v_link.id, 'status', 'active', 'already_active', true);
  END IF;
  IF v_link.status <> 'pending' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_not_pending', 'status', v_link.status);
  END IF;
  IF NOT private.is_verified_adult(v_uid) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_not_verified_adult');
  END IF;
  IF private.user_age_band(v_link.learner_user_id) = 'age_4_14' THEN
    IF v_link.login_alias IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'error_code', 'login_alias_required');
    END IF;
    SELECT u.email, u.email_confirmed_at INTO v_learner_email, v_learner_confirmed
    FROM auth.users u WHERE u.id = v_link.learner_user_id;
    IF v_learner_email IS NULL OR lower(v_learner_email) <> lower(v_link.login_alias)
       OR v_learner_confirmed IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'error_code', 'login_alias_unverified');
    END IF;
  END IF;

  UPDATE public.guardian_learner_links
  SET status = 'active', activated_at = now(), revoked_at = NULL
  WHERE id = v_link.id;
  PERFORM private.age_audit(v_uid, 'guardian', 'guardian_link_activated',
    'guardian_learner_link', v_link.id,
    jsonb_build_object('learner_user_id', v_link.learner_user_id));
  RETURN jsonb_build_object('ok', true, 'link_id', v_link.id, 'status', 'active');
END;
$$;

-- Ages 15-17: the learner accepts a pending guardian link.
CREATE OR REPLACE FUNCTION public.learner_accept_guardian_link(p_link_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_link public.guardian_learner_links%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT l.* INTO v_link FROM public.guardian_learner_links l
  WHERE l.id = p_link_id AND l.learner_user_id = v_uid FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_not_found'); END IF;
  IF private.user_age_band(v_uid) <> 'age_15_17' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_accept_not_allowed');
  END IF;
  IF v_link.status <> 'pending' THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_not_pending', 'status', v_link.status);
  END IF;
  IF NOT private.is_verified_adult(v_link.guardian_user_id) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_not_verified_adult');
  END IF;

  UPDATE public.guardian_learner_links
  SET status = 'active', activated_at = now(), revoked_at = NULL
  WHERE id = v_link.id;
  PERFORM private.age_audit(v_uid, 'learner', 'guardian_link_accepted',
    'guardian_learner_link', v_link.id,
    jsonb_build_object('guardian_user_id', v_link.guardian_user_id));
  RETURN jsonb_build_object('ok', true, 'link_id', v_link.id, 'status', 'active');
END;
$$;

-- Revoke: the guardian may always revoke; the learner may revoke only from
-- age 15 (under-15 accounts are guardian-controlled per G2).
CREATE OR REPLACE FUNCTION public.guardian_link_revoke(p_link_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_link public.guardian_learner_links%ROWTYPE;
  v_capability text;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  SELECT l.* INTO v_link FROM public.guardian_learner_links l
  WHERE l.id = p_link_id
    AND (l.guardian_user_id = v_uid OR l.learner_user_id = v_uid)
  FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_not_found'); END IF;
  IF v_link.status = 'revoked' THEN
    RETURN jsonb_build_object('ok', true, 'link_id', v_link.id, 'status', 'revoked', 'already_revoked', true);
  END IF;
  IF v_uid = v_link.learner_user_id
     AND private.user_age_band(v_uid) NOT IN ('age_15_17', 'adult') THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_revoke_not_allowed');
  END IF;
  v_capability := CASE WHEN v_uid = v_link.guardian_user_id THEN 'guardian' ELSE 'learner' END;

  UPDATE public.guardian_learner_links
  SET status = 'revoked', revoked_at = now()
  WHERE id = v_link.id;
  PERFORM private.age_audit(v_uid, v_capability, 'guardian_link_revoked',
    'guardian_learner_link', v_link.id,
    jsonb_build_object('learner_user_id', v_link.learner_user_id,
                       'guardian_user_id', v_link.guardian_user_id));
  RETURN jsonb_build_object('ok', true, 'link_id', v_link.id, 'status', 'revoked');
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
      'learner_age_band', private.user_age_band(l.learner_user_id),
      'login_alias', l.login_alias,
      'consent_active', private.consent_is_active(l.learner_user_id),
      'created_at', l.created_at, 'activated_at', l.activated_at)
      ORDER BY l.created_at)
    FROM public.guardian_learner_links l WHERE l.guardian_user_id = v_uid
  ), '[]'::jsonb));
END;
$$;

CREATE OR REPLACE FUNCTION public.learner_guardian_status()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  RETURN jsonb_build_object('ok', true, 'guardians', COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
      'link_id', l.id, 'guardian_user_id', l.guardian_user_id,
      'status', l.status, 'relationship_type', l.relationship_type,
      'created_at', l.created_at, 'activated_at', l.activated_at)
      ORDER BY l.created_at)
    FROM public.guardian_learner_links l WHERE l.learner_user_id = v_uid
  ), '[]'::jsonb));
END;
$$;

-- ---------------------------------------------------------------------------
-- Consent evidence (append-only; who + terms version + timestamp).
-- ---------------------------------------------------------------------------

-- Shared actor rule: returns NULL when the actor may consent/withdraw for
-- the learner, else the denial error_code. Under 15: active linked guardian
-- (verified adult) only. 15-17: learner or active linked guardian. Adult:
-- self only.
CREATE OR REPLACE FUNCTION private.consent_actor_denial(p_actor uuid, p_learner uuid)
RETURNS text LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE v_band text := private.user_age_band(p_learner);
BEGIN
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
REVOKE ALL ON FUNCTION private.consent_actor_denial(uuid, uuid)
  FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.consent_grant(
  p_learner_user_id uuid, p_terms_version text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_denial text;
  v_current text := private.consent_terms_version();
  v_row public.consent_records%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF p_learner_user_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'learner_required');
  END IF;
  v_denial := private.consent_actor_denial(v_uid, p_learner_user_id);
  IF v_denial IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', v_denial);
  END IF;
  IF p_terms_version IS NULL OR v_current IS NULL OR p_terms_version <> v_current THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'consent_terms_version_mismatch',
      'current_terms_version', v_current);
  END IF;
  IF private.consent_is_active(p_learner_user_id) THEN
    RETURN jsonb_build_object('ok', true, 'consent_active', true, 'already_consented', true,
      'terms_version', v_current);
  END IF;

  INSERT INTO public.consent_records
    (learner_user_id, guardian_user_id, consent_actor_user_id, terms_version, record_type)
  VALUES (p_learner_user_id,
          CASE WHEN v_uid = p_learner_user_id THEN NULL ELSE v_uid END,
          v_uid, p_terms_version, 'grant')
  RETURNING * INTO v_row;
  PERFORM private.age_audit(v_uid,
    CASE WHEN v_uid = p_learner_user_id THEN 'learner' ELSE 'guardian' END,
    'consent_granted', 'consent_record', v_row.id,
    jsonb_build_object('learner_user_id', p_learner_user_id, 'terms_version', p_terms_version));
  RETURN jsonb_build_object('ok', true, 'consent_active', true,
    'consent_record_id', v_row.id, 'terms_version', v_row.terms_version,
    'consented_at', v_row.consented_at);
END;
$$;

CREATE OR REPLACE FUNCTION public.consent_withdraw(
  p_learner_user_id uuid, p_terms_version text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_denial text;
  v_current text := private.consent_terms_version();
  v_row public.consent_records%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF p_learner_user_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'learner_required');
  END IF;
  v_denial := private.consent_actor_denial(v_uid, p_learner_user_id);
  IF v_denial IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', v_denial);
  END IF;
  IF p_terms_version IS NULL OR v_current IS NULL OR p_terms_version <> v_current THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'consent_terms_version_mismatch',
      'current_terms_version', v_current);
  END IF;
  IF NOT private.consent_is_active(p_learner_user_id) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'consent_not_active');
  END IF;

  INSERT INTO public.consent_records
    (learner_user_id, guardian_user_id, consent_actor_user_id, terms_version, record_type)
  VALUES (p_learner_user_id,
          CASE WHEN v_uid = p_learner_user_id THEN NULL ELSE v_uid END,
          v_uid, p_terms_version, 'withdraw')
  RETURNING * INTO v_row;
  PERFORM private.age_audit(v_uid,
    CASE WHEN v_uid = p_learner_user_id THEN 'learner' ELSE 'guardian' END,
    'consent_withdrawn', 'consent_record', v_row.id,
    jsonb_build_object('learner_user_id', p_learner_user_id, 'terms_version', p_terms_version));
  RETURN jsonb_build_object('ok', true, 'consent_active', false,
    'consent_record_id', v_row.id, 'terms_version', v_row.terms_version);
END;
$$;

CREATE OR REPLACE FUNCTION public.consent_status(p_learner_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_latest public.consent_records%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF p_learner_user_id IS NULL
     OR (v_uid <> p_learner_user_id
         AND (private.active_guardian_link(v_uid, p_learner_user_id)).id IS NULL) THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'consent_status_not_authorized');
  END IF;
  SELECT r.* INTO v_latest FROM public.consent_records r
  WHERE r.learner_user_id = p_learner_user_id
  ORDER BY r.evidence_seq DESC LIMIT 1;
  RETURN jsonb_build_object('ok', true,
    'learner_age_band', private.user_age_band(p_learner_user_id),
    'consent_active', private.consent_is_active(p_learner_user_id),
    'current_terms_version', private.consent_terms_version(),
    'latest_record_type', v_latest.record_type,
    'latest_terms_version', v_latest.terms_version,
    'latest_consented_at', v_latest.consented_at,
    'latest_actor_is_guardian', v_latest.guardian_user_id IS NOT NULL);
END;
$$;

-- ---------------------------------------------------------------------------
-- Payer eligibility and watermark identity (flags/identity only, no DOB).
-- ---------------------------------------------------------------------------

-- Actor is the prospective payer. G2: under 15 the linked guardian (18+)
-- must pay and consent must be active; 15-17 learner or linked guardian
-- with active consent; adult learner pays for self. Unrelated actors are
-- denied outright rather than told the learner's band.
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
  v_band := private.user_age_band(p_learner_user_id);
  IF v_band IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'learner_age_unverified');
  END IF;
  v_is_guardian := (private.active_guardian_link(v_uid, p_learner_user_id)).id IS NOT NULL;
  IF v_uid <> p_learner_user_id AND NOT v_is_guardian THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'payer_not_authorized');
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

-- FR-010: watermark identity is server-resolved: guardian primary email for
-- under-15 learners, otherwise the learner's own email. Callable by the
-- learner or their active guardian (the playback path runs as the learner).
CREATE OR REPLACE FUNCTION public.guardian_watermark_identity(p_learner_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_band text;
  v_link public.guardian_learner_links%ROWTYPE;
  v_email text;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error_code', 'unauthenticated'); END IF;
  IF p_learner_user_id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'learner_required');
  END IF;
  v_link := private.active_guardian_link(v_uid, p_learner_user_id);
  IF v_uid <> p_learner_user_id AND v_link.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'watermark_identity_not_authorized');
  END IF;
  v_band := private.user_age_band(p_learner_user_id);
  IF v_band IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error_code', 'learner_age_unverified');
  END IF;
  IF v_band = 'age_4_14' THEN
    SELECT l.* INTO v_link FROM public.guardian_learner_links l
    WHERE l.learner_user_id = p_learner_user_id AND l.status = 'active'
    ORDER BY l.activated_at DESC NULLS LAST LIMIT 1;
    IF v_link.id IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'error_code', 'guardian_link_required');
    END IF;
    SELECT u.email INTO v_email FROM auth.users u WHERE u.id = v_link.guardian_user_id;
    RETURN jsonb_build_object('ok', true, 'watermark_email', v_email,
      'identity_source', 'guardian');
  END IF;
  SELECT u.email INTO v_email FROM auth.users u WHERE u.id = p_learner_user_id;
  RETURN jsonb_build_object('ok', true, 'watermark_email', v_email,
    'identity_source', 'learner');
END;
$$;

-- Grants: authenticated only; service_role revoked explicitly (default ACLs).
REVOKE ALL ON FUNCTION public.registration_register_demographics(date) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.registration_age_status() FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.guardian_create_link(uuid, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.guardian_set_login_alias(uuid, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.guardian_activate_link(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.learner_accept_guardian_link(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.guardian_link_revoke(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.guardian_list_learners() FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.learner_guardian_status() FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.consent_grant(uuid, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.consent_withdraw(uuid, text) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.consent_status(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.payment_eligibility(uuid) FROM PUBLIC, anon, service_role;
REVOKE ALL ON FUNCTION public.guardian_watermark_identity(uuid) FROM PUBLIC, anon, service_role;

GRANT EXECUTE ON FUNCTION public.registration_register_demographics(date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.registration_age_status() TO authenticated;
GRANT EXECUTE ON FUNCTION public.guardian_create_link(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.guardian_set_login_alias(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.guardian_activate_link(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.learner_accept_guardian_link(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.guardian_link_revoke(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.guardian_list_learners() TO authenticated;
GRANT EXECUTE ON FUNCTION public.learner_guardian_status() TO authenticated;
GRANT EXECUTE ON FUNCTION public.consent_grant(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.consent_withdraw(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.consent_status(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.payment_eligibility(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.guardian_watermark_identity(uuid) TO authenticated;
