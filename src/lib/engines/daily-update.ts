/**
 * Split a pasted daily update (WhatsApp / notes style) into the panel's fields.
 * Recognises section headings such as "Completed today", "Work in progress", "Pending", "Blockers", "Issues",
 * "Tomorrow's priorities", "Next steps", "Hours spent" — with or without *bold*, #, emoji, colons or dashes.
 * Returns null when fewer than two sections are found (then the paste is left as it is).
 */
export type DailyFields = { completed: string; in_progress: string; blockers: string; tomorrow: string; hours: string };
type Key = keyof DailyFields;

const HEADINGS: [Key, RegExp][] = [
  [
    "in_progress",
    /^(work[\s-]*in[\s-]*progress|in[\s-]*progress|wip|ongoing|pending( work| tasks)?|currently working on|still working on)\b/i,
  ],
  ["blockers", /^(blockers?|blocked( on| by)?|issues?|challenges?|problems?|roadblocks?|need help( with)?|dependencies)\b/i],
  ["tomorrow", /^(tomorrow'?s?( priorities| plan| tasks)?|plan for tomorrow|next( steps?| day| plan)?|to[\s-]?do( tomorrow)?|upcoming)\b/i],
  ["hours", /^(hours( spent| worked)?|time( spent)?|total( hours| time)?|working hours|hrs)\b/i],
  [
    "completed",
    /^(completed( today| tasks?)?|done( today)?|work done|tasks? (completed|done)|today'?s?( work)?( update)?|daily( work)? update|achievements?|accomplished)\b/i,
  ],
];

/** Strip list/markdown/emoji decoration from the start and end of a line. */
function clean(line: string): string {
  return line
    .replace(/^[\s>*_#~`•\-–—|]+/u, "")
    .replace(/^\p{Extended_Pictographic}️?\s*/u, "")
    .replace(/^[\s*_#~`]+/u, "")
    .replace(/[\s*_~`]+$/u, "");
}

/** If the line is a heading, return its section and any text that follows it on the same line. */
export function headingOf(line: string): { key: Key; rest: string } | null {
  if (/^\s*\d+[.)]\s/.test(line)) return null; // "1. Aurelia Project: …" is a list item, not a heading
  const c = clean(line);
  if (!c || c.length > 80) return null;
  for (const [key, re] of HEADINGS) {
    const m = re.exec(c);
    if (!m) continue;
    const after = c.slice(m[0].length);
    // A heading is the keyword alone, or the keyword then ":" / "-" / "–" (optionally followed by text or a date).
    if (after.trim() === "" || /^\s*[:\-–—]/.test(after)) {
      const rest = after
        .replace(/^\s*[:\-–—]\s*/, "")
        .replace(/^[*_]+|[*_]+$/g, "")
        .trim();
      // "Today's work update – 25th November" is a title, not content.
      const isDate = /^\d{1,2}(st|nd|rd|th)?\s+\w+(\s+\d{4})?$|^\d{1,2}[/-]\d{1,2}([/-]\d{2,4})?$/i.test(rest);
      return { key, rest: isDate ? "" : rest };
    }
  }
  return null;
}

/** "8", "7.5 hrs", "8h 30m", "7:45" → "8", "7.5", "8.5", "7.75" */
export function parseHours(text: string): string {
  const hm = /(\d{1,2})\s*h(?:ours?|rs?)?\s*(\d{1,2})\s*m/i.exec(text);
  if (hm) return String(Math.round((Number(hm[1]) + Number(hm[2]) / 60) * 100) / 100);
  const colon = /\b(\d{1,2}):(\d{2})\b/.exec(text);
  if (colon) return String(Math.round((Number(colon[1]) + Number(colon[2]) / 60) * 100) / 100);
  const n = /(\d{1,2}(?:\.\d{1,2})?)/.exec(text);
  return n && Number(n[1]) <= 24 ? String(Number(n[1])) : "";
}

export function splitDailyUpdate(text: string): DailyFields | null {
  const out: Record<Key, string[]> = { completed: [], in_progress: [], blockers: [], tomorrow: [], hours: [] };
  const seen = new Set<Key>();
  let current: Key = "completed";
  for (const raw of text.replace(/\r/g, "").split("\n")) {
    const h = headingOf(raw);
    if (h) {
      current = h.key;
      seen.add(h.key);
      if (h.rest) out[current].push(h.rest);
      continue;
    }
    out[current].push(raw);
  }
  if (seen.size < 2 && !(seen.size === 1 && !seen.has("completed"))) return null;
  const tidy = (lines: string[]) =>
    lines
      .join("\n")
      .replace(/^\s*\n+|\n+\s*$/g, "")
      .replace(/\n{3,}/g, "\n\n");
  return {
    completed: tidy(out.completed),
    in_progress: tidy(out.in_progress),
    blockers: tidy(out.blockers),
    tomorrow: tidy(out.tomorrow),
    hours: parseHours(out.hours.join(" ")),
  };
}
