import 'server-only'
import { createClient } from '@supabase/supabase-js'

/**
 * Service-role Supabase client for server-only operations (migration 0031:
 * material/cover ready/deleted transitions and stale-upload cleanup are
 * granted to service_role only).
 *
 * Requires SUPABASE_SERVICE_ROLE_KEY in the server environment (see
 * .env.example). The key bypasses RLS: it must never be exposed to the
 * browser (no NEXT_PUBLIC_ prefix), and callers must verify the user
 * session and ownership through the authenticated client before using this
 * client for the privileged transition.
 */
export function createServiceRoleClient() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY
  if (!url) {
    throw new Error('Missing NEXT_PUBLIC_SUPABASE_URL (required for the service-role client)')
  }
  if (!serviceRoleKey) {
    throw new Error('Missing SUPABASE_SERVICE_ROLE_KEY (server-only env var required for material/cover transitions; see .env.example)')
  }
  return createClient(url, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  })
}
