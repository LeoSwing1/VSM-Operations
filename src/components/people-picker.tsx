"use client";
import { useMemo, useState } from "react";
import clsx from "clsx";

/** Tick-box people picker with search and chips (replaces Ctrl-click multi-selects). Posts `name` once per person. */
export function PeoplePicker({
  name,
  people,
  required,
  label = "people",
}: {
  name: string;
  people: { id: string; full_name: string; hint?: string | null }[];
  required?: boolean;
  label?: string;
}) {
  const [picked, setPicked] = useState<Set<string>>(new Set());
  const [q, setQ] = useState("");
  const shown = useMemo(() => {
    const s = q.trim().toLowerCase();
    return s ? people.filter((p) => p.full_name.toLowerCase().includes(s) || p.hint?.toLowerCase().includes(s)) : people;
  }, [people, q]);
  const toggle = (id: string) =>
    setPicked((prev) => {
      const n = new Set(prev);
      if (n.has(id)) n.delete(id);
      else n.add(id);
      return n;
    });
  return (
    <div className="mt-1">
      {[...picked].map((id) => (
        <input key={id} type="hidden" name={name} value={id} />
      ))}
      {required && picked.size === 0 && (
        <input tabIndex={-1} aria-hidden className="sr-only" required value="" onChange={() => {}} title={`Pick at least one of the ${label}`} />
      )}
      {picked.size > 0 && (
        <div className="mb-2 flex flex-wrap gap-1.5">
          {[...picked].map((id) => (
            <button key={id} type="button" onClick={() => toggle(id)} className="chip border-volt/60 bg-volt/10 text-ink" title="Remove">
              {people.find((p) => p.id === id)?.full_name ?? "—"} ×
            </button>
          ))}
        </div>
      )}
      <div className="rounded-xl border border-line">
        <input
          type="search"
          value={q}
          onChange={(e) => setQ(e.target.value)}
          placeholder={`Search ${label}…`}
          className="w-full border-b border-line bg-transparent px-3 py-2 text-sm outline-none"
          aria-label={`Search ${label}`}
        />
        <ul className="max-h-48 overflow-y-auto overscroll-contain p-1">
          {shown.map((p) => {
            const on = picked.has(p.id);
            return (
              <li key={p.id}>
                <label className={clsx("flex cursor-pointer items-center gap-2 rounded-lg px-2 py-1.5 text-sm", on ? "bg-volt/10" : "hover:bg-ink/[0.04]")}>
                  <input type="checkbox" checked={on} onChange={() => toggle(p.id)} />
                  <span className="min-w-0 flex-1 truncate">{p.full_name}</span>
                  {p.hint && <span className="truncate text-[11px] text-muted">{p.hint}</span>}
                </label>
              </li>
            );
          })}
          {shown.length === 0 && <li className="p-3 text-xs text-muted">Nobody matches.</li>}
        </ul>
      </div>
      <p className="mt-1 text-[11px] text-muted">{picked.size} selected</p>
    </div>
  );
}
