import { NextResponse } from "next/server";
import { requireContext } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";

export const dynamic = "force-dynamic";

/** The signed-in employee's conversations, newest message first, with previews and unread counts. */
export async function GET() {
  try {
    await requireContext();
    const sb = await supabaseServer();
    const [{ data, error }] = await Promise.all([sb.rpc("my_chat_inbox", { p_limit: 30 }), sb.rpc("chat_mark_delivered")]);
    if (error) return NextResponse.json({ total: 0, items: [] }, { headers: { "cache-control": "no-store" } });
    const items = (data ?? []) as { unread: number }[];
    return NextResponse.json(
      { total: items.reduce((a, r) => a + (r.unread || 0), 0), items },
      { headers: { "cache-control": "no-store" } },
    );
  } catch {
    return NextResponse.json({ total: 0, items: [] }, { status: 401 });
  }
}
