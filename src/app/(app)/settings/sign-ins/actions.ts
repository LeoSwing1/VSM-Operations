"use server";
import { revalidatePath } from "next/cache";
import { requirePerm } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";
import { dbMessage, flash } from "@/lib/actions";

export async function saveSignInRules(fd: FormData) {
  await requirePerm("settings.manage");
  const sb = await supabaseServer();
  const { data, error } = await sb
    .from("login_policy")
    .update({
      require_location: fd.get("require_location") === "on",
      email_user: fd.get("email_user") === "on",
      email_admins: fd.get("email_admins") === "on",
    })
    .neq("org_id", "00000000-0000-0000-0000-000000000000")
    .select("org_id");
  if (error || !data?.length) flash("/settings/sign-ins", "err", dbMessage(error, "Only admins can change these rules."));
  revalidatePath("/settings/sign-ins");
  flash("/settings/sign-ins", "ok", "Sign-in rules saved.");
}
