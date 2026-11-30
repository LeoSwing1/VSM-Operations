import { cookies } from "next/headers";
import { redirect } from "next/navigation";
import { supabaseServer } from "@/lib/supabase/server";
import { OTHER_SESSIONS_COOKIE } from "@/lib/session-check";

export const metadata = { title: "Signed in elsewhere · VSM Ops" };

export default async function OtherSessions() {
  const sb = await supabaseServer();
  const {
    data: { user },
  } = await sb.auth.getUser();
  if (!user) redirect("/login");
  const n = Number((await cookies()).get(OTHER_SESSIONS_COOKIE)?.value ?? 0) || 1;
  return (
    <main className="flex min-h-screen items-center justify-center p-6">
      <div className="w-full max-w-md space-y-5">
        <p className="text-xs font-semibold uppercase tracking-[0.2em] text-volt">VSM Growth Operations</p>
        <h1 className="display text-4xl">You’re signed in somewhere else</h1>
        <p className="text-sm text-muted">
          <b className="text-ink">{user.email}</b> is already open on{" "}
          {n === 1 ? "another device or browser" : `${n} other devices or browsers`}. Use one session at a time: close the others to
          continue here.
        </p>
        <form method="post" action="/auth/sessions">
          <input type="hidden" name="action" value="others" />
          <button className="btn-primary w-full">Sign out everywhere else and continue</button>
        </form>
        <form method="post" action="/auth/sessions">
          <input type="hidden" name="action" value="cancel" />
          <button className="btn-ghost w-full">Cancel — keep the other session</button>
        </form>
        <p className="text-xs text-muted">
          Changed your password, or don’t recognise the other session? Choose “Sign out everywhere else” — every other device will have to
          sign in again with your current password.
        </p>
      </div>
    </main>
  );
}
