import { describe, expect, it } from 'vitest'
import { decideTeacherApproval, decideFirstCourseReview, decideRefund, decideMakerChecker, decideFirstPayoutReadiness } from '../../../src/lib/courses/policy/operator-approval'

// SKIPPED (CI): T090 red tests against the operator-approval policy stub
// ('not implemented'). Implementing tasks are still open in
// specs/008-courses/tasks.md: T092 (backup operator/first payout), T037
// (refund decisions), T073 (payout maker-checker). One-operator approval and
// self-review denial are enforced today by the 0027 RPCs and covered by the
// 008 SQL/HTTP security suites. Un-skip when the policy is implemented.
describe.skip('operator approval policy (T090, implementations T092/T037/T073 pending)', () => {
  it('allows one operator for another teacher and denies self-approval', () => {
    expect(decideTeacherApproval({ operatorId: 'operator-a', subjectId: 'teacher-b', isOperator: true })).toBe(true)
    expect(decideTeacherApproval({ operatorId: 'operator-a', subjectId: 'operator-a', isOperator: true })).toBe(false)
  })
  it('denies teacher approval when the actor is not an operator', () => {
    expect(decideTeacherApproval({ operatorId: 'operator-a', subjectId: 'teacher-b', isOperator: false })).toBe(false)
  })
  it('allows first-course review by an operator other than the course owner', () => {
    expect(decideFirstCourseReview({ operatorId: 'operator-a', courseOwnerId: 'teacher-b', isOperator: true })).toBe(true)
    expect(decideFirstCourseReview({ operatorId: 'operator-a', courseOwnerId: 'operator-a', isOperator: true })).toBe(false)
  })
  it('denies first-course review when the actor is not an operator', () => {
    expect(decideFirstCourseReview({ operatorId: 'operator-a', courseOwnerId: 'teacher-b', isOperator: false })).toBe(false)
  })
  it.each(['requesterId', 'buyerId', 'beneficiaryId', 'courseOwnerId', 'payeeId'] as const)('denies a refund when the operator is the %s', (party) => {
    const facts = { operatorId: 'operator-a', requesterId: 'other', buyerId: 'other', beneficiaryId: 'other', courseOwnerId: 'other', payeeId: 'other', isOperator: true }
    expect(decideRefund({ ...facts, [party]: 'operator-a' })).toBe(false)
  })
  it('allows one independent operator to decide a refund', () => {
    expect(decideRefund({ operatorId: 'operator-a', requesterId: 'requester', buyerId: 'buyer', beneficiaryId: 'learner', courseOwnerId: 'teacher', payeeId: 'teacher', isOperator: true })).toBe(true)
  })
  it('denies refund decisions when the actor is not an operator', () => {
    expect(decideRefund({ operatorId: 'operator-a', requesterId: 'requester', buyerId: 'buyer', beneficiaryId: 'learner', courseOwnerId: 'teacher', payeeId: 'teacher', isOperator: false })).toBe(false)
  })
  it.each(['payout', 'debt_write_off'] as const)('requires distinct operators for %s', (action) => {
    expect(decideMakerChecker({ action, makerId: 'operator-a', checkerId: 'operator-a', payeeId: 'teacher-b', isOperator: true })).toBe(false)
    expect(decideMakerChecker({ action, makerId: 'operator-a', checkerId: 'operator-b', payeeId: 'teacher-b', isOperator: true })).toBe(true)
  })
  it.each(['payout', 'debt_write_off'] as const)('denies %s maker-checker decisions when the actor is not an operator', (action) => {
    expect(decideMakerChecker({ action, makerId: 'operator-a', checkerId: 'operator-b', payeeId: 'teacher-b', isOperator: false })).toBe(false)
  })
  it.each(['makerId', 'checkerId'] as const)('denies payout when %s is the payee', (party) => {
    expect(decideMakerChecker({ action: 'payout', makerId: party === 'makerId' ? 'teacher-a' : 'operator-a', checkerId: party === 'checkerId' ? 'teacher-a' : 'operator-b', payeeId: 'teacher-a', isOperator: true })).toBe(false)
  })
  it.each(['makerId', 'checkerId'] as const)('denies debt write-off when %s is the affected teacher', (party) => {
    expect(decideMakerChecker({ action: 'debt_write_off', makerId: party === 'makerId' ? 'teacher-a' : 'operator-a', checkerId: party === 'checkerId' ? 'teacher-a' : 'operator-b', payeeId: 'teacher-a', isOperator: true })).toBe(false)
  })
  it('blocks the first payout until two operators exist and the backup is tested', () => {
    expect(decideFirstPayoutReadiness({ operatorCount: 1, backupOperatorTested: false })).toMatchObject({ allowed: false })
    expect(decideFirstPayoutReadiness({ operatorCount: 2, backupOperatorTested: true })).toMatchObject({ allowed: true })
  })
})
