'use client'

import { useState, type FormEvent } from 'react'
import {
  CheckCircle2,
  Clock,
  GraduationCap,
  ShieldAlert,
  XCircle,
  type LucideIcon,
} from 'lucide-react'
import { Button } from '@/components/ui/button'
import { Card } from '@/components/ui/card'
import { FormField } from '@/components/ui/form-field'
import { COURSE_TEXTAREA_CLASS } from '@/components/courses/course-authoring-ui'
import { egpToPiasters, piastersToEgp } from '@/lib/services/course-authoring-service'
import {
  formatConfigurationInput,
  parseConfigurationInput,
  type ConfigurationEntry,
  type ConfigurationValue,
  type OwnTeacherApplication,
  type Plan,
  type PlanInput,
  type TeacherApplicationStatus,
} from '@/lib/services/operator-service'

type Translate = (key: string) => string

const KNOWN_ERROR_CODES = new Set([
  'unauthenticated',
  'operator_required',
  'operator_self_review_denied',
  'invalid_status',
  'invalid_decision',
  'application_not_found',
  'course_not_found',
  'invalid_status_transition',
  'decision_reason_required',
  'configuration_key_not_allowed',
  'invalid_configuration_value',
  'invalid_plan_values',
  'plan_not_found',
  'teacher_application_exists',
  'teacher_terms_version_mismatch',
  'publisher_under_18',
  'publisher_age_unverified',
  'unknown_error',
])

/** Map an operator/teacher-application service error code to a localized message. */
export function operatorErrorMessage(t: Translate, error: unknown): string {
  const code = (error as { code?: unknown } | null)?.code
  if (typeof code === 'string' && KNOWN_ERROR_CODES.has(code)) {
    return t(`operator.errors.${code}`)
  }
  return t('operator.errors.generic')
}

export function isOperatorRequiredError(error: unknown): boolean {
  return (error as { code?: unknown } | null)?.code === 'operator_required'
}

export function formatOperatorDate(language: string, value: string | null): string {
  if (!value) return '—'
  const date = new Date(value)
  if (Number.isNaN(date.getTime())) return '—'
  return new Intl.DateTimeFormat(language, { dateStyle: 'medium' }).format(date)
}

const TEACHER_STATUS_STYLES: Record<string, { icon: LucideIcon; className: string }> = {
  none: { icon: GraduationCap, className: 'border-border bg-neutral-chip-bg text-neutral-chip-text' },
  pending: { icon: Clock, className: 'border-warning-border bg-warning-soft text-warning-text' },
  approved: { icon: CheckCircle2, className: 'border-success-border bg-success-soft text-success-text' },
  rejected: { icon: XCircle, className: 'border-danger-border bg-danger-soft text-danger-text' },
  suspended: { icon: ShieldAlert, className: 'border-danger-border bg-danger-soft text-danger-text' },
}

export function TeacherStatusBadge({
  status,
  t,
}: {
  status: TeacherApplicationStatus
  t: Translate
}) {
  const style = TEACHER_STATUS_STYLES[status] ?? TEACHER_STATUS_STYLES.none
  const Icon = style.icon
  return (
    <span
      className={`inline-flex items-center gap-1.5 rounded-full border px-2.5 py-1 text-xs font-semibold ${style.className}`}
    >
      <Icon size={14} strokeWidth={2} aria-hidden="true" />
      {t(`operator.teacherStatus.${status}`)}
    </span>
  )
}

export function OperatorNotice({
  tone,
  children,
}: {
  tone: 'success' | 'danger' | 'warning'
  children: React.ReactNode
}) {
  const className =
    tone === 'success'
      ? 'border-success-border bg-success-soft text-success-text'
      : tone === 'warning'
        ? 'border-warning-border bg-warning-soft text-warning-text'
        : 'border-danger-border bg-danger-soft text-danger-text'
  return (
    <p
      role={tone === 'danger' ? 'alert' : 'status'}
      className={`rounded-md border px-3 py-2 text-sm ${className}`}
    >
      {children}
    </p>
  )
}

/** Reason textarea shared by application/course decisions. */
export function DecisionReasonField({
  id,
  label,
  placeholder,
  value,
  onChange,
  disabled = false,
}: {
  id: string
  label: string
  placeholder: string
  value: string
  onChange: (next: string) => void
  disabled?: boolean
}) {
  return (
    <div className="space-y-2">
      <label htmlFor={id} className="text-sm font-medium leading-none text-text">
        {label}
      </label>
      <textarea
        id={id}
        className={COURSE_TEXTAREA_CLASS}
        value={value}
        onChange={(event) => onChange(event.target.value)}
        placeholder={placeholder}
        maxLength={2000}
        rows={3}
        disabled={disabled}
      />
    </div>
  )
}

// ---------------------------------------------------------------------------
// Teacher application card (dashboard/courses, non-approved publishers)
// ---------------------------------------------------------------------------

export function TeacherApplicationCard({
  application,
  language,
  applying,
  error,
  notice,
  onApply,
  t,
}: {
  application: OwnTeacherApplication
  language: string
  applying: boolean
  error: string
  notice: string
  onApply: () => void
  t: Translate
}) {
  const [accepted, setAccepted] = useState(false)
  const { status, currentTermsVersion, decisionReason, requestedAt } = application
  const canApply = status === 'none' || status === 'rejected'

  const heading =
    status === 'pending'
      ? t('courses.teacherApply.pendingTitle')
      : status === 'rejected'
        ? t('courses.teacherApply.rejectedTitle')
        : status === 'suspended'
          ? t('courses.teacherApply.suspendedTitle')
          : t('courses.teacherApply.title')
  const description =
    status === 'pending'
      ? t('courses.teacherApply.pendingDescription')
      : status === 'rejected'
        ? t('courses.teacherApply.rejectedDescription')
        : status === 'suspended'
          ? t('courses.teacherApply.suspendedDescription')
          : t('courses.teacherApply.description')

  function handleSubmit(event: FormEvent) {
    event.preventDefault()
    if (accepted && currentTermsVersion) onApply()
  }

  return (
    <Card className="min-w-0 space-y-4 p-5 sm:p-6">
      <div className="flex flex-wrap items-center gap-2">
        <GraduationCap size={20} strokeWidth={2} aria-hidden="true" className="text-primary-text" />
        <h2 className="text-lg font-semibold text-text">{heading}</h2>
        <TeacherStatusBadge status={status} t={t} />
      </div>
      <p className="text-sm text-muted dark:text-muted">{description}</p>
      {requestedAt && status !== 'none' && (
        <p className="text-sm text-muted dark:text-muted">
          {t('courses.teacherApply.requestedAt').replace(
            '{date}',
            formatOperatorDate(language, requestedAt),
          )}
        </p>
      )}
      {decisionReason && (status === 'rejected' || status === 'suspended') && (
        <OperatorNotice tone="danger">
          {t('courses.teacherApply.decisionReason').replace('{reason}', decisionReason)}
        </OperatorNotice>
      )}
      {notice && <OperatorNotice tone="success">{notice}</OperatorNotice>}
      {error && <OperatorNotice tone="danger">{error}</OperatorNotice>}
      {canApply &&
        (currentTermsVersion ? (
          <form className="space-y-4" onSubmit={handleSubmit}>
            <label className="flex min-h-11 cursor-pointer items-center gap-2 text-sm text-text">
              <input
                type="checkbox"
                className="h-5 w-5 shrink-0 accent-[var(--color-primary-text)] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)]"
                checked={accepted}
                onChange={(event) => setAccepted(event.target.checked)}
                disabled={applying}
              />
              {t('courses.teacherApply.termsAccept').replace('{version}', currentTermsVersion)}
            </label>
            <Button type="submit" loading={applying} disabled={!accepted} className="min-h-11">
              {status === 'rejected'
                ? t('courses.teacherApply.reapplyAction')
                : t('courses.teacherApply.applyAction')}
            </Button>
          </form>
        ) : (
          <OperatorNotice tone="warning">{t('courses.teacherApply.termsUnavailable')}</OperatorNotice>
        ))}
    </Card>
  )
}

// ---------------------------------------------------------------------------
// Configuration row (typed input per whitelist kind)
// ---------------------------------------------------------------------------

export function ConfigurationRow({
  entry,
  saving,
  onSave,
  t,
}: {
  entry: ConfigurationEntry
  saving: boolean
  onSave: (key: string, value: ConfigurationValue) => Promise<void>
  t: Translate
}) {
  const [draft, setDraft] = useState(() => formatConfigurationInput(entry.value))
  const [localError, setLocalError] = useState('')
  const label = t(`operator.config.keys.${entry.key}`)
  const inputId = `operator-config-${entry.key}`

  async function handleSave() {
    setLocalError('')
    try {
      const value = parseConfigurationInput(entry.kind, draft)
      await onSave(entry.key, value)
    } catch (error) {
      setLocalError(operatorErrorMessage(t, error))
    }
  }

  return (
    <li className="space-y-2 py-4 first:pt-0 last:pb-0">
      <div className="flex flex-wrap items-end justify-between gap-3">
        <div className="min-w-0 flex-1 space-y-1">
          {entry.kind === 'boolean' ? (
            <label className="flex min-h-11 cursor-pointer items-center gap-2 text-sm font-medium text-text">
              <input
                id={inputId}
                type="checkbox"
                className="h-5 w-5 shrink-0 accent-[var(--color-primary-text)] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)]"
                checked={draft === 'true'}
                onChange={(event) => setDraft(String(event.target.checked))}
                disabled={saving}
              />
              {label}
              <span className="font-normal text-muted dark:text-muted">
                {draft === 'true' ? t('operator.config.enabled') : t('operator.config.disabled')}
              </span>
            </label>
          ) : (
            <FormField
              id={inputId}
              label={label}
              type={entry.kind === 'string' ? 'text' : 'number'}
              inputMode={entry.kind === 'string' ? 'text' : 'numeric'}
              value={draft}
              onChange={(event) => setDraft(event.target.value)}
              min={entry.kind === 'string' ? undefined : 0}
              step={entry.kind === 'string' ? undefined : 1}
              maxLength={entry.kind === 'string' ? 200 : undefined}
              disabled={saving}
            />
          )}
          <p className="break-all text-xs text-muted dark:text-muted" dir="ltr">
            {entry.key}
            {entry.kind === 'nullable_nonneg_int' && ` · ${t('operator.config.nullableHint')}`}
            {!entry.present && ` · ${t('operator.config.notSet')}`}
          </p>
        </div>
        <Button
          type="button"
          variant="secondary"
          className="min-h-11 shrink-0"
          loading={saving}
          onClick={() => void handleSave()}
        >
          {t('operator.config.save')}
        </Button>
      </div>
      {localError && <OperatorNotice tone="danger">{localError}</OperatorNotice>}
    </li>
  )
}

// ---------------------------------------------------------------------------
// Plan editor card
// ---------------------------------------------------------------------------

export function PlanEditorCard({
  plan,
  saving,
  onSave,
  t,
}: {
  plan: Plan
  saving: boolean
  onSave: (input: PlanInput) => Promise<void>
  t: Translate
}) {
  const [priceEgp, setPriceEgp] = useState(() => String(piastersToEgp(plan.monthlyPricePiasters)))
  const [paidCourseLimit, setPaidCourseLimit] = useState(() => String(plan.paidCourseLimit))
  const [videoHourCap, setVideoHourCap] = useState(() => String(plan.videoHourCapHours))
  const [commissionPercent, setCommissionPercent] = useState(() =>
    String(plan.commissionRateBasisPoints / 100),
  )
  const [isActive, setIsActive] = useState(plan.isActive)
  const [localError, setLocalError] = useState('')
  const idPrefix = `operator-plan-${plan.code}`

  async function handleSubmit(event: FormEvent) {
    event.preventDefault()
    setLocalError('')
    const price = Number(priceEgp)
    const limit = Number(paidCourseLimit)
    const cap = Number(videoHourCap)
    const commission = Number(commissionPercent)
    const valid =
      Number.isFinite(price) &&
      price >= 0 &&
      Number.isInteger(limit) &&
      limit >= 0 &&
      Number.isInteger(cap) &&
      cap >= 0 &&
      Number.isFinite(commission) &&
      commission >= 0 &&
      commission <= 100
    if (!valid) {
      setLocalError(t('operator.errors.invalid_plan_values'))
      return
    }
    try {
      await onSave({
        code: plan.code,
        monthlyPricePiasters: egpToPiasters(price),
        paidCourseLimit: limit,
        videoHourCapHours: cap,
        commissionRateBasisPoints: Math.round(commission * 100),
        isActive,
      })
    } catch (error) {
      setLocalError(operatorErrorMessage(t, error))
    }
  }

  return (
    <Card className="min-w-0 space-y-4 p-5 sm:p-6">
      <h3 className="text-base font-semibold capitalize text-text">
        {t('operator.plans.code')}: <span dir="ltr">{plan.code}</span>
      </h3>
      <form className="space-y-4" onSubmit={(event) => void handleSubmit(event)}>
        <div className="grid gap-4 sm:grid-cols-2">
          <FormField
            id={`${idPrefix}-price`}
            type="number"
            inputMode="decimal"
            label={t('operator.plans.monthlyPrice')}
            value={priceEgp}
            onChange={(event) => setPriceEgp(event.target.value)}
            min={0}
            step="0.01"
            required
            disabled={saving}
          />
          <FormField
            id={`${idPrefix}-limit`}
            type="number"
            inputMode="numeric"
            label={t('operator.plans.paidCourseLimit')}
            value={paidCourseLimit}
            onChange={(event) => setPaidCourseLimit(event.target.value)}
            min={0}
            step={1}
            required
            disabled={saving}
          />
          <FormField
            id={`${idPrefix}-cap`}
            type="number"
            inputMode="numeric"
            label={t('operator.plans.videoHourCap')}
            value={videoHourCap}
            onChange={(event) => setVideoHourCap(event.target.value)}
            min={0}
            step={1}
            required
            disabled={saving}
          />
          <FormField
            id={`${idPrefix}-commission`}
            type="number"
            inputMode="decimal"
            label={t('operator.plans.commissionPercent')}
            value={commissionPercent}
            onChange={(event) => setCommissionPercent(event.target.value)}
            min={0}
            max={100}
            step="0.01"
            required
            disabled={saving}
          />
        </div>
        <label className="flex min-h-11 cursor-pointer items-center gap-2 text-sm text-text">
          <input
            type="checkbox"
            className="h-5 w-5 shrink-0 accent-[var(--color-primary-text)] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)]"
            checked={isActive}
            onChange={(event) => setIsActive(event.target.checked)}
            disabled={saving}
          />
          {t('operator.plans.isActive')}
        </label>
        {localError && <OperatorNotice tone="danger">{localError}</OperatorNotice>}
        <Button type="submit" loading={saving} className="min-h-11">
          {t('operator.plans.save')}
        </Button>
      </form>
    </Card>
  )
}
