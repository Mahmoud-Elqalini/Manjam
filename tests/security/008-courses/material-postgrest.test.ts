import { spawnSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'

// T007/T010: Auth + PostgREST verification for the course-material RPCs.
// Creates throwaway users through the local Auth Admin API, signs in for real
// JWTs, and calls the RPCs over HTTP exactly as the app does. Local Supabase
// only: refuses to run against a non-loopback API URL. All fixtures and users
// are deleted in cleanup, including on failure.

const root = process.cwd()
const suffix = randomUUID().slice(0, 8)
const password = `Mat-${randomUUID()}!aA1`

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

async function main() {
  const { apiUrl, anonKey, serviceKey } = localSupabaseEnv()
  const userIds: string[] = []
  let courseId = ''
  let unapprovedCourseId = ''
  let priorConfig = ''

  async function createUser(label: string) {
    const email = `material-${label}-${suffix}@example.test`
    const res = await fetch(`${apiUrl}/auth/v1/admin/users`, {
      method: 'POST',
      headers: {
        apikey: serviceKey,
        Authorization: `Bearer ${serviceKey}`,
        'Content-Type': 'application/json',
      },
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
      headers: {
        apikey: key,
        Authorization: `Bearer ${jwt ?? key}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify(args),
    })
    const text = await res.text()
    let body: unknown = null
    try { body = JSON.parse(text) } catch { body = text }
    return { status: res.status, body: body as Record<string, unknown> }
  }

  try {
    const owner = await createUser('owner')
    const other = await createUser('other')
    const operator = await createUser('operator')
    const unapproved = await createUser('unapproved')
    record('T010.http.auth_signin', true, 'four throwaway users created and signed in via Auth API')

    courseId = randomUUID()
    unapprovedCourseId = randomUUID()
    priorConfig = psql(
      `SELECT COALESCE(string_agg(key || '=' || value::text, E'\\n'), '') FROM public.configuration ` +
      `WHERE key IN ('uploads_enabled','max_material_bytes','max_pending_material_uploads_per_teacher');`,
    )
    psql(`
      INSERT INTO public.teacher_approvals (teacher_user_id, status, reviewed_by, reviewed_at) VALUES
        ('${owner.id}', 'approved', '${operator.id}', now()),
        ('${other.id}', 'approved', '${operator.id}', now()),
        ('${unapproved.id}', 'pending', NULL, NULL);
      INSERT INTO public.operator_capabilities (user_id, granted_by) VALUES ('${operator.id}', NULL);
      INSERT INTO private.user_demographics (user_id, date_of_birth) VALUES
        ('${owner.id}', '1990-01-01'), ('${other.id}', '1990-01-01'), ('${unapproved.id}', '1990-01-01');
      INSERT INTO public.teacher_terms_acceptances (teacher_user_id, terms_version) VALUES
        ('${owner.id}', 'placeholder-v1'), ('${other.id}', 'placeholder-v1'), ('${unapproved.id}', 'placeholder-v1');
      INSERT INTO public.courses (id, owner_id, title, price_piasters, access_duration_months, status) VALUES
        ('${courseId}', '${owner.id}', 'HTTP material course ${suffix}', 1000, 6, 'draft'),
        ('${unapprovedCourseId}', '${unapproved.id}', 'HTTP unapproved course ${suffix}', 1000, 6, 'draft');
      INSERT INTO public.configuration (key, value) VALUES
        ('uploads_enabled', 'true'::jsonb),
        ('max_material_bytes', '1024'::jsonb),
        ('max_pending_material_uploads_per_teacher', '2'::jsonb)
      ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;
    `)

    const beginArgs = (course: string) => ({
      p_course_id: course,
      p_object_key: `courses/${course}/${randomUUID()}.pdf`,
      p_file_name: 'lesson.pdf',
      p_content_type: 'application/pdf',
      p_size_bytes: 512,
      p_download_allowed: true,
    })

    const ownerBegin = await rpc('course_material_begin_upload', owner.jwt, beginArgs(courseId))
    record('T010.http.owner_begin_allow',
      ownerBegin.status === 200 && ownerBegin.body.ok === true && typeof ownerBegin.body.asset_id === 'string',
      `status=${ownerBegin.status} body=${JSON.stringify(ownerBegin.body)}`)
    const assetId = ownerBegin.body.asset_id as string

    const otherBegin = await rpc('course_material_begin_upload', other.jwt, beginArgs(courseId))
    record('T010.http.other_begin_deny',
      otherBegin.status === 200 && otherBegin.body.ok === false && otherBegin.body.error_code === 'not_course_owner',
      `status=${otherBegin.status} body=${JSON.stringify(otherBegin.body)}`)

    const operatorBegin = await rpc('course_material_begin_upload', operator.jwt, beginArgs(courseId))
    record('T010.http.operator_begin_deny',
      operatorBegin.status === 200 && operatorBegin.body.ok === false && operatorBegin.body.error_code === 'not_course_owner',
      `status=${operatorBegin.status} body=${JSON.stringify(operatorBegin.body)}`)

    const unapprovedBegin = await rpc('course_material_begin_upload', unapproved.jwt, beginArgs(unapprovedCourseId))
    record('T010.http.unapproved_begin_deny',
      unapprovedBegin.status === 200 && unapprovedBegin.body.ok === false && unapprovedBegin.body.error_code === 'teacher_not_approved',
      `status=${unapprovedBegin.status} body=${JSON.stringify(unapprovedBegin.body)}`)

    const anonBegin = await rpc('course_material_begin_upload', null, beginArgs(courseId))
    record('T010.http.anon_begin_deny', anonBegin.status >= 400,
      `status=${anonBegin.status} body=${JSON.stringify(anonBegin.body)}`)

    const serviceBegin = await rpc('course_material_begin_upload', null, beginArgs(courseId), serviceKey)
    record('T010.http.service_role_begin_deny', serviceBegin.status >= 400,
      `status=${serviceBegin.status} body=${JSON.stringify(serviceBegin.body)}`)

    const forged = await rpc('course_material_begin_upload', other.jwt,
      { ...beginArgs(courseId), p_user_id: owner.id })
    record('T010.http.forged_identity_rejected', forged.status >= 400,
      `status=${forged.status} body=${JSON.stringify(forged.body)}`)

    const selfReady = await rpc('course_material_transition_upload', owner.jwt,
      { p_asset_id: assetId, p_to_state: 'ready' })
    record('T010.http.owner_transition_deny', selfReady.status >= 400,
      `status=${selfReady.status} body=${JSON.stringify(selfReady.body)}`)
    const ready = await rpc('course_material_transition_upload', null,
      { p_asset_id: assetId, p_to_state: 'ready' }, serviceKey)
    record('T010.http.server_transition_ready',
      ready.status === 200 && ready.body.ok === true,
      `status=${ready.status} body=${JSON.stringify(ready.body)}`)

    const ownerDownload = await rpc('course_material_get_for_download', owner.jwt, { p_asset_id: assetId })
    record('T010.http.owner_download_allow',
      ownerDownload.status === 200 && ownerDownload.body.ok === true && typeof ownerDownload.body.provider_object_key === 'string',
      `status=${ownerDownload.status} body=${JSON.stringify(ownerDownload.body)}`)

    const otherDownload = await rpc('course_material_get_for_download', other.jwt, { p_asset_id: assetId })
    record('T010.http.other_download_deny',
      otherDownload.status === 200 && otherDownload.body.ok === false && !('provider_object_key' in otherDownload.body),
      `status=${otherDownload.status} body=${JSON.stringify(otherDownload.body)}`)

    const operatorDownload = await rpc('course_material_get_for_download', operator.jwt, { p_asset_id: assetId })
    record('T010.http.operator_download_allow',
      operatorDownload.status === 200 && operatorDownload.body.ok === true,
      `status=${operatorDownload.status} body=${JSON.stringify(operatorDownload.body)}`)

    const authCleanup = await rpc('course_material_claim_stale_uploads', owner.jwt,
      { p_cutoff: new Date().toISOString(), p_limit: 1 })
    record('T010.http.authenticated_cleanup_deny', authCleanup.status >= 400,
      `status=${authCleanup.status} body=${JSON.stringify(authCleanup.body)}`)

    const serviceCleanup = await rpc('course_material_claim_stale_uploads', null,
      { p_cutoff: new Date(Date.now() - 60_000).toISOString(), p_limit: 1 }, serviceKey)
    record('T010.http.service_role_cleanup_allow',
      serviceCleanup.status === 200 && serviceCleanup.body.ok === true,
      `status=${serviceCleanup.status} body=${JSON.stringify(serviceCleanup.body)}`)

    const directTable = await fetch(`${apiUrl}/rest/v1/course_assets?select=id`, {
      headers: { apikey: anonKey, Authorization: `Bearer ${owner.jwt}` },
    })
    record('T010.http.direct_table_deny', directTable.status >= 400,
      `status=${directTable.status} body=${await directTable.text()}`)
  } finally {
    try {
      if (courseId || unapprovedCourseId) {
        psql(`
          DELETE FROM public.course_assets WHERE course_id IN ('${courseId}', '${unapprovedCourseId}');
          DELETE FROM public.courses WHERE id IN ('${courseId}', '${unapprovedCourseId}');
        `)
      }
      if (userIds.length) {
        const ids = userIds.map((id) => `'${id}'`).join(',')
        psql(`
          DELETE FROM public.teacher_approvals WHERE teacher_user_id IN (${ids});
          DELETE FROM public.teacher_terms_acceptances WHERE teacher_user_id IN (${ids});
          DELETE FROM private.user_demographics WHERE user_id IN (${ids});
          DELETE FROM public.operator_capabilities WHERE user_id IN (${ids});
        `)
      }
      const restore = priorConfig
        ? priorConfig.split(/\r?\n/).filter(Boolean).map((line) => {
            const eq = line.indexOf('=')
            return `INSERT INTO public.configuration (key, value) VALUES ('${line.slice(0, eq)}', '${line.slice(eq + 1)}'::jsonb) ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value;`
          }).join('\n')
        : `DELETE FROM public.configuration WHERE key IN ('uploads_enabled','max_material_bytes','max_pending_material_uploads_per_teacher');`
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
