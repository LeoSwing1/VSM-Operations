import { afterEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";

const state: { user: unknown; claims: unknown; signedOut: boolean; refreshed: boolean } = {
  user: null,
  claims: null,
  signedOut: false,
  refreshed: false,
};
vi.mock("@supabase/ssr", () => ({
  createServerClient: (
    _u: string,
    _k: string,
    opts: { cookies: { setAll: (l: { name: string; value: string; options: object }[]) => void } },
  ) => ({
    auth: {
      getUser: async () => ({ data: { user: state.user } }),
      getClaims: async () => ({ data: state.claims ? { claims: state.claims } : null }),
      refreshSession: async () => {
        state.refreshed = true;
        return { data: {}, error: null };
      },
      signOut: async () => {
        state.signedOut = true;
        opts.cookies.setAll([{ name: "sb-x-auth-token", value: "", options: { maxAge: 0 } }]);
      },
    },
  }),
}));

afterEach(() => {
  state.user = null;
  state.claims = null;
  state.signedOut = false;
  state.refreshed = false;
  vi.unstubAllEnvs();
});

async function run(path: string, cookie = "sb-x-auth-token=stale") {
  vi.stubEnv("NEXT_PUBLIC_SUPABASE_URL", "https://x.supabase.co");
  vi.stubEnv("NEXT_PUBLIC_SUPABASE_ANON_KEY", "anon");
  const { middleware } = await import("@/middleware");
  return middleware(new NextRequest(`https://vsm.test${path}`, { headers: { cookie } }));
}

describe("a stale login cookie (session ended on the server)", () => {
  it("shows the login form instead of the password page, and clears the dead cookie", async () => {
    // token still parses locally, but Supabase says the session is gone
    state.claims = { sub: "kevin", user_metadata: { must_change_password: true } };
    state.user = null;
    const res = await run("/login");
    expect(res.headers.get("location")).toBeNull(); // the login page renders
    expect(state.signedOut).toBe(true);
    expect(res.headers.get("set-cookie") ?? "").toMatch(/sb-x-auth-token=;/);
  });

  it("sends the password page to the login form, keeping the cookie clean-up", async () => {
    state.claims = { sub: "kevin" };
    const res = await run("/login/reset?forced=1");
    expect(res.headers.get("location")).toMatch(/\/login\?err=/);
    expect(res.headers.get("set-cookie") ?? "").toMatch(/sb-x-auth-token=;/);
  });

  it("a live session with a temporary password still goes to choose-your-password", async () => {
    state.user = { id: "kevin", user_metadata: { must_change_password: true } };
    state.claims = { sub: "kevin", user_metadata: { must_change_password: true } };
    const res = await run("/dashboard");
    expect(res.headers.get("location")).toMatch(/\/login\/reset\?forced=1/);
    const res2 = await run("/login/reset?forced=1");
    expect(res2.headers.get("location")).toBeNull();
  });
});

describe("after choosing a new password (token still carries the old mark)", () => {
  it("does not loop back to choose-your-password", async () => {
    state.claims = { sub: "kevin", user_metadata: { must_change_password: true } }; // old token
    state.user = { id: "kevin", user_metadata: { must_change_password: false } }; // Supabase: already changed
    const res = await run("/dashboard");
    expect(res.headers.get("location")).toBeNull();
    expect(state.refreshed).toBe(true); // fresh token so the check stops firing
  });
  it("leaves the password page for the dashboard once it's done", async () => {
    state.user = { id: "kevin", user_metadata: { must_change_password: false } };
    const res = await run("/login/reset?forced=1");
    expect(res.headers.get("location")).toMatch(/\/dashboard$/);
  });
});

describe("one session at a time", () => {
  it("holds a new sign-in on the 'signed in somewhere else' page until they choose", async () => {
    state.claims = { sub: "kevin" };
    const res = await run("/dashboard", "sb-x-auth-token=ok; vsm_other_sessions=1");
    expect(res.headers.get("location")).toMatch(/\/login\/sessions$/);
    state.user = { id: "kevin", user_metadata: {} };
    const page = await run("/login/sessions", "sb-x-auth-token=ok; vsm_other_sessions=1");
    expect(page.headers.get("location")).toBeNull();
  });
  it("without the flag, nothing changes", async () => {
    state.claims = { sub: "kevin" };
    const res = await run("/dashboard", "sb-x-auth-token=ok");
    expect(res.headers.get("location")).toBeNull();
  });
});

describe("location step after each sign-in", () => {
  it("sends a new session to the location page, and lets it through once the cookie matches", async () => {
    vi.stubEnv("LOCATION_GATE_SECRET", "k");
    state.claims = { sub: "kevin", session_id: "sess-9" };
    const res = await run("/tasks/board?date=2026-11-30");
    expect(res.headers.get("location")).toBe("https://vsm.test/login/location?next=%2Ftasks%2Fboard%3Fdate%3D2026-11-30");
    const { locationToken } = await import("@/lib/location-gate");
    const ok = await run("/tasks/board", `sb-x-auth-token=t; vsm_loc=${await locationToken("sess-9", "k")}`);
    expect(ok.headers.get("location")).toBeNull();
    const other = await run("/tasks/board", `sb-x-auth-token=t; vsm_loc=${await locationToken("sess-OLD", "k")}`);
    expect(other.headers.get("location")).toMatch(/\/login\/location/);
  });
  it("never blocks API calls or the login pages", async () => {
    vi.stubEnv("LOCATION_GATE_SECRET", "k");
    state.claims = { sub: "kevin", session_id: "sess-9" };
    expect((await run("/api/chat/inbox")).status).not.toBe(307);
    state.user = { id: "kevin", user_metadata: {} };
    expect((await run("/login/location")).headers.get("location")).toBeNull();
  });
});
