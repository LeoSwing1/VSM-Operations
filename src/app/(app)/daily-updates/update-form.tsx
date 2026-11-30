"use client";
import { useEffect, useRef, useState, type ClipboardEvent } from "react";
import { useRouter } from "next/navigation";
import { splitDailyUpdate, type DailyFields } from "@/lib/engines/daily-update";

export type UpdateTask = {
  id: string;
  title: string;
  status: string;
  deadline: string | null;
  dueLabel: string | null;
  team: string | null;
  week: boolean;
  acknowledged: boolean;
  assignedBy: string | null;
  carried: boolean;
};
export type TaskReport = { outcome: string; note: string; hours: string };

const OUTCOMES = [
  { v: "WORKED", label: "Worked on it", tone: "border-signal text-signal" },
  { v: "DONE", label: "Finished ✓", tone: "border-volt text-volt" },
  { v: "BLOCKED", label: "Blocked", tone: "border-danger text-danger" },
  { v: "NOT_STARTED", label: "Not started", tone: "border-muted text-muted" },
] as const;

type Props = {
  tasks?: UpdateTask[];
  reports?: Record<string, TaskReport>;
  required?: boolean;
  action: (fd: FormData) => void | Promise<void>;
  date: string;
  minDate: string;
  maxDate: string;
  initial: Omit<DailyFields, "hours"> & { hours: string };
  hoursFromAttendance: string | null;
  exists: boolean;
};

const LABELS: Record<keyof DailyFields, string> = {
  completed: "Completed",
  in_progress: "Work in progress",
  blockers: "Blockers",
  tomorrow: "Tomorrow’s priorities",
  hours: "Hours spent",
};

/** Textarea that grows with its text (no inner scrollbar). */
function Grow(props: {
  name: string;
  value: string;
  onChange: (v: string) => void;
  onPaste: (e: ClipboardEvent<HTMLTextAreaElement>) => void;
  min: number;
  required?: boolean;
}) {
  const ref = useRef<HTMLTextAreaElement>(null);
  useEffect(() => {
    const el = ref.current;
    if (!el) return;
    el.style.height = "auto";
    el.style.height = `${Math.min(520, el.scrollHeight + 2)}px`;
  }, [props.value]);
  return (
    <textarea
      ref={ref}
      name={props.name}
      value={props.value}
      required={props.required}
      minLength={props.required ? 5 : undefined}
      maxLength={5000}
      onChange={(e) => props.onChange(e.target.value)}
      onPaste={props.onPaste}
      rows={props.min}
      className="input resize-none overflow-y-auto"
    />
  );
}

export function DailyUpdateForm({
  action,
  date,
  minDate,
  maxDate,
  initial,
  hoursFromAttendance,
  exists,
  tasks = [],
  reports = {},
  required = true,
}: Props) {
  const router = useRouter();
  const [rep, setRep] = useState<Record<string, TaskReport>>(reports);
  const setReport = (id: string, patch: Partial<TaskReport>) =>
    setRep((p) => ({ ...p, [id]: { outcome: "", note: "", hours: "", ...p[id], ...patch } }));
  const [f, setF] = useState<DailyFields>({ ...initial, hours: initial.hours || hoursFromAttendance || "" });
  const [filled, setFilled] = useState<string[] | null>(null);
  const [before, setBefore] = useState<DailyFields | null>(null);
  const set = (k: keyof DailyFields) => (v: string) => setF((p) => ({ ...p, [k]: v }));

  // Paste a whole update anywhere: its sections go into the matching boxes.
  const onPaste = (e: ClipboardEvent<HTMLTextAreaElement>) => {
    const parts = splitDailyUpdate(e.clipboardData.getData("text"));
    if (!parts) return; // a normal paste
    e.preventDefault();
    setBefore(f);
    const next = { ...f };
    const used: string[] = [];
    (Object.keys(parts) as (keyof DailyFields)[]).forEach((k) => {
      if (!parts[k]) return;
      next[k] = k === "hours" || !f[k].trim() ? parts[k] : `${f[k].trim()}\n${parts[k]}`;
      used.push(LABELS[k]);
    });
    setF(next);
    setFilled(used);
  };

  // Choosing "Finished" / "Worked on it" also lists the task in Completed / In progress (if it isn't there yet).
  const pick = (t: UpdateTask, outcome: string) => {
    setReport(t.id, { outcome });
    const line = `• ${t.title}`;
    const key: keyof DailyFields | null = outcome === "DONE" ? "completed" : outcome === "WORKED" ? "in_progress" : null;
    setF((p) => {
      const next = { ...p };
      (["completed", "in_progress"] as const).forEach((k) => {
        if (k !== key && next[k].split("\n").includes(line)) next[k] = next[k].split("\n").filter((l) => l !== line).join("\n");
      });
      if (key && !next[key].includes(t.title)) next[key] = next[key].trim() ? `${next[key].trim()}\n${line}` : line;
      return next;
    });
  };
  const missing = tasks.filter((t) => !rep[t.id]?.outcome).length;

  return (
    <form action={action} className="grid gap-3 md:grid-cols-2">
      <label className="block md:col-span-2">
        <span className="label">Update for</span>
        <span className="flex flex-wrap items-center gap-3">
          <input
            type="date"
            name="work_date"
            value={date}
            min={minDate}
            max={maxDate}
            onChange={(e) => e.target.value && router.push(`/daily-updates?date=${e.target.value}`)}
            className="input w-auto"
          />
          <span className="text-xs text-muted">
            {date === maxDate ? "Today" : "An earlier day"} · you can add or edit updates for the last 7 days until your manager reviews
            them.
          </span>
        </span>
      </label>
      {filled && (
        <p className="flex flex-wrap items-center gap-2 rounded-lg border border-volt/40 bg-volt/10 px-3 py-2 text-xs md:col-span-2">
          Filled from your paste: <b>{filled.join(", ")}</b>. Check it, then save.
          <button
            type="button"
            className="underline"
            onClick={() => {
              if (before) setF(before);
              setFilled(null);
            }}
          >
            Undo
          </button>
        </p>
      )}
      {tasks.length > 0 && (
        <fieldset className="rounded-xl border border-line p-3 md:col-span-2">
          <legend className="label px-1">
            Your tasks — {required ? "give each one a status" : "how did each one go?"}
            {missing > 0 && <span className="ml-2 text-danger">{missing} left</span>}
          </legend>
          <ul className="space-y-3">
            {tasks.map((t) => {
              const r = rep[t.id];
              return (
                <li key={t.id} className="rounded-lg border border-line p-3">
                  <input type="hidden" name="task_ids" value={t.id} />
                  <div className="flex flex-wrap items-baseline justify-between gap-2">
                    <p className="font-medium break-words">{t.title}</p>
                    <p className="text-xs text-muted">
                      {[t.team && `${t.week ? "Week work" : "Team work"} · ${t.team}`, t.dueLabel && `due ${t.dueLabel}`, t.assignedBy && `by ${t.assignedBy}`]
                        .filter(Boolean)
                        .join(" · ")}
                      {t.carried && <span className="ml-1 text-danger">· overdue</span>}
                      {!t.acknowledged && t.team && <span className="ml-1 text-ember">· not acknowledged yet</span>}
                    </p>
                  </div>
                  <div className="mt-2 flex flex-wrap gap-1.5" role="radiogroup" aria-label={`Status of ${t.title}`}>
                    {OUTCOMES.map((o, i) => (
                      <label
                        key={o.v}
                        className={`chip cursor-pointer select-none ${r?.outcome === o.v ? o.tone : "border-line text-muted"}`}
                      >
                        <input
                          type="radio"
                          className="sr-only"
                          name={`task:${t.id}:outcome`}
                          value={o.v}
                          checked={r?.outcome === o.v}
                          required={required && i === 0}
                          onChange={() => pick(t, o.v)}
                        />
                        {o.label}
                      </label>
                    ))}
                  </div>
                  {r?.outcome && r.outcome !== "NOT_STARTED" && (
                    <div className="mt-2 grid gap-2 sm:grid-cols-[1fr_7rem]">
                      <input
                        name={`task:${t.id}:note`}
                        value={r.note}
                        maxLength={500}
                        onChange={(e) => setReport(t.id, { note: e.target.value })}
                        placeholder={r.outcome === "BLOCKED" ? "What's blocking you?" : "What exactly did you do? (optional)"}
                        required={r.outcome === "BLOCKED"}
                        className="input py-1.5 text-sm"
                      />
                      <input
                        name={`task:${t.id}:hours`}
                        type="number"
                        step="0.25"
                        min="0"
                        max="24"
                        value={r.hours}
                        onChange={(e) => setReport(t.id, { hours: e.target.value })}
                        placeholder="hours"
                        aria-label="Hours on this task"
                        className="input py-1.5 text-sm"
                      />
                    </div>
                  )}
                  {r?.outcome === "DONE" && <p className="mt-1 text-xs text-volt">Goes to your manager for approval and is posted in the team chat.</p>}
                </li>
              );
            })}
          </ul>
        </fieldset>
      )}
      <label className="block">
        <span className="label">Completed</span>
        <Grow name="completed" value={f.completed} onChange={set("completed")} onPaste={onPaste} min={4} required />
      </label>
      <label className="block">
        <span className="label">Work in progress</span>
        <Grow name="in_progress" value={f.in_progress} onChange={set("in_progress")} onPaste={onPaste} min={4} />
      </label>
      <label className="block">
        <span className="label">Blockers</span>
        <Grow name="blockers" value={f.blockers} onChange={set("blockers")} onPaste={onPaste} min={2} />
      </label>
      <label className="block">
        <span className="label">Tomorrow’s priorities</span>
        <Grow name="tomorrow" value={f.tomorrow} onChange={set("tomorrow")} onPaste={onPaste} min={2} />
      </label>
      <label className="block">
        <span className="label">Hours spent</span>
        <input
          type="number"
          name="hours"
          step="0.25"
          min="0"
          max="24"
          value={f.hours}
          onChange={(e) => set("hours")(e.target.value)}
          className="input"
        />
        {hoursFromAttendance && !initial.hours && f.hours === hoursFromAttendance && (
          <span className="mt-1 block text-xs text-muted">Filled from your attendance for this day — change it if needed.</span>
        )}
      </label>
      <div className="flex items-end">
        <button className="btn-primary">{exists ? "Update" : "Submit"} &amp; post to team chat</button>
      </div>
      <p className="text-xs text-muted md:col-span-2">
        Tip: paste your whole update (e.g. from WhatsApp) into any box — sections like “In progress”, “Blockers” and “Tomorrow” go into
        their own boxes.
      </p>
    </form>
  );
}
