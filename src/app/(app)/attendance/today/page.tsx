import Link from "next/link";
import clsx from "clsx";
import { redirect } from "next/navigation";
import { LiveSync } from "@/components/live-sync";
import { requireContext, can, canAny } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";
import { Badge, Empty, Flash, PageHeader } from "@/components/ui";
import { fmtDate, fmtTime, localDate, localMinutes, timeToMinutes } from "@/lib/engines/time";
import { addDays } from "@/lib/engines/task-board";
import { loadRoster } from "@/lib/data/roster";
import { DEFAULT_SHIFT, FILTERS, filterRoster, fmtMins, missing, rosterCounts, sortRoster, STATUS_META, type RosterRow } from "@/lib/engines/roster";
import { openDirectChat } from "../../chat/actions";
import { nudge } from "./actions";

export const metadata = { title: "Team today" };

export default async function TeamToday({ searchParams }: { searchParams: Promise<Record<string, string | undefined>> }) {
  const sp = await searchParams;
  const ctx = await requireContext();
  if (!canAny(ctx, ["people.view_all", "people.view_team", "attendance.view_all", "attendance.view_team"])) redirect("/attendance");
  const sb = await supabaseServer();
  const tz = ctx.timezone;
  const today = localDate(new Date(), tz);
  const day = sp.date && /^\d{4}-\d{2}-\d{2}$/.test(sp.date) && sp.date <= today ? sp.date : today;
  const team = sp.team && /^[0-9a-f-]{36}$/i.test(sp.team) ? sp.team : null;
  const filter = FILTERS.some((f) => f.key === sp.filter) ? sp.filter! : "all";
  const everyone = canAny(ctx, ["people.view_all", "attendance.view_all"]);

  const [rows, { data: teams }] = await Promise.all([
    loadRoster(sb, { day, tz, me: ctx.employee_id, team, withWork: true }),
    sb.from("org_teams").select("id, name").eq("is_active", true).order("name"),
  ]);
  const c = rosterCounts(rows);
  const shown = sortRoster(filterRoster(rows, filter));
  const isToday = day === today;
  const nowMin = localMinutes(new Date(), tz);

  const qs = (patch: Record<string, string | null>) => {
    const q = new URLSearchParams();
    const next = { date: isToday ? null : day, team, filter: filter === "all" ? null : filter, ...patch };
    for (const [k, v] of Object.entries(next)) if (v) q.set(k, v);
    const s = q.toString();
    return `/attendance/today${s ? `?${s}` : ""}`;
  };
  const back = qs({});
  const tiles: { key: string; label: string; value: number | string; hint: string; tone?: string }[] = [
    { key: "all", label: "People", value: c.people, hint: `${c.expected} expected ${isToday ? "today" : "that day"}` },
    { key: "in", label: "Clocked in", value: `${c.in}/${c.expected}`, hint: `${c.working} working now`, tone: "text-signal" },
    { key: "late", label: "Late", value: c.late, hint: "after shift start + grace", tone: c.late ? "text-ember" : undefined },
    { key: "not_in", label: isToday ? "Not in" : "Absent", value: c.notIn, hint: `${c.missing} past their start time`, tone: c.missing ? "text-danger" : undefined },
    { key: "break", label: "On break", value: c.break, hint: "right now" },
    { key: "out", label: "Clocked out", value: c.out, hint: "done for the day" },
    { key: "leave", label: "Leave / off", value: c.leave, hint: "leave, holiday, weekly off" },
    { key: "no_update", label: "No daily update", value: c.noUpdate, hint: "came in, no update yet", tone: c.noUpdate ? "text-ember" : undefined },
  ];

  return (
    <>
      <PageHeader eyebrow={`${everyone ? "Organisation" : "My team"} · ${fmtDate(day)}${isToday ? " · live" : ""}`} title="Team today">
        <Link className="btn-ghost" href="/tasks/board">
          Task board
        </Link>
        <Link className="btn-ghost" href="/attendance">
          My attendance
        </Link>
      </PageHeader>
      {isToday && <LiveSync tables={["attendance_events", "daily_updates", "leave_requests"]} />}
      <Flash sp={sp} />

      <form action="/attendance/today" className="mb-5 flex flex-wrap items-center gap-2">
        <Link className="btn-ghost px-3" href={qs({ date: addDays(day, -1) })} aria-label="Previous day">
          ‹
        </Link>
        <input type="date" name="date" defaultValue={day} max={today} className="input w-auto py-1.5" aria-label="Day" />
        {!isToday && (
          <Link className="btn-ghost px-3" href={qs({ date: addDays(day, 1) === today ? null : addDays(day, 1) })} aria-label="Next day">
            ›
          </Link>
        )}
        {(teams?.length ?? 0) > 0 && (
          <select name="team" defaultValue={team ?? ""} className="input w-auto py-1.5" aria-label="Team">
            <option value="">{everyone ? "Everyone" : "All my people"}</option>
            {(teams ?? []).map((t) => (
              <option key={t.id} value={t.id}>
                {t.name}
              </option>
            ))}
          </select>
        )}
        {filter !== "all" && <input type="hidden" name="filter" value={filter} />}
        <button className="btn-ghost py-1.5">Show</button>
        {!isToday && (
          <Link className="btn-ghost" href={qs({ date: null })}>
            Today
          </Link>
        )}
      </form>

      <nav className="mb-6 grid grid-cols-2 gap-3 sm:grid-cols-4 xl:grid-cols-8" aria-label="Filter">
        {tiles.map((t) => (
          <Link
            key={t.key}
            href={qs({ filter: t.key === "all" ? null : t.key })}
            aria-current={filter === t.key ? "true" : undefined}
            className={clsx("card block p-4 transition hover:-translate-y-0.5 hover:border-ink/30", filter === t.key && "border-volt ring-1 ring-volt")}
          >
            <p className="eyebrow">{t.label}</p>
            <p className={clsx("display mt-2 text-3xl", t.tone)}>{t.value}</p>
            <p className="mt-1 text-[11px] text-muted">{t.hint}</p>
          </Link>
        ))}
      </nav>

      {rows.length === 0 ? (
        <Empty title="Nobody reports to you yet" hint="People appear here once they're in your team (Teams & groups) or report to you." />
      ) : shown.length === 0 ? (
        <Empty
          title={filter === "late" ? "Nobody was late 🎉" : filter === "not_in" ? "Everyone expected is in 🎉" : "Nobody here"}
          hint="Try another filter."
        />
      ) : (
        <ul className="space-y-2">
          {shown.map((r) => (
            <Row key={r.id} r={r} tz={tz} isToday={isToday} nowMin={nowMin} back={back} />
          ))}
        </ul>
      )}
      <p className="mt-6 text-xs text-muted">
        Late = clocked in after the shift start plus its grace minutes ({DEFAULT_SHIFT.start_time} + {DEFAULT_SHIFT.grace_minutes} min when no
        shift is set). Shifts are set per person in People → Schedules. {can(ctx, "attendance.approve") && "Wrong punches are fixed through corrections."}
      </p>
    </>
  );
}

function Row({ r, tz, isToday, nowMin, back }: { r: RosterRow; tz: string; isToday: boolean; nowMin: number; back: string }) {
  const meta = STATUS_META[r.status];
  const sh = r.shift ?? DEFAULT_SHIFT;
  const pastEnd = nowMin >= timeToMinutes(sh.end_time);
  const nudges: { kind: string; label: string }[] = [];
  if (isToday) {
    if (missing(r)) nudges.push({ kind: "CLOCK_IN", label: "Ask to clock in" });
    if (r.lateMinutes > 0) nudges.push({ kind: "LATE", label: "Note late arrival" });
    if ((r.status === "WORKING" || r.status === "ON_BREAK") && pastEnd) nudges.push({ kind: "CLOCK_OUT", label: "Forgot to clock out?" });
    if (["WORKING", "ON_BREAK", "CLOCKED_OUT"].includes(r.status) && !r.updateDone && (pastEnd || r.status === "CLOCKED_OUT"))
      nudges.push({ kind: "DAILY_UPDATE", label: "Ask for daily update" });
  }
  return (
    <li className={clsx("card p-4", missing(r) ? "border-danger/50" : r.lateMinutes > 0 ? "border-ember/50" : undefined)}>
      <div className="flex flex-col gap-3 lg:flex-row lg:items-center">
        <div className="flex min-w-0 items-center gap-3 lg:w-64">
          <span
            aria-hidden
            className={clsx(
              "grid h-10 w-10 shrink-0 place-items-center rounded-full border text-sm font-semibold",
              r.status === "WORKING" ? "border-volt bg-volt text-black" : missing(r) ? "border-danger/60 text-danger" : "border-line text-muted",
            )}
          >
            {r.full_name.slice(0, 1).toUpperCase()}
          </span>
          <div className="min-w-0">
            <Link href={`/attendance?employee=${r.id}`} className="block truncate font-medium hover:underline">
              {r.full_name}
            </Link>
            <p className="truncate text-xs text-muted">{[r.designation, r.department].filter(Boolean).join(" · ") || "—"}</p>
          </div>
        </div>

        <div className="flex flex-wrap items-center gap-2 lg:w-44">
          <Badge tone={meta.tone}>{meta.label}</Badge>
          {r.outsideOffice && <span className="chip border-ember/50 text-ember">Outside office</span>}
          {r.flagged && <span className="chip border-danger/50 text-danger">Flagged</span>}
        </div>

        <dl className="grid min-w-0 flex-1 grid-cols-2 gap-x-4 gap-y-1 whitespace-nowrap text-sm sm:grid-cols-5">
          <div>
            <dt className="text-[11px] text-muted">In</dt>
            <dd className="tabular-nums">
              {r.firstIn ? fmtTime(r.firstIn, tz) : missing(r) && isToday ? <span className="text-danger">{fmtMins(r.minutesPastStart)} past start</span> : "—"}
              {r.lateMinutes > 0 && <span className="block text-[11px] text-ember">late {fmtMins(r.lateMinutes)}</span>}
            </dd>
          </div>
          <div>
            <dt className="text-[11px] text-muted">Out</dt>
            <dd className="tabular-nums">
              {r.lastOut ? fmtTime(r.lastOut, tz) : "—"}
              {r.earlyLeaveMinutes > 0 && <span className="block text-[11px] text-ember">left {fmtMins(r.earlyLeaveMinutes)} early</span>}
            </dd>
          </div>
          <div>
            <dt className="text-[11px] text-muted">Worked</dt>
            <dd className="tabular-nums">
              {r.firstIn ? fmtMins(r.workedMinutes) : "—"}
              {r.breakMinutes > 0 && <span className="block text-[11px] text-muted">break {fmtMins(r.breakMinutes)}</span>}
            </dd>
          </div>
          <div>
            <dt className="text-[11px] text-muted">Shift</dt>
            <dd className="tabular-nums text-muted">
              {sh.start_time.slice(0, 5)}–{sh.end_time.slice(0, 5)}
            </dd>
          </div>
          <div>
            <dt className="text-[11px] text-muted">Work</dt>
            <dd>
              {r.updateDone ? (
                <span className="text-volt">Update ✓</span>
              ) : ["WORKING", "ON_BREAK", "CLOCKED_OUT"].includes(r.status) ? (
                <span className="text-muted">No update</span>
              ) : (
                <span className="text-muted">—</span>
              )}
              {r.tasksOpen + r.tasksDone > 0 && (
                <span className="block text-[11px] text-muted">
                  {r.tasksDone}/{r.tasksOpen + r.tasksDone} tasks done
                </span>
              )}
            </dd>
          </div>
        </dl>

        <div className="flex flex-wrap items-center gap-1.5 lg:w-[19rem] lg:shrink-0 lg:justify-end">
          {nudges.map((n) => (
            <form key={n.kind} action={nudge}>
              <input type="hidden" name="employee_id" value={r.id} />
              <input type="hidden" name="kind" value={n.kind} />
              <input type="hidden" name="name" value={r.full_name} />
              <input type="hidden" name="back" value={back} />
              <button className={clsx(n.kind === "CLOCK_IN" ? "btn-primary" : "btn-ghost", "py-1 text-xs")}>🔔 {n.label}</button>
            </form>
          ))}
          <form action={openDirectChat}>
            <input type="hidden" name="employee_id" value={r.id} />
            <button className="btn-ghost py-1 text-xs" title="Message">
              💬 Message
            </button>
          </form>
          {r.phone && (
            <a href={`tel:${r.phone.replace(/[^\d+]/g, "")}`} className="btn-ghost py-1 text-xs" title={r.phone}>
              📞 Call
            </a>
          )}
        </div>
      </div>
    </li>
  );
}
