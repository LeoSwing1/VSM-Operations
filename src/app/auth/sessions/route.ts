import type { NextRequest } from "next/server";
import { supabaseServer } from "@/lib/supabase/server";
import { go, msg, sameOrigin } from "@/lib/auth-forms";
import { OTHER_SESSIONS_COOKIE } from "@/lib/session-check";

/**
 * others → sign out every OTHER device/browser and continue here
 * cancel → sign out here (keep the other session)
 * all    → sign out everywhere, including here
 */
export async function POST(req: NextRequest) {
  if (!sameOrigin(req)) return go(req, "/login");
  const fd = await req.formData();
  const what = String(fd.get("action") ?? "");
  const sb = await supabaseServer();
  let res;
  if (what === "others") {
    await sb.auth.signOut({ scope: "others" });
    res = go(req, msg("/dashboard", "ok", "Signed out of your other devices. You’re signed in here only."));
  } else if (what === "all") {
    await sb.auth.signOut({ scope: "global" });
    res = go(req, msg("/login", "ok", "Signed out of every device. Sign in again with your password."));
  } else {
    await sb.auth.signOut({ scope: "local" });
    res = go(req, msg("/login", "ok", "Signed out here. Your other session is still open."));
  }
  res.cookies.set(OTHER_SESSIONS_COOKIE, "", { path: "/", maxAge: 0 });
  return res;
}
