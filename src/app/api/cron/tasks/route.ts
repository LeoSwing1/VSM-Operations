import { NextResponse, type NextRequest } from "next/server";
import { supabaseAdmin } from "@/lib/supabase/admin";
import { drainDeliveries } from "@/lib/delivery/worker";
import { cronAuthorized, cronHeartbeat } from "@/lib/cron";

export const dynamic = "force-dynamic";

/**
 * Daily task board (backup for the 5-minute cron): runs at ~7:15 AM and ~6:45 PM India time.
 * Morning: creates today's routine tasks + "Your daily tasks" notes. Evening: nudges open work,
 * tells managers who is pending, posts the day summary to Slack / Teams / webhooks. Safe to repeat.
 */
export async function GET(req: NextRequest) {
  if (!cronAuthorized(req)) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  try {
    const { data, error } = await supabaseAdmin().rpc("task_board_tick");
    if (error) throw new Error(error.message);
    const deliveries = await drainDeliveries(100);
    await cronHeartbeat(true);
    return NextResponse.json({ taskBoard: data, deliveries });
  } catch (e) {
    await cronHeartbeat(false, (e as Error).message);
    return NextResponse.json({ error: "task board tick failed" }, { status: 500 });
  }
}
