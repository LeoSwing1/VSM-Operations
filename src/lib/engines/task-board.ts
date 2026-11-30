/** Daily task board — pure helpers (unit-tested). Rows come from the task_board / task_activity RPCs. */

export type BoardState = "BEHIND" | "BLOCKED" | "NOT_STARTED" | "IN_PROGRESS" | "AWAITING" | "DONE" | "NO_TASKS" | "ON_LEAVE";

export type BoardRow = {
  employee_id: string;
  full_name: string;
  designation: string | null;
  manager_name: string | null;
  total: number;
  done: number;
  awaiting: number;
  in_progress: number;
  todo: number;
  blocked: number;
  overdue: number;
  carried: number;
  est_hours: number | null;
  actual_hours: number | null;
  logged_minutes: number;
  first_started_at: string | null;
  last_submitted_at: string | null;
  last_approved_at: string | null;
  last_approved_by: string | null;
  on_leave: boolean;
  clocked_in: boolean;
  update_done: boolean;
  state: BoardState;
  unacknowledged?: number;
  update_minutes?: number | null;
};

export const STATE_META: Record<BoardState, { label: string; tone: "red" | "amber" | "blue" | "green" | "grey"; rank: number }> = {
  BEHIND: { label: "Behind", tone: "red", rank: 0 },
  BLOCKED: { label: "Blocked", tone: "red", rank: 1 },
  NOT_STARTED: { label: "Not started", tone: "amber", rank: 2 },
  IN_PROGRESS: { label: "In progress", tone: "blue", rank: 3 },
  AWAITING: { label: "Awaiting approval", tone: "amber", rank: 4 },
  DONE: { label: "Completed", tone: "green", rank: 5 },
  NO_TASKS: { label: "No tasks", tone: "grey", rank: 6 },
  ON_LEAVE: { label: "On leave", tone: "grey", rank: 7 },
};

export const stateMeta = (s: string) => STATE_META[s as BoardState] ?? STATE_META.NO_TASKS;

/** "Not done" = has work for the day that is neither completed nor waiting for approval. */
export const isPending = (r: Pick<BoardRow, "state">) => ["BEHIND", "BLOCKED", "NOT_STARTED", "IN_PROGRESS"].includes(r.state);

export type BoardFilter = "all" | "pending" | "awaiting" | "done" | "none";
export function filterRows<T extends Pick<BoardRow, "state">>(rows: T[], f: string | undefined): T[] {
  switch (f) {
    case "pending":
      return rows.filter(isPending);
    case "awaiting":
      return rows.filter((r) => r.state === "AWAITING");
    case "done":
      return rows.filter((r) => r.state === "DONE");
    case "none":
      return rows.filter((r) => r.state === "NO_TASKS" || r.state === "ON_LEAVE");
    default:
      return rows;
  }
}

/** Most urgent first (behind → blocked → not started → …), then by name. */
export function sortBoard<T extends Pick<BoardRow, "state" | "full_name">>(rows: T[]): T[] {
  return [...rows].sort((a, b) => stateMeta(a.state).rank - stateMeta(b.state).rank || a.full_name.localeCompare(b.full_name));
}

export function summarize(rows: BoardRow[]) {
  const withWork = rows.filter((r) => r.total > 0);
  const tasks = rows.reduce((n, r) => n + r.total, 0);
  const done = rows.reduce((n, r) => n + r.done, 0);
  return {
    people: rows.length,
    withWork: withWork.length,
    allDone: rows.filter((r) => r.state === "DONE").length,
    pending: rows.filter(isPending).length,
    awaiting: rows.filter((r) => r.state === "AWAITING").length,
    noTasks: rows.filter((r) => r.state === "NO_TASKS").length,
    onLeave: rows.filter((r) => r.state === "ON_LEAVE").length,
    tasks,
    tasksDone: done,
    tasksAwaiting: rows.reduce((n, r) => n + r.awaiting, 0),
    percent: tasks ? Math.round((done / tasks) * 100) : 0,
  };
}

/** Hours as "1h 30m" (null → "—"). */
export function fmtHours(h: number | string | null | undefined): string {
  if (h === null || h === undefined || h === "") return "—";
  const mins = Math.round(Number(h) * 60);
  if (!Number.isFinite(mins) || mins <= 0) return "—";
  const hh = Math.floor(mins / 60);
  const mm = mins % 60;
  return hh ? (mm ? `${hh}h ${mm}m` : `${hh}h`) : `${mm}m`;
}

/** Time between two instants as "2h 05m" — e.g. started → submitted. */
export function fmtSpan(from: string | null | undefined, to: string | null | undefined): string | null {
  if (!from || !to) return null;
  const mins = Math.round((new Date(to).getTime() - new Date(from).getTime()) / 60000);
  if (!Number.isFinite(mins) || mins < 1) return null;
  const h = Math.floor(mins / 60);
  const m = mins % 60;
  return h ? `${h}h ${String(m).padStart(2, "0")}m` : `${m}m`;
}

export type ActivityRow = {
  happened_at: string;
  kind: string;
  from_status: string | null;
  to_status: string | null;
  note: string | null;
  task_id: string;
  title: string;
  actor_id: string | null;
  actor_name: string | null;
  assignee_id: string | null;
  assignee_name: string | null;
  quality: number | null;
  routine: boolean;
};

export type ActivityLine = { icon: string; text: string; tone: "green" | "red" | "amber" | "blue" | "grey" };

/**
 * Turns a task event into a readable line ("Priya approved Kevin's task “Edit reel” · quality 90").
 * Returns null for events that would only repeat another line (e.g. the status flip that review already explains).
 */
export function activityLine(r: ActivityRow, me?: string | null): ActivityLine | null {
  const who = (id: string | null, name: string | null) => (id && me && id === me ? "You" : name || "Someone");
  const actor = who(r.actor_id, r.actor_name);
  const assignee = who(r.assignee_id, r.assignee_name);
  const own = !!r.actor_id && r.actor_id === r.assignee_id;
  const t = `“${r.title}”`;
  const possessive = (n: string) => (n === "You" ? "your" : `${n}'s`);
  switch (r.kind) {
    case "created":
      if (!r.actor_id) return { icon: "🔁", text: `Daily task ${t} added for ${assignee}`, tone: "grey" };
      if (own || !r.assignee_id) return { icon: "＋", text: `${actor} added ${t}`, tone: "grey" };
      return { icon: "📌", text: `${actor} assigned ${t} to ${assignee === "You" ? "you" : assignee}`, tone: "blue" };
    case "review.approved": {
      const q = r.note?.match(/\[quality ([\d.]+)\]/)?.[1];
      return { icon: "✅", text: `${actor} approved ${possessive(assignee)} task ${t}${q ? ` · quality ${Number(q)}` : ""}`, tone: "green" };
    }
    case "review.rejected": {
      const note = r.note?.trim();
      return { icon: "↩", text: `${actor} sent ${t} back to ${assignee === "You" ? "you" : assignee}${note ? ` — ${note}` : ""}`, tone: "red" };
    }
    case "reassigned":
      return { icon: "🙋", text: `${assignee} took ${t}`, tone: "blue" };
    case "status": {
      if (r.to_status === "COMPLETED") return null; // review.approved explains it
      if (r.from_status === "REVIEW" && r.to_status === "IN_PROGRESS") return null; // review.rejected explains it
      const doer = r.actor_id ? actor : assignee;
      switch (r.to_status) {
        case "IN_PROGRESS":
          return { icon: "▶", text: r.from_status === "BLOCKED" ? `${doer} got unblocked on ${t}` : `${doer} started ${t}`, tone: "blue" };
        case "REVIEW":
          return { icon: "📤", text: `${doer} submitted ${t} for approval`, tone: "amber" };
        case "BLOCKED":
          return { icon: "⛔", text: `${doer} is blocked on ${t}`, tone: "red" };
        case "CANCELLED":
          return { icon: "✕", text: `${doer} cancelled ${t}`, tone: "grey" };
        case "TODO":
          return { icon: "•", text: `${doer} planned ${t}`, tone: "grey" };
        default:
          return null;
      }
    }
    default:
      return null;
  }
}

/** YYYY-MM-DD ± n days (dates only, no time-zone drift). */
export function addDays(date: string, n: number): string {
  const d = new Date(`${date}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + n);
  return d.toISOString().slice(0, 10);
}

export const WEEKDAYS = [
  { n: 1, short: "Mon" },
  { n: 2, short: "Tue" },
  { n: 3, short: "Wed" },
  { n: 4, short: "Thu" },
  { n: 5, short: "Fri" },
  { n: 6, short: "Sat" },
  { n: 7, short: "Sun" },
] as const;

/** "Mon–Sat", "Every day", "Mon, Wed, Fri". */
export function weekdaysLabel(days: number[]): string {
  const s = [...new Set(days)].filter((d) => d >= 1 && d <= 7).sort((a, b) => a - b);
  if (s.length === 7) return "Every day";
  if (!s.length) return "Never";
  const consecutive = s.every((d, i) => i === 0 || d === (s[i - 1] ?? 0) + 1);
  const name = (d: number | undefined) => WEEKDAYS[(d ?? 1) - 1]?.short ?? "";
  if (consecutive && s.length >= 3) return `${name(s[0])}–${name(s[s.length - 1])}`;
  return s.map(name).join(", ");
}
