import { describe, expect, it, vi } from "vitest";
vi.mock("server-only", () => ({}));
import { loadRoster } from "@/lib/data/roster";

/** Fake Supabase: records each select and lets the test fail the detailed people query. */
function fakeSb(failFull: boolean) {
  const selects: string[] = [];
  const sb = {
    from(table: string) {
      let cols = "";
      const chain: any = new Proxy(
        {},
        {
          get(_t, k) {
            if (k === "select") return (c: string) => ((cols = c), selects.push(`${table}:${c}`), chain);
            if (k === "then")
              return (resolve: (v: unknown) => void) => {
                if (table === "employees" && failFull && cols.includes("departments"))
                  return resolve({ data: null, error: { message: "Could not embed because more than one relationship was found" } });
                if (table === "employees") return resolve({ data: [{ id: "k", full_name: "Kevin Leo", designation: "Developer", phone: null, status: "ACTIVE" }], error: null });
                return resolve({ data: [], error: null });
              };
            return () => chain;
          },
        },
      );
      return chain;
    },
  };
  return { sb: sb as never, selects };
}

describe("roster loader", () => {
  it("names the department / shift relationships explicitly", async () => {
    const { sb, selects } = fakeSb(false);
    await loadRoster(sb, { day: "2026-12-02", tz: "Asia/Kolkata", me: "m" });
    const people = selects.find((s) => s.startsWith("employees:"))!;
    expect(people).toContain("departments!department_id(");
    expect(people).toContain("shifts!shift_id(");
  });
  it("still lists people if the detailed query fails (never a silent 0)", async () => {
    const { sb } = fakeSb(true);
    const err = vi.spyOn(console, "error").mockImplementation(() => {});
    const rows = await loadRoster(sb, { day: "2026-12-02", tz: "Asia/Kolkata", me: "m" });
    expect(rows.map((r) => r.full_name)).toEqual(["Kevin Leo"]);
    expect(err).toHaveBeenCalled();
    err.mockRestore();
  });
});
