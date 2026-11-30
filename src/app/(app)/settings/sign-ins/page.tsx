import Link from "next/link";
import { requireContext, can } from "@/lib/auth";
import { supabaseServer } from "@/lib/supabase/server";
import { Card, Empty, Flash, PageHeader, TableWrap } from "@/components/ui";
import { fmtDateTime } from "@/lib/engines/time";
import { appUrl } from "@/lib/app-url";
import { signedMapUrl } from "@/lib/map-sign";
import { saveSignInRules } from "./actions";

export const metadata = { title: "Sign-in log" };

type Ev = {
  id: string;
  signed_in_at: string;
  ip: string | null;
  device: string | null;
  latitude: number | null;
  longitude: number | null;
  accuracy_m: number | null;
  city: string | null;
  region: string | null;
  country: string | null;
  emailed: boolean;
  employee_id: string;
  employee: { full_name: string } | null;
};

export default async function SignIns({ searchParams }: { searchParams: Promise<Record<string, string | undefined>> }) {
  const sp = await searchParams;
  const ctx = await requireContext();
  const sb = await supabaseServer();
  const all = can(ctx, "audit.view");
  const admin = can(ctx, "settings.manage");
  const who = all && sp.person && /^[0-9a-f-]{36}$/i.test(sp.person) ? sp.person : null;
  let q = sb
    .from("login_events")
    .select("id, signed_in_at, ip, device, latitude, longitude, accuracy_m, city, region, country, emailed, employee_id, employee:employees(full_name)")
    .order("signed_in_at", { ascending: false })
    .limit(150);
  if (who) q = q.eq("employee_id", who);
  const [{ data, error }, { data: policy }, { data: people }] = await Promise.all([
    q,
    sb.from("login_policy").select("require_location, email_user, email_admins").maybeSingle(),
    all ? sb.from("employee_directory").select("id, full_name").order("full_name") : Promise.resolve({ data: [] }),
  ]);
  const events = (data ?? []) as unknown as Ev[];
  const base = appUrl();

  return (
    <>
      <PageHeader eyebrow={all ? "Security" : "My account"} title={all ? "Sign-in log" : "My sign-ins"} />
      <Flash sp={sp} />
      {admin && policy && (
        <Card title="Sign-in rules" className="mb-6">
          <form action={saveSignInRules} className="flex flex-wrap items-center gap-x-6 gap-y-3 text-sm">
            <label className="flex items-center gap-2">
              <input type="checkbox" name="require_location" defaultChecked={policy.require_location} /> Location required to open the panel
            </label>
            <label className="flex items-center gap-2">
              <input type="checkbox" name="email_user" defaultChecked={policy.email_user} /> Email each person on every sign-in
            </label>
            <label className="flex items-center gap-2">
              <input type="checkbox" name="email_admins" defaultChecked={policy.email_admins} /> Also email admins &amp; Super Admin a copy
            </label>
            <button className="btn-primary ml-auto py-1.5">Save</button>
          </form>
        </Card>
      )}
      {all && (
        <form className="mb-4 flex flex-wrap items-center gap-2" action="/settings/sign-ins">
          <select name="person" defaultValue={who ?? ""} className="input w-auto py-1.5" aria-label="Person">
            <option value="">Everyone</option>
            {(people ?? []).map((p: { id: string; full_name: string }) => (
              <option key={p.id} value={p.id}>
                {p.full_name}
              </option>
            ))}
          </select>
          <button className="btn-ghost py-1.5">Show</button>
        </form>
      )}
      {error ? (
        <Empty title="The sign-in log couldn't load" hint="Run the latest catch_up.sql on Supabase (migration 0050), then refresh." />
      ) : events.length === 0 ? (
        <Empty title="No sign-ins recorded yet" hint="Each new sign-in appears here after the location step." />
      ) : (
        <Card>
          <TableWrap>
            <table className="table">
              <thead>
                <tr>
                  <th>When</th>
                  {all && <th>Person</th>}
                  <th>Device</th>
                  <th>IP · place</th>
                  <th>Location</th>
                  <th>Email</th>
                </tr>
              </thead>
              <tbody>
                {events.map((e) => {
                  const gps = e.latitude != null && e.longitude != null;
                  const maps = gps ? `https://www.google.com/maps?q=${e.latitude},${e.longitude}` : null;
                  const img = gps ? signedMapUrl(base, e.latitude, e.longitude, e.accuracy_m) : null;
                  return (
                    <tr key={e.id}>
                      <td className="whitespace-nowrap">{fmtDateTime(e.signed_in_at, ctx.timezone)}</td>
                      {all && (
                        <td>
                          <Link href={`/settings/sign-ins?person=${e.employee_id}`} className="hover:underline">
                            {e.employee?.full_name ?? "—"}
                          </Link>
                        </td>
                      )}
                      <td>{e.device ?? "—"}</td>
                      <td>
                        <span className="font-mono text-xs">{e.ip ?? "—"}</span>
                        <p className="text-xs text-muted">{[e.city, e.region, e.country].filter(Boolean).join(", ") || "—"}</p>
                      </td>
                      <td>
                        {gps ? (
                          <a href={maps!} target="_blank" rel="noreferrer" className="group block w-44">
                            {img && (
                              // eslint-disable-next-line @next/next/no-img-element
                              <img src={img} alt="Sign-in location map" loading="lazy" className="mb-1 h-20 w-44 rounded-md border border-line object-cover" />
                            )}
                            <span className="font-mono text-[11px] group-hover:underline">
                              {Number(e.latitude).toFixed(5)}, {Number(e.longitude).toFixed(5)}
                            </span>
                            {e.accuracy_m != null && <span className="text-[11px] text-muted"> ±{e.accuracy_m} m</span>}
                          </a>
                        ) : (
                          <span className="text-xs text-muted">Not shared</span>
                        )}
                      </td>
                      <td className="text-xs">{e.emailed ? <span className="text-volt">Sent ✓</span> : <span className="text-muted">—</span>}</td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </TableWrap>
        </Card>
      )}
    </>
  );
}
