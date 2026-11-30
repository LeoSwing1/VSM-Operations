"use server";
import { revalidatePath } from "next/cache";
import { z } from "zod";
import { requireContext, requirePerm } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";
import { dbMessage, flash, num, optStr, str } from "@/lib/actions";
import { localDate, zonedInstant } from "@/lib/engines/time";
import { addDays } from "@/lib/engines/task-board";

const DATE = /^\d{4}-\d{2}-\d{2}$/;
const TIME = /^\d{2}:\d{2}$/;

const Assign = z.object({
  title: z.string().trim().min(2, "Give the task a title.").max(300),
  description: z.string().trim().max(5000).nullable(),
  priority: z.enum(["LOW", "MEDIUM", "HIGH", "URGENT"]),
  date: z.string().regex(DATE, "Pick a date."),
  due: z.string().regex(TIME, "Pick a due time."),
  estimated_hours: z.number().min(0).max(24).nullable(),
  people: z.array(z.string().uuid()).max(200),
  team_id: z.string().uuid().nullable(),
  repeat: z.boolean(),
  weekdays: z.array(z.number().int().min(1).max(7)).max(7),
});

/**
 * Assign work for a day to one or more people (or everyone in a team). With "Repeat" it becomes a daily
 * routine: the system creates the task every chosen weekday (today's copy is created straight away).
 */
export async function assignForDay(fd: FormData) {
  const ctx = await requirePerm("tasks.manage");
  const back = str(fd, "back") || "/tasks/board";
  const p = Assign.safeParse({
    title: str(fd, "title"),
    description: optStr(fd, "description"),
    priority: str(fd, "priority") || "MEDIUM",
    date: str(fd, "date"),
    due: str(fd, "due") || "18:00",
    estimated_hours: num(fd, "estimated_hours"),
    people: fd.getAll("people").map(String).filter(Boolean),
    team_id: optStr(fd, "team_id"),
    repeat: fd.get("repeat") === "on",
    weekdays: fd.getAll("weekdays").map(Number).filter((n) => Number.isInteger(n)),
  });
  if (!p.success) flash(back, "err", p.error.issues[0]?.message ?? "Check the task form.");
  const d = p.data;
  if (!d.people.length && !d.team_id) flash(back, "err", "Choose at least one person or a team.");
  const today = localDate(new Date(), ctx.timezone);
  const sb = await supabaseServer();

  if (d.repeat) {
    if (!d.weekdays.length) flash(back, "err", "Choose the days this task repeats on.");
    const start = d.date < today ? today : d.date;
    const base = {
      org_id: ctx.org_id,
      title: d.title,
      description: d.description,
      priority: d.priority,
      estimated_hours: d.estimated_hours,
      due_time: d.due,
      weekdays: [...new Set(d.weekdays)].sort(),
      start_date: start,
    };
    const rows: (typeof base & { team_id?: string; assignee_id?: string })[] = d.team_id
      ? [{ ...base, team_id: d.team_id }]
      : [...new Set(d.people)].map((id) => ({ ...base, assignee_id: id }));
    const { data, error } = await sb.from("task_recurring").insert(rows).select("id");
    if (error) flash(back, "err", dbMessage(error));
    let created = 0;
    if (start === today) {
      for (const r of data ?? []) {
        const { data: n, error: e2 } = await sb.rpc("task_routine_start", { p_routine: r.id });
        if (e2) flash(back, "err", dbMessage(e2));
        created += Number(n ?? 0);
      }
    }
    revalidatePath("/tasks/board");
    flash(
      back,
      "ok",
      `Daily routine saved (${rows.length === 1 ? "1 routine" : `${rows.length} routines`}).` +
        (start === today ? ` ${created} task${created === 1 ? "" : "s"} added for today — everyone was notified.` : ` Starts ${start}.`),
    );
  }

  if (d.date < addDays(today, -7) || d.date > addDays(today, 60)) flash(back, "err", "Pick a date from the last week up to two months ahead.");
  const deadline = zonedInstant(d.date, d.due, ctx.timezone).toISOString();

  if (d.team_id) {
    const { data, error } = await sb.rpc("assign_team_work", {
      p_team: d.team_id,
      p_title: d.title,
      p_description: d.description,
      p_priority: d.priority,
      p_start: d.date,
      p_due: deadline,
      p_estimate: d.estimated_hours,
    });
    if (error) flash(back, "err", dbMessage(error));
    revalidatePath("/tasks/board");
    flash(back, "ok", `Assigned to ${data} team member${data === 1 ? "" : "s"} for ${d.date} — everyone was notified and it's in the team chat.`);
  }

  const rows = [...new Set(d.people)].map((id) => ({
    org_id: ctx.org_id,
    title: d.title,
    description: d.description,
    assignee_id: id,
    priority: d.priority,
    deadline,
    task_date: d.date,
    estimated_hours: d.estimated_hours,
    status: "TODO",
  }));
  const { error } = await sb.from("tasks").insert(rows);
  if (error) flash(back, "err", dbMessage(error));
  revalidatePath("/tasks/board");
  flash(back, "ok", `Assigned to ${rows.length} ${rows.length === 1 ? "person" : "people"} for ${d.date}. They were notified.`);
}

export async function setRoutineActive(fd: FormData) {
  await requirePerm("tasks.manage");
  const id = z.string().uuid().safeParse(str(fd, "id"));
  if (!id.success) flash("/tasks/routines", "err", "Unknown routine.");
  const active = str(fd, "active") === "1";
  const sb = await supabaseServer();
  const { data, error } = await sb.from("task_recurring").update({ active }).eq("id", id.data).select("id");
  if (error) flash("/tasks/routines", "err", dbMessage(error));
  if (!data?.length) flash("/tasks/routines", "err", "Only the person who set this routine (or an admin) can change it.");
  revalidatePath("/tasks/routines");
  flash("/tasks/routines", "ok", active ? "Routine resumed — tasks are created again from the next run." : "Routine paused.");
}

export async function deleteRoutine(fd: FormData) {
  await requirePerm("tasks.manage");
  const id = z.string().uuid().safeParse(str(fd, "id"));
  if (!id.success) flash("/tasks/routines", "err", "Unknown routine.");
  const sb = await supabaseServer();
  const { data, error } = await sb.from("task_recurring").delete().eq("id", id.data).select("id");
  if (error) flash("/tasks/routines", "err", dbMessage(error));
  if (!data?.length) flash("/tasks/routines", "err", "Only the person who set this routine (or an admin) can delete it.");
  revalidatePath("/tasks/routines");
  flash("/tasks/routines", "ok", "Routine deleted. Tasks it already created stay as they are.");
}

/** Run a routine for today right now (e.g. it was paused this morning). */
export async function runRoutineToday(fd: FormData) {
  await requireContext();
  const id = z.string().uuid().safeParse(str(fd, "id"));
  if (!id.success) flash("/tasks/routines", "err", "Unknown routine.");
  const sb = await supabaseServer();
  const { data, error } = await sb.rpc("task_routine_start", { p_routine: id.data });
  if (error) flash("/tasks/routines", "err", dbMessage(error));
  revalidatePath("/tasks/board");
  flash("/tasks/routines", "ok", data ? `${data} task${data === 1 ? "" : "s"} added for today.` : "Today's tasks already exist (or today is off / a holiday / they're on leave).");
}

const TeamWork = z.object({
  team_id: z.string().uuid("Choose a team."),
  title: z.string().trim().min(2, "Give the task a title.").max(300),
  description: z.string().trim().max(5000).nullable(),
  priority: z.enum(["LOW", "MEDIUM", "HIGH", "URGENT"]),
  start: z.string().regex(DATE, "Pick a start date."),
  due_date: z.string().regex(DATE, "Pick a due date."),
  due_time: z.string().regex(TIME, "Pick a due time."),
  estimated_hours: z.number().min(0).max(200).nullable(),
});

/** Give work to a whole team for a day or a week: everyone gets a copy + notification; the team chat is told. */
export async function assignTeamWork(fd: FormData) {
  const ctx = await requirePerm("tasks.manage");
  const back = str(fd, "back") || "/tasks/team";
  const p = TeamWork.safeParse({
    team_id: str(fd, "team_id"),
    title: str(fd, "title"),
    description: optStr(fd, "description"),
    priority: str(fd, "priority") || "MEDIUM",
    start: str(fd, "start"),
    due_date: str(fd, "due_date") || str(fd, "start"),
    due_time: str(fd, "due_time") || "18:00",
    estimated_hours: num(fd, "estimated_hours"),
  });
  if (!p.success) flash(back, "err", p.error.issues[0]?.message ?? "Check the form.");
  const d = p.data;
  const sb = await supabaseServer();
  const { data, error } = await sb.rpc("assign_team_work", {
    p_team: d.team_id,
    p_title: d.title,
    p_description: d.description,
    p_priority: d.priority,
    p_start: d.start,
    p_due: zonedInstant(d.due_date, d.due_time, ctx.timezone).toISOString(),
    p_estimate: d.estimated_hours,
  });
  if (error) flash(back, "err", dbMessage(error));
  revalidatePath("/tasks/team");
  revalidatePath("/tasks/board");
  flash(back, "ok", `Assigned to ${data} team member${data === 1 ? "" : "s"} — everyone was notified and it's posted in the team chat.`);
}

export async function acknowledgeTask(fd: FormData) {
  await requireContext();
  const back = str(fd, "back") || "/tasks/team";
  const id = z.string().uuid().safeParse(str(fd, "id"));
  if (!id.success) flash(back, "err", "Unknown task.");
  const sb = await supabaseServer();
  const { error } = await sb.rpc("acknowledge_task", { p_task: id.data });
  if (error) flash(back, "err", dbMessage(error));
  revalidatePath("/tasks/team");
  flash(back, "ok", "Acknowledged — your team and manager can see it. Report progress in your daily update each day.");
}
