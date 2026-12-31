'use client'

import {
  AlertTriangle,
  CheckCircle2,
  Clock,
  ShieldAlert,
  ShieldCheck,
  XCircle,
  type LucideIcon,
} from 'lucide-react'
import type { AgeBand, GuardianLinkStatus } from '@/lib/services/age-consent-service'

type Translate = (key: string) => string

const KNOWN_ERROR_CODES = new Set([
  'unauthenticated',
  'invalid_date_of_birth',
  'registration_age_below_minimum',
  'demographics_already_registered',
  'invalid_learner_id',
  'guardian_self_link_denied',
  'guardian_not_verified_adult',
  'invalid_relationship_type',
  'learner_age_unverified',
  'guardian_link_not_required',
  'guardian_link_exists',
  'guardian_link_code_invalid',
  'guardian_link_code_rate_limited',
  'guardian_link_not_found',
  'guardian_link_not_pending',
  'login_alias_not_required',
  'invalid_child_tag',
  'guardian_email_unverified',
  'login_alias_taken',
  'login_alias_required',
  'login_alias_unverified',
  'guardian_link_accept_not_allowed',
  'guardian_link_revoke_not_allowed',
  'learner_required',
  'guardian_consent_required',
  'consent_actor_not_authorized',
  'guardian_link_required',
  'consent_terms_version_mismatch',
  'consent_not_active',
  'consent_status_not_authorized',
  'payer_not_authorized',
  'unknown_error',
])

/** Map an age/consent service error code to a localized message. */
export function ageConsentErrorMessage(t: Translate, error: unknown): string {
  const code = (error as { code?: unknown } | null)?.code
  if (typeof code === 'string' && KNOWN_ERROR_CODES.has(code)) {
    return t(`ageConsent.errors.${code}`)
  }
  return t('ageConsent.errors.generic')
}

export function formatAgeDateTime(language: string, value: string | null): string {
  if (!value) return '—'
  const date = new Date(value)
  if (Number.isNaN(date.getTime())) return '—'
  return new Intl.DateTimeFormat(language, {
    dateStyle: 'medium',
    timeStyle: 'short',
  }).format(date)
}

export function AgeNotice({
  tone,
  children,
}: {
  tone: 'success' | 'danger' | 'warning' | 'info'
  children: React.ReactNode
}) {
  const className =
    tone === 'success'
      ? 'border-success-border bg-success-soft text-success-text'
      : tone === 'warning'
        ? 'border-warning-border bg-warning-soft text-warning-text'
        : tone === 'danger'
          ? 'border-danger-border bg-danger-soft text-danger-text'
          : 'border-border bg-surface-soft text-text'
  const Icon: LucideIcon =
    tone === 'success'
      ? CheckCircle2
      : tone === 'warning'
        ? AlertTriangle
        : tone === 'danger'
          ? XCircle
          : ShieldCheck
  return (
    <p
      role={tone === 'danger' ? 'alert' : 'status'}
      className={`flex items-start gap-2 rounded-md border px-3 py-2 text-sm ${className}`}
    >
      <Icon size={16} strokeWidth={2} aria-hidden="true" className="mt-0.5 shrink-0" />
      <span className="min-w-0">{children}</span>
    </p>
  )
}

export function AgeBandBadge({ band, t }: { band: AgeBand; t: Translate }) {
  return (
    <span className="inline-flex items-center gap-1.5 rounded-full border border-border bg-primary-soft px-2.5 py-1 text-xs font-semibold text-primary-text">
      <ShieldCheck size={14} strokeWidth={2} aria-hidden="true" />
      {t(`ageConsent.status.bands.${band}`)}
    </span>
  )
}

const LINK_STATUS_STYLES: Record<GuardianLinkStatus, { icon: LucideIcon; className: string }> = {
  pending: {
    icon: Clock,
    className: 'border-warning-border bg-warning-soft text-warning-text',
  },
  active: {
    icon: CheckCircle2,
    className: 'border-success-border bg-success-soft text-success-text',
  },
  revoked: {
    icon: ShieldAlert,
    className: 'border-danger-border bg-danger-soft text-danger-text',
  },
}

export function GuardianLinkStatusBadge({
  status,
  t,
}: {
  status: GuardianLinkStatus
  t: Translate
}) {
  const style = LINK_STATUS_STYLES[status]
  const Icon = style.icon
  return (
    <span
      className={`inline-flex items-center gap-1.5 rounded-full border px-2.5 py-1 text-xs font-semibold ${style.className}`}
    >
      <Icon size={14} strokeWidth={2} aria-hidden="true" />
      {t(`ageConsent.learnerLink.status.${status}`)}
    </span>
  )
}

/** Small labelled state chip (icon + text, never colour alone). */
export function AgeStateChip({ ok, label }: { ok: boolean; label: string }) {
  const Icon = ok ? CheckCircle2 : Clock
  return (
    <span
      className={`inline-flex items-center gap-1.5 rounded-full border px-2.5 py-1 text-xs font-semibold ${
        ok
          ? 'border-success-border bg-success-soft text-success-text'
          : 'border-warning-border bg-warning-soft text-warning-text'
      }`}
    >
      <Icon size={14} strokeWidth={2} aria-hidden="true" />
      {label}
    </span>
  )
}
