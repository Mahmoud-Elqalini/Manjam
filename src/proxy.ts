import { createServerClient } from '@supabase/ssr'
import { NextResponse, type NextRequest } from 'next/server'
import { getSupabaseConfig } from './lib/supabase/config'
import { resolveAgeGateRedirect, resolveAuthRedirect } from './lib/auth-guard'

export default async function proxy(request: NextRequest) {
  let response = NextResponse.next({ request })
  const { url, anonKey } = getSupabaseConfig()

  const supabase = createServerClient(url, anonKey, {
    cookies: {
      getAll() {
        return request.cookies.getAll()
      },
      setAll(cookiesToSet) {
        cookiesToSet.forEach(({ name, value }) => request.cookies.set(name, value))
        response = NextResponse.next({ request })
        cookiesToSet.forEach(({ name, value, options }) =>
          response.cookies.set(name, value, options),
        )
      },
    },
  })

  const { data: { user } } = await supabase.auth.getUser()
  const pathname = request.nextUrl.pathname

  const redirectPath = resolveAuthRedirect(pathname, !!user)
  if (redirectPath && !user) {
    return NextResponse.redirect(new URL(redirectPath, request.url))
  }

  // FR-025 age gate: every authenticated route/operation requires
  // registered demographics (covers login after email confirmation and
  // under-4 leftover accounts). Fail closed on RPC error; the age page
  // itself is exempt so there is no loop, and logout remains available.
  if (user) {
    const { data, error } = await supabase.rpc('registration_age_status')
    const registered = !error && data?.demographics_registered === true
    const gate = resolveAgeGateRedirect(pathname, true, registered)
    if (gate) {
      if (pathname.startsWith('/api/')) {
        return NextResponse.json(
          { ok: false, error_code: 'demographics_required' },
          { status: 403 },
        )
      }
      return NextResponse.redirect(new URL(gate, request.url))
    }
    if (redirectPath) {
      return NextResponse.redirect(new URL(redirectPath, request.url))
    }
  }

  return response
}

export const config = {
  matcher: [
    '/((?!_next/static|_next/image|favicon.ico|.*\\.(?:svg|png|jpg|jpeg|gif|webp)$).*)',
  ],
}
