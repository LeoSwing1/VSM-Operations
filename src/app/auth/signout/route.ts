import { NextResponse, type NextRequest } from "next/server";
import { supabaseServer } from "@/lib/supabase/server";
import { logAuthEvent } from "@/lib/auth-audit";
import { clientIp } from "@/lib/rate-limit";

export async function POST(req: NextRequest) {
  const sb = await supabaseServer();
  const { data } = await sb.auth.getUser();
  if (data.user?.email) await logAuthEvent("auth.sign_out", data.user.email, clientIp(req));
  await sb.auth.signOut({ scope: "local" });
  const res = NextResponse.redirect(new URL("/login", req.url), { status: 303 });
  res.cookies.set("vsm_other_sessions", "", { path: "/", maxAge: 0 });
  res.cookies.set("vsm_loc", "", { path: "/", maxAge: 0 });
  return res;
}
