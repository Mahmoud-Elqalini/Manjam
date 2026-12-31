'use client'

import Link from 'next/link'
import { useRouter } from 'next/navigation'
import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react'
import { RefreshCw, Search, ShieldAlert } from 'lucide-react'
import { useTranslation } from '@/lib/i18n/use-translation'
import { Button } from '@/components/ui/button'
import { Card } from '@/components/ui/card'
import { FormField } from '@/components/ui/form-field'
import { WorkspaceLayout } from '@/components/shared/WorkspaceLayout'
import { SafeText } from '@/components/shared/SafeText'
import { createClient } from '@/lib/supabase/client'
import type { AuthoredCourse, AuthoredLesson } from '@/lib/services/course-authoring-service'
import {
  getOperatorCourse,
  listConfiguration,
  listCourseReviews,
  listOperatorPlans,
  listTeacherApplications,
  reinstateCourse,
  reviewCourse,
  reviewTeacherApplication,
  setConfiguration,
  takedownCourse,
  updatePlan,
  type ConfigurationEntry,
  type ConfigurationValue,
  type Plan,
  type PlanInput,
  type TeacherApplication,
  type TeacherApplicationStatus,
  type TeacherReviewDecision,
} from '@/lib/services/operator-service'
import {
  CourseStatusBadge,
  formatCourseAccess,
  formatCoursePrice,
} from '@/components/courses/course-authoring-ui'
import {
  ConfigurationRow,
  DecisionReasonField,
  OperatorNotice,
  PlanEditorCard,
  TeacherStatusBadge,
  formatOperatorDate,
  isOperatorRequiredError,
  operatorErrorMessage,
} from '@/components/courses/operator-ui'

type OperatorTab = 'applications' | 'courses' | 'plans' | 'configuration'
type ApplicationFilter = Exclude<TeacherApplicationStatus, 'none'> | 'all'

const TABS: OperatorTab[] = ['applications', 'courses', 'plans', 'configuration']
const APPLICATION_FILTERS: ApplicationFilter[] = ['pending', 'approved', 'rejected', 'suspended', 'all']

interface CourseDetail {
  course: AuthoredCourse
  lessons: AuthoredLesson[]
}

export default function OperatorPage() {
  const router = useRouter()
  const { t, language } = useTranslation()
  // Access is decided only by the RPC envelope (operator_required), never by
  // a client-side role check.
  const [access, setAccess] = useState<'loading' | 'denied' | 'ready' | 'error'>('loading')
  const [accessError, setAccessError] = useState('')
  const [tab, setTab] = useState<OperatorTab>('applications')
  const [notice, setNotice] = useState('')
  const [actionError, setActionError] = useState('')
  const [busyId, setBusyId] = useState('')

  const [filter, setFilter] = useState<ApplicationFilter>('pending')
  const [applications, setApplications] = useState<TeacherApplication[]>([])
  const [applicationsLoading, setApplicationsLoading] = useState(false)
  const [applicationsError, setApplicationsError] = useState('')

  const [reviewCourses, setReviewCourses] = useState<AuthoredCourse[]>([])
  const [coursesLoading, setCoursesLoading] = useState(false)
  const [coursesError, setCoursesError] = useState('')
  const [details, setDetails] = useState<Record<string, CourseDetail>>({})
  const [lookupId, setLookupId] = useState('')
  const [lookup, setLookup] = useState<CourseDetail | null>(null)
  const [lookupLoading, setLookupLoading] = useState(false)

  const [plans, setPlans] = useState<Plan[]>([])
  const [plansLoading, setPlansLoading] = useState(false)
  const [plansError, setPlansError] = useState('')
  const [savingPlan, setSavingPlan] = useState('')

  const [configuration, setConfigurationEntries] = useState<ConfigurationEntry[]>([])
  const [configurationLoading, setConfigurationLoading] = useState(false)
  const [configurationError, setConfigurationError] = useState('')
  const [savingConfigKey, setSavingConfigKey] = useState('')

  const [reasons, setReasons] = useState<Record<string, string>>({})
  const loadedTabs = useRef<Set<OperatorTab>>(new Set())

  const loadApplications = useCallback(
    async (nextFilter: ApplicationFilter) => {
      setApplicationsLoading(true)
      setApplicationsError('')
      try {
        const supabase = createClient()
        setApplications(
          await listTeacherApplications(supabase, nextFilter === 'all' ? null : nextFilter),
        )
        loadedTabs.current.add('applications')
      } catch (error) {
        if (isOperatorRequiredError(error)) setAccess('denied')
        else setApplicationsError(operatorErrorMessage(t, error))
      } finally {
        setApplicationsLoading(false)
      }
    },
    [t],
  )

  const loadCourses = useCallback(async () => {
    setCoursesLoading(true)
    setCoursesError('')
    try {
      setReviewCourses(await listCourseReviews(createClient()))
      loadedTabs.current.add('courses')
    } catch (error) {
      if (isOperatorRequiredError(error)) setAccess('denied')
      else setCoursesError(operatorErrorMessage(t, error))
    } finally {
      setCoursesLoading(false)
    }
  }, [t])

  const loadPlans = useCallback(async () => {
    setPlansLoading(true)
    setPlansError('')
    try {
      setPlans(await listOperatorPlans(createClient()))
      loadedTabs.current.add('plans')
    } catch (error) {
      setPlansError(operatorErrorMessage(t, error))
    } finally {
      setPlansLoading(false)
    }
  }, [t])

  const loadConfiguration = useCallback(async () => {
    setConfigurationLoading(true)
    setConfigurationError('')
    try {
      setConfigurationEntries(await listConfiguration(createClient()))
      loadedTabs.current.add('configuration')
    } catch (error) {
      if (isOperatorRequiredError(error)) setAccess('denied')
      else setConfigurationError(operatorErrorMessage(t, error))
    } finally {
      setConfigurationLoading(false)
    }
  }, [t])

  const loadTab = useCallback(
    (nextTab: OperatorTab) => {
      if (nextTab === 'applications') void loadApplications(filter)
      else if (nextTab === 'courses') void loadCourses()
      else if (nextTab === 'plans') void loadPlans()
      else void loadConfiguration()
    },
    [filter, loadApplications, loadConfiguration, loadCourses, loadPlans],
  )

  // Initial probe: signed-in check, then the operator-only applications RPC.
  useEffect(() => {
    let cancelled = false
    void (async () => {
      try {
        const supabase = createClient()
        const {
          data: { user },
        } = await supabase.auth.getUser()
        if (!user) {
          router.replace('/login')
          return
        }
        const rows = await listTeacherApplications(supabase, 'pending')
        if (cancelled) return
        setApplications(rows)
        loadedTabs.current.add('applications')
        setAccess('ready')
      } catch (error) {
        if (cancelled) return
        if (isOperatorRequiredError(error)) setAccess('denied')
        else {
          setAccessError(operatorErrorMessage(t, error))
          setAccess('error')
        }
      }
    })()
    return () => {
      cancelled = true
    }
  }, [router, t])

  useEffect(() => {
    if (access === 'ready' && !loadedTabs.current.has(tab)) loadTab(tab)
  }, [access, loadTab, tab])

  function selectTab(nextTab: OperatorTab) {
    setNotice('')
    setActionError('')
    setTab(nextTab)
  }

  function selectFilter(nextFilter: ApplicationFilter) {
    setFilter(nextFilter)
    setNotice('')
    setActionError('')
    void loadApplications(nextFilter)
  }

  async function runAction(id: string, action: () => Promise<string>) {
    setBusyId(id)
    setNotice('')
    setActionError('')
    try {
      setNotice(await action())
    } catch (error) {
      if (isOperatorRequiredError(error)) setAccess('denied')
      else setActionError(operatorErrorMessage(t, error))
    } finally {
      setBusyId('')
    }
  }

  function handleTeacherDecision(application: TeacherApplication, decision: TeacherReviewDecision) {
    if (decision === 'suspend' && !window.confirm(t('operator.applications.suspendConfirm'))) return
    void runAction(application.applicationId, async () => {
      await reviewTeacherApplication(
        createClient(),
        application.applicationId,
        decision,
        reasons[application.applicationId] ?? null,
      )
      await loadApplications(filter)
      return t('operator.applications.done')
    })
  }

  async function toggleCourseDetails(courseId: string) {
    if (details[courseId]) {
      setDetails((current) => {
        const next = { ...current }
        delete next[courseId]
        return next
      })
      return
    }
    await runAction(`details-${courseId}`, async () => {
      const detail = await getOperatorCourse(createClient(), courseId)
      setDetails((current) => ({ ...current, [courseId]: detail }))
      return ''
    })
  }

  function handleCourseDecision(course: AuthoredCourse, decision: 'approve' | 'reject') {
    void runAction(course.courseId, async () => {
      await reviewCourse(createClient(), course.courseId, decision, reasons[course.courseId] ?? null)
      setDetails((current) => {
        const next = { ...current }
        delete next[course.courseId]
        return next
      })
      await loadCourses()
      return t('operator.courses.reviewDone')
    })
  }

  async function handleLookup(event: FormEvent) {
    event.preventDefault()
    const courseId = lookupId.trim()
    if (!courseId) return
    setLookupLoading(true)
    setNotice('')
    setActionError('')
    try {
      setLookup(await getOperatorCourse(createClient(), courseId))
    } catch (error) {
      setLookup(null)
      if (isOperatorRequiredError(error)) setAccess('denied')
      else setActionError(operatorErrorMessage(t, error))
    } finally {
      setLookupLoading(false)
    }
  }

  function handleTakedown() {
    if (!lookup) return
    if (!window.confirm(t('operator.courses.takedownConfirm'))) return
    const courseId = lookup.course.courseId
    void runAction(`takedown-${courseId}`, async () => {
      const course = await takedownCourse(createClient(), courseId, reasons[`lookup-${courseId}`] ?? '')
      setLookup((current) => (current ? { ...current, course } : current))
      return t('operator.courses.takedownDone')
    })
  }

  function handleReinstate() {
    if (!lookup) return
    const courseId = lookup.course.courseId
    void runAction(`reinstate-${courseId}`, async () => {
      const course = await reinstateCourse(createClient(), courseId)
      setLookup((current) => (current ? { ...current, course } : current))
      return t('operator.courses.reinstateDone')
    })
  }

  async function handleSavePlan(input: PlanInput) {
    setSavingPlan(input.code)
    setNotice('')
    try {
      await updatePlan(createClient(), input)
      await loadPlans()
      setNotice(t('operator.plans.done'))
    } finally {
      setSavingPlan('')
    }
  }

  async function handleSaveConfiguration(key: string, value: ConfigurationValue) {
    setSavingConfigKey(key)
    setNotice('')
    try {
      const updated = await setConfiguration(createClient(), key, value)
      setConfigurationEntries((current) =>
        current.map((entry) => (entry.key === key ? updated : entry)),
      )
      setNotice(t('operator.config.done'))
    } finally {
      setSavingConfigKey('')
    }
  }

  const chipClass = (active: boolean) =>
    `inline-flex min-h-11 items-center justify-center rounded-full border px-4 py-2 text-sm font-medium transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)] ${
      active
        ? 'border-primary-text bg-primary-soft text-primary-text'
        : 'border-border bg-surface text-text hover:bg-surface-soft'
    }`

  function renderCourseDetail(detail: CourseDetail) {
    return (
      <div className="space-y-3 border-t border-border pt-3">
        {detail.course.description && (
          <p className="whitespace-pre-wrap text-sm text-text">
            <SafeText value={detail.course.description} />
          </p>
        )}
        <h4 className="text-sm font-semibold text-text">{t('operator.courses.lessonsTitle')}</h4>
        {detail.lessons.length === 0 ? (
          <p className="text-sm text-muted dark:text-muted">{t('operator.courses.noLessons')}</p>
        ) : (
          <ol className="space-y-2">
            {detail.lessons.map((lesson) => (
              <li key={lesson.lessonId} className="rounded-md border border-border p-3">
                <p className="text-sm font-medium text-text">
                  {lesson.position}. <SafeText value={lesson.title} />
                </p>
                {lesson.description && (
                  <p className="mt-1 whitespace-pre-wrap text-sm text-muted dark:text-muted">
                    <SafeText value={lesson.description} />
                  </p>
                )}
              </li>
            ))}
          </ol>
        )}
      </div>
    )
  }

  function renderCourseMeta(course: AuthoredCourse) {
    return (
      <div className="min-w-0 space-y-1.5">
        <div className="flex flex-wrap items-center gap-2">
          <h3 className="min-w-0 text-base font-semibold text-text">
            <SafeText value={course.title} />
          </h3>
          <CourseStatusBadge status={course.status} t={t} />
        </div>
        <p className="text-sm text-muted dark:text-muted">
          {formatCoursePrice(t, language, course.pricePiasters)}
          {' · '}
          {formatCourseAccess(t, course)}
        </p>
        <p className="break-all text-xs text-muted dark:text-muted">
          {t('operator.courses.courseId')}: <span dir="ltr">{course.courseId}</span>
          {' · '}
          {t('operator.courses.ownerId')}: <span dir="ltr">{course.ownerId}</span>
        </p>
        {(course.ownerDisplayName || course.ownerEmail) && (
          <p className="break-all text-sm text-text">
            {course.ownerDisplayName && <SafeText value={course.ownerDisplayName} />}
            {course.ownerDisplayName && course.ownerEmail ? ' · ' : ''}
            {course.ownerEmail && <span dir="ltr">{course.ownerEmail}</span>}
          </p>
        )}
        {course.takedownReason && (
          <p className="text-sm text-danger-text">
            {t('operator.courses.takedownReason').replace('{reason}', course.takedownReason)}
          </p>
        )}
      </div>
    )
  }

  return (
    <WorkspaceLayout active="dashboard" dashboardMode>
      <main className="mx-auto w-full max-w-6xl space-y-6 px-4 py-6 sm:px-6">
        <header className="space-y-1">
          <h1 className="text-2xl font-bold text-text sm:text-3xl">{t('operator.title')}</h1>
          <p className="text-sm text-muted dark:text-muted">{t('operator.subtitle')}</p>
        </header>

        {access === 'loading' && (
          <Card className="p-8 text-center text-sm text-muted dark:text-muted">
            <p role="status">{t('common.loading')}</p>
          </Card>
        )}

        {access === 'denied' && (
          <Card className="space-y-3 p-8 text-center">
            <ShieldAlert
              size={28}
              strokeWidth={2}
              aria-hidden="true"
              className="mx-auto text-danger-text"
            />
            <h2 className="text-lg font-semibold text-text">{t('operator.deniedTitle')}</h2>
            <p className="mx-auto max-w-md text-sm text-muted dark:text-muted">
              {t('operator.deniedDescription')}
            </p>
            <Link
              href="/dashboard"
              className="inline-flex min-h-11 items-center justify-center rounded-md border border-border-strong bg-neutral-chip-bg px-4 py-2 text-sm font-medium text-text transition-colors hover:bg-surface-soft focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)] dark:bg-surface-soft"
            >
              {t('operator.backToDashboard')}
            </Link>
          </Card>
        )}

        {access === 'error' && (
          <Card className="space-y-3 p-8 text-center">
            <p role="alert" className="text-sm text-danger-text">
              {accessError}
            </p>
            <Button
              type="button"
              variant="secondary"
              className="min-h-11"
              onClick={() => window.location.reload()}
            >
              {t('common.retry')}
            </Button>
          </Card>
        )}

        {access === 'ready' && (
          <>
            <div className="flex flex-wrap items-center justify-between gap-3">
              <div role="tablist" aria-label={t('operator.title')} className="flex flex-wrap gap-2">
                {TABS.map((item) => (
                  <button
                    key={item}
                    type="button"
                    role="tab"
                    aria-selected={tab === item}
                    className={chipClass(tab === item)}
                    onClick={() => selectTab(item)}
                  >
                    {t(`operator.tabs.${item}`)}
                  </button>
                ))}
              </div>
              <Button
                type="button"
                variant="ghost"
                className="min-h-11"
                onClick={() => loadTab(tab)}
              >
                <RefreshCw size={16} strokeWidth={2} aria-hidden="true" className="me-1.5" />
                {t('operator.refresh')}
              </Button>
            </div>

            {notice && <OperatorNotice tone="success">{notice}</OperatorNotice>}
            {actionError && <OperatorNotice tone="danger">{actionError}</OperatorNotice>}

            {tab === 'applications' && (
              <section aria-labelledby="operator-applications-heading" className="space-y-4">
                <h2 id="operator-applications-heading" className="text-lg font-semibold text-text">
                  {t('operator.applications.title')}
                </h2>
                <div className="flex flex-wrap gap-2">
                  {APPLICATION_FILTERS.map((item) => (
                    <button
                      key={item}
                      type="button"
                      aria-pressed={filter === item}
                      className={chipClass(filter === item)}
                      onClick={() => selectFilter(item)}
                    >
                      {item === 'all'
                        ? t('operator.applications.filterAll')
                        : t(`operator.teacherStatus.${item}`)}
                    </button>
                  ))}
                </div>
                {applicationsLoading ? (
                  <Card className="p-8 text-center text-sm text-muted dark:text-muted">
                    <p role="status">{t('common.loading')}</p>
                  </Card>
                ) : applicationsError ? (
                  <Card className="space-y-3 p-8 text-center">
                    <p role="alert" className="text-sm text-danger-text">
                      {applicationsError}
                    </p>
                    <Button
                      type="button"
                      variant="secondary"
                      className="min-h-11"
                      onClick={() => void loadApplications(filter)}
                    >
                      {t('common.retry')}
                    </Button>
                  </Card>
                ) : applications.length === 0 ? (
                  <Card className="p-8 text-center text-sm text-muted dark:text-muted">
                    {t('operator.applications.empty')}
                  </Card>
                ) : (
                  <ul className="grid gap-3">
                    {applications.map((application) => {
                      const busy = busyId === application.applicationId
                      return (
                        <li key={application.applicationId}>
                          <Card className="space-y-4 p-4 sm:p-5">
                            <div className="flex flex-wrap items-start justify-between gap-3">
                              <div className="min-w-0 space-y-1.5">
                                <TeacherStatusBadge status={application.status} t={t} />
                                {(application.applicantDisplayName || application.applicantEmail) && (
                                  <p className="break-all text-sm font-medium text-text">
                                    {application.applicantDisplayName && (
                                      <SafeText value={application.applicantDisplayName} />
                                    )}
                                    {application.applicantDisplayName && application.applicantEmail
                                      ? ' · '
                                      : ''}
                                    {application.applicantEmail && (
                                      <span dir="ltr">{application.applicantEmail}</span>
                                    )}
                                  </p>
                                )}
                                <p className="break-all text-xs text-muted dark:text-muted">
                                  {t('operator.applications.teacherUserId')}:{' '}
                                  <span dir="ltr">{application.teacherUserId}</span>
                                </p>
                                <p className="text-sm text-muted dark:text-muted">
                                  {t('operator.applications.requestedAt')}:{' '}
                                  {formatOperatorDate(language, application.requestedAt)}
                                  {application.reviewedAt &&
                                    ` · ${t('operator.applications.reviewedAt')}: ${formatOperatorDate(language, application.reviewedAt)}`}
                                </p>
                                {application.decisionReason && (
                                  <p className="text-sm text-danger-text">
                                    {t('operator.applications.decisionReason')}:{' '}
                                    <SafeText value={application.decisionReason} />
                                  </p>
                                )}
                              </div>
                            </div>
                            {(application.status === 'pending' ||
                              application.status === 'approved') && (
                              <DecisionReasonField
                                id={`application-reason-${application.applicationId}`}
                                label={t('operator.applications.reasonLabel')}
                                placeholder={t('operator.applications.reasonPlaceholder')}
                                value={reasons[application.applicationId] ?? ''}
                                onChange={(value) =>
                                  setReasons((current) => ({
                                    ...current,
                                    [application.applicationId]: value,
                                  }))
                                }
                                disabled={busy}
                              />
                            )}
                            <div className="flex flex-wrap gap-2">
                              {application.status === 'pending' && (
                                <>
                                  <Button
                                    type="button"
                                    className="min-h-11"
                                    loading={busy}
                                    onClick={() => handleTeacherDecision(application, 'approve')}
                                  >
                                    {t('operator.applications.approve')}
                                  </Button>
                                  <Button
                                    type="button"
                                    variant="danger"
                                    className="min-h-11"
                                    loading={busy}
                                    onClick={() => handleTeacherDecision(application, 'reject')}
                                  >
                                    {t('operator.applications.reject')}
                                  </Button>
                                </>
                              )}
                              {application.status === 'approved' && (
                                <Button
                                  type="button"
                                  variant="danger"
                                  className="min-h-11"
                                  loading={busy}
                                  onClick={() => handleTeacherDecision(application, 'suspend')}
                                >
                                  {t('operator.applications.suspend')}
                                </Button>
                              )}
                              {application.status === 'suspended' && (
                                <Button
                                  type="button"
                                  className="min-h-11"
                                  loading={busy}
                                  onClick={() => handleTeacherDecision(application, 'reinstate')}
                                >
                                  {t('operator.applications.reinstate')}
                                </Button>
                              )}
                            </div>
                          </Card>
                        </li>
                      )
                    })}
                  </ul>
                )}
              </section>
            )}

            {tab === 'courses' && (
              <section aria-labelledby="operator-courses-heading" className="space-y-6">
                <div className="space-y-3">
                  <div className="space-y-1">
                    <h2 id="operator-courses-heading" className="text-lg font-semibold text-text">
                      {t('operator.courses.title')}
                    </h2>
                    <p className="text-sm text-muted dark:text-muted">
                      {t('operator.courses.description')}
                    </p>
                  </div>
                  {coursesLoading ? (
                    <Card className="p-8 text-center text-sm text-muted dark:text-muted">
                      <p role="status">{t('common.loading')}</p>
                    </Card>
                  ) : coursesError ? (
                    <Card className="space-y-3 p-8 text-center">
                      <p role="alert" className="text-sm text-danger-text">
                        {coursesError}
                      </p>
                      <Button
                        type="button"
                        variant="secondary"
                        className="min-h-11"
                        onClick={() => void loadCourses()}
                      >
                        {t('common.retry')}
                      </Button>
                    </Card>
                  ) : reviewCourses.length === 0 ? (
                    <Card className="p-8 text-center text-sm text-muted dark:text-muted">
                      {t('operator.courses.empty')}
                    </Card>
                  ) : (
                    <ul className="grid gap-3">
                      {reviewCourses.map((course) => {
                        const busy = busyId === course.courseId
                        const detail = details[course.courseId]
                        return (
                          <li key={course.courseId}>
                            <Card className="space-y-4 p-4 sm:p-5">
                              {renderCourseMeta(course)}
                              <DecisionReasonField
                                id={`course-reason-${course.courseId}`}
                                label={t('operator.courses.reasonLabel')}
                                placeholder={t('operator.courses.reasonPlaceholder')}
                                value={reasons[course.courseId] ?? ''}
                                onChange={(value) =>
                                  setReasons((current) => ({ ...current, [course.courseId]: value }))
                                }
                                disabled={busy}
                              />
                              <div className="flex flex-wrap gap-2">
                                <Button
                                  type="button"
                                  variant="secondary"
                                  className="min-h-11"
                                  loading={busyId === `details-${course.courseId}`}
                                  aria-expanded={Boolean(detail)}
                                  onClick={() => void toggleCourseDetails(course.courseId)}
                                >
                                  {detail
                                    ? t('operator.courses.hideDetails')
                                    : t('operator.courses.viewDetails')}
                                </Button>
                                <Button
                                  type="button"
                                  className="min-h-11"
                                  loading={busy}
                                  onClick={() => handleCourseDecision(course, 'approve')}
                                >
                                  {t('operator.courses.approvePublish')}
                                </Button>
                                <Button
                                  type="button"
                                  variant="danger"
                                  className="min-h-11"
                                  loading={busy}
                                  onClick={() => handleCourseDecision(course, 'reject')}
                                >
                                  {t('operator.courses.reject')}
                                </Button>
                              </div>
                              {detail && renderCourseDetail(detail)}
                            </Card>
                          </li>
                        )
                      })}
                    </ul>
                  )}
                </div>

                <div className="space-y-3">
                  <div className="space-y-1">
                    <h2 className="text-lg font-semibold text-text">
                      {t('operator.courses.lookupTitle')}
                    </h2>
                    <p className="text-sm text-muted dark:text-muted">
                      {t('operator.courses.lookupDescription')}
                    </p>
                  </div>
                  <Card className="space-y-4 p-4 sm:p-5">
                    <form
                      className="flex flex-wrap items-end gap-3"
                      onSubmit={(event) => void handleLookup(event)}
                    >
                      <FormField
                        id="operator-course-lookup"
                        label={t('operator.courses.lookupLabel')}
                        value={lookupId}
                        onChange={(event) => setLookupId(event.target.value)}
                        className="min-w-0 flex-1"
                        dir="ltr"
                        required
                        disabled={lookupLoading}
                      />
                      <Button type="submit" variant="secondary" className="min-h-11" loading={lookupLoading}>
                        <Search size={16} strokeWidth={2} aria-hidden="true" className="me-1.5" />
                        {t('operator.courses.lookupAction')}
                      </Button>
                    </form>
                    {lookup && (
                      <div className="space-y-4">
                        {renderCourseMeta(lookup.course)}
                        {(lookup.course.status === 'published' ||
                          lookup.course.status === 'unpublished') && (
                          <>
                            <DecisionReasonField
                              id={`lookup-reason-${lookup.course.courseId}`}
                              label={t('operator.courses.reasonLabel')}
                              placeholder={t('operator.courses.reasonPlaceholder')}
                              value={reasons[`lookup-${lookup.course.courseId}`] ?? ''}
                              onChange={(value) =>
                                setReasons((current) => ({
                                  ...current,
                                  [`lookup-${lookup.course.courseId}`]: value,
                                }))
                              }
                              disabled={busyId === `takedown-${lookup.course.courseId}`}
                            />
                            <Button
                              type="button"
                              variant="danger"
                              className="min-h-11"
                              loading={busyId === `takedown-${lookup.course.courseId}`}
                              onClick={handleTakedown}
                            >
                              {t('operator.courses.takedown')}
                            </Button>
                          </>
                        )}
                        {lookup.course.status === 'taken_down' && (
                          <Button
                            type="button"
                            className="min-h-11"
                            loading={busyId === `reinstate-${lookup.course.courseId}`}
                            onClick={handleReinstate}
                          >
                            {t('operator.courses.reinstate')}
                          </Button>
                        )}
                        {renderCourseDetail(lookup)}
                      </div>
                    )}
                  </Card>
                </div>
              </section>
            )}

            {tab === 'plans' && (
              <section aria-labelledby="operator-plans-heading" className="space-y-4">
                <div className="space-y-1">
                  <h2 id="operator-plans-heading" className="text-lg font-semibold text-text">
                    {t('operator.plans.title')}
                  </h2>
                  <p className="text-sm text-muted dark:text-muted">{t('operator.plans.description')}</p>
                </div>
                {plansLoading ? (
                  <Card className="p-8 text-center text-sm text-muted dark:text-muted">
                    <p role="status">{t('common.loading')}</p>
                  </Card>
                ) : plansError ? (
                  <Card className="space-y-3 p-8 text-center">
                    <p role="alert" className="text-sm text-danger-text">
                      {plansError}
                    </p>
                    <Button
                      type="button"
                      variant="secondary"
                      className="min-h-11"
                      onClick={() => void loadPlans()}
                    >
                      {t('common.retry')}
                    </Button>
                  </Card>
                ) : plans.length === 0 ? (
                  <Card className="p-8 text-center text-sm text-muted dark:text-muted">
                    {t('operator.plans.empty')}
                  </Card>
                ) : (
                  <div className="grid items-start gap-4 lg:grid-cols-3">
                    {plans.map((plan) => (
                      <PlanEditorCard
                        key={`${plan.code}-${plan.monthlyPricePiasters}-${plan.paidCourseLimit}-${plan.videoHourCapHours}-${plan.commissionRateBasisPoints}-${plan.isActive}`}
                        plan={plan}
                        saving={savingPlan === plan.code}
                        onSave={handleSavePlan}
                        t={t}
                      />
                    ))}
                  </div>
                )}
              </section>
            )}

            {tab === 'configuration' && (
              <section aria-labelledby="operator-configuration-heading" className="space-y-4">
                <div className="space-y-1">
                  <h2
                    id="operator-configuration-heading"
                    className="text-lg font-semibold text-text"
                  >
                    {t('operator.config.title')}
                  </h2>
                  <p className="text-sm text-muted dark:text-muted">{t('operator.config.description')}</p>
                </div>
                {configurationLoading ? (
                  <Card className="p-8 text-center text-sm text-muted dark:text-muted">
                    <p role="status">{t('common.loading')}</p>
                  </Card>
                ) : configurationError ? (
                  <Card className="space-y-3 p-8 text-center">
                    <p role="alert" className="text-sm text-danger-text">
                      {configurationError}
                    </p>
                    <Button
                      type="button"
                      variant="secondary"
                      className="min-h-11"
                      onClick={() => void loadConfiguration()}
                    >
                      {t('common.retry')}
                    </Button>
                  </Card>
                ) : configuration.length === 0 ? (
                  <Card className="p-8 text-center text-sm text-muted dark:text-muted">
                    {t('operator.config.empty')}
                  </Card>
                ) : (
                  <Card className="p-5 sm:p-6">
                    <ul className="divide-y divide-border">
                      {configuration.map((entry) => (
                        <ConfigurationRow
                          key={`${entry.key}-${String(entry.value)}-${entry.present}`}
                          entry={entry}
                          saving={savingConfigKey === entry.key}
                          onSave={handleSaveConfiguration}
                          t={t}
                        />
                      ))}
                    </ul>
                  </Card>
                )}
              </section>
            )}
          </>
        )}
      </main>
    </WorkspaceLayout>
  )
}
