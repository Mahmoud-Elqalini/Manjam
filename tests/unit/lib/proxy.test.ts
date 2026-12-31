import { beforeEach, describe, expect, it, vi } from 'vitest'
import { NextRequest } from 'next/server'

// FR-025 proxy: cookies (and their no-cache headers) set by the Supabase
// client during getUser()/rpc() — e.g. a token refresh — must survive on
// EVERY response the proxy returns, including redirects and the API 403.
// Dropping them loses the refreshed session (and can leak it via caches).
const state = vi.hoisted(() => ({
  user: null as { id: string } | null,
  rpcData: null as { demographics_registered: boolean } | null,
  rpcError: null as { message: string } | null,
  // Cookie batches the fake client writes, in order, during getUser then rpc.
  cookieBatches: [] as { name: string; value: string }[][],
}))

const NO_CACHE_HEADERS = {
  'Cache-Control': 'private, no-cache, no-store, must-revalidate, max-age=0',
  Expires: '0',
  Pragma: 'no-cache',
}

vi.mock('@supabase/ssr', () => ({
  createServerClient: (
    _url: string,
    _key: string,
    options: {
      cookies: {
        setAll: (
          cookies: { name: string; value: string; options: object }[],
          headers: Record<string, string>,
        ) => void
      }
    },
  ) => {
    let batch = 0
    const writeNextBatch = () => {
      const cookies = state.cookieBatches[batch++]
      if (cookies?.length) {
        options.cookies.setAll(
          cookies.map((c) => ({ ...c, options: { path: '/', httpOnly: true } })),
          NO_CACHE_HEADERS,
        )
      }
    }
    return {
      auth: {
        getUser: async () => {
          writeNextBatch()
          return { data: { user: state.user } }
        },
      },
      rpc: async () => {
        writeNextBatch()
        return { data: state.rpcData, error: state.rpcError }
      },
    }
  },
}))

import proxy from '../../../src/proxy'

const REFRESHED = [{ name: 'sb-access-token', value: 'refreshed' }]

function request(path: string) {
  return new NextRequest(new URL(path, 'http://localhost:4000'))
}

function expectSessionCookies(response: Response) {
  const setCookie = response.headers.get('set-cookie') ?? ''
  expect(setCookie).toContain('sb-access-token=refreshed')
  expect(response.headers.get('cache-control')).toContain('no-store')
  expect(response.headers.get('pragma')).toBe('no-cache')
}

beforeEach(() => {
  process.env.NEXT_PUBLIC_SUPABASE_URL = 'http://127.0.0.1:54321'
  process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY = 'test-anon-key'
  state.user = null
  state.rpcData = null
  state.rpcError = null
  state.cookieBatches = [REFRESHED]
})

describe('proxy FR-025 age gate + cookie propagation', () => {
  it('unauthenticated redirect to /login carries refreshed cookies', async () => {
    const response = await proxy(request('/dashboard'))
    expect(response.status).toBe(307)
    expect(response.headers.get('location')).toContain('/login')
    expectSessionCookies(response)
  })

  it('age-gate redirect carries refreshed cookies', async () => {
    state.user = { id: 'u1' }
    state.rpcData = { demographics_registered: false }
    const response = await proxy(request('/dashboard'))
    expect(response.status).toBe(307)
    expect(response.headers.get('location')).toContain('/dashboard/account/age')
    expectSessionCookies(response)
  })

  it('age-gate API 403 JSON carries refreshed cookies', async () => {
    state.user = { id: 'u1' }
    state.rpcData = { demographics_registered: false }
    const response = await proxy(request('/api/courses'))
    expect(response.status).toBe(403)
    await expect(response.clone().json()).resolves.toMatchObject({
      ok: false,
      error_code: 'demographics_required',
    })
    expectSessionCookies(response)
  })

  it('RPC error fails closed to the age gate and carries cookies', async () => {
    state.user = { id: 'u1' }
    state.rpcError = { message: 'boom' }
    const response = await proxy(request('/dashboard'))
    expect(response.status).toBe(307)
    expect(response.headers.get('location')).toContain('/dashboard/account/age')
    expectSessionCookies(response)
  })

  it('RPC error on an API route fails closed with 403 and cookies', async () => {
    state.user = { id: 'u1' }
    state.rpcError = { message: 'boom' }
    const response = await proxy(request('/api/courses'))
    expect(response.status).toBe(403)
    expectSessionCookies(response)
  })

  it('authenticated redirect from /login carries refreshed cookies', async () => {
    state.user = { id: 'u1' }
    state.rpcData = { demographics_registered: true }
    const response = await proxy(request('/login'))
    expect(response.status).toBe(307)
    expect(response.headers.get('location')).toContain('/dashboard')
    expectSessionCookies(response)
  })

  it('pass-through response carries cookies from both getUser and rpc writes', async () => {
    state.user = { id: 'u1' }
    state.rpcData = { demographics_registered: true }
    state.cookieBatches = [REFRESHED, [{ name: 'sb-refresh-token', value: 'rotated' }]]
    const response = await proxy(request('/dashboard'))
    expect(response.status).toBe(200)
    expectSessionCookies(response)
    expect(response.headers.get('set-cookie') ?? '').toContain('sb-refresh-token=rotated')
  })

  it('age page itself is exempt (no redirect loop) and carries cookies', async () => {
    state.user = { id: 'u1' }
    state.rpcData = { demographics_registered: false }
    const response = await proxy(request('/dashboard/account/age'))
    expect(response.status).toBe(200)
    expectSessionCookies(response)
  })
})
