import { createServerClient } from '@supabase/ssr'
import type { BrowserContext } from '@playwright/test'
import type { SupabaseClient } from '@supabase/supabase-js'

type VisualProfile = {
  full_name?: string
  preferred_language?: 'en' | 'ar'
  preferred_theme?: 'light' | 'dark'
}

export function visualAppOrigin() {
  const port = process.env.TEST_WEB_PORT ?? '3000'
  return `http://127.0.0.1:${port}`
}

export async function updateVisualProfile(
  adminClient: SupabaseClient,
  userId: string,
  profile: VisualProfile,
) {
  const { data, error } = await adminClient
    .from('profiles')
    .update(profile)
    .eq('id', userId)
    .select('id')
    .single()

  if (error) throw error
  if (data.id !== userId) throw new Error(`Could not update visual profile ${userId}.`)
}

/**
 * FR-025 age gate (src/proxy.ts): every authenticated route redirects to
 * /dashboard/account/age until demographics are registered. Visual test users
 * are throwaway adults, so register a fixed adult date of birth through the
 * real registration_register_demographics RPC (migration 0028) as the signed-in
 * user. Re-registering the same DOB is idempotent server-side, so this is safe
 * to call on every sign-in. Local/test Supabase only — never seed real users.
 */
export const VISUAL_TEST_ADULT_DATE_OF_BIRTH = '1990-01-01'

export async function registerVisualDemographics(client: SupabaseClient) {
  const { data, error } = await client.rpc('registration_register_demographics', {
    p_date_of_birth: VISUAL_TEST_ADULT_DATE_OF_BIRTH,
  })
  if (error) throw error
  if (!data || data.ok !== true) {
    throw new Error(
      `Could not register visual test demographics: ${JSON.stringify(data)}`,
    )
  }
}

/**
 * For specs that sign in through the UI form instead of signInBrowserContext:
 * seed demographics first (sign in via the API, register, sign out) so the
 * post-login navigation is not intercepted by the age gate.
 */
export async function seedVisualDemographics(email: string, password: string) {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL
  const anonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY
  if (!url || !anonKey) throw new Error('Supabase URL and anon key are required for visual authentication.')

  const cookieJar = new Map<string, string>()
  const authClient = createServerClient(url, anonKey, {
    cookies: {
      getAll: () => [...cookieJar].map(([name, value]) => ({ name, value })),
      setAll: (cookies) => cookies.forEach(({ name, value, options }) => {
        if (options?.maxAge === 0) cookieJar.delete(name)
        else cookieJar.set(name, value)
      }),
    },
  })
  const { error } = await authClient.auth.signInWithPassword({ email, password })
  if (error) throw error
  try {
    await registerVisualDemographics(authClient)
  } finally {
    await authClient.auth.signOut()
  }
}

export async function signInBrowserContext(
  context: BrowserContext,
  email: string,
  password: string,
) {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL
  const anonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY
  if (!url || !anonKey) throw new Error('Supabase URL and anon key are required for visual authentication.')

  const cookieJar = new Map<string, string>()
  const authClient = createServerClient(url, anonKey, {
    cookies: {
      getAll: () => [...cookieJar].map(([name, value]) => ({ name, value })),
      setAll: (cookies) => cookies.forEach(({ name, value, options }) => {
        if (options?.maxAge === 0) cookieJar.delete(name)
        else cookieJar.set(name, value)
      }),
    },
  })
  const { error } = await authClient.auth.signInWithPassword({ email, password })
  if (error) throw error

  // Seed adult demographics before any navigation so the FR-025 age gate
  // does not redirect the visual test user to /dashboard/account/age.
  await registerVisualDemographics(authClient)

  await context.addCookies([...cookieJar].map(([name, value]) => ({
    name,
    value,
    url: visualAppOrigin(),
  })))
}
