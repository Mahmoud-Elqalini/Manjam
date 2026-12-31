# Proposal: cleanup of under-4 leftover Auth accounts

**Status:** proposal only — awaiting Mahmoud's decision. Nothing in this
document is implemented, and no account has been or will be deleted
without his explicit approval of the final mechanism and each batch.

## Problem

Registration creates the Supabase Auth account before date of birth is
checked. When the entered DOB is under the FR-025 minimum age of 4,
`registration_register_demographics` returns
`registration_age_below_minimum` and stores nothing — but the Auth
account remains. That leftover account:

- can sign in (after email confirmation) and is then held at
  `/dashboard/account/age` by the Next proxy gate, forever, because it
  can never register an under-4 DOB;
- still holds the email address, so the same email cannot be registered
  fresh (e.g. by a guardian, or later when the child is old enough)
  without first recovering/resetting that account;
- bypasses the proxy gate when calling Supabase directly, like any
  no-demographics account (see the FR-025 enforcement-boundary note in
  `spec.md`); legacy exam/group RLS does not check demographics.

The same "no demographics" state also covers two innocent cases that
must not be swept up: an adult/minor who simply has not finished the
age step yet, and pre-FR-025 accounts. A mistyped DOB is also possible:
because a rejected under-4 attempt stores no demographics row, that user
can still register the correct DOB afterwards and become a normal
account. Any cleanup must preserve that escape hatch until the last
responsible moment.

## Options

1. **Do nothing; rely on the proxy gate.** Zero risk of deleting a real
   user, but leftover accounts and squatted emails accumulate, and the
   direct-RPC bypass remains for them.
2. **Operator-reviewed deletion after a grace period (recommended).**
   Candidates are listed for an operator after ~30 days; a human checks
   each one against the criteria below and approves deletion in
   batches. Slow, but no automated deletion of a child's or a
   mistyping adult's account.
3. **Immediate automatic deletion on an under-4 attempt.** Cleanest
   data, worst failure mode: a guardian/adult who mistypes a birth year
   loses the account and must re-register (and re-confirm email) with
   no explanation path; also deletes evidence of the attempt.
4. **Disable/ban instead of delete.** Keeps the email squatted and the
   row forever; only useful if audit retention turns out to require it.

## Recommended design (option 2)

1. **Record the attempt, not the DOB.** In a future migration,
   `registration_register_demographics` writes an audit event on an
   under-4 rejection containing only the user id, timestamp, and
   `age_band = 'under_4'` — never the entered date of birth. Today the
   rejection stores nothing, so under-4 leftovers cannot yet be told
   apart from "has not finished registration" accounts; until that
   event exists, the operator list can only be "no demographics +
   account older than the grace period + no activity", which needs
   extra care. Successful demographics registration removes the account
   from candidacy permanently.
2. **Candidate criteria (all must hold):** under-4 attempt recorded (or,
   pre-audit-event, no demographics); account created at least 30 days
   ago; no demographics row; no guardian link, consent record, teacher
   approval/application, operator capability, course, enrollment, or
   payment; no legacy exam/group activity. Any single hit removes the
   account from the batch for manual review.
3. **Operator review.** An operator sees the candidate list (email,
   created date, last sign-in, attempt count — no DOB exists to show),
   confirms the criteria, and approves a batch. Deletion is never
   fully automatic and never runs from a client-callable RPC.
4. **Deletion.** Server-side only, via the Supabase Auth admin API with
   the service-role key held server-side (never in the browser, never
   in chat). Before deleting, re-check the criteria inside the same
   run, because FK behavior is mixed: demographics/links/consents
   cascade, but operator capability, course ownership, and consent-actor
   references are `ON DELETE RESTRICT` and will (correctly) block
   deletion of an account that has real activity — such a failure
   removes the account from candidacy and is reported, not forced.
5. **Audit trail.** Keep one append-only audit row per deletion:
   operator, timestamp, reason (`under_4_leftover`), and a hash of the
   user id/email rather than the child's email in plain text, so the
   cleanup itself does not retain the personal data it removed.
6. **After deletion** the email is free to register again. No email is
   sent to the leftover address by default (it may be a child's or a
   mistyped address); if Mahmoud prefers a notice before deletion, it
   goes to the account email during the grace period with a "finish
   registration" link, which also rescues mistyped-DOB adults.

## Decisions needed from Mahmoud

- Approve option 2 (operator-reviewed, ~30-day grace), pick another
  option, or defer cleanup entirely.
- Grace period length, and whether to send a pre-deletion notice email.
- Whether to add the under-4 attempt audit event now (small migration,
  no DOB stored) so candidates are identifiable, or wait until cleanup
  is actually scheduled.

Until then: no deletion code, no scheduled job, no account touched.
T060 remains unchecked; this proposal does not close any part of it.
