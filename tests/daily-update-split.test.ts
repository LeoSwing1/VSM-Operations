import { describe, expect, it } from "vitest";
import { headingOf, parseHours, splitDailyUpdate } from "@/lib/engines/daily-update";

const whatsapp = `*Today's Work Update – 25th November 2026*

1. *Aurelia Project:* Continued project setup and development.
2. *Email Server Configuration:* Configured Namecheap Private Email and added 10 email aliases.

*Work in progress:*
- Aurelia booking module

*Blockers:* Waiting for DNS propagation

*Tomorrow's priorities*
1. Finish booking module
2. Client review call

*Hours spent:* 8h 30m`;

describe("splitting a pasted daily update", () => {
  it("fills every field from a WhatsApp-style update", () => {
    const r = splitDailyUpdate(whatsapp)!;
    expect(r.completed).toContain("1. *Aurelia Project:* Continued project setup");
    expect(r.completed).toContain("10 email aliases");
    expect(r.completed).not.toMatch(/Today's Work Update/);
    expect(r.in_progress).toBe("- Aurelia booking module");
    expect(r.blockers).toBe("Waiting for DNS propagation");
    expect(r.tomorrow).toBe("1. Finish booking module\n2. Client review call");
    expect(r.hours).toBe("8.5");
  });
  it("leaves a single-section paste alone", () => {
    expect(splitDailyUpdate("*Today's Work Update*\n1. Did a thing\n2. Did another")).toBeNull();
    expect(splitDailyUpdate("just some notes")).toBeNull();
  });
  it("does not mistake numbered list items for headings", () => {
    expect(headingOf("1. Blockers in staging fixed")).toBeNull();
    expect(headingOf("Issues: none")).toEqual({ key: "blockers", rest: "none" });
    expect(headingOf("🚧 Pending")).toEqual({ key: "in_progress", rest: "" });
    expect(headingOf("## Next steps -")).toEqual({ key: "tomorrow", rest: "" });
  });
  it("reads hours in common formats", () => {
    expect(parseHours("8")).toBe("8");
    expect(parseHours("7.5 hrs")).toBe("7.5");
    expect(parseHours("7:45")).toBe("7.75");
    expect(parseHours("around 30 hours")).toBe("");
  });
});
