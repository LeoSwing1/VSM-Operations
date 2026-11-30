import { redirect } from "next/navigation";
import { supabaseServer } from "@/lib/supabase/server";
import { LocationGate } from "./location-gate";

export const metadata = { title: "Share your location · VSM Ops" };

export default async function ShareLocation({ searchParams }: { searchParams: Promise<Record<string, string | undefined>> }) {
  const sp = await searchParams;
  const sb = await supabaseServer();
  const {
    data: { user },
  } = await sb.auth.getUser();
  if (!user) redirect("/login");
  const { data: policy } = await sb.from("login_policy").select("require_location").maybeSingle();
  const next = sp.next && /^\/(?![/\\])/.test(sp.next) && !sp.next.startsWith("/login") ? sp.next : "/dashboard";
  return (
    <main className="flex min-h-screen items-center justify-center p-6">
      <div className="w-full max-w-md space-y-5">
        <p className="text-xs font-semibold uppercase tracking-[0.2em] text-volt">VSM Growth Operations</p>
        <h1 className="display text-4xl">Share your location to continue</h1>
        <p className="text-sm text-muted">
          For security, every sign-in to <b className="text-ink">{user.email}</b> is recorded with the device, IP address and location,
          and you get an email about it. Your location is visible only to you and the company admins.
        </p>
        <LocationGate next={next} required={policy?.require_location ?? true} />
        <form method="post" action="/auth/signout">
          <button className="w-full text-center text-xs text-muted hover:text-ink">Not you? Sign out</button>
        </form>
      </div>
    </main>
  );
}
