import "server-only";
import type { supabaseServer } from "@/lib/supabase/server";
import { zonedInstant } from "@/lib/engines/time";
import { buildRoster, type RosterEvent, type RosterPerson, type RosterRow, type RosterShift } from "@/lib/engines/roster";

type SB = Awaited<ReturnType<typeof supabaseServer>>;
const one = <T,>(v: T | T[] | null | undefined): T | null => (Array.isArray(v) ? (v[0] ?? null) : (v ?? null));

/**
 * Everyone the signed-in person may see (row-level security decides: their team, or everyone for HR/admin),
 * minus themselves, with their attendance for `day`. Used by the dashboard cards and /attendance/today.
 */
export async function loadRoster(
  sb: SB,
  opts: { day: string; tz: string; me: string; team?: string | null; withWork?: boolean },
): Promise<RosterRow[]> {
  const { day, tz, me } = opts;
  const from = zonedInstant(day, "00:00", tz).toISOString();
  const to = zonedInstant(day, "23:59", tz);
  to.setUTCSeconds(59, 999);

  let peopleQ = sb
    .from("employees")
    .select(
      "id, full_name, designation, phone, status, department:departments(name), manager:employees!manager_id(full_name), shift:shifts(start_time, end_time, grace_minutes, weekly_offs)",
    )
    .neq("status", "EXITED")
    .neq("id", me)
    .order("full_name");
  if (opts.team) {
    const { data: members } = await sb.from("org_team_members").select("employee_id").eq("team_id", opts.team);
    peopleQ = peopleQ.in("id", (members ?? []).map((m) => m.employee_id as string).concat("00000000-0000-0000-0000-000000000000"));
  }
  const { data: emps } = await peopleQ;
  const ids = (emps ?? []).map((e) => e.id as string);
  if (!ids.length) return [];

  const [{ data: sched }, { data: events }, { data: leaves }, { data: hol }, upd, tasks] = await Promise.all([
    sb
      .from("schedule_assignments")
      .select("employee_id, shift:shifts(start_time, end_time, grace_minutes, weekly_offs)")
      .in("employee_id", ids)
      .lte("effective_from", day)
      .or(`effective_to.is.null,effective_to.gte.${day}`),
    sb
      .from("attendance_events")
      .select("employee_id, event_type, occurred_at, inside_geofence, flag")
      .in("employee_id", ids)
      .gte("occurred_at", from)
      .lte("occurred_at", to.toISOString())
      .order("occurred_at"),
    sb
      .from("leave_requests")
      .select("employee_id, start_date, end_date, half_day")
      .in("employee_id", ids)
      .eq("status", "APPROVED")
      .lte("start_date", day)
      .gte("end_date", day),
    sb.from("holidays").select("id").eq("holiday_date", day).limit(1),
    opts.withWork ? sb.from("daily_updates").select("employee_id").eq("work_date", day).in("employee_id", ids) : Promise.resolve({ data: null }),
    opts.withWork
      ? sb.from("tasks").select("assignee_id, status").eq("task_date", day).neq("status", "CANCELLED").in("assignee_id", ids)
      : Promise.resolve({ data: null }),
  ]);

  const dated = new Map((sched ?? []).map((s) => [s.employee_id as string, one(s.shift as RosterShift | RosterShift[])]));
  const people: RosterPerson[] = (emps ?? []).map((e) => ({
    id: e.id as string,
    full_name: e.full_name as string,
    designation: (e.designation as string | null) ?? null,
    department: one(e.department as { name: string } | { name: string }[] | null)?.name ?? null,
    manager: one(e.manager as { full_name: string } | { full_name: string }[] | null)?.full_name ?? null,
    phone: (e.phone as string | null) ?? null,
    shift: dated.get(e.id as string) ?? one(e.shift as RosterShift | RosterShift[]),
  }));
  const taskMap = new Map<string, { open: number; done: number }>();
  for (const t of (tasks.data ?? []) as { assignee_id: string; status: string }[]) {
    const c = taskMap.get(t.assignee_id) ?? { open: 0, done: 0 };
    if (t.status === "COMPLETED" || t.status === "REVIEW") c.done++;
    else c.open++;
    taskMap.set(t.assignee_id, c);
  }
  return buildRoster({
    day,
    now: new Date(),
    tz,
    people,
    events: (events ?? []) as RosterEvent[],
    leaves: (leaves ?? []) as { employee_id: string; start_date: string; end_date: string; half_day: boolean }[],
    holiday: (hol ?? []).length > 0,
    updates: upd.data ? new Set((upd.data as { employee_id: string }[]).map((u) => u.employee_id)) : undefined,
    tasks: tasks.data ? taskMap : undefined,
  });
}
