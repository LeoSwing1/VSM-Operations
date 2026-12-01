import { describe, expect, it } from "vitest";
import { buildRoster, filterRoster, missing, rosterCounts, sortRoster, type RosterPerson } from "@/lib/engines/roster";

const tz = "Asia/Kolkata";
const ist = (d: string, t: string) => new Date(`${d}T${t}:00+05:30`).toISOString();
const shift = { start_time: "09:00", end_time: "18:00", grace_minutes: 15, weekly_offs: [0] };
const person = (id: string, o: Partial<RosterPerson> = {}): RosterPerson => ({
  id,
  full_name: id,
  designation: null,
  department: null,
  manager: null,
  phone: null,
  shift,
  ...o,
});
const day = "2026-12-01"; // Tuesday
const at11 = new Date(ist(day, "11:00"));

describe("team today roster", () => {
  const rows = buildRoster({
    day,
    now: at11,
    tz,
    people: [person("onTime"), person("late"), person("notIn"), person("leave"), person("brk"), person("out"), person("lateStart", { shift: { ...shift, start_time: "12:00" } })],
    events: [
      { employee_id: "onTime", event_type: "CLOCK_IN", occurred_at: ist(day, "09:10") },
      { employee_id: "late", event_type: "CLOCK_IN", occurred_at: ist(day, "09:47"), inside_geofence: false },
      { employee_id: "brk", event_type: "CLOCK_IN", occurred_at: ist(day, "09:00") },
      { employee_id: "brk", event_type: "BREAK_START", occurred_at: ist(day, "10:30") },
      { employee_id: "out", event_type: "CLOCK_IN", occurred_at: ist(day, "08:55") },
      { employee_id: "out", event_type: "CLOCK_OUT", occurred_at: ist(day, "10:00") },
    ],
    leaves: [{ employee_id: "leave", start_date: "2026-11-30", end_date: "2026-12-02", half_day: false }],
    holiday: false,
    updates: new Set(["onTime"]),
  });
  const by = (id: string) => rows.find((r) => r.id === id)!;

  it("works out status and lateness", () => {
    expect(by("onTime")).toMatchObject({ status: "WORKING", lateMinutes: 0, workedMinutes: 110 });
    expect(by("late")).toMatchObject({ status: "WORKING", lateMinutes: 32, outsideOffice: true });
    expect(by("notIn")).toMatchObject({ status: "NOT_IN", minutesPastStart: 120 });
    expect(missing(by("notIn"))).toBe(true);
    expect(by("leave").status).toBe("ON_LEAVE");
    expect(by("brk")).toMatchObject({ status: "ON_BREAK", breakMinutes: 30, workedMinutes: 90 });
    expect(by("out")).toMatchObject({ status: "CLOCKED_OUT", earlyLeaveMinutes: 480 });
    expect(missing(by("lateStart"))).toBe(false); // shift starts at noon — not missing yet
  });
  it("counts and filters for the clickable cards", () => {
    const c = rosterCounts(rows);
    expect(c).toMatchObject({ people: 7, expected: 6, in: 4, late: 1, notIn: 2, missing: 1, break: 1, out: 1, leave: 1, noUpdate: 3, outside: 1 });
    expect(filterRoster(rows, "late").map((r) => r.id)).toEqual(["late"]);
    expect(filterRoster(rows, "not_in").map((r) => r.id).sort()).toEqual(["lateStart", "notIn"]);
    expect(filterRoster(rows, "no_update").map((r) => r.id).sort()).toEqual(["brk", "late", "out"]);
  });
  it("puts missing people first, then the latest arrivals", () => {
    expect(sortRoster(rows).slice(0, 2).map((r) => r.id)).toEqual(["notIn", "lateStart"]);
    expect(sortRoster(rows).findIndex((r) => r.id === "late")).toBeLessThan(sortRoster(rows).findIndex((r) => r.id === "onTime"));
  });
  it("marks a past day as absent and Sunday as weekly off", () => {
    const past = buildRoster({ day: "2026-11-30", now: at11, tz, people: [person("x")], events: [], leaves: [], holiday: false });
    expect(past[0]!.status).toBe("ABSENT");
    const sunday = buildRoster({ day: "2026-11-29", now: at11, tz, people: [person("x")], events: [], leaves: [], holiday: false });
    expect(sunday[0]!.status).toBe("OFF");
    const hol = buildRoster({ day, now: at11, tz, people: [person("x")], events: [], leaves: [], holiday: true });
    expect(hol[0]!.status).toBe("HOLIDAY");
  });
});
