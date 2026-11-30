import { NextResponse } from "next/server";
import { requireContext } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";
import type { InboxItem } from "@/lib/engines/chat-inbox";

export const dynamic = "force-dynamic";
const json = (body: unknown, status = 200) => NextResponse.json(body, { status, headers: { "cache-control": "no-store" } });

/** The signed-in employee's conversations, newest message first, with previews and unread counts. */
export async function GET() {
  try {
    const ctx = await requireContext();
    const sb = await supabaseServer();
    const [{ data, error }] = await Promise.all([sb.rpc("my_chat_inbox", { p_limit: 30 }), sb.rpc("chat_mark_delivered")]);
    let items = (data ?? []) as InboxItem[];
    if (error) items = await fallback(sb, ctx.employee_id); // database not updated to 0049 yet
    return json({ total: items.reduce((a, r) => a + (r.unread || 0), 0), items });
  } catch {
    return json({ total: 0, items: [] }, 401);
  }
}

/** Same list built from older pieces (chat_unread_summary + tables under RLS). */
async function fallback(sb: Awaited<ReturnType<typeof supabaseServer>>, me: string): Promise<InboxItem[]> {
  const { data: sum } = await sb.rpc("chat_unread_summary");
  const rows = ((sum ?? []) as { channel_id: string; unread: number; last_message_at: string | null }[])
    .sort((a, b) => (b.last_message_at ?? "").localeCompare(a.last_message_at ?? ""))
    .slice(0, 30);
  if (!rows.length) return [];
  const ids = rows.map((r) => r.channel_id);
  const [{ data: chans }, { data: members }, { data: dir }] = await Promise.all([
    sb.from("chat_channels").select("id,name,channel_type,description").in("id", ids),
    sb.from("chat_channel_members").select("channel_id,employee_id").in("channel_id", ids),
    sb.from("employee_directory").select("id,full_name"),
  ]);
  const nameOf = (id: string) => (dir ?? []).find((e) => e.id === id)?.full_name ?? null;
  const lasts = await Promise.all(
    ids.map((id) =>
      sb.from("chat_messages").select("body,author_id,created_at").eq("channel_id", id).is("deleted_at", null).order("created_at", { ascending: false }).limit(1).maybeSingle(),
    ),
  );
  return rows.map((r, i) => {
    const c = (chans ?? []).find((x) => x.id === r.channel_id);
    const other = (members ?? []).find((m) => m.channel_id === r.channel_id && m.employee_id !== me)?.employee_id;
    const lm = lasts[i]?.data as { body: string; author_id: string; created_at: string } | null;
    return {
      channel_id: r.channel_id,
      name: c?.channel_type === "DIRECT" ? (other && nameOf(other)) || "Direct message" : (c?.name ?? "Chat"),
      channel_type: c?.channel_type ?? "GROUP",
      description: c?.description ?? null,
      last_message_at: lm?.created_at ?? r.last_message_at,
      last_body: lm?.body?.replace(/\s+/g, " ").slice(0, 140) ?? null,
      last_author: lm ? nameOf(lm.author_id) : null,
      last_mine: lm ? lm.author_id === me : null,
      unread: r.unread ?? 0,
    };
  });
}
