import Link from "next/link";
import clsx from "clsx";
import { LiveSync } from "@/components/live-sync";
import { requireContext, can, canAny } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";
import { Badge, Card, Empty, Field, Flash, PageHeader, Stat } from "@/components/ui";
import { fmtDate, fmtTime, localDate } from "@/lib/engines/time";
import {
  activityLine,
  addDays,
  filterRows,
  fmtHours,
  fmtSpan,
  isPending,
  sortBoard,
  stateMeta,
  summarize,
  WEEKDAYS,
  type ActivityRow,
  type BoardRow,
} from "@/lib/engines/task-board";
import { moveTask, reviewTask } from "../actions";
import { assignForDay } from "./actions";

export const metadata = { title: "Task board" };

const FILTERS = [
  ["all", "Everyone"],
  ["pending", "Not done"],
  ["awaiting", "Awaiting approval"],
  ["done", "Completed"],
  ["none", "No tasks"],
] as const;

const TASK_TONE: Record<string, string> = {
  COMPLETED: "border-volt/50 bg-volt/10",
  REVIEW: "border-ember/40",
  BLOCKED: "border-danger/50 bg-danger/5",
  IN_PROGRESS: "border-signal/40",
};

type DayTask = {
  id: string;
  title: string;
  description: string | null;
  status: string;
  priority: string;
  deadline: string | null;
  task_date: string;
  work_start: string | null;
  acknowledged_at: string | null;
  started_at: string | null;
  submitted_at: string | null;
  reviewed_at: string | null;
  quality_score: number | null;
  review_note: string | null;
  estimated_hours: number | null;
  actual_hours: number | null;
  assignee_id: string;
  recurring_id: string | null;
  reviewer: { full_name: string } | null;
  assigner: { full_name: string } | null;
};

export default async function TaskBoard({ searchParams }: { searchParams: Promise<Record<string, string | undefined>> }) {
  const sp = await searchParams;
  const ctx = await requireContext();
  const sb = await supabaseServer();
  const today = localDate(new Date(), ctx.timezone);
  const day = sp.date && /^\d{4}-\d{2}-\d{2}$/.test(sp.date) ? sp.date : today;
  const team = sp.team && /^[0-9a-f-]{36}$/i.test(sp.team) ? sp.team : null;
  const filter = FILTERS.some(([k]) => k === sp.filter) ? sp.filter! : "all";
  const isManager = canAny(ctx, ["tasks.view_all", "tasks.view_team"]);
  const canAssign = can(ctx, "tasks.manage");
  const canReview = can(ctx, "tasks.review");

  const [{ data: boardData, error: boardError }, { data: actData }, { data: teams }] = await Promise.all([
    sb.rpc("task_board", { p_day: day, p_team: team }),
    sb.rpc("task_activity", { p_day: day, p_limit: 80 }),
    isManager ? sb.from("org_teams").select("id, name").eq("is_active", true).order("name") : Promise.resolve({ data: [] }),
  ]);
  const rows = sortBoard((boardData ?? []) as BoardRow[]);
  const ids = rows.map((r) => r.employee_id);
  const shown = filterRows(rows, filter);
  const s = summarize(rows);

  const taskCols =
    "id, title, description, status, priority, deadline, task_date, work_start, acknowledged_at, started_at, submitted_at, reviewed_at, quality_score, review_note, estimated_hours, actual_hours, assignee_id, recurring_id, reviewer:employees!reviewed_by(full_name), assigner:employees!assigned_by(full_name)";
  const { data: updates } = ids.length
    ? await sb.from("daily_updates").select("employee_id, completed, blockers, minutes_spent").eq("work_date", day).in("employee_id", ids)
    : { data: [] };
  const updateOf = new Map((updates ?? []).map((u) => [u.employee_id as string, u]));
  const [{ data: dayTasks }, { data: carried }] = ids.length
    ? await Promise.all([
        sb
          .from("tasks")
          .select(taskCols)
          .or(`task_date.eq.${day},and(work_start.lte.${day},task_date.gte.${day})`)
          .neq("status", "CANCELLED")
          .in("assignee_id", ids)
          .order("deadline"),
        day === today
          ? sb
              .from("tasks")
              .select(taskCols)
              .lt("task_date", day)
              .gte("task_date", addDays(day, -30))
              .in("assignee_id", ids)
              .not("status", "in", "(COMPLETED,CANCELLED,REVIEW)")
              .order("task_date")
          : Promise.resolve({ data: [] }),
      ])
    : [{ data: [] }, { data: [] }];
  const byPerson = new Map<string, DayTask[]>();
  for (const t of [...((dayTasks ?? []) as unknown as DayTask[]), ...((carried ?? []) as unknown as DayTask[])]) {
    byPerson.set(t.assignee_id, [...(byPerson.get(t.assignee_id) ?? []), t]);
  }
  const feed = ((actData ?? []) as ActivityRow[])
    .map((a) => ({ a, line: activityLine(a, ctx.employee_id) }))
    .filter((x) => x.line);

  const qs = (patch: Record<string, string | null>) => {
    const q = new URLSearchParams();
    const next = { date: day === today ? null : day, team, filter: filter === "all" ? null : filter, ...patch };
    for (const [k, v] of Object.entries(next)) if (v) q.set(k, v);
    const out = q.toString();
    return `/tasks/board${out ? `?${out}` : ""}`;
  };
  const back = qs({});
  const isPast = day < today;

  return (
    <>
      <PageHeader eyebrow="Work · Daily" title="Task board">
        <Link className="btn-ghost" href="/tasks">
          All tasks
        </Link>
        {canAssign && (
          <Link className="btn-ghost" href="/tasks/routines">
            Daily routines
          </Link>
        )}
      </PageHeader>
      <LiveSync tables={["tasks"]} />
      <Flash sp={sp} />

      {/* Day + team + filter */}
      <div className="mb-6 flex flex-col gap-3 lg:flex-row lg:items-center lg:justify-between">
        <div className="flex flex-wrap items-center gap-2">
          <form action="/tasks/board" className="flex flex-wrap items-center gap-2">
            <Link className="btn-ghost px-3" href={qs({ date: addDays(day, -1) })} aria-label="Previous day">
              ‹
            </Link>
            {team && <input type="hidden" name="team" value={team} />}
            {filter !== "all" && <input type="hidden" name="filter" value={filter} />}
            <input type="date" name="date" defaultValue={day} className="input w-auto py-1.5" aria-label="Day" />
            {isManager && (teams?.length ?? 0) > 0 && (
              <select name="team" defaultValue={team ?? ""} className="input w-auto py-1.5" aria-label="Team">
                <option value="">All my people</option>
                {(teams ?? []).map((t) => (
                  <option key={t.id} value={t.id}>
                    {t.name}
                  </option>
                ))}
              </select>
            )}
            <Link className="btn-ghost px-3" href={qs({ date: addDays(day, 1) })} aria-label="Next day">
              ›
            </Link>
            <button className="btn-ghost py-1.5">Show</button>
          </form>
          {day !== today && (
            <Link className="btn-ghost" href={qs({ date: null })}>
              Today
            </Link>
          )}
          <span className="text-sm text-muted">
            {fmtDate(day)}
            {day === today ? " · today" : isPast ? " · past day" : " · upcoming"}
          </span>
        </div>
        {isManager && (
          <nav className="flex flex-wrap gap-1" aria-label="Filter people">
            {FILTERS.map(([k, l]) => (
              <Link key={k} href={qs({ filter: k === "all" ? null : k })} className={clsx("chip", filter === k ? "border-ink text-ink" : "border-line text-muted")}>
                {l}
                {k === "pending" && s.pending ? ` · ${s.pending}` : ""}
                {k === "awaiting" && s.awaiting ? ` · ${s.awaiting}` : ""}
              </Link>
            ))}
          </nav>
        )}
      </div>

      {isManager && (
        <div className="mb-6 grid grid-cols-2 gap-3 md:grid-cols-5">
          <Stat label="Tasks done" value={`${s.tasksDone}/${s.tasks}`} hint={s.tasks ? `${s.percent}% approved` : "No tasks this day"} tone="volt" />
          <Stat label="All done" value={s.allDone} hint={`of ${s.withWork} with work`} tone="volt" href={qs({ filter: "done" })} />
          <Stat label="Not done" value={s.pending} hint={isPast ? "left work open" : "still working / not started"} tone={s.pending ? "danger" : undefined} href={qs({ filter: "pending" })} />
          <Stat label="To approve" value={s.tasksAwaiting} hint={`${s.awaiting} ${s.awaiting === 1 ? "person" : "people"} waiting`} tone={s.tasksAwaiting ? "ember" : undefined} href={qs({ filter: "awaiting" })} />
          <Stat label="No tasks" value={s.noTasks} hint={s.onLeave ? `${s.onLeave} on leave` : "nothing assigned"} href={qs({ filter: "none" })} />
        </div>
      )}

      {canAssign && (
        <details className="card mb-6 p-5" open={sp.assign === "1"}>
          <summary className="cursor-pointer eyebrow">Assign tasks for {day === today ? "today" : fmtDate(day)}</summary>
          <form action={assignForDay} className="mt-4 grid gap-4 lg:grid-cols-3">
            <input type="hidden" name="back" value={back} />
            <input type="hidden" name="date" value={day} />
            <div className="grid gap-3 lg:col-span-2 sm:grid-cols-2">
              <Field label="Task" className="sm:col-span-2">
                <input name="title" required minLength={2} maxLength={300} className="input" placeholder="e.g. Edit 2 reels for Dough & Pan" />
              </Field>
              <Field label="Details (optional)" className="sm:col-span-2">
                <textarea name="description" rows={2} maxLength={5000} className="input" placeholder="Brief, links, expected output…" />
              </Field>
              <Field label="Due by">
                <input type="time" name="due" defaultValue="18:00" className="input" />
              </Field>
              <Field label="Priority">
                <select name="priority" defaultValue="MEDIUM" className="input">
                  <option value="LOW">Low</option>
                  <option value="MEDIUM">Medium</option>
                  <option value="HIGH">High</option>
                  <option value="URGENT">Urgent</option>
                </select>
              </Field>
              <Field label="Estimated hours">
                <input type="number" name="estimated_hours" min="0" max="24" step="0.25" className="input" placeholder="e.g. 2" />
              </Field>
              <div className="sm:col-span-2 rounded-lg border border-line p-3">
                <label className="flex items-center gap-2 text-sm">
                  <input type="checkbox" name="repeat" /> Repeat — make this a daily routine
                </label>
                <div className="mt-2 flex flex-wrap gap-3 text-sm text-muted">
                  {WEEKDAYS.map((w) => (
                    <label key={w.n} className="flex items-center gap-1">
                      <input type="checkbox" name="weekdays" value={w.n} defaultChecked={w.n <= 6} /> {w.short}
                    </label>
                  ))}
                </div>
                <p className="mt-2 text-xs text-muted">
                  Routine tasks are created every chosen day at 7 AM (not on holidays or approved leave), and today&apos;s copy straight away.
                </p>
              </div>
            </div>
            <div>
              {isManager && (teams?.length ?? 0) > 0 && (
                <Field label="Everyone in a team">
                  <select name="team_id" defaultValue="" className="input">
                    <option value="">— or pick people below —</option>
                    {(teams ?? []).map((t) => (
                      <option key={t.id} value={t.id}>
                        {t.name}
                      </option>
                    ))}
                  </select>
                </Field>
              )}
              <p className="label mt-3">People</p>
              <div className="max-h-64 space-y-1 overflow-y-auto rounded-lg border border-line p-2 text-sm">
                {rows.map((r) => (
                  <label key={r.employee_id} className="flex items-center gap-2 rounded px-1 py-0.5 hover:bg-panel">
                    <input type="checkbox" name="people" value={r.employee_id} />
                    <span className="truncate">
                      {r.full_name}
                      {r.employee_id === ctx.employee_id ? " (you)" : ""}
                    </span>
                    {r.on_leave && <span className="ml-auto text-xs text-muted">on leave</span>}
                  </label>
                ))}
              </div>
              <button className="btn-primary mt-4 w-full">Assign &amp; notify</button>
            </div>
          </form>
        </details>
      )}

      <div className="grid gap-6 xl:grid-cols-[minmax(0,1fr)_340px]">
        <section aria-label="People">
          {boardError ? (
            <Empty title="The task board couldn't load" hint="Run the latest catch_up.sql on Supabase (migration 0047), then refresh." />
          ) : shown.length === 0 ? (
            <Empty
              title={filter === "pending" ? "Everyone is done or waiting for approval 🎉" : "Nobody here"}
              hint={filter === "all" ? "No people in this view." : "Try another filter."}
            />
          ) : (
            <ul className="space-y-3">
              {shown.map((r) => (
                <PersonRow
                  key={r.employee_id}
                  r={r}
                  tasks={byPerson.get(r.employee_id) ?? []}
                  day={day}
                  me={ctx.employee_id}
                  tz={ctx.timezone}
                  canReview={canReview}
                  back={back}
                  open={!isManager || r.employee_id === sp.focus}
                  update={updateOf.get(r.employee_id) ?? null}
                />
              ))}
            </ul>
          )}
        </section>

        <aside aria-label="Activity">
          <Card title="Activity" hint={day === today ? "Live — today" : fmtDate(day)}>
            {feed.length === 0 ? (
              <p className="text-sm text-muted">Nothing happened on this day yet.</p>
            ) : (
              <ol className="space-y-3">
                {feed.map(({ a, line }, i) => (
                  <li key={`${a.task_id}-${a.happened_at}-${i}`} className="flex gap-3 text-sm">
                    <span
                      aria-hidden
                      className={clsx(
                        "mt-0.5 grid h-6 w-6 shrink-0 place-items-center rounded-full border text-xs",
                        line!.tone === "green" && "border-volt/60 text-volt",
                        line!.tone === "red" && "border-danger/60 text-danger",
                        line!.tone === "amber" && "border-ember/60 text-ember",
                        line!.tone === "blue" && "border-signal/60 text-signal",
                        line!.tone === "grey" && "border-line text-muted",
                      )}
                    >
                      {line!.icon}
                    </span>
                    <div className="min-w-0">
                      <p className="break-words">{line!.text}</p>
                      <p className="text-xs text-muted">{fmtTime(a.happened_at, ctx.timezone)}</p>
                    </div>
                  </li>
                ))}
              </ol>
            )}
          </Card>
        </aside>
      </div>
    </>
  );
}

function PersonRow({
  r,
  tasks,
  day,
  me,
  tz,
  canReview,
  back,
  open,
  update,
}: {
  r: BoardRow;
  tasks: DayTask[];
  day: string;
  me: string;
  tz: string;
  canReview: boolean;
  back: string;
  open: boolean;
  update: { completed: string; blockers: string | null; minutes_spent: number | null } | null;
}) {
  const meta = stateMeta(r.state);
  const pct = r.total ? Math.round((r.done / r.total) * 100) : 0;
  const pendingPct = r.total ? Math.round((r.awaiting / r.total) * 100) : 0;
  const isMe = r.employee_id === me;
  return (
    <li
      className={clsx(
        "card overflow-hidden",
        r.state === "BEHIND" || r.state === "BLOCKED" ? "border-danger/50" : r.state === "DONE" ? "border-volt/50" : undefined,
      )}
    >
      <details open={open}>
        <summary className="flex cursor-pointer list-none flex-col gap-3 p-4 sm:flex-row sm:items-center">
          <div className="flex min-w-0 flex-1 items-center gap-3">
            <span
              aria-hidden
              className={clsx(
                "grid h-9 w-9 shrink-0 place-items-center rounded-full border text-sm font-semibold",
                r.state === "DONE" ? "border-volt bg-volt text-black" : isPending(r) ? "border-danger/60 text-danger" : "border-line text-muted",
              )}
            >
              {r.state === "DONE" ? "✓" : r.full_name.slice(0, 1).toUpperCase()}
            </span>
            <div className="min-w-0">
              <p className="truncate font-medium">
                {r.full_name}
                {isMe && <span className="text-muted"> (you)</span>}
              </p>
              <p className="truncate text-xs text-muted">
                {r.state === "DONE" && r.last_approved_by
                  ? `✅ ${day === localDate(new Date(), tz) ? "Today's tasks" : "All tasks"} completed — approved by ${r.last_approved_by}${r.last_approved_at ? ` · ${fmtTime(r.last_approved_at, tz)}` : ""}`
                  : [r.designation, r.manager_name && `reports to ${r.manager_name}`].filter(Boolean).join(" · ") || "—"}
              </p>
            </div>
          </div>
          <div className="flex flex-wrap items-center gap-2 sm:justify-end">
            {!r.clocked_in && !r.on_leave && day <= localDate(new Date(), tz) && <span className="chip border-ember/50 text-ember">Not clocked in</span>}
            {!r.update_done && (r.total > 0 || r.clocked_in) && !r.on_leave && (
              <span className={clsx("chip", r.clocked_in ? "border-danger/50 text-danger" : "border-line text-muted")}>No daily update</span>
            )}
            {r.update_done && <span className="chip border-volt/40 text-volt">Update ✓</span>}
            {(r.unacknowledged ?? 0) > 0 && <span className="chip border-ember/50 text-ember">{r.unacknowledged} not acknowledged</span>}
            {r.carried > 0 && <span className="chip border-danger/50 text-danger">{r.carried} carried over</span>}
            {r.overdue > 0 && <span className="chip border-danger/50 text-danger">{r.overdue} overdue</span>}
            <Badge tone={meta.tone}>{meta.label}</Badge>
          </div>
          <div className="w-full sm:w-52">
            <div className="mb-1 flex justify-between text-xs tabular-nums">
              <span className="text-muted">
                {r.done}/{r.total} done{r.awaiting ? ` · ${r.awaiting} to approve` : ""}
              </span>
              <span>{fmtHours(r.actual_hours)}</span>
            </div>
            <div className="flex h-1.5 overflow-hidden rounded-full bg-line" role="meter" aria-valuenow={pct} aria-valuemin={0} aria-valuemax={100} aria-label={`${r.full_name}: ${pct}% done`}>
              <div className="h-full bg-volt" style={{ width: `${pct}%` }} />
              <div className="h-full bg-ember/70" style={{ width: `${pendingPct}%` }} />
            </div>
          </div>
        </summary>

        <div className="border-t border-line p-4">
          {update && (
            <div className="mb-3 rounded-lg border border-line bg-panel p-3 text-sm">
              <p className="eyebrow mb-1">Daily update{update.minutes_spent != null ? ` · ${fmtHours(update.minutes_spent / 60)}` : ""}</p>
              <p className="line-clamp-4 whitespace-pre-wrap">{update.completed}</p>
              {update.blockers && <p className="mt-1 text-danger">Blocker: {update.blockers}</p>}
            </div>
          )}
          {tasks.length === 0 ? (
            <p className="text-sm text-muted">{r.on_leave ? "On approved leave this day." : "No tasks for this day."}</p>
          ) : (
            <ul className="space-y-2">
              {tasks.map((t) => {
                const carried = t.task_date < day && !t.work_start;
                const took = fmtSpan(t.started_at, t.submitted_at);
                return (
                  <li key={t.id} className={clsx("rounded-lg border p-3", TASK_TONE[t.status] ?? "border-line")}>
                    <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
                      <div className="min-w-0">
                        <p className="font-medium break-words">
                          {t.status === "COMPLETED" && <span className="text-volt">✓ </span>}
                          <Link href={`/tasks?focus=${t.id}`} className="hover:underline">
                            {t.title}
                          </Link>
                          {t.recurring_id && <span className="ml-2 text-xs text-muted">🔁 daily</span>}
                          {t.work_start && <span className="ml-2 text-xs text-muted">📅 week work · {fmtDate(t.work_start)} → {fmtDate(t.task_date)}</span>}
                          {t.work_start && !t.acknowledged_at && !["COMPLETED", "REVIEW"].includes(t.status) && (
                            <span className="ml-2 text-xs text-ember">not acknowledged</span>
                          )}
                          {carried && <span className="ml-2 text-xs text-danger">from {fmtDate(t.task_date)}</span>}
                        </p>
                        {t.description && <p className="mt-0.5 line-clamp-2 text-xs text-muted">{t.description}</p>}
                        <p className="mt-1 text-xs text-muted">
                          {[
                            t.deadline && `due ${fmtTime(t.deadline, tz)}`,
                            t.started_at && `started ${fmtTime(t.started_at, tz)}`,
                            t.submitted_at && `submitted ${fmtTime(t.submitted_at, tz)}`,
                            took && `took ${took}`,
                            t.actual_hours != null && `${fmtHours(t.actual_hours)} logged`,
                            t.estimated_hours != null && `est. ${fmtHours(t.estimated_hours)}`,
                            t.assigner?.full_name && t.assignee_id !== me && `by ${t.assigner.full_name}`,
                          ]
                            .filter(Boolean)
                            .join(" · ")}
                        </p>
                        {t.status === "COMPLETED" && (
                          <p className="mt-1 text-xs text-volt">
                            Approved{t.reviewer?.full_name ? ` by ${t.reviewer.full_name}` : ""}
                            {t.reviewed_at ? ` · ${fmtTime(t.reviewed_at, tz)}` : ""}
                            {t.quality_score != null ? ` · quality ${Math.round(Number(t.quality_score))}` : ""}
                          </p>
                        )}
                        {t.review_note && t.status !== "COMPLETED" && <p className="mt-1 text-xs text-danger">↩ {t.review_note}</p>}
                      </div>
                      <div className="flex shrink-0 flex-wrap items-center gap-2">
                        <Badge>{t.status}</Badge>
                        {t.priority === "URGENT" || t.priority === "HIGH" ? <Badge tone="red">{t.priority}</Badge> : null}
                      </div>
                    </div>

                    {/* Own task: move it forward */}
                    {t.assignee_id === me && ["TODO", "BACKLOG", "IN_PROGRESS", "BLOCKED"].includes(t.status) && (
                      <div className="mt-3 flex flex-wrap gap-2">
                        {(t.status === "TODO" || t.status === "BACKLOG") && <MoveButton id={t.id} to="IN_PROGRESS" label="Start" back={back} />}
                        {t.status === "BLOCKED" && <MoveButton id={t.id} to="IN_PROGRESS" label="Unblock" back={back} />}
                        {t.status === "IN_PROGRESS" && (
                          <>
                            <form action={moveTask} className="flex items-center gap-1">
                              <input type="hidden" name="id" value={t.id} />
                              <input type="hidden" name="status" value="REVIEW" />
                              <input type="hidden" name="back" value={back} />
                              <input
                                name="actual_hours"
                                type="number"
                                step="0.25"
                                min="0"
                                max="24"
                                placeholder="hrs"
                                aria-label="Hours spent"
                                className="input w-20 py-1 text-xs"
                                defaultValue={t.actual_hours ?? ""}
                              />
                              <button className="btn-primary py-1 text-xs">Done — submit for approval</button>
                            </form>
                            <MoveButton id={t.id} to="BLOCKED" label="I'm blocked" back={back} ghost />
                          </>
                        )}
                      </div>
                    )}

                    {/* Manager: approve or send back */}
                    {canReview && t.status === "REVIEW" && t.assignee_id !== me && (
                      <form action={reviewTask} className="mt-3 flex flex-wrap items-center gap-2">
                        <input type="hidden" name="id" value={t.id} />
                        <input type="hidden" name="back" value={back} />
                        <label className="flex items-center gap-1 text-xs text-muted">
                          Quality
                          <select name="quality" defaultValue="80" className="input w-auto py-1 text-xs">
                            {[100, 90, 80, 70, 60, 50].map((q) => (
                              <option key={q} value={q}>
                                {q}
                              </option>
                            ))}
                          </select>
                        </label>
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
          )}
          {isMe && !r.update_done && r.total > 0 && (
            <p className="mt-3 text-xs text-muted">
              Don&apos;t forget your{" "}
              <Link href={`/daily-updates?date=${day}`} className="underline">
                daily update
              </Link>{" "}
              — hours and done tasks are filled in for you.
            </p>
          )}
        </div>
      </details>
    </li>
  );
}

function MoveButton({ id, to, label, back, ghost }: { id: string; to: string; label: string; back: string; ghost?: boolean }) {
  return (
    <form action={moveTask}>
      <input type="hidden" name="id" value={id} />
      <input type="hidden" name="status" value={to} />
      <input type="hidden" name="back" value={back} />
      <button className={clsx(ghost ? "btn-ghost" : "btn-primary", "py-1 text-xs")}>{label}</button>
    </form>
  );
}
