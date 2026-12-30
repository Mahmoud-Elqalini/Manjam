'use client'

import Link from 'next/link'
import { useParams, useRouter } from 'next/navigation'
import { useCallback, useEffect, useState, type FormEvent, type ReactNode } from 'react'
import {
  AlertTriangle,
  ArrowDown,
  ArrowLeft,
  ArrowUp,
  Check,
  CheckCircle2,
  ChevronDown,
  Circle,
  Image as ImageIcon,
  Plus,
  ShieldAlert,
  Trash2,
} from 'lucide-react'
import { useTranslation } from '@/lib/i18n/use-translation'
import { Button } from '@/components/ui/button'
import { Card } from '@/components/ui/card'
import { FormField } from '@/components/ui/form-field'
import { WorkspaceLayout } from '@/components/shared/WorkspaceLayout'
import { SafeText } from '@/components/shared/SafeText'
import { createClient } from '@/lib/supabase/client'
import {
  courseReadiness,
  courseSetupStepFromHash,
  deriveCourseSetupSteps,
  resolveActiveCourseSetupStep,
  createLesson,
  deleteLesson,
  getMyCourse,
  reorderLessons,
  softDeleteCourse,
  transitionCourse,
  updateCourse,
  updateLesson,
  type AuthoredCourse,
  type AuthoredLesson,
  type CourseSetupStep,
  type CourseSetupStepId,
} from '@/lib/services/course-authoring-service'
import {
  COURSE_TEXTAREA_CLASS,
  CourseFormFields,
  CourseSetupStepper,
  CourseStatusBadge,
  courseErrorMessage,
  courseToFormState,
  emptyCourseForm,
  formatCourseAccess,
  formatCoursePrice,
  formStateToCourseInput,
  type CourseFormState,
} from '@/components/courses/course-authoring-ui'

type LifecycleAction = 'submit' | 'withdraw' | 'unpublish' | 'republish'

const LIFECYCLE_BY_STATUS: Record<string, { action: LifecycleAction; labelKey: string } | undefined> = {
  draft: { action: 'submit', labelKey: 'courses.actions.submit' },
  in_review: { action: 'withdraw', labelKey: 'courses.actions.withdraw' },
  published: { action: 'unpublish', labelKey: 'courses.actions.unpublish' },
  unpublished: { action: 'republish', labelKey: 'courses.actions.republish' },
}

const BACK_BUTTON_CLASS =
  'inline-flex min-h-11 items-center gap-2 rounded-md border border-border-strong bg-neutral-chip-bg px-4 py-2 text-sm font-medium text-text transition-colors hover:bg-surface-soft focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)] dark:bg-surface-soft'

const ICON_BUTTON_CLASS =
  'inline-flex min-h-11 min-w-11 items-center justify-center rounded-md border border-border-strong bg-neutral-chip-bg text-text transition-colors hover:bg-surface-soft focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-[var(--color-primary)] disabled:pointer-events-none disabled:opacity-50 dark:bg-surface-soft'

/**
 * One setup step as an accordion section. Only the active step renders its
 * body; the others collapse to a header (check/number, title, summary line,
 * chevron) that reopens them on click. The summary card above already shows
 * the entered data, so a finished step does not repeat its form.
 */
function CourseStepSection({
  step,
  index,
  active,
  summary,
  onSelect,
  t,
  children,
}: {
  step: CourseSetupStep
  index: number
  active: boolean
  summary: string
  onSelect: (step: CourseSetupStepId) => void
  t: (key: string) => string
  children: ReactNode
}) {
  const complete = step.state === 'complete'
  return (
    <Card id={`step-${step.id}`} className="scroll-mt-24 overflow-hidden">
      <h2>
        <button
          type="button"
          aria-expanded={active}
          aria-controls={`step-${step.id}-body`}
          onClick={() => onSelect(step.id)}
          className={`flex min-h-11 w-full items-center gap-3 px-5 py-4 text-start transition-colors hover:bg-surface-soft focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-inset focus-visible:ring-[var(--color-primary)] sm:px-6 ${active ? 'bg-primary-soft' : ''}`}
        >
          <span
            aria-hidden="true"
            className={`flex h-8 w-8 shrink-0 items-center justify-center rounded-full border-2 text-sm font-semibold ${
              complete
                ? 'border-success-text bg-success-soft text-success-text'
                : active
                  ? 'border-primary-text bg-surface text-primary-text'
                  : 'border-border-strong bg-surface text-muted dark:text-muted'
            }`}
          >
            {complete ? <Check size={16} strokeWidth={2} /> : index + 1}
          </span>
          <span className="min-w-0 flex-1">
            <span className="block truncate text-base font-semibold text-text sm:text-lg">
              {t(`courses.steps.${step.id}`)}
            </span>
            <span className="block truncate text-sm text-muted dark:text-muted">{summary}</span>
          </span>
          <span className="sr-only">
            {complete ? t('courses.steps.completed') : active ? t('courses.steps.current') : t('courses.steps.upcoming')}
          </span>
          <ChevronDown
            size={20}
            strokeWidth={2}
            aria-hidden="true"
            className={`shrink-0 text-muted transition-transform duration-150 motion-reduce:transition-none dark:text-muted ${active ? 'rotate-180' : ''}`}
          />
        </button>
      </h2>
      {active && (
        <div id={`step-${step.id}-body`} className="space-y-4 border-t border-border px-5 py-5 sm:px-6">
          {children}
        </div>
      )}
    </Card>
  )
}

export default function CourseDetailPage() {
  const { courseId } = useParams<{ courseId: string }>()
  const router = useRouter()
  const { t, language } = useTranslation()
  const [course, setCourse] = useState<AuthoredCourse | null>(null)
  const [lessons, setLessons] = useState<AuthoredLesson[]>([])
  const [form, setForm] = useState<CourseFormState>(emptyCourseForm)
  const [loading, setLoading] = useState(true)
  const [loadError, setLoadError] = useState('')
  const [error, setError] = useState('')
  const [notice, setNotice] = useState('')
  const [busy, setBusy] = useState('')
  const [newLessonTitle, setNewLessonTitle] = useState('')
  const [newLessonDescription, setNewLessonDescription] = useState('')
  const [editingLessonId, setEditingLessonId] = useState<string | null>(null)
  const [editLessonTitle, setEditLessonTitle] = useState('')
  const [editLessonDescription, setEditLessonDescription] = useState('')
  const [activeStep, setActiveStep] = useState<CourseSetupStepId>('lessons')

  const load = useCallback(async () => {
    setLoading(true)
    setLoadError('')
    try {
      const supabase = createClient()
      const { data: { user } } = await supabase.auth.getUser()
      if (!user) {
        router.replace('/login')
        return
      }
      const result = await getMyCourse(supabase, courseId)
      setCourse(result.course)
      setLessons(result.lessons.slice().sort((a, b) => a.position - b.position))
      setForm(courseToFormState(result.course))
      const derived = deriveCourseSetupSteps(result.course, result.lessons)
      setActiveStep(resolveActiveCourseSetupStep(window.location.hash, derived.currentStep))
    } catch (loadFailure) {
      setLoadError(courseErrorMessage(t, loadFailure))
    } finally {
      setLoading(false)
    }
  }, [courseId, router, t])

  useEffect(() => { void Promise.resolve().then(load) }, [load])

  // Back/forward or a pasted #step-<id> link switches the open step.
  useEffect(() => {
    const onHashChange = () => {
      const step = courseSetupStepFromHash(window.location.hash)
      if (step) setActiveStep(step)
    }
    window.addEventListener('hashchange', onHashChange)
    return () => window.removeEventListener('hashchange', onHashChange)
  }, [])

  const locked = course?.status === 'in_review' || course?.status === 'taken_down'
  // DB restricts lesson writes to draft/unpublished; published courses
  // must be unpublished before lessons change (review of dfa7daa).
  const lessonsLocked = locked || course?.status === 'published'

  async function run(key: string, work: () => Promise<void>) {
    setBusy(key)
    setError('')
    setNotice('')
    try {
      await work()
    } catch (workError) {
      setError(courseErrorMessage(t, workError))
    } finally {
      setBusy('')
    }
  }

  async function handleSave(event: FormEvent) {
    event.preventDefault()
    if (!course || locked) return
    await run('save', async () => {
      const updated = await updateCourse(createClient(), course.courseId, formStateToCourseInput(form))
      setCourse(updated)
      setForm(courseToFormState(updated))
      setNotice(t('courses.saved'))
      handleSelectStep('lessons')
    })
  }

  async function handleLifecycle(action: LifecycleAction) {
    if (!course) return
    await run(`lifecycle-${action}`, async () => {
      const updated = await transitionCourse(createClient(), course.courseId, action)
      // First-course submit lands in operator review: editing is locked and
      // there is nothing left to do here, so return to the course list,
      // which shows the in-review status and explains what happens next.
      // A later course publishes directly and stays with a success notice.
      if (action === 'submit' && updated.status === 'in_review') {
        router.push(`/dashboard/courses?submitted=${encodeURIComponent(updated.courseId)}`)
        return
      }
      setCourse(updated)
      setForm(courseToFormState(updated))
      setNotice(t(`courses.notices.${action}Done`))
    })
  }

  async function handleDeleteCourse() {
    if (!course || course.status === 'published') return
    if (!window.confirm(t('courses.actions.deleteConfirm'))) return
    await run('delete-course', async () => {
      await softDeleteCourse(createClient(), course.courseId)
      router.push('/dashboard/courses')
    })
  }

  async function handleAddLesson(event: FormEvent) {
    event.preventDefault()
    if (!course || lessonsLocked) return
    await run('add-lesson', async () => {
      const lesson = await createLesson(
        createClient(),
        course.courseId,
        newLessonTitle.trim(),
        newLessonDescription.trim(),
      )
      setLessons((current) => [...current, lesson].sort((a, b) => a.position - b.position))
      setNewLessonTitle('')
      setNewLessonDescription('')
    })
  }

  function startEditLesson(lesson: AuthoredLesson) {
    setEditingLessonId(lesson.lessonId)
    setEditLessonTitle(lesson.title)
    setEditLessonDescription(lesson.description ?? '')
  }

  async function handleSaveLesson(event: FormEvent, lessonId: string) {
    event.preventDefault()
    await run(`edit-lesson-${lessonId}`, async () => {
      const updated = await updateLesson(
        createClient(),
        lessonId,
        editLessonTitle.trim(),
        editLessonDescription.trim(),
      )
      setLessons((current) => current.map((lesson) => (lesson.lessonId === lessonId ? updated : lesson)))
      setEditingLessonId(null)
    })
  }

  async function handleDeleteLesson(lesson: AuthoredLesson) {
    if (!window.confirm(t('courses.lessons.deleteConfirm').replace('{title}', lesson.title))) return
    await run(`delete-lesson-${lesson.lessonId}`, async () => {
      await deleteLesson(createClient(), lesson.lessonId)
      setLessons((current) => current.filter((item) => item.lessonId !== lesson.lessonId))
      if (editingLessonId === lesson.lessonId) setEditingLessonId(null)
    })
  }

  async function handleMoveLesson(index: number, direction: -1 | 1) {
    if (!course || lessonsLocked) return
    const target = index + direction
    if (target < 0 || target >= lessons.length) return
    const previous = lessons
    const next = lessons.slice()
    const [moved] = next.splice(index, 1)
    next.splice(target, 0, moved)
    setLessons(next)
    setBusy('reorder-lessons')
    setError('')
    try {
      await reorderLessons(createClient(), course.courseId, next.map((lesson) => lesson.lessonId))
    } catch (reorderError) {
      setLessons(previous)
      setError(courseErrorMessage(t, reorderError))
    } finally {
      setBusy('')
    }
  }

  function handleSelectStep(step: CourseSetupStepId) {
    setActiveStep(step)
    window.history.replaceState(null, '', `#step-${step}`)
    requestAnimationFrame(() => {
      document.getElementById(`step-${step}`)?.scrollIntoView({ behavior: 'smooth', block: 'start' })
    })
  }

  if (loading) {
    return (
      <WorkspaceLayout active="dashboard" dashboardMode>
        <main className="mx-auto w-full max-w-5xl px-4 py-6 sm:px-6">
          <Card className="p-8 text-center text-sm text-muted dark:text-muted">
            <p role="status">{t('common.loading')}</p>
          </Card>
        </main>
      </WorkspaceLayout>
    )
  }

  if (loadError || !course) {
    return (
      <WorkspaceLayout active="dashboard" dashboardMode>
        <main className="mx-auto w-full max-w-5xl space-y-4 px-4 py-6 sm:px-6">
          <Link href="/dashboard/courses" className={BACK_BUTTON_CLASS}>
            <ArrowLeft size={16} strokeWidth={2} aria-hidden="true" className="rtl:-scale-x-100" />
            {t('courses.backToCourses')}
          </Link>
          <Card className="space-y-3 p-8 text-center">
            <p role="alert" className="text-sm text-danger-text">{loadError || t('courses.errors.course_not_found')}</p>
            <Button type="button" variant="secondary" className="min-h-11" onClick={() => void load()}>
              {t('common.retry')}
            </Button>
          </Card>
        </main>
      </WorkspaceLayout>
    )
  }

  const lifecycle = LIFECYCLE_BY_STATUS[course.status]
  const { hasLesson } = courseReadiness(course, lessons)
  const { steps } = deriveCourseSetupSteps(course, lessons)
  const stepById = (id: CourseSetupStepId) => steps.find((step) => step.id === id) ?? steps[0]
  const stepSummaries: Record<CourseSetupStepId, string> = {
    details: `${formatCoursePrice(t, language, course.pricePiasters)} · ${formatCourseAccess(t, course)}`,
    lessons: t('courses.steps.lessonsCount').replace('{count}', String(lessons.length)),
    cover: t('courses.steps.coverHint'),
    review: t(`courses.status.${course.status}`),
  }

  return (
    <WorkspaceLayout active="dashboard" dashboardMode>
      <main className="mx-auto w-full max-w-6xl space-y-6 px-4 py-6 sm:px-6">
        <header className="space-y-4">
          <Link href="/dashboard/courses" className={BACK_BUTTON_CLASS}>
            <ArrowLeft size={16} strokeWidth={2} aria-hidden="true" className="rtl:-scale-x-100" />
            {t('courses.backToCourses')}
          </Link>
          <Card className="space-y-3 p-5 sm:p-6">
            <p className="text-xs font-semibold uppercase tracking-wide text-primary-text">
              {t('courses.steps.summary')}
            </p>
            <div className="flex flex-wrap items-center gap-3">
              <h1 className="min-w-0 text-2xl font-bold text-text sm:text-3xl"><SafeText value={course.title} /></h1>
              <CourseStatusBadge status={course.status} t={t} />
            </div>
            <dl className="flex flex-wrap gap-x-8 gap-y-2 text-sm">
              <div className="flex items-center gap-2">
                <dt className="text-muted dark:text-muted">{t('courses.fields.price')}</dt>
                <dd className="font-semibold text-text">{formatCoursePrice(t, language, course.pricePiasters)}</dd>
              </div>
              <div className="flex items-center gap-2">
                <dt className="text-muted dark:text-muted">{t('courses.fields.accessMonths')}</dt>
                <dd className="font-semibold text-text">{formatCourseAccess(t, course)}</dd>
              </div>
              <div className="flex items-center gap-2">
                <dt className="text-muted dark:text-muted">{t('courses.lessons.title')}</dt>
                <dd className="font-semibold text-text">
                  {t('courses.steps.lessonsCount').replace('{count}', String(lessons.length))}
                </dd>
              </div>
            </dl>
          </Card>
        </header>

        {course.status === 'in_review' && (
          <p role="status" className="flex items-start gap-2 rounded-md border border-warning-border bg-warning-soft px-3 py-2 text-sm text-warning-text">
            <AlertTriangle size={16} strokeWidth={2} aria-hidden="true" className="mt-0.5 shrink-0" />
            {t('courses.notices.inReviewLocked')}
          </p>
        )}
        {course.status === 'taken_down' && (
          <div role="alert" className="space-y-1 rounded-md border border-danger-border bg-danger-soft px-3 py-2 text-sm text-danger-text">
            <p className="flex items-start gap-2">
              <ShieldAlert size={16} strokeWidth={2} aria-hidden="true" className="mt-0.5 shrink-0" />
              {t('courses.notices.takenDownLocked')}
            </p>
            {course.takedownReason && (
              <p className="ps-6">{t('courses.notices.takenDownReason').replace('{reason}', course.takedownReason)}</p>
            )}
          </div>
        )}
        {error && (
          <p role="alert" className="rounded-md border border-danger-border bg-danger-soft px-3 py-2 text-sm text-danger-text">
            {error}
          </p>
        )}
        {notice && (
          <p role="status" className="rounded-md border border-success-border bg-success-soft px-3 py-2 text-sm text-success-text">
            {notice}
          </p>
        )}

        <div className="grid items-start gap-6 lg:grid-cols-[minmax(0,1fr)_300px]">
          <div className="min-w-0 space-y-6">
        <CourseStepSection
          step={stepById('details')}
          index={0}
          active={activeStep === 'details'}
          summary={stepSummaries.details}
          onSelect={handleSelectStep}
          t={t}
        >
          <p className="text-sm text-muted dark:text-muted">{t('courses.steps.detailsHint')}</p>
          <form className="space-y-4" onSubmit={(event) => void handleSave(event)}>
            <CourseFormFields idPrefix="edit-course" value={form} onChange={setForm} disabled={locked || busy === 'save'} t={t} />
            {locked ? (
              <Button type="button" variant="secondary" className="min-h-11" onClick={() => handleSelectStep('lessons')}>
                {t('courses.steps.continueToLessons')}
              </Button>
            ) : (
              <Button type="submit" loading={busy === 'save'} className="min-h-11">
                {t('courses.steps.saveAndContinueToLessons')}
              </Button>
            )}
          </form>
        </CourseStepSection>


        <CourseStepSection
          step={stepById('lessons')}
          index={1}
          active={activeStep === 'lessons'}
          summary={stepSummaries.lessons}
          onSelect={handleSelectStep}
          t={t}
        >
          <p className="text-sm text-muted dark:text-muted">{t('courses.lessons.subtitle')}</p>
          {course.status === 'published' && (
            <p role="status" className="rounded-md border border-warning-border bg-warning-soft px-3 py-2 text-sm text-warning-text">
              {t('courses.lessons.publishedLocked')}
            </p>
          )}

          {lessons.length === 0 ? (
            <Card className="p-6 text-center text-sm text-muted dark:text-muted">{t('courses.lessons.empty')}</Card>
          ) : (
            <ol className="grid gap-3">
              {lessons.map((lesson, index) => (
                <li key={lesson.lessonId}>
                  <Card className="space-y-3 p-4 sm:p-5">
                    {editingLessonId === lesson.lessonId ? (
                      <form className="space-y-3" onSubmit={(event) => void handleSaveLesson(event, lesson.lessonId)}>
                        <FormField
                          id={`lesson-title-${lesson.lessonId}`}
                          label={t('courses.lessons.lessonTitle')}
                          value={editLessonTitle}
                          onChange={(event) => setEditLessonTitle(event.target.value)}
                          maxLength={200}
                          required
                          disabled={lessonsLocked}
                        />
                        <div className="space-y-2">
                          <label htmlFor={`lesson-description-${lesson.lessonId}`} className="text-sm font-medium leading-none text-text">
                            {t('courses.lessons.lessonDescription')}
                          </label>
                          <textarea
                            id={`lesson-description-${lesson.lessonId}`}
                            className={COURSE_TEXTAREA_CLASS}
                            value={editLessonDescription}
                            onChange={(event) => setEditLessonDescription(event.target.value)}
                            maxLength={10000}
                            rows={3}
                            disabled={lessonsLocked}
                          />
                        </div>
                        <div className="flex flex-wrap gap-2">
                          <Button type="submit" loading={busy === `edit-lesson-${lesson.lessonId}`} disabled={lessonsLocked} className="min-h-11">
                            {t('courses.lessons.save')}
                          </Button>
                          <Button type="button" variant="secondary" className="min-h-11" onClick={() => setEditingLessonId(null)}>
                            {t('common.cancel')}
                          </Button>
                        </div>
                      </form>
                    ) : (
                      <div className="flex flex-wrap items-start justify-between gap-3">
                        <div className="min-w-0 space-y-1">
                          <p className="font-semibold text-text">
                            <span className="me-2 text-sm text-muted dark:text-muted">{index + 1}.</span>
                            <SafeText value={lesson.title} />
                          </p>
                          {lesson.description && (
                            <p className="line-clamp-2 text-sm text-muted dark:text-muted"><SafeText value={lesson.description} /></p>
                          )}
                        </div>
                        <div className="flex flex-wrap items-center gap-2">
                          <button
                            type="button"
                            className={ICON_BUTTON_CLASS}
                            aria-label={t('courses.lessons.moveUp').replace('{title}', lesson.title)}
                            disabled={lessonsLocked || index === 0 || busy === 'reorder-lessons'}
                            onClick={() => void handleMoveLesson(index, -1)}
                          >
                            <ArrowUp size={16} strokeWidth={2} aria-hidden="true" />
                          </button>
                          <button
                            type="button"
                            className={ICON_BUTTON_CLASS}
                            aria-label={t('courses.lessons.moveDown').replace('{title}', lesson.title)}
                            disabled={lessonsLocked || index === lessons.length - 1 || busy === 'reorder-lessons'}
                            onClick={() => void handleMoveLesson(index, 1)}
                          >
                            <ArrowDown size={16} strokeWidth={2} aria-hidden="true" />
                          </button>
                          <Button type="button" variant="secondary" className="min-h-11" disabled={lessonsLocked} onClick={() => startEditLesson(lesson)}>
                            {t('common.edit')}
                          </Button>
                          <Button
                            type="button"
                            variant="danger"
                            className="min-h-11"
                            loading={busy === `delete-lesson-${lesson.lessonId}`}
                            disabled={lessonsLocked}
                            onClick={() => void handleDeleteLesson(lesson)}
                          >
                            <Trash2 size={16} strokeWidth={2} aria-hidden="true" className="me-1.5" />
                            {t('common.delete')}
                          </Button>
                        </div>
                      </div>
                    )}
                  </Card>
                </li>
              ))}
            </ol>
          )}

          <Card className="space-y-4 p-5 sm:p-6">
            <h3 className="text-base font-semibold text-text">{t('courses.lessons.addTitle')}</h3>
            <form className="space-y-3" onSubmit={(event) => void handleAddLesson(event)}>
              <FormField
                id="new-lesson-title"
                label={t('courses.lessons.lessonTitle')}
                value={newLessonTitle}
                onChange={(event) => setNewLessonTitle(event.target.value)}
                placeholder={t('courses.lessons.lessonTitlePlaceholder')}
                maxLength={200}
                required
                disabled={lessonsLocked}
              />
              <div className="space-y-2">
                <label htmlFor="new-lesson-description" className="text-sm font-medium leading-none text-text">
                  {t('courses.lessons.lessonDescription')}
                </label>
                <textarea
                  id="new-lesson-description"
                  className={COURSE_TEXTAREA_CLASS}
                  value={newLessonDescription}
                  onChange={(event) => setNewLessonDescription(event.target.value)}
                  placeholder={t('courses.lessons.lessonDescriptionPlaceholder')}
                  maxLength={10000}
                  rows={3}
                  disabled={lessonsLocked}
                />
              </div>
              <Button type="submit" loading={busy === 'add-lesson'} disabled={lessonsLocked} className="min-h-11">
                <Plus size={16} strokeWidth={2} aria-hidden="true" className="me-1.5" />
                {t('courses.lessons.add')}
              </Button>
            </form>
          </Card>
          {hasLesson && (
            <Button type="button" variant="secondary" className="min-h-11" onClick={() => handleSelectStep('cover')}>
              {t('courses.steps.continueToCover')}
            </Button>
          )}
        </CourseStepSection>

        <CourseStepSection
          step={stepById('cover')}
          index={2}
          active={activeStep === 'cover'}
          summary={stepSummaries.cover}
          onSelect={handleSelectStep}
          t={t}
        >
          <p className="flex items-start gap-2 text-sm text-muted dark:text-muted">
            <ImageIcon size={16} strokeWidth={2} aria-hidden="true" className="mt-0.5 shrink-0" />
            {t('courses.readiness.coverPending')}
          </p>
          <Button type="button" variant="secondary" className="min-h-11" onClick={() => handleSelectStep('review')}>
            {t('courses.steps.continueToReview')}
          </Button>
        </CourseStepSection>

        <CourseStepSection
          step={stepById('review')}
          index={3}
          active={activeStep === 'review'}
          summary={stepSummaries.review}
          onSelect={handleSelectStep}
          t={t}
        >
          <p className="text-sm text-muted dark:text-muted">{t('courses.steps.reviewHint')}</p>
          <h3 className="text-base font-semibold text-text">{t('courses.readiness.title')}</h3>
          <ul className="space-y-2 text-sm">
            <li className="flex items-start gap-2">
              {hasLesson
                ? <CheckCircle2 size={16} strokeWidth={2} aria-hidden="true" className="mt-0.5 shrink-0 text-success-text" />
                : <Circle size={16} strokeWidth={2} aria-hidden="true" className="mt-0.5 shrink-0 text-muted" />}
              <span className="text-text">{hasLesson ? t('courses.readiness.lessonReady') : t('courses.readiness.lessonMissing')}</span>
            </li>
            <li className="flex items-start gap-2">
              <ImageIcon size={16} strokeWidth={2} aria-hidden="true" className="mt-0.5 shrink-0 text-muted" />
              <span className="text-text">
                {t('courses.readiness.coverTitle')}
                <span className="block text-muted dark:text-muted">{t('courses.readiness.coverPending')}</span>
              </span>
            </li>
          </ul>
          <div className="flex flex-wrap items-center gap-3">
            {lifecycle && (
              <Button
                type="button"
                loading={busy === `lifecycle-${lifecycle.action}`}
                className="min-h-11"
                onClick={() => void handleLifecycle(lifecycle.action)}
              >
                {t(lifecycle.labelKey)}
              </Button>
            )}
            <Button
              type="button"
              variant="danger"
              className="min-h-11"
              loading={busy === 'delete-course'}
              disabled={course.status === 'published'}
              onClick={() => void handleDeleteCourse()}
            >
              <Trash2 size={16} strokeWidth={2} aria-hidden="true" className="me-1.5" />
              {t('courses.actions.delete')}
            </Button>
          </div>
          {course.status === 'published' && (
            <p className="text-sm text-muted dark:text-muted">{t('courses.actions.deleteDisabledPublished')}</p>
          )}
        </CourseStepSection>
          </div>
          <aside className="order-first lg:sticky lg:top-24 lg:order-none">
            <CourseSetupStepper steps={steps} activeStep={activeStep} onSelect={handleSelectStep} t={t} />
          </aside>
        </div>
      </main>
    </WorkspaceLayout>
  )
}
