-- =============================================================================
-- VSM Growth Operations — 0050 Sign-in alerts with location
-- * Every new sign-in (one per session) is recorded: when, IP, device/browser, GPS position the browser shared
--   (latitude, longitude, accuracy) and the approximate city from the IP.
-- * The person gets an email with those details and a small map. Admins can also get a copy (off by default).
-- * The panel opens only after the browser shares its location (login_policy.require_location, on by default).
-- * Admins / Super Admin (audit.view) see every sign-in; everyone else sees their own.
-- Records are written by the server only (service key), so they can't be faked from the browser.
-- =============================================================================
create table if not exists login_policy (
  org_id uuid primary key references organizations(id) on delete cascade,
  require_location boolean not null default true,
  email_user boolean not null default true,
  email_admins boolean not null default false,
  updated_by uuid references employees(id) on delete set null,
  updated_at timestamptz not null default now()
);
insert into login_policy(org_id) select id from organizations on conflict do nothing;
alter table login_policy enable row level security;
drop policy if exists login_policy_read on login_policy;
create policy login_policy_read on login_policy for select to authenticated using (org_id = (select current_org_id()));
drop policy if exists login_policy_write on login_policy;
create policy login_policy_write on login_policy for update to authenticated
  using (org_id = (select current_org_id()) and (select has_perm('settings.manage')))
  with check (org_id = (select current_org_id()));
revoke all on login_policy from anon;
grant select, update on login_policy to authenticated;

create or replace function login_policy_stamp() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin new.updated_at := now(); new.updated_by := current_employee_id(); new.org_id := old.org_id; return new; end $$;
drop trigger if exists login_policy_stamp_trg on login_policy;
create trigger login_policy_stamp_trg before update on login_policy for each row execute function login_policy_stamp();

create or replace function login_policy_seed() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin insert into login_policy(org_id) values (new.id) on conflict do nothing; return new; end $$;
drop trigger if exists organizations_login_policy on organizations;
create trigger organizations_login_policy after insert on organizations for each row execute function login_policy_seed();

create table if not exists login_events (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  user_id uuid not null,
  session_id text not null check (length(session_id) between 8 and 100),
  signed_in_at timestamptz not null default now(),
  ip text check (ip is null or length(ip) <= 64),
  user_agent text check (user_agent is null or length(user_agent) <= 500),
  device text check (device is null or length(device) <= 120),
  latitude numeric(9,6) check (latitude is null or latitude between -90 and 90),
  longitude numeric(9,6) check (longitude is null or longitude between -180 and 180),
  accuracy_m int check (accuracy_m is null or accuracy_m between 0 and 1000000),
  location_at timestamptz,
  city text check (city is null or length(city) <= 120),
  region text check (region is null or length(region) <= 120),
  country text check (country is null or length(country) <= 8),
  emailed boolean not null default false,
  unique (user_id, session_id)
);
create index if not exists login_events_org_idx on login_events(org_id, signed_in_at desc);
create index if not exists login_events_emp_idx on login_events(employee_id, signed_in_at desc);
alter table login_events enable row level security;
drop policy if exists login_events_read on login_events;
create policy login_events_read on login_events for select to authenticated using (
  org_id = (select current_org_id()) and (employee_id = (select current_employee_id()) or (select has_perm('audit.view'))));
revoke all on login_events from anon, authenticated;
grant select on login_events to authenticated;

-- Server-only: record a sign-in (first call for a session emails; later calls only refresh the position).
create or replace function record_sign_in(p_user uuid, p_session text, p_ip text, p_user_agent text, p_device text,
                                          p_lat numeric, p_lng numeric, p_accuracy numeric,
                                          p_city text, p_region text, p_country text) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare e employees; pol login_policy; v_id uuid; v_new boolean := false; v_payload jsonb; a record; v_tz text;
begin
  select * into e from employees where user_id = p_user and status <> 'EXITED' limit 1;
  if e.id is null then return jsonb_build_object('ok', false, 'reason', 'no_employee'); end if;
  select * into pol from login_policy where org_id = e.org_id;
  if p_lat is not null and (p_lat not between -90 and 90 or p_lng is null or p_lng not between -180 and 180) then
    p_lat := null; p_lng := null; p_accuracy := null;
  end if;
  select id into v_id from login_events where user_id = p_user and session_id = p_session;
  if v_id is null then
    insert into login_events(org_id, employee_id, user_id, session_id, ip, user_agent, device, latitude, longitude, accuracy_m,
                             location_at, city, region, country)
    values (e.org_id, e.id, p_user, left(p_session, 100), left(p_ip, 64), left(p_user_agent, 500), left(p_device, 120),
            round(p_lat, 6), round(p_lng, 6), least(round(p_accuracy), 1000000)::int,
            case when p_lat is not null then now() end, left(p_city, 120), left(p_region, 120), left(upper(p_country), 8))
    on conflict (user_id, session_id) do nothing
    returning id into v_id;
    v_new := v_id is not null;
    if not v_new then select id into v_id from login_events where user_id = p_user and session_id = p_session; end if;
  end if;
  if not v_new and p_lat is not null then
    update login_events set latitude = round(p_lat, 6), longitude = round(p_lng, 6), accuracy_m = least(round(p_accuracy), 1000000)::int,
                            location_at = now() where id = v_id;
  end if;

  if v_new then
    v_tz := org_tz(e.org_id);
    v_payload := jsonb_build_object('event_id', v_id, 'name', e.full_name, 'email', e.official_email,
      'at', now(), 'at_label', to_char(now() at time zone v_tz, 'Dy DD Mon YYYY, HH12:MI AM') || ' IST',
      'ip', p_ip, 'device', p_device, 'lat', round(p_lat, 6), 'lng', round(p_lng, 6), 'accuracy', round(p_accuracy),
      'city', p_city, 'region', p_region, 'country', upper(p_country));
    if coalesce(pol.email_user, true) and e.official_email is not null then
      perform enqueue_email(e.org_id, e.official_email, e.id, 'auth.sign_in', v_payload, 'sign-in:' || v_id);
      update login_events set emailed = true where id = v_id;
    end if;
    if coalesce(pol.email_admins, false) then
      for a in select x.id, x.official_email from employees x
                where x.org_id = e.org_id and x.status <> 'EXITED' and x.id <> e.id and x.official_email is not null
                  and (x.role in ('SUPER_ADMIN','ADMIN') or employee_has_perm(x.id, 'audit.view')) limit 10 loop
        perform enqueue_email(e.org_id, a.official_email, a.id, 'auth.sign_in_admin', v_payload, 'sign-in:' || v_id || ':' || a.id);
      end loop;
    end if;
    perform log_audit_as(e.org_id, e.id, 'auth.sign_in_recorded', 'employee', e.id::text,
      jsonb_build_object('ip', p_ip, 'device', p_device, 'city', p_city, 'has_gps', p_lat is not null));
  end if;
  return jsonb_build_object('ok', true, 'id', v_id, 'new', v_new, 'require_location', coalesce(pol.require_location, true));
end $$;
revoke all on function record_sign_in(uuid, text, text, text, text, numeric, numeric, numeric, text, text, text) from public, anon, authenticated;
grant execute on function record_sign_in(uuid, text, text, text, text, numeric, numeric, numeric, text, text, text) to service_role;

-- Server-only: does this user's organisation require location?
create or replace function login_requires_location(p_user uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select lp.require_location from employees e join login_policy lp on lp.org_id = e.org_id
                    where e.user_id = p_user and e.status <> 'EXITED' limit 1), true)
$$;
revoke all on function login_requires_location(uuid) from public, anon, authenticated;
grant execute on function login_requires_location(uuid) to service_role;

-- Audit helper usable without a signed-in user (the server records on the user's behalf).
create or replace function log_audit_as(p_org uuid, p_actor uuid, p_action text, p_entity text, p_entity_id text, p_meta jsonb)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  begin
    insert into audit_events(org_id, actor_employee_id, actor_user_id, action, entity, entity_id, metadata)
    values (p_org, p_actor, (select user_id from employees where id = p_actor), p_action, p_entity, p_entity_id, coalesce(p_meta, '{}'::jsonb));
  exception when others then null;   -- auditing must never block a sign-in
  end;
end $$;
revoke all on function log_audit_as(uuid, uuid, text, text, text, jsonb) from public, anon, authenticated;

select audit_attach_all();
