import { createServerClient } from '@supabase/ssr'
import { NextResponse, type NextRequest } from 'next/server'
import { getSupabaseConfig } from './lib/supabase/config'
import { resolveAgeGateRedirect, resolveAuthRedirect } from './lib/auth-guard'

type SetAllCookies = NonNullable<
  Parameters<typeof createServerClient>[2]['cookies']['setAll']
>
type CookieToSet = Parameters<SetAllCookies>[0][number]

export default async function proxy(request: NextRequest) {
  let response = NextResponse.next({ request })
  const { url, anonKey } = getSupabaseConfig()

  // Cookies/headers the Supabase client writes while handling this
  // request (e.g. a token refresh inside getUser()/rpc()). They must
  // ride on EVERY response returned below — pass-through, redirect, or
  // JSON — or the refreshed session is lost; the accompanying no-cache
  // headers keep a shared cache from serving one user's session cookie
  // to another. setAll may be called more than once, so accumulate
  // (latest value per cookie name wins) instead of replacing.
  const pendingCookies = new Map<string, CookieToSet>()
  const pendingHeaders = new Map<string, string>()

  function applyPendingCookies(target: NextResponse): NextResponse {
    pendingCookies.forEach(({ name, value, options }) =>
      target.cookies.set(name, value, options),
    )
    pendingHeaders.forEach((value, name) => target.headers.set(name, value))
    return target
  }

  const supabase = createServerClient(url, anonKey, {
    cookies: {
      getAll() {
        return request.cookies.getAll()
      },
      setAll(cookiesToSet, headers) {
        cookiesToSet.forEach(({ name, value }) => request.cookies.set(name, value))
        cookiesToSet.forEach((cookie) => pendingCookies.set(cookie.name, cookie))
        Object.entries(headers ?? {}).forEach(([name, value]) =>
          pendingHeaders.set(name, value),
        )
        response = applyPendingCookies(NextResponse.next({ request }))
      },
    },
  })

  const { data: { user } } = await supabase.auth.getUser()
  const pathname = request.nextUrl.pathname

  const redirectPath = resolveAuthRedirect(pathname, !!user)
  if (redirectPath && !user) {
    return applyPendingCookies(
      NextResponse.redirect(new URL(redirectPath, request.url)),
    )
  }

  // FR-025 age gate: every authenticated route/operation requires
  // registered demographics (covers login after email confirmation and
  // under-4 leftover accounts). Fail closed on RPC error; the age page
  // itself is exempt so there is no loop, and logout remains available.
  // NOTE: this gate lives only in the Next proxy — see the FR-025
  // enforcement-boundary note in specs/008-courses/spec.md. Direct
  // Supabase RPC/table calls bypass it; course operations that need
  // demographics must enforce them in the database.
  if (user) {
    const { data, error } = await supabase.rpc('registration_age_status')
    const registered = !error && data?.demographics_registered === true
    const gate = resolveAgeGateRedirect(pathname, true, registered)
    if (gate) {
      if (pathname.startsWith('/api/')) {
        return applyPendingCookies(
          NextResponse.json(
            { ok: false, error_code: 'demographics_required' },
            { status: 403 },
          ),
        )
      }
      return applyPendingCookies(NextResponse.redirect(new URL(gate, request.url)))
    }
    if (redirectPath) {
      return applyPendingCookies(
        NextResponse.redirect(new URL(redirectPath, request.url)),
      )
    }
  }

  return applyPendingCookies(response)
}

export const config = {
  matcher: [
    '/((?!_next/static|_next/image|favicon.ico|.*\\.(?:svg|png|jpg|jpeg|gif|webp)$).*)',
  ],
}
