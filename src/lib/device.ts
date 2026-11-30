/** "Chrome on Windows", "Safari on iPhone", "VSM app on Android" — from a User-Agent string (pure, unit-tested). */
export function parseDevice(ua: string | null | undefined): string {
  const s = String(ua ?? "");
  if (!s) return "Unknown device";
  const os = /iPhone/.test(s)
    ? "iPhone"
    : /iPad/.test(s)
      ? "iPad"
      : /Android/.test(s)
        ? "Android"
        : /Windows NT/.test(s)
          ? "Windows"
          : /CrOS/.test(s)
            ? "ChromeOS"
            : /Mac OS X|Macintosh/.test(s)
              ? "Mac"
              : /Linux/.test(s)
                ? "Linux"
                : "Unknown OS";
  const browser = /VSMOps|Capacitor|; wv\)/.test(s)
    ? "VSM app"
    : /Edg(e|A|iOS)?\//.test(s)
      ? "Edge"
      : /OPR\/|Opera/.test(s)
        ? "Opera"
        : /SamsungBrowser\//.test(s)
          ? "Samsung Internet"
          : /Firefox\/|FxiOS\//.test(s)
            ? "Firefox"
            : /CriOS\/|Chrome\//.test(s)
              ? "Chrome"
              : /Safari\//.test(s)
                ? "Safari"
                : "Browser";
  return `${browser} on ${os}`;
}

/** First public IP from proxy headers. */
export function clientIp(h: Headers): string | null {
  const xf = h.get("x-forwarded-for")?.split(",")[0]?.trim();
  const ip = xf || h.get("x-real-ip") || h.get("cf-connecting-ip") || null;
  return ip ? ip.slice(0, 64) : null;
}

/** Vercel's free IP-geolocation headers (approximate city). */
export function ipPlace(h: Headers): { city: string | null; region: string | null; country: string | null } {
  const dec = (v: string | null) => {
    if (!v) return null;
    try {
      return decodeURIComponent(v).slice(0, 120);
    } catch {
      return v.slice(0, 120);
    }
  };
  return {
    city: dec(h.get("x-vercel-ip-city")),
    region: dec(h.get("x-vercel-ip-country-region")),
    country: dec(h.get("x-vercel-ip-country"))?.slice(0, 8) ?? null,
  };
}
