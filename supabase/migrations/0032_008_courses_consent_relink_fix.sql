-- FIX6: revoking and later re-linking a guardian must not revive consent
-- granted under the previous activation; a fresh grant is required.
-- activation_consent_seq records the newest consent evidence_seq for the
-- learner at the moment the link (re)activates; guardian grants count only
-- when recorded after that marker. Existing active links keep marker 0 so
-- consent granted under their current activation stays active.

ALTER TABLE public.guardian_learner_links
  ADD COLUMN IF NOT EXISTS activation_consent_seq bigint NOT NULL DEFAULT 0;

CREATE OR REPLACE FUNCTION private.consent_is_active(p_learner uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, private, pg_temp
AS $$
  SELECT COALESCE((
    SELECT r.record_type = 'grant'
      AND r.terms_version = private.consent_terms_version()
      -- FIX5/FIX6: guardian-granted consent counts only while that guardian's
      -- link is active AND the grant was recorded after the link's current
      -- activation, so revoke -> re-link does not revive an old grant;
      -- learner self-grants are unaffected.
      AND (r.guardian_user_id IS NULL
           OR EXISTS (SELECT 1 FROM public.guardian_learner_links l
                      WHERE l.guardian_user_id = r.guardian_user_id
                        AND l.learner_user_id = r.learner_user_id
                        AND l.status = 'active'
                        AND r.evidence_seq > l.activation_consent_seq))
    FROM public.consent_records r
    WHERE r.learner_user_id = p_learner
    ORDER BY r.evidence_seq DESC
    LIMIT 1
  ), false)
$$;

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
  SET status = 'active', activated_at = now(), revoked_at = NULL,
      activation_consent_seq = COALESCE((SELECT max(r.evidence_seq) FROM public.consent_records r WHERE r.learner_user_id = guardian_learner_links.learner_user_id), 0)
  WHERE id = v_link.id;
  PERFORM private.age_audit(v_uid, 'guardian', 'guardian_link_activated',
    'guardian_learner_link', v_link.id,
    jsonb_build_object('learner_user_id', v_link.learner_user_id));
  RETURN jsonb_build_object('ok', true, 'link_id', v_link.id, 'status', 'active');
END;
$$;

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
  SET status = 'active', activated_at = now(), revoked_at = NULL,
      activation_consent_seq = COALESCE((SELECT max(r.evidence_seq) FROM public.consent_records r WHERE r.learner_user_id = guardian_learner_links.learner_user_id), 0)
  WHERE id = v_link.id;
  PERFORM private.age_audit(v_uid, 'learner', 'guardian_link_accepted',
    'guardian_learner_link', v_link.id,
    jsonb_build_object('guardian_user_id', v_link.guardian_user_id));
  RETURN jsonb_build_object('ok', true, 'link_id', v_link.id, 'status', 'active');
END;
$$;
