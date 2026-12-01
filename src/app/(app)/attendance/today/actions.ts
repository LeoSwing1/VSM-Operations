"use server";
import { revalidatePath } from "next/cache";
import { z } from "zod";
import { requirePerm } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";
import { dbMessage, flash, str } from "@/lib/actions";

const KINDS = { CLOCK_IN: "asked to clock in", CLOCK_OUT: "asked to clock out", DAILY_UPDATE: "asked for the daily update", LATE: "told about the late arrival" } as const;

export async function nudge(fd: FormData) {
  await requirePerm("people.view_all", "people.view_team", "attendance.view_all", "attendance.view_team");
  const back = str(fd, "back").startsWith("/attendance/today") ? str(fd, "back") : "/attendance/today";
  const p = z
    .object({ employee_id: z.string().uuid(), kind: z.enum(["CLOCK_IN", "CLOCK_OUT", "DAILY_UPDATE", "LATE"]), name: z.string().max(120) })
    .safeParse({ employee_id: str(fd, "employee_id"), kind: str(fd, "kind"), name: str(fd, "name") });
  if (!p.success) flash(back, "err", "Unknown nudge.");
  const sb = await supabaseServer();
  const { data, error } = await sb.rpc("nudge_teammate", { p_employee: p.data.employee_id, p_kind: p.data.kind });
  if (error) flash(back, "err", dbMessage(error));
  revalidatePath("/attendance/today");
  flash(
    back,
    "ok",
    data
      ? `${p.data.name || "They"} ${KINDS[p.data.kind]} — notified on the panel (and push / WhatsApp if they've turned those on).`
      : `${p.data.name || "They"} already got this nudge today.`,
  );
}
