import { describe, expect, it } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'
import {
  CONFIGURATION_KEYS,
  OperatorError,
  applyAsTeacher,
  configurationKind,
  formatConfigurationInput,
  getOperatorCourse,
  getTeacherApplicationStatus,
  listConfiguration,
  listCourseReviews,
  listOperatorPlans,
  listPlans,
  listTeacherApplications,
  mapConfiguration,
  parseConfigurationInput,
  reinstateCourse,
  reviewCourse,
  reviewTeacherApplication,
  setConfiguration,
  takedownCourse,
  updatePlan,
} from '../../../src/lib/services/operator-service'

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
  linked_group_id: null,
  title: 'Algebra',
  description: 'Basics',
  price_piasters: 15000,
  currency: 'EGP',
  access_duration_months: 6,
  unlimited_access: false,
  status: 'in_review',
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

describe('operator service (T008, RPC-only)', () => {
  it('reads own teacher application status incl. current terms version', async () => {
    const { client, calls } = fakeClient({
      teacher_application_status: {
        data: {
          ok: true,
          application_id: 'app-a',
          status: 'rejected',
          requested_at: '2026-12-01T00:00:00Z',
          reviewed_at: '2026-12-02T00:00:00Z',
          decision_reason: 'Incomplete profile',
          current_terms_version: 'placeholder-v1',
        },
        error: null,
      },
    })
    await expect(getTeacherApplicationStatus(client)).resolves.toEqual({
      applicationId: 'app-a',
      status: 'rejected',
      requestedAt: '2026-12-01T00:00:00Z',
      reviewedAt: '2026-12-02T00:00:00Z',
      decisionReason: 'Incomplete profile',
      currentTermsVersion: 'placeholder-v1',
    })
    expect(calls).toEqual([{ name: 'teacher_application_status', params: undefined }])
  })

  it('maps the no-application status shape', async () => {
    const { client } = fakeClient({
      teacher_application_status: {
        data: { ok: true, status: 'none', current_terms_version: 'placeholder-v1' },
        error: null,
      },
    })
    await expect(getTeacherApplicationStatus(client)).resolves.toEqual({
      applicationId: null,
      status: 'none',
      requestedAt: null,
      reviewedAt: null,
      decisionReason: null,
      currentTermsVersion: 'placeholder-v1',
    })
  })

  it('applies with the exact terms-version param', async () => {
    const { client, calls } = fakeClient({
      teacher_apply: { data: { ok: true, application_id: 'app-a', status: 'pending' }, error: null },
    })
    await expect(applyAsTeacher(client, 'placeholder-v1')).resolves.toEqual({
      applicationId: 'app-a',
      status: 'pending',
    })
    expect(calls).toEqual([
      { name: 'teacher_apply', params: { p_terms_version: 'placeholder-v1' } },
    ])
  })

  it('passes through terms mismatch with the current version extra', async () => {
    const { client } = fakeClient({
      teacher_apply: {
        data: {
          ok: false,
          error_code: 'teacher_terms_version_mismatch',
          current_terms_version: 'placeholder-v2',
        },
        error: null,
      },
    })
    const failure = await applyAsTeacher(client, 'placeholder-v1').catch((error: unknown) => error)
    expect(failure).toBeInstanceOf(OperatorError)
    expect(failure).toMatchObject({
      code: 'teacher_terms_version_mismatch',
      error_code: 'teacher_terms_version_mismatch',
      currentTermsVersion: 'placeholder-v2',
    })
  })

  it('lists teacher applications filtered, and all with null', async () => {
    const row = {
      application_id: 'app-a',
      teacher_user_id: 'teacher-a',
      status: 'pending',
      requested_at: '2026-12-01T00:00:00Z',
      reviewed_at: null,
      decision_reason: null,
    }
    const { client, calls } = fakeClient({
      operator_list_teacher_applications: { data: { ok: true, applications: [row] }, error: null },
    })
    await expect(listTeacherApplications(client)).resolves.toEqual([
      {
        applicationId: 'app-a',
        teacherUserId: 'teacher-a',
        status: 'pending',
        requestedAt: '2026-12-01T00:00:00Z',
        reviewedAt: null,
        decisionReason: null,
        applicantDisplayName: null,
        applicantEmail: null,
      },
    ])
    await listTeacherApplications(client, null)
    await listTeacherApplications(client, 'suspended')
    expect(calls).toEqual([
      { name: 'operator_list_teacher_applications', params: { p_status: 'pending' } },
      { name: 'operator_list_teacher_applications', params: { p_status: null } },
      { name: 'operator_list_teacher_applications', params: { p_status: 'suspended' } },
    ])
  })

  it('surfaces operator_required for non-operators', async () => {
    const { client } = fakeClient({
      operator_list_teacher_applications: {
        data: { ok: false, error_code: 'operator_required' },
        error: null,
      },
    })
    await expect(listTeacherApplications(client)).rejects.toMatchObject({
      code: 'operator_required',
    })
  })

  it('reviews a teacher application with exact params and trimmed reason', async () => {
    const { client, calls } = fakeClient({
      operator_review_teacher_application: {
        data: { ok: true, application_id: 'app-a', status: 'rejected' },
        error: null,
      },
    })
    await expect(
      reviewTeacherApplication(client, 'app-a', 'reject', '  Incomplete profile  '),
    ).resolves.toEqual({ applicationId: 'app-a', status: 'rejected' })
    await reviewTeacherApplication(client, 'app-a', 'approve')
    expect(calls).toEqual([
      {
        name: 'operator_review_teacher_application',
        params: { p_application_id: 'app-a', p_decision: 'reject', p_reason: 'Incomplete profile' },
      },
      {
        name: 'operator_review_teacher_application',
        params: { p_application_id: 'app-a', p_decision: 'approve', p_reason: null },
      },
    ])
  })

  it.each(['reject', 'suspend'] as const)(
    'requires a reason client-side for teacher %s without calling the RPC',
    async (decision) => {
      const { client, calls } = fakeClient()
      await expect(reviewTeacherApplication(client, 'app-a', decision, '   ')).rejects.toMatchObject({
        code: 'decision_reason_required',
      })
      expect(calls).toEqual([])
    },
  )

  it('lists the in-review course queue and maps courses', async () => {
    const { client, calls } = fakeClient({
      operator_list_course_reviews: { data: { ok: true, courses: [rawCourse] }, error: null },
    })
    const courses = await listCourseReviews(client)
    expect(calls).toEqual([{ name: 'operator_list_course_reviews', params: undefined }])
    expect(courses).toEqual([
      expect.objectContaining({
        courseId: 'course-a',
        ownerId: 'teacher-a',
        pricePiasters: 15000,
        status: 'in_review',
      }),
    ])
  })

  it('gets one course with lessons for operator review', async () => {
    const { client, calls } = fakeClient({
      operator_get_course: {
        data: { ok: true, course: rawCourse, lessons: [rawLesson] },
        error: null,
      },
    })
    const result = await getOperatorCourse(client, 'course-a')
    expect(calls).toEqual([{ name: 'operator_get_course', params: { p_course_id: 'course-a' } }])
    expect(result.course.courseId).toBe('course-a')
    expect(result.lessons).toEqual([
      expect.objectContaining({ lessonId: 'lesson-a', courseId: 'course-a', position: 1 }),
    ])
  })

  it('approves (publishes) and rejects a course with exact params', async () => {
    const published = { ...rawCourse, status: 'published', published_at: '2026-12-03T00:00:00Z' }
    const { client, calls } = fakeClient({
      operator_review_course: { data: { ok: true, course: published }, error: null },
    })
    await expect(reviewCourse(client, 'course-a', 'approve')).resolves.toMatchObject({
      status: 'published',
    })
    await reviewCourse(client, 'course-a', 'reject', 'Needs work')
    expect(calls).toEqual([
      {
        name: 'operator_review_course',
        params: { p_course_id: 'course-a', p_decision: 'approve', p_reason: null },
      },
      {
        name: 'operator_review_course',
        params: { p_course_id: 'course-a', p_decision: 'reject', p_reason: 'Needs work' },
      },
    ])
  })

  it('requires a reason client-side for course reject and takedown', async () => {
    const { client, calls } = fakeClient()
    await expect(reviewCourse(client, 'course-a', 'reject')).rejects.toMatchObject({
      code: 'decision_reason_required',
    })
    await expect(takedownCourse(client, 'course-a', '')).rejects.toMatchObject({
      code: 'decision_reason_required',
    })
    expect(calls).toEqual([])
  })

  it('takes down and reinstates a course with exact params', async () => {
    const takenDown = { ...rawCourse, status: 'taken_down', takedown_reason: 'Policy' }
    const reinstated = { ...rawCourse, status: 'unpublished' }
    const { client, calls } = fakeClient({
      operator_takedown_course: { data: { ok: true, course: takenDown }, error: null },
      operator_reinstate_course: { data: { ok: true, course: reinstated }, error: null },
    })
    await expect(takedownCourse(client, 'course-a', ' Policy ')).resolves.toMatchObject({
      status: 'taken_down',
      takedownReason: 'Policy',
    })
    await expect(reinstateCourse(client, 'course-a')).resolves.toMatchObject({
      status: 'unpublished',
    })
    expect(calls).toEqual([
      {
        name: 'operator_takedown_course',
        params: { p_course_id: 'course-a', p_reason: 'Policy' },
      },
      { name: 'operator_reinstate_course', params: { p_course_id: 'course-a' } },
    ])
  })

  it('maps configuration object to typed whitelist entries in display order', async () => {
    const { client, calls } = fakeClient({
      operator_list_configuration: {
        data: {
          ok: true,
          configuration: {
            payments_enabled: false,
            uploads_enabled: true,
            payout_schedule: 'monthly',
            teacher_terms_version: 'placeholder-v1',
            gateway_fee_rate_basis_points: null,
            max_material_bytes: 52428800,
            some_unwhitelisted_key: 'ignored',
          },
        },
        error: null,
      },
    })
    const entries = await listConfiguration(client)
    expect(calls).toEqual([{ name: 'operator_list_configuration', params: undefined }])
    expect(entries.map((entry) => entry.key)).toEqual(CONFIGURATION_KEYS.map((entry) => entry.key))
    expect(entries.find((entry) => entry.key === 'payments_enabled')).toEqual({
      key: 'payments_enabled',
      kind: 'boolean',
      value: false,
      present: true,
    })
    expect(entries.find((entry) => entry.key === 'gateway_fee_rate_basis_points')).toEqual({
      key: 'gateway_fee_rate_basis_points',
      kind: 'nullable_nonneg_int',
      value: null,
      present: true,
    })
    expect(entries.find((entry) => entry.key === 'max_video_bytes')).toEqual({
      key: 'max_video_bytes',
      kind: 'nonneg_int',
      value: null,
      present: false,
    })
    expect(entries.some((entry) => entry.key === 'some_unwhitelisted_key')).toBe(false)
  })

  it('sets configuration with exact params and maps the echo', async () => {
    const { client, calls } = fakeClient({
      operator_set_configuration: {
        data: { ok: true, key: 'payments_enabled', value: true },
        error: null,
      },
    })
    await expect(setConfiguration(client, 'payments_enabled', true)).resolves.toEqual({
      key: 'payments_enabled',
      kind: 'boolean',
      value: true,
      present: true,
    })
    await setConfiguration(client, 'gateway_fee_fixed_piasters', null)
    expect(calls).toEqual([
      {
        name: 'operator_set_configuration',
        params: { p_key: 'payments_enabled', p_value: true },
      },
      {
        name: 'operator_set_configuration',
        params: { p_key: 'gateway_fee_fixed_piasters', p_value: null },
      },
    ])
  })

  it('rejects non-whitelisted configuration keys without calling the RPC', async () => {
    const { client, calls } = fakeClient()
    await expect(setConfiguration(client, 'not_a_key', true)).rejects.toMatchObject({
      code: 'configuration_key_not_allowed',
    })
    expect(calls).toEqual([])
    expect(configurationKind('learner_consent_terms_version')).toBe('string')
    expect(configurationKind('not_a_key')).toBeNull()
  })

  it('lists plans and updates a plan with exact params', async () => {
    const rawPlan = {
      code: 'pro',
      monthly_price_piasters: 50000,
      paid_course_limit: 15,
      video_hour_cap_hours: 100,
      commission_rate_basis_points: 1000,
      is_active: true,
    }
    const { client, calls } = fakeClient({
      course_list_plans: { data: { ok: true, plans: [rawPlan] }, error: null },
      operator_update_plan: { data: { ok: true, plan: { ...rawPlan, is_active: false } }, error: null },
    })
    await expect(listPlans(client)).resolves.toEqual([
      {
        code: 'pro',
        monthlyPricePiasters: 50000,
        paidCourseLimit: 15,
        videoHourCapHours: 100,
        commissionRateBasisPoints: 1000,
        isActive: true,
      },
    ])
    await expect(
      updatePlan(client, {
        code: 'pro',
        monthlyPricePiasters: 50000,
        paidCourseLimit: 15,
        videoHourCapHours: 100,
        commissionRateBasisPoints: 1000,
        isActive: false,
      }),
    ).resolves.toMatchObject({ code: 'pro', isActive: false })
    expect(calls).toEqual([
      { name: 'course_list_plans', params: undefined },
      {
        name: 'operator_update_plan',
        params: {
          p_code: 'pro',
          p_monthly_price_piasters: 50000,
          p_paid_course_limit: 15,
          p_video_hour_cap_hours: 100,
          p_commission_rate_basis_points: 1000,
          p_is_active: false,
        },
      },
    ])
  })

  it('passes through envelope errors and transport errors as OperatorError', async () => {
    const denied = fakeClient({
      operator_review_course: {
        data: { ok: false, error_code: 'operator_self_review_denied' },
        error: null,
      },
    })
    await expect(reviewCourse(denied.client, 'course-a', 'approve')).rejects.toMatchObject({
      code: 'operator_self_review_denied',
    })

    const transport = fakeClient({
      operator_list_course_reviews: { data: null, error: { message: 'network down' } },
    })
    await expect(listCourseReviews(transport.client)).rejects.toMatchObject({
      code: 'unknown_error',
    })
  })
})

describe('configuration value helpers', () => {
  it('parses typed inputs mirroring operator_set_configuration rules', () => {
    expect(parseConfigurationInput('boolean', 'true')).toBe(true)
    expect(parseConfigurationInput('boolean', ' false ')).toBe(false)
    expect(parseConfigurationInput('string', ' monthly ')).toBe('monthly')
    expect(parseConfigurationInput('nonneg_int', '0')).toBe(0)
    expect(parseConfigurationInput('nonneg_int', ' 52428800 ')).toBe(52428800)
    expect(parseConfigurationInput('nullable_nonneg_int', '')).toBeNull()
    expect(parseConfigurationInput('nullable_nonneg_int', '250')).toBe(250)
  })

  it.each([
    ['boolean', 'yes'],
    ['boolean', ''],
    ['string', '   '],
    ['string', 'x'.repeat(201)],
    ['nonneg_int', ''],
    ['nonneg_int', '-1'],
    ['nonneg_int', '1.5'],
    ['nonneg_int', '1e3'],
    ['nullable_nonneg_int', '-5'],
    ['nullable_nonneg_int', 'abc'],
  ] as const)('rejects invalid %s input %j', (kind, raw) => {
    expect(() => parseConfigurationInput(kind, raw)).toThrowError(
      expect.objectContaining({ code: 'invalid_configuration_value' }),
    )
  })

  it('formats values for text inputs and round-trips', () => {
    expect(formatConfigurationInput(null)).toBe('')
    expect(formatConfigurationInput(true)).toBe('true')
    expect(formatConfigurationInput(42)).toBe('42')
    expect(formatConfigurationInput('monthly')).toBe('monthly')
    expect(parseConfigurationInput('nullable_nonneg_int', formatConfigurationInput(null))).toBeNull()
  })

  it('maps empty/garbage configuration payloads to absent entries', () => {
    for (const raw of [null, undefined, 'nope', []]) {
      const entries = mapConfiguration(raw)
      expect(entries).toHaveLength(CONFIGURATION_KEYS.length)
      expect(entries.every((entry) => !entry.present)).toBe(true)
    }
  })
})

describe('operator review fixes (88f493a)', () => {
  it('lists all plans through the operator-only RPC', async () => {
    const { client, calls } = fakeClient({
      operator_list_plans: { data: { ok: true, plans: [
        { code: 'free', monthly_price_piasters: 0, paid_course_limit: 1, video_hour_cap_hours: 2, commission_rate_basis_points: 2000, is_active: true },
        { code: 'old', monthly_price_piasters: 500, paid_course_limit: 3, video_hour_cap_hours: 5, commission_rate_basis_points: 1500, is_active: false },
      ] }, error: null },
    })
    const plans = await listOperatorPlans(client)
    expect(calls[0].name).toBe('operator_list_plans')
    expect(plans.map((p) => [p.code, p.isActive])).toEqual([['free', true], ['old', false]])
  })
  it('maps applicant and owner display name/email', async () => {
    const { client } = fakeClient({
      operator_list_teacher_applications: { data: { ok: true, applications: [{
        application_id: 'app-a', teacher_user_id: 'teacher-a', status: 'pending',
        requested_at: null, reviewed_at: null, decision_reason: null,
        applicant_display_name: 'Mona Teacher', applicant_email: 'mona@example.test',
      }] }, error: null },
      operator_list_course_reviews: { data: { ok: true, courses: [{
        ...rawCourse, owner_display_name: 'Mona Teacher', owner_email: 'mona@example.test',
      }] }, error: null },
    })
    const [app] = await listTeacherApplications(client)
    expect(app.applicantDisplayName).toBe('Mona Teacher')
    expect(app.applicantEmail).toBe('mona@example.test')
    const [course] = await listCourseReviews(client)
    expect(course.ownerDisplayName).toBe('Mona Teacher')
    expect(course.ownerEmail).toBe('mona@example.test')
  })
})
