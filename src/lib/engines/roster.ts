/**
 * "Who's in today" roster — one row per person for a day: in / late / on break / clocked out / not in yet /
 * absent / on leave / off. Pure (unit-tested); the dashboard cards and /attendance/today both use it,
 * so their numbers always match.
 */
import { summariseDayEvents, type AttendanceEvent } from "./attendance";
import { localDate, localMinutes, timeToMinutes, weekday } from "./time";

export type RosterStatus = "WORKING" | "ON_BREAK" | "CLOCKED_OUT" | "NOT_IN" | "ABSENT" | "ON_LEAVE" | "HALF_LEAVE" | "HOLIDAY" | "OFF";

export type RosterShift = { start_time: string; end_time: string; grace_minutes: number; weekly_offs: number[] } | null;

export type RosterPerson = {
  id: string;
  full_name: string;
  designation: string | null;
  department: string | null;
  manager: string | null;
  phone: string | null;
  shift: RosterShift;
};

export type RosterEvent = AttendanceEvent & { employee_id: string; inside_geofence?: boolean | null; offline?: boolean | null; flag?: string | null };

export type RosterRow = RosterPerson & {
  status: RosterStatus;
  firstIn: string | null;
  lastOut: string | null;
  workedMinutes: number;
  breakMinutes: number;
  lateMinutes: number; // minutes after shift start + grace (0 = on time)
  minutesPastStart: number; // for people not in yet: how long since they should have been in
  earlyLeaveMinutes: number;
  outsideOffice: boolean;
  flagged: boolean;
  leaveHalf: boolean;
  updateDone: boolean;
  tasksOpen: number;
  tasksDone: number;
};

export const DEFAULT_SHIFT = { start_time: "09:00", end_time: "18:00", grace_minutes: 15, weekly_offs: [0] };

export function buildRoster(input: {
  day: string;
  now: Date;
  tz: string;
  people: RosterPerson[];
  events: RosterEvent[];
  leaves: { employee_id: string; start_date: string; end_date: string; half_day: boolean }[];
  holiday: boolean;
  updates?: Set<string>;
  tasks?: Map<string, { open: number; done: number }>;
}): RosterRow[] {
  const { day, now, tz } = input;
  const today = localDate(now, tz);
  const isToday = day === today;
  const isPast = day < today;
  const nowMin = localMinutes(now, tz);
  const byPerson = new Map<string, RosterEvent[]>();
  for (const e of input.events) byPerson.set(e.employee_id, [...(byPerson.get(e.employee_id) ?? []), e]);

  return input.people.map((p) => {
    const sh = p.shift ?? DEFAULT_SHIFT;
    const evs = (byPerson.get(p.id) ?? []).sort((a, b) => a.occurred_at.localeCompare(b.occurred_at));
    const s = summariseDayEvents(evs, isToday ? now.toISOString() : undefined);
    const last = evs[evs.length - 1];
    const leave = input.leaves.find((l) => l.employee_id === p.id && day >= l.start_date && day <= l.end_date);
    const off = (sh.weekly_offs ?? []).includes(weekday(day));
    const start = timeToMinutes(sh.start_time);
    const end = timeToMinutes(sh.end_time);
    const inMin = s.firstIn ? localMinutes(s.firstIn, tz) : null;
    const lateMinutes = inMin !== null ? Math.max(0, inMin - (start + (sh.grace_minutes ?? 0))) : 0;
    const outMin = s.lastOut && !s.open ? localMinutes(s.lastOut, tz) : null;
    const earlyLeaveMinutes = outMin !== null && outMin < end ? end - outMin : 0;

    let status: RosterStatus;
    if (s.firstIn) {
      status = s.open ? (last?.event_type === "BREAK_START" ? "ON_BREAK" : "WORKING") : "CLOCKED_OUT";
    } else if (leave) status = leave.half_day ? "HALF_LEAVE" : "ON_LEAVE";
    else if (input.holiday) status = "HOLIDAY";
    else if (off) status = "OFF";
    else if (isPast || (isToday && nowMin >= end)) status = "ABSENT";
    else status = "NOT_IN";

    return {
      ...p,
      status,
      firstIn: s.firstIn,
      lastOut: s.open ? null : s.lastOut,
      workedMinutes: s.workedMinutes,
      breakMinutes: s.breakMinutes,
      lateMinutes,
      minutesPastStart: status === "NOT_IN" && isToday ? Math.max(0, nowMin - start) : 0,
      earlyLeaveMinutes,
      outsideOffice: evs.some((e) => e.event_type === "CLOCK_IN" && e.inside_geofence === false),
      flagged: evs.some((e) => !!e.flag),
      leaveHalf: !!leave?.half_day,
      updateDone: input.updates?.has(p.id) ?? false,
      tasksOpen: input.tasks?.get(p.id)?.open ?? 0,
      tasksDone: input.tasks?.get(p.id)?.done ?? 0,
    };
  });
}

/** Expected at work (not on leave / holiday / weekly off). */
export const expected = (r: Pick<RosterRow, "status">) => !["ON_LEAVE", "HOLIDAY", "OFF"].includes(r.status);
export const present = (r: Pick<RosterRow, "status">) => ["WORKING", "ON_BREAK", "CLOCKED_OUT"].includes(r.status);
/** Should be in by now but isn't (shift start + grace has passed), or absent for the day. */
export const missing = (r: Pick<RosterRow, "status" | "minutesPastStart" | "shift">) =>
  r.status === "ABSENT" || (r.status === "NOT_IN" && r.minutesPastStart > ((r.shift ?? DEFAULT_SHIFT).grace_minutes ?? 0));

export type RosterFilter = "all" | "in" | "late" | "not_in" | "break" | "out" | "leave" | "no_update" | "outside";

export const FILTERS: { key: RosterFilter; label: string }[] = [
  { key: "all", label: "Everyone" },
  { key: "in", label: "Clocked in" },
  { key: "late", label: "Late" },
  { key: "not_in", label: "Not in" },
  { key: "break", label: "On break" },
  { key: "out", label: "Clocked out" },
  { key: "leave", label: "Leave / off" },
  { key: "no_update", label: "No daily update" },
  { key: "outside", label: "Outside office" },
];

export function filterRoster(rows: RosterRow[], f: string | undefined): RosterRow[] {
  switch (f) {
    case "in":
      return rows.filter(present);
    case "late":
      return rows.filter((r) => r.lateMinutes > 0);
    case "not_in":
      return rows.filter((r) => r.status === "NOT_IN" || r.status === "ABSENT");
    case "break":
      return rows.filter((r) => r.status === "ON_BREAK");
    case "out":
      return rows.filter((r) => r.status === "CLOCKED_OUT");
    case "leave":
      return rows.filter((r) => ["ON_LEAVE", "HALF_LEAVE", "HOLIDAY", "OFF"].includes(r.status));
    case "no_update":
      return rows.filter((r) => present(r) && !r.updateDone);
    case "outside":
      return rows.filter((r) => r.outsideOffice);
    default:
      return rows;
  }
}

export function rosterCounts(rows: RosterRow[]) {
  return {
    people: rows.length,
    expected: rows.filter(expected).length,
    in: rows.filter(present).length,
    working: rows.filter((r) => r.status === "WORKING").length,
    late: rows.filter((r) => r.lateMinutes > 0).length,
    notIn: rows.filter((r) => r.status === "NOT_IN" || r.status === "ABSENT").length,
    missing: rows.filter(missing).length,
    break: rows.filter((r) => r.status === "ON_BREAK").length,
    out: rows.filter((r) => r.status === "CLOCKED_OUT").length,
    leave: rows.filter((r) => ["ON_LEAVE", "HALF_LEAVE", "HOLIDAY", "OFF"].includes(r.status)).length,
    noUpdate: rows.filter((r) => present(r) && !r.updateDone).length,
    outside: rows.filter((r) => r.outsideOffice).length,
  };
}

const RANK: Record<RosterStatus, number> = { ABSENT: 0, NOT_IN: 1, ON_BREAK: 3, WORKING: 4, CLOCKED_OUT: 5, HALF_LEAVE: 6, ON_LEAVE: 7, HOLIDAY: 8, OFF: 9 };
/** Problems first: missing people, then the latest arrivals, then the rest by name. */
export function sortRoster(rows: RosterRow[]): RosterRow[] {
  return [...rows].sort(
    (a, b) =>
      (missing(b) ? 1 : 0) - (missing(a) ? 1 : 0) ||
      RANK[a.status] - RANK[b.status] ||
      b.lateMinutes - a.lateMinutes ||
      a.full_name.localeCompare(b.full_name),
  );
}

export const STATUS_META: Record<RosterStatus, { label: string; tone: "green" | "blue" | "amber" | "red" | "grey" }> = {
  WORKING: { label: "Working", tone: "green" },
  ON_BREAK: { label: "On break", tone: "amber" },
  CLOCKED_OUT: { label: "Clocked out", tone: "blue" },
  NOT_IN: { label: "Not in yet", tone: "amber" },
  ABSENT: { label: "Absent", tone: "red" },
  ON_LEAVE: { label: "On leave", tone: "grey" },
  HALF_LEAVE: { label: "Half-day leave", tone: "grey" },
  HOLIDAY: { label: "Holiday", tone: "grey" },
  OFF: { label: "Weekly off", tone: "grey" },
};

export function fmtMins(m: number): string {
  if (!m || m < 1) return "0m";
  const h = Math.floor(m / 60);
  const r = m % 60;
  return h ? (r ? `${h}h ${r}m` : `${h}h`) : `${r}m`;
}
