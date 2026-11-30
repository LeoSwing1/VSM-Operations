import Link from "next/link";
import { requireContext, canAny } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";
import { Card, Empty, Flash, PageHeader } from "@/components/ui";
import { fmtDate, localDate } from "@/lib/engines/time";
import { commentUpdate, submitUpdate } from "./actions";
import { DailyUpdateForm } from "./update-form";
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
        "id, work_date, completed, in_progress, blockers, tomorrow, minutes_spent, manager_comment, employee:employees!daily_updates_employee_id_fkey(full_name)",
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
