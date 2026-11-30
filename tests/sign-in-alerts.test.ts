import { describe, expect, it } from "vitest";
import sharp from "sharp";
import { clientIp, ipPlace, parseDevice } from "@/lib/device";
import { locationToken, locationTokenValid, mapSignature, sessionIdFromJwt } from "@/lib/location-gate";
import { mapSignatureSync, signedMapUrl } from "@/lib/map-sign";
import { MAP_H, MAP_W, renderStaticMap, tileLayout, zoomFor } from "@/lib/static-map";
import { render } from "@/lib/email/templates";

describe("device + IP", () => {
  it("names common devices", () => {
    expect(parseDevice("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36")).toBe("Chrome on Windows");
    expect(parseDevice("Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 Version/18.1 Mobile/15E148 Safari/604.1")).toBe(
      "Safari on iPhone",
    );
    expect(parseDevice("Mozilla/5.0 (Linux; Android 14; SM-S918B) AppleWebKit/537.36 Chrome/131.0 Mobile Safari/537.36")).toBe("Chrome on Android");
    expect(parseDevice("Mozilla/5.0 (Windows NT 10.0) AppleWebKit/537.36 Chrome/131.0 Safari/537.36 Edg/131.0")).toBe("Edge on Windows");
    expect(parseDevice("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_6) Gecko/20100101 Firefox/133.0")).toBe("Firefox on Mac");
    expect(parseDevice("")).toBe("Unknown device");
  });
  it("reads the client IP and Vercel's city headers", () => {
    const h = new Headers({ "x-forwarded-for": "49.36.10.20, 10.0.0.1", "x-vercel-ip-city": "Meerut", "x-vercel-ip-country-region": "UP", "x-vercel-ip-country": "IN" });
    expect(clientIp(h)).toBe("49.36.10.20");
    expect(ipPlace(h)).toEqual({ city: "Meerut", region: "UP", country: "IN" });
    expect(ipPlace(new Headers({ "x-vercel-ip-city": "S%C3%A3o%20Paulo" })).city).toBe("São Paulo");
  });
});

describe("location gate cookie", () => {
  it("is tied to the session and the server secret", async () => {
    const t = await locationToken("sess-1", "secret-a");
    expect(t).toBeTruthy();
    expect(await locationTokenValid(t!, "sess-1", "secret-a")).toBe(true);
    expect(await locationTokenValid(t!, "sess-2", "secret-a")).toBe(false); // another sign-in must share again
    expect(await locationTokenValid(t!, "sess-1", "secret-b")).toBe(false);
    expect(await locationTokenValid(undefined, "sess-1", "secret-a")).toBe(false);
  });
  it("reads the session id from a token", () => {
    const payload = Buffer.from(JSON.stringify({ sub: "u", session_id: "abc-123" })).toString("base64url");
    expect(sessionIdFromJwt(`x.${payload}.y`)).toBe("abc-123");
    expect(sessionIdFromJwt("nope")).toBeNull();
  });
  it("signs map URLs the same way in Node and in the Edge runtime", async () => {
    expect(mapSignatureSync("28.98445", "77.70642", "k")).toBe(await mapSignature("28.98445", "77.70642", "k"));
    process.env.LOCATION_GATE_SECRET = "k";
    const url = signedMapUrl("https://vsm-operations.vercel.app", 28.984451, 77.706419, 18)!;
    expect(url).toMatch(/^https:\/\/vsm-operations\.vercel\.app\/api\/public\/map\?lat=28\.98445&lng=77\.70642&acc=18&sig=/);
    expect(signedMapUrl("x", null, null, null)).toBeNull();
    delete process.env.LOCATION_GATE_SECRET;
  });
});

describe("map picture", () => {
  it("covers the picture with tiles and centres the pin", () => {
    const { pieces, pinX, pinY } = tileLayout(28.98445, 77.70642, 15);
    expect(pinX).toBe(MAP_W / 2);
    expect(pinY).toBe(MAP_H / 2);
    const area = pieces.reduce((a, p) => a + p.width * p.height, 0);
    expect(area).toBe(MAP_W * MAP_H); // no gaps, no overlap
    expect(zoomFor(25)).toBe(15);
    expect(zoomFor(5000)).toBe(12);
  });
  it("draws a PNG from tiles", async () => {
    const tile = await sharp({ create: { width: 256, height: 256, channels: 3, background: "#cfe3c8" } }).png().toBuffer();
    const png = await renderStaticMap(28.98445, 77.70642, 40, async () => tile);
    const meta = await sharp(png).metadata();
    expect(meta.format).toBe("png");
    expect([meta.width, meta.height]).toEqual([MAP_W, MAP_H]);
  });
});

describe("sign-in emails", () => {
  const p = {
    name: "Kevin Leo",
    email: "kevin@vsm.test",
    at_label: "Mon 30 Nov 2026, 04:26 PM IST",
    ip: "49.36.10.20",
    device: "Chrome on Windows",
    lat: 28.98445,
    lng: 77.70642,
    accuracy: 18,
    city: "Meerut",
    region: "UP",
    country: "IN",
  };
  it("lists IP, device, GPS, place, map and a reset link", () => {
    process.env.LOCATION_GATE_SECRET = "k";
    const r = render("auth.sign_in", p)!;
    delete process.env.LOCATION_GATE_SECRET;
    expect(r.subject).toBe("New sign-in to VSM Ops — Chrome on Windows, Meerut");
    for (const s of ["49.36.10.20", "Chrome on Windows", "28.98445, 77.70642", "±18 m", "Meerut, UP, IN", "/api/public/map?lat=28.98445", "google.com/maps?q=28.984450,77.706420", "forgot=1"])
      expect(r.html).toContain(s);
    expect(r.text).toContain("GPS position: 28.98445, 77.70642 (±18 m)");
  });
  it("still works without GPS, and has an admin copy", () => {
    expect(render("auth.sign_in", { ...p, lat: null, lng: null })!.html).toContain("Not shared");
    expect(render("auth.sign_in_admin", p)!.subject).toBe("Sign-in: Kevin Leo — Chrome on Windows, Meerut");
  });
});
