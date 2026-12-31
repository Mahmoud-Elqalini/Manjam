import { describe, expect, it } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'
import {
  AgeConsentError,
  acceptGuardianLink,
  activateGuardianLink,
  consentNeedsReconsent,
  createGuardianLink,
  deriveAgeConsentState,
  getAgeStatus,
  getConsentStatus,
  getPaymentEligibility,
  grantConsent,
  isUuid,
  issueGuardianLinkCode,
  listGuardianLearners,
  listMyGuardians,
  registerDemographics,
  revokeGuardianLink,
  setGuardianLoginAlias,
  withdrawConsent,
  type ConsentStatus,
} from '../../../src/lib/services/age-consent-service'

type RpcResult = { data: unknown; error: { message: string } | null }

function fakeClient(responses: Record<string, RpcResult> = {}) {
  const calls: Array<{ name: string; params: unknown }> = []
  const client = {
    rpc: async (name: string, params?: unknown): Promise<RpcResult> => {
      calls.push({ name, params })
      return responses[name] ?? { data: { ok: true }, error: null }
    },
  } as unknown as SupabaseClient
  return { client, calls }
}

const learnerId = '11111111-2222-4333-8444-555555555555'
const linkId = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee'

describe('age/consent service (T060)', () => {
  it('maps registration_age_status flags and never exposes a date of birth', async () => {
    const { client, calls } = fakeClient({
      registration_age_status: {
        data: {
          ok: true,
          demographics_registered: true,
          age_band: 'age_15_17',
          requires_guardian: false,
          can_consent_self: true,
          can_pay_self: true,
          is_adult: false,
          publisher_age_eligible: false,
          consent_active: false,
          consent_terms_version: 'placeholder-v1',
          has_active_guardian: false,
          guardian_user_id: null,
        },
        error: null,
      },
    })
    const status = await getAgeStatus(client)
    expect(calls).toEqual([{ name: 'registration_age_status', params: undefined }])
    expect(status).toMatchObject({
      demographicsRegistered: true,
      ageBand: 'age_15_17',
      canConsentSelf: true,
      isAdult: false,
      consentTermsVersion: 'placeholder-v1',
      guardianUserId: null,
    })
    expect(status).not.toHaveProperty('dateOfBirth')
  })

  it('reports unregistered demographics with a null age band', async () => {
    const { client } = fakeClient({
      registration_age_status: {
        data: {
          ok: true,
          demographics_registered: false,
          consent_active: false,
          consent_terms_version: 'placeholder-v1',
          has_active_guardian: false,
          guardian_user_id: null,
        },
        error: null,
      },
    })
    await expect(getAgeStatus(client)).resolves.toMatchObject({
      demographicsRegistered: false,
      ageBand: null,
      isAdult: false,
    })
  })

  it('registers demographics with the exact RPC parameter name', async () => {
    const { client, calls } = fakeClient({
      registration_register_demographics: {
        data: {
          ok: true,
          already_registered: false,
          age_band: 'adult',
          requires_guardian: false,
          can_consent_self: true,
          can_pay_self: true,
          is_adult: true,
          publisher_age_eligible: true,
        },
        error: null,
      },
    })
    await expect(registerDemographics(client, '2000-01-01')).resolves.toMatchObject({
      alreadyRegistered: false,
      ageBand: 'adult',
      isAdult: true,
    })
    expect(calls).toEqual([
      { name: 'registration_register_demographics', params: { p_date_of_birth: '2000-01-01' } },
    ])
  })

  it('rejects a malformed date of birth locally without calling the RPC', async () => {
    const { client, calls } = fakeClient()
    await expect(registerDemographics(client, '01/01/2000')).rejects.toMatchObject({
      code: 'invalid_date_of_birth',
    })
    expect(calls).toEqual([])
  })

  it('surfaces the under-4 denial envelope as a typed error code', async () => {
    const { client } = fakeClient({
      registration_register_demographics: {
        data: { ok: false, error_code: 'registration_age_below_minimum', age_band: 'under_4' },
        error: null,
      },
    })
    const failure = await registerDemographics(client, '2024-01-01').catch((error: unknown) => error)
    expect(failure).toBeInstanceOf(AgeConsentError)
    expect(failure).toMatchObject({ code: 'registration_age_below_minimum' })
  })

  it('issues a guardian link code and returns its expiry', async () => {
    const { client, calls } = fakeClient({
      learner_issue_guardian_link_code: {
        data: { ok: true, link_code: 'ABC123', expires_at: '2026-12-31T00:30:00Z' },
        error: null,
      },
    })
    await expect(issueGuardianLinkCode(client)).resolves.toEqual({
      linkCode: 'ABC123',
      expiresAt: '2026-12-31T00:30:00Z',
    })
    expect(calls).toEqual([{ name: 'learner_issue_guardian_link_code', params: undefined }])
  })

  it('creates a guardian link with learner, relationship, and code parameters', async () => {
    const { client, calls } = fakeClient({
      guardian_create_link: { data: { ok: true, link_id: linkId, status: 'pending' }, error: null },
    })
    await expect(
      createGuardianLink(client, {
        learnerUserId: ` ${learnerId} `,
        relationshipType: ' mother ',
        linkCode: ' ABC123 ',
      }),
    ).resolves.toEqual({ linkId, status: 'pending' })
    expect(calls).toEqual([
      {
        name: 'guardian_create_link',
        params: {
          p_learner_user_id: learnerId,
          p_relationship_type: 'mother',
          p_link_code: 'ABC123',
        },
      },
    ])
  })

  it('rejects a non-UUID learner ID locally (no email lookup exists)', async () => {
    const { client, calls } = fakeClient()
    await expect(
      createGuardianLink(client, {
        learnerUserId: 'child@example.test',
        relationshipType: 'mother',
        linkCode: 'ABC123',
      }),
    ).rejects.toMatchObject({ code: 'invalid_learner_id' })
    expect(calls).toEqual([])
    expect(isUuid(learnerId)).toBe(true)
    expect(isUuid('child@example.test')).toBe(false)
  })

  it('maps guardian learners, keeping pending band/alias null', async () => {
    const { client } = fakeClient({
      guardian_list_learners: {
        data: {
          ok: true,
          learners: [
            {
              link_id: linkId,
              learner_user_id: learnerId,
              status: 'pending',
              relationship_type: 'father',
              learner_age_band: null,
              login_alias: null,
              consent_active: false,
              created_at: '2026-12-30T00:00:00Z',
              activated_at: null,
            },
            {
              link_id: 'bbbbbbbb-cccc-4ddd-8eee-ffffffffffff',
              learner_user_id: '22222222-3333-4444-8555-666666666666',
              status: 'active',
              relationship_type: 'mother',
              learner_age_band: 'age_4_14',
              login_alias: 'guardian+child@example.test',
              consent_active: true,
              created_at: '2026-12-29T00:00:00Z',
              activated_at: '2026-12-29T01:00:00Z',
            },
          ],
        },
        error: null,
      },
    })
    const learners = await listGuardianLearners(client)
    expect(learners[0]).toMatchObject({ status: 'pending', learnerAgeBand: null, loginAlias: null })
    expect(learners[1]).toMatchObject({
      status: 'active',
      learnerAgeBand: 'age_4_14',
      loginAlias: 'guardian+child@example.test',
      consentActive: true,
    })
  })

  it('maps my guardians and link transitions', async () => {
    const { client, calls } = fakeClient({
      learner_guardian_status: {
        data: {
          ok: true,
          guardians: [
            {
              link_id: linkId,
              guardian_user_id: '33333333-4444-4555-8666-777777777777',
              status: 'pending',
              relationship_type: 'mother',
              created_at: '2026-12-30T00:00:00Z',
              activated_at: null,
            },
          ],
        },
        error: null,
      },
      learner_accept_guardian_link: {
        data: { ok: true, link_id: linkId, status: 'active' },
        error: null,
      },
      guardian_link_revoke: {
        data: { ok: true, link_id: linkId, status: 'revoked' },
        error: null,
      },
      guardian_activate_link: {
        data: { ok: true, link_id: linkId, status: 'active' },
        error: null,
      },
    })
    await expect(listMyGuardians(client)).resolves.toMatchObject([
      { linkId, status: 'pending', relationshipType: 'mother' },
    ])
    await expect(acceptGuardianLink(client, linkId)).resolves.toEqual({ linkId, status: 'active' })
    await expect(activateGuardianLink(client, linkId)).resolves.toEqual({ linkId, status: 'active' })
    await expect(revokeGuardianLink(client, linkId)).resolves.toEqual({ linkId, status: 'revoked' })
    expect(calls.map((call) => call.name)).toEqual([
      'learner_guardian_status',
      'learner_accept_guardian_link',
      'guardian_activate_link',
      'guardian_link_revoke',
    ])
    expect(calls[1].params).toEqual({ p_link_id: linkId })
  })

  it('sets the login alias with a normalized child tag', async () => {
    const { client, calls } = fakeClient({
      guardian_set_login_alias: {
        data: { ok: true, link_id: linkId, login_alias: 'guardian+child-1@example.test' },
        error: null,
      },
    })
    await expect(setGuardianLoginAlias(client, linkId, ' Child-1 ')).resolves.toEqual({
      linkId,
      loginAlias: 'guardian+child-1@example.test',
    })
    expect(calls).toEqual([
      {
        name: 'guardian_set_login_alias',
        params: { p_link_id: linkId, p_child_tag: 'child-1' },
      },
    ])
  })

  it('maps consent status, grant, and withdraw with the terms version', async () => {
    const { client, calls } = fakeClient({
      consent_status: {
        data: {
          ok: true,
          learner_age_band: 'age_15_17',
          consent_active: false,
          current_terms_version: 'placeholder-v2',
          latest_record_type: 'grant',
          latest_terms_version: 'placeholder-v1',
          latest_consented_at: '2026-12-01T00:00:00Z',
          latest_actor_is_guardian: false,
        },
        error: null,
      },
      consent_grant: {
        data: { ok: true, consent_active: true, terms_version: 'placeholder-v2' },
        error: null,
      },
      consent_withdraw: {
        data: { ok: true, consent_active: false, terms_version: 'placeholder-v2' },
        error: null,
      },
    })
    const status = await getConsentStatus(client, learnerId)
    expect(status).toMatchObject({
      consentActive: false,
      currentTermsVersion: 'placeholder-v2',
      latestRecordType: 'grant',
      latestTermsVersion: 'placeholder-v1',
    })
    expect(consentNeedsReconsent(status)).toBe(true)
    await expect(grantConsent(client, learnerId, 'placeholder-v2')).resolves.toEqual({
      consentActive: true,
      termsVersion: 'placeholder-v2',
    })
    await expect(withdrawConsent(client, learnerId, 'placeholder-v2')).resolves.toEqual({
      consentActive: false,
      termsVersion: 'placeholder-v2',
    })
    expect(calls[1]).toEqual({
      name: 'consent_grant',
      params: { p_learner_user_id: learnerId, p_terms_version: 'placeholder-v2' },
    })
    expect(calls[2].name).toBe('consent_withdraw')
  })

  it('maps payment eligibility flags and reason', async () => {
    const { client } = fakeClient({
      payment_eligibility: {
        data: {
          ok: true,
          eligible: false,
          reason: 'guardian_payer_required',
          learner_age_band: 'age_4_14',
          consent_active: true,
          payer_role: null,
        },
        error: null,
      },
    })
    await expect(getPaymentEligibility(client, learnerId)).resolves.toEqual({
      eligible: false,
      reason: 'guardian_payer_required',
      learnerAgeBand: 'age_4_14',
      consentActive: true,
      payerRole: null,
    })
  })

  it('turns transport errors and missing envelopes into unknown_error', async () => {
    const { client } = fakeClient({
      registration_age_status: { data: null, error: { message: 'network' } },
    })
    await expect(getAgeStatus(client)).rejects.toMatchObject({ code: 'unknown_error' })
  })

  it('derives headline states for each age band', () => {
    const base = { demographicsRegistered: true, consentActive: false, hasActiveGuardian: false }
    expect(deriveAgeConsentState(null)).toBe('needs_demographics')
    expect(
      deriveAgeConsentState({ ...base, demographicsRegistered: false, ageBand: null }),
    ).toBe('needs_demographics')
    expect(deriveAgeConsentState({ ...base, ageBand: 'adult' })).toBe('adult_done')
    expect(deriveAgeConsentState({ ...base, ageBand: 'age_15_17' })).toBe('teen_needs_consent')
    expect(
      deriveAgeConsentState({ ...base, ageBand: 'age_15_17', consentActive: true }),
    ).toBe('teen_ready')
    expect(deriveAgeConsentState({ ...base, ageBand: 'age_4_14' })).toBe('child_needs_guardian')
    expect(
      deriveAgeConsentState({ ...base, ageBand: 'age_4_14', hasActiveGuardian: true }),
    ).toBe('child_needs_consent')
    expect(
      deriveAgeConsentState({
        ...base,
        ageBand: 'age_4_14',
        hasActiveGuardian: true,
        consentActive: true,
      }),
    ).toBe('child_ready')
  })

  it('flags re-consent only for a stale grant, not for none/withdrawn/active', () => {
    const consent = (overrides: Partial<ConsentStatus>): ConsentStatus => ({
      learnerAgeBand: 'age_15_17',
      consentActive: false,
      currentTermsVersion: 'placeholder-v2',
      latestRecordType: null,
      latestTermsVersion: null,
      latestConsentedAt: null,
      latestActorIsGuardian: false,
      ...overrides,
    })
    expect(consentNeedsReconsent(null)).toBe(false)
    expect(consentNeedsReconsent(consent({}))).toBe(false)
    expect(consentNeedsReconsent(consent({ latestRecordType: 'withdraw' }))).toBe(false)
    expect(
      consentNeedsReconsent(consent({ latestRecordType: 'grant', consentActive: true })),
    ).toBe(false)
    expect(consentNeedsReconsent(consent({ latestRecordType: 'grant' }))).toBe(true)
  })
})
