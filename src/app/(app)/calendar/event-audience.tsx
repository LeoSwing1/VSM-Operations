"use client";
import { useMemo, useState } from "react";
import clsx from "clsx";

type Person = { id: string; full_name: string; designation: string | null; department_id: string | null; department_name: string | null };
type Group = { id: string; name: string };

const VIS: { v: string; label: string; hint: string }[] = [
  { v: "INVITEES", label: "Only invited people", hint: "Visible to the people you pick below" },
  { v: "TEAM", label: "A team", hint: "Everyone in the team sees it" },
  { v: "DEPARTMENT", label: "A department", hint: "Everyone in the department sees it" },
  { v: "ORG", label: "Whole company", hint: "Everyone sees it" },
  { v: "PRIVATE", label: "Only me", hint: "A private block on your calendar" },
];

/**
 * Who the event is for: visibility, the matching team / department (only when needed), and a real
 * multi-person picker — tick people, search, or add a whole team / department in one tap.
 */
export function EventAudience({
  people,
  teams,
  departments,
  teamMembers,
}: {
  people: Person[];
  teams: Group[];
  departments: Group[];
  teamMembers: { team_id: string; employee_id: string }[];
}) {
  const [vis, setVis] = useState("INVITEES");
  const [team, setTeam] = useState("");
  const [dept, setDept] = useState("");
  const [picked, setPicked] = useState<Set<string>>(new Set());
  const [q, setQ] = useState("");

  const shown = useMemo(() => {
    const s = q.trim().toLowerCase();
    return s
      ? people.filter((p) => [p.full_name, p.designation, p.department_name].some((x) => x?.toLowerCase().includes(s)))
      : people;
  }, [people, q]);
  const toggle = (id: string) =>
    setPicked((prev) => {
      const n = new Set(prev);
      if (n.has(id)) n.delete(id);
      else n.add(id);
      return n;
    });
  const addMany = (ids: string[]) => setPicked((prev) => new Set([...prev, ...ids.filter((id) => people.some((p) => p.id === id))]));
  const name = (id: string) => people.find((p) => p.id === id)?.full_name ?? "—";
  const current = VIS.find((x) => x.v === vis)!;

  return (
    <div className="grid gap-3">
      <label className="block">
        <span className="label">Who can see it</span>
        <select name="visibility" value={vis} onChange={(e) => setVis(e.target.value)} className="input">
          {VIS.map((x) => (
            <option key={x.v} value={x.v}>
              {x.label}
            </option>
          ))}
        </select>
        <span className="mt-1 block text-xs text-muted">{current.hint}</span>
      </label>

      {vis === "TEAM" && (
        <label className="block">
          <span className="label">Team</span>
          <select name="team_id" value={team} onChange={(e) => setTeam(e.target.value)} className="input" required>
            <option value="">Choose a team…</option>
            {teams.map((t) => (
              <option key={t.id} value={t.id}>
                {t.name}
              </option>
            ))}
          </select>
        </label>
      )}
      {vis === "DEPARTMENT" && (
        <label className="block">
          <span className="label">Department</span>
          <select name="department_id" value={dept} onChange={(e) => setDept(e.target.value)} className="input" required>
            <option value="">Choose a department…</option>
            {departments.map((d) => (
              <option key={d.id} value={d.id}>
                {d.name}
              </option>
            ))}
          </select>
        </label>
      )}

      {vis !== "PRIVATE" && (
        <div>
          <div className="flex items-baseline justify-between">
            <span className="label">Invite attendees {vis === "INVITEES" && <span className="text-danger">*</span>}</span>
            <span className="text-xs text-muted">{picked.size} selected</span>
          </div>
          {picked.size > 0 && (
            <div className="mb-2 flex flex-wrap gap-1.5">
              {[...picked].map((id) => (
                <button
                  key={id}
                  type="button"
                  onClick={() => toggle(id)}
                  className="chip border-volt/60 bg-volt/10 text-ink hover:border-danger/60"
                  title="Remove"
                >
                  {name(id)} <span aria-hidden>×</span>
                </button>
              ))}
              <button type="button" onClick={() => setPicked(new Set())} className="chip border-line text-muted">
                Clear
              </button>
            </div>
          )}
          {[...picked].map((id) => (
            <input key={id} type="hidden" name="attendee_ids" value={id} />
          ))}
          <div className="rounded-xl border border-line">
            <div className="flex flex-wrap gap-1.5 border-b border-line p-2">
              <select
                value=""
                onChange={(e) => {
                  const id = e.target.value;
                  if (id) addMany(teamMembers.filter((m) => m.team_id === id).map((m) => m.employee_id));
                }}
                className="input w-auto flex-1 py-1 text-xs"
                aria-label="Add everyone in a team"
              >
                <option value="">+ Add a whole team</option>
                {teams.map((t) => (
                  <option key={t.id} value={t.id}>
                    {t.name}
                  </option>
                ))}
              </select>
              <select
                value=""
                onChange={(e) => {
                  const id = e.target.value;
                  if (id) addMany(people.filter((p) => p.department_id === id).map((p) => p.id));
                }}
                className="input w-auto flex-1 py-1 text-xs"
                aria-label="Add everyone in a department"
              >
                <option value="">+ Add a department</option>
                {departments.map((d) => (
                  <option key={d.id} value={d.id}>
                    {d.name}
                  </option>
                ))}
              </select>
            </div>
            <input
              type="search"
              value={q}
              onChange={(e) => setQ(e.target.value)}
              placeholder="Search people…"
              className="w-full border-b border-line bg-transparent px-3 py-2 text-sm outline-none"
              aria-label="Search people"
            />
            <ul className="max-h-56 overflow-y-auto overscroll-contain p-1">
              {shown.length === 0 && <li className="p-3 text-xs text-muted">Nobody matches “{q}”.</li>}
              {shown.map((p) => {
                const on = picked.has(p.id);
                return (
                  <li key={p.id}>
                    <label className={clsx("flex cursor-pointer items-center gap-2 rounded-lg px-2 py-1.5 text-sm", on ? "bg-volt/10" : "hover:bg-ink/[0.04]")}>
                      <input type="checkbox" checked={on} onChange={() => toggle(p.id)} />
                      <span className="min-w-0 flex-1 truncate">{p.full_name}</span>
                      <span className="truncate text-[11px] text-muted">{p.designation || p.department_name || ""}</span>
                    </label>
                  </li>
                );
              })}
            </ul>
            {shown.length > 1 && (
              <div className="flex justify-end border-t border-line p-1.5">
                <button type="button" onClick={() => addMany(shown.map((p) => p.id))} className="text-xs text-muted hover:text-ink">
                  Select all {q ? "shown" : ""} ({shown.length})
                </button>
              </div>
            )}
          </div>
          <p className="mt-1 text-[11px] text-muted">Everyone you tick gets an email invitation and can accept or decline.</p>
        </div>
      )}
    </div>
  );
}
