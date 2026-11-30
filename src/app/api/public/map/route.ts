import { NextResponse, type NextRequest } from "next/server";
import { mapSignature } from "@/lib/location-gate";
import { renderStaticMap, tileUrl } from "@/lib/static-map";

export const runtime = "nodejs";

/**
 * Map picture for sign-in emails: /api/public/map?lat=..&lng=..&acc=..&sig=..
 * Public (email clients fetch it without cookies) but signed, so it can't be used as an open map proxy.
 * The picture never changes for the same coordinates, so it's cached for a year.
 */
export async function GET(req: NextRequest) {
  const q = req.nextUrl.searchParams;
  const lat = q.get("lat") ?? "";
  const lng = q.get("lng") ?? "";
  const acc = Number(q.get("acc") ?? "0");
  const okNum = (v: string, max: number) => /^-?\d{1,3}(\.\d{1,6})?$/.test(v) && Math.abs(Number(v)) <= max;
  if (!okNum(lat, 90) || !okNum(lng, 180)) return NextResponse.json({ error: "bad coordinates" }, { status: 400 });
  const sig = await mapSignature(lat, lng);
  if (!sig || q.get("sig") !== sig) return NextResponse.json({ error: "bad signature" }, { status: 403 });
  try {
    const png = await renderStaticMap(Number(lat), Number(lng), Number.isFinite(acc) ? acc : null, async (t) => {
      const r = await fetch(tileUrl(t), {
        headers: { "user-agent": "VSM-Operations/1.0 (+https://vsmgrowth.com; sign-in alert maps)" },
        next: { revalidate: 60 * 60 * 24 * 7 },
      });
      return r.ok ? Buffer.from(await r.arrayBuffer()) : null;
    });
    return new NextResponse(new Uint8Array(png), {
      headers: { "content-type": "image/png", "cache-control": "public, max-age=31536000, immutable" },
    });
  } catch {
    return NextResponse.json({ error: "map unavailable" }, { status: 502 });
  }
}
