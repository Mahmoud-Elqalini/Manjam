import type { SupabaseClient } from '@supabase/supabase-js'
import type { AuthoredCourse, AuthoredLesson } from './course-authoring-service'

/**
 * Operator + teacher-application service (spec 008, T008).
 *
 * RPC-only, same contract as course-authoring-service: every operation goes
 * through the SECURITY DEFINER functions in migrations 0027/0029/0031, which
 * derive the actor from auth.uid() and enforce the operator capability,
 * no-self-review, lifecycle, and configuration-whitelist rules server-side.
 * This module never touches tables directly and never trusts a client-side
 * role; it only maps the jsonb envelopes ({ ok: true, ... } /
 * { ok: false, error_code, ... }) to typed results.
 */

export type TeacherApplicationStatus = 'none' | 'pending' | 'approved' | 'rejected' | 'suspended'
export type TeacherReviewDecision = 'approve' | 'reject' | 'suspend' | 'reinstate'
export type CourseReviewDecision = 'approve' | 'reject'

export interface OwnTeacherApplication {
  applicationId: string | null
  status: TeacherApplicationStatus
  requestedAt: string | null
  reviewedAt: string | null
  decisionReason: string | null
  /** Current teacher_terms_version from configuration, via the status RPC. */
  currentTermsVersion: string | null
}

export interface TeacherApplication {
  applicationId: string
  teacherUserId: string
  applicantDisplayName: string | null
  applicantEmail: string | null
  status: Exclude<TeacherApplicationStatus, 'none'>
  requestedAt: string | null
  reviewedAt: string | null
  decisionReason: string | null
}

export interface Plan {
  code: string
  monthlyPricePiasters: number
  paidCourseLimit: number
  videoHourCapHours: number
  commissionRateBasisPoints: number
  isActive: boolean
}

export type PlanInput = Plan
export type ConfigurationKind = 'boolean' | 'string' | 'nonneg_int' | 'nullable_nonneg_int'
export type ConfigurationValue = boolean | string | number | null

export interface ConfigurationEntry {
  key: string
  kind: ConfigurationKind
  value: ConfigurationValue
  /** False when the key is whitelisted but has no configuration row yet. */
  present: boolean
}

/**
 * Whitelisted configuration keys and their value kinds, mirroring
 * operator_set_configuration as redefined by migration 0029. Order is the
 * display order in the operator UI: kill switches first, then terms/schedule
 * strings, then numeric limits.
 */
export const CONFIGURATION_KEYS: ReadonlyArray<{ key: string; kind: ConfigurationKind }> = [
  { key: 'payments_enabled', kind: 'boolean' },
  { key: 'uploads_enabled', kind: 'boolean' },
  { key: 'payouts_enabled', kind: 'boolean' },
  { key: 'payout_schedule', kind: 'string' },
  { key: 'teacher_terms_version', kind: 'string' },
  { key: 'learner_consent_terms_version', kind: 'string' },
  { key: 'gateway_fee_rate_basis_points', kind: 'nullable_nonneg_int' },
  { key: 'gateway_fee_fixed_piasters', kind: 'nullable_nonneg_int' },
  { key: 'teacher_debit_write_off_trigger', kind: 'nullable_nonneg_int' },
  { key: 'refund_review_buffer', kind: 'nonneg_int' },
  { key: 'payment_fulfillment_retry_limit', kind: 'nonneg_int' },
  { key: 'refund_command_retry_limit', kind: 'nonneg_int' },
  { key: 'video_upload_attempt_limit', kind: 'nonneg_int' },
  { key: 'max_concurrent_video_processing', kind: 'nonneg_int' },
  { key: 'upload_session_ttl_seconds', kind: 'nonneg_int' },
  { key: 'payout_daily_cap_piasters', kind: 'nonneg_int' },
  { key: 'teacher_debit_reserve_cap_piasters', kind: 'nonneg_int' },
  { key: 'max_material_bytes', kind: 'nonneg_int' },
  { key: 'max_video_bytes', kind: 'nonneg_int' },
  { key: 'minimum_payout_piasters', kind: 'nonneg_int' },
  { key: 'max_pending_material_uploads_per_teacher', kind: 'nonneg_int' },
]

export class OperatorError extends Error {
  readonly code: string
  /** Envelope `status` extra (teacher_application_exists, invalid_status_transition). */
  readonly status: string | null
  /** Envelope `current_terms_version` extra (teacher_terms_version_mismatch). */
  readonly currentTermsVersion: string | null

  constructor(
    code: string,
    extras: { status?: string | null; currentTermsVersion?: string | null } = {},
  ) {
    super(code)
    this.name = 'OperatorError'
    this.code = code
    this.status = extras.status ?? null
    this.currentTermsVersion = extras.currentTermsVersion ?? null
  }

  /** Alias matching the RPC envelope field name. */
  get error_code(): string {
    return this.code
  }
}

// ---------------------------------------------------------------------------
// Configuration value helpers
// ---------------------------------------------------------------------------

export function configurationKind(key: string): ConfigurationKind | null {
  return CONFIGURATION_KEYS.find((entry) => entry.key === key)?.kind ?? null
}

/**
 * Parse a raw text-input value into the typed jsonb value the RPC expects.
 * Empty input means null for nullable keys and is invalid otherwise; string
 * values are trimmed and must be 1-200 chars; numeric values must be
 * non-negative integers (same rules as operator_set_configuration).
 */
export function parseConfigurationInput(kind: ConfigurationKind, raw: string): ConfigurationValue {
  const trimmed = raw.trim()
  if (kind === 'boolean') {
    if (trimmed === 'true') return true
    if (trimmed === 'false') return false
    throw new OperatorError('invalid_configuration_value')
  }
  if (kind === 'string') {
    if (trimmed.length === 0 || trimmed.length > 200) {
      throw new OperatorError('invalid_configuration_value')
    }
    return trimmed
  }
  if (trimmed === '') {
    if (kind === 'nullable_nonneg_int') return null
    throw new OperatorError('invalid_configuration_value')
  }
  if (!/^\d+$/.test(trimmed)) throw new OperatorError('invalid_configuration_value')
  const value = Number(trimmed)
  if (!Number.isSafeInteger(value) || value < 0) {
    throw new OperatorError('invalid_configuration_value')
  }
  return value
}

/** Serialize a typed configuration value for a text input (null -> empty). */
export function formatConfigurationInput(value: ConfigurationValue): string {
  if (value == null) return ''
  return String(value)
}

function coerceConfigurationValue(kind: ConfigurationKind, raw: unknown): ConfigurationValue {
  if (kind === 'boolean') return raw === true
  if (kind === 'string') return typeof raw === 'string' ? raw : null
  if (raw == null) return null
  const value = Number(raw)
  return Number.isFinite(value) ? value : null
}

/**
 * Map the operator_list_configuration object ({ key: jsonb value }) to typed
 * entries in whitelist display order. Keys outside the whitelist are not
 * editable through the RPC, so they are not surfaced.
 */
export function mapConfiguration(raw: unknown): ConfigurationEntry[] {
  const record =
    raw && typeof raw === 'object' && !Array.isArray(raw)
      ? (raw as Record<string, unknown>)
      : {}
  return CONFIGURATION_KEYS.map(({ key, kind }) => ({
    key,
    kind,
    value: coerceConfigurationValue(kind, record[key]),
    present: Object.prototype.hasOwnProperty.call(record, key),
  }))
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
    throw new OperatorError(code, {
      status: typeof envelope?.status === 'string' ? envelope.status : null,
      currentTermsVersion:
        typeof envelope?.current_terms_version === 'string' ? envelope.current_terms_version : null,
    })
  }
  return envelope
}

type Raw = Record<string, unknown>

function str(value: unknown): string {
  return typeof value === 'string' ? value : ''
}

function strOrNull(value: unknown): string | null {
  return typeof value === 'string' ? value : null
}

/** Decisions that the RPCs reject without a non-empty reason. */
function requireReason(reason: string | null | undefined): string {
  const trimmed = (reason ?? '').trim()
  if (!trimmed) throw new OperatorError('decision_reason_required')
  return trimmed
}

function optionalReason(reason: string | null | undefined): string | null {
  const trimmed = (reason ?? '').trim()
  return trimmed ? trimmed : null
}

function mapTeacherApplication(raw: Raw): TeacherApplication {
  return {
    applicationId: str(raw.application_id),
    teacherUserId: str(raw.teacher_user_id),
    applicantDisplayName: strOrNull(raw.applicant_display_name),
    applicantEmail: strOrNull(raw.applicant_email),
    status: str(raw.status) as TeacherApplication['status'],
    requestedAt: strOrNull(raw.requested_at),
    reviewedAt: strOrNull(raw.reviewed_at),
    decisionReason: strOrNull(raw.decision_reason),
  }
}

// Same json shape as private.authoring_course_json / authoring_lessons_json.
function mapCourse(raw: Raw): AuthoredCourse {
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
    status: str(raw.status) as AuthoredCourse['status'],
    firstCourseReviewedAt: strOrNull(raw.first_course_reviewed_at),
    firstCourseRejectionReason: strOrNull(raw.first_course_rejection_reason),
    ownerDisplayName: strOrNull(raw.owner_display_name),
    ownerEmail: strOrNull(raw.owner_email),
    publishedAt: strOrNull(raw.published_at),
    takenDownAt: strOrNull(raw.taken_down_at),
    takedownReason: strOrNull(raw.takedown_reason),
    deletedAt: strOrNull(raw.deleted_at),
    createdAt: str(raw.created_at),
    updatedAt: str(raw.updated_at),
  }
}

function mapLessons(raw: unknown): AuthoredLesson[] {
  if (!Array.isArray(raw)) return []
  return raw.map((lesson) => {
    const row = lesson as Raw
    return {
      lessonId: str(row.lesson_id),
      courseId: str(row.course_id),
      title: str(row.title),
      description: strOrNull(row.description),
      position: Number(row.position ?? 0),
      createdAt: strOrNull(row.created_at),
      updatedAt: strOrNull(row.updated_at),
    }
  })
}

function mapPlan(raw: Raw): Plan {
  return {
    code: str(raw.code),
    monthlyPricePiasters: Number(raw.monthly_price_piasters ?? 0),
    paidCourseLimit: Number(raw.paid_course_limit ?? 0),
    videoHourCapHours: Number(raw.video_hour_cap_hours ?? 0),
    commissionRateBasisPoints: Number(raw.commission_rate_basis_points ?? 0),
    isActive: raw.is_active === true,
  }
}

// ---------------------------------------------------------------------------
// Teacher application intake (own status / apply)
// ---------------------------------------------------------------------------

export async function getTeacherApplicationStatus(
  client: SupabaseClient,
): Promise<OwnTeacherApplication> {
  const envelope = await callRpc(client, 'teacher_application_status')
  return {
    applicationId: strOrNull(envelope.application_id),
    status: str(envelope.status) as TeacherApplicationStatus,
    requestedAt: strOrNull(envelope.requested_at),
    reviewedAt: strOrNull(envelope.reviewed_at),
    decisionReason: strOrNull(envelope.decision_reason),
    currentTermsVersion: strOrNull(envelope.current_terms_version),
  }
}

/**
 * Apply (or re-apply after rejection) accepting the given terms version.
 * The version must match configuration; obtain it from
 * getTeacherApplicationStatus().currentTermsVersion. A mismatch throws
 * OperatorError('teacher_terms_version_mismatch') carrying the current
 * version in `currentTermsVersion`.
 */
export async function applyAsTeacher(
  client: SupabaseClient,
  termsVersion: string,
): Promise<{ applicationId: string; status: TeacherApplicationStatus }> {
  const envelope = await callRpc(client, 'teacher_apply', { p_terms_version: termsVersion })
  return {
    applicationId: str(envelope.application_id),
    status: str(envelope.status) as TeacherApplicationStatus,
  }
}

// ---------------------------------------------------------------------------
// Operator: teacher applications
// ---------------------------------------------------------------------------

/** Filter by status, or pass null for every application. */
export async function listTeacherApplications(
  client: SupabaseClient,
  status: Exclude<TeacherApplicationStatus, 'none'> | null = 'pending',
): Promise<TeacherApplication[]> {
  const envelope = await callRpc(client, 'operator_list_teacher_applications', { p_status: status })
  const applications = Array.isArray(envelope.applications) ? envelope.applications : []
  return applications.map((application) => mapTeacherApplication(application as Raw))
}

export async function reviewTeacherApplication(
  client: SupabaseClient,
  applicationId: string,
  decision: TeacherReviewDecision,
  reason: string | null = null,
): Promise<{ applicationId: string; status: TeacherApplicationStatus }> {
  const pReason =
    decision === 'reject' || decision === 'suspend' ? requireReason(reason) : optionalReason(reason)
  const envelope = await callRpc(client, 'operator_review_teacher_application', {
    p_application_id: applicationId,
    p_decision: decision,
    p_reason: pReason,
  })
  return {
    applicationId: str(envelope.application_id),
    status: str(envelope.status) as TeacherApplicationStatus,
  }
}

// ---------------------------------------------------------------------------
// Operator: course review, takedown, reinstate
// ---------------------------------------------------------------------------

/**
 * First-course review queue. The RPC only returns in_review courses; there
 * is no list RPC for published/taken_down courses, so takedown/reinstate
 * start from a course id loaded through getOperatorCourse.
 */
export async function listCourseReviews(client: SupabaseClient): Promise<AuthoredCourse[]> {
  const envelope = await callRpc(client, 'operator_list_course_reviews')
  const courses = Array.isArray(envelope.courses) ? envelope.courses : []
  return courses.map((course) => mapCourse(course as Raw))
}

export async function getOperatorCourse(
  client: SupabaseClient,
  courseId: string,
): Promise<{ course: AuthoredCourse; lessons: AuthoredLesson[] }> {
  const envelope = await callRpc(client, 'operator_get_course', { p_course_id: courseId })
  return { course: mapCourse(envelope.course as Raw), lessons: mapLessons(envelope.lessons) }
}

export async function reviewCourse(
  client: SupabaseClient,
  courseId: string,
  decision: CourseReviewDecision,
  reason: string | null = null,
): Promise<AuthoredCourse> {
  const pReason = decision === 'reject' ? requireReason(reason) : optionalReason(reason)
  const envelope = await callRpc(client, 'operator_review_course', {
    p_course_id: courseId,
    p_decision: decision,
    p_reason: pReason,
  })
  return mapCourse(envelope.course as Raw)
}

export async function takedownCourse(
  client: SupabaseClient,
  courseId: string,
  reason: string,
): Promise<AuthoredCourse> {
  const envelope = await callRpc(client, 'operator_takedown_course', {
    p_course_id: courseId,
    p_reason: requireReason(reason),
  })
  return mapCourse(envelope.course as Raw)
}

export async function reinstateCourse(
  client: SupabaseClient,
  courseId: string,
): Promise<AuthoredCourse> {
  const envelope = await callRpc(client, 'operator_reinstate_course', { p_course_id: courseId })
  return mapCourse(envelope.course as Raw)
}

// ---------------------------------------------------------------------------
// Operator: configuration and plans
// ---------------------------------------------------------------------------

export async function listConfiguration(client: SupabaseClient): Promise<ConfigurationEntry[]> {
  const envelope = await callRpc(client, 'operator_list_configuration')
  return mapConfiguration(envelope.configuration)
}

export async function setConfiguration(
  client: SupabaseClient,
  key: string,
  value: ConfigurationValue,
): Promise<ConfigurationEntry> {
  const kind = configurationKind(key)
  if (!kind) throw new OperatorError('configuration_key_not_allowed')
  const envelope = await callRpc(client, 'operator_set_configuration', {
    p_key: key,
    p_value: value,
  })
  return {
    key: str(envelope.key) || key,
    kind,
    value: coerceConfigurationValue(kind, envelope.value),
    present: true,
  }
}

/** All plans incl. deactivated; operator-only RPC (0034). */
export async function listOperatorPlans(client: SupabaseClient): Promise<Plan[]> {
  const envelope = await callRpc(client, 'operator_list_plans')
  const plans = Array.isArray(envelope.plans) ? envelope.plans : []
  return plans.map((plan) => mapPlan(plan as Raw))
}

/** Active plans only (the RPC filters is_active); any signed-in user may read. */
export async function listPlans(client: SupabaseClient): Promise<Plan[]> {
  const envelope = await callRpc(client, 'course_list_plans')
  const plans = Array.isArray(envelope.plans) ? envelope.plans : []
  return plans.map((plan) => mapPlan(plan as Raw))
}

export async function updatePlan(client: SupabaseClient, input: PlanInput): Promise<Plan> {
  const envelope = await callRpc(client, 'operator_update_plan', {
    p_code: input.code,
    p_monthly_price_piasters: input.monthlyPricePiasters,
    p_paid_course_limit: input.paidCourseLimit,
    p_video_hour_cap_hours: input.videoHourCapHours,
    p_commission_rate_basis_points: input.commissionRateBasisPoints,
    p_is_active: input.isActive,
  })
  return mapPlan(envelope.plan as Raw)
}

// ---------------------------------------------------------------------------
// Phase 3b maker-checker stubs (T090 tests-first; payouts/write-offs are not
// part of T008 and have no RPC yet, so these stay unimplemented).
// ---------------------------------------------------------------------------

export function listOperators(_client: SupabaseClient): Promise<Array<{ userId: string }>> {
  void _client
  throw new Error('not implemented')
}
export function canActAsOperator(_client: SupabaseClient, _sessionUserId: string): Promise<boolean> {
  void _client
  void _sessionUserId
  throw new Error('not implemented')
}
export function recordPayoutApproval(
  _client: SupabaseClient,
  _sessionUserId: string,
  _payoutId: string,
): Promise<void> {
  void _client
  void _sessionUserId
  void _payoutId
  throw new Error('not implemented')
}
export function recordDebtWriteOffApproval(
  _client: SupabaseClient,
  _sessionUserId: string,
  _writeOffId: string,
): Promise<void> {
  void _client
  void _sessionUserId
  void _writeOffId
  throw new Error('not implemented')
}
export function checkBackupOperatorReady(_client: SupabaseClient): Promise<boolean> {
  void _client
  throw new Error('not implemented')
}
