/** Floating chat / chat list helpers (pure, unit-tested). */
export type InboxItem = {
  channel_id: string;
  name: string;
  channel_type: string;
  description: string | null;
  last_message_at: string | null;
  last_body: string | null;
  last_author: string | null;
  last_mine: boolean | null;
  unread: number;
};

const dayKey = (d: Date, tz: string) => d.toLocaleDateString("en-CA", { timeZone: tz });

/** "4:05 pm" today, "Yesterday", "Mon" this week, else "28 Nov". */
export function chatTime(iso: string | null, now: Date = new Date(), tz = "Asia/Kolkata"): string {
  if (!iso) return "";
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return "";
  const today = dayKey(now, tz);
  const that = dayKey(d, tz);
  if (that === today) return d.toLocaleTimeString("en-IN", { timeZone: tz, hour: "numeric", minute: "2-digit" }).toLowerCase();
  const days = Math.round((Date.parse(today) - Date.parse(that)) / 86_400_000);
  if (days === 1) return "Yesterday";
  if (days > 1 && days < 7) return d.toLocaleDateString("en-IN", { timeZone: tz, weekday: "short" });
  return d.toLocaleDateString("en-IN", { timeZone: tz, day: "numeric", month: "short" });
}

/** "You: done ✅" · "Kevin: on it" (groups) · "on it" (direct) · description when empty. */
export function previewLine(i: InboxItem): string {
  if (!i.last_body) return i.description || "No messages yet";
  const body = i.last_body.trim();
  if (i.last_mine) return `You: ${body}`;
  if (i.channel_type !== "DIRECT" && i.last_author) return `${i.last_author.split(/\s+/)[0]}: ${body}`;
  return body;
}

export function initials(name: string): string {
  const parts = name.replace(/[^\p{L}\p{N}\s]/gu, " ").trim().split(/\s+/).filter(Boolean);
  return (parts.length > 1 ? (parts[0]![0] ?? "") + (parts[1]![0] ?? "") : (parts[0] ?? "#").slice(0, 2)).toUpperCase() || "#";
}

/** Newest message first; conversations without messages last. */
export function sortInbox<T extends Pick<InboxItem, "last_message_at">>(items: T[]): T[] {
  return [...items].sort((a, b) => (b.last_message_at ?? "").localeCompare(a.last_message_at ?? ""));
}
