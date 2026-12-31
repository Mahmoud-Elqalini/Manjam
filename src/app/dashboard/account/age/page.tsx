'use client'

import Link from 'next/link'
import { useRouter } from 'next/navigation'
import { useCallback, useEffect, useState, type FormEvent } from 'react'
import { CalendarDays, Copy, FileCheck2, KeyRound, ShieldCheck, Users } from 'lucide-react'
import { useTranslation } from '@/lib/i18n/use-translation'
import { Button } from '@/components/ui/button'
import { Card } from '@/components/ui/card'
import { FormField } from '@/components/ui/form-field'
import { WorkspaceLayout } from '@/components/shared/WorkspaceLayout'
import { createClient } from '@/lib/supabase/client'
import {
  acceptGuardianLink,
  activateGuardianLink,
  consentNeedsReconsent,
  createGuardianLink,
  deriveAgeConsentState,
  getAgeStatus,
  getConsentStatus,
  getPaymentEligibility,
  grantConsent,
  issueGuardianLinkCode,
  listGuardianLearners,
  listMyGuardians,
  registerDemographics,
  revokeGuardianLink,
  setGuardianLoginAlias,
  withdrawConsent,
  type AgeStatus,
  type ConsentStatus,
  type GuardianLearner,
  type MyGuardian,
  type PaymentEligibility,
} from '@/lib/services/age-consent-service'
import {
  AgeBandBadge,
  AgeNotice,
  AgeStateChip,
  GuardianLinkStatusBadge,
  ageConsentErrorMessage,
  formatAgeDateTime,
} from '@/components/courses/age-consent-ui'

type Section = 'status' | 'consent' | 'learnerLink' | 'guardian'
type SectionMessage = { error: string; notice: string }

const EMPTY_MESSAGE: SectionMessage = { error: '', notice: '' }
const PAYMENT_REASONS = new Set([
  'guardian_payer_required',
  'consent_required',
  'guardian_not_verified_adult',
])

function todayInputValue(): string {
  const now = new Date()
  const month = String(now.getMonth() + 1).padStart(2, '0')
  const day = String(now.getDate()).padStart(2, '0')
  return `${now.getFullYear()}-${month}-${day}`
}

export default function AgeConsentPage() {
  const router = useRouter()
  const { t, language } = useTranslation()
  const [userId, setUserId] = useState('')
  const [ageStatus, setAgeStatus] = useState<AgeStatus | null>(null)
  const [consentStatus, setConsentStatus] = useState<ConsentStatus | null>(null)
  const [payment, setPayment] = useState<PaymentEligibility | null>(null)
  const [myGuardians, setMyGuardians] = useState<MyGuardian[]>([])
  const [learners, setLearners] = useState<GuardianLearner[]>([])
  const [learnerConsent, setLearnerConsent] = useState<Record<string, ConsentStatus>>({})
  const [loading, setLoading] = useState(true)
  const [loadError, setLoadError] = useState('')
  const [busy, setBusy] = useState<string | null>(null)
  const [messages, setMessages] = useState<Record<Section, SectionMessage>>({
    status: EMPTY_MESSAGE,
    consent: EMPTY_MESSAGE,
    learnerLink: EMPTY_MESSAGE,
    guardian: EMPTY_MESSAGE,
  })
  const [dob, setDob] = useState('')
  const [issuedCode, setIssuedCode] = useState<{ code: string; expiresAt: string } | null>(null)
  const [guardianForm, setGuardianForm] = useState({ learnerId: '', relationship: '', code: '' })
  const [childTags, setChildTags] = useState<Record<string, string>>({})
  const [aliasResults, setAliasResults] = useState<Record<string, string>>({})
  const [acceptedTerms, setAcceptedTerms] = useState(false)
  const [guardianAccepted, setGuardianAccepted] = useState<Record<string, boolean>>({})

  const loadData = useCallback(async () => {
    const supabase = createClient()
    const {
      data: { user },
    } = await supabase.auth.getUser()
    if (!user) {
      router.replace('/login')
      return false
    }
    setUserId(user.id)
    const [age, guardians, guarded, consent, eligibility] = await Promise.all([
      getAgeStatus(supabase),
      listMyGuardians(supabase),
      listGuardianLearners(supabase),
      getConsentStatus(supabase, user.id).catch(() => null),
      getPaymentEligibility(supabase, user.id).catch(() => null),
    ])
    setAgeStatus(age)
    setMyGuardians(guardians)
    setLearners(guarded)
    setConsentStatus(consent)
    setPayment(eligibility)
    // Consent detail is authorized only for active guardian links.
    const active = guarded.filter((learner) => learner.status === 'active')
    const statuses = await Promise.all(
      active.map(async (learner) => {
        const status = await getConsentStatus(supabase, learner.learnerUserId).catch(() => null)
        return [learner.linkId, status] as const
      }),
    )
    setLearnerConsent(
      Object.fromEntries(statuses.filter(([, status]) => status !== null)) as Record<
        string,
        ConsentStatus
      >,
    )
    return true
  }, [router])

  const load = useCallback(async () => {
    setLoading(true)
    setLoadError('')
    try {
      await loadData()
    } catch (error) {
      setLoadError(ageConsentErrorMessage(t, error))
    } finally {
      setLoading(false)
    }
  }, [loadData, t])

  useEffect(() => {
    void Promise.resolve().then(load)
  }, [load])

  function setMessage(section: Section, message: SectionMessage) {
    setMessages((previous) => ({ ...previous, [section]: message }))
  }

  async function run(
    section: Section,
    action: string,
    operation: () => Promise<string>,
  ): Promise<void> {
    setBusy(action)
    setMessage(section, EMPTY_MESSAGE)
    try {
      const notice = await operation()
      // Refresh real state after every mutation; a refresh failure does not
      // undo the action, so the success notice still shows.
      await loadData().catch(() => false)
      setMessage(section, { error: '', notice })
    } catch (error) {
      setMessage(section, { error: ageConsentErrorMessage(t, error), notice: '' })
    } finally {
      setBusy(null)
    }
  }

  async function copyText(section: Section, value: string) {
    try {
      await navigator.clipboard.writeText(value)
      setMessage(section, { error: '', notice: t('ageConsent.status.copied') })
    } catch {
      setMessage(section, { error: t('ageConsent.status.copyFailed'), notice: '' })
    }
  }

  const band = ageStatus?.ageBand ?? null
  const registered = ageStatus?.demographicsRegistered === true
  const isMinor = band === 'age_4_14' || band === 'age_15_17'
  const state = deriveAgeConsentState(ageStatus)
  const termsVersion = consentStatus?.currentTermsVersion ?? ageStatus?.consentTermsVersion ?? null

  async function handleRegisterDob(event: FormEvent) {
    event.preventDefault()
    if (!dob) return
    const shown = new Intl.DateTimeFormat(language === 'ar' ? 'ar-EG' : 'en-GB', {
      day: 'numeric', month: 'long', year: 'numeric', timeZone: 'UTC',
    }).format(new Date(`${dob}T00:00:00Z`))
    if (!window.confirm(t('ageConsent.status.dobConfirm').replace('{date}', shown))) return
    await run('status', 'register-dob', async () => {
      await registerDemographics(createClient(), dob)
      setDob('')
      return t('ageConsent.status.registered')
    })
  }

  async function handleIssueCode() {
    await run('learnerLink', 'issue-code', async () => {
      const issued = await issueGuardianLinkCode(createClient())
      setIssuedCode({ code: issued.linkCode, expiresAt: issued.expiresAt })
      return t('ageConsent.learnerLink.codeIssued')
    })
  }

  async function handleCreateLink(event: FormEvent) {
    event.preventDefault()
    await run('guardian', 'create-link', async () => {
      await createGuardianLink(createClient(), {
        learnerUserId: guardianForm.learnerId,
        relationshipType: guardianForm.relationship,
        linkCode: guardianForm.code,
      })
      setGuardianForm({ learnerId: '', relationship: '', code: '' })
      return t('ageConsent.guardian.created')
    })
  }

  function sectionMessages(section: Section) {
    const message = messages[section]
    return (
      <>
        {message.notice && <AgeNotice tone="success">{message.notice}</AgeNotice>}
        {message.error && <AgeNotice tone="danger">{message.error}</AgeNotice>}
      </>
    )
  }

  function consentDetail(status: ConsentStatus | null) {
    if (!status) return null
    return (
      <div className="space-y-1 text-sm text-muted dark:text-muted">
        {status.currentTermsVersion && (
          <p>
            {t('ageConsent.consent.currentVersion').replace('{version}', status.currentTermsVersion)}
          </p>
        )}
        {status.latestRecordType && status.latestTermsVersion ? (
          <p>
            {t('ageConsent.consent.latestVersion')
              .replace('{type}', t(`ageConsent.consent.recordTypes.${status.latestRecordType}`))
              .replace('{version}', status.latestTermsVersion)}
            {' · '}
            {status.latestActorIsGuardian
              ? t('ageConsent.consent.byGuardian')
              : t('ageConsent.consent.byLearner')}
          </p>
        ) : (
          <p>{t('ageConsent.consent.none')}</p>
        )}
        {status.latestConsentedAt && (
          <p>
            {t('ageConsent.consent.latestAt').replace(
              '{date}',
              formatAgeDateTime(language, status.latestConsentedAt),
            )}
          </p>
        )}
      </div>
    )
  }

  return (
    <WorkspaceLayout active="dashboard" dashboardMode>
      <main className="mx-auto w-full max-w-4xl space-y-6 px-4 py-6 sm:px-6">
        <header className="space-y-2">
          <Link
            href="/dashboard/courses"
            className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-text hover:underline focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)]"
          >
            {t('ageConsent.backToCourses')}
          </Link>
          <h1 className="text-2xl font-bold text-text sm:text-3xl">{t('ageConsent.title')}</h1>
          <p className="text-sm text-muted dark:text-muted">{t('ageConsent.subtitle')}</p>
        </header>

        {loading ? (
          <Card className="p-8 text-center text-sm text-muted dark:text-muted">
            <p role="status">{t('common.loading')}</p>
          </Card>
        ) : loadError ? (
          <Card className="space-y-3 p-8 text-center">
            <p role="alert" className="text-sm text-danger-text">
              {loadError}
            </p>
            <Button type="button" variant="secondary" className="min-h-11" onClick={() => void load()}>
              {t('common.retry')}
            </Button>
          </Card>
        ) : (
          <>
            {/* ------------------------------------------------ status / DOB */}
            <Card className="min-w-0 space-y-4 p-5 sm:p-6">
              <div className="flex flex-wrap items-center gap-2">
                <CalendarDays
                  size={20}
                  strokeWidth={2}
                  aria-hidden="true"
                  className="text-primary-text"
                />
                <h2 className="text-lg font-semibold text-text">{t('ageConsent.status.title')}</h2>
                {registered && band && <AgeBandBadge band={band} t={t} />}
              </div>
              {sectionMessages('status')}

              {!registered ? (
                <>
                  <div className="space-y-1">
                    <h3 className="font-semibold text-text">
                      {t('ageConsent.status.notRegisteredTitle')}
                    </h3>
                    <p className="text-sm text-muted dark:text-muted">
                      {t('ageConsent.status.notRegisteredDescription')}
                    </p>
                  </div>
                  <AgeNotice tone="info">{t('ageConsent.status.dobPrivacy')}</AgeNotice>
                  <AgeNotice tone="warning">{t('ageConsent.status.dobImmutable')}</AgeNotice>
                  <form
                    className="space-y-4"
                    onSubmit={(event) => void handleRegisterDob(event)}
                  >
                    <FormField
                      id="age-dob"
                      type="date"
                      label={t('ageConsent.status.dobLabel')}
                      value={dob}
                      max={todayInputValue()}
                      onChange={(event) => setDob(event.target.value)}
                      required
                      disabled={busy !== null}
                    />
                    <Button
                      type="submit"
                      loading={busy === 'register-dob'}
                      disabled={!dob || busy !== null}
                      className="min-h-11"
                    >
                      {t('ageConsent.status.dobSubmit')}
                    </Button>
                  </form>
                </>
              ) : (
                <>
                  <p className="text-sm text-muted dark:text-muted">
                    {t('ageConsent.status.registered')}
                  </p>
                  <div className="flex flex-wrap gap-2">
                    {ageStatus?.requiresGuardian && (
                      <AgeStateChip
                        ok={ageStatus.hasActiveGuardian}
                        label={
                          ageStatus.hasActiveGuardian
                            ? t('ageConsent.status.guardianActive')
                            : t('ageConsent.status.guardianMissing')
                        }
                      />
                    )}
                    {isMinor && (
                      <AgeStateChip
                        ok={ageStatus?.consentActive === true}
                        label={
                          ageStatus?.consentActive
                            ? t('ageConsent.status.consentActive')
                            : t('ageConsent.status.consentInactive')
                        }
                      />
                    )}
                    {ageStatus?.canConsentSelf && band === 'age_15_17' && (
                      <AgeStateChip ok label={t('ageConsent.status.canConsentSelf')} />
                    )}
                    {ageStatus?.canPaySelf && band === 'age_15_17' && (
                      <AgeStateChip ok label={t('ageConsent.status.canPaySelf')} />
                    )}
                  </div>
                  <p className="text-sm text-muted dark:text-muted">
                    {state === 'adult_done'
                      ? t('ageConsent.status.adultDone')
                      : band === 'age_15_17'
                        ? t('ageConsent.status.teenHint')
                        : t('ageConsent.status.childHint')}
                  </p>
                  {payment &&
                    (payment.eligible ? (
                      <AgeNotice tone="success">{t('ageConsent.status.paymentEligible')}</AgeNotice>
                    ) : (
                      <AgeNotice tone="warning">
                        {t('ageConsent.status.paymentNotEligible').replace(
                          '{reason}',
                          t(
                            `ageConsent.status.paymentReasons.${
                              payment.reason && PAYMENT_REASONS.has(payment.reason)
                                ? payment.reason
                                : 'consent_required'
                            }`,
                          ),
                        )}
                      </AgeNotice>
                    ))}
                  {isMinor && userId && (
                    <div className="space-y-2">
                      <p className="text-sm font-medium text-text">
                        {t('ageConsent.status.yourUserId')}
                      </p>
                      <div className="flex flex-wrap items-center gap-2">
                        <code
                          dir="ltr"
                          className="min-w-0 flex-1 break-all rounded-md border border-border bg-surface-soft px-3 py-2 text-sm text-text"
                        >
                          {userId}
                        </code>
                        <Button
                          type="button"
                          variant="secondary"
                          className="min-h-11 shrink-0"
                          onClick={() => void copyText('status', userId)}
                        >
                          <Copy size={16} strokeWidth={2} aria-hidden="true" className="me-1.5" />
                          {t('ageConsent.status.copy')}
                        </Button>
                      </div>
                    </div>
                  )}
                </>
              )}
            </Card>

            {/* ------------------------------------------------------ consent */}
            {registered && (
              <Card className="min-w-0 space-y-4 p-5 sm:p-6">
                <div className="flex flex-wrap items-center gap-2">
                  <FileCheck2
                    size={20}
                    strokeWidth={2}
                    aria-hidden="true"
                    className="text-primary-text"
                  />
                  <h2 className="text-lg font-semibold text-text">{t('ageConsent.consent.title')}</h2>
                  {isMinor && (
                    <AgeStateChip
                      ok={consentStatus?.consentActive === true}
                      label={
                        consentStatus?.consentActive
                          ? t('ageConsent.status.consentActive')
                          : t('ageConsent.status.consentInactive')
                      }
                    />
                  )}
                </div>
                <p className="text-sm text-muted dark:text-muted">
                  {t('ageConsent.consent.description')}
                </p>
                {sectionMessages('consent')}
                {consentNeedsReconsent(consentStatus) && (
                  <AgeNotice tone="warning">{t('ageConsent.consent.reconsentNeeded')}</AgeNotice>
                )}
                {consentStatus?.latestRecordType === 'withdraw' && !consentStatus.consentActive && (
                  <AgeNotice tone="warning">{t('ageConsent.consent.withdrawn')}</AgeNotice>
                )}
                {consentStatus?.consentActive && (
                  <AgeNotice tone="success">{t('ageConsent.consent.active')}</AgeNotice>
                )}
                {consentDetail(consentStatus)}
                {band === 'age_4_14' ? (
                  <AgeNotice tone="info">{t('ageConsent.consent.guardianOnly')}</AgeNotice>
                ) : (
                  <>
                    {band === 'adult' && (
                      <p className="text-sm text-muted dark:text-muted">
                        {t('ageConsent.consent.adultNotRequired')}
                      </p>
                    )}
                    {band !== 'adult' && termsVersion && !consentStatus?.consentActive && (
                      <label className="flex min-h-11 cursor-pointer items-center gap-2 text-sm text-text">
                        <input
                          type="checkbox"
                          className="h-5 w-5 shrink-0 accent-[var(--color-primary-text)] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)]"
                          checked={acceptedTerms}
                          onChange={(event) => setAcceptedTerms(event.target.checked)}
                          disabled={busy !== null}
                        />
                        {t('ageConsent.consent.acceptTerms').replace('{version}', termsVersion)}
                      </label>
                    )}
                    <div className="flex flex-wrap gap-2">
                      {band !== 'adult' && !consentStatus?.consentActive && (
                        <Button
                          type="button"
                          loading={busy === 'grant-consent'}
                          disabled={!termsVersion || !acceptedTerms || busy !== null}
                          className="min-h-11"
                          onClick={() =>
                            void run('consent', 'grant-consent', async () => {
                              await grantConsent(createClient(), userId, termsVersion ?? '')
                              setAcceptedTerms(false)
                              return t('ageConsent.consent.granted')
                            })
                          }
                        >
                          {t('ageConsent.consent.grant')}
                        </Button>
                      )}
                      {consentStatus?.consentActive && (
                        <Button
                          type="button"
                          variant="danger"
                          loading={busy === 'withdraw-consent'}
                          disabled={!termsVersion || busy !== null}
                          className="min-h-11"
                          onClick={() => {
                            if (!window.confirm(t('ageConsent.consent.withdrawConfirm'))) return
                            void run('consent', 'withdraw-consent', async () => {
                              await withdrawConsent(createClient(), userId, termsVersion ?? '')
                              return t('ageConsent.consent.withdrawnDone')
                            })
                          }}
                        >
                          {t('ageConsent.consent.withdraw')}
                        </Button>
                      )}
                    </div>
                  </>
                )}
              </Card>
            )}

            {/* ------------------------------------------- learner: guardian */}
            {registered && isMinor && (
              <Card className="min-w-0 space-y-4 p-5 sm:p-6">
                <div className="flex flex-wrap items-center gap-2">
                  <KeyRound
                    size={20}
                    strokeWidth={2}
                    aria-hidden="true"
                    className="text-primary-text"
                  />
                  <h2 className="text-lg font-semibold text-text">
                    {t('ageConsent.learnerLink.title')}
                  </h2>
                </div>
                <p className="text-sm text-muted dark:text-muted">
                  {t('ageConsent.learnerLink.description')}
                </p>
                {sectionMessages('learnerLink')}
                {issuedCode && (
                  <div className="space-y-2">
                    <p className="text-sm font-medium text-text">
                      {t('ageConsent.learnerLink.codeLabel')}
                    </p>
                    <div className="flex flex-wrap items-center gap-2">
                      <code
                        dir="ltr"
                        className="min-w-0 flex-1 break-all rounded-md border border-border bg-primary-soft px-3 py-2 text-base font-semibold text-text"
                      >
                        {issuedCode.code}
                      </code>
                      <Button
                        type="button"
                        variant="secondary"
                        className="min-h-11 shrink-0"
                        onClick={() => void copyText('learnerLink', issuedCode.code)}
                      >
                        <Copy size={16} strokeWidth={2} aria-hidden="true" className="me-1.5" />
                        {t('ageConsent.status.copy')}
                      </Button>
                    </div>
                    <p className="text-sm text-muted dark:text-muted">
                      {t('ageConsent.learnerLink.codeExpiry').replace(
                        '{time}',
                        formatAgeDateTime(language, issuedCode.expiresAt),
                      )}
                    </p>
                  </div>
                )}
                <Button
                  type="button"
                  loading={busy === 'issue-code'}
                  disabled={busy !== null}
                  className="min-h-11"
                  onClick={() => void handleIssueCode()}
                >
                  {issuedCode
                    ? t('ageConsent.learnerLink.reissue')
                    : t('ageConsent.learnerLink.issue')}
                </Button>

                <div className="space-y-3">
                  <h3 className="font-semibold text-text">
                    {t('ageConsent.learnerLink.myGuardians')}
                  </h3>
                  {myGuardians.length === 0 ? (
                    <p className="text-sm text-muted dark:text-muted">
                      {t('ageConsent.learnerLink.empty')}
                    </p>
                  ) : (
                    <ul className="space-y-3">
                      {myGuardians.map((guardian) => (
                        <li
                          key={guardian.linkId}
                          className="space-y-3 rounded-md border border-border p-4"
                        >
                          <div className="flex flex-wrap items-center gap-2">
                            <GuardianLinkStatusBadge status={guardian.status} t={t} />
                            <span className="text-sm text-text">
                              {t('ageConsent.learnerLink.relationship').replace(
                                '{relationship}',
                                guardian.relationshipType,
                              )}
                            </span>
                          </div>
                          {guardian.status === 'pending' && band === 'age_15_17' && (
                            <>
                              <p className="text-sm text-muted dark:text-muted">
                                {t('ageConsent.learnerLink.teenAcceptHint')}
                              </p>
                              <Button
                                type="button"
                                loading={busy === `accept-${guardian.linkId}`}
                                disabled={busy !== null}
                                className="min-h-11"
                                onClick={() =>
                                  void run('learnerLink', `accept-${guardian.linkId}`, async () => {
                                    await acceptGuardianLink(createClient(), guardian.linkId)
                                    return t('ageConsent.learnerLink.accepted')
                                  })
                                }
                              >
                                {t('ageConsent.learnerLink.accept')}
                              </Button>
                            </>
                          )}
                          {guardian.status !== 'revoked' &&
                            (band === 'age_4_14' ? (
                              <p className="text-sm text-muted dark:text-muted">
                                {t('ageConsent.learnerLink.childCannotRevoke')}
                              </p>
                            ) : (
                              <div>
                                <Button
                                  type="button"
                                  variant="danger"
                                  loading={busy === `revoke-mine-${guardian.linkId}`}
                                  disabled={busy !== null}
                                  className="min-h-11"
                                  onClick={() => {
                                    if (!window.confirm(t('ageConsent.learnerLink.revokeConfirm')))
                                      return
                                    void run(
                                      'learnerLink',
                                      `revoke-mine-${guardian.linkId}`,
                                      async () => {
                                        await revokeGuardianLink(createClient(), guardian.linkId)
                                        return t('ageConsent.learnerLink.revoked')
                                      },
                                    )
                                  }}
                                >
                                  {t('ageConsent.learnerLink.revoke')}
                                </Button>
                              </div>
                            ))}
                        </li>
                      ))}
                    </ul>
                  )}
                </div>
              </Card>
            )}

            {/* ------------------------------------------- guardian: learners */}
            {registered && band === 'adult' && (
              <Card className="min-w-0 space-y-4 p-5 sm:p-6">
                <div className="flex flex-wrap items-center gap-2">
                  <Users size={20} strokeWidth={2} aria-hidden="true" className="text-primary-text" />
                  <h2 className="text-lg font-semibold text-text">{t('ageConsent.guardian.title')}</h2>
                </div>
                <p className="text-sm text-muted dark:text-muted">
                  {t('ageConsent.guardian.description')}
                </p>
                {sectionMessages('guardian')}
                <AgeNotice tone="info">{t('ageConsent.guardian.learnerIdHint')}</AgeNotice>

                <form className="space-y-4" onSubmit={(event) => void handleCreateLink(event)}>
                  <FormField
                    id="guardian-learner-id"
                    type="text"
                    dir="ltr"
                    autoComplete="off"
                    label={t('ageConsent.guardian.learnerIdLabel')}
                    value={guardianForm.learnerId}
                    onChange={(event) =>
                      setGuardianForm((form) => ({ ...form, learnerId: event.target.value }))
                    }
                    required
                    disabled={busy !== null}
                  />
                  <div className="grid gap-4 sm:grid-cols-2">
                    <FormField
                      id="guardian-relationship"
                      type="text"
                      label={t('ageConsent.guardian.relationshipLabel')}
                      placeholder={t('ageConsent.guardian.relationshipPlaceholder')}
                      value={guardianForm.relationship}
                      maxLength={60}
                      onChange={(event) =>
                        setGuardianForm((form) => ({ ...form, relationship: event.target.value }))
                      }
                      required
                      disabled={busy !== null}
                    />
                    <FormField
                      id="guardian-link-code"
                      type="text"
                      dir="ltr"
                      autoComplete="off"
                      label={t('ageConsent.guardian.codeLabel')}
                      value={guardianForm.code}
                      onChange={(event) =>
                        setGuardianForm((form) => ({ ...form, code: event.target.value }))
                      }
                      required
                      disabled={busy !== null}
                    />
                  </div>
                  <Button
                    type="submit"
                    loading={busy === 'create-link'}
                    disabled={busy !== null}
                    className="min-h-11"
                  >
                    {t('ageConsent.guardian.create')}
                  </Button>
                </form>

                <div className="space-y-3 rounded-md border border-border bg-surface-soft p-4">
                  <h3 className="flex items-center gap-2 font-semibold text-text">
                    <ShieldCheck
                      size={16}
                      strokeWidth={2}
                      aria-hidden="true"
                      className="text-primary-text"
                    />
                    {t('ageConsent.guardian.accountStepsTitle')}
                  </h3>
                  <ol className="space-y-2 text-sm text-muted dark:text-muted">
                    {(['step1', 'step2', 'step3', 'step4', 'step5'] as const).map((step) => (
                      <li key={step}>{t(`ageConsent.guardian.accountSteps.${step}`)}</li>
                    ))}
                  </ol>
                </div>

                <div className="space-y-3">
                  <h3 className="font-semibold text-text">
                    {t('ageConsent.guardian.learnersTitle')}
                  </h3>
                  {learners.length === 0 ? (
                    <p className="text-sm text-muted dark:text-muted">
                      {t('ageConsent.guardian.empty')}
                    </p>
                  ) : (
                    <ul className="space-y-3">
                      {learners.map((learner) => {
                        const consent = learnerConsent[learner.linkId] ?? null
                        const learnerTerms =
                          consent?.currentTermsVersion ?? ageStatus?.consentTermsVersion ?? null
                        const alias = aliasResults[learner.linkId] ?? learner.loginAlias
                        return (
                          <li
                            key={learner.linkId}
                            className="space-y-3 rounded-md border border-border p-4"
                          >
                            <div className="flex flex-wrap items-center gap-2">
                              <GuardianLinkStatusBadge status={learner.status} t={t} />
                              {learner.learnerAgeBand && (
                                <AgeBandBadge band={learner.learnerAgeBand} t={t} />
                              )}
                              <span className="text-sm text-text">
                                {t('ageConsent.learnerLink.relationship').replace(
                                  '{relationship}',
                                  learner.relationshipType,
                                )}
                              </span>
                              {learner.status === 'active' && (
                                <AgeStateChip
                                  ok={learner.consentActive}
                                  label={
                                    learner.consentActive
                                      ? t('ageConsent.status.consentActive')
                                      : t('ageConsent.status.consentInactive')
                                  }
                                />
                              )}
                            </div>
                            <p className="break-all text-sm text-muted dark:text-muted">
                              {t('ageConsent.guardian.learnerId')}:{' '}
                              <span dir="ltr">{learner.learnerUserId}</span>
                            </p>
                            {alias && (
                              <p className="break-all text-sm text-muted dark:text-muted">
                                {t('ageConsent.guardian.loginAlias').replace('{alias}', alias)}
                              </p>
                            )}

                            {learner.status === 'pending' && (
                              <div className="space-y-3">
                                <p className="text-sm text-muted dark:text-muted">
                                  {t('ageConsent.guardian.ageBandHidden')}
                                </p>
                                <div className="space-y-1">
                                  <h4 className="text-sm font-semibold text-text">
                                    {t('ageConsent.guardian.aliasTitle')}
                                  </h4>
                                  <p className="text-sm text-muted dark:text-muted">
                                    {t('ageConsent.guardian.aliasDescription')}
                                  </p>
                                </div>
                                <div className="flex flex-wrap items-end gap-2">
                                  <FormField
                                    id={`child-tag-${learner.linkId}`}
                                    type="text"
                                    dir="ltr"
                                    autoComplete="off"
                                    className="min-w-0 flex-1"
                                    label={t('ageConsent.guardian.childTagLabel')}
                                    value={childTags[learner.linkId] ?? ''}
                                    maxLength={31}
                                    onChange={(event) =>
                                      setChildTags((tags) => ({
                                        ...tags,
                                        [learner.linkId]: event.target.value,
                                      }))
                                    }
                                    disabled={busy !== null}
                                  />
                                  <Button
                                    type="button"
                                    variant="secondary"
                                    loading={busy === `alias-${learner.linkId}`}
                                    disabled={busy !== null || !(childTags[learner.linkId] ?? '').trim()}
                                    className="min-h-11 shrink-0"
                                    onClick={() =>
                                      void run('guardian', `alias-${learner.linkId}`, async () => {
                                        const result = await setGuardianLoginAlias(
                                          createClient(),
                                          learner.linkId,
                                          childTags[learner.linkId] ?? '',
                                        )
                                        setAliasResults((aliases) => ({
                                          ...aliases,
                                          [learner.linkId]: result.loginAlias,
                                        }))
                                        return t('ageConsent.guardian.aliasSet').replace(
                                          '{alias}',
                                          result.loginAlias,
                                        )
                                      })
                                    }
                                  >
                                    {t('ageConsent.guardian.setAlias')}
                                  </Button>
                                </div>
                                <p className="text-sm text-muted dark:text-muted">
                                  {t('ageConsent.guardian.childTagHint')}
                                </p>
                                <p className="text-sm text-muted dark:text-muted">
                                  {t('ageConsent.guardian.teenAcceptHint')}
                                </p>
                                <Button
                                  type="button"
                                  loading={busy === `activate-${learner.linkId}`}
                                  disabled={busy !== null}
                                  className="min-h-11"
                                  onClick={() =>
                                    void run('guardian', `activate-${learner.linkId}`, async () => {
                                      await activateGuardianLink(createClient(), learner.linkId)
                                      return t('ageConsent.guardian.activated')
                                    })
                                  }
                                >
                                  {t('ageConsent.guardian.activate')}
                                </Button>
                              </div>
                            )}

                            {learner.status === 'active' && (
                              <div className="space-y-3">
                                <h4 className="text-sm font-semibold text-text">
                                  {t('ageConsent.guardian.consent')}
                                </h4>
                                {consentNeedsReconsent(consent) && (
                                  <AgeNotice tone="warning">
                                    {t('ageConsent.consent.reconsentNeeded')}
                                  </AgeNotice>
                                )}
                                {consentDetail(consent)}
                                {learnerTerms && !learner.consentActive && (
                                  <label className="flex min-h-11 cursor-pointer items-center gap-2 text-sm text-text">
                                    <input
                                      type="checkbox"
                                      className="h-5 w-5 shrink-0 accent-[var(--color-primary-text)] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)]"
                                      checked={guardianAccepted[learner.linkId] === true}
                                      onChange={(event) =>
                                        setGuardianAccepted((accepted) => ({
                                          ...accepted,
                                          [learner.linkId]: event.target.checked,
                                        }))
                                      }
                                      disabled={busy !== null}
                                    />
                                    {t('ageConsent.consent.acceptTerms').replace(
                                      '{version}',
                                      learnerTerms,
                                    )}
                                  </label>
                                )}
                                <div className="flex flex-wrap gap-2">
                                  {!learner.consentActive && (
                                    <Button
                                      type="button"
                                      loading={busy === `grant-learner-${learner.linkId}`}
                                      disabled={
                                        busy !== null ||
                                        !learnerTerms ||
                                        guardianAccepted[learner.linkId] !== true
                                      }
                                      className="min-h-11"
                                      onClick={() =>
                                        void run(
                                          'guardian',
                                          `grant-learner-${learner.linkId}`,
                                          async () => {
                                            await grantConsent(
                                              createClient(),
                                              learner.learnerUserId,
                                              learnerTerms ?? '',
                                            )
                                            setGuardianAccepted((accepted) => ({
                                              ...accepted,
                                              [learner.linkId]: false,
                                            }))
                                            return t('ageConsent.consent.granted')
                                          },
                                        )
                                      }
                                    >
                                      {t('ageConsent.consent.grant')}
                                    </Button>
                                  )}
                                  {learner.consentActive && (
                                    <Button
                                      type="button"
                                      variant="danger"
                                      loading={busy === `withdraw-learner-${learner.linkId}`}
                                      disabled={busy !== null || !learnerTerms}
                                      className="min-h-11"
                                      onClick={() => {
                                        if (!window.confirm(t('ageConsent.consent.withdrawConfirm')))
                                          return
                                        void run(
                                          'guardian',
                                          `withdraw-learner-${learner.linkId}`,
                                          async () => {
                                            await withdrawConsent(
                                              createClient(),
                                              learner.learnerUserId,
                                              learnerTerms ?? '',
                                            )
                                            return t('ageConsent.consent.withdrawnDone')
                                          },
                                        )
                                      }}
                                    >
                                      {t('ageConsent.consent.withdraw')}
                                    </Button>
                                  )}
                                </div>
                              </div>
                            )}

                            {learner.status !== 'revoked' && (
                              <div>
                                <Button
                                  type="button"
                                  variant="danger"
                                  loading={busy === `revoke-learner-${learner.linkId}`}
                                  disabled={busy !== null}
                                  className="min-h-11"
                                  onClick={() => {
                                    if (!window.confirm(t('ageConsent.learnerLink.revokeConfirm')))
                                      return
                                    void run(
                                      'guardian',
                                      `revoke-learner-${learner.linkId}`,
                                      async () => {
                                        await revokeGuardianLink(createClient(), learner.linkId)
                                        return t('ageConsent.learnerLink.revoked')
                                      },
                                    )
                                  }}
                                >
                                  {t('ageConsent.learnerLink.revoke')}
                                </Button>
                              </div>
                            )}
                          </li>
                        )
                      })}
                    </ul>
                  )}
                </div>
              </Card>
            )}
          </>
        )}
      </main>
    </WorkspaceLayout>
  )
}
