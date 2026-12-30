import { describe, expect, it } from 'vitest'
import { createMaterialUpload, createMaterialDownload, createMaterialDelete, completeMaterialUpload, cleanupStaleMaterialUploads } from '../../../src/lib/services/course-material-storage-service'
import type { R2Storage } from '../../../src/lib/services/r2-storage.server'
import { decideMaterialUpload, decideMaterialDownload } from '../../../src/lib/courses/policy/course-material-storage'

/**
 * T007: the service no longer touches tables. This mock implements the
 * migration-0026 RPC contract in memory, with the actor bound to the mock
 * client the way auth.uid() is bound to the database session -- the
 * sessionUserId argument passed to the service is deliberately ignored,
 * exactly as in production. SQL-level authorization itself is covered by
 * supabase/tests/008-courses, not by this unit mock.
 */
type Row = Record<string, unknown>
const ok = (extra: Row = {}) => ({ data: { ok: true, ...extra }, error: null })
const denied = (error_code: string) => ({ data: { ok: false, error_code }, error: null })

function createRpcMock(actor: string, tables: Record<string, Row[]>) {
  const calls: Array<{ fn: string; args: Row }> = []
  const config = (key: string) => tables.configuration?.find((row) => row.key === key)?.value
  const configInt = (key: string, fallback: number) => {
    const value = Number(config(key))
    return Number.isSafeInteger(value) && value > 0 ? value : fallback
  }
  const assetById = (id: unknown) => tables.course_assets?.find((row) => row.id === id)
  const courseById = (id: unknown) => tables.courses?.find((row) => row.id === id)
  const isOperator = () => Boolean(tables.operator_capabilities?.some((row) => row.user_id === actor))

  const handlers: Record<string, (args: Row) => unknown> = {
    course_material_begin_upload(args) {
      if (config('uploads_enabled') === false) return denied('uploads_disabled')
      const course = courseById(args.p_course_id)
      if (!course || course.deleted_at || course.status === 'taken_down') return denied('course_unavailable')
      if (course.owner_id !== actor) return denied('not_course_owner')
      if (!tables.teacher_approvals?.some((row) => row.teacher_user_id === actor && row.status === 'approved')) return denied('teacher_not_approved')
      if (Number(args.p_size_bytes) > configInt('max_material_bytes', 50 * 1024 * 1024)) return denied('material_too_large')
      const pending = (tables.course_assets ?? []).filter((row) => row.created_by === actor && row.state === 'uploading').length
      if (pending >= configInt('max_pending_material_uploads_per_teacher', 20)) return denied('pending_material_upload_limit')
      const asset: Row = {
        id: `asset-${(tables.course_assets?.length ?? 0) + 1}`, course_id: args.p_course_id,
        kind: 'material', storage_provider: 'r2', provider_object_key: args.p_object_key,
        original_file_name: args.p_file_name, content_type: args.p_content_type,
        size_bytes: args.p_size_bytes, download_allowed: args.p_download_allowed,
        created_by: actor, state: 'uploading',
      }
      ;(tables.course_assets ??= []).push(asset)
      return ok({ asset_id: asset.id })
    },
    course_material_fail_upload(args) {
      const asset = assetById(args.p_asset_id)
      if (asset && asset.created_by === actor && asset.state === 'uploading') asset.state = 'failed'
      return ok({ updated: Boolean(asset) })
    },
    course_material_get_for_completion(args) {
      const asset = assetById(args.p_asset_id)
      if (!asset || asset.kind !== 'material' || asset.storage_provider !== 'r2') return denied('material_not_found')
      if (asset.created_by !== actor || asset.state !== 'uploading') return denied('material_upload_not_allowed')
      const course = courseById(asset.course_id)
      if (!course || course.owner_id !== actor) return denied('not_course_owner')
      if (course.deleted_at || course.status === 'taken_down') return denied('course_unavailable')
      return ok({
        asset_id: asset.id, course_id: asset.course_id,
        provider_object_key: asset.provider_object_key, content_type: asset.content_type,
        size_bytes: asset.size_bytes, state: asset.state,
        max_material_bytes: configInt('max_material_bytes', 50 * 1024 * 1024),
      })
    },
    course_material_transition_upload(args) {
      if (actor !== 'service-role') return denied('server_only_operation')
      const asset = assetById(args.p_asset_id)
      if (!asset) return denied('material_not_found')
      const allowed = (asset.state === 'uploading' && ['ready', 'delete_pending'].includes(String(args.p_to_state)))
        || (asset.state === 'delete_pending' && args.p_to_state === 'deleted')
        || (asset.state === args.p_to_state && ['ready', 'deleted'].includes(String(args.p_to_state)))
      if (!allowed) return denied('material_finalize_failed')
      asset.state = args.p_to_state
      return ok({ asset_id: asset.id, state: asset.state })
    },
    course_material_get_for_download(args) {
      const asset = assetById(args.p_asset_id)
      if (!asset || asset.kind !== 'material' || asset.storage_provider !== 'r2' || asset.state !== 'ready') return denied('material_not_found')
      const course = courseById(asset.course_id)
      if (!course || course.deleted_at) return denied('material_not_found')
      const owner = course.owner_id === actor
      if (!owner && !isOperator()) return denied('material_access_denied')
      return ok({
        asset_id: asset.id, provider_object_key: asset.provider_object_key,
        content_type: asset.content_type, original_file_name: asset.original_file_name,
        download_allowed: asset.download_allowed, is_owner: owner, is_operator: isOperator(),
      })
    },
    course_material_begin_delete(args) {
      const asset = assetById(args.p_asset_id)
      if (!asset || asset.kind !== 'material' || asset.storage_provider !== 'r2') return denied('material_not_found')
      const course = courseById(asset.course_id)
      if (!course || (course.owner_id !== actor && !isOperator())) return denied('material_delete_denied')
      if (asset.state === 'deleted') return ok({ already_deleted: true })
      asset.state = 'delete_pending'
      return ok({ already_deleted: false, provider_object_key: asset.provider_object_key })
    },
    course_material_finish_delete(args) {
      if (actor !== 'service-role') return denied('server_only_operation')
      const asset = assetById(args.p_asset_id)
      if (!asset) return denied('material_not_found')
      if (!['delete_pending', 'deleted'].includes(String(asset.state))) return denied('material_delete_pending')
      asset.state = 'deleted'
      return ok({ deleted: true })
    },
    course_material_claim_stale_uploads(args) {
      const cutoff = String(args.p_cutoff)
      const stale = (tables.course_assets ?? []).filter((row) =>
        row.kind === 'material' && row.storage_provider === 'r2'
        && ['uploading', 'delete_pending'].includes(String(row.state))
        && String(row.created_at) < cutoff)
      for (const asset of stale) asset.state = 'delete_pending'
      return ok({ assets: stale.map((row) => ({ asset_id: row.id, provider_object_key: row.provider_object_key })) })
    },
    course_material_finish_stale_cleanup(args) {
      const asset = assetById(args.p_asset_id)
      if (!asset || !['delete_pending', 'deleted'].includes(String(asset.state))) return denied('material_cleanup_finish_failed')
      asset.state = 'deleted'
      return ok({ deleted: true })
    },
  }

  return {
    calls,
    rows: tables,
    client: {
      async rpc(fn: string, args: Row) {
        calls.push({ fn, args })
        const handler = handlers[fn]
        if (!handler) return { data: null, error: { message: `unknown rpc ${fn}` } }
        return handler(args)
      },
    } as never,
  }
}

const approved = [{ teacher_user_id: 'owner-a', status: 'approved' }, { teacher_user_id: 'teacher-b', status: 'approved' }, { teacher_user_id: 'operator-a', status: 'approved' }]
const fixture = (actor = 'owner-a', courseOwner = 'owner-a', extras: Record<string, Row[]> = {}) => {
  const mock = createRpcMock(actor, {
  courses: [{ id: 'course-a', owner_id: courseOwner, status: 'published' }],
  teacher_approvals: approved,
  operator_capabilities: [{ user_id: 'operator-a' }],
  course_assets: [{ id: 'asset-a', course_id: 'course-a', kind: 'material', storage_provider: 'r2', created_by: 'owner-a', provider_object_key: 'courses/course-a/asset-a.pdf', content_type: 'application/pdf', size_bytes: 100, state: 'ready', download_allowed: true }],
  configuration: [
    { key: 'max_material_bytes', value: 50 * 1024 * 1024 },
    { key: 'uploads_enabled', value: true },
    { key: 'max_pending_material_uploads_per_teacher', value: 20 },
  ],
  ...extras,
  })
  return { ...mock, serverClient: createRpcMock('service-role', mock.rows).client }
}
const storage = () => {
  const calls: Array<{ operation: string; input: Record<string, unknown> }> = []
  return {
    calls,
    storage: {
      async presignPut(input) { calls.push({ operation: 'presignPut', input }); return { url: 'https://r2.test/upload', headers: { 'content-type': input.contentType } } },
      async presignGet(input) { calls.push({ operation: 'presignGet', input }); return { url: 'https://r2.test/read' } },
      async headObject(input) { calls.push({ operation: 'headObject', input }); return { contentType: 'application/pdf', contentLength: 100 } },
      async deleteObject(input) { calls.push({ operation: 'deleteObject', input }) },
    } satisfies R2Storage,
  }
}

describe('course material storage contract (T004/T007 rpc)', () => {
  it('begins the upload through the rpc before requesting a presigned R2 upload', async () => {
    const mock = fixture()
    const r2 = storage()
    await expect(createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 1024, downloadAllowed: true }, r2.storage)).resolves.toMatchObject({ method: 'PUT', storageProvider: 'r2' })
    expect(mock.calls).toContainEqual(expect.objectContaining({
      fn: 'course_material_begin_upload',
      args: expect.objectContaining({ p_course_id: 'course-a', p_download_allowed: true, p_file_name: 'notes.pdf', p_content_type: 'application/pdf', p_size_bytes: 1024 }),
    }))
    const key = String(r2.calls[0]?.input.key)
    expect(key).toMatch(/^courses\/course-a\/[0-9a-f-]{36}\.pdf$/i)
    expect(key).not.toContain('notes')
    expect(r2.calls[0]?.input.expiresInSeconds).toBeLessThanOrEqual(300)
    expect(r2.calls[0]?.input.contentLength).toBe(1024)
  })

  it('denies upload when the session actor does not own the course', async () => {
    const mock = fixture('teacher-b')
    await expect(createMaterialUpload(mock.client, 'teacher-b', 'course-a', { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 10, downloadAllowed: true }, storage().storage)).rejects.toMatchObject({ code: 'not_course_owner' })
  })

  it('enforces the 50 MB default through policy facts', () => {
    expect(decideMaterialUpload({ isOwner: true, isApprovedTeacher: true, sizeBytes: 50 * 1024 * 1024, maxMaterialBytes: 50 * 1024 * 1024 })).toMatchObject({ allowed: true })
    expect(decideMaterialUpload({ isOwner: true, isApprovedTeacher: true, sizeBytes: 50 * 1024 * 1024 + 1, maxMaterialBytes: 50 * 1024 * 1024 })).toMatchObject({ allowed: false })
  })

  it('denies learners in Phase 1 without any enrollment rpc', async () => {
    const mock = fixture('learner-a', 'owner-a', { course_assets: [{ id: 'asset-a', course_id: 'course-a', kind: 'material', storage_provider: 'r2', created_by: 'owner-a', provider_object_key: 'courses/course-a/asset-a.pdf', content_type: 'application/pdf', size_bytes: 100, state: 'ready', download_allowed: false }] })
    const r2 = storage()
    await expect(createMaterialDownload(mock.client, 'learner-a', 'asset-a', r2.storage)).rejects.toMatchObject({ code: 'material_access_denied' })
    expect(mock.calls.map((call) => call.fn)).toEqual(['course_material_get_for_download'])
    expect(decideMaterialDownload({ isOwner: false, isOperator: false, hasActiveEnrollment: true, downloadAllowed: false })).toMatchObject({ allowed: true, disposition: 'inline' })
    expect(r2.calls).toHaveLength(0)
  })

  it('allows the course owner to view a private material inline', async () => {
    const mock = fixture('owner-a', 'owner-a', { course_assets: [{ id: 'asset-a', course_id: 'course-a', kind: 'material', storage_provider: 'r2', created_by: 'owner-a', provider_object_key: 'courses/course-a/asset-a.pdf', content_type: 'application/pdf', size_bytes: 100, state: 'ready', download_allowed: false }] })
    await expect(createMaterialDownload(mock.client, 'owner-a', 'asset-a', storage().storage)).resolves.toMatchObject({ contentDisposition: 'inline' })
  })

  it('passes the private original filename to attachment signing', async () => {
    const mock = fixture('owner-a', 'owner-a', { course_assets: [{ id: 'asset-a', course_id: 'course-a', kind: 'material', storage_provider: 'r2', created_by: 'owner-a', provider_object_key: 'courses/course-a/asset-a.pdf', content_type: 'application/pdf', size_bytes: 100, state: 'ready', download_allowed: true, original_file_name: 'ملف دراسي.pdf' }] })
    const r2 = storage()
    await expect(createMaterialDownload(mock.client, 'owner-a', 'asset-a', r2.storage)).resolves.toHaveProperty('url')
    expect(r2.calls[0]?.input).toMatchObject({ contentDisposition: 'attachment', fileName: 'ملف دراسي.pdf' })
  })

  it.each([
    ['other teacher', 'teacher-b', false],
    ['expired learner', 'learner-a', false],
    ['not enrolled learner', 'learner-b', false],
    ['operator', 'operator-a', true],
  ])('download permission: %s', async (_label, actor, allowed) => {
    const mock = fixture(String(actor))
    const r2 = storage()
    const result = await createMaterialDownload(mock.client, String(actor), 'asset-a', r2.storage).then(() => true, () => false)
    expect(result).toBe(allowed)
    if (allowed) expect(r2.calls[0]?.input.contentDisposition).toBe('attachment')
  })

  it('rejects unsupported types before the rpc and oversize via the rpc, without signing', async () => {
    const mock = fixture()
    const r2 = storage()
    await expect(createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'bad.svg', contentType: 'image/svg+xml', sizeBytes: 10, downloadAllowed: false }, r2.storage)).rejects.toMatchObject({ code: 'unsupported_material_type' })
    await expect(createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'large.pdf', contentType: 'application/pdf', sizeBytes: 50 * 1024 * 1024 + 1, downloadAllowed: false }, r2.storage)).rejects.toMatchObject({ code: 'material_too_large' })
    expect(r2.calls).toHaveLength(0)
    expect(mock.rows.course_assets).toHaveLength(1)
  })

  it('denies an unapproved teacher and does not sign', async () => {
    const mock = fixture('owner-a', 'owner-a', { teacher_approvals: [] })
    const r2 = storage()
    await expect(createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 10, downloadAllowed: false }, r2.storage)).rejects.toMatchObject({ code: 'teacher_not_approved' })
    expect(r2.calls).toHaveLength(0)
  })

  it('rejects upload when uploads_enabled is false', async () => {
    const mock = fixture('owner-a', 'owner-a', { configuration: [{ key: 'uploads_enabled', value: false }, { key: 'max_material_bytes', value: 50 * 1024 * 1024 }] })
    const r2 = storage()
    await expect(createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 10, downloadAllowed: false }, r2.storage)).rejects.toMatchObject({ code: 'uploads_disabled' })
    expect(r2.calls).toHaveLength(0)
  })

  it('caps pending uploads per teacher using the configured value', async () => {
    const pending = Array.from({ length: 2 }, (_, index) => ({ id: `pending-${index}`, created_by: 'owner-a', kind: 'material', storage_provider: 'r2', state: 'uploading' }))
    const mock = fixture('owner-a', 'owner-a', { course_assets: pending, configuration: [{ key: 'uploads_enabled', value: true }, { key: 'max_pending_material_uploads_per_teacher', value: 2 }, { key: 'max_material_bytes', value: 50 * 1024 * 1024 }] })
    const r2 = storage()
    await expect(createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 10, downloadAllowed: false }, r2.storage)).rejects.toMatchObject({ code: 'pending_material_upload_limit' })
    expect(r2.calls).toHaveLength(0)
  })

  it('uses a safe default of 20 pending material uploads when no limit is configured', async () => {
    const pending = Array.from({ length: 20 }, (_, index) => ({ id: `pending-${index}`, created_by: 'owner-a', kind: 'material', storage_provider: 'r2', state: 'uploading' }))
    const mock = fixture('owner-a', 'owner-a', { course_assets: pending, configuration: [{ key: 'uploads_enabled', value: true }, { key: 'max_material_bytes', value: 50 * 1024 * 1024 }] })
    await expect(createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 10, downloadAllowed: false }, storage().storage)).rejects.toMatchObject({ code: 'pending_material_upload_limit' })
  })

  it('marks the asset failed if URL signing fails after the row is created', async () => {
    const mock = fixture()
    const r2 = storage()
    const failingStorage: R2Storage = { ...r2.storage, async presignPut(input) { r2.calls.push({ operation: 'presignPut', input }); throw new Error('signing unavailable') } }
    await expect(createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 100, downloadAllowed: true }, failingStorage)).rejects.toMatchObject({ code: 'material_upload_signing_failed' })
    expect(mock.rows.course_assets.at(-1)?.state).toBe('failed')
    expect(mock.calls.map((call) => call.fn)).toContain('course_material_fail_upload')
  })

  it('deletes the object idempotently and records the asset state', async () => {
    const mock = fixture()
    const r2 = storage()
    await expect(createMaterialDelete(mock.client, 'owner-a', 'asset-a', r2.storage, mock.serverClient)).resolves.toMatchObject({ deleted: true })
    expect(r2.calls.map((call) => call.operation)).toEqual(['deleteObject'])
    expect(mock.calls.map((call) => call.fn)).toEqual(['course_material_begin_delete'])
    expect(mock.rows.course_assets[0]?.state).toBe('deleted')
    await expect(createMaterialDelete(mock.client, 'owner-a', 'asset-a', r2.storage, mock.serverClient)).resolves.toMatchObject({ deleted: true })
  })

  it('marks a material ready only after R2 confirms matching type and size', async () => {
    const mock = fixture()
    const r2 = storage()
    const uploaded = await createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 100, downloadAllowed: true }, r2.storage)
    await expect(completeMaterialUpload(mock.client, 'owner-a', uploaded.assetId, r2.storage, mock.serverClient)).resolves.toMatchObject({ state: 'ready' })
    expect(r2.calls.map((call) => call.operation)).toEqual(['presignPut', 'headObject'])
    expect(mock.rows.course_assets.find((row) => row.id === uploaded.assetId)?.state).toBe('ready')
  })

  it('keeps an interrupted upload resumable when the object is not present yet', async () => {
    const mock = fixture()
    const r2 = storage()
    const uploaded = await createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 100, downloadAllowed: true }, r2.storage)
    const missingObjectStorage: R2Storage = { ...r2.storage, async headObject(input) { r2.calls.push({ operation: 'headObject', input }); return null } }
    await expect(completeMaterialUpload(mock.client, 'owner-a', uploaded.assetId, missingObjectStorage, mock.serverClient)).rejects.toMatchObject({ code: 'uploaded_object_not_found' })
    expect(mock.rows.course_assets.find((row) => row.id === uploaded.assetId)?.state).toBe('uploading')
  })

  it('queues and removes an object whose confirmed size exceeds the configured cap', async () => {
    const mock = fixture()
    const r2 = storage()
    const uploaded = await createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 100, downloadAllowed: true }, r2.storage)
    const oversizedStorage: R2Storage = { ...r2.storage, async headObject(input) { r2.calls.push({ operation: 'headObject', input }); return { contentType: 'application/pdf', contentLength: 50 * 1024 * 1024 + 1 } } }
    await expect(completeMaterialUpload(mock.client, 'owner-a', uploaded.assetId, oversizedStorage, mock.serverClient)).rejects.toMatchObject({ code: 'material_too_large' })
    expect(r2.calls.map((call) => call.operation)).toEqual(['presignPut', 'headObject', 'deleteObject'])
    expect(mock.rows.course_assets.find((row) => row.id === uploaded.assetId)?.state).toBe('deleted')
  })

  it('keeps deletion retryable when R2 deletion fails', async () => {
    const mock = fixture()
    const r2 = storage()
    const failingStorage: R2Storage = { ...r2.storage, async deleteObject(input) { r2.calls.push({ operation: 'deleteObject', input }); throw new Error('provider unavailable') } }
    await expect(createMaterialDelete(mock.client, 'owner-a', 'asset-a', failingStorage, mock.serverClient)).rejects.toMatchObject({ code: 'material_delete_pending' })
    expect(mock.rows.course_assets.find((row) => row.id === 'asset-a')?.state).toBe('delete_pending')
    await expect(createMaterialDelete(mock.client, 'owner-a', 'asset-a', r2.storage, mock.serverClient)).resolves.toMatchObject({ deleted: true })
    expect(mock.rows.course_assets.find((row) => row.id === 'asset-a')?.state).toBe('deleted')
  })

  it('leaves concurrent repeated deletes in a completed, retry-safe state', async () => {
    const mock = fixture()
    const r2 = storage()
    const results = await Promise.all([
      createMaterialDelete(mock.client, 'owner-a', 'asset-a', r2.storage, mock.serverClient),
      createMaterialDelete(mock.client, 'owner-a', 'asset-a', r2.storage, mock.serverClient),
    ])
    expect(results).toEqual([{ deleted: true }, { deleted: true }])
    expect(mock.rows.course_assets.find((row) => row.id === 'asset-a')?.state).toBe('deleted')
  })

  it('cleans stale uploads and retries failed object deletion without touching fresh uploads', async () => {
    const stale = '2026-01-01T00:00:00.000Z'
    const fresh = '2026-01-01T01:30:00.000Z'
    const mock = fixture('service-role', 'owner-a', { course_assets: [
      { id: 'stale-a', course_id: 'course-a', kind: 'material', storage_provider: 'r2', provider_object_key: 'old-a.pdf', created_by: 'owner-a', state: 'uploading', created_at: stale },
      { id: 'stale-b', course_id: 'course-a', kind: 'material', storage_provider: 'r2', provider_object_key: 'old-b.pdf', created_by: 'owner-a', state: 'delete_pending', created_at: stale },
      { id: 'fresh', course_id: 'course-a', kind: 'material', storage_provider: 'r2', provider_object_key: 'fresh.pdf', created_by: 'owner-a', state: 'uploading', created_at: fresh },
    ] })
    const r2 = storage()
    const failingOnce: R2Storage = { ...r2.storage, async deleteObject(input) { r2.calls.push({ operation: 'deleteObject', input }); if (input.key === 'old-b.pdf') throw new Error('temporary provider failure') } }
    const first = await cleanupStaleMaterialUploads(mock.client, failingOnce, Date.parse('2026-01-01T02:00:00.000Z'))
    expect(first).toMatchObject({ deleted: 1, pending: 1 })
    expect(mock.rows.course_assets.find((row) => row.id === 'stale-a')?.state).toBe('deleted')
    expect(mock.rows.course_assets.find((row) => row.id === 'stale-b')?.state).toBe('delete_pending')
    expect(mock.rows.course_assets.find((row) => row.id === 'fresh')?.state).toBe('uploading')
    const second = await cleanupStaleMaterialUploads(mock.client, r2.storage, Date.parse('2026-01-01T02:00:00.000Z'))
    expect(second).toMatchObject({ deleted: 1, pending: 0 })
    expect(mock.rows.course_assets.find((row) => row.id === 'stale-b')?.state).toBe('deleted')
  })

  it('fails closed without a server client and never finalizes via the user client', async () => {
    const mock = fixture()
    const r2 = storage()
    const uploaded = await createMaterialUpload(mock.client, 'owner-a', 'course-a', { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 100, downloadAllowed: true }, r2.storage)
    await expect(completeMaterialUpload(mock.client, 'owner-a', uploaded.assetId, r2.storage)).rejects.toMatchObject({ code: 'material_finalize_failed' })
    await expect(completeMaterialUpload(mock.client, 'owner-a', uploaded.assetId, r2.storage, mock.client)).rejects.toMatchObject({ code: 'server_only_operation' })
    expect(mock.rows.course_assets.find((row) => row.id === uploaded.assetId)?.state).toBe('uploading')
    await expect(createMaterialDelete(mock.client, 'owner-a', 'asset-a', r2.storage)).rejects.toMatchObject({ code: 'material_delete_pending' })
    expect(mock.rows.course_assets.find((row) => row.id === 'asset-a')?.state).toBe('ready')
  })
})
