import { createHmac } from "node:crypto";

/** Same signature as mapSignature() in location-gate.ts, but synchronous (Node) for email rendering. */
export function mapSignatureSync(lat: string, lng: string, key?: string | null): string | null {
  const secret = key ?? (process.env.LOCATION_GATE_SECRET || process.env.SUPABASE_SERVICE_ROLE_KEY || process.env.CRON_SECRET || null);
  if (!secret) return null;
  return createHmac("sha256", `vsm:map:${secret}`).update(`${lat},${lng}`).digest("base64url");
}

/** Public, signed map-image URL for an email; null when there are no coordinates or no server secret. */
export function signedMapUrl(base: string, lat: unknown, lng: unknown, accuracy: unknown): string | null {
  const la = Number(lat),
    ln = Number(lng);
  if (lat === null || lng === null || lat === undefined || lng === undefined || !Number.isFinite(la) || !Number.isFinite(ln)) return null;
  const a = la.toFixed(5),
    b = ln.toFixed(5);
  const sig = mapSignatureSync(a, b);
  if (!sig) return null;
  const acc = Number(accuracy);
  return `${base}/api/public/map?lat=${a}&lng=${b}${Number.isFinite(acc) && acc > 0 ? `&acc=${Math.round(acc)}` : ""}&sig=${sig}`;
}
