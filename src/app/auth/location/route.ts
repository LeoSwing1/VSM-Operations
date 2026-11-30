import { NextResponse, type NextRequest } from "next/server";
import { supabaseServer } from "@/lib/supabase/server";
import { supabaseAdmin } from "@/lib/supabase/admin";
import { sameOrigin } from "@/lib/auth-forms";
import { clientIp, ipPlace, parseDevice } from "@/lib/device";
import { LOCATION_COOKIE, locationToken, sessionIdFromJwt } from "@/lib/location-gate";
import { drainOutbox } from "@/lib/email/worker";

export const runtime = "nodejs";

/**
 * The browser shares its position after sign-in → record the sign-in (IP, device, GPS, city), send the
 * "new sign-in" email, and unlock the panel for this session. The record is written with the service key
 * (approved use: a security log the browser must not be able to fake).
 */
export async function POST(req: NextRequest) {
  if (!sameOrigin(req)) return NextResponse.json({ error: "bad origin" }, { status: 403 });
  const sb = await supabaseServer();
  const {
    data: { user },
  } = await sb.auth.getUser();
  if (!user) return NextResponse.json({ error: "Please sign in again." }, { status: 401 });
  const {
    data: { session },
  } = await sb.auth.getSession();
  const sid = sessionIdFromJwt(session?.access_token);
  if (!sid) return NextResponse.json({ error: "Session not found — sign in again." }, { status: 401 });

  const body = (await req.json().catch(() => ({}))) as { lat?: unknown; lng?: unknown; accuracy?: unknown; next?: unknown };
  const num = (v: unknown) => (typeof v === "number" && Number.isFinite(v) ? v : null);
  let lat = num(body.lat),
    lng = num(body.lng);
  const accuracy = num(body.accuracy);
  if (lat === null || lng === null || Math.abs(lat) > 90 || Math.abs(lng) > 180) lat = lng = null;

  const admin = supabaseAdmin();
  const { data: required, error: policyError } = await admin.rpc("login_requires_location", { p_user: user.id });
  // Database not updated yet (migration 0050 missing) → never lock anyone out.
  const unlock = async () => {
    const res = NextResponse.json({ ok: true, next: safeNext(body.next) });
    const token = await locationToken(sid);
    if (token) res.cookies.set(LOCATION_COOKIE, token, cookieOpts);
    return res;
  };
  if (policyError) return unlock();
  if (required !== false && lat === null)
    return NextResponse.json({ error: "Location is needed to open the panel. Allow location and try again." }, { status: 400 });

  const ua = req.headers.get("user-agent");
  const place = ipPlace(req.headers);
  const { data, error } = await admin.rpc("record_sign_in", {
    p_user: user.id,
    p_session: sid,
    p_ip: clientIp(req.headers),
    p_user_agent: ua?.slice(0, 500) ?? null,
    p_device: parseDevice(ua),
    p_lat: lat,
    p_lng: lng,
    p_accuracy: accuracy === null ? null : Math.round(accuracy),
    p_city: place.city,
    p_region: place.region,
    p_country: place.country,
  });
  if (error) {
    console.error("[sign-in record]", error.message);
    return unlock(); // a logging problem must not keep people out of their work
  }
  // Send the alert now instead of waiting for the 5-minute email run (best effort).
  if ((data as { new?: boolean } | null)?.new) await drainOutbox(5).catch(() => null);

  return unlock();
}

const cookieOpts = {
  httpOnly: true,
  secure: process.env.NODE_ENV === "production",
  sameSite: "lax" as const,
  path: "/",
  maxAge: 60 * 60 * 24 * 30,
};
const safeNext = (n: unknown) => (typeof n === "string" && /^\/(?![/\\])/.test(n) && !n.startsWith("/login") ? n : "/dashboard");
