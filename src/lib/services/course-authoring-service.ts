import type { SupabaseClient } from '@supabase/supabase-js'

/**
 * Course authoring service (spec 008, T009).
 *
 * RPC-only: every operation goes through the SECURITY DEFINER functions in
 * migrations 0027/0031, which derive the actor from auth.uid() and enforce
 * ownership, teacher approval, and lifecycle rules server-side. This module
 * never touches tables directly; it only maps the jsonb envelopes
 * ({ ok: true, ... } / { ok: false, error_code }) to typed results.
 */

export type CourseStatus = 'draft' | 'in_review' | 'published' | 'unpublished' | 'taken_down'

export type CourseTransitionAction = 'submit' | 'publish' | 'unpublish' | 'republish' | 'withdraw'

export interface AuthoredCourse {
  courseId: string
  ownerId: string
  linkedGroupId: string | null
  title: string
  description: string | null
  pricePiasters: number
  currency: string
  accessDurationMonths: number | null
  unlimitedAccess: boolean
  status: CourseStatus
  firstCourseReviewedAt: string | null
  publishedAt: string | null
  takenDownAt: string | null
  takedownReason: string | null
  deletedAt: string | null
  createdAt: string
  updatedAt: string
}

export interface AuthoredLesson {
  lessonId: string
  courseId: string
  title: string
  description: string | null
  position: number
  createdAt: string | null
  updatedAt: string | null
}

export interface CourseInput {
  title: string
  description: string | null
  pricePiasters: number
  accessDurationMonths: number | null
  unlimitedAccess: boolean
  linkedGroupId?: string | null
}

export class CourseAuthoringError extends Error {
  readonly code: string

  constructor(code: string) {
    super(code)
    this.name = 'CourseAuthoringError'
    this.code = code
  }
}

// ---------------------------------------------------------------------------
// Markdown validation
// ---------------------------------------------------------------------------

export type CourseMarkdownErrorCode =
  | 'markdown_links_not_allowed'
  | 'markdown_images_not_allowed'
  | 'markdown_html_not_allowed'

const MARKDOWN_IMAGE = /!\[[^\]]*\]\s*(\([^)]*\)|\[[^\]]*\])/
const MARKDOWN_LINK = /\[[^\]]+\]\s*(\([^)]*\)|\[[^\]]+\])/
const MARKDOWN_REFERENCE_DEFINITION = /^\s{0,3}\[[^\]]+\]:\s*\S+/m
const AUTOLINK = /<(?:https?|ftp|mailto):[^>\s]+>/i
const BARE_URL = /\b(?:https?:\/\/|www\.)[^\s<>()[\]]+/i
const JAVASCRIPT_URL = /javascript\s*:/i
const HTML_TAG = /<!--|<\/?[a-zA-Z][a-zA-Z0-9-]*(\s[^>]*)?\/?>/

/**
 * Course Markdown (data-model) disallows links and images; raw HTML and
 * javascript: URLs are rejected too. Returns an error code, or null when
 * the text is acceptable.
 */
export function validateCourseMarkdown(text: string | null): CourseMarkdownErrorCode | null {
  if (!text) return null
  // Images first: image syntax contains link syntax.
  if (MARKDOWN_IMAGE.test(text)) return 'markdown_images_not_allowed'
  if (
    JAVASCRIPT_URL.test(text) ||
    MARKDOWN_LINK.test(text) ||
    MARKDOWN_REFERENCE_DEFINITION.test(text) ||
    AUTOLINK.test(text)
  ) {
    return 'markdown_links_not_allowed'
  }
  // Raw HTML before bare URLs so <a href="https://…"> reports as HTML.
  if (HTML_TAG.test(text)) return 'markdown_html_not_allowed'
  if (BARE_URL.test(text)) return 'markdown_links_not_allowed'
  return null
}

function assertValidCourseMarkdown(description: string | null): void {
  const code = validateCourseMarkdown(description)
  if (code) throw new CourseAuthoringError(code)
}

// ---------------------------------------------------------------------------
// Price helpers (EGP <-> piasters)
// ---------------------------------------------------------------------------

export function egpToPiasters(egp: number): number {
  if (!Number.isFinite(egp) || egp < 0) {
    throw new CourseAuthoringError('invalid_course_values')
  }
  return Math.round(egp * 100)
}

export function piastersToEgp(piasters: number): number {
  if (!Number.isFinite(piasters) || piasters < 0) {
    throw new CourseAuthoringError('invalid_course_values')
  }
  return piasters / 100
}

// ---------------------------------------------------------------------------
// Readiness
// ---------------------------------------------------------------------------

export type CourseSetupStepId = 'details' | 'lessons' | 'cover' | 'review'
export type CourseSetupStepState = 'complete' | 'current' | 'upcoming' | 'pending'

export interface CourseSetupStep {
  id: CourseSetupStepId
  state: CourseSetupStepState
}

/**
 * Derive the setup-stepper state from real course data. Details complete once
 * the course exists with a title; lessons complete with at least one lesson;
 * cover stays "pending" (upload not available yet, never blocks publishing);
 * review completes only when published. Current step is the first incomplete
 * required step.
 */
export function deriveCourseSetupSteps(
  course: Pick<AuthoredCourse, 'title' | 'status'> | null,
  lessons: readonly unknown[],
): { steps: CourseSetupStep[]; currentStep: CourseSetupStepId } {
  const detailsDone = Boolean(course?.title.trim())
  const lessonsDone = lessons.length > 0
  const published = course?.status === 'published'
  const currentStep: CourseSetupStepId = !detailsDone
    ? 'details'
    : !lessonsDone
      ? 'lessons'
      : 'review'
  const stateFor = (id: CourseSetupStepId, done: boolean): CourseSetupStepState =>
    done ? 'complete' : id === currentStep ? 'current' : 'upcoming'
  return {
    currentStep,
    steps: [
      { id: 'details', state: stateFor('details', detailsDone) },
      { id: 'lessons', state: stateFor('lessons', lessonsDone) },
      { id: 'cover', state: 'pending' },
      { id: 'review', state: stateFor('review', published) },
    ],
  }
}

const COURSE_SETUP_STEP_IDS: readonly CourseSetupStepId[] = ['details', 'lessons', 'cover', 'review']

/** Parse a `#step-<id>` location hash into a setup step, or null. */
export function courseSetupStepFromHash(hash: string | null | undefined): CourseSetupStepId | null {
  if (!hash?.startsWith('#step-')) return null
  const id = hash.slice('#step-'.length) as CourseSetupStepId
  return COURSE_SETUP_STEP_IDS.includes(id) ? id : null
}

/**
 * Which step the accordion opens: an explicit valid hash wins (so the create
 * flow can land on lessons and rail clicks are shareable), otherwise the
 * first incomplete required step.
 */
export function resolveActiveCourseSetupStep(
  hash: string | null | undefined,
  currentStep: CourseSetupStepId,
): CourseSetupStepId {
  return courseSetupStepFromHash(hash) ?? currentStep
}

/**
 * Course id carried by the post-submit redirect to the my-courses list
 * (`/dashboard/courses?submitted=<courseId>`), or null when absent/blank.
 * The list uses it only to name the course in the in-review notice; the
 * course itself is still loaded through the authorized RPC.
 */
export function submittedCourseIdFromSearch(search: string | null | undefined): string | null {
  if (!search) return null
  const value = new URLSearchParams(search).get('submitted')?.trim()
  return value ? value : null
}

export function courseReadiness(
  course: Pick<AuthoredCourse, 'status'>,
  lessons: readonly unknown[],
): { hasLesson: boolean; canSubmit: boolean } {
  const hasLesson = lessons.length > 0
  return { hasLesson, canSubmit: hasLesson && course.status === 'draft' }
}

// ---------------------------------------------------------------------------
// RPC envelope handling and row mapping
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
    throw new CourseAuthoringError(code)
  }
  return envelope
}

type RawCourse = Record<string, unknown>
type RawLesson = Record<string, unknown>

function str(value: unknown): string {
  return typeof value === 'string' ? value : ''
}

function strOrNull(value: unknown): string | null {
  return typeof value === 'string' ? value : null
}

function mapCourse(raw: RawCourse): AuthoredCourse {
  return {
    courseId: str(raw.course_id),
    ownerId: str(raw.owner_id),
    linkedGroupId: strOrNull(raw.linked_group_id),
    title: str(raw.title),
    description: strOrNull(raw.description),
    pricePiasters: Number(raw.price_piasters ?? 0),
    currency: str(raw.currency) || 'EGP',
    accessDurationMonths:
      raw.access_duration_months == null ? null : Number(raw.access_duration_months),
    unlimitedAccess: raw.unlimited_access === true,
    status: str(raw.status) as CourseStatus,
    firstCourseReviewedAt: strOrNull(raw.first_course_reviewed_at),
    publishedAt: strOrNull(raw.published_at),
    takenDownAt: strOrNull(raw.taken_down_at),
    takedownReason: strOrNull(raw.takedown_reason),
    deletedAt: strOrNull(raw.deleted_at),
    createdAt: str(raw.created_at),
    updatedAt: str(raw.updated_at),
  }
}

function mapLesson(raw: RawLesson): AuthoredLesson {
  return {
    lessonId: str(raw.lesson_id),
    courseId: str(raw.course_id),
    title: str(raw.title),
    description: strOrNull(raw.description),
    position: Number(raw.position ?? 0),
    createdAt: strOrNull(raw.created_at),
    updatedAt: strOrNull(raw.updated_at),
  }
}

function mapLessons(raw: unknown): AuthoredLesson[] {
  return Array.isArray(raw) ? raw.map((lesson) => mapLesson(lesson as RawLesson)) : []
}

function courseParams(input: CourseInput): Record<string, unknown> {
  return {
    p_title: input.title,
    p_description: input.description,
    p_price_piasters: input.pricePiasters,
    p_access_duration_months: input.accessDurationMonths,
    p_unlimited_access: input.unlimitedAccess,
    p_linked_group_id: input.linkedGroupId ?? null,
  }
}

// ---------------------------------------------------------------------------
// Course operations
// ---------------------------------------------------------------------------

export async function listMyCourses(client: SupabaseClient): Promise<AuthoredCourse[]> {
  const envelope = await callRpc(client, 'course_list_mine')
  const courses = Array.isArray(envelope.courses) ? envelope.courses : []
  return courses.map((course) => mapCourse(course as RawCourse))
}

export async function getMyCourse(
  client: SupabaseClient,
  courseId: string,
): Promise<{ course: AuthoredCourse; lessons: AuthoredLesson[] }> {
  const envelope = await callRpc(client, 'course_get_mine', { p_course_id: courseId })
  return {
    course: mapCourse(envelope.course as RawCourse),
    lessons: mapLessons(envelope.lessons),
  }
}

export async function createCourse(
  client: SupabaseClient,
  input: CourseInput,
): Promise<AuthoredCourse> {
  assertValidCourseMarkdown(input.description)
  const envelope = await callRpc(client, 'course_create', courseParams(input))
  return mapCourse(envelope.course as RawCourse)
}

export async function updateCourse(
  client: SupabaseClient,
  courseId: string,
  input: CourseInput,
): Promise<AuthoredCourse> {
  assertValidCourseMarkdown(input.description)
  const envelope = await callRpc(client, 'course_update', {
    p_course_id: courseId,
    ...courseParams(input),
  })
  return mapCourse(envelope.course as RawCourse)
}

export async function transitionCourse(
  client: SupabaseClient,
  courseId: string,
  action: CourseTransitionAction,
): Promise<AuthoredCourse> {
  const envelope = await callRpc(client, 'course_transition', {
    p_course_id: courseId,
    p_action: action,
  })
  return mapCourse(envelope.course as RawCourse)
}

export async function softDeleteCourse(client: SupabaseClient, courseId: string): Promise<void> {
  await callRpc(client, 'course_soft_delete', { p_course_id: courseId })
}

// ---------------------------------------------------------------------------
// Lesson operations
// ---------------------------------------------------------------------------

export async function createLesson(
  client: SupabaseClient,
  courseId: string,
  title: string,
  description: string | null,
): Promise<AuthoredLesson> {
  const envelope = await callRpc(client, 'lesson_create', {
    p_course_id: courseId,
    p_title: title,
    p_description: description,
  })
  return mapLesson(envelope.lesson as RawLesson)
}

export async function updateLesson(
  client: SupabaseClient,
  lessonId: string,
  title: string,
  description: string | null,
): Promise<AuthoredLesson> {
  const envelope = await callRpc(client, 'lesson_update', {
    p_lesson_id: lessonId,
    p_title: title,
    p_description: description,
  })
  return mapLesson(envelope.lesson as RawLesson)
}

export async function deleteLesson(client: SupabaseClient, lessonId: string): Promise<void> {
  await callRpc(client, 'lesson_delete', { p_lesson_id: lessonId })
}

export async function reorderLessons(
  client: SupabaseClient,
  courseId: string,
  lessonIds: string[],
): Promise<AuthoredLesson[]> {
  const envelope = await callRpc(client, 'lesson_reorder', {
    p_course_id: courseId,
    p_lesson_ids: lessonIds,
  })
  return mapLessons(envelope.lessons)
}
