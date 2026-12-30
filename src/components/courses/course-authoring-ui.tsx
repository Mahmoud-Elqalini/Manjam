'use client'

import { Check, CheckCircle2, Clock, EyeOff, PencilLine, ShieldAlert, type LucideIcon } from 'lucide-react'
import { FormField } from '@/components/ui/form-field'
import {
  CourseAuthoringError,
  egpToPiasters,
  piastersToEgp,
  type AuthoredCourse,
  type CourseInput,
  type CourseSetupStep,
  type CourseSetupStepId,
} from '@/lib/services/course-authoring-service'

type Translate = (key: string) => string

export type CourseStatus = AuthoredCourse['status']

const STATUS_STYLES: Record<string, { icon: LucideIcon; className: string }> = {
  draft: { icon: PencilLine, className: 'border-border bg-neutral-chip-bg text-neutral-chip-text' },
  in_review: { icon: Clock, className: 'border-warning-border bg-warning-soft text-warning-text' },
  published: { icon: CheckCircle2, className: 'border-success-border bg-success-soft text-success-text' },
  unpublished: { icon: EyeOff, className: 'border-border bg-neutral-chip-bg text-neutral-chip-text' },
  taken_down: { icon: ShieldAlert, className: 'border-danger-border bg-danger-soft text-danger-text' },
}

export function CourseStatusBadge({ status, t }: { status: CourseStatus; t: Translate }) {
  const style = STATUS_STYLES[status] ?? STATUS_STYLES.draft
  const Icon = style.icon
  return (
    <span className={`inline-flex items-center gap-1.5 rounded-full border px-2.5 py-1 text-xs font-semibold ${style.className}`}>
      <Icon size={14} strokeWidth={2} aria-hidden="true" />
      {t(`courses.status.${status}`)}
    </span>
  )
}

const KNOWN_ERROR_CODES = new Set([
  'teacher_not_approved',
  'teacher_suspended',
  'publisher_under_18',
  'publisher_age_unverified',
  'teacher_terms_not_accepted',
  'free_course_limit',
  'invalid_course_values',
  'invalid_lesson_values',
  'invalid_lesson_order',
  'course_not_publish_ready',
  'course_review_required',
  'invalid_status_transition',
  'course_not_editable',
  'course_not_found',
  'lesson_not_found',
  'price_required',
])

/** Map a course-authoring service error code to a localized message. */
export function courseErrorMessage(t: Translate, error: unknown): string {
  const code = (error as { code?: unknown } | null)?.code
  if (typeof code === 'string') {
    if (code.startsWith('markdown')) return t('courses.errors.markdown')
    if (KNOWN_ERROR_CODES.has(code)) return t(`courses.errors.${code}`)
  }
  return t('courses.errors.generic')
}

export function formatCoursePrice(t: Translate, language: string, pricePiasters: number): string {
  if (pricePiasters <= 0) return t('courses.priceFree')
  return new Intl.NumberFormat(language, {
    style: 'currency',
    currency: 'EGP',
    maximumFractionDigits: pricePiasters % 100 === 0 ? 0 : 2,
  }).format(piastersToEgp(pricePiasters))
}

export function formatCourseAccess(
  t: Translate,
  course: Pick<AuthoredCourse, 'accessDurationMonths' | 'unlimitedAccess'>,
): string {
  if (course.unlimitedAccess || course.accessDurationMonths == null) return t('courses.accessUnlimited')
  return t('courses.accessMonthsValue').replace('{months}', String(course.accessDurationMonths))
}

export interface CourseFormState {
  title: string
  description: string
  priceEgp: string
  isFree: boolean
  accessMonths: string
  unlimitedAccess: boolean
}

export const emptyCourseForm: CourseFormState = {
  title: '',
  description: '',
  priceEgp: '',
  isFree: false,
  accessMonths: '12',
  unlimitedAccess: false,
}

export function courseToFormState(course: AuthoredCourse): CourseFormState {
  return {
    title: course.title,
    description: course.description ?? '',
    priceEgp: course.pricePiasters > 0 ? String(piastersToEgp(course.pricePiasters)) : '',
    isFree: course.pricePiasters <= 0,
    accessMonths: course.accessDurationMonths != null ? String(course.accessDurationMonths) : '12',
    unlimitedAccess: course.unlimitedAccess,
  }
}

export function formStateToCourseInput(form: CourseFormState): CourseInput {
  // Empty/invalid price with "free" unchecked is an error, never a
  // silently-free course (review of dfa7daa).
  if (!form.isFree && (form.priceEgp.trim() === '' || !Number.isFinite(Number(form.priceEgp)) || Number(form.priceEgp) <= 0)) {
    throw new CourseAuthoringError('price_required')
  }
  const price = Number(form.priceEgp)
  const months = Number.parseInt(form.accessMonths, 10)
  return {
    title: form.title.trim(),
    description: form.description.trim(),
    pricePiasters: form.isFree ? 0 : egpToPiasters(price),
    accessDurationMonths: form.unlimitedAccess ? null : Number.isFinite(months) && months > 0 ? months : null,
    unlimitedAccess: form.unlimitedAccess,
  }
}

const TEXTAREA_CLASS =
  'min-h-28 w-full resize-y rounded-md border border-border bg-transparent px-3 py-2 text-sm text-text placeholder:text-muted focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)] disabled:cursor-not-allowed disabled:opacity-50 dark:border-border dark:placeholder:text-subtle'

export function CourseFormFields({
  idPrefix,
  value,
  onChange,
  disabled = false,
  t,
}: {
  idPrefix: string
  value: CourseFormState
  onChange: (next: CourseFormState) => void
  disabled?: boolean
  t: Translate
}) {
  const set = (patch: Partial<CourseFormState>) => onChange({ ...value, ...patch })
  return (
    <div className="grid gap-4">
      <FormField
        id={`${idPrefix}-title`}
        label={t('courses.fields.title')}
        value={value.title}
        onChange={(event) => set({ title: event.target.value })}
        placeholder={t('courses.fields.titlePlaceholder')}
        maxLength={200}
        required
        disabled={disabled}
      />
      <div className="space-y-2">
        <label htmlFor={`${idPrefix}-description`} className="text-sm font-medium leading-none text-text">
          {t('courses.fields.description')}
        </label>
        <textarea
          id={`${idPrefix}-description`}
          className={TEXTAREA_CLASS}
          value={value.description}
          onChange={(event) => set({ description: event.target.value })}
          placeholder={t('courses.fields.descriptionPlaceholder')}
          aria-describedby={`${idPrefix}-description-hint`}
          maxLength={10000}
          rows={5}
          disabled={disabled}
        />
        <p id={`${idPrefix}-description-hint`} className="text-xs text-muted dark:text-muted">
          {t('courses.fields.descriptionHint')}
        </p>
      </div>
      <div className="grid gap-4 sm:grid-cols-2">
        <div className="space-y-2">
          <FormField
            id={`${idPrefix}-price`}
            type="number"
            inputMode="decimal"
            label={t('courses.fields.price')}
            value={value.isFree ? '0' : value.priceEgp}
            onChange={(event) => set({ priceEgp: event.target.value })}
            placeholder="0"
            min={0}
            step="0.01"
            disabled={disabled || value.isFree}
          />
          <label className="flex min-h-11 cursor-pointer items-center gap-2 text-sm text-text">
            <input
              type="checkbox"
              className="h-5 w-5 shrink-0 accent-[var(--color-primary-text)] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)]"
              checked={value.isFree}
              onChange={(event) => set({ isFree: event.target.checked })}
              disabled={disabled}
            />
            {t('courses.fields.free')}
          </label>
        </div>
        <div className="space-y-2">
          <FormField
            id={`${idPrefix}-access-months`}
            type="number"
            inputMode="numeric"
            label={t('courses.fields.accessMonths')}
            value={value.accessMonths}
            onChange={(event) => set({ accessMonths: event.target.value })}
            min={1}
            step={1}
            disabled={disabled || value.unlimitedAccess}
          />
          <label className="flex min-h-11 cursor-pointer items-center gap-2 text-sm text-text">
            <input
              type="checkbox"
              className="h-5 w-5 shrink-0 accent-[var(--color-primary-text)] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)]"
              checked={value.unlimitedAccess}
              onChange={(event) => set({ unlimitedAccess: event.target.checked })}
              disabled={disabled}
            />
            {t('courses.fields.unlimitedAccess')}
          </label>
        </div>
      </div>
    </div>
  )
}

export const COURSE_TEXTAREA_CLASS = TEXTAREA_CLASS

/**
 * Setup stepper rail. Rendered in the inline-end column by the page grid, so
 * it sits on the right in English LTR and on the left in Arabic RTL without
 * any direction-specific code. Vertical on desktop, horizontal on mobile.
 */
export function CourseSetupStepper({
  steps,
  activeStep,
  onSelect,
  t,
}: {
  steps: CourseSetupStep[]
  activeStep: CourseSetupStepId
  onSelect?: (step: CourseSetupStepId) => void
  t: Translate
}) {
  return (
    <nav aria-label={t('courses.steps.title')} className="rounded-lg border border-border bg-surface p-4 shadow-sm sm:p-5">
      <h2 className="mb-4 hidden text-sm font-semibold uppercase tracking-wide text-muted dark:text-muted lg:block">
        {t('courses.steps.title')}
      </h2>
      <ol className="flex gap-1 lg:flex-col lg:gap-0">
        {steps.map((step, index) => {
          const isActive = step.id === activeStep
          const isComplete = step.state === 'complete'
          const selectable = Boolean(onSelect)
          const content = (
            <>
              <span
                aria-hidden="true"
                className={`relative z-10 flex h-8 w-8 shrink-0 items-center justify-center rounded-full border-2 text-sm font-semibold transition-colors ${
                  isComplete
                    ? 'border-success-text bg-success-soft text-success-text'
                    : isActive
                      ? 'border-primary-text bg-primary-soft text-primary-text'
                      : 'border-border-strong bg-surface text-muted dark:text-muted'
                }`}
              >
                {isComplete ? <Check size={16} strokeWidth={2} /> : index + 1}
              </span>
              <span className="hidden min-w-0 text-start sm:block">
                <span className={`block truncate text-sm font-semibold ${isActive || isComplete ? 'text-text' : 'text-muted dark:text-muted'}`}>
                  {t(`courses.steps.${step.id}`)}
                </span>
                <span className="hidden text-xs text-muted dark:text-muted lg:block">
                  {t(`courses.steps.${step.id}Hint`)}
                </span>
              </span>
              <span className="sr-only">
                {isComplete ? t('courses.steps.completed') : isActive ? t('courses.steps.current') : t('courses.steps.upcoming')}
              </span>
            </>
          )
          const itemClass = `flex items-center gap-3 rounded-md px-2 py-2 text-start lg:w-full ${
            isActive ? 'bg-primary-soft' : ''
          }`
          return (
            <li key={step.id} className="relative flex-1 lg:flex-none">
              {index < steps.length - 1 && (
                <span
                  aria-hidden="true"
                  className={`absolute start-6 top-10 hidden h-[calc(100%-2rem)] w-0.5 lg:block ${
                    isComplete ? 'bg-success-text' : 'bg-border'
                  }`}
                />
              )}
              {selectable ? (
                <button
                  type="button"
                  aria-current={isActive ? 'step' : undefined}
                  className={`${itemClass} transition-colors hover:bg-surface-soft focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)]`}
                  onClick={() => onSelect?.(step.id)}
                >
                  {content}
                </button>
              ) : (
                <div aria-current={isActive ? 'step' : undefined} className={itemClass}>
                  {content}
                </div>
              )}
            </li>
          )
        })}
      </ol>
    </nav>
  )
}
