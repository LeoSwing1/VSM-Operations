"use client";
import { useEffect, useRef, useState, type ClipboardEvent } from "react";
import { useRouter } from "next/navigation";
import { splitDailyUpdate, type DailyFields } from "@/lib/engines/daily-update";

type Props = {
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

export function DailyUpdateForm({ action, date, minDate, maxDate, initial, hoursFromAttendance, exists }: Props) {
  const router = useRouter();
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
        <button className="btn-primary">{exists ? "Update" : "Submit"}</button>
      </div>
      <p className="text-xs text-muted md:col-span-2">
        Tip: paste your whole update (e.g. from WhatsApp) into any box — sections like “In progress”, “Blockers” and “Tomorrow” go into
        their own boxes.
      </p>
    </form>
  );
}
