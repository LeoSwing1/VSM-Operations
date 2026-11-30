/**
 * The panel opens only after the browser has shared its location for the current sign-in (session).
 * The server records it and sets an HttpOnly cookie = HMAC(session id); the middleware checks it.
 * Web Crypto only, so it runs in the Edge middleware and in Node routes. Pure apart from env.
 */
export const LOCATION_COOKIE = "vsm_loc";

function secret(): string | null {
  return process.env.LOCATION_GATE_SECRET || process.env.SUPABASE_SERVICE_ROLE_KEY || process.env.CRON_SECRET || null;
}

const b64url = (buf: ArrayBuffer) => {
  let s = "";
  for (const b of new Uint8Array(buf)) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
};

async function hmac(purpose: string, message: string, key = secret()): Promise<string | null> {
  if (!key) return null;
  const k = await crypto.subtle.importKey("raw", new TextEncoder().encode(`vsm:${purpose}:${key}`), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return b64url(await crypto.subtle.sign("HMAC", k, new TextEncoder().encode(message)));
}

/** Cookie value for a session; null when no server secret is configured (gate then stays open). */
export const locationToken = (sessionId: string, key?: string | null) => hmac("loc", sessionId, key ?? secret());

export async function locationTokenValid(token: string | undefined, sessionId: string | null | undefined, key?: string | null) {
  if (!sessionId) return true; // can't tie it to a session → don't lock anyone out
  const expected = await locationToken(sessionId, key);
  if (!expected) return true; // not configured
  if (!token || token.length !== expected.length) return false;
  let diff = 0;
  for (let i = 0; i < token.length; i++) diff |= token.charCodeAt(i) ^ expected.charCodeAt(i);
  return diff === 0;
}

/** Signature for the public map-image URL used in emails (stops it being an open tile proxy). */
export const mapSignature = (lat: string, lng: string, key?: string | null) => hmac("map", `${lat},${lng}`, key ?? secret());

/** Session id from a Supabase access token (payload only; the middleware has already verified the token). */
export function sessionIdFromJwt(token: string | undefined | null): string | null {
  try {
    const part = token?.split(".")[1];
    if (!part) return null;
    const json = JSON.parse(atob(part.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(part.length / 4) * 4, "="))) as {
      session_id?: string;
    };
    return json.session_id ?? null;
  } catch {
    return null;
  }
}
