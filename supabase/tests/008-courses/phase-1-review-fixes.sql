-- Review fixes (88f493a): markdown parity, operator plans, nullable config
-- clearing, first-course rejection reason, operator display name/email.
-- Harness wraps in one transaction and rolls back. Local/test DB only.
CREATE OR REPLACE FUNCTION pg_temp.case_pass(p_case text, p_detail text)
RETURNS void LANGUAGE plpgsql AS $$ BEGIN RAISE NOTICE 'CASE_RESULT|%|PASS|%', p_case, p_detail; END; $$;
CREATE OR REPLACE FUNCTION pg_temp.assert_true(p_case text, p_condition boolean, p_detail text)
RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  IF p_condition IS DISTINCT FROM true THEN RAISE EXCEPTION 'CASE_FAIL|%|%', p_case, p_detail; END IF;
  PERFORM pg_temp.case_pass(p_case, p_detail); END; $$;
CREATE OR REPLACE FUNCTION pg_temp.act(p_uid text)
RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  PERFORM set_config('request.jwt.claim.sub', COALESCE(p_uid,''), true);
  PERFORM set_config('request.jwt.claims', CASE WHEN p_uid IS NULL THEN '{}'
    ELSE jsonb_build_object('sub',p_uid,'role','authenticated')::text END, true);
END; $$;

-- 1. Shared markdown case table (tests/fixtures/course-markdown-cases.json)
DO $$
DECLARE r record; v text; n int := 0;
BEGIN
  FOR r IN SELECT * FROM (VALUES
  ('arr[i][j] = matrix[row][col]', NULL),
  ('handlers[name](event) fires on click', NULL),
  ('handlers[name](event.target) fires on click', NULL),
  ('handlers[name](e.x)', NULL),
  ('arr[i](x / 2)', NULL),
  ('Use `List<int>` and `handlers[name](event)` here', NULL),
  ('Run it at http://localhost:3000 locally', NULL),
  ('The "<div>" element wraps content', NULL),
  ('```ts
const el = "<div>" // [x](https://example.com)
```', NULL),
  ('```js
const s = `<div>${x}</div>`
```', NULL),
  ('~~~html
<div></div>
~~~', NULL),
  ('Inline `![alt](https://example.com/x.png)` is code', NULL),
  ('[plain](chapter)', NULL),
  ('[click](https://example.com)', 'markdown_links_not_allowed'),
  ('[a](x.y)', 'markdown_links_not_allowed'),
  ('[call](tel:123)', 'markdown_links_not_allowed'),
  ('[docs](/guide/start)', 'markdown_links_not_allowed'),
  ('[docs](www.example.com)', 'markdown_links_not_allowed'),
  ('[ref]: https://example.com', 'markdown_links_not_allowed'),
  ('<https://example.com>', 'markdown_links_not_allowed'),
  ('javascript:alert(1)', 'markdown_links_not_allowed'),
  ('![alt](https://example.com/x.png)', 'markdown_images_not_allowed'),
  ('![a](x)', 'markdown_images_not_allowed'),
  ('Click[here](https://evil.com)', 'markdown_links_not_allowed'),
  ('see[this](www.x.com)', 'markdown_links_not_allowed'),
  ('Click[here](tel:123)', 'markdown_links_not_allowed'),
  ('Click[here](//evil.com)', 'markdown_links_not_allowed'),
  ('[here](//evil.com)', 'markdown_links_not_allowed'),
  ('see[this](//evil.com/path)', 'markdown_links_not_allowed'),
  ('<b>bold</b>', 'markdown_html_not_allowed'),
  ('`<b>x</b>` then <b>bold</b>', 'markdown_html_not_allowed')
  ) AS t(txt, expected) LOOP
    v := private.course_markdown_error(r.txt);
    IF v IS DISTINCT FROM r.expected THEN
      RAISE EXCEPTION 'CASE_FAIL|markdown-parity|text=% expected=% got=%', r.txt, r.expected, v;
    END IF;
    n := n + 1;
  END LOOP;
  PERFORM pg_temp.case_pass('markdown-parity', n || ' shared cases match client policy');
END $$;

-- Fixtures: 201 operator, 202 owner(approved), 203 applicant(pending), 204 other
INSERT INTO auth.users (id, email) VALUES
 ('09000000-0000-4000-8000-000000000201','op@example.test'),
 ('09000000-0000-4000-8000-000000000202','mona@example.test'),
 ('09000000-0000-4000-8000-000000000203','applicant@example.test'),
 ('09000000-0000-4000-8000-000000000204','other@example.test')
ON CONFLICT (id) DO NOTHING;
INSERT INTO public.profiles (id, full_name) VALUES
 ('09000000-0000-4000-8000-000000000201','Operator One'),
 ('09000000-0000-4000-8000-000000000202','Mona Teacher'),
 ('09000000-0000-4000-8000-000000000203','Adam Applicant'),
 ('09000000-0000-4000-8000-000000000204','Other User')
ON CONFLICT (id) DO UPDATE SET full_name = EXCLUDED.full_name;
INSERT INTO private.user_demographics (user_id, date_of_birth)
SELECT id, '1990-01-01' FROM auth.users WHERE id::text LIKE '09000000-%00000000020%'
ON CONFLICT (user_id) DO NOTHING;
INSERT INTO public.operator_capabilities (user_id) VALUES ('09000000-0000-4000-8000-000000000201')
ON CONFLICT DO NOTHING;
INSERT INTO public.teacher_terms_acceptances (teacher_user_id, terms_version)
VALUES ('09000000-0000-4000-8000-000000000202','placeholder-v1') ON CONFLICT DO NOTHING;
INSERT INTO public.teacher_approvals (teacher_user_id, status) VALUES
 ('09000000-0000-4000-8000-000000000202','approved'),
 ('09000000-0000-4000-8000-000000000203','pending')
ON CONFLICT (teacher_user_id) DO UPDATE SET status = EXCLUDED.status;
INSERT INTO public.courses (id, owner_id, title, price_piasters, access_duration_months, status)
VALUES ('09000000-0000-4000-8000-000000000301','09000000-0000-4000-8000-000000000202','Algebra',1000,6,'in_review')
ON CONFLICT (id) DO UPDATE SET status='in_review', first_course_reviewed_at=NULL;
INSERT INTO public.lessons (course_id, title, position)
SELECT '09000000-0000-4000-8000-000000000301','Intro',0
WHERE NOT EXISTS (SELECT 1 FROM public.lessons WHERE course_id='09000000-0000-4000-8000-000000000301');

-- 2. Operator sees deactivated plans; course_list_plans unchanged; non-operator denied
UPDATE public.plans SET is_active = false WHERE code = 'pro';
SELECT pg_temp.act('09000000-0000-4000-8000-000000000201');
SELECT pg_temp.assert_true('operator-plans-all',
  (SELECT count(*) FROM jsonb_array_elements(public.operator_list_plans() -> 'plans')) = 3
  AND public.operator_list_plans()::text LIKE '%"code": "pro"%'
  AND (SELECT count(*) FROM jsonb_array_elements(public.course_list_plans() -> 'plans')) = 2,
  'operator list includes inactive pro, public list still active-only');
SELECT pg_temp.act('09000000-0000-4000-8000-000000000204');
SELECT pg_temp.assert_true('operator-plans-denied',
  public.operator_list_plans() ->> 'error_code' = 'operator_required', 'non-operator denied');

-- 3. Nullable config cleared via SQL NULL (PostgREST JSON null); non-nullable rejected
SELECT pg_temp.act('09000000-0000-4000-8000-000000000201');
SELECT pg_temp.assert_true('config-set-number',
  (public.operator_set_configuration('gateway_fee_fixed_piasters','250'::jsonb) ->> 'ok')::boolean, 'set 250');
SELECT pg_temp.assert_true('config-clear-null',
  (public.operator_set_configuration('gateway_fee_fixed_piasters', NULL) ->> 'ok')::boolean,
  'SQL NULL accepted for nullable key');
SELECT pg_temp.assert_true('config-clear-stored-jsonb-null',
  (SELECT value FROM public.configuration WHERE key='gateway_fee_fixed_piasters') = 'null'::jsonb,
  'stored as jsonb null');
SELECT pg_temp.assert_true('config-clear-nonnullable-denied',
  public.operator_set_configuration('max_material_bytes', NULL) ->> 'error_code' = 'invalid_configuration_value',
  'non-nullable key rejects NULL');
SELECT pg_temp.assert_true('config-clear-boolean-denied',
  public.operator_set_configuration('payments_enabled', NULL) ->> 'error_code' = 'invalid_configuration_value',
  'boolean key rejects NULL');

-- 5. Operator queues carry display name + email only
SELECT pg_temp.assert_true('applications-name-email',
  public.operator_list_teacher_applications('pending')::text LIKE '%Adam Applicant%'
  AND public.operator_list_teacher_applications('pending')::text LIKE '%applicant@example.test%',
  'applicant name/email present');
SELECT pg_temp.assert_true('reviews-name-email',
  public.operator_list_course_reviews()::text LIKE '%Mona Teacher%'
  AND public.operator_list_course_reviews()::text LIKE '%mona@example.test%',
  'owner name/email present');

-- 4. Rejection reason: owner sees it, other does not, resubmit/approve clears
SELECT pg_temp.assert_true('review-reject',
  (public.operator_review_course('09000000-0000-4000-8000-000000000301','reject','Fix lesson 1 audio') ->> 'ok')::boolean,
  'operator rejects with reason');
SELECT pg_temp.act('09000000-0000-4000-8000-000000000202');
SELECT pg_temp.assert_true('owner-sees-rejection-reason',
  public.course_get_mine('09000000-0000-4000-8000-000000000301')::text LIKE '%Fix lesson 1 audio%',
  'owner sees reason');
SELECT pg_temp.act('09000000-0000-4000-8000-000000000204');
SELECT pg_temp.assert_true('other-cannot-see-reason',
  public.course_get_mine('09000000-0000-4000-8000-000000000301')::text NOT LIKE '%Fix lesson 1 audio%',
  'non-owner gets no reason');
SELECT pg_temp.act('09000000-0000-4000-8000-000000000202');
SELECT pg_temp.assert_true('resubmit-ok',
  (public.course_transition('09000000-0000-4000-8000-000000000301','submit') ->> 'ok')::boolean,
  'resubmission succeeds');
SELECT pg_temp.assert_true('resubmit-clears-reason',
  public.course_get_mine('09000000-0000-4000-8000-000000000301')::text NOT LIKE '%Fix lesson 1 audio%',
  'resubmission clears reason');
SELECT pg_temp.act('09000000-0000-4000-8000-000000000201');
SELECT pg_temp.assert_true('review-reject-again',
  (public.operator_review_course('09000000-0000-4000-8000-000000000301','reject','Second reason') ->> 'ok')::boolean,
  'reject again');
SELECT pg_temp.act('09000000-0000-4000-8000-000000000202');
SELECT public.course_transition('09000000-0000-4000-8000-000000000301','submit');
SELECT pg_temp.act('09000000-0000-4000-8000-000000000201');
SELECT pg_temp.assert_true('approve-ok',
  (public.operator_review_course('09000000-0000-4000-8000-000000000301','approve') ->> 'ok')::boolean,
  'approval succeeds');
SELECT pg_temp.assert_true('approve-clears-reason',
  (SELECT first_course_rejection_reason FROM public.courses
   WHERE id='09000000-0000-4000-8000-000000000301') IS NULL,
  'approval clears reason');
