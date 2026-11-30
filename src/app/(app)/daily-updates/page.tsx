import Link from "next/link";
import { requireContext, canAny } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";
import { Card, Empty, Flash, PageHeader } from "@/components/ui";
import { fmtDate, fmtDateTime, localDate } from "@/lib/engines/time";
import { commentUpdate, submitUpdate } from "./actions";
import { DailyUpdateForm, type TaskReport, type UpdateTask } from "./update-form";
import { summariseDayEvents } from "@/lib/engines/attendance";

export const metadata = { title: "Daily updates" };

export default async function DailyUpdates({ searchParams }: { searchParams: Promise<Record<string, string | undefined>> }) {
  const sp = await searchParams;
  const ctx = await requireContext();
  const sb = await supabaseServer();
  const today = localDate(new Date(), ctx.timezone);
  const team = canAny(ctx, ["people.view_all", "people.view_team"]);
  const view = team && sp.view === "team" ? "team" : "mine";

  if (view === "team") {
    const since = new Date(Date.now() - 7 * 86400_000).toISOString().slice(0, 10);
    const { data } = await sb
      .from("daily_updates")
      .select(
        "id, work_date, completed, in_progress, blockers, tomorrow, minutes_spent, manager_comment, employee:employees!daily_updates_employee_id_fkey(full_name), tasks:daily_update_tasks(outcome, note, hours, task:tasks(title, status))",
      )
      .neq("employee_id", ctx.employee_id)
      .gte("work_date", since)
      .order("work_date", { ascending: false });
    return (
      <>
        <PageHeader eyebrow="Work" title="Team updates">
          <Link href="/daily-updates" className="btn-ghost">
            My update
          </Link>
        </PageHeader>
        <Flash sp={sp} />
        {!data?.length ? (
          <Empty title="No team updates in the last 7 days" />
        ) : (
          <div className="grid gap-4 lg:grid-cols-2">
            {data.map((u: any) => (
              <Card key={u.id} title={`${u.employee?.full_name} · ${fmtDate(u.work_date)}`}>
                <p className="whitespace-pre-wrap text-sm">{u.completed}</p>
                {u.in_progress && <p className="mt-2 text-sm text-muted">In progress: {u.in_progress}</p>}
                {u.blockers && <p className="mt-2 text-sm text-ember">Blockers: {u.blockers}</p>}
                {u.tomorrow && <p className="mt-2 text-sm text-muted">Tomorrow: {u.tomorrow}</p>}
                {u.tasks?.length > 0 && (
                  <ul className="mt-3 space-y-1 border-t border-line pt-3 text-sm">
                    {u.tasks.map((r: any, i: number) => (
                      <li key={i} className="flex gap-2">
                        <span className={r.outcome === "DONE" ? "text-volt" : r.outcome === "BLOCKED" ? "text-danger" : "text-muted"}>
                          {r.outcome === "DONE" ? "✓" : r.outcome === "BLOCKED" ? "⛔" : r.outcome === "WORKED" ? "▶" : "○"}
                        </span>
                        <span className="min-w-0">
                          {r.task?.title ?? "Task"}
                          <span className="text-muted">
                            {" — "}
                            {{ DONE: "finished", WORKED: "worked on it", BLOCKED: "blocked", NOT_STARTED: "not started" }[r.outcome as string]}
                            {r.hours != null ? ` · ${r.hours} h` : ""}
                            {r.note ? ` · ${r.note}` : ""}
                          </span>
                        </span>
                      </li>
                    ))}
                  </ul>
                )}
                {u.manager_comment ? (
                  <p className="mt-3 border-t border-line pt-3 text-xs text-volt">Your feedback: {u.manager_comment}</p>
                ) : (
                  <form action={commentUpdate} className="mt-3 flex gap-2 border-t border-line pt-3">
                    <input type="hidden" name="id" value={u.id} />
                    <input name="comment" className="input" placeholder="Feedback or clarification request" required />
                    <button className="btn-ghost">Send</button>
                  </form>
                )}
              </Card>
            ))}
          </div>
        )}
      </>
    );
  }

  // Which day is being written: ?date= (today or the last 7 days), else today.
  const shift = (iso: string, d: number) => {
    const x = new Date(iso + "T00:00:00Z");
    x.setUTCDate(x.getUTCDate() + d);
    return x.toISOString().slice(0, 10);
  };
  const earliest = shift(today, -7);
  const date = sp.date && /^\d{4}-\d{2}-\d{2}$/.test(sp.date) && sp.date <= today && sp.date >= earliest ? sp.date : today;
  // That day's attendance, to suggest the hours.
  const dayStart = new Date(`${date}T00:00:00+05:30`).toISOString();
  const dayEnd = new Date(new Date(`${date}T00:00:00+05:30`).getTime() + 86_400_000).toISOString();
  const [{ data: mine }, { data: punches }, { data: myTasks }] = await Promise.all([
    sb.from("daily_updates").select("*").eq("employee_id", ctx.employee_id).order("work_date", { ascending: false }).limit(30),
    sb
      .from("attendance_events")
      .select("event_type, occurred_at")
      .eq("employee_id", ctx.employee_id)
      .gte("occurred_at", dayStart)
      .lt("occurred_at", dayEnd),
    // That day's (and the next day's) tasks from the task board, to pre-fill a new update.
    sb
      .from("tasks")
      .select("title, status, task_date")
      .eq("assignee_id", ctx.employee_id)
      .in("task_date", [date, shift(date, 1)])
      .neq("status", "CANCELLED")
      .order("deadline"),
  ]);
  const [{ data: openTasks }, { data: policy }] = await Promise.all([
    sb.rpc("my_update_tasks", { p_day: date }),
    sb.from("task_policy").select("require_update_to_clock_out, require_task_status").maybeSingle(),
  ]);
  const existing = mine?.find((u) => u.work_date === date);
  const { data: reported } = existing
    ? await sb.from("daily_update_tasks").select("task_id, outcome, note, hours").eq("update_id", existing.id)
    : { data: [] };
  const updateTasks: UpdateTask[] = ((openTasks ?? []) as {
    id: string;
    title: string;
    status: string;
    deadline: string | null;
    task_date: string | null;
    work_start: string | null;
    team_name: string | null;
    assigned_by_name: string | null;
    acknowledged_at: string | null;
  }[]).map((k) => ({
    id: k.id,
    title: k.title,
    status: k.status,
    deadline: k.deadline,
    dueLabel: k.deadline ? fmtDateTime(k.deadline, ctx.timezone) : null,
    team: k.team_name,
    week: !!k.work_start,
    acknowledged: !!k.acknowledged_at,
    assignedBy: k.assigned_by_name,
    carried: !!k.task_date && k.task_date < date && !k.work_start,
  }));
  const reports: Record<string, TaskReport> = Object.fromEntries(
    (reported ?? []).map((r) => [r.task_id, { outcome: r.outcome, note: r.note ?? "", hours: r.hours == null ? "" : String(r.hours) }]),
  );
  const bullets = (rows: { title: string }[]) => rows.map((r) => `• ${r.title}`).join("\n");
  const tasksOf = (d: string, statuses: string[]) => (myTasks ?? []).filter((r) => r.task_date === d && statuses.includes(r.status));
  const fromTasks = {
    completed: bullets(tasksOf(date, ["COMPLETED", "REVIEW"])),
    in_progress: bullets(tasksOf(date, ["IN_PROGRESS", "BLOCKED", "TODO", "BACKLOG"])),
    tomorrow: bullets(tasksOf(shift(date, 1), ["TODO", "BACKLOG", "IN_PROGRESS", "BLOCKED"])),
  };
  const worked = punches?.length
    ? summariseDayEvents(punches as never, date === today ? new Date().toISOString() : undefined).workedMinutes
    : 0;
  const hoursFromAttendance = worked > 0 ? String(Math.round((worked / 60) * 4) / 4) : null;
  const t = mine?.find((u) => u.work_date === date);
  return (
    <>
      <PageHeader eyebrow="Work" title="Daily update">
        {team && (
          <Link href="/daily-updates?view=team" className="btn-ghost">
            Team updates
          </Link>
        )}
      </PageHeader>
      <Flash sp={sp} />
      {(policy?.require_update_to_clock_out ?? true) && date === today && !t && (
        <p className="mb-4 rounded-lg border border-ember/50 bg-ember/10 px-4 py-3 text-sm">
          Clocking in only shows you were here — your daily update shows the work. Submit it before you clock out; clock-out is
          locked until it&apos;s in.
        </p>
      )}
      <Card title={date === today ? `Today · ${fmtDate(today)}` : fmtDate(date)}>
        {t?.reviewed_by ? (
          <div className="space-y-3 text-sm">
            <p className="text-muted">This update has been reviewed by your manager and is locked.</p>
            <p className="whitespace-pre-wrap">{t.completed}</p>
            {t.manager_comment && <p className="text-xs text-volt">Manager: {t.manager_comment}</p>}
            <Link href="/daily-updates" className="btn-ghost inline-flex">
              Back to today
            </Link>
          </div>
        ) : (
          <DailyUpdateForm
            key={date}
            action={submitUpdate}
            date={date}
            minDate={earliest}
            maxDate={today}
            exists={!!t}
            hoursFromAttendance={hoursFromAttendance}
            tasks={updateTasks}
            reports={reports}
            required={policy?.require_task_status ?? true}
            initial={{
              completed: t ? (t.completed ?? "") : fromTasks.completed,
              in_progress: t ? (t.in_progress ?? "") : fromTasks.in_progress,
              blockers: t?.blockers ?? "",
              tomorrow: t ? (t.tomorrow ?? "") : fromTasks.tomorrow,
              hours: t?.minutes_spent ? String(t.minutes_spent / 60) : "",
            }}
          />
        )}
      </Card>
      <h2 className="eyebrow mb-3 mt-8">History</h2>
      {!(mine ?? []).filter((u) => u.work_date !== date).length ? (
        <Empty title="No previous updates" />
      ) : (
        <div className="space-y-3">
          {mine!
            .filter((u) => u.work_date !== date)
            .map((u) => (
              <Card key={u.id} title={fmtDate(u.work_date)}>
                {u.work_date >= earliest && !u.reviewed_by && (
                  <Link href={`/daily-updates?date=${u.work_date}`} className="float-right text-xs text-volt hover:underline">
                    Edit
                  </Link>
                )}
                <p className="whitespace-pre-wrap text-sm">{u.completed}</p>
                {u.manager_comment && <p className="mt-2 text-xs text-volt">Manager: {u.manager_comment}</p>}
              </Card>
            ))}
        </div>
      )}
    </>
  );
}
