import Link from "next/link";
import clsx from "clsx";
import { LiveSync } from "@/components/live-sync";
import { requireContext, can, canAny } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";
import { Badge, Card, Empty, Field, Flash, PageHeader } from "@/components/ui";
import { fmtDate, fmtDateTime, fmtTime, localDate } from "@/lib/engines/time";
import { addDays, fmtHours } from "@/lib/engines/task-board";
import { reviewTask } from "../actions";
import { acknowledgeTask, assignTeamWork } from "../board/actions";

export const metadata = { title: "Team work" };

type Assignment = {
  id: string;
  title: string;
  description: string | null;
  priority: string;
  start_date: string;
  due_at: string;
  estimated_hours: number | null;
  team_id: string;
  team: { name: string; chat_channel_id: string | null } | null;
  creator: { full_name: string } | null;
};
type Copy = {
  id: string;
  assignment_id: string;
  assignee_id: string;
  status: string;
  acknowledged_at: string | null;
  submitted_at: string | null;
  reviewed_at: string | null;
  quality_score: number | null;
  actual_hours: number | null;
  review_note: string | null;
  assignee: { full_name: string } | null;
  reviewer: { full_name: string } | null;
};
type Report = { task_id: string; outcome: string; note: string | null; hours: number | null; created_at: string };

const OUTCOME: Record<string, { label: string; cls: string }> = {
  DONE: { label: "finished", cls: "text-volt" },
  WORKED: { label: "worked on it", cls: "text-signal" },
  BLOCKED: { label: "blocked", cls: "text-danger" },
  NOT_STARTED: { label: "not started", cls: "text-muted" },
};

export default async function TeamWork({ searchParams }: { searchParams: Promise<Record<string, string | undefined>> }) {
  const sp = await searchParams;
  const ctx = await requireContext();
  const sb = await supabaseServer();
  const today = localDate(new Date(), ctx.timezone);
  const dow = new Date(`${today}T00:00:00Z`).getUTCDay(); // 0 = Sunday
  const saturday = addDays(today, dow === 0 ? 6 : 6 - dow);
  const canAssign = can(ctx, "tasks.manage");
  const canReview = can(ctx, "tasks.review");
  const showOld = sp.all === "1";

  const { data: teams } = canAssign
    ? canAny(ctx, ["tasks.view_all", "people.manage"])
      ? await sb.from("org_teams").select("id, name").eq("is_active", true).order("name")
      : await sb.rpc("my_manageable_teams")
    : { data: [] as { id: string; name: string }[] };

  let q = sb
    .from("task_assignments")
    .select(
      "id, title, description, priority, start_date, due_at, estimated_hours, team_id, team:org_teams(name, chat_channel_id), creator:employees!created_by(full_name)",
    )
    .order("start_date", { ascending: false })
    .order("created_at", { ascending: false })
    .limit(60);
  if (!showOld) q = q.gte("due_at", new Date(Date.now() - 7 * 86400_000).toISOString());
  const { data: aData, error } = await q;
  const assignments = (aData ?? []) as unknown as Assignment[];
  const ids = assignments.map((a) => a.id);
  const { data: cData } = ids.length
    ? await sb
        .from("tasks")
        .select(
          "id, assignment_id, assignee_id, status, acknowledged_at, submitted_at, reviewed_at, quality_score, actual_hours, review_note, assignee:employees!assignee_id(full_name), reviewer:employees!reviewed_by(full_name)",
        )
        .in("assignment_id", ids)
        .neq("status", "CANCELLED")
    : { data: [] };
  const copies = (cData ?? []) as unknown as Copy[];
  const copyIds = copies.map((c) => c.id);
  const { data: rData } = copyIds.length
    ? await sb.from("daily_update_tasks").select("task_id, outcome, note, hours, created_at").in("task_id", copyIds).order("created_at", { ascending: false })
    : { data: [] };
  const reports = new Map<string, Report[]>();
  for (const r of (rData ?? []) as Report[]) reports.set(r.task_id, [...(reports.get(r.task_id) ?? []), r]);
  const back = showOld ? "/tasks/team?all=1" : "/tasks/team";
  const mineOpen = copies.filter((c) => c.assignee_id === ctx.employee_id && !c.acknowledged_at && !["COMPLETED", "REVIEW"].includes(c.status));

  return (
    <>
      <PageHeader eyebrow="Work" title="Team work">
        <Link className="btn-ghost" href="/tasks/board">
          Task board
        </Link>
        <Link className="btn-ghost" href="/daily-updates">
          My daily update
        </Link>
      </PageHeader>
      <LiveSync tables={["tasks"]} />
      <Flash sp={sp} />

      <ol className="mb-6 grid gap-2 text-sm sm:grid-cols-4">
        {[
          ["1", "Manager assigns work to a team", "Everyone is notified + it's posted in the team chat"],
          ["2", "Members acknowledge", "Shown in the team chat"],
          ["3", "Daily update every day", "A status for each task — finished ones go for approval"],
          ["4", "Manager approves", "Approval is posted in the team chat"],
        ].map(([n, h, d]) => (
          <li key={n} className="card flex gap-3 p-3">
            <span className="grid h-7 w-7 shrink-0 place-items-center rounded-full border border-volt/60 text-xs text-volt">{n}</span>
            <span>
              <b className="block">{h}</b>
              <span className="text-xs text-muted">{d}</span>
            </span>
          </li>
        ))}
      </ol>

      {mineOpen.length > 0 && (
        <p className="mb-6 rounded-lg border border-ember/50 bg-ember/10 px-4 py-3 text-sm">
          You have {mineOpen.length} task{mineOpen.length === 1 ? "" : "s"} to acknowledge below.
        </p>
      )}

      {canAssign && (teams?.length ?? 0) > 0 && (
        <details className="card mb-6 p-5" open={sp.new === "1" || assignments.length === 0}>
          <summary className="cursor-pointer eyebrow">Give work to a team</summary>
          <form action={assignTeamWork} className="mt-4 grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
            <input type="hidden" name="back" value={back} />
            <Field label="Team">
              <select name="team_id" required className="input" defaultValue="">
                <option value="" disabled>
                  Choose…
                </option>
                {(teams ?? []).map((t: { id: string; name: string }) => (
                  <option key={t.id} value={t.id}>
                    {t.name}
                  </option>
                ))}
              </select>
            </Field>
            <Field label="Task" className="sm:col-span-1 lg:col-span-3">
              <input name="title" required minLength={2} maxLength={300} className="input" placeholder="e.g. ANS Capital website — all pages live" />
            </Field>
            <Field label="Details" className="sm:col-span-2 lg:col-span-4">
              <textarea name="description" rows={3} maxLength={5000} className="input" placeholder="What's expected by the due date, links, who does what…" />
            </Field>
            <Field label="Starts">
              <input type="date" name="start" defaultValue={today} min={addDays(today, -7)} className="input" required />
            </Field>
            <Field label="Due date (this week by default)">
              <input type="date" name="due_date" defaultValue={saturday} min={addDays(today, -7)} className="input" required />
            </Field>
            <Field label="Due time">
              <input type="time" name="due_time" defaultValue="18:00" className="input" />
            </Field>
            <Field label="Priority">
              <select name="priority" defaultValue="MEDIUM" className="input">
                <option value="LOW">Low</option>
                <option value="MEDIUM">Medium</option>
                <option value="HIGH">High</option>
                <option value="URGENT">Urgent</option>
              </select>
            </Field>
            <Field label="Estimated hours (each)">
              <input type="number" name="estimated_hours" min="0" max="200" step="0.5" className="input" placeholder="e.g. 12" />
            </Field>
            <div className="flex items-end sm:col-span-2 lg:col-span-3">
              <p className="text-xs text-muted">
                Each member gets their own copy and a notification; the team chat gets a message with the task. For one day only, set the
                due date to the start date.
              </p>
            </div>
            <div className="flex items-end">
              <button className="btn-primary w-full">Assign to team</button>
            </div>
          </form>
        </details>
      )}

      {error ? (
        <Empty title="Team work couldn't load" hint="Run the latest catch_up.sql on Supabase (migration 0048), then refresh." />
      ) : assignments.length === 0 ? (
        <Empty title="No team work this week" hint={canAssign ? "Use “Give work to a team” above." : "Your manager hasn't assigned team work yet."} />
      ) : (
        <div className="space-y-4">
          {assignments.map((a) => {
            const rows = copies.filter((c) => c.assignment_id === a.id).sort((x, y) => (x.assignee?.full_name ?? "").localeCompare(y.assignee?.full_name ?? ""));
            const acked = rows.filter((c) => c.acknowledged_at || ["REVIEW", "COMPLETED"].includes(c.status)).length;
            const approved = rows.filter((c) => c.status === "COMPLETED").length;
            const waiting = rows.filter((c) => c.status === "REVIEW").length;
            const overdue = new Date(a.due_at) < new Date() && approved < rows.length;
            const week = a.start_date !== localDate(a.due_at, ctx.timezone);
            return (
              <Card
                key={a.id}
                title={a.title}
                hint={`${a.team?.name ?? "Team"} · ${week ? `${fmtDate(a.start_date)} → ` : ""}due ${fmtDateTime(a.due_at, ctx.timezone)}${a.creator?.full_name ? ` · by ${a.creator.full_name}` : ""}`}
                action={
                  a.team?.chat_channel_id ? (
                    <Link href={`/chat/${a.team.chat_channel_id}`} className="btn-ghost py-1 text-xs">
                      Team chat →
                    </Link>
                  ) : undefined
                }
              >
                {a.description && <p className="mb-3 whitespace-pre-wrap text-sm text-muted">{a.description}</p>}
                <div className="mb-3 flex flex-wrap gap-2 text-xs">
                  <span className={clsx("chip", acked === rows.length ? "border-volt/50 text-volt" : "border-ember/50 text-ember")}>
                    {acked}/{rows.length} acknowledged
                  </span>
                  {waiting > 0 && <span className="chip border-ember/50 text-ember">{waiting} awaiting approval</span>}
                  <span className={clsx("chip", approved === rows.length ? "border-volt/50 text-volt" : "border-line text-muted")}>
                    {approved}/{rows.length} approved
                  </span>
                  {overdue && <span className="chip border-danger/50 text-danger">Past due</span>}
                  {(a.priority === "HIGH" || a.priority === "URGENT") && <Badge tone="red">{a.priority}</Badge>}
                </div>
                <ul className="divide-y divide-line rounded-lg border border-line">
                  {rows.map((c) => {
                    const last = reports.get(c.id)?.[0];
                    const mine = c.assignee_id === ctx.employee_id;
                    const ackd = c.acknowledged_at || ["REVIEW", "COMPLETED"].includes(c.status);
                    return (
                      <li key={c.id} className={clsx("p-3", mine && "bg-panel")}>
                        <div className="flex flex-col gap-2 sm:flex-row sm:items-center sm:justify-between">
                          <div className="min-w-0">
                            <p className="font-medium">
                              {c.status === "COMPLETED" && <span className="text-volt">✓ </span>}
                              {c.assignee?.full_name ?? "—"}
                              {mine && <span className="text-muted"> (you)</span>}
                            </p>
                            <p className="text-xs text-muted">
                              {ackd ? (
                                <span className="text-volt">👍 acknowledged{c.acknowledged_at ? ` ${fmtDateTime(c.acknowledged_at, ctx.timezone)}` : ""}</span>
                              ) : (
                                <span className="text-ember">not acknowledged yet</span>
                              )}
                              {last && (
                                <>
                                  {" · last update: "}
                                  <span className={OUTCOME[last.outcome]?.cls}>{OUTCOME[last.outcome]?.label}</span>
                                  {` ${fmtDateTime(last.created_at, ctx.timezone)}`}
                                  {last.note ? ` — ${last.note}` : ""}
                                </>
                              )}
                              {!last && ackd && !["COMPLETED", "REVIEW"].includes(c.status) && " · no daily update on it yet"}
                              {c.actual_hours != null && ` · ${fmtHours(c.actual_hours)} logged`}
                            </p>
                            {c.status === "COMPLETED" && (
                              <p className="text-xs text-volt">
                                Approved{c.reviewer?.full_name ? ` by ${c.reviewer.full_name}` : ""}
                                {c.reviewed_at ? ` · ${fmtTime(c.reviewed_at, ctx.timezone)}` : ""}
                                {c.quality_score != null ? ` · quality ${Math.round(Number(c.quality_score))}` : ""}
                              </p>
                            )}
                            {c.review_note && c.status === "IN_PROGRESS" && <p className="text-xs text-danger">↩ {c.review_note}</p>}
                          </div>
                          <div className="flex flex-wrap items-center gap-2">
                            <Badge>{c.status === "REVIEW" ? "AWAITING APPROVAL" : c.status}</Badge>
                            {mine && !ackd && (
                              <form action={acknowledgeTask}>
                                <input type="hidden" name="id" value={c.id} />
                                <input type="hidden" name="back" value={back} />
                                <button className="btn-primary py-1 text-xs">👍 Acknowledge</button>
                              </form>
                            )}
                            {mine && ackd && !["REVIEW", "COMPLETED"].includes(c.status) && (
                              <Link href="/daily-updates" className="btn-ghost py-1 text-xs">
                                Report in daily update
                              </Link>
                            )}
                          </div>
                        </div>
                        {canReview && !mine && c.status === "REVIEW" && (
                          <form action={reviewTask} className="mt-2 flex flex-wrap items-center gap-2">
                            <input type="hidden" name="id" value={c.id} />
                            <input type="hidden" name="back" value={back} />
                            <select name="quality" defaultValue="80" className="input w-auto py-1 text-xs" aria-label="Quality">
                              {[100, 90, 80, 70, 60, 50].map((q) => (
                                <option key={q} value={q}>
                                  Quality {q}
                                </option>
                              ))}
                            </select>
                            <input name="note" maxLength={500} placeholder="Note (optional)" className="input w-48 py-1 text-xs" />
                            <button name="decision" value="approve" className="btn-primary py-1 text-xs">
                              ✓ Approve
                            </button>
                            <button name="decision" value="reject" className="btn-ghost py-1 text-xs">
                              ↩ Send back
                            </button>
                          </form>
                        )}
                      </li>
                    );
                  })}
                </ul>
              </Card>
            );
          })}
          {!showOld && (
            <Link href="/tasks/team?all=1" className="btn-ghost inline-flex">
              Show older team work
            </Link>
          )}
        </div>
      )}
    </>
  );
}
