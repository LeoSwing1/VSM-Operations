"use client";
import { useCallback, useEffect, useState } from "react";

type State = "idle" | "asking" | "saving" | "denied" | "unavailable" | "error";

/** Asks the browser for its position, records the sign-in, then opens the panel. */
export function LocationGate({ next, required }: { next: string; required: boolean }) {
  const [state, setState] = useState<State>("idle");
  const [msg, setMsg] = useState("");

  const send = useCallback(
    async (pos: { lat: number; lng: number; accuracy: number } | null) => {
      setState("saving");
      try {
        const r = await fetch("/auth/location", {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ ...(pos ?? {}), next }),
        });
        const j = (await r.json().catch(() => ({}))) as { ok?: boolean; next?: string; error?: string };
        if (r.status === 401) return window.location.assign("/login");
        if (!r.ok || !j.ok) {
          setState("error");
          setMsg(j.error ?? "Couldn't continue. Try again.");
          return;
        }
        window.location.assign(j.next ?? next);
      } catch {
        setState("error");
        setMsg("No connection. Check your internet and try again.");
      }
    },
    [next],
  );

  const ask = useCallback(() => {
    if (!("geolocation" in navigator)) {
      if (!required) return void send(null);
      setState("unavailable");
      return;
    }
    setState("asking");
    navigator.geolocation.getCurrentPosition(
      (p) => send({ lat: p.coords.latitude, lng: p.coords.longitude, accuracy: p.coords.accuracy }),
      (e) => {
        if (!required) return void send(null);
        setState(e.code === e.PERMISSION_DENIED ? "denied" : "error");
        setMsg(e.code === e.PERMISSION_DENIED ? "" : "Couldn't get your position. Move near a window or turn on GPS, then try again.");
      },
      { enableHighAccuracy: true, timeout: 15000, maximumAge: 60000 },
    );
  }, [required, send]);

  // Ask straight away if the browser already allows it (no extra tap).
  useEffect(() => {
    const perms = (navigator as Navigator & { permissions?: Permissions }).permissions;
    perms
      ?.query({ name: "geolocation" as PermissionName })
      .then((s) => {
        if (s.state === "granted" || !required) ask();
      })
      .catch(() => (!required ? ask() : undefined));
  }, [ask, required]);

  const busy = state === "asking" || state === "saving";
  return (
    <div className="space-y-3">
      <button type="button" onClick={ask} disabled={busy} className="btn-primary w-full disabled:opacity-60">
        {state === "asking" ? "Waiting for your location…" : state === "saving" ? "Opening the panel…" : "📍 Share my location & continue"}
      </button>
      {state === "denied" && (
        <div className="rounded-lg border border-danger/50 bg-danger/10 p-3 text-sm">
          <p className="font-semibold text-danger">Location is blocked for this site.</p>
          <ul className="mt-2 list-disc space-y-1 pl-5 text-muted">
            <li>
              <b className="text-ink">Chrome / Edge (computer):</b> click the 🔒 icon left of the address → Site settings → Location → Allow,
              then reload.
            </li>
            <li>
              <b className="text-ink">Android:</b> 🔒 → Permissions → Location → Allow. Also turn on Location in quick settings.
            </li>
            <li>
              <b className="text-ink">iPhone (Safari):</b> Settings → Privacy &amp; Security → Location Services → Safari Websites → While
              Using.
            </li>
          </ul>
          <button type="button" onClick={ask} className="btn-ghost mt-3 w-full">
            I&apos;ve allowed it — try again
          </button>
        </div>
      )}
      {state === "unavailable" && (
        <p className="rounded-lg border border-danger/50 bg-danger/10 p-3 text-sm text-danger">
          This browser can&apos;t share a location. Open the panel in Chrome, Edge or Safari.
        </p>
      )}
      {state === "error" && msg && <p className="rounded-lg border border-ember/50 bg-ember/10 p-3 text-sm">{msg}</p>}
    </div>
  );
}
