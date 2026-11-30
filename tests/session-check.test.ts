import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/admin", () => ({ supabaseAdmin: () => ({}) }));
import { sessionIdOf } from "@/lib/session-check";

describe("session id from an access token", () => {
  it("reads session_id from the JWT payload", () => {
    const payload = Buffer.from(JSON.stringify({ sub: "u1", session_id: "s-123" })).toString("base64url");
    expect(sessionIdOf(`h.${payload}.sig`)).toBe("s-123");
  });
  it("returns null for anything else", () => {
    expect(sessionIdOf(undefined)).toBeNull();
    expect(sessionIdOf("not-a-token")).toBeNull();
  });
});
