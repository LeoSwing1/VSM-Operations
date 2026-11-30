import { describe, expect, it } from "vitest";
import {
  activityLine,
  addDays,
  filterRows,
  fmtHours,
  fmtSpan,
  sortBoard,
  summarize,
  weekdaysLabel,
  type ActivityRow,
  type BoardRow,
} from "@/lib/engines/task-board";
import { orgEventText, EVENT_LABEL } from "@/lib/delivery/messages";

const row = (name: string, state: BoardRow["state"], o: Partial<BoardRow> = {}): BoardRow => ({
  employee_id: name,
  full_name: name,
  designation: null,
  manager_name: null,
  total: 2,
  done: 0,
  awaiting: 0,
  in_progress: 0,
  todo: 2,
  blocked: 0,
  overdue: 0,
  carried: 0,
  est_hours: null,
  actual_hours: null,
  logged_minutes: 0,
  first_started_at: null,
  last_submitted_at: null,
  last_approved_at: null,
  last_approved_by: null,
  on_leave: false,
  clocked_in: true,
  update_done: false,
  state,
  ...o,
});

const ev = (o: Partial<ActivityRow>): ActivityRow => ({
  happened_at: "2026-11-30T10:00:00Z",
  kind: "status",
  from_status: null,
  to_status: null,
  note: null,
  task_id: "t1",
  title: "Edit reel",
  actor_id: "m",
  actor_name: "Priya",
  assignee_id: "k",
  assignee_name: "Kevin",
  quality: null,
  routine: false,
  ...o,
});

describe("task board", () => {
  it("puts people who are behind first and done people last", () => {
    const sorted = sortBoard([row("Zed", "DONE"), row("Amy", "NO_TASKS"), row("Bob", "BEHIND"), row("Cat", "NOT_STARTED")]);
    expect(sorted.map((r) => r.full_name)).toEqual(["Bob", "Cat", "Zed", "Amy"]);
  });
  it("filters who has not done their tasks", () => {
    const rows = [row("A", "DONE"), row("B", "IN_PROGRESS"), row("C", "AWAITING"), row("D", "BEHIND"), row("E", "NO_TASKS")];
    expect(filterRows(rows, "pending").map((r) => r.full_name)).toEqual(["B", "D"]);
    expect(filterRows(rows, "awaiting").map((r) => r.full_name)).toEqual(["C"]);
    expect(filterRows(rows, "anything")).toHaveLength(5);
  });
  it("summarises the day", () => {
    const s = summarize([row("A", "DONE", { done: 2 }), row("B", "AWAITING", { done: 1, awaiting: 1 }), row("C", "NO_TASKS", { total: 0, todo: 0 })]);
    expect(s).toMatchObject({ people: 3, withWork: 2, allDone: 1, awaiting: 1, pending: 0, tasks: 4, tasksDone: 3, tasksAwaiting: 1, percent: 75 });
  });
  it("formats hours and durations", () => {
    expect(fmtHours(1.5)).toBe("1h 30m");
    expect(fmtHours(0.25)).toBe("15m");
    expect(fmtHours(null)).toBe("—");
    expect(fmtSpan("2026-11-30T04:00:00Z", "2026-11-30T06:05:00Z")).toBe("2h 05m");
    expect(fmtSpan(null, "2026-11-30T06:05:00Z")).toBeNull();
  });
  it("labels routine weekdays", () => {
    expect(weekdaysLabel([1, 2, 3, 4, 5, 6])).toBe("Mon–Sat");
    expect(weekdaysLabel([1, 2, 3, 4, 5, 6, 7])).toBe("Every day");
    expect(weekdaysLabel([5, 1, 3])).toBe("Mon, Wed, Fri");
  });
  it("adds days across month ends", () => {
    expect(addDays("2026-11-30", 1)).toBe("2026-12-01");
    expect(addDays("2026-03-01", -1)).toBe("2026-02-28");
  });
});

describe("activity feed lines", () => {
  it("says who approved whose task, with quality", () => {
    const l = activityLine(ev({ kind: "review.approved", note: "Nice [quality 90]" }));
    expect(l?.text).toBe("Priya approved Kevin's task “Edit reel” · quality 90");
    expect(l?.tone).toBe("green");
  });
  it("speaks to the viewer as “you”", () => {
    expect(activityLine(ev({ kind: "review.approved", note: " [quality 80]" }), "k")?.text).toBe("Priya approved your task “Edit reel” · quality 80");
    expect(activityLine(ev({ kind: "created" }), "k")?.text).toBe("Priya assigned “Edit reel” to you");
  });
  it("covers start, submit, block, send back and routine tasks", () => {
    expect(activityLine(ev({ actor_id: "k", actor_name: "Kevin", to_status: "IN_PROGRESS", from_status: "TODO" }))?.text).toBe("Kevin started “Edit reel”");
    expect(activityLine(ev({ actor_id: "k", actor_name: "Kevin", to_status: "REVIEW", from_status: "IN_PROGRESS" }))?.text).toBe(
      "Kevin submitted “Edit reel” for approval",
    );
    expect(activityLine(ev({ actor_id: "k", actor_name: "Kevin", to_status: "BLOCKED" }))?.tone).toBe("red");
    expect(activityLine(ev({ kind: "review.rejected", note: "Fix the captions" }))?.text).toBe("Priya sent “Edit reel” back to Kevin — Fix the captions");
    expect(activityLine(ev({ kind: "created", actor_id: null, actor_name: null }))?.text).toBe("Daily task “Edit reel” added for Kevin");
  });
  it("hides status flips that a review line already explains", () => {
    expect(activityLine(ev({ to_status: "COMPLETED", from_status: "REVIEW" }))).toBeNull();
    expect(activityLine(ev({ to_status: "IN_PROGRESS", from_status: "REVIEW" }))).toBeNull();
  });
});

describe("Slack / Teams day summary", () => {
  it("names who has not finished", () => {
    expect(EVENT_LABEL["task.daily_summary"]).toBeTruthy();
    const t = orgEventText("task.daily_summary", { date: "2026-11-30", people: 9, all_done: 6, awaiting: 2, pending: ["Kevin", "Riya"] });
    expect(t).toContain("6/9");
    expect(t).toContain("2 awaiting approval");
    expect(t).toContain("Not done yet: Kevin, Riya");
    expect(orgEventText("task.daily_summary", { date: "2026-11-30", people: 2, all_done: 2, pending: [], no_update: ["Pooja"] })).toContain(
      "No daily update: Pooja",
    );
  });
  it("celebrates when everyone is done and credits the approver", () => {
    expect(orgEventText("task.daily_summary", { date: "2026-11-30", people: 3, all_done: 3, pending: [] })).toContain("everyone is done");
    expect(orgEventText("task.completed", { assignee: "Kevin", title: "Edit reel", approved_by: "Priya", quality: 90 })).toBe(
      "✔️ Kevin completed “Edit reel” — approved by Priya · quality 90",
    );
  });
});
