import type { SupabaseClient } from '@supabase/supabase-js'

/**
 * Age/consent registration service (spec 008, T060; spec G2/G21).
 *
 * RPC-only: every operation goes through the SECURITY DEFINER functions in
 * migrations 0028/0031/0032, which derive the actor from auth.uid() and
 * enforce age-band, guardian-link, and consent rules server-side. Date of
 * birth is sent once to registration_register_demographics and is never
 * returned by any RPC; this module only maps the jsonb envelopes
 * ({ ok: true, ... } / { ok: false, error_code }) to typed results.
 *
 * Known app-layer gaps (surfaced honestly in the UI, not hidden here):
 * - No email-lookup RPC exists, so a guardian links with the learner's user
 *   ID plus the learner-issued link code (both shown on the learner's page).
 * - No RPC creates the under-15 Auth account; the child account must already
 *   exist with the guardian plus-address alias as its confirmed email before
 *   guardian_activate_link can succeed.
 */

export type AgeBand = 'under_4' | 'age_4_14' | 'age_15_17' | 'adult'

export type GuardianLinkStatus = 'pending' | 'active' | 'revoked'

export interface AgeStatus {
  demographicsRegistered: boolean
  ageBand: AgeBand | null
  requiresGuardian: boolean
  canConsentSelf: boolean
  canPaySelf: boolean
  isAdult: boolean
  publisherAgeEligible: boolean
  consentActive: boolean
  consentTermsVersion: string | null
  hasActiveGuardian: boolean
  guardianUserId: string | null
}

export interface DemographicsRegistration {
  alreadyRegistered: boolean
  ageBand: AgeBand
  requiresGuardian: boolean
  canConsentSelf: boolean
  canPaySelf: boolean
  isAdult: boolean
  publisherAgeEligible: boolean
}

export interface GuardianLinkCode {
  linkCode: string
  expiresAt: string
}

export interface GuardianLinkResult {
  linkId: string
  status: GuardianLinkStatus
}

export interface GuardianLearner {
  linkId: string
  learnerUserId: string
  status: GuardianLinkStatus
  relationshipType: string
  /** Null while the link is pending/revoked (0031 hides band and alias). */
  learnerAgeBand: AgeBand | null
  loginAlias: string | null
  consentActive: boolean
  createdAt: string | null
  activatedAt: string | null
}

export interface MyGuardian {
  linkId: string
  guardianUserId: string
  status: GuardianLinkStatus
  relationshipType: string
  createdAt: string | null
  activatedAt: string | null
}

export interface ConsentStatus {
  learnerAgeBand: AgeBand | null
  consentActive: boolean
  currentTermsVersion: string | null
  latestRecordType: 'grant' | 'withdraw' | null
  latestTermsVersion: string | null
  latestConsentedAt: string | null
  latestActorIsGuardian: boolean
}

export interface PaymentEligibility {
  eligible: boolean
  reason: string | null
  learnerAgeBand: AgeBand | null
  consentActive: boolean
  payerRole: 'learner' | 'guardian' | null
}

export class AgeConsentError extends Error {
  readonly code: string

  constructor(code: string) {
    super(code)
    this.name = 'AgeConsentError'
    this.code = code
  }
}

const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

/** Client-side shape check so a mistyped learner ID fails locally, not as a PostgREST type error. */
export function isUuid(value: string): boolean {
  return UUID_PATTERN.test(value.trim())
}

export type AgeConsentState =
  | 'needs_demographics'
  | 'adult_done'
  | 'teen_needs_consent'
  | 'teen_ready'
  | 'child_needs_guardian'
  | 'child_needs_consent'
  | 'child_ready'

/** Derive the headline registration state from the age-status envelope flags. */
export function deriveAgeConsentState(
  status: Pick<AgeStatus, 'demographicsRegistered' | 'ageBand' | 'consentActive' | 'hasActiveGuardian'> | null,
): AgeConsentState {
  if (!status || !status.demographicsRegistered || !status.ageBand) return 'needs_demographics'
  if (status.ageBand === 'adult') return 'adult_done'
  if (status.ageBand === 'age_15_17') {
    return status.consentActive ? 'teen_ready' : 'teen_needs_consent'
  }
  // age_4_14 (under_4 is never stored, so it cannot appear here)
  if (!status.hasActiveGuardian) return 'child_needs_guardian'
  return status.consentActive ? 'child_ready' : 'child_needs_consent'
}

/**
 * True when a previous grant exists but no longer counts because the terms
 * version rotated (or the granting guardian link was revoked/re-linked):
 * the learner needs a fresh grant under the current version.
 */
export function consentNeedsReconsent(status: ConsentStatus | null): boolean {
  if (!status || status.consentActive) return false
  return status.latestRecordType === 'grant'
}

// ---------------------------------------------------------------------------
// RPC envelope handling
// ---------------------------------------------------------------------------

type RpcEnvelope = Record<string, unknown> & { ok?: unknown; error_code?: unknown }

async function callRpc(
  client: SupabaseClient,
  name: string,
  params?: Record<string, unknown>,
): Promise<RpcEnvelope> {
  const { data, error } = await client.rpc(name, params)
  const envelope = (data ?? null) as RpcEnvelope | null
  if (error || !envelope || envelope.ok !== true) {
    const code = typeof envelope?.error_code === 'string' ? envelope.error_code : 'unknown_error'
    throw new AgeConsentError(code)
  }
  return envelope
}

function str(value: unknown): string {
  return typeof value === 'string' ? value : ''
}

function strOrNull(value: unknown): string | null {
  return typeof value === 'string' && value !== '' ? value : null
}

function ageBandOrNull(value: unknown): AgeBand | null {
  return value === 'under_4' || value === 'age_4_14' || value === 'age_15_17' || value === 'adult'
    ? value
    : null
}

function linkStatus(value: unknown): GuardianLinkStatus {
  return value === 'active' || value === 'revoked' ? value : 'pending'
}

function mapAgeFlags(envelope: RpcEnvelope) {
  return {
    ageBand: ageBandOrNull(envelope.age_band),
    requiresGuardian: envelope.requires_guardian === true,
    canConsentSelf: envelope.can_consent_self === true,
    canPaySelf: envelope.can_pay_self === true,
    isAdult: envelope.is_adult === true,
    publisherAgeEligible: envelope.publisher_age_eligible === true,
  }
}

// ---------------------------------------------------------------------------
// Demographics / age status
// ---------------------------------------------------------------------------

export async function getAgeStatus(client: SupabaseClient): Promise<AgeStatus> {
  const envelope = await callRpc(client, 'registration_age_status')
  return {
    demographicsRegistered: envelope.demographics_registered === true,
    ...mapAgeFlags(envelope),
    consentActive: envelope.consent_active === true,
    consentTermsVersion: strOrNull(envelope.consent_terms_version),
    hasActiveGuardian: envelope.has_active_guardian === true,
    guardianUserId: strOrNull(envelope.guardian_user_id),
  }
}

/**
 * One-time, immutable DOB registration. Under-4 is denied server-side and
 * nothing is stored; re-registering the same DOB is idempotent, a different
 * DOB is denied (demographics_already_registered).
 */
export async function registerDemographics(
  client: SupabaseClient,
  dateOfBirth: string,
): Promise<DemographicsRegistration> {
  const dob = dateOfBirth.trim()
  if (!/^\d{4}-\d{2}-\d{2}$/.test(dob)) {
    throw new AgeConsentError('invalid_date_of_birth')
  }
  const envelope = await callRpc(client, 'registration_register_demographics', {
    p_date_of_birth: dob,
  })
  const flags = mapAgeFlags(envelope)
  return {
    alreadyRegistered: envelope.already_registered === true,
    ...flags,
    // The RPC only succeeds for age >= 4, so a band is always present.
    ageBand: flags.ageBand ?? 'adult',
  }
}

// ---------------------------------------------------------------------------
// Guardian linking (learner side)
// ---------------------------------------------------------------------------

/** Issue a single-use link code (30-minute expiry; reissuing invalidates the previous code). */
export async function issueGuardianLinkCode(client: SupabaseClient): Promise<GuardianLinkCode> {
  const envelope = await callRpc(client, 'learner_issue_guardian_link_code')
  return {
    linkCode: str(envelope.link_code),
    expiresAt: str(envelope.expires_at),
  }
}

export async function listMyGuardians(client: SupabaseClient): Promise<MyGuardian[]> {
  const envelope = await callRpc(client, 'learner_guardian_status')
  const guardians = Array.isArray(envelope.guardians) ? envelope.guardians : []
  return guardians.map((raw) => {
    const row = raw as Record<string, unknown>
    return {
      linkId: str(row.link_id),
      guardianUserId: str(row.guardian_user_id),
      status: linkStatus(row.status),
      relationshipType: str(row.relationship_type),
      createdAt: strOrNull(row.created_at),
      activatedAt: strOrNull(row.activated_at),
    }
  })
}

/** Ages 15–17 only: accept a pending guardian link from the learner account. */
export async function acceptGuardianLink(
  client: SupabaseClient,
  linkId: string,
): Promise<GuardianLinkResult> {
  const envelope = await callRpc(client, 'learner_accept_guardian_link', { p_link_id: linkId })
  return { linkId: str(envelope.link_id), status: linkStatus(envelope.status) }
}

/** Guardian may always revoke; the learner may revoke only from age 15. */
export async function revokeGuardianLink(
  client: SupabaseClient,
  linkId: string,
): Promise<GuardianLinkResult> {
  const envelope = await callRpc(client, 'guardian_link_revoke', { p_link_id: linkId })
  return { linkId: str(envelope.link_id), status: linkStatus(envelope.status) }
}

// ---------------------------------------------------------------------------
// Guardian linking (guardian side)
// ---------------------------------------------------------------------------

export async function createGuardianLink(
  client: SupabaseClient,
  input: { learnerUserId: string; relationshipType: string; linkCode: string },
): Promise<GuardianLinkResult> {
  const learnerUserId = input.learnerUserId.trim()
  if (!isUuid(learnerUserId)) {
    throw new AgeConsentError('invalid_learner_id')
  }
  const envelope = await callRpc(client, 'guardian_create_link', {
    p_learner_user_id: learnerUserId,
    p_relationship_type: input.relationshipType.trim(),
    p_link_code: input.linkCode.trim(),
  })
  return { linkId: str(envelope.link_id), status: linkStatus(envelope.status) }
}

export async function listGuardianLearners(client: SupabaseClient): Promise<GuardianLearner[]> {
  const envelope = await callRpc(client, 'guardian_list_learners')
  const learners = Array.isArray(envelope.learners) ? envelope.learners : []
  return learners.map((raw) => {
    const row = raw as Record<string, unknown>
    return {
      linkId: str(row.link_id),
      learnerUserId: str(row.learner_user_id),
      status: linkStatus(row.status),
      relationshipType: str(row.relationship_type),
      learnerAgeBand: ageBandOrNull(row.learner_age_band),
      loginAlias: strOrNull(row.login_alias),
      consentActive: row.consent_active === true,
      createdAt: strOrNull(row.created_at),
      activatedAt: strOrNull(row.activated_at),
    }
  })
}

/**
 * Derive/store the G2 plus-address alias (guardian email + child tag) on a
 * pending under-15 link. The returned alias must be the child account's
 * confirmed Auth email before activation.
 */
export async function setGuardianLoginAlias(
  client: SupabaseClient,
  linkId: string,
  childTag: string,
): Promise<{ linkId: string; loginAlias: string }> {
  const envelope = await callRpc(client, 'guardian_set_login_alias', {
    p_link_id: linkId,
    p_child_tag: childTag.trim().toLowerCase(),
  })
  return { linkId: str(envelope.link_id), loginAlias: str(envelope.login_alias) }
}

export async function activateGuardianLink(
  client: SupabaseClient,
  linkId: string,
): Promise<GuardianLinkResult> {
  const envelope = await callRpc(client, 'guardian_activate_link', { p_link_id: linkId })
  return { linkId: str(envelope.link_id), status: linkStatus(envelope.status) }
}

// ---------------------------------------------------------------------------
// Consent
// ---------------------------------------------------------------------------

export async function getConsentStatus(
  client: SupabaseClient,
  learnerUserId: string,
): Promise<ConsentStatus> {
  const envelope = await callRpc(client, 'consent_status', { p_learner_user_id: learnerUserId })
  return {
    learnerAgeBand: ageBandOrNull(envelope.learner_age_band),
    consentActive: envelope.consent_active === true,
    currentTermsVersion: strOrNull(envelope.current_terms_version),
    latestRecordType:
      envelope.latest_record_type === 'grant' || envelope.latest_record_type === 'withdraw'
        ? envelope.latest_record_type
        : null,
    latestTermsVersion: strOrNull(envelope.latest_terms_version),
    latestConsentedAt: strOrNull(envelope.latest_consented_at),
    latestActorIsGuardian: envelope.latest_actor_is_guardian === true,
  }
}

export async function grantConsent(
  client: SupabaseClient,
  learnerUserId: string,
  termsVersion: string,
): Promise<{ consentActive: boolean; termsVersion: string }> {
  const envelope = await callRpc(client, 'consent_grant', {
    p_learner_user_id: learnerUserId,
    p_terms_version: termsVersion,
  })
  return {
    consentActive: envelope.consent_active === true,
    termsVersion: str(envelope.terms_version),
  }
}

export async function withdrawConsent(
  client: SupabaseClient,
  learnerUserId: string,
  termsVersion: string,
): Promise<{ consentActive: boolean; termsVersion: string }> {
  const envelope = await callRpc(client, 'consent_withdraw', {
    p_learner_user_id: learnerUserId,
    p_terms_version: termsVersion,
  })
  return {
    consentActive: envelope.consent_active === true,
    termsVersion: str(envelope.terms_version),
  }
}

// ---------------------------------------------------------------------------
// Payment eligibility (flags only; checkout itself is Phase 3a)
// ---------------------------------------------------------------------------

export async function getPaymentEligibility(
  client: SupabaseClient,
  learnerUserId: string,
): Promise<PaymentEligibility> {
  const envelope = await callRpc(client, 'payment_eligibility', {
    p_learner_user_id: learnerUserId,
  })
  return {
    eligible: envelope.eligible === true,
    reason: strOrNull(envelope.reason),
    learnerAgeBand: ageBandOrNull(envelope.learner_age_band),
    consentActive: envelope.consent_active === true,
    payerRole:
      envelope.payer_role === 'learner' || envelope.payer_role === 'guardian'
        ? envelope.payer_role
        : null,
  }
}
