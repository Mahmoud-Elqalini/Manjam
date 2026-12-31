import { describe, expect, it } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'
import {
  CourseAuthoringError,
  courseReadiness,
  courseSetupStepFromHash,
  deriveCourseSetupSteps,
  resolveActiveCourseSetupStep,
  createCourse,
  deriveCreateEligibility,
  createLesson,
  deleteLesson,
  egpToPiasters,
  getMyCourse,
  listMyCourses,
  piastersToEgp,
  reorderLessons,
  softDeleteCourse,
  submittedCourseIdFromSearch,
  transitionCourse,
  updateCourse,
  updateLesson,
  validateCourseMarkdown,
  type CourseInput,
} from '../../../src/lib/services/course-authoring-service'
import { emptyCourseForm, formStateToCourseInput } from '../../../src/components/courses/course-authoring-ui'
import { decideFirstCoursePublication, decideHardDelete, decideCourseAccess, decideGroupLink, decideOwnerPurchase, decideCourseTransition } from '../../../src/lib/courses/policy/course-authoring'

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

const rawCourse = {
  course_id: 'course-a',
  owner_id: 'teacher-a',
  linked_group_id: 'group-a',
  title: 'Algebra',
  description: 'Basics **bold**',
  price_piasters: 15000,
  currency: 'EGP',
  access_duration_months: 6,
  unlimited_access: false,
  status: 'draft',
  first_course_reviewed_at: null,
  published_at: null,
  taken_down_at: null,
  takedown_reason: null,
  deleted_at: null,
  created_at: '2026-12-01T00:00:00Z',
  updated_at: '2026-12-02T00:00:00Z',
}

const rawLesson = {
  lesson_id: 'lesson-a',
  course_id: 'course-a',
  title: 'Lesson 1',
  description: null,
  position: 1,
  created_at: '2026-12-01T00:00:00Z',
  updated_at: '2026-12-01T00:00:00Z',
}

const input: CourseInput = {
  title: 'Algebra',
  description: 'Basics **bold**',
  pricePiasters: 15000,
  accessDurationMonths: 6,
  unlimitedAccess: false,
  linkedGroupId: 'group-a',
}

describe('course authoring service (T009, RPC-only)', () => {
  it('lists my courses and maps snake_case json to camelCase', async () => {
    const { client, calls } = fakeClient({
      course_list_mine: { data: { ok: true, courses: [rawCourse] }, error: null },
    })
    const courses = await listMyCourses(client)
    expect(calls).toEqual([{ name: 'course_list_mine', params: undefined }])
    expect(courses).toEqual([
      {
        courseId: 'course-a',
        ownerId: 'teacher-a',
        linkedGroupId: 'group-a',
        title: 'Algebra',
        description: 'Basics **bold**',
        pricePiasters: 15000,
        currency: 'EGP',
        accessDurationMonths: 6,
        unlimitedAccess: false,
        status: 'draft',
        firstCourseReviewedAt: null,
        firstCourseRejectionReason: null,
        ownerDisplayName: null,
        ownerEmail: null,
        publishedAt: null,
        takenDownAt: null,
        takedownReason: null,
        deletedAt: null,
        createdAt: '2026-12-01T00:00:00Z',
        updatedAt: '2026-12-02T00:00:00Z',
      },
    ])
  })

  it('gets one course with its lessons', async () => {
    const { client, calls } = fakeClient({
      course_get_mine: {
        data: { ok: true, course: rawCourse, lessons: [rawLesson] },
        error: null,
      },
    })
    const result = await getMyCourse(client, 'course-a')
    expect(calls).toEqual([{ name: 'course_get_mine', params: { p_course_id: 'course-a' } }])
    expect(result.course.courseId).toBe('course-a')
    expect(result.lessons).toEqual([
      expect.objectContaining({ lessonId: 'lesson-a', courseId: 'course-a', position: 1 }),
    ])
  })

  it('creates a course with exact RPC params', async () => {
    const { client, calls } = fakeClient({
      course_create: { data: { ok: true, course: rawCourse }, error: null },
    })
    const course = await createCourse(client, input)
    expect(calls).toEqual([
      {
        name: 'course_create',
        params: {
          p_title: 'Algebra',
          p_description: 'Basics **bold**',
          p_price_piasters: 15000,
          p_access_duration_months: 6,
          p_unlimited_access: false,
          p_linked_group_id: 'group-a',
        },
      },
    ])
    expect(course).toMatchObject({ courseId: 'course-a', status: 'draft' })
  })

  it('defaults linkedGroupId to null and passes unlimited access through', async () => {
    const { client, calls } = fakeClient({
      course_create: { data: { ok: true, course: rawCourse }, error: null },
    })
    await createCourse(client, { ...input, linkedGroupId: undefined, unlimitedAccess: true, accessDurationMonths: null })
    expect(calls[0].params).toMatchObject({
      p_linked_group_id: null,
      p_unlimited_access: true,
      p_access_duration_months: null,
    })
  })

  it('passes envelope error codes through as CourseAuthoringError', async () => {
    const { client } = fakeClient({
      course_create: { data: { ok: false, error_code: 'teacher_not_approved' }, error: null },
    })
    const failure = createCourse(client, input)
    await expect(failure).rejects.toBeInstanceOf(CourseAuthoringError)
    await expect(failure).rejects.toMatchObject({ code: 'teacher_not_approved' })
  })

  it('maps transport errors and malformed envelopes to unknown_error', async () => {
    const transport = fakeClient({
      course_list_mine: { data: null, error: { message: 'boom' } },
    })
    await expect(listMyCourses(transport.client)).rejects.toMatchObject({ code: 'unknown_error' })

    const malformed = fakeClient({
      course_list_mine: { data: { ok: false }, error: null },
    })
    await expect(listMyCourses(malformed.client)).rejects.toMatchObject({ code: 'unknown_error' })
  })

  it('updates a course with course id plus input params', async () => {
    const { client, calls } = fakeClient({
      course_update: { data: { ok: true, course: { ...rawCourse, title: 'Algebra II' } }, error: null },
    })
    const course = await updateCourse(client, 'course-a', { ...input, title: 'Algebra II' })
    expect(calls).toEqual([
      {
        name: 'course_update',
        params: expect.objectContaining({ p_course_id: 'course-a', p_title: 'Algebra II' }),
      },
    ])
    expect(course.title).toBe('Algebra II')
  })

  it('transitions and soft-deletes via RPC', async () => {
    const { client, calls } = fakeClient({
      course_transition: { data: { ok: true, course: { ...rawCourse, status: 'in_review' } }, error: null },
      course_soft_delete: { data: { ok: true, deleted: true, course_id: 'course-a' }, error: null },
    })
    const course = await transitionCourse(client, 'course-a', 'submit')
    expect(course.status).toBe('in_review')
    await softDeleteCourse(client, 'course-a')
    expect(calls).toEqual([
      { name: 'course_transition', params: { p_course_id: 'course-a', p_action: 'submit' } },
      { name: 'course_soft_delete', params: { p_course_id: 'course-a' } },
    ])
  })

  it('creates, updates, and deletes lessons via RPC', async () => {
    const { client, calls } = fakeClient({
      lesson_create: { data: { ok: true, lesson: rawLesson }, error: null },
      lesson_update: { data: { ok: true, lesson: { ...rawLesson, title: 'Renamed' } }, error: null },
      lesson_delete: { data: { ok: true, deleted: true, lesson_id: 'lesson-a' }, error: null },
    })
    await expect(createLesson(client, 'course-a', 'Lesson 1', null)).resolves.toMatchObject({
      lessonId: 'lesson-a',
      position: 1,
    })
    await expect(updateLesson(client, 'lesson-a', 'Renamed', 'desc')).resolves.toMatchObject({
      title: 'Renamed',
    })
    await deleteLesson(client, 'lesson-a')
    expect(calls).toEqual([
      { name: 'lesson_create', params: { p_course_id: 'course-a', p_title: 'Lesson 1', p_description: null } },
      { name: 'lesson_update', params: { p_lesson_id: 'lesson-a', p_title: 'Renamed', p_description: 'desc' } },
      { name: 'lesson_delete', params: { p_lesson_id: 'lesson-a' } },
    ])
  })

  it('reorders lessons with the full ordered id list', async () => {
    const second = { ...rawLesson, lesson_id: 'lesson-b', title: 'Lesson 2', position: 2 }
    const { client, calls } = fakeClient({
      lesson_reorder: {
        data: { ok: true, lessons: [{ ...second, position: 1 }, { ...rawLesson, position: 2 }] },
        error: null,
      },
    })
    const lessons = await reorderLessons(client, 'course-a', ['lesson-b', 'lesson-a'])
    expect(calls).toEqual([
      {
        name: 'lesson_reorder',
        params: { p_course_id: 'course-a', p_lesson_ids: ['lesson-b', 'lesson-a'] },
      },
    ])
    expect(lessons.map((lesson) => lesson.lessonId)).toEqual(['lesson-b', 'lesson-a'])
  })
})

describe('course markdown validation', () => {
  it('accepts null, plain text, and formatting without links/images/html', () => {
    expect(validateCourseMarkdown(null)).toBeNull()
    expect(validateCourseMarkdown('')).toBeNull()
    expect(validateCourseMarkdown('## Title\n\n**bold** and *italic* and `code`')).toBeNull()
    expect(validateCourseMarkdown('- one\n- two\n\n1 < 2 and 3 > 2')).toBeNull()
  })

  it('rejects links, autolinks, bare urls, and javascript: urls', () => {
    expect(validateCourseMarkdown('[click](https://example.com)')).toBe('markdown_links_not_allowed')
    expect(validateCourseMarkdown('[click][ref]\n\n[ref]: https://example.com')).toBe('markdown_links_not_allowed')
    expect(validateCourseMarkdown('<https://example.com>')).toBe('markdown_links_not_allowed')
    expect(validateCourseMarkdown('visit http://localhost:3000 now')).toBeNull()
    expect(validateCourseMarkdown('[x](javascript:alert(1))')).toBe('markdown_links_not_allowed')
  })

  it('rejects images before links', () => {
    expect(validateCourseMarkdown('![alt](https://example.com/x.png)')).toBe('markdown_images_not_allowed')
    expect(validateCourseMarkdown('![alt][img]')).toBe('markdown_images_not_allowed')
  })

  it('rejects raw html tags', () => {
    expect(validateCourseMarkdown('<b>bold</b>')).toBe('markdown_html_not_allowed')
    expect(validateCourseMarkdown('text <script>alert(1)</script>')).toBe('markdown_html_not_allowed')
    expect(validateCourseMarkdown('<a href="https://example.com">x</a>')).toBe('markdown_html_not_allowed')
  })

  it('rejects invalid markdown in create/update before any RPC call', async () => {
    const { client, calls } = fakeClient()
    await expect(
      createCourse(client, { ...input, description: '[x](https://example.com)' }),
    ).rejects.toMatchObject({ code: 'markdown_links_not_allowed' })
    await expect(
      updateCourse(client, 'course-a', { ...input, description: '![x](y.png)' }),
    ).rejects.toMatchObject({ code: 'markdown_images_not_allowed' })
    expect(calls).toEqual([])
  })

  it('rejects invalid markdown in lesson create/update before any RPC call', async () => {
    const { client, calls } = fakeClient()
    await expect(createLesson(client, 'course-a', 'L', '[x](https://example.com)')).rejects.toMatchObject({ code: 'markdown_links_not_allowed' })
    await expect(updateLesson(client, 'lesson-a', 'L', '<b>x</b>')).rejects.toMatchObject({ code: 'markdown_html_not_allowed' })
    expect(calls).toEqual([])
  })

  it('empty price with free unchecked is an error, never a free course', () => {
    expect(() => formStateToCourseInput({ ...emptyCourseForm, title: 'T', priceEgp: '', isFree: false })).toThrowError(expect.objectContaining({ code: 'price_required' }))
    expect(formStateToCourseInput({ ...emptyCourseForm, title: 'T', priceEgp: '', isFree: true }).pricePiasters).toBe(0)
    expect(formStateToCourseInput({ ...emptyCourseForm, title: 'T', priceEgp: '250', isFree: false }).pricePiasters).toBe(25000)
  })
})

describe('create eligibility (review dfa7daa)', () => {
  it('only approved adults with demographics see the create form', () => {
    expect(deriveCreateEligibility({ demographicsRegistered: true, isAdult: true }, 'approved')).toBe('eligible')
    expect(deriveCreateEligibility({ demographicsRegistered: false, isAdult: false }, 'approved')).toBe('age_unverified')
    expect(deriveCreateEligibility({ demographicsRegistered: true, isAdult: false }, 'approved')).toBe('under_18')
    expect(deriveCreateEligibility({ demographicsRegistered: true, isAdult: true }, 'pending')).toBe('not_approved')
    expect(deriveCreateEligibility(null, 'approved')).toBe('age_unverified')
  })
})

describe('price helpers and readiness', () => {
  it('converts EGP to piasters with rounding', () => {
    expect(egpToPiasters(0)).toBe(0)
    expect(egpToPiasters(150)).toBe(15000)
    expect(egpToPiasters(19.99)).toBe(1999)
    expect(egpToPiasters(10.004)).toBe(1000)
    expect(egpToPiasters(10.006)).toBe(1001)
  })

  it('rejects negative and non-finite EGP values', () => {
    for (const value of [-1, Number.NaN, Number.POSITIVE_INFINITY]) {
      expect(() => egpToPiasters(value)).toThrowError(CourseAuthoringError)
      try {
        egpToPiasters(value)
      } catch (error) {
        expect(error).toMatchObject({ code: 'invalid_course_values' })
      }
    }
  })

  it('converts piasters back to EGP', () => {
    expect(piastersToEgp(0)).toBe(0)
    expect(piastersToEgp(1999)).toBe(19.99)
    expect(piastersToEgp(15000)).toBe(150)
  })

  it('reports readiness from status and lesson presence', () => {
    expect(courseReadiness({ status: 'draft' }, [])).toEqual({ hasLesson: false, canSubmit: false })
    expect(courseReadiness({ status: 'draft' }, [{}])).toEqual({ hasLesson: true, canSubmit: true })
    expect(courseReadiness({ status: 'published' }, [{}])).toEqual({ hasLesson: true, canSubmit: false })
  })
})

// Policy cases retained from the T002 contract tests; the decide* functions
// live in src/lib/courses/policy/course-authoring.
describe('course authoring policy (retained)', () => {
  it('requires same-owner group links and does not treat membership as enrollment', () => {
    expect(decideGroupLink({ courseOwnerId: 'teacher-a', groupOwnerId: 'teacher-a' })).toMatchObject({ allowed: true })
    expect(decideGroupLink({ courseOwnerId: 'teacher-a', groupOwnerId: 'teacher-b' })).toMatchObject({ allowed: false })
    expect(decideCourseAccess({ isOwner: false, hasActiveEnrollment: false, linkedGroupMember: true })).toBe(false)
  })
  it('denies owner self-purchase and invalid status transitions', () => {
    expect(decideOwnerPurchase({ buyerId: 'teacher-a', courseOwnerId: 'teacher-a' })).toBe(false)
    expect(decideCourseTransition({ from: 'draft', to: 'taken_down' })).toMatchObject({ allowed: false })
  })
  it('permits the second course only when the first was approved', () => {
    expect(decideFirstCoursePublication({ priorCourseApproved: false, priorCourseInReview: true })).toMatchObject({ allowed: false })
    expect(decideFirstCoursePublication({ priorCourseApproved: true, priorCourseInReview: false })).toMatchObject({ allowed: true })
  })
  it('derives deletion restrictions from enrollment and soft-deleted free-course rows', () => {
    expect(decideHardDelete({ hasEnrollment: true, countsTowardFreeLimit: false })).toMatchObject({ allowed: false })
    expect(decideHardDelete({ hasEnrollment: false, countsTowardFreeLimit: true })).toMatchObject({ allowed: false })
  })
})

describe('course setup stepper derivation', () => {
  const states = (course: Parameters<typeof deriveCourseSetupSteps>[0], lessons: unknown[]) =>
    deriveCourseSetupSteps(course, lessons).steps.map((step) => `${step.id}:${step.state}`)

  it('starts at details before the course exists', () => {
    const result = deriveCourseSetupSteps(null, [])
    expect(result.currentStep).toBe('details')
    expect(states(null, [])).toEqual([
      'details:current', 'lessons:upcoming', 'cover:pending', 'review:upcoming',
    ])
  })

  it('checks details and moves to lessons after creation', () => {
    const result = deriveCourseSetupSteps({ title: 'Algebra', status: 'draft' }, [])
    expect(result.currentStep).toBe('lessons')
    expect(states({ title: 'Algebra', status: 'draft' }, [])).toEqual([
      'details:complete', 'lessons:current', 'cover:pending', 'review:upcoming',
    ])
  })

  it('checks lessons and moves to review; cover never blocks', () => {
    const result = deriveCourseSetupSteps({ title: 'Algebra', status: 'draft' }, [{}])
    expect(result.currentStep).toBe('review')
    expect(states({ title: 'Algebra', status: 'draft' }, [{}])).toEqual([
      'details:complete', 'lessons:complete', 'cover:pending', 'review:current',
    ])
  })

  it('opens the step named by a valid hash, else the first incomplete step', () => {
    expect(courseSetupStepFromHash('#step-lessons')).toBe('lessons')
    expect(courseSetupStepFromHash('#step-details')).toBe('details')
    expect(courseSetupStepFromHash('#step-nope')).toBeNull()
    expect(courseSetupStepFromHash('#other')).toBeNull()
    expect(courseSetupStepFromHash('')).toBeNull()
    expect(courseSetupStepFromHash(null)).toBeNull()
    // Create flow lands on lessons even though details is complete.
    expect(resolveActiveCourseSetupStep('#step-lessons', 'lessons')).toBe('lessons')
    // Reopening a completed step via the rail/hash wins over the current step.
    expect(resolveActiveCourseSetupStep('#step-details', 'review')).toBe('details')
    expect(resolveActiveCourseSetupStep('', 'lessons')).toBe('lessons')
    expect(resolveActiveCourseSetupStep('#step-nope', 'review')).toBe('review')
  })

  it('reads the submitted course id from the post-submit redirect search', () => {
    expect(submittedCourseIdFromSearch('?submitted=course-a')).toBe('course-a')
    expect(submittedCourseIdFromSearch('submitted=course-a&other=1')).toBe('course-a')
    expect(submittedCourseIdFromSearch('?submitted=')).toBeNull()
    expect(submittedCourseIdFromSearch('?submitted=%20%20')).toBeNull()
    expect(submittedCourseIdFromSearch('?other=1')).toBeNull()
    expect(submittedCourseIdFromSearch('')).toBeNull()
    expect(submittedCourseIdFromSearch(null)).toBeNull()
    expect(submittedCourseIdFromSearch(undefined)).toBeNull()
  })

  it('checks review only when published', () => {
    expect(states({ title: 'Algebra', status: 'in_review' }, [{}])).toContain('review:current')
    expect(states({ title: 'Algebra', status: 'published' }, [{}])).toContain('review:complete')
    expect(states({ title: 'Algebra', status: 'unpublished' }, [{}])).toContain('review:current')
  })
})
