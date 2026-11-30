import { supabaseAdmin } from "@/lib/supabase/admin";

export const OTHER_SESSIONS_COOKIE = "vsm_other_sessions";

/** session_id from a Supabase access token (no verification needed: we only compare it to the server's list). */
export function sessionIdOf(accessToken: string | undefined): string | null {
  try {
    const part = accessToken?.split(".")[1];
    if (!part) return null;
    const json = JSON.parse(Buffer.from(part.replace(/-/g, "+").replace(/_/g, "/"), "base64").toString("utf8")) as { session_id?: string };
    return json.session_id ?? null;
  } catch {
    return null;
  }
}

/** How many OTHER sign-ins of this user were active in the last 2 hours. 0 when it can't be checked. */
export async function otherActiveSessions(userId: string, accessToken: string | undefined): Promise<number> {
  if (!process.env.SUPABASE_SERVICE_ROLE_KEY) return 0;
  try {
    const { data, error } = await supabaseAdmin().rpc("auth_other_sessions", { p_user: userId, p_current: sessionIdOf(accessToken) });
    return error ? 0 : Number(data ?? 0);
  } catch {
    return 0;
  }
}
