import { beforeEach, describe, expect, it, vi } from 'vitest'

vi.mock('@/lib/services/course-material-storage-service', () => {
  class CourseMaterialError extends Error {
    constructor(readonly code: string) { super(code) }
  }
  return {
    CourseMaterialError,
    createMaterialUpload: vi.fn(),
    createMaterialDownload: vi.fn(),
    createMaterialDelete: vi.fn(),
    completeMaterialUpload: vi.fn(),
  }
})

vi.mock('@/lib/services/course-material-route-auth.server', () => ({
  getCourseMaterialSession: vi.fn(),
}))

vi.mock('@/lib/supabase/service-role.server', () => ({
  createServiceRoleClient: vi.fn(),
}))

import { POST as createUpload } from '@/app/api/courses/[courseId]/materials/route'
import { CourseMaterialError, completeMaterialUpload, createMaterialDelete, createMaterialUpload } from '@/lib/services/course-material-storage-service'
import { POST as completeUpload } from '@/app/api/course-materials/[assetId]/complete/route'
import { DELETE as deleteMaterial } from '@/app/api/course-materials/[assetId]/route'
import { createServiceRoleClient } from '@/lib/supabase/service-role.server'
import { getCourseMaterialSession } from '@/lib/services/course-material-route-auth.server'

const mockedCreateUpload = vi.mocked(createMaterialUpload)
const mockedGetSession = vi.mocked(getCourseMaterialSession)
const mockedCompleteUpload = vi.mocked(completeMaterialUpload)
const mockedCreateDelete = vi.mocked(createMaterialDelete)
const mockedCreateServiceRoleClient = vi.mocked(createServiceRoleClient)
const context = { params: Promise.resolve({ courseId: 'course-a' }) }

function request(body: unknown) {
  return new Request('https://manjam.test/api/courses/course-a/materials', {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body),
  })
}

describe('course material upload route input and errors', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    mockedGetSession.mockResolvedValue({ client: {} as never, sessionUserId: 'owner-a' })
  })

  it('returns 400 invalid_request for malformed JSON', async () => {
    const response = await createUpload(new Request('https://manjam.test/api/courses/course-a/materials', { method: 'POST', body: '{' }), context)
    expect(response.status).toBe(400)
    await expect(response.json()).resolves.toEqual({ error: 'invalid_request' })
    expect(mockedCreateUpload).not.toHaveBeenCalled()
  })

  it.each([['fractional', 1.5], ['non-finite', Number.POSITIVE_INFINITY], ['unsafe integer', Number.MAX_SAFE_INTEGER + 1]])('rejects %s sizeBytes as invalid_request', async (_label, sizeBytes) => {
    const body = { fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes, downloadAllowed: true }
    const req = { json: async () => body } as Request
    const response = await createUpload(req, context)
    expect(response.status).toBe(400)
    await expect(response.json()).resolves.toEqual({ error: 'invalid_request' })
    expect(mockedCreateUpload).not.toHaveBeenCalled()
  })

  it.each(['teacher_not_approved', 'material_upload_not_allowed'])('maps %s to 403', async (code) => {
    mockedCreateUpload.mockRejectedValue(new CourseMaterialError(code))
    const response = await createUpload(request({ fileName: 'notes.pdf', contentType: 'application/pdf', sizeBytes: 12, downloadAllowed: true }), context)
    expect(response.status).toBe(403)
    await expect(response.json()).resolves.toEqual({ error: code })
  })
})

describe('course material complete/delete routes pass a server client', () => {
  const assetContext = { params: Promise.resolve({ assetId: 'asset-a' }) }
  const userClient = { marker: 'user-client' }
  const serverClient = { marker: 'server-client' }

  beforeEach(() => {
    vi.clearAllMocks()
    mockedGetSession.mockResolvedValue({ client: userClient as never, sessionUserId: 'owner-a' })
    mockedCreateServiceRoleClient.mockReturnValue(serverClient as never)
  })

  it('complete passes the service-role client after session verification', async () => {
    mockedCompleteUpload.mockResolvedValue({ assetId: 'asset-a', state: 'ready' })
    const response = await completeUpload(new Request('https://manjam.test/api/course-materials/asset-a/complete', { method: 'POST' }), assetContext)
    expect(response.status).toBe(200)
    expect(mockedCreateServiceRoleClient).toHaveBeenCalledTimes(1)
    expect(mockedCompleteUpload).toHaveBeenCalledWith(userClient, 'owner-a', 'asset-a', serverClient)
  })

  it('delete passes the service-role client after session verification', async () => {
    mockedCreateDelete.mockResolvedValue({ deleted: true })
    const response = await deleteMaterial(new Request('https://manjam.test/api/course-materials/asset-a', { method: 'DELETE' }), assetContext)
    expect(response.status).toBe(200)
    expect(mockedCreateServiceRoleClient).toHaveBeenCalledTimes(1)
    expect(mockedCreateDelete).toHaveBeenCalledWith(userClient, 'owner-a', 'asset-a', serverClient)
  })

  it('does not create a service-role client when unauthenticated', async () => {
    mockedGetSession.mockResolvedValue(null)
    const complete = await completeUpload(new Request('https://manjam.test/api/course-materials/asset-a/complete', { method: 'POST' }), assetContext)
    const del = await deleteMaterial(new Request('https://manjam.test/api/course-materials/asset-a', { method: 'DELETE' }), assetContext)
    expect(complete.status).toBe(401)
    expect(del.status).toBe(401)
    expect(mockedCreateServiceRoleClient).not.toHaveBeenCalled()
    expect(mockedCompleteUpload).not.toHaveBeenCalled()
    expect(mockedCreateDelete).not.toHaveBeenCalled()
  })
})
