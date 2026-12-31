import { describe, expect, it } from 'vitest'
import { resolveAuthRedirect } from '../../../src/lib/auth-guard'

describe('Auth Guard Routing Logic', () => {
  it('redirects unauthenticated users to /login for protected routes', () => {
    expect(resolveAuthRedirect('/dashboard', false)).toBe('/login')
    expect(resolveAuthRedirect('/admin', false)).toBe('/login')
  })

  it('allows unauthenticated users on public routes', () => {
    expect(resolveAuthRedirect('/', false)).toBeNull()
    expect(resolveAuthRedirect('/login', false)).toBeNull()
    expect(resolveAuthRedirect('/register', false)).toBeNull()
    expect(resolveAuthRedirect('/reset-password', false)).toBeNull()
  })

  it('redirects authenticated users from /login and /register to /dashboard', () => {
    expect(resolveAuthRedirect('/login', true)).toBe('/dashboard')
    expect(resolveAuthRedirect('/register', true)).toBe('/dashboard')
  })

  it('redirects authenticated users from root (/) to /dashboard', () => {
    expect(resolveAuthRedirect('/', true)).toBe('/dashboard')
  })

  it('allows authenticated users on /reset-password', () => {
    // Crucial fix: authenticated users MUST be able to reach /reset-password
    expect(resolveAuthRedirect('/reset-password', true)).toBeNull()
  })

  it('allows authenticated users on protected routes', () => {
    expect(resolveAuthRedirect('/dashboard', true)).toBeNull()
    expect(resolveAuthRedirect('/admin', true)).toBe('/dashboard')
    expect(resolveAuthRedirect('/student', true)).toBe('/dashboard')
  })
})

import { resolveAgeGateRedirect } from '../../../src/lib/auth-guard'

describe('Age registration gate (FR-025)', () => {
  it('redirects authenticated users without demographics to age page from every protected route', () => {
    for (const p of ['/dashboard','/dashboard/courses','/operator','/','/login','/register'])
      expect(resolveAgeGateRedirect(p, true, false)).toBe('/dashboard/account/age')
  })
  it('never loops on age page, reset-password, or when registered/unauthenticated', () => {
    expect(resolveAgeGateRedirect('/dashboard/account/age', true, false)).toBeNull()
    expect(resolveAgeGateRedirect('/reset-password', true, false)).toBeNull()
    expect(resolveAgeGateRedirect('/dashboard', true, true)).toBeNull()
    expect(resolveAgeGateRedirect('/dashboard', false, false)).toBeNull()
  })
})
