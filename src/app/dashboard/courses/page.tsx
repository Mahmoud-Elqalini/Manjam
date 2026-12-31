'use client'

import Link from 'next/link'
import { useRouter } from 'next/navigation'
import { useCallback, useEffect, useState, type FormEvent } from 'react'
import { BookOpen, Clock, Plus } from 'lucide-react'
import { useTranslation } from '@/lib/i18n/use-translation'
import { Button } from '@/components/ui/button'
import { Card } from '@/components/ui/card'
import { WorkspaceLayout } from '@/components/shared/WorkspaceLayout'
import { SafeText } from '@/components/shared/SafeText'
import { createClient } from '@/lib/supabase/client'
import {
  createCourse,
  deriveCourseSetupSteps,
  deriveCreateEligibility,
  getRegistrationAgeStatus,
  type RegistrationAgeStatus,
  listMyCourses,
  submittedCourseIdFromSearch,
  type AuthoredCourse,
} from '@/lib/services/course-authoring-service'
import {
  CourseFormFields,
  CourseSetupStepper,
  CourseStatusBadge,
  courseErrorMessage,
  emptyCourseForm,
  formatCourseAccess,
  formatCoursePrice,
  formStateToCourseInput,
  type CourseFormState,
} from '@/components/courses/course-authoring-ui'
import {
  applyAsTeacher,
  getTeacherApplicationStatus,
  type OwnTeacherApplication,
} from '@/lib/services/operator-service'
import { TeacherApplicationCard, operatorErrorMessage } from '@/components/courses/operator-ui'

export default function MyCoursesPage() {
  const router = useRouter()
  const { t, language } = useTranslation()
  const [courses, setCourses] = useState<AuthoredCourse[]>([])
  const [loading, setLoading] = useState(true)
  const [loadError, setLoadError] = useState('')
  const [form, setForm] = useState<CourseFormState>(emptyCourseForm)
  const [creating, setCreating] = useState(false)
  const [createError, setCreateError] = useState('')
  // Teacher approval gates course creation (T008). Null until the status RPC
  // answers; approved publishers keep the existing create UI unchanged.
  const [teacherApplication, setTeacherApplication] = useState<OwnTeacherApplication | null>(null)
  const [ageStatus, setAgeStatus] = useState<RegistrationAgeStatus | null>(null)
  const [teacherStatusError, setTeacherStatusError] = useState('')
  const [ageStatusError, setAgeStatusError] = useState('')
  const [applying, setApplying] = useState(false)
  const [applyError, setApplyError] = useState('')
  const [applyNotice, setApplyNotice] = useState('')
  // Arriving from a first-course submit (?submitted=<courseId>): show the
  // in-review notice once. Read lazily on the client (the notice only
  // renders after loading, so server/client first paint still match).
  const [submittedCourseId] = useState<string | null>(() =>
    typeof window === 'undefined' ? null : submittedCourseIdFromSearch(window.location.search),
  )

  // Drop the param so a refresh does not repeat the notice.
  useEffect(() => {
    if (submittedCourseId) window.history.replaceState(null, '', '/dashboard/courses')
  }, [submittedCourseId])

  const load = useCallback(async () => {
    setLoading(true)
    setLoadError('')
    setTeacherStatusError('')
    setAgeStatusError('')
    try {
      const supabase = createClient()
      const { data: { user } } = await supabase.auth.getUser()
      if (!user) {
        router.replace('/login')
        return
      }
      const [myCourses, age, application] = await Promise.all([
        listMyCourses(supabase),
        getRegistrationAgeStatus(supabase).catch((error: unknown) => {
          setAgeStatusError(courseErrorMessage(t, error))
          return null
        }),
        getTeacherApplicationStatus(supabase).catch((error: unknown) => {
          setTeacherStatusError(operatorErrorMessage(t, error))
          return null
        }),
      ])
      setCourses(myCourses)
      setTeacherApplication(application)
      setAgeStatus(age)
    } catch (error) {
      setLoadError(courseErrorMessage(t, error))
    } finally {
      setLoading(false)
    }
  }, [router, t])

  useEffect(() => { void Promise.resolve().then(load) }, [load])

  async function handleCreate(event: FormEvent) {
    event.preventDefault()
    setCreating(true)
    setCreateError('')
    try {
      const supabase = createClient()
      const { data: { user } } = await supabase.auth.getUser()
      if (!user) {
        router.replace('/login')
        return
      }
      const created = await createCourse(supabase, formStateToCourseInput(form))
      router.push(`/dashboard/courses/${created.courseId}#step-lessons`)
    } catch (error) {
      setCreateError(courseErrorMessage(t, error))
      setCreating(false)
    }
  }

  async function handleApply() {
    const termsVersion = teacherApplication?.currentTermsVersion
    if (!termsVersion) return
    setApplying(true)
    setApplyError('')
    setApplyNotice('')
    try {
      const supabase = createClient()
      const { data: { user } } = await supabase.auth.getUser()
      if (!user) {
        router.replace('/login')
        return
      }
      await applyAsTeacher(supabase, termsVersion)
      setTeacherApplication(await getTeacherApplicationStatus(supabase))
      setApplyNotice(t('courses.teacherApply.submitted'))
    } catch (error) {
      setApplyError(operatorErrorMessage(t, error))
      // Terms may have rotated (or an application already exists): refresh
      // the status so the card shows the current version/state.
      try {
        setTeacherApplication(await getTeacherApplicationStatus(createClient()))
      } catch {
        // Keep the previous status; the apply error above is the message.
      }
    } finally {
      setApplying(false)
    }
  }

  const submittedCourse = submittedCourseId
    ? courses.find((course) => course.courseId === submittedCourseId)
    : undefined

  return (
    <WorkspaceLayout active="dashboard" dashboardMode>
      <main className="mx-auto w-full max-w-6xl space-y-6 px-4 py-6 sm:px-6">
        <header className="space-y-1">
          <h1 className="text-2xl font-bold text-text sm:text-3xl">{t('courses.title')}</h1>
          <p className="text-sm text-muted dark:text-muted">{t('courses.subtitle')}</p>
        </header>

        {submittedCourseId && !loading && (
          <p role="status" className="flex items-start gap-2 rounded-md border border-warning-border bg-warning-soft px-3 py-2 text-sm text-warning-text">
            <Clock size={16} strokeWidth={2} aria-hidden="true" className="mt-0.5 shrink-0" />
            {submittedCourse
              ? t('courses.notices.submittedForReview').replace('{title}', submittedCourse.title)
              : t('courses.notices.submittedForReviewGeneric')}
          </p>
        )}

        {loading ? (
          <Card className="p-8 text-center text-sm text-muted dark:text-muted">
            <p role="status">{t('common.loading')}</p>
          </Card>
        ) : teacherStatusError || ageStatusError ? (
          <Card className="space-y-3 p-8 text-center">
            <p role="alert" className="text-sm text-danger-text">
              {ageStatusError ? t('courses.eligibility.ageStatusError') : teacherStatusError}
            </p>
            <Button type="button" variant="secondary" className="min-h-11" onClick={() => void load()}>
              {t('common.retry')}
            </Button>
          </Card>
        ) : deriveCreateEligibility(ageStatus, teacherApplication?.status ?? null) === 'age_unverified' ||
            deriveCreateEligibility(ageStatus, teacherApplication?.status ?? null) === 'under_18' ? (
          <Card className="space-y-3 p-6 sm:p-8">
            <h2 className="text-lg font-semibold text-text">{t('courses.eligibility.title')}</h2>
            <p className="text-sm text-muted dark:text-muted">
              {deriveCreateEligibility(ageStatus, teacherApplication?.status ?? null) === 'under_18'
                ? t('courses.eligibility.under18')
                : t('courses.eligibility.ageUnverified')}
            </p>
            <Link
              href="/dashboard/account/age"
              className="inline-flex min-h-11 items-center justify-center rounded-md bg-primary px-4 py-2 text-sm font-medium text-on-primary transition-colors hover:bg-primary-hover focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)]"
            >
              {t('courses.eligibility.action')}
            </Link>
          </Card>
        ) : teacherApplication && teacherApplication.status !== 'approved' ? (
          <TeacherApplicationCard
            key={`${teacherApplication.status}-${teacherApplication.currentTermsVersion ?? ''}`}
            application={teacherApplication}
            language={language}
            applying={applying}
            error={applyError}
            notice={applyNotice}
            onApply={() => void handleApply()}
            t={t}
          />
        ) : (
        <div className="grid items-start gap-6 lg:grid-cols-[minmax(0,1fr)_300px]">
          <Card className="min-w-0 space-y-4 p-5 sm:p-6">
          <div className="space-y-1">
            <h2 className="text-lg font-semibold text-text">{t('courses.createTitle')}</h2>
            <p className="text-sm text-muted dark:text-muted">{t('courses.createDescription')}</p>
          </div>
          <form className="space-y-4" onSubmit={(event) => void handleCreate(event)}>
            <CourseFormFields idPrefix="create-course" value={form} onChange={setForm} disabled={creating} t={t} />
            {createError && (
              <p role="alert" className="rounded-md border border-danger-border bg-danger-soft px-3 py-2 text-sm text-danger-text">
                {createError}
              </p>
            )}
            <Button type="submit" loading={creating} className="min-h-11">
              <Plus size={16} strokeWidth={2} aria-hidden="true" className="me-1.5" />
              {t('courses.createAction')}
            </Button>
          </form>
          </Card>
          <aside className="order-first lg:sticky lg:top-24 lg:order-none">
            <CourseSetupStepper
              steps={deriveCourseSetupSteps(null, []).steps}
              activeStep="details"
              t={t}
            />
          </aside>
        </div>
        )}

        <section aria-labelledby="my-courses-heading" className="space-y-3">
          <h2 id="my-courses-heading" className="text-lg font-semibold text-text">{t('courses.myCourses')}</h2>
          {loading ? (
            <Card className="p-8 text-center text-sm text-muted dark:text-muted">
              <p role="status">{t('common.loading')}</p>
            </Card>
          ) : loadError ? (
            <Card className="space-y-3 p-8 text-center">
              <p role="alert" className="text-sm text-danger-text">{loadError}</p>
              <Button type="button" variant="secondary" className="min-h-11" onClick={() => void load()}>
                {t('common.retry')}
              </Button>
            </Card>
          ) : courses.length === 0 ? (
            <Card className="space-y-2 p-8 text-center">
              <BookOpen size={24} strokeWidth={2} aria-hidden="true" className="mx-auto text-primary-text" />
              <p className="font-semibold text-text">{t('courses.emptyTitle')}</p>
              <p className="text-sm text-muted dark:text-muted">
                {teacherApplication && teacherApplication.status !== 'approved'
                  ? t('courses.teacherApply.description')
                  : t('courses.emptyDescription')}
              </p>
            </Card>
          ) : (
            <ul className="grid gap-3">
              {courses.map((course) => (
                <li key={course.courseId}>
                  <Card className="flex flex-wrap items-center justify-between gap-3 p-4 sm:p-5">
                    <div className="min-w-0 space-y-1.5">
                      <div className="flex flex-wrap items-center gap-2">
                        <Link
                          href={`/dashboard/courses/${course.courseId}`}
                          className="text-base font-semibold text-text hover:text-primary-text focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)]"
                        >
                          <SafeText value={course.title} />
                        </Link>
                        <CourseStatusBadge status={course.status} t={t} />
                      </div>
                      <p className="text-sm text-muted dark:text-muted">
                        {formatCoursePrice(t, language, course.pricePiasters)}
                        {' · '}
                        {formatCourseAccess(t, course)}
                      </p>
                      {course.firstCourseRejectionReason && (
                        <p role="alert" className="rounded-md border border-danger-border bg-danger-soft px-3 py-2 text-sm text-danger-text">
                          {t('courses.notices.rejectionReason')}{' '}
                          <SafeText value={course.firstCourseRejectionReason} />
                        </p>
                      )}
                      {course.status === 'in_review' && (
                        <p className="flex items-start gap-1.5 text-sm text-warning-text">
                          <Clock size={16} strokeWidth={2} aria-hidden="true" className="mt-0.5 shrink-0" />
                          {t('courses.notices.inReviewHint')}
                        </p>
                      )}
                    </div>
                    <Link
                      href={`/dashboard/courses/${course.courseId}`}
                      className="inline-flex min-h-11 items-center justify-center rounded-md border border-border-strong bg-neutral-chip-bg px-4 py-2 text-sm font-medium text-text transition-colors hover:bg-surface-soft focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)] dark:bg-surface-soft"
                    >
                      {t('courses.openCourse')}
                    </Link>
                  </Card>
                </li>
              ))}
            </ul>
          )}
        </section>
      </main>
    </WorkspaceLayout>
  )
}
