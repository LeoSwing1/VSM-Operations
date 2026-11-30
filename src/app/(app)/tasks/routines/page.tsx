import Link from "next/link";
import { requirePerm, can } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";
import { Badge, Card, Empty, Flash, PageHeader, TableWrap } from "@/components/ui";
import { fmtDate, localDate } from "@/lib/engines/time";
import { fmtHours, weekdaysLabel } from "@/lib/engines/task-board";
import { deleteRoutine, runRoutineToday, setRoutineActive } from "../board/actions";

export const metadata = { title: "Daily routines" };

type Routine = {
  id: string;
  title: string;
  description: string | null;
  priority: string;
  estimated_hours: number | null;
  due_time: string;
  weekdays: number[];
  start_date: string;
  end_date: string | null;
  active: boolean;
  created_by: string | null;
  assignee: { full_name: string } | null;
  team: { name: string } | null;
  owner: { full_name: string } | null;
};

export default async function Routines({ searchParams }: { searchParams: Promise<Record<string, string | undefined>> }) {
  const sp = await searchParams;
  const ctx = await requirePerm("tasks.manage");
  const sb = await supabaseServer();
  const today = localDate(new Date(), ctx.timezone);
  const { data, error } = await sb
    .from("task_recurring")
    .select(
      "id, title, description, priority, estimated_hours, due_time, weekdays, start_date, end_date, active, created_by, assignee:employees!assignee_id(full_name), team:org_teams(name), owner:employees!created_by(full_name)",
    )
    .order("active", { ascending: false })
    .order("title");
  const routines = (data ?? []) as unknown as Routine[];
  const admin = can(ctx, "tasks.view_all");

  return (
    <>
      <PageHeader eyebrow="Work · Daily" title="Daily routines">
        <Link className="btn-primary" href="/tasks/board?assign=1">
          New routine / task
        </Link>
        <Link className="btn-ghost" href="/tasks/board">
          Task board
        </Link>
      </PageHeader>
      <Flash sp={sp} />
      <p className="mb-6 max-w-3xl text-sm text-muted">
        A routine is a task that repeats. Every chosen weekday at 7 AM the system gives each person their copy and sends one
        &ldquo;Your daily tasks&rdquo; notification. Nobody gets one on a holiday or on approved leave. At 6:30 PM people
        with open work get a reminder, their managers get the list of who is pending, and the day summary goes to Slack or
        Teams if those are connected (Settings → Integrations → Channels → &ldquo;Daily task summary&rdquo;).
      </p>
      {error ? (
        <Empty title="Routines couldn't load" hint="Run the latest catch_up.sql on Supabase (migration 0047), then refresh." />
      ) : routines.length === 0 ? (
        <Empty title="No daily routines yet" hint="Open the task board → Assign tasks → tick “Repeat”.">
          <Link className="btn-primary mt-4 inline-flex" href="/tasks/board?assign=1">
            Create the first one
          </Link>
        </Empty>
      ) : (
        <Card>
          <TableWrap>
            <table className="table">
              <thead>
                <tr>
                  <th>Task</th>
                  <th>For</th>
                  <th>Repeats</th>
                  <th>Due</th>
                  <th>Status</th>
                  <th className="text-right">Actions</th>
                </tr>
              </thead>
              <tbody>
                {routines.map((r) => {
                  const mine = r.created_by === ctx.employee_id || admin;
                  return (
                    <tr key={r.id} className={r.active ? undefined : "opacity-60"}>
                      <td>
                        <p className="font-medium">{r.title}</p>
                        <p className="text-xs text-muted">
                          {[r.priority !== "MEDIUM" && r.priority.toLowerCase(), r.estimated_hours != null && `est. ${fmtHours(r.estimated_hours)}`, r.owner?.full_name && `set by ${r.owner.full_name}`]
                            .filter(Boolean)
                            .join(" · ")}
                        </p>
                      </td>
                      <td>{r.team ? `Everyone in ${r.team.name}` : (r.assignee?.full_name ?? "—")}</td>
                      <td>
                        {weekdaysLabel(r.weekdays)}
                        <p className="text-xs text-muted">
                          {r.start_date > today ? `from ${fmtDate(r.start_date)}` : `since ${fmtDate(r.start_date)}`}
                          {r.end_date ? ` · until ${fmtDate(r.end_date)}` : ""}
                        </p>
                      </td>
                      <td className="tabular-nums">{r.due_time.slice(0, 5)}</td>
                      <td>
                        <Badge tone={r.active ? "green" : "grey"}>{r.active ? "Active" : "Paused"}</Badge>
                      </td>
                      <td>
                        {mine ? (
                          <div className="flex flex-wrap justify-end gap-1">
                            {r.active && (
                              <form action={runRoutineToday}>
                                <input type="hidden" name="id" value={r.id} />
                                <button className="btn-ghost py-1 text-xs">Add today&apos;s</button>
                              </form>
                            )}
                            <form action={setRoutineActive}>
                              <input type="hidden" name="id" value={r.id} />
                              <input type="hidden" name="active" value={r.active ? "0" : "1"} />
                              <button className="btn-ghost py-1 text-xs">{r.active ? "Pause" : "Resume"}</button>
                            </form>
                            <form action={deleteRoutine}>
                              <input type="hidden" name="id" value={r.id} />
                              <button className="btn-ghost py-1 text-xs text-danger">Delete</button>
                            </form>
                          </div>
                        ) : (
                          <span className="block text-right text-xs text-muted">Set by someone else</span>
                        )}
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </TableWrap>
        </Card>
      )}
    </>
  );
}
