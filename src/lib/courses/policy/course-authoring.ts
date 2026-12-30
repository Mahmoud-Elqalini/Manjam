/**
 * Pure authoring policy decisions mirroring the database operations in
 * migrations 0027/0031. The database remains authoritative; these helpers
 * exist for client-side readiness/UX checks and contract tests.
 */

export function decideFirstCoursePublication(facts: {
  priorCourseApproved: boolean
  priorCourseInReview: boolean
}): { allowed: boolean; reason?: string } {
  if (facts.priorCourseApproved) return { allowed: true }
  return { allowed: false, reason: 'first_course_review_required' }
}

export function decideHardDelete(facts: {
  hasEnrollment: boolean
  countsTowardFreeLimit: boolean
}): { allowed: boolean; reason?: string } {
  if (facts.hasEnrollment) return { allowed: false, reason: 'course_has_enrollments' }
  if (facts.countsTowardFreeLimit) return { allowed: false, reason: 'free_course_limit' }
  return { allowed: false, reason: 'hard_delete_not_supported' }
}

export function decideCourseAccess(facts: {
  isOwner: boolean
  hasActiveEnrollment: boolean
  linkedGroupMember: boolean
}): boolean {
  return facts.isOwner || facts.hasActiveEnrollment
}

export function decideGroupLink(facts: {
  courseOwnerId: string
  groupOwnerId: string
}): { allowed: boolean; reason?: string } {
  if (facts.courseOwnerId === facts.groupOwnerId) return { allowed: true }
  return { allowed: false, reason: 'linked_group_not_owned' }
}

export function decideOwnerPurchase(facts: {
  buyerId: string
  courseOwnerId: string
}): boolean {
  return facts.buyerId !== facts.courseOwnerId
}

const ALLOWED_TRANSITIONS: Record<string, string[]> = {
  draft: ['in_review', 'published'],
  in_review: ['draft', 'published'],
  published: ['unpublished', 'taken_down'],
  unpublished: ['published', 'taken_down'],
  taken_down: ['draft', 'unpublished'],
}

export function decideCourseTransition(facts: {
  from: string
  to: string
}): { allowed: boolean; reason?: string } {
  const allowed = ALLOWED_TRANSITIONS[facts.from]?.includes(facts.to) ?? false
  return allowed ? { allowed: true } : { allowed: false, reason: 'invalid_status_transition' }
}
