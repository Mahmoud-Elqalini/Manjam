import 'server-only'
import type { SupabaseClient } from '@supabase/supabase-js'
import { decideMaterialDownload } from '../courses/policy/course-material-storage'
import { createR2Storage, type R2Storage, R2_URL_TTL_SECONDS } from './r2-storage.server'

/**
 * Course-material storage (spec 008, Phase 1; T007 material slice).
 *
 * Database access goes exclusively through the narrow SECURITY DEFINER RPCs
 * in migration 0026. The Phase 1 tables are closed to client roles
 * (migration 0025), and the routes must not use a service-role client, so
 * this service never touches tables directly. Each RPC derives the actor
 * from auth.uid() inside Postgres; `sessionUserId` is kept in the exported
 * signatures for call-site compatibility but is never trusted for
 * authorization -- the database session behind `client` decides.
 *
 * Ready/deleted transitions are server-only (migration 0031): the route
 * verifies the R2 object, then completeMaterialUpload/createMaterialDelete
 * call the transition RPCs through `serverClient`, which MUST be a
 * service-role client created server-side and never exposed to the browser.
 * The user `client` still authorizes begin/completion-read/begin-delete, so
 * a service-role key alone cannot be aimed at another teacher's asset
 * without first passing the owner checks. cleanupStaleMaterialUploads is a
 * scheduler/server job on the same terms; never wire it to a public route.
 */

const MATERIAL_UPLOAD_TTL_MS = 60 * 60 * 1000
const MIME_EXTENSIONS: Record<string, string> = {
  'application/pdf': 'pdf',
  'image/jpeg': 'jpg',
  'image/png': 'png',
  'image/webp': 'webp',
  'image/gif': 'gif',
  'image/avif': 'avif',
}

export class CourseMaterialError extends Error {
  constructor(readonly code: string, message = code) { super(message); this.name = 'CourseMaterialError' }
}

type UploadInput = { fileName: string; contentType: string; sizeBytes: number; downloadAllowed: boolean }
type RpcEnvelope = { ok?: boolean; error_code?: string } & Record<string, unknown>

async function rpc(client: SupabaseClient, fn: string, args: Record<string, unknown>, fallbackCode: string): Promise<RpcEnvelope> {
  const { data, error } = await client.rpc(fn, args)
  if (error || !data || typeof data !== 'object') throw new CourseMaterialError(fallbackCode)
  const envelope = data as RpcEnvelope
  if (envelope.ok !== true) {
    throw new CourseMaterialError(typeof envelope.error_code === 'string' ? envelope.error_code : fallbackCode)
  }
  return envelope
}

export async function createMaterialUpload(client: SupabaseClient, _sessionUserId: string, courseId: string, input: UploadInput, r2?: R2Storage) {
  const extension = MIME_EXTENSIONS[input.contentType]
  if (!extension) throw new CourseMaterialError('unsupported_material_type')
  if (typeof input.fileName !== 'string' || input.fileName.length < 1 || input.fileName.length > 255 || /[\u0000-\u001f\u007f]/.test(input.fileName)) {
    throw new CourseMaterialError('invalid_file_name')
  }
  if (!Number.isSafeInteger(input.sizeBytes) || input.sizeBytes <= 0) {
    throw new CourseMaterialError('invalid_material_size')
  }

  const key = `courses/${courseId}/${crypto.randomUUID()}.${extension}`
  const begun = await rpc(client, 'course_material_begin_upload', {
    p_course_id: courseId,
    p_object_key: key,
    p_file_name: input.fileName,
    p_content_type: input.contentType,
    p_size_bytes: input.sizeBytes,
    p_download_allowed: Boolean(input.downloadAllowed),
  }, 'material_record_create_failed')
  const assetId = String(begun.asset_id)

  const storage = r2 ?? createR2Storage()
  try {
    const signed = await storage.presignPut({ key, contentType: input.contentType, contentLength: input.sizeBytes, expiresInSeconds: R2_URL_TTL_SECONDS })
    return { assetId, uploadUrl: signed.url, method: 'PUT' as const, headers: signed.headers, storageProvider: 'r2' as const, expiresInSeconds: R2_URL_TTL_SECONDS, downloadAllowed: Boolean(input.downloadAllowed) }
  } catch {
    await rpc(client, 'course_material_fail_upload', { p_asset_id: assetId }, 'material_upload_signing_failed').catch(() => undefined)
    throw new CourseMaterialError('material_upload_signing_failed')
  }
}

export async function completeMaterialUpload(client: SupabaseClient, _sessionUserId: string, assetId: string, r2?: R2Storage, serverClient?: SupabaseClient) {
  if (!serverClient) throw new CourseMaterialError('material_finalize_failed')
  const asset = await rpc(client, 'course_material_get_for_completion', { p_asset_id: assetId }, 'material_not_found')
  const key = String(asset.provider_object_key)
  const storage = r2 ?? createR2Storage()
  const actual = await storage.headObject({ key })
  if (!actual) throw new CourseMaterialError('uploaded_object_not_found')

  const maxMaterialBytes = Number(asset.max_material_bytes)
  const expectedSize = Number(asset.size_bytes)
  if (actual.contentLength === null || actual.contentLength !== expectedSize
      || actual.contentLength > maxMaterialBytes || actual.contentType !== asset.content_type) {
    await rpc(serverClient, 'course_material_transition_upload', { p_asset_id: assetId, p_to_state: 'delete_pending' }, 'material_finalize_failed')
    try {
      await storage.deleteObject({ key })
      await rpc(serverClient, 'course_material_transition_upload', { p_asset_id: assetId, p_to_state: 'deleted' }, 'material_finalize_failed')
    } catch {
      console.error('R2 material cleanup remains pending', { assetId, reason: 'uploaded_object_mismatch' })
    }
    throw new CourseMaterialError(actual.contentLength !== null && actual.contentLength > maxMaterialBytes ? 'material_too_large' : 'uploaded_object_mismatch')
  }

  await rpc(serverClient, 'course_material_transition_upload', { p_asset_id: assetId, p_to_state: 'ready' }, 'material_finalize_failed')
  return { assetId, state: 'ready' as const }
}

export async function createMaterialDownload(client: SupabaseClient, _sessionUserId: string, assetId: string, r2?: R2Storage) {
  const asset = await rpc(client, 'course_material_get_for_download', { p_asset_id: assetId }, 'material_not_found')
  // Phase 1 has no enrollment access yet (T107/T108); owner/operator only.
  const allowed = decideMaterialDownload({
    isOwner: asset.is_owner === true,
    isOperator: asset.is_operator === true,
    hasActiveEnrollment: false,
    downloadAllowed: asset.download_allowed === true,
  })
  if (!allowed.allowed) throw new CourseMaterialError(allowed.reason ?? 'material_access_denied')

  const storage = r2 ?? createR2Storage()
  const disposition = allowed.disposition ?? 'inline'
  const signed = await storage.presignGet({
    key: String(asset.provider_object_key),
    contentType: String(asset.content_type),
    contentDisposition: disposition,
    fileName: String(asset.original_file_name ?? 'download'),
    expiresInSeconds: R2_URL_TTL_SECONDS,
  })
  return { url: signed.url, expiresInSeconds: R2_URL_TTL_SECONDS, contentDisposition: disposition }
}

/**
 * Retry-safe stale-upload cleanup for the scheduler/server job.
 * `client` MUST be a service-role client: the claim/finish RPCs are granted
 * to service_role only, so an authenticated user client fails closed with
 * 'material_cleanup_load_failed'. Never expose this through a public route.
 */
export async function cleanupStaleMaterialUploads(client: SupabaseClient, r2?: R2Storage, now = Date.now(), ttlMs = MATERIAL_UPLOAD_TTL_MS) {
  const cutoff = new Date(now - ttlMs).toISOString()
  const claimed = await rpc(client, 'course_material_claim_stale_uploads', { p_cutoff: cutoff, p_limit: 100 }, 'material_cleanup_load_failed')
  const assets = Array.isArray(claimed.assets) ? claimed.assets as Array<Record<string, unknown>> : []
  if (!assets.length) return { scanned: 0, deleted: 0, pending: 0 }

  const storage = r2 ?? createR2Storage()
  let deleted = 0
  let pending = 0
  for (const asset of assets) {
    const assetId = String(asset.asset_id)
    try {
      await storage.deleteObject({ key: String(asset.provider_object_key) })
      await rpc(client, 'course_material_finish_stale_cleanup', { p_asset_id: assetId }, 'material_cleanup_finish_failed')
      deleted += 1
    } catch {
      console.error('R2 stale material cleanup remains pending', { assetId, reason: 'provider_delete_failed' })
      pending += 1
    }
  }
  return { scanned: assets.length, deleted, pending }
}

export async function createMaterialDelete(client: SupabaseClient, _sessionUserId: string, assetId: string, r2?: R2Storage, serverClient?: SupabaseClient) {
  if (!serverClient) throw new CourseMaterialError('material_delete_pending')
  const begun = await rpc(client, 'course_material_begin_delete', { p_asset_id: assetId }, 'material_delete_state_failed')
  if (begun.already_deleted === true) return { deleted: true }

  const storage = r2 ?? createR2Storage()
  try {
    await storage.deleteObject({ key: String(begun.provider_object_key) })
  } catch {
    console.error('R2 material deletion remains pending', { assetId, reason: 'provider_delete_failed' })
    throw new CourseMaterialError('material_delete_pending')
  }

  await rpc(serverClient, 'course_material_finish_delete', { p_asset_id: assetId }, 'material_delete_pending')
  return { deleted: true }
}
