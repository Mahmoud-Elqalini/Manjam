import { spawnSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'

// T007: Auth + PostgREST verification for operator/authoring (0027), age/consent (0028/0029), and cover (0030) RPCs.
// Creates throwaway users through the local Auth Admin API, signs in for real
// JWTs, and calls the RPCs over HTTP exactly as the app does. Local Supabase
// only: refuses to run against a non-loopback API URL. All fixtures and users
// are deleted in cleanup, including on failure.

const root = process.cwd()
const suffix = randomUUID().slice(0, 8)
const password = `Ph1-${randomUUID()}!aA1`

type CaseResult = { caseId: string; status: 'PASS' | 'FAIL'; detail: string }
const cases: CaseResult[] = []

function record(caseId: string, ok: boolean, detail: string) {
  cases.push({ caseId, status: ok ? 'PASS' : 'FAIL', detail })
  if (!ok) throw new Error(`CASE_FAIL|${caseId}|${detail}`)
}

function localSupabaseEnv() {
  const result = spawnSync('npx', ['supabase', 'status', '-o', 'env'], {
    cwd: root,
    encoding: 'utf8',
    shell: true,
    maxBuffer: 8 * 1024 * 1024,
  })
  if (result.error) throw result.error
  if (result.status !== 0) {
    throw new Error(result.stderr || 'npx supabase status failed; is local Supabase running?')
  }
  const env = new Map<string, string>()
  for (const line of result.stdout.split(/\r?\n/)) {
    const match = line.match(/^([A-Z_]+)="?([^"]*)"?$/)
    if (match) env.set(match[1], match[2])
  }
  const apiUrl = env.get('API_URL') ?? ''
  const host = new URL(apiUrl).hostname
  if (host !== '127.0.0.1' && host !== 'localhost') {
    throw new Error(`Refusing to run against non-local Supabase API_URL host: ${host}`)
  }
  const anonKey = env.get('ANON_KEY') ?? ''
  const serviceKey = env.get('SERVICE_ROLE_KEY') ?? ''
  if (!anonKey || !serviceKey) throw new Error('ANON_KEY/SERVICE_ROLE_KEY missing from supabase status')
  return { apiUrl, anonKey, serviceKey }
}

function psql(sql: string) {
  const lookup = spawnSync(
    'docker',
    ['ps', '--filter', 'name=supabase_db_manjam', '--format', '{{.Names}}'],
    { cwd: root, encoding: 'utf8' },
  )
  const container = lookup.stdout.trim().split(/\r?\n/).find(Boolean)
  if (!container) throw new Error('Local Supabase database container supabase_db_manjam is not running')
  const result = spawnSync(
    'docker',
    ['exec', '-i', container, 'psql', '-U', 'postgres', '-d', 'postgres', '-v', 'ON_ERROR_STOP=1', '-t', '-A'],
    { cwd: root, encoding: 'utf8', input: sql, maxBuffer: 8 * 1024 * 1024 },
  )
  if (result.status !== 0) throw new Error(`${result.stdout}${result.stderr}`)
  return result.stdout.trim()
}


function dobYearsAgo(years: number) {
  const d = new Date()
  d.setFullYear(d.getFullYear() - years)
  return d.toISOString().slice(0, 10)
}

async function main() {
  const { apiUrl, anonKey, serviceKey } = localSupabaseEnv()
  const userIds: string[] = []
  let courseId = ''
  let priorConfig = ''
  const configKeys = ['uploads_enabled', 'max_material_bytes', 'teacher_terms_version', 'learner_consent_terms_version', 'gateway_fee_fixed_piasters']

  async function createUser(label: string) {
    const email = `phase1-${label}-${suffix}@example.test`
    const res = await fetch(`${apiUrl}/auth/v1/admin/users`, {
      method: 'POST',
      headers: { apikey: serviceKey, Authorization: `Bearer ${serviceKey}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ email, password, email_confirm: true }),
    })
    const body = (await res.json()) as { id?: string }
    if (!res.ok || !body.id) throw new Error(`createUser ${label} failed: ${res.status} ${JSON.stringify(body)}`)
    userIds.push(body.id)
    const tokenRes = await fetch(`${apiUrl}/auth/v1/token?grant_type=password`, {
      method: 'POST',
      headers: { apikey: anonKey, 'Content-Type': 'application/json' },
      body: JSON.stringify({ email, password }),
    })
    const tokenBody = (await tokenRes.json()) as { access_token?: string }
    if (!tokenRes.ok || !tokenBody.access_token) {
      throw new Error(`signIn ${label} failed: ${tokenRes.status} ${JSON.stringify(tokenBody)}`)
    }
    return { id: body.id, jwt: tokenBody.access_token }
  }

  async function rpc(name: string, jwt: string | null, args: Record<string, unknown>, key = anonKey) {
    const res = await fetch(`${apiUrl}/rest/v1/rpc/${name}`, {
      method: 'POST',
      headers: { apikey: key, Authorization: `Bearer ${jwt ?? key}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(args),
    })
    const text = await res.text()
    let body: unknown = null
    try { body = JSON.parse(text) } catch { body = text }
    return { status: res.status, body: body as Record<string, unknown> }
  }

  const okEnv = (r: { status: number; body: Record<string, unknown> }) => r.status === 200 && r.body.ok === true
  const errEnv = (r: { status: number; body: Record<string, unknown> }, code: string) =>
    r.status === 200 && r.body.ok === false && r.body.error_code === code

  try {
    const operator = await createUser('operator')
    const teacher = await createUser('teacher')
    const other = await createUser('other')
    const guardian = await createUser('guardian')
    const teen = await createUser('teen')
    const child = await createUser('child')
    record('T007.http.auth_signin', true, 'six throwaway users created and signed in via Auth API')

    priorConfig = psql(
      `SELECT COALESCE(string_agg(key || '=' || value::text, E'\\n'), '') FROM public.configuration ` +
      `WHERE key IN (${configKeys.map((k) => `'${k}'`).join(',')});`,
    )
    psql(`
      INSERT INTO public.operator_capabilities (user_id, granted_by) VALUES ('${operator.id}', NULL);
      INSERT INTO public.configuration (key, value) VALUES
        ('uploads_enabled', 'true'::jsonb),
        ('max_material_bytes', '1048576'::jsonb),
        ('teacher_terms_version', '"placeholder-v1"'::jsonb),
        ('learner_consent_terms_version', '"placeholder-v1"'::jsonb)
      ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
    `)

    // Age/consent: demographics bands, DOB never returned
    const teacherDemo = await rpc('registration_register_demographics', teacher.jwt, { p_date_of_birth: dobYearsAgo(30) })
    record('T007.http.register_adult', okEnv(teacherDemo) && teacherDemo.body.age_band === 'adult'
      && !JSON.stringify(teacherDemo.body).includes(dobYearsAgo(30)),
      `status=${teacherDemo.status} body=${JSON.stringify(teacherDemo.body)}`)
    await rpc('registration_register_demographics', guardian.jwt, { p_date_of_birth: dobYearsAgo(40) })
    await rpc('registration_register_demographics', other.jwt, { p_date_of_birth: dobYearsAgo(35) })
    const teenDemo = await rpc('registration_register_demographics', teen.jwt, { p_date_of_birth: dobYearsAgo(16) })
    record('T007.http.register_teen', okEnv(teenDemo) && teenDemo.body.age_band === 'age_15_17',
      `status=${teenDemo.status} body=${JSON.stringify(teenDemo.body)}`)
    const childDemo = await rpc('registration_register_demographics', child.jwt, { p_date_of_birth: dobYearsAgo(10) })
    record('T007.http.register_child', okEnv(childDemo) && childDemo.body.age_band === 'age_4_14'
      && childDemo.body.requires_guardian === true,
      `status=${childDemo.status} body=${JSON.stringify(childDemo.body)}`)

    // Operator/authoring: apply, review, create, submit, publish
    const apply = await rpc('teacher_apply', teacher.jwt, { p_terms_version: 'placeholder-v1' })
    record('T007.http.teacher_apply', okEnv(apply) && typeof apply.body.application_id === 'string',
      `status=${apply.status} body=${JSON.stringify(apply.body)}`)
    const applicationId = apply.body.application_id as string
    const status = await rpc('teacher_application_status', teacher.jwt, {})
    record('T007.http.teacher_application_status', okEnv(status) && status.body.status === 'pending',
      `status=${status.status} body=${JSON.stringify(status.body)}`)
    const nonOpReview = await rpc('operator_review_teacher_application', other.jwt,
      { p_application_id: applicationId, p_decision: 'approve' })
    record('T007.http.non_operator_review_deny', errEnv(nonOpReview, 'operator_required'),
      `status=${nonOpReview.status} body=${JSON.stringify(nonOpReview.body)}`)
    const approve = await rpc('operator_review_teacher_application', operator.jwt,
      { p_application_id: applicationId, p_decision: 'approve' })
    record('T007.http.operator_approve_teacher', okEnv(approve) && approve.body.status === 'approved',
      `status=${approve.status} body=${JSON.stringify(approve.body)}`)

    // Review 88f493a item 3: JSON null over PostgREST clears nullable keys only
    const setFee = await rpc('operator_set_configuration', operator.jwt,
      { p_key: 'gateway_fee_fixed_piasters', p_value: 250 })
    record('T007.http.config_set_nullable', okEnv(setFee),
      `status=${setFee.status} body=${JSON.stringify(setFee.body)}`)
    const clearFee = await rpc('operator_set_configuration', operator.jwt,
      { p_key: 'gateway_fee_fixed_piasters', p_value: null })
    record('T007.http.config_clear_nullable_json_null', okEnv(clearFee) && clearFee.body.value === null,
      `status=${clearFee.status} body=${JSON.stringify(clearFee.body)}`)
    const clearNonNullable = await rpc('operator_set_configuration', operator.jwt,
      { p_key: 'max_material_bytes', p_value: null })
    record('T007.http.config_clear_nonnullable_deny',
      errEnv(clearNonNullable, 'invalid_configuration_value'),
      `status=${clearNonNullable.status} body=${JSON.stringify(clearNonNullable.body)}`)

    const created = await rpc('course_create', teacher.jwt, {
      p_title: `HTTP phase1 course ${suffix}`, p_description: null,
      p_price_piasters: 1000, p_access_duration_months: 6, p_unlimited_access: false,
    })
    const course = created.body.course as Record<string, unknown> | undefined
    record('T007.http.course_create', okEnv(created) && typeof course?.course_id === 'string',
      `status=${created.status} body=${JSON.stringify(created.body)}`)
    courseId = course?.course_id as string
    const lesson = await rpc('lesson_create', teacher.jwt, { p_course_id: courseId, p_title: 'Lesson 1' })
    record('T007.http.lesson_create', okEnv(lesson),
      `status=${lesson.status} body=${JSON.stringify(lesson.body)}`)

    // Cover: private original lifecycle
    const coverKey = `courses/${courseId}/cover/${randomUUID()}.jpg`
    const coverBegin = await rpc('course_cover_begin_upload', teacher.jwt, {
      p_course_id: courseId, p_object_key: coverKey, p_file_name: 'cover.jpg',
      p_content_type: 'image/jpeg', p_size_bytes: 500,
    })
    record('T007.http.cover_begin', okEnv(coverBegin) && typeof coverBegin.body.asset_id === 'string',
      `status=${coverBegin.status} body=${JSON.stringify(coverBegin.body)}`)
    const coverAssetId = coverBegin.body.asset_id as string
    const coverSelfReady = await rpc('course_cover_transition_upload', teacher.jwt,
      { p_asset_id: coverAssetId, p_to_state: 'ready' })
    record('T007.http.cover_transition_owner_deny', coverSelfReady.status >= 400,
      `status=${coverSelfReady.status} body=${JSON.stringify(coverSelfReady.body)}`)
    const coverReady = await rpc('course_cover_transition_upload', null,
      { p_asset_id: coverAssetId, p_to_state: 'ready' }, serviceKey)
    record('T007.http.cover_transition_server_ready', okEnv(coverReady),
      `status=${coverReady.status} body=${JSON.stringify(coverReady.body)}`)
    const coverGet = await rpc('course_cover_get', teacher.jwt, { p_course_id: courseId })
    const cover = coverGet.body.cover as Record<string, unknown> | undefined
    record('T007.http.cover_owner_get', okEnv(coverGet) && cover?.provider_object_key === coverKey,
      `status=${coverGet.status} body=${JSON.stringify(coverGet.body)}`)
    const coverOther = await rpc('course_cover_get', other.jwt, { p_course_id: courseId })
    record('T007.http.cover_other_deny_no_key', coverOther.body.ok === false
      && !JSON.stringify(coverOther.body).includes(coverKey),
      `status=${coverOther.status} body=${JSON.stringify(coverOther.body)}`)

    const submit = await rpc('course_transition', teacher.jwt, { p_course_id: courseId, p_action: 'submit' })
    const submitted = submit.body.course as Record<string, unknown> | undefined
    record('T007.http.first_course_submit_review', okEnv(submit) && submitted?.status === 'in_review',
      `status=${submit.status} body=${JSON.stringify(submit.body)}`)
    const publish = await rpc('operator_review_course', operator.jwt,
      { p_course_id: courseId, p_decision: 'approve' })
    const published = publish.body.course as Record<string, unknown> | undefined
    record('T007.http.operator_approve_publishes', okEnv(publish) && published?.status === 'published',
      `status=${publish.status} body=${JSON.stringify(publish.body)}`)

    // Cover derivative + public read
    const derivativeKey = `courses/${courseId}/cover-public/${randomUUID()}.jpg`
    const derivative = await rpc('course_cover_register_derivative', teacher.jwt, {
      p_course_id: courseId, p_object_key: derivativeKey, p_content_type: 'image/jpeg', p_size_bytes: 300,
    })
    record('T007.http.cover_register_derivative', okEnv(derivative),
      `status=${derivative.status} body=${JSON.stringify(derivative.body)}`)
    const publicGet = await rpc('course_public_cover_get', other.jwt, { p_course_id: courseId })
    const publicCover = publicGet.body.cover as Record<string, unknown> | undefined
    record('T007.http.public_cover_allow_published', okEnv(publicGet)
      && publicCover?.provider_object_key === derivativeKey
      && !JSON.stringify(publicGet.body).includes(coverKey),
      `status=${publicGet.status} body=${JSON.stringify(publicGet.body)}`)
    const unpublish = await rpc('course_transition', teacher.jwt, { p_course_id: courseId, p_action: 'unpublish' })
    record('T007.http.course_unpublish', okEnv(unpublish),
      `status=${unpublish.status} body=${JSON.stringify(unpublish.body)}`)
    const publicAfter = await rpc('course_public_cover_get', other.jwt, { p_course_id: courseId })
    record('T007.http.public_cover_unavailable_unpublished',
      errEnv(publicAfter, 'public_cover_unavailable'),
      `status=${publicAfter.status} body=${JSON.stringify(publicAfter.body)}`)

    // Age/consent: guardian link, consent, payment eligibility
    const wrongCode = await rpc('guardian_create_link', guardian.jwt,
      { p_learner_user_id: teen.id, p_relationship_type: 'parent', p_link_code: 'wrong-code' })
    record('T007.http.guardian_link_wrong_code_uniform',
      errEnv(wrongCode, 'guardian_link_code_invalid') && !('learner_age_band' in wrongCode.body),
      `status=${wrongCode.status} body=${JSON.stringify(wrongCode.body)}`)
    const issued = await rpc('learner_issue_guardian_link_code', teen.jwt, {})
    record('T007.http.learner_issue_link_code', okEnv(issued) && typeof issued.body.link_code === 'string',
      `status=${issued.status} body=${JSON.stringify(issued.body)}`)
    const link = await rpc('guardian_create_link', guardian.jwt,
      { p_learner_user_id: teen.id, p_relationship_type: 'parent', p_link_code: issued.body.link_code })
    record('T007.http.guardian_link_create', okEnv(link) && typeof link.body.link_id === 'string',
      `status=${link.status} body=${JSON.stringify(link.body)}`)
    const accept = await rpc('learner_accept_guardian_link', teen.jwt, { p_link_id: link.body.link_id })
    record('T007.http.teen_accept_link', okEnv(accept) && accept.body.status === 'active',
      `status=${accept.status} body=${JSON.stringify(accept.body)}`)
    const consent = await rpc('consent_grant', guardian.jwt,
      { p_learner_user_id: teen.id, p_terms_version: 'placeholder-v1' })
    record('T007.http.consent_grant', okEnv(consent) && consent.body.consent_active === true,
      `status=${consent.status} body=${JSON.stringify(consent.body)}`)
    const eligible = await rpc('payment_eligibility', guardian.jwt, { p_learner_user_id: teen.id })
    record('T007.http.payment_eligibility_guardian_allow', okEnv(eligible) && eligible.body.eligible === true,
      `status=${eligible.status} body=${JSON.stringify(eligible.body)}`)
    const unrelated = await rpc('payment_eligibility', teacher.jwt, { p_learner_user_id: teen.id })
    record('T007.http.payment_eligibility_unrelated_deny', errEnv(unrelated, 'payer_not_authorized'),
      `status=${unrelated.status} body=${JSON.stringify(unrelated.body)}`)
    const withdraw = await rpc('consent_withdraw', guardian.jwt,
      { p_learner_user_id: teen.id, p_terms_version: 'placeholder-v1' })
    record('T007.http.consent_withdraw', okEnv(withdraw),
      `status=${withdraw.status} body=${JSON.stringify(withdraw.body)}`)
    const afterWithdraw = await rpc('payment_eligibility', guardian.jwt, { p_learner_user_id: teen.id })
    record('T007.http.payment_blocked_after_withdraw',
      okEnv(afterWithdraw) && afterWithdraw.body.eligible === false,
      `status=${afterWithdraw.status} body=${JSON.stringify(afterWithdraw.body)}`)

    // Cross-cutting: forged identity, anon, service_role
    const forged = await rpc('course_create', other.jwt, {
      p_title: 'Forged', p_description: null, p_price_piasters: 1000,
      p_access_duration_months: 6, p_unlimited_access: false, p_user_id: teacher.id,
    })
    record('T007.http.forged_identity_rejected', forged.status >= 400,
      `status=${forged.status} body=${JSON.stringify(forged.body)}`)
    const anon = await rpc('teacher_application_status', null, {})
    record('T007.http.anon_deny', anon.status >= 400,
      `status=${anon.status} body=${JSON.stringify(anon.body)}`)
    const service = await rpc('teacher_application_status', null, {}, serviceKey)
    record('T007.http.service_role_user_rpc_deny', service.status >= 400,
      `status=${service.status} body=${JSON.stringify(service.body)}`)
  } finally {
    try {
      if (courseId) {
        psql(`
          UPDATE public.courses SET cover_asset_id = NULL, public_cover_asset_id = NULL WHERE id = '${courseId}';
          DELETE FROM public.course_assets WHERE course_id = '${courseId}';
          DELETE FROM public.lessons WHERE course_id = '${courseId}';
          DELETE FROM public.courses WHERE id = '${courseId}';
        `)
      }
      if (userIds.length) {
        const ids = userIds.map((id) => `'${id}'`).join(',')
        psql(`
          DELETE FROM public.consent_records WHERE learner_user_id IN (${ids}) OR guardian_user_id IN (${ids}) OR consent_actor_user_id IN (${ids});
          DELETE FROM public.guardian_learner_links WHERE guardian_user_id IN (${ids}) OR learner_user_id IN (${ids});
          DELETE FROM private.guardian_link_codes WHERE learner_user_id IN (${ids});
          DELETE FROM private.guardian_link_attempts WHERE guardian_user_id IN (${ids}) OR learner_user_id IN (${ids});
          DELETE FROM private.user_demographics WHERE user_id IN (${ids});
          DELETE FROM public.teacher_terms_acceptances WHERE teacher_user_id IN (${ids});
          DELETE FROM public.teacher_approvals WHERE teacher_user_id IN (${ids});
          DELETE FROM public.operator_capabilities WHERE user_id IN (${ids});
          DELETE FROM public.audit_log WHERE actor_user_id IN (${ids});
        `)
      }
      const restore = priorConfig
        ? priorConfig.split(/\r?\n/).filter(Boolean).map((line) => {
            const eq = line.indexOf('=')
            return `INSERT INTO public.configuration (key, value) VALUES ('${line.slice(0, eq)}', '${line.slice(eq + 1)}'::jsonb) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;`
          }).join('\n')
        : `DELETE FROM public.configuration WHERE key IN (${configKeys.map((k) => `'${k}'`).join(',')});`
      psql(restore)
    } catch (cleanupError) {
      console.error(`fixture cleanup failed: ${String(cleanupError)}`)
    }
    for (const id of userIds) {
      await fetch(`${apiUrl}/auth/v1/admin/users/${id}`, {
        method: 'DELETE',
        headers: { apikey: serviceKey, Authorization: `Bearer ${serviceKey}` },
      }).catch(() => undefined)
    }
  }

  const failed = cases.filter((item) => item.status === 'FAIL')
  console.log(JSON.stringify({
    fixture: 'local Supabase Auth/PostgREST, throwaway users deleted',
    caseCount: cases.length,
    passing: cases.length - failed.length,
    failed,
    cases: cases.map(({ caseId, status }) => ({ caseId, status })),
  }, null, 2))
  if (failed.length > 0) throw new Error(`${failed.length} Auth/PostgREST case(s) failed`)
}

main().catch((error: unknown) => {
  console.error(error instanceof Error ? error.stack ?? error.message : String(error))
  console.log(JSON.stringify({ caseCount: cases.length, passing: cases.filter((c) => c.status === 'PASS').length, cases }, null, 2))
  process.exitCode = 1
})
