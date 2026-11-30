-- >>> 0001_foundation.sql
-- =============================================================================
-- VSM Growth Operations — 0001 Foundation
-- Organizations, people, RBAC, audit. Every table is org-scoped and RLS-protected.
-- =============================================================================
create extension if not exists pgcrypto;
create extension if not exists btree_gist;

-- ---------------------------------------------------------------------------
-- Enums
-- ---------------------------------------------------------------------------
create type app_role as enum (
  'SUPER_ADMIN','ADMIN','HR_MANAGER','OPERATIONS_MANAGER','DEPARTMENT_MANAGER',
  'TEAM_LEAD','SALES_EXECUTIVE','PROJECT_MANAGER','EMPLOYEE','INTERN'
);
create type employment_status as enum ('ACTIVE','PROBATION','NOTICE','ON_LEAVE','EXITED');
create type employment_type as enum ('FULL_TIME','PART_TIME','CONTRACT','INTERN','CONSULTANT');

-- ---------------------------------------------------------------------------
-- Organizations & structure
-- ---------------------------------------------------------------------------
create table organizations (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  slug text not null unique check (slug ~ '^[a-z0-9-]{2,40}$'),
  timezone text not null default 'Asia/Kolkata',
  currency text not null default 'INR',
  created_at timestamptz not null default now()
);

create table shifts (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  name text not null,
  start_time time not null default '09:00',
  end_time time not null default '18:00',
  grace_minutes int not null default 10 check (grace_minutes between 0 and 180),
  half_day_minutes int not null default 240 check (half_day_minutes > 0),
  full_day_minutes int not null default 480 check (full_day_minutes > 0),
  weekly_offs int[] not null default '{0}',            -- 0 = Sunday … 6 = Saturday
  created_at timestamptz not null default now(),
  unique (org_id, name)
);

create table departments (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  name text not null,
  head_employee_id uuid,
  created_at timestamptz not null default now(),
  unique (org_id, name)
);

create table employees (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  user_id uuid unique references auth.users(id) on delete set null,
  employee_code text not null,
  full_name text not null,
  official_email text not null,
  phone text,
  photo_url text,
  designation text,
  department_id uuid references departments(id) on delete set null,
  manager_id uuid references employees(id) on delete set null,
  role app_role not null default 'EMPLOYEE',
  joining_date date not null default current_date,
  exit_date date,
  status employment_status not null default 'ACTIVE',
  employment_type employment_type not null default 'FULL_TIME',
  work_location text,
  shift_id uuid references shifts(id) on delete set null,
  skills text[] not null default '{}',
  emergency_contact jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (org_id, employee_code),
  unique (org_id, official_email),
  check (manager_id is null or manager_id <> id),
  check (exit_date is null or exit_date >= joining_date)
);
create index employees_org_idx on employees(org_id);
create index employees_manager_idx on employees(manager_id);
create index employees_dept_idx on employees(department_id);

alter table departments
  add constraint departments_head_fk foreign key (head_employee_id) references employees(id) on delete set null;

-- Configurable role → permission mapping, per organization.
create table role_permissions (
  org_id uuid not null references organizations(id) on delete cascade,
  role app_role not null,
  permission text not null check (permission ~ '^[a-z_]+\.[a-z_]+$'),
  primary key (org_id, role, permission)
);

-- Immutable audit trail.
create table audit_events (
  id bigint generated always as identity primary key,
  org_id uuid not null references organizations(id) on delete cascade,
  actor_employee_id uuid references employees(id) on delete set null,
  actor_user_id uuid,
  action text not null,
  entity text not null,
  entity_id text,
  metadata jsonb not null default '{}',
  created_at timestamptz not null default now()
);
create index audit_org_time_idx on audit_events(org_id, created_at desc);
create index audit_entity_idx on audit_events(entity, entity_id);

-- ---------------------------------------------------------------------------
-- Identity helpers. SECURITY DEFINER so RLS policies can call them without
-- recursion; each one only ever answers about the *calling* user.
-- ---------------------------------------------------------------------------
create or replace function current_employee_id() returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select id from employees
  where user_id = auth.uid() and status <> 'EXITED'
  limit 1
$$;

create or replace function current_org_id() returns uuid
language sql stable security definer set search_path = public, pg_temp as $$
  select org_id from employees
  where user_id = auth.uid() and status <> 'EXITED'
  limit 1
$$;

create or replace function current_role_name() returns app_role
language sql stable security definer set search_path = public, pg_temp as $$
  select role from employees
  where user_id = auth.uid() and status <> 'EXITED'
  limit 1
$$;

create or replace function has_perm(p text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(
    (select e.role = 'SUPER_ADMIN'
        or exists (select 1 from role_permissions rp
                   where rp.org_id = e.org_id and rp.role = e.role and rp.permission = p)
     from employees e
     where e.user_id = auth.uid() and e.status <> 'EXITED'
     limit 1),
    false)
$$;

-- Is `target` in the caller's reporting line (direct or indirect),
-- or in a department the caller heads?
create or replace function is_in_my_team(target uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  with recursive me as (select current_employee_id() as id),
  chain as (
    select e.id, e.manager_id, 1 as depth from employees e where e.id = target
    union all
    select m.id, m.manager_id, c.depth + 1
    from employees m join chain c on m.id = c.manager_id
    where c.depth < 12
  )
  select (select id from me) is not null and target <> (select id from me) and (
    exists (select 1 from chain c where c.manager_id = (select id from me))
    or exists (
      select 1 from employees t join departments d on d.id = t.department_id
      where t.id = target and d.head_employee_id = (select id from me)
    )
  )
$$;

create or replace function can_view_employee(target uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select target = current_employee_id()
      or has_perm('people.view_all')
      or (has_perm('people.view_team') and is_in_my_team(target))
$$;

create or replace function log_audit(p_action text, p_entity text, p_entity_id text, p_metadata jsonb default '{}')
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_org uuid := current_org_id();
begin
  if v_org is null then
    raise exception 'not an active member of an organization' using errcode = '42501';
  end if;
  insert into audit_events(org_id, actor_employee_id, actor_user_id, action, entity, entity_id, metadata)
  values (v_org, current_employee_id(), auth.uid(), p_action, p_entity, p_entity_id, coalesce(p_metadata, '{}'));
end $$;

-- Internal audit writer used by triggers (org passed explicitly).
create or replace function _audit(p_org uuid, p_action text, p_entity text, p_entity_id text, p_metadata jsonb)
returns void language sql security definer set search_path = public, pg_temp as $$
  insert into audit_events(org_id, actor_employee_id, actor_user_id, action, entity, entity_id, metadata)
  values (p_org, current_employee_id(), auth.uid(), p_action, p_entity, p_entity_id, coalesce(p_metadata,'{}'));
$$;

-- What the app needs to render the shell for the signed-in user.
create or replace function my_context() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'employee_id', e.id,
    'org_id', e.org_id,
    'org_name', o.name,
    'timezone', o.timezone,
    'full_name', e.full_name,
    'email', e.official_email,
    'designation', e.designation,
    'role', e.role,
    'photo_url', e.photo_url,
    'permissions', case when e.role = 'SUPER_ADMIN'
        then to_jsonb(array['*'])
        else coalesce((select jsonb_agg(rp.permission order by rp.permission)
                       from role_permissions rp where rp.org_id = e.org_id and rp.role = e.role), '[]'::jsonb)
      end
  )
  from employees e join organizations o on o.id = e.org_id
  where e.user_id = auth.uid() and e.status <> 'EXITED'
  limit 1
$$;

-- ---------------------------------------------------------------------------
-- Guard triggers
-- ---------------------------------------------------------------------------
create or replace function touch_updated_at() returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
create trigger employees_touch before update on employees for each row execute function touch_updated_at();

-- No privilege escalation: nobody edits their own role; only SUPER_ADMIN grants SUPER_ADMIN/ADMIN;
-- org_id and user_id links cannot be moved by ordinary updates.
create or replace function employees_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); v_role app_role := current_role_name();
begin
  if auth.uid() is null then return new; end if;  -- service role / migrations
  if tg_op = 'UPDATE' then
    if new.org_id <> old.org_id then raise exception 'org_id is immutable' using errcode='42501'; end if;
    if new.user_id is distinct from old.user_id and v_role not in ('SUPER_ADMIN','ADMIN') then
      raise exception 'only administrators can relink accounts' using errcode='42501';
    end if;
    if new.role <> old.role then
      if old.id = v_me then raise exception 'you cannot change your own role' using errcode='42501'; end if;
      if not has_perm('roles.manage') then raise exception 'roles.manage required' using errcode='42501'; end if;
    end if;
  end if;
  if new.role in ('SUPER_ADMIN','ADMIN') and (tg_op = 'INSERT' or new.role <> old.role) and v_role <> 'SUPER_ADMIN' then
    raise exception 'only a super admin can grant % role', new.role using errcode='42501';
  end if;
  return new;
end $$;
create trigger employees_guard_trg before insert or update on employees for each row execute function employees_guard();

create or replace function employees_audit() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'INSERT' then
    perform _audit(new.org_id, 'employee.created', 'employee', new.id::text, jsonb_build_object('role', new.role));
  elsif new.role <> old.role or new.status <> old.status or new.manager_id is distinct from old.manager_id then
    perform _audit(new.org_id, 'employee.updated', 'employee', new.id::text, jsonb_build_object(
      'role', jsonb_build_array(old.role, new.role),
      'status', jsonb_build_array(old.status, new.status),
      'manager_id', jsonb_build_array(old.manager_id, new.manager_id)));
  end if;
  return new;
end $$;
create trigger employees_audit_trg after insert or update on employees for each row execute function employees_audit();

create or replace function role_permissions_audit() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'DELETE' then
    perform _audit(old.org_id, 'permission.revoked', 'role_permission', old.role || ':' || old.permission, '{}');
    return old;
  end if;
  perform _audit(new.org_id, 'permission.granted', 'role_permission', new.role || ':' || new.permission, '{}');
  return new;
end $$;
create trigger role_permissions_audit_trg after insert or delete on role_permissions
  for each row execute function role_permissions_audit();

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table organizations enable row level security;
alter table shifts enable row level security;
alter table departments enable row level security;
alter table employees enable row level security;
alter table role_permissions enable row level security;
alter table audit_events enable row level security;

create policy org_read on organizations for select to authenticated using (id = current_org_id());
create policy org_update on organizations for update to authenticated
  using (id = current_org_id() and has_perm('settings.manage')) with check (id = current_org_id());

create policy shifts_read on shifts for select to authenticated using (org_id = current_org_id());
create policy shifts_write on shifts for all to authenticated
  using (org_id = current_org_id() and has_perm('attendance.manage'))
  with check (org_id = current_org_id() and has_perm('attendance.manage'));

create policy departments_read on departments for select to authenticated using (org_id = current_org_id());
create policy departments_write on departments for all to authenticated
  using (org_id = current_org_id() and has_perm('people.manage'))
  with check (org_id = current_org_id() and has_perm('people.manage'));

create policy employees_read on employees for select to authenticated
  using (org_id = current_org_id() and can_view_employee(id));
create policy employees_insert on employees for insert to authenticated
  with check (org_id = current_org_id() and has_perm('people.manage'));
create policy employees_update on employees for update to authenticated
  using (org_id = current_org_id() and has_perm('people.manage'))
  with check (org_id = current_org_id());

create policy role_permissions_read on role_permissions for select to authenticated
  using (org_id = current_org_id());
create policy role_permissions_write on role_permissions for all to authenticated
  using (org_id = current_org_id() and has_perm('roles.manage') and role <> 'SUPER_ADMIN')
  with check (org_id = current_org_id() and has_perm('roles.manage') and role <> 'SUPER_ADMIN');

create policy audit_read on audit_events for select to authenticated
  using (org_id = current_org_id() and has_perm('audit.view'));
-- No insert/update/delete policies: audit rows are written only via SECURITY DEFINER functions.

-- Directory view: the safe, org-wide subset (for chat, assignment pickers, org chart).
create view employee_directory with (security_barrier = true) as
  select e.id, e.org_id, e.employee_code, e.full_name, e.designation, e.department_id,
         d.name as department_name, e.manager_id, e.photo_url, e.status, e.role
  from employees e left join departments d on d.id = e.department_id
  where e.org_id = current_org_id() and e.status <> 'EXITED';

-- ---------------------------------------------------------------------------
-- Default permission catalogue (configurable afterwards in /settings/roles)
-- ---------------------------------------------------------------------------
create or replace function seed_default_permissions(p_org uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  m jsonb := jsonb_build_object(
    'ADMIN', jsonb_build_array(
      'people.view_all','people.manage','attendance.view_all','attendance.approve','attendance.manage',
      'leave.view_all','leave.approve','leave.manage','tasks.view_all','tasks.manage','tasks.review',
      'projects.view_all','projects.manage','crm.view_all','crm.manage','crm.assign',
      'clients.view_all','clients.manage','performance.view_all','performance.review','performance.configure',
      'reports.view_org','settings.manage','roles.manage','audit.view'),
    'HR_MANAGER', jsonb_build_array(
      'people.view_all','people.manage','attendance.view_all','attendance.approve','attendance.manage',
      'leave.view_all','leave.approve','leave.manage','performance.view_all','performance.review',
      'performance.configure','payroll.view_all','payroll.manage','payroll.export','salary.manage',
      'reports.view_org','audit.view'),
    'OPERATIONS_MANAGER', jsonb_build_array(
      'people.view_all','attendance.view_all','attendance.approve','leave.view_all','leave.approve',
      'tasks.view_all','tasks.manage','tasks.review','projects.view_all','projects.manage',
      'clients.view_all','performance.view_all','performance.review','reports.view_org'),
    'DEPARTMENT_MANAGER', jsonb_build_array(
      'people.view_team','attendance.view_team','attendance.approve','leave.approve',
      'tasks.view_team','tasks.manage','tasks.review','projects.manage',
      'performance.view_team','performance.review'),
    'TEAM_LEAD', jsonb_build_array(
      'people.view_team','attendance.view_team','attendance.approve','leave.approve',
      'tasks.view_team','tasks.manage','tasks.review','performance.view_team','performance.review'),
    'SALES_EXECUTIVE', jsonb_build_array('crm.manage','clients.view_all'),
    'PROJECT_MANAGER', jsonb_build_array(
      'tasks.view_team','tasks.manage','tasks.review','projects.view_all','projects.manage','clients.view_all'),
    'EMPLOYEE', jsonb_build_array(),
    'INTERN', jsonb_build_array()
  );
  r text; p text;
begin
  for r in select jsonb_object_keys(m) loop
    for p in select jsonb_array_elements_text(m -> r) loop
      insert into role_permissions(org_id, role, permission) values (p_org, r::app_role, p)
      on conflict do nothing;
    end loop;
  end loop;
end $$;

-- One-time bootstrap of the first organization + its super admin.
-- Callable only with the service role (Supabase SQL editor / CLI). Refuses once any org exists.
create or replace function bootstrap_organization(
  p_org_name text, p_slug text, p_admin_user uuid, p_admin_name text, p_admin_email text
) returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare v_org uuid; v_shift uuid;
begin
  if exists (select 1 from organizations) then
    raise exception 'bootstrap already completed';
  end if;
  insert into organizations(name, slug) values (p_org_name, p_slug) returning id into v_org;
  insert into shifts(org_id, name) values (v_org, 'General 9–6') returning id into v_shift;
  perform seed_default_permissions(v_org);
  insert into employees(org_id, user_id, employee_code, full_name, official_email, role, shift_id, designation)
  values (v_org, p_admin_user, 'VSM-0001', p_admin_name, lower(p_admin_email), 'SUPER_ADMIN', v_shift, 'Founder');
  -- Starting defaults (tables created in later migrations; plpgsql binds at run time). All editable.
  insert into leave_types(org_id, code, name, is_paid, annual_quota) values
    (v_org, 'CL', 'Casual leave', true, 12), (v_org, 'SL', 'Sick leave', true, 6), (v_org, 'LOP', 'Unpaid leave', false, 0);
  insert into performance_policies(org_id, name, weights) values (v_org, 'Organisation default',
    '{"task_completion":20,"task_quality":25,"on_time_delivery":15,"productivity":15,"attendance":10,"daily_updates":5,"manager_review":10}');
  insert into incentive_policies(org_id, name, slabs) values (v_org, 'Standard incentive (example)',
    '[{"min":90,"pct":100},{"min":80,"pct":75},{"min":65,"pct":50},{"min":50,"pct":25}]');
  return v_org;
end $$;

revoke all on function bootstrap_organization(text,text,uuid,text,text) from public, anon, authenticated;
revoke all on function seed_default_permissions(uuid) from public, anon, authenticated;
revoke all on function _audit(uuid,text,text,text,jsonb) from public, anon, authenticated;

-- >>> 0002_workforce.sql
-- =============================================================================
-- 0002 Workforce — attendance, corrections, holidays, leave, daily updates,
-- projects, tasks (with review/quality separated from completion).
-- =============================================================================
grant execute on function bootstrap_organization(text,text,uuid,text,text) to service_role;

create type attendance_event_type as enum ('CLOCK_IN','CLOCK_OUT','BREAK_START','BREAK_END');
create type request_status as enum ('PENDING','APPROVED','REJECTED','CANCELLED');

create table holidays (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  holiday_date date not null,
  name text not null,
  unique (org_id, holiday_date)
);

create table attendance_events (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  event_type attendance_event_type not null,
  occurred_at timestamptz not null,
  source text not null default 'WEB' check (source in ('WEB','MOBILE','CORRECTION','ADMIN')),
  correction_id uuid,
  created_by uuid references employees(id),
  created_at timestamptz not null default now()
);
create index attendance_emp_time_idx on attendance_events(employee_id, occurred_at);
create unique index attendance_no_dupe on attendance_events(employee_id, event_type, occurred_at);

create table attendance_corrections (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  event_type attendance_event_type not null,
  requested_time timestamptz not null,
  reason text not null check (length(reason) between 5 and 1000),
  status request_status not null default 'PENDING',
  decided_by uuid references employees(id),
  decided_at timestamptz,
  decision_note text,
  created_at timestamptz not null default now()
);
create index corrections_emp_idx on attendance_corrections(employee_id, status);

-- Single entry point for clock events: validates the state machine, rate-limits, prevents doubles.
create or replace function record_attendance(p_type attendance_event_type, p_source text default 'WEB')
returns attendance_events language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_emp uuid := current_employee_id();
  v_org uuid := current_org_id();
  v_tz text;
  v_last attendance_events;
  v_row attendance_events;
  v_today_start timestamptz;
begin
  if v_emp is null then raise exception 'not an active employee' using errcode='42501'; end if;
  if p_source not in ('WEB','MOBILE') then raise exception 'invalid source'; end if;
  perform pg_advisory_xact_lock(hashtext(v_emp::text));
  select timezone into v_tz from organizations where id = v_org;
  v_today_start := (date_trunc('day', now() at time zone v_tz)) at time zone v_tz;

  select * into v_last from attendance_events
   where employee_id = v_emp and occurred_at >= v_today_start
   order by occurred_at desc, created_at desc limit 1;

  if v_last.id is not null and now() - v_last.created_at < interval '30 seconds' then
    raise exception 'please wait a few seconds before the next punch' using errcode='P0001';
  end if;

  if p_type = 'CLOCK_IN' and v_last.id is not null and v_last.event_type <> 'CLOCK_OUT' then
    raise exception 'already clocked in' using errcode='P0001';
  elsif p_type = 'CLOCK_OUT' and (v_last.id is null or v_last.event_type not in ('CLOCK_IN','BREAK_END')) then
    if v_last.event_type = 'BREAK_START' then
      raise exception 'end your break before clocking out' using errcode='P0001';
    end if;
    raise exception 'you are not clocked in' using errcode='P0001';
  elsif p_type = 'BREAK_START' and (v_last.id is null or v_last.event_type not in ('CLOCK_IN','BREAK_END')) then
    raise exception 'clock in before starting a break' using errcode='P0001';
  elsif p_type = 'BREAK_END' and (v_last.id is null or v_last.event_type <> 'BREAK_START') then
    raise exception 'no break in progress' using errcode='P0001';
  end if;

  insert into attendance_events(org_id, employee_id, event_type, occurred_at, source, created_by)
  values (v_org, v_emp, p_type, date_trunc('second', now()), p_source, v_emp)
  returning * into v_row;
  return v_row;
end $$;

create or replace function decide_attendance_correction(p_id uuid, p_approve boolean, p_note text default null)
returns attendance_corrections language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); v_c attendance_corrections;
begin
  select * into v_c from attendance_corrections where id = p_id and org_id = current_org_id() for update;
  if v_c.id is null then raise exception 'not found' using errcode='P0002'; end if;
  if v_c.status <> 'PENDING' then raise exception 'already decided' using errcode='P0001'; end if;
  if v_c.employee_id = v_me then raise exception 'you cannot approve your own request' using errcode='42501'; end if;
  if not (has_perm('attendance.manage') or (has_perm('attendance.approve') and is_in_my_team(v_c.employee_id))) then
    raise exception 'not authorized for this employee' using errcode='42501';
  end if;
  update attendance_corrections set status = case when p_approve then 'APPROVED'::request_status else 'REJECTED' end,
    decided_by = v_me, decided_at = now(), decision_note = p_note
  where id = p_id returning * into v_c;
  if p_approve then
    insert into attendance_events(org_id, employee_id, event_type, occurred_at, source, correction_id, created_by)
    values (v_c.org_id, v_c.employee_id, v_c.event_type, v_c.requested_time, 'CORRECTION', v_c.id, v_me)
    on conflict do nothing;
  end if;
  perform _audit(v_c.org_id, 'attendance.correction.' || lower(v_c.status::text), 'attendance_correction', v_c.id::text,
    jsonb_build_object('employee_id', v_c.employee_id, 'event_type', v_c.event_type, 'time', v_c.requested_time, 'note', p_note));
  return v_c;
end $$;

-- ---------------------------------------------------------------------------
-- Leave
-- ---------------------------------------------------------------------------
create table leave_types (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  code text not null check (code ~ '^[A-Z]{2,6}$'),
  name text not null,
  is_paid boolean not null default true,
  annual_quota numeric(5,1) not null default 0 check (annual_quota >= 0),
  requires_document boolean not null default false,
  unique (org_id, code)
);

create table leave_requests (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  leave_type_id uuid not null references leave_types(id),
  start_date date not null,
  end_date date not null,
  half_day boolean not null default false,
  reason text not null check (length(reason) between 3 and 2000),
  document_path text,
  status request_status not null default 'PENDING',
  decided_by uuid references employees(id),
  decided_at timestamptz,
  decision_note text,
  created_at timestamptz not null default now(),
  check (end_date >= start_date),
  check (not half_day or start_date = end_date)
);
create index leave_emp_idx on leave_requests(employee_id, start_date);
-- No two live requests may overlap for the same employee.
alter table leave_requests add constraint leave_no_overlap exclude using gist (
  employee_id with =, daterange(start_date, end_date, '[]') with &&
) where (status in ('PENDING','APPROVED'));

create or replace function decide_leave(p_id uuid, p_approve boolean, p_note text default null)
returns leave_requests language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); v_l leave_requests;
begin
  select * into v_l from leave_requests where id = p_id and org_id = current_org_id() for update;
  if v_l.id is null then raise exception 'not found' using errcode='P0002'; end if;
  if v_l.status <> 'PENDING' then raise exception 'already decided' using errcode='P0001'; end if;
  if v_l.employee_id = v_me then raise exception 'you cannot approve your own leave' using errcode='42501'; end if;
  if not (has_perm('leave.manage') or (has_perm('leave.approve') and is_in_my_team(v_l.employee_id))) then
    raise exception 'not authorized for this employee' using errcode='42501';
  end if;
  if not p_approve and coalesce(length(trim(p_note)),0) < 3 then
    raise exception 'a rejection needs a comment' using errcode='P0001';
  end if;
  update leave_requests set status = case when p_approve then 'APPROVED'::request_status else 'REJECTED' end,
    decided_by = v_me, decided_at = now(), decision_note = p_note
  where id = p_id returning * into v_l;
  perform _audit(v_l.org_id, 'leave.' || lower(v_l.status::text), 'leave_request', v_l.id::text,
    jsonb_build_object('employee_id', v_l.employee_id));
  return v_l;
end $$;

-- ---------------------------------------------------------------------------
-- Daily updates
-- ---------------------------------------------------------------------------
create table daily_updates (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  work_date date not null,
  completed text not null,
  in_progress text,
  blockers text,
  tomorrow text,
  minutes_spent int check (minutes_spent between 0 and 1440),
  manager_comment text,
  reviewed_by uuid references employees(id),
  reviewed_at timestamptz,
  created_at timestamptz not null default now(),
  unique (employee_id, work_date)
);

-- ---------------------------------------------------------------------------
-- Clients (minimal; full Client 360 in a later block), projects, tasks
-- ---------------------------------------------------------------------------
create table clients (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  name text not null,
  contact_name text,
  email text,
  phone text,
  relationship_manager_id uuid references employees(id) on delete set null,
  status text not null default 'ACTIVE' check (status in ('ACTIVE','PAUSED','CHURNED','PROSPECT')),
  created_at timestamptz not null default now()
);

create type project_status as enum ('PLANNING','ACTIVE','ON_HOLD','COMPLETED','CANCELLED');
create type priority_level as enum ('LOW','MEDIUM','HIGH','URGENT');
create type task_status as enum ('BACKLOG','TODO','IN_PROGRESS','REVIEW','COMPLETED','BLOCKED','CANCELLED');

create table projects (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  name text not null,
  client_id uuid references clients(id) on delete set null,
  description text,
  start_date date,
  deadline date,
  priority priority_level not null default 'MEDIUM',
  status project_status not null default 'PLANNING',
  manager_id uuid references employees(id) on delete set null,
  created_at timestamptz not null default now()
);
create table project_members (
  project_id uuid not null references projects(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  primary key (project_id, employee_id)
);

create table tasks (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  project_id uuid references projects(id) on delete set null,
  title text not null check (length(title) between 2 and 300),
  description text,
  assignee_id uuid references employees(id) on delete set null,
  assigned_by uuid references employees(id) on delete set null,
  priority priority_level not null default 'MEDIUM',
  deadline timestamptz,
  estimated_hours numeric(6,2) check (estimated_hours >= 0),
  actual_hours numeric(6,2) check (actual_hours >= 0),
  status task_status not null default 'TODO',
  started_at timestamptz,
  submitted_at timestamptz,
  completed_at timestamptz,
  quality_score numeric(5,2) check (quality_score between 0 and 100),
  review_note text,
  reviewed_by uuid references employees(id),
  reviewed_at timestamptz,
  reopen_count int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index tasks_assignee_idx on tasks(assignee_id, status);
create index tasks_project_idx on tasks(project_id);
create index tasks_deadline_idx on tasks(org_id, deadline) where status not in ('COMPLETED','CANCELLED');

create table task_events (
  id bigint generated always as identity primary key,
  task_id uuid not null references tasks(id) on delete cascade,
  org_id uuid not null,
  actor_id uuid,
  kind text not null,
  from_status task_status,
  to_status task_status,
  note text,
  created_at timestamptz not null default now()
);

create or replace function can_see_task(t tasks) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select t.assignee_id = current_employee_id()
      or t.assigned_by = current_employee_id()
      or has_perm('tasks.view_all')
      or (has_perm('tasks.view_team') and t.assignee_id is not null and is_in_my_team(t.assignee_id))
      or exists (select 1 from project_members pm where pm.project_id = t.project_id and pm.employee_id = current_employee_id())
      or exists (select 1 from projects p where p.id = t.project_id and p.manager_id = current_employee_id())
$$;

-- Assignees move work forward but can never grade themselves or self-complete.
create or replace function tasks_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); v_manager boolean;
begin
  new.updated_at := now();
  if auth.uid() is null then return new; end if;
  v_manager := has_perm('tasks.manage') and (new.assigned_by = v_me or has_perm('tasks.view_all') or is_in_my_team(new.assignee_id));
  if tg_op = 'INSERT' then
    if not v_manager and new.assignee_id is distinct from v_me then
      raise exception 'tasks.manage required to assign work to others' using errcode='42501';
    end if;
    new.assigned_by := v_me;
    new.quality_score := null; new.reviewed_by := null; new.reviewed_at := null;
    if new.status = 'COMPLETED' then new.status := 'TODO'; end if;
    return new;
  end if;
  -- review fields only change through review_task()
  if (new.quality_score is distinct from old.quality_score or new.reviewed_by is distinct from old.reviewed_by
      or new.reopen_count <> old.reopen_count)
     and coalesce(current_setting('app.in_review', true), '') <> 'on' then
    raise exception 'use review_task() to review work' using errcode='42501';
  end if;
  if new.status = 'COMPLETED' and old.status <> 'COMPLETED' and coalesce(current_setting('app.in_review', true), '') <> 'on' then
    raise exception 'tasks are completed through review' using errcode='42501';
  end if;
  if not v_manager then
    if old.assignee_id is distinct from v_me then raise exception 'not your task' using errcode='42501'; end if;
    if (new.title, new.description, new.assignee_id, new.deadline, new.priority, new.project_id, new.estimated_hours)
       is distinct from (old.title, old.description, old.assignee_id, old.deadline, old.priority, old.project_id, old.estimated_hours)
       and old.assigned_by is distinct from v_me then
      raise exception 'only the assigning manager can edit task details' using errcode='42501';
    end if;
    if new.status = 'CANCELLED' and old.assigned_by is distinct from v_me then
      raise exception 'only the assigning manager can cancel' using errcode='42501';
    end if;
  end if;
  if new.status = 'IN_PROGRESS' and new.started_at is null then new.started_at := now(); end if;
  if new.status = 'REVIEW' and old.status <> 'REVIEW' then new.submitted_at := now(); end if;
  return new;
end $$;
create trigger tasks_guard_trg before insert or update on tasks for each row execute function tasks_guard();

create or replace function tasks_history() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'INSERT' then
    insert into task_events(task_id, org_id, actor_id, kind, to_status) values (new.id, new.org_id, current_employee_id(), 'created', new.status);
  else
    if new.status <> old.status then
      insert into task_events(task_id, org_id, actor_id, kind, from_status, to_status)
      values (new.id, new.org_id, current_employee_id(), 'status', old.status, new.status);
    end if;
    if new.assignee_id is distinct from old.assignee_id then
      insert into task_events(task_id, org_id, actor_id, kind, note)
      values (new.id, new.org_id, current_employee_id(), 'reassigned', coalesce(new.assignee_id::text,'unassigned'));
    end if;
  end if;
  return new;
end $$;
create trigger tasks_history_trg after insert or update on tasks for each row execute function tasks_history();

-- Review = separate act from completion. Approve with a quality score, or send back (reopen).
create or replace function review_task(p_task uuid, p_approve boolean, p_quality numeric, p_note text default null)
returns tasks language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); v_t tasks;
begin
  select * into v_t from tasks where id = p_task and org_id = current_org_id() for update;
  if v_t.id is null then raise exception 'not found' using errcode='P0002'; end if;
  if v_t.status <> 'REVIEW' then raise exception 'task is not awaiting review' using errcode='P0001'; end if;
  if v_t.assignee_id = v_me then raise exception 'you cannot review your own task' using errcode='42501'; end if;
  if not (has_perm('tasks.review') and (v_t.assigned_by = v_me or has_perm('tasks.view_all') or is_in_my_team(v_t.assignee_id)
          or exists (select 1 from projects p where p.id = v_t.project_id and p.manager_id = v_me))) then
    raise exception 'not authorized to review this task' using errcode='42501';
  end if;
  if p_approve and (p_quality is null or p_quality < 0 or p_quality > 100) then
    raise exception 'quality score 0–100 required on approval' using errcode='P0001';
  end if;
  perform set_config('app.in_review', 'on', true);
  if p_approve then
    update tasks set status='COMPLETED', completed_at=coalesce(submitted_at, now()), quality_score=p_quality,
      review_note=p_note, reviewed_by=v_me, reviewed_at=now() where id=p_task returning * into v_t;
  else
    update tasks set status='IN_PROGRESS', reopen_count=reopen_count+1, review_note=p_note,
      reviewed_by=v_me, reviewed_at=now() where id=p_task returning * into v_t;
  end if;
  perform set_config('app.in_review', 'off', true);
  insert into task_events(task_id, org_id, actor_id, kind, note)
  values (v_t.id, v_t.org_id, v_me, case when p_approve then 'review.approved' else 'review.rejected' end,
          coalesce(p_note,'') || case when p_approve then ' [quality ' || p_quality || ']' else '' end);
  return v_t;
end $$;

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table holidays enable row level security;
alter table attendance_events enable row level security;
alter table attendance_corrections enable row level security;
alter table leave_types enable row level security;
alter table leave_requests enable row level security;
alter table daily_updates enable row level security;
alter table clients enable row level security;
alter table projects enable row level security;
alter table project_members enable row level security;
alter table tasks enable row level security;
alter table task_events enable row level security;

create policy holidays_read on holidays for select to authenticated using (org_id = current_org_id());
create policy holidays_write on holidays for all to authenticated
  using (org_id = current_org_id() and has_perm('attendance.manage'))
  with check (org_id = current_org_id() and has_perm('attendance.manage'));

create or replace function can_view_attendance(target uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select target = current_employee_id() or has_perm('attendance.view_all')
      or (has_perm('attendance.view_team') and is_in_my_team(target))
$$;

-- Events: read by scope; writes ONLY via record_attendance()/decide_attendance_correction().
create policy att_read on attendance_events for select to authenticated
  using (org_id = current_org_id() and can_view_attendance(employee_id));

create policy corr_read on attendance_corrections for select to authenticated
  using (org_id = current_org_id() and can_view_attendance(employee_id));
create policy corr_insert on attendance_corrections for insert to authenticated
  with check (org_id = current_org_id() and employee_id = current_employee_id() and status = 'PENDING'
              and decided_by is null and requested_time <= now());

create policy lt_read on leave_types for select to authenticated using (org_id = current_org_id());
create policy lt_write on leave_types for all to authenticated
  using (org_id = current_org_id() and has_perm('leave.manage'))
  with check (org_id = current_org_id() and has_perm('leave.manage'));

create policy leave_read on leave_requests for select to authenticated
  using (org_id = current_org_id() and (employee_id = current_employee_id() or has_perm('leave.view_all')
         or ((has_perm('leave.approve') or has_perm('attendance.view_team')) and is_in_my_team(employee_id))));
create policy leave_insert on leave_requests for insert to authenticated
  with check (org_id = current_org_id() and employee_id = current_employee_id() and status = 'PENDING' and decided_by is null);
create policy leave_cancel on leave_requests for update to authenticated
  using (employee_id = current_employee_id() and status = 'PENDING')
  with check (employee_id = current_employee_id() and status in ('PENDING','CANCELLED') and decided_by is null);

create policy du_read on daily_updates for select to authenticated
  using (org_id = current_org_id() and (employee_id = current_employee_id() or has_perm('people.view_all')
         or (has_perm('people.view_team') and is_in_my_team(employee_id))));
create policy du_insert on daily_updates for insert to authenticated
  with check (org_id = current_org_id() and employee_id = current_employee_id()
              and manager_comment is null and reviewed_by is null);
create policy du_update_own on daily_updates for update to authenticated
  using (employee_id = current_employee_id() and work_date >= current_date - 1 and reviewed_by is null)
  with check (employee_id = current_employee_id() and reviewed_by is null);
create policy du_review on daily_updates for update to authenticated
  using (org_id = current_org_id() and employee_id <> current_employee_id() and is_in_my_team(employee_id))
  with check (org_id = current_org_id());

create policy clients_read on clients for select to authenticated
  using (org_id = current_org_id() and (has_perm('clients.view_all') or relationship_manager_id = current_employee_id()));
create policy clients_write on clients for all to authenticated
  using (org_id = current_org_id() and has_perm('clients.manage'))
  with check (org_id = current_org_id() and has_perm('clients.manage'));

create or replace function is_project_member(p_project uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from project_members pm where pm.project_id = p_project and pm.employee_id = current_employee_id())
$$;
create or replace function project_in_my_org(p_project uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from projects p where p.id = p_project and p.org_id = current_org_id())
$$;

create policy projects_read on projects for select to authenticated
  using (org_id = current_org_id() and (has_perm('projects.view_all') or manager_id = current_employee_id()
         or is_project_member(id)));
create policy projects_write on projects for all to authenticated
  using (org_id = current_org_id() and has_perm('projects.manage'))
  with check (org_id = current_org_id() and has_perm('projects.manage'));

create policy pm_read on project_members for select to authenticated
  using (project_in_my_org(project_id));
create policy pm_write on project_members for all to authenticated
  using (has_perm('projects.manage') and project_in_my_org(project_id))
  with check (has_perm('projects.manage') and project_in_my_org(project_id));

create policy tasks_read on tasks for select to authenticated
  using (org_id = current_org_id() and can_see_task(tasks));
create policy tasks_insert on tasks for insert to authenticated
  with check (org_id = current_org_id());               -- tasks_guard enforces who may assign whom
create policy tasks_update on tasks for update to authenticated
  using (org_id = current_org_id() and can_see_task(tasks))
  with check (org_id = current_org_id());

create policy task_events_read on task_events for select to authenticated
  using (exists (select 1 from tasks t where t.id = task_id and t.org_id = current_org_id() and can_see_task(t)));

-- >>> 0003_performance_payroll.sql
-- =============================================================================
-- 0003 Performance & Payroll
-- Salary data is visible ONLY to the employee themself and to roles holding
-- payroll.view_all. Managers do not inherit salary visibility.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Performance
-- ---------------------------------------------------------------------------
create or replace function valid_weights(w jsonb) returns boolean language sql immutable as $$
  select jsonb_typeof(w) = 'object'
     and not exists (select 1 from jsonb_object_keys(w) k where k not in
         ('task_completion','task_quality','on_time_delivery','productivity','attendance','daily_updates','manager_review','rework'))
     and not exists (select 1 from jsonb_each(w) e where jsonb_typeof(e.value) <> 'number' or (e.value)::numeric < 0)
     and (select coalesce(sum((value)::numeric), 0) from jsonb_each(w)) = 100
$$;

create table performance_policies (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  name text not null,
  department_id uuid references departments(id) on delete cascade,
  role app_role,
  weights jsonb not null check (valid_weights(weights)),
  min_coverage numeric(5,2) not null default 60 check (min_coverage between 0 and 100),
  category_thresholds jsonb not null default '{"EXCEPTIONAL":90,"EXCELLENT":80,"GOOD":65,"NEEDS_IMPROVEMENT":50}',
  effective_from date not null default current_date,
  is_active boolean not null default true,
  created_by uuid references employees(id),
  created_at timestamptz not null default now()
);

create type snapshot_status as enum ('DRAFT','APPROVED','SUPERSEDED');

create table performance_snapshots (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  policy_id uuid not null references performance_policies(id),
  period_start date not null,
  period_end date not null,
  metrics jsonb not null,          -- raw inputs + source record ids
  components jsonb not null,       -- per-dimension score, weight, contribution
  computed_score numeric(5,2),     -- null = insufficient data
  adjustment numeric(5,2) not null default 0,
  final_score numeric(5,2),
  category text,
  coverage numeric(5,2) not null,
  status snapshot_status not null default 'DRAFT',
  computed_by uuid references employees(id),
  approved_by uuid references employees(id),
  approved_at timestamptz,
  created_at timestamptz not null default now(),
  check (period_end >= period_start)
);
create unique index perf_one_live_snapshot on performance_snapshots(employee_id, period_start, period_end)
  where status <> 'SUPERSEDED';

create table score_adjustments (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  snapshot_id uuid not null references performance_snapshots(id) on delete cascade,
  delta numeric(5,2) not null check (delta between -20 and 20 and delta <> 0),
  reason text not null check (length(reason) >= 10),
  adjusted_by uuid not null references employees(id),
  created_at timestamptz not null default now()
);

create table manager_reviews (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  reviewer_id uuid not null references employees(id),
  period_start date not null,
  period_end date not null,
  rating numeric(5,2) not null check (rating between 0 and 100),
  shared_comments text,              -- visible to the employee
  created_at timestamptz not null default now(),
  unique (employee_id, reviewer_id, period_start, period_end),
  check (employee_id <> reviewer_id)
);
-- Confidential notes live in a separate table the employee can never read.
create table manager_review_notes (
  review_id uuid primary key references manager_reviews(id) on delete cascade,
  org_id uuid not null references organizations(id) on delete cascade,
  private_notes text not null
);

create table performance_review_requests (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  snapshot_id uuid not null references performance_snapshots(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  message text not null check (length(message) between 10 and 2000),
  status request_status not null default 'PENDING',
  response text,
  responded_by uuid references employees(id),
  created_at timestamptz not null default now()
);

create or replace function can_view_performance(target uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select target = current_employee_id() or has_perm('performance.view_all')
      or (has_perm('performance.view_team') and is_in_my_team(target))
$$;

create or replace function adjust_snapshot(p_snapshot uuid, p_delta numeric, p_reason text)
returns performance_snapshots language plpgsql security definer set search_path = public, pg_temp as $$
declare v_s performance_snapshots; v_me uuid := current_employee_id(); v_total numeric;
begin
  select * into v_s from performance_snapshots where id = p_snapshot and org_id = current_org_id() for update;
  if v_s.id is null then raise exception 'not found' using errcode='P0002'; end if;
  if v_s.status <> 'DRAFT' then raise exception 'only draft snapshots can be adjusted' using errcode='P0001'; end if;
  if v_s.employee_id = v_me then raise exception 'cannot adjust your own score' using errcode='42501'; end if;
  if not (has_perm('performance.configure') or (has_perm('performance.review') and is_in_my_team(v_s.employee_id))) then
    raise exception 'not authorized' using errcode='42501';
  end if;
  if v_s.computed_score is null then raise exception 'cannot adjust a score with insufficient data' using errcode='P0001'; end if;
  insert into score_adjustments(org_id, snapshot_id, delta, reason, adjusted_by) values (v_s.org_id, v_s.id, p_delta, p_reason, v_me);
  select coalesce(sum(delta),0) into v_total from score_adjustments where snapshot_id = v_s.id;
  update performance_snapshots set adjustment = v_total,
    final_score = greatest(0, least(100, computed_score + v_total)) where id = v_s.id returning * into v_s;
  perform _audit(v_s.org_id, 'performance.adjusted', 'performance_snapshot', v_s.id::text,
    jsonb_build_object('delta', p_delta, 'reason', p_reason));
  return v_s;
end $$;

create or replace function approve_snapshot(p_snapshot uuid)
returns performance_snapshots language plpgsql security definer set search_path = public, pg_temp as $$
declare v_s performance_snapshots; v_me uuid := current_employee_id();
begin
  select * into v_s from performance_snapshots where id = p_snapshot and org_id = current_org_id() for update;
  if v_s.id is null then raise exception 'not found' using errcode='P0002'; end if;
  if v_s.status <> 'DRAFT' then raise exception 'already finalised' using errcode='P0001'; end if;
  if v_s.employee_id = v_me then raise exception 'cannot approve your own performance' using errcode='42501'; end if;
  if not (has_perm('performance.configure') or (has_perm('performance.review') and is_in_my_team(v_s.employee_id))) then
    raise exception 'not authorized' using errcode='42501';
  end if;
  update performance_snapshots set status='APPROVED', approved_by=v_me, approved_at=now() where id=v_s.id returning * into v_s;
  perform _audit(v_s.org_id, 'performance.approved', 'performance_snapshot', v_s.id::text,
    jsonb_build_object('final_score', v_s.final_score));
  return v_s;
end $$;

-- ---------------------------------------------------------------------------
-- Compensation
-- ---------------------------------------------------------------------------
create type pay_type as enum ('FIXED','FIXED_PLUS_VARIABLE','INCENTIVE_ONLY');

create table incentive_policies (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  name text not null,
  department_id uuid references departments(id) on delete cascade,
  -- [{ "min": 90, "pct": 100 }, { "min": 80, "pct": 75 }, ...]  score >= min → pct of target
  slabs jsonb not null check (jsonb_typeof(slabs) = 'array' and jsonb_array_length(slabs) between 1 and 20),
  cap_amount numeric(12,2) check (cap_amount >= 0),
  prorate boolean not null default true,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

create table salary_structures (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  effective_from date not null,
  effective_to date,
  pay_type pay_type not null default 'FIXED',
  base_monthly numeric(12,2) not null default 0 check (base_monthly >= 0),
  allowances jsonb not null default '[]',     -- [{ "name": "Travel", "amount": 2000 }]
  deductions jsonb not null default '[]',     -- approved recurring deductions
  target_incentive numeric(12,2) not null default 0 check (target_incentive >= 0),
  incentive_policy_id uuid references incentive_policies(id),
  attendance_incentive numeric(12,2) not null default 0 check (attendance_incentive >= 0),
  notes text,
  created_by uuid references employees(id),
  created_at timestamptz not null default now(),
  check (effective_to is null or effective_to >= effective_from),
  check (pay_type <> 'INCENTIVE_ONLY' or base_monthly = 0)
);
alter table salary_structures add constraint salary_no_overlap exclude using gist (
  employee_id with =, daterange(effective_from, coalesce(effective_to, 'infinity'::date), '[]') with &&
);

create type payroll_status as enum ('DRAFT','REVIEW','APPROVED','PROCESSED','PAID','REJECTED','CANCELLED');

create table payroll_runs (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  period_start date not null,
  period_end date not null,
  status payroll_status not null default 'DRAFT',
  created_by uuid not null references employees(id),
  submitted_by uuid references employees(id),
  submitted_at timestamptz,
  approved_by uuid references employees(id),
  approved_at timestamptz,
  processed_at timestamptz,
  paid_at timestamptz,
  rejection_note text,
  notes text,
  created_at timestamptz not null default now(),
  check (period_end >= period_start)
);
create unique index payroll_one_live_run on payroll_runs(org_id, period_start, period_end)
  where status not in ('CANCELLED','REJECTED');

create table payroll_entries (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  run_id uuid not null references payroll_runs(id) on delete cascade,
  employee_id uuid not null references employees(id),
  structure_id uuid not null references salary_structures(id),
  snapshot_id uuid references performance_snapshots(id),
  period_days int not null,
  employed_days int not null,
  lop_days numeric(5,1) not null default 0,
  payable_days numeric(5,1) not null,
  base_amount numeric(12,2) not null,
  allowances_amount numeric(12,2) not null,
  incentive_amount numeric(12,2) not null,
  attendance_incentive_amount numeric(12,2) not null,
  bonus_amount numeric(12,2) not null default 0,
  reimbursement_amount numeric(12,2) not null default 0,
  deductions_amount numeric(12,2) not null,
  gross_amount numeric(12,2) not null,
  net_amount numeric(12,2) not null,
  breakdown jsonb not null,           -- every line + the reason it applied or didn't
  payment_status text not null default 'UNPAID' check (payment_status in ('UNPAID','PAID','FAILED')),
  payment_reference text,
  payment_method text,
  paid_on date,
  payment_confirmed_by uuid references employees(id),
  created_at timestamptz not null default now(),
  unique (run_id, employee_id)
);
create index payroll_entries_emp_idx on payroll_entries(employee_id);

-- Entries are frozen once the run leaves DRAFT, except the payment fields via mark_entry_paid().
create or replace function payroll_entries_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_status payroll_status;
begin
  select status into v_status from payroll_runs where id = coalesce(new.run_id, old.run_id);
  if coalesce(current_setting('app.payroll_payment', true), '') = 'on' then
    return coalesce(new, old);
  end if;
  if v_status <> 'DRAFT' then
    raise exception 'payroll entries are locked once the run leaves DRAFT' using errcode='42501';
  end if;
  if tg_op <> 'DELETE' then
    new.payment_status := 'UNPAID'; new.payment_reference := null; new.paid_on := null; new.payment_confirmed_by := null;
  end if;
  return coalesce(new, old);
end $$;
create trigger payroll_entries_guard_trg before insert or update or delete on payroll_entries
  for each row execute function payroll_entries_guard();

create or replace function payroll_transition(p_run uuid, p_to payroll_status, p_note text default null)
returns payroll_runs language plpgsql security definer set search_path = public, pg_temp as $$
declare v_r payroll_runs; v_me uuid := current_employee_id(); v_count int;
begin
  select * into v_r from payroll_runs where id = p_run and org_id = current_org_id() for update;
  if v_r.id is null then raise exception 'not found' using errcode='P0002'; end if;

  if p_to = 'REVIEW' then
    if v_r.status not in ('DRAFT') then raise exception 'only drafts can be submitted' using errcode='P0001'; end if;
    if not has_perm('payroll.manage') then raise exception 'payroll.manage required' using errcode='42501'; end if;
    select count(*) into v_count from payroll_entries where run_id = p_run;
    if v_count = 0 then raise exception 'run has no entries' using errcode='P0001'; end if;
    update payroll_runs set status='REVIEW', submitted_by=v_me, submitted_at=now() where id=p_run returning * into v_r;

  elsif p_to = 'DRAFT' then
    if v_r.status <> 'REVIEW' then raise exception 'only runs in review can return to draft' using errcode='P0001'; end if;
    if not has_perm('payroll.manage') then raise exception 'payroll.manage required' using errcode='42501'; end if;
    update payroll_runs set status='DRAFT', submitted_by=null, submitted_at=null where id=p_run returning * into v_r;

  elsif p_to in ('APPROVED','REJECTED') then
    if v_r.status <> 'REVIEW' then raise exception 'run must be in REVIEW' using errcode='P0001'; end if;
    if not has_perm('payroll.approve') then raise exception 'payroll.approve required' using errcode='42501'; end if;
    -- Segregation of duties: the preparer/submitter cannot approve, nor can anyone paid in this run.
    if v_me in (v_r.created_by, v_r.submitted_by) then
      raise exception 'the person who prepared or submitted a run cannot approve it' using errcode='42501';
    end if;
    if exists (select 1 from payroll_entries where run_id = p_run and employee_id = v_me) then
      raise exception 'you cannot approve a payroll run that includes your own salary' using errcode='42501';
    end if;
    if p_to = 'REJECTED' and coalesce(length(trim(p_note)),0) < 3 then
      raise exception 'rejection needs a note' using errcode='P0001';
    end if;
    update payroll_runs set status=p_to, approved_by=case when p_to='APPROVED' then v_me end,
      approved_at=case when p_to='APPROVED' then now() end, rejection_note=case when p_to='REJECTED' then p_note end
    where id=p_run returning * into v_r;

  elsif p_to = 'PROCESSED' then
    if v_r.status <> 'APPROVED' then raise exception 'run must be APPROVED' using errcode='P0001'; end if;
    if not has_perm('payroll.pay') and current_role_name() <> 'SUPER_ADMIN' then
      raise exception 'payroll.pay required' using errcode='42501'; end if;
    update payroll_runs set status='PROCESSED', processed_at=now() where id=p_run returning * into v_r;

  elsif p_to = 'CANCELLED' then
    if v_r.status in ('PROCESSED','PAID') then raise exception 'processed runs cannot be cancelled' using errcode='P0001'; end if;
    if not has_perm('payroll.manage') then raise exception 'payroll.manage required' using errcode='42501'; end if;
    update payroll_runs set status='CANCELLED', notes=coalesce(p_note, notes) where id=p_run returning * into v_r;

  elsif p_to = 'PAID' then
    raise exception 'runs become PAID automatically once every entry has a confirmed payment' using errcode='P0001';
  else
    raise exception 'unsupported transition' using errcode='P0001';
  end if;

  perform _audit(v_r.org_id, 'payroll.' || lower(p_to::text), 'payroll_run', v_r.id::text,
    jsonb_build_object('period', v_r.period_start || '..' || v_r.period_end, 'note', p_note));
  return v_r;
end $$;

-- Never "paid" without a payment reference recorded by an authorised person.
create or replace function mark_entry_paid(p_entry uuid, p_reference text, p_method text, p_paid_on date)
returns payroll_entries language plpgsql security definer set search_path = public, pg_temp as $$
declare v_e payroll_entries; v_r payroll_runs; v_me uuid := current_employee_id();
begin
  if coalesce(length(trim(p_reference)),0) < 4 then raise exception 'a payment reference (UTR / txn id) is required' using errcode='P0001'; end if;
  if p_method not in ('BANK_TRANSFER','UPI','CHEQUE','CASH') then raise exception 'invalid payment method' using errcode='P0001'; end if;
  select * into v_e from payroll_entries where id = p_entry and org_id = current_org_id() for update;
  if v_e.id is null then raise exception 'not found' using errcode='P0002'; end if;
  select * into v_r from payroll_runs where id = v_e.run_id for update;
  if v_r.status <> 'PROCESSED' then raise exception 'run must be PROCESSED before recording payments' using errcode='P0001'; end if;
  if not has_perm('payroll.pay') and current_role_name() <> 'SUPER_ADMIN' then raise exception 'payroll.pay required' using errcode='42501'; end if;
  if v_e.employee_id = v_me then raise exception 'cannot confirm your own salary payment' using errcode='42501'; end if;
  if v_e.payment_status = 'PAID' then raise exception 'already paid' using errcode='P0001'; end if;
  perform set_config('app.payroll_payment', 'on', true);
  update payroll_entries set payment_status='PAID', payment_reference=trim(p_reference), payment_method=p_method,
    paid_on=p_paid_on, payment_confirmed_by=v_me where id=p_entry returning * into v_e;
  perform set_config('app.payroll_payment', 'off', true);
  if not exists (select 1 from payroll_entries where run_id = v_r.id and payment_status <> 'PAID') then
    update payroll_runs set status='PAID', paid_at=now() where id=v_r.id;
  end if;
  perform _audit(v_e.org_id, 'payroll.entry_paid', 'payroll_entry', v_e.id::text,
    jsonb_build_object('run_id', v_r.id, 'method', p_method));
  return v_e;
end $$;

-- Sensitive-read log (called by the app whenever salary data is rendered/exported).
create or replace function log_salary_access(p_entity text, p_entity_id text, p_subject uuid, p_purpose text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform log_audit('salary.viewed', p_entity, p_entity_id, jsonb_build_object('subject', p_subject, 'purpose', p_purpose));
end $$;

create or replace function salary_audit() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform _audit(coalesce(new.org_id, old.org_id), 'salary_structure.' || lower(tg_op), 'salary_structure',
    coalesce(new.id, old.id)::text, jsonb_build_object('employee_id', coalesce(new.employee_id, old.employee_id)));
  return coalesce(new, old);
end $$;
create trigger salary_audit_trg after insert or update or delete on salary_structures
  for each row execute function salary_audit();

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table performance_policies enable row level security;
alter table performance_snapshots enable row level security;
alter table score_adjustments enable row level security;
alter table manager_reviews enable row level security;
alter table manager_review_notes enable row level security;
alter table performance_review_requests enable row level security;
alter table incentive_policies enable row level security;
alter table salary_structures enable row level security;
alter table payroll_runs enable row level security;
alter table payroll_entries enable row level security;

create policy pp_read on performance_policies for select to authenticated using (org_id = current_org_id());
create policy pp_write on performance_policies for all to authenticated
  using (org_id = current_org_id() and has_perm('performance.configure'))
  with check (org_id = current_org_id() and has_perm('performance.configure'));

create policy ps_read on performance_snapshots for select to authenticated
  using (org_id = current_org_id() and can_view_performance(employee_id));
create policy ps_insert on performance_snapshots for insert to authenticated
  with check (org_id = current_org_id() and status = 'DRAFT' and employee_id <> current_employee_id()
              and (has_perm('performance.configure') or (has_perm('performance.review') and is_in_my_team(employee_id))));
create policy ps_supersede on performance_snapshots for update to authenticated
  using (org_id = current_org_id() and status = 'DRAFT' and employee_id <> current_employee_id()
         and (has_perm('performance.configure') or (has_perm('performance.review') and is_in_my_team(employee_id))))
  with check (status = 'SUPERSEDED');

create policy sa_read on score_adjustments for select to authenticated
  using (exists (select 1 from performance_snapshots s where s.id = snapshot_id and s.org_id = current_org_id()
                 and can_view_performance(s.employee_id)));

create policy mr_read on manager_reviews for select to authenticated
  using (org_id = current_org_id() and can_view_performance(employee_id));
create policy mr_write on manager_reviews for insert to authenticated
  with check (org_id = current_org_id() and reviewer_id = current_employee_id() and employee_id <> current_employee_id()
              and has_perm('performance.review') and (is_in_my_team(employee_id) or has_perm('performance.view_all')));

-- Employees can NEVER read confidential notes — not even about themselves.
create policy mrn_read on manager_review_notes for select to authenticated
  using (org_id = current_org_id() and exists (
    select 1 from manager_reviews r where r.id = review_id and r.employee_id <> current_employee_id()
      and (r.reviewer_id = current_employee_id() or has_perm('performance.view_all'))));
create policy mrn_write on manager_review_notes for insert to authenticated
  with check (org_id = current_org_id() and exists (
    select 1 from manager_reviews r where r.id = review_id and r.reviewer_id = current_employee_id()));

create policy prr_read on performance_review_requests for select to authenticated
  using (org_id = current_org_id() and (employee_id = current_employee_id()
         or has_perm('performance.view_all') or (has_perm('performance.review') and is_in_my_team(employee_id))));
create policy prr_insert on performance_review_requests for insert to authenticated
  with check (org_id = current_org_id() and employee_id = current_employee_id() and status = 'PENDING'
              and exists (select 1 from performance_snapshots s where s.id = snapshot_id and s.employee_id = current_employee_id()));
create policy prr_respond on performance_review_requests for update to authenticated
  using (org_id = current_org_id() and employee_id <> current_employee_id()
         and (has_perm('performance.view_all') or (has_perm('performance.review') and is_in_my_team(employee_id))))
  with check (org_id = current_org_id());

create policy ip_read on incentive_policies for select to authenticated
  using (org_id = current_org_id() and (has_perm('payroll.view_all') or has_perm('salary.manage')));
create policy ip_write on incentive_policies for all to authenticated
  using (org_id = current_org_id() and has_perm('salary.manage'))
  with check (org_id = current_org_id() and has_perm('salary.manage'));

-- Salary: self or payroll roles. Managers deliberately excluded.
create policy ss_read on salary_structures for select to authenticated
  using (org_id = current_org_id() and (employee_id = current_employee_id() or has_perm('payroll.view_all')));
create policy ss_write on salary_structures for insert to authenticated
  with check (org_id = current_org_id() and has_perm('salary.manage') and employee_id <> current_employee_id());
create policy ss_update on salary_structures for update to authenticated
  using (org_id = current_org_id() and has_perm('salary.manage') and employee_id <> current_employee_id())
  with check (org_id = current_org_id() and employee_id <> current_employee_id());

create policy pr_read on payroll_runs for select to authenticated
  using (org_id = current_org_id() and (has_perm('payroll.view_all') or has_perm('payroll.approve')));
create policy pr_insert on payroll_runs for insert to authenticated
  with check (org_id = current_org_id() and has_perm('payroll.manage') and status = 'DRAFT' and created_by = current_employee_id());

-- Narrow definer helper: employees can't read payroll_runs, but may learn whether their own run is released.
create or replace function payroll_run_released(p_run uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from payroll_runs r where r.id = p_run and r.org_id = current_org_id()
                 and r.status in ('APPROVED','PROCESSED','PAID'))
$$;

create policy pe_read on payroll_entries for select to authenticated
  using (org_id = current_org_id() and (
    (employee_id = current_employee_id() and payroll_run_released(run_id))
    or has_perm('payroll.view_all') or has_perm('payroll.approve')));
create policy pe_write on payroll_entries for insert to authenticated
  with check (org_id = current_org_id() and has_perm('payroll.manage') and employee_id <> current_employee_id()
              and exists (select 1 from payroll_runs r where r.id = run_id and r.org_id = current_org_id() and r.status = 'DRAFT'));
create policy pe_delete on payroll_entries for delete to authenticated
  using (org_id = current_org_id() and has_perm('payroll.manage')
         and exists (select 1 from payroll_runs r where r.id = run_id and r.status = 'DRAFT'));

-- SUPER_ADMIN gets payroll.approve + payroll.pay implicitly via has_perm(). Give HR the explicit grants
-- by configuration in /settings/roles if your policy wants HR to approve (default: Super Admin approves).

-- >>> 0004_crm_notifications.sql
-- =============================================================================
-- 0004 CRM intake, notifications, email outbox (Resend), rate limits
-- Enquiries are persisted BEFORE any email is attempted.
-- =============================================================================
create type lead_status as enum ('NEW','CONTACTED','QUALIFIED','PROPOSAL','NEGOTIATION','WON','LOST');
create type lead_source as enum ('WEBSITE','PROJECT_ENQUIRY','REFERRAL','CAMPAIGN','MANUAL','OTHER');

create table leads (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  name text not null check (length(name) between 1 and 200),
  email text check (email is null or email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  phone text,
  company text,
  service_interest text,
  description text,
  source lead_source not null default 'MANUAL',
  source_detail text,
  status lead_status not null default 'NEW',
  priority priority_level not null default 'MEDIUM',
  assigned_to uuid references employees(id) on delete set null,
  next_follow_up_at timestamptz,
  lost_reason text,
  phone_normalized text generated always as (right(regexp_replace(coalesce(phone,''), '\D', '', 'g'), 10)) stored,
  email_normalized text generated always as (lower(trim(email))) stored,
  duplicate_of uuid references leads(id) on delete set null,
  converted_client_id uuid references clients(id) on delete set null,
  created_by uuid references employees(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index leads_org_status_idx on leads(org_id, status, created_at desc);
create index leads_email_idx on leads(org_id, email_normalized);
create index leads_phone_idx on leads(org_id, phone_normalized);
create trigger leads_touch before update on leads for each row execute function touch_updated_at();

create table lead_activities (
  id bigint generated always as identity primary key,
  org_id uuid not null references organizations(id) on delete cascade,
  lead_id uuid not null references leads(id) on delete cascade,
  actor_id uuid references employees(id),
  kind text not null check (kind in ('NOTE','CALL','EMAIL','MEETING','STATUS','ASSIGNED','SYSTEM')),
  body text,
  created_at timestamptz not null default now()
);

create or replace function find_lead_duplicate(p_org uuid, p_email text, p_phone text, p_exclude uuid default null)
returns uuid language sql stable security definer set search_path = public, pg_temp as $$
  select id from leads
  where org_id = p_org and duplicate_of is null and (p_exclude is null or id <> p_exclude)
    and ((p_email is not null and email_normalized = lower(trim(p_email)))
      or (length(right(regexp_replace(coalesce(p_phone,''),'\D','','g'),10)) = 10
          and phone_normalized = right(regexp_replace(coalesce(p_phone,''),'\D','','g'),10)))
  order by created_at asc limit 1
$$;

create or replace function leads_before_insert() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.duplicate_of is null then
    new.duplicate_of := find_lead_duplicate(new.org_id, new.email, new.phone, new.id);
  end if;
  return new;
end $$;
create trigger leads_dedupe before insert on leads for each row execute function leads_before_insert();

create or replace function leads_activity() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'INSERT' then
    insert into lead_activities(org_id, lead_id, actor_id, kind, body)
    values (new.org_id, new.id, current_employee_id(), 'SYSTEM',
      'Lead created from ' || new.source || case when new.duplicate_of is not null then ' (possible duplicate)' else '' end);
  else
    if new.status <> old.status then
      insert into lead_activities(org_id, lead_id, actor_id, kind, body)
      values (new.org_id, new.id, current_employee_id(), 'STATUS', old.status || ' → ' || new.status);
    end if;
    if new.assigned_to is distinct from old.assigned_to then
      insert into lead_activities(org_id, lead_id, actor_id, kind, body)
      values (new.org_id, new.id, current_employee_id(), 'ASSIGNED', coalesce(new.assigned_to::text, 'unassigned'));
    end if;
  end if;
  return new;
end $$;
create trigger leads_activity_trg after insert or update on leads for each row execute function leads_activity();

-- ---------------------------------------------------------------------------
-- Notifications + email outbox
-- ---------------------------------------------------------------------------
create table notifications (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  recipient_id uuid not null references employees(id) on delete cascade,
  category text not null,
  title text not null,
  body text,
  link text check (link is null or link ~ '^/'),
  dedupe_key text,
  read_at timestamptz,
  created_at timestamptz not null default now(),
  unique (recipient_id, dedupe_key)
);
create index notifications_recipient_idx on notifications(recipient_id, read_at, created_at desc);

create type email_status as enum ('QUEUED','SENDING','SENT','FAILED','SKIPPED');

create table email_outbox (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  to_email text not null,
  recipient_employee_id uuid references employees(id) on delete set null,
  template text not null,
  payload jsonb not null default '{}',
  status email_status not null default 'QUEUED',
  attempts int not null default 0,
  max_attempts int not null default 5,
  next_attempt_at timestamptz not null default now(),
  last_error text,
  provider_message_id text,
  dedupe_key text not null,
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  unique (org_id, dedupe_key)
);
create index email_outbox_due_idx on email_outbox(next_attempt_at) where status in ('QUEUED','FAILED');

create table rate_limits (
  bucket text primary key,
  window_start timestamptz not null,
  hits int not null
);

-- Fixed-window limiter usable from the service role (public intake) and authenticated APIs.
create or replace function hit_rate_limit(p_bucket text, p_limit int, p_window_seconds int)
returns boolean language plpgsql security definer set search_path = public, pg_temp as $$
declare v_now timestamptz := now(); v_hits int;
begin
  insert into rate_limits(bucket, window_start, hits) values (p_bucket, v_now, 1)
  on conflict (bucket) do update set
    hits = case when rate_limits.window_start < v_now - make_interval(secs => p_window_seconds) then 1 else rate_limits.hits + 1 end,
    window_start = case when rate_limits.window_start < v_now - make_interval(secs => p_window_seconds) then v_now else rate_limits.window_start end
  returning hits into v_hits;
  return v_hits <= p_limit;
end $$;

create or replace function notify(p_org uuid, p_recipient uuid, p_category text, p_title text, p_body text, p_link text, p_dedupe text)
returns void language sql security definer set search_path = public, pg_temp as $$
  insert into notifications(org_id, recipient_id, category, title, body, link, dedupe_key)
  values (p_org, p_recipient, p_category, p_title, p_body, p_link, p_dedupe)
  on conflict (recipient_id, dedupe_key) do nothing;
$$;

create or replace function enqueue_email(p_org uuid, p_to text, p_recipient uuid, p_template text, p_payload jsonb, p_dedupe text)
returns void language sql security definer set search_path = public, pg_temp as $$
  insert into email_outbox(org_id, to_email, recipient_employee_id, template, payload, dedupe_key)
  values (p_org, lower(trim(p_to)), p_recipient, p_template, coalesce(p_payload,'{}'), p_dedupe)
  on conflict (org_id, dedupe_key) do nothing;
$$;

-- Public website → CRM. Service role only. One transaction: lead + activity + notifications + email jobs.
create or replace function ingest_enquiry(p_org_slug text, p jsonb, p_alert_email text default null)
returns jsonb language plpgsql security definer set search_path = public, pg_temp as $$
declare v_org uuid; v_lead leads; v_src lead_source; r record;
begin
  select id into v_org from organizations where slug = p_org_slug;
  if v_org is null then raise exception 'unknown organization'; end if;
  v_src := case when p->>'kind' = 'project' then 'PROJECT_ENQUIRY'::lead_source else 'WEBSITE'::lead_source end;
  insert into leads(org_id, name, email, phone, company, service_interest, description, source, source_detail)
  values (v_org, left(p->>'name',200), nullif(lower(trim(p->>'email')),''), nullif(p->>'phone',''),
          nullif(p->>'company',''), nullif(p->>'service',''), left(p->>'message', 5000), v_src, left(p->>'page', 300))
  returning * into v_lead;

  for r in select e.id, e.official_email from employees e
           where e.org_id = v_org and e.status <> 'EXITED'
             and (e.role = 'SUPER_ADMIN' or exists (select 1 from role_permissions rp
                  where rp.org_id = v_org and rp.role = e.role and rp.permission = 'crm.assign'))
  loop
    perform notify(v_org, r.id, 'CRM', 'New enquiry: ' || v_lead.name,
      coalesce(v_lead.service_interest, 'Website enquiry'), '/leads/' || v_lead.id, 'lead:' || v_lead.id);
  end loop;

  if p_alert_email is not null and length(p_alert_email) > 3 then
    perform enqueue_email(v_org, p_alert_email, null, 'lead.new_internal',
      jsonb_build_object('lead_id', v_lead.id, 'name', v_lead.name, 'service', v_lead.service_interest,
                         'duplicate', v_lead.duplicate_of is not null), 'lead.new:' || v_lead.id);
  end if;
  if v_lead.email is not null then
    perform enqueue_email(v_org, v_lead.email, null, 'lead.acknowledgement',
      jsonb_build_object('name', v_lead.name), 'lead.ack:' || v_lead.id);
  end if;
  return jsonb_build_object('lead_id', v_lead.id, 'duplicate', v_lead.duplicate_of is not null);
end $$;

-- Atomically claim a batch of due emails for the worker (service role).
create or replace function claim_email_batch(p_limit int default 20)
returns setof email_outbox language sql security definer set search_path = public, pg_temp as $$
  update email_outbox set status = 'SENDING', attempts = attempts + 1
  where id in (
    select id from email_outbox
    where status in ('QUEUED','FAILED') and next_attempt_at <= now() and attempts < max_attempts
    order by next_attempt_at limit p_limit for update skip locked)
  returning *;
$$;

-- Task assignment → in-app notification + email job (respects the event-first rule).
create or replace function tasks_notify() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_email text;
begin
  if new.assignee_id is not null and (tg_op = 'INSERT' or new.assignee_id is distinct from old.assignee_id)
     and new.assignee_id is distinct from current_employee_id() then
    perform notify(new.org_id, new.assignee_id, 'TASKS', 'New task: ' || new.title, null, '/tasks?focus=' || new.id,
                   'task.assigned:' || new.id || ':' || new.assignee_id);
    select official_email into v_email from employees where id = new.assignee_id;
    perform enqueue_email(new.org_id, v_email, new.assignee_id, 'task.assigned',
      jsonb_build_object('task_id', new.id, 'title', new.title, 'deadline', new.deadline),
      'task.assigned:' || new.id || ':' || new.assignee_id);
  end if;
  if tg_op = 'UPDATE' and new.status = 'REVIEW' and old.status <> 'REVIEW' and new.assigned_by is not null then
    perform notify(new.org_id, new.assigned_by, 'TASKS', 'Ready for review: ' || new.title, null,
                   '/tasks?focus=' || new.id, 'task.review:' || new.id || ':' || new.reopen_count);
  end if;
  return new;
end $$;
create trigger tasks_notify_trg after insert or update on tasks for each row execute function tasks_notify();

create or replace function leave_notify() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_mgr uuid;
begin
  if tg_op = 'INSERT' then
    select manager_id into v_mgr from employees where id = new.employee_id;
    if v_mgr is not null then
      perform notify(new.org_id, v_mgr, 'LEAVE', 'Leave request awaiting approval', null, '/approvals', 'leave.req:' || new.id);
    end if;
  elsif new.status <> old.status and new.status in ('APPROVED','REJECTED') then
    perform notify(new.org_id, new.employee_id, 'LEAVE', 'Leave ' || lower(new.status::text), new.decision_note, '/leave',
                   'leave.decision:' || new.id);
  end if;
  return new;
end $$;
create trigger leave_notify_trg after insert or update on leave_requests for each row execute function leave_notify();

create or replace function payroll_notify() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record;
begin
  if new.status = 'APPROVED' and old.status <> 'APPROVED' then
    for r in select pe.employee_id, e.official_email from payroll_entries pe join employees e on e.id = pe.employee_id
             where pe.run_id = new.id loop
      perform notify(new.org_id, r.employee_id, 'PAYROLL', 'Your payslip is available', null, '/payroll/my-salary',
                     'payslip:' || new.id || ':' || r.employee_id);
      -- Email carries NO amounts — only a link to the authenticated payslip page.
      perform enqueue_email(new.org_id, r.official_email, r.employee_id, 'payroll.payslip_available',
        jsonb_build_object('period_start', new.period_start, 'period_end', new.period_end),
        'payslip:' || new.id || ':' || r.employee_id);
    end loop;
  end if;
  return new;
end $$;
create trigger payroll_notify_trg after update on payroll_runs for each row execute function payroll_notify();

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table leads enable row level security;
alter table lead_activities enable row level security;
alter table notifications enable row level security;
alter table email_outbox enable row level security;
alter table rate_limits enable row level security;

create policy leads_read on leads for select to authenticated
  using (org_id = current_org_id() and (has_perm('crm.view_all') or assigned_to = current_employee_id()
         or (has_perm('crm.manage') and assigned_to is null)));
create policy leads_insert on leads for insert to authenticated
  with check (org_id = current_org_id() and (has_perm('crm.manage') or has_perm('crm.view_all')) and source <> 'WEBSITE');
create policy leads_update on leads for update to authenticated
  using (org_id = current_org_id() and (has_perm('crm.assign') or (has_perm('crm.manage') and assigned_to = current_employee_id())))
  with check (org_id = current_org_id() and (has_perm('crm.assign') or assigned_to = current_employee_id()));

create policy la_read on lead_activities for select to authenticated
  using (exists (select 1 from leads l where l.id = lead_id and l.org_id = current_org_id()));
create policy la_insert on lead_activities for insert to authenticated
  with check (org_id = current_org_id() and actor_id = current_employee_id() and kind in ('NOTE','CALL','EMAIL','MEETING')
              and exists (select 1 from leads l where l.id = lead_id and l.org_id = current_org_id()));

create policy notif_read on notifications for select to authenticated using (recipient_id = current_employee_id());
create policy notif_mark on notifications for update to authenticated
  using (recipient_id = current_employee_id()) with check (recipient_id = current_employee_id());

create policy outbox_admin_read on email_outbox for select to authenticated
  using (org_id = current_org_id() and has_perm('settings.manage'));
-- rate_limits: no policies → no direct access for anon/authenticated.

revoke all on function ingest_enquiry(text,jsonb,text) from public, anon, authenticated;
revoke all on function claim_email_batch(int) from public, anon, authenticated;
revoke all on function notify(uuid,uuid,text,text,text,text,text) from public, anon, authenticated;
revoke all on function enqueue_email(uuid,text,uuid,text,jsonb,text) from public, anon, authenticated;
revoke all on function hit_rate_limit(text,int,int) from public, anon;
grant execute on function ingest_enquiry(text,jsonb,text) to service_role;
grant execute on function claim_email_batch(int) to service_role;
grant execute on function hit_rate_limit(text,int,int) to service_role, authenticated;

-- >>> 0005_payroll_adjustments.sql
-- =============================================================================
-- 0005 One-off payroll adjustments (bonus / reimbursement / deduction) per run.
-- =============================================================================
create table payroll_adjustments (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  run_id uuid not null references payroll_runs(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  kind text not null check (kind in ('BONUS','REIMBURSEMENT','DEDUCTION')),
  label text not null check (length(label) between 2 and 120),
  amount numeric(12,2) not null check (amount > 0),
  reason text not null check (length(reason) >= 5),
  created_by uuid not null references employees(id),
  created_at timestamptz not null default now()
);
create index payroll_adj_run_idx on payroll_adjustments(run_id, employee_id);

create or replace function payroll_adjustments_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if (select status from payroll_runs where id = coalesce(new.run_id, old.run_id)) <> 'DRAFT' then
    raise exception 'adjustments are locked once the run leaves DRAFT' using errcode='42501';
  end if;
  if tg_op <> 'DELETE' then
    perform _audit(new.org_id, 'payroll.adjustment_added', 'payroll_run', new.run_id::text,
      jsonb_build_object('employee_id', new.employee_id, 'kind', new.kind, 'reason', new.reason));
  end if;
  return coalesce(new, old);
end $$;
create trigger payroll_adjustments_guard_trg before insert or update or delete on payroll_adjustments
  for each row execute function payroll_adjustments_guard();

alter table payroll_adjustments enable row level security;
create policy padj_read on payroll_adjustments for select to authenticated
  using (org_id = current_org_id() and (has_perm('payroll.view_all') or has_perm('payroll.approve')
         or (employee_id = current_employee_id() and payroll_run_released(run_id))));
create policy padj_write on payroll_adjustments for insert to authenticated
  with check (org_id = current_org_id() and has_perm('payroll.manage') and employee_id <> current_employee_id()
              and created_by = current_employee_id());
create policy padj_delete on payroll_adjustments for delete to authenticated
  using (org_id = current_org_id() and has_perm('payroll.manage') and employee_id <> current_employee_id());

-- >>> 0006_access_hierarchy.sql
-- =============================================================================
-- 0006 Access hierarchy
--   • Role levels (who outranks whom), editable labels/descriptions per org.
--   • No escalation: you can only manage roles BELOW your level, and only grant
--     permissions you hold yourself. Sensitive permissions are Super-Admin-only.
--   • Per-employee overrides (GRANT / DENY, optional expiry) — Super Admin only.
--   • has_perm() = Super Admin → DENY override → GRANT override → role permission.
--   • The last active Super Admin can never be demoted or exited.
-- =============================================================================

create table role_settings (
  org_id uuid not null references organizations(id) on delete cascade,
  role app_role not null,
  level int not null check (level between 1 and 100),
  label text not null,
  description text,
  primary key (org_id, role),
  check ((role = 'SUPER_ADMIN') = (level = 100))      -- only Super Admin sits at 100
);

create or replace function default_role_level(r app_role) returns int language sql immutable as $$
  select case r
    when 'SUPER_ADMIN' then 100 when 'ADMIN' then 90 when 'HR_MANAGER' then 80
    when 'OPERATIONS_MANAGER' then 75 when 'DEPARTMENT_MANAGER' then 70 when 'PROJECT_MANAGER' then 60
    when 'TEAM_LEAD' then 55 when 'SALES_EXECUTIVE' then 40 when 'EMPLOYEE' then 20 when 'INTERN' then 10 end
$$;

create or replace function seed_role_settings(p_org uuid) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into role_settings(org_id, role, level, label, description)
  select p_org, r, default_role_level(r), initcap(replace(r::text, '_', ' ')),
    case r
      when 'SUPER_ADMIN' then 'Founders. Full access to everything; cannot be restricted.'
      when 'ADMIN' then 'Runs the platform day to day. Cannot touch payroll unless granted.'
      when 'HR_MANAGER' then 'People, attendance, leave, performance and payroll preparation.'
      when 'OPERATIONS_MANAGER' then 'Delivery across all teams: projects, tasks, attendance.'
      when 'DEPARTMENT_MANAGER' then 'Heads a department; sees and approves for that department.'
      when 'PROJECT_MANAGER' then 'Runs projects and reviews task quality.'
      when 'TEAM_LEAD' then 'Leads a small team; approves and reviews for direct reports.'
      when 'SALES_EXECUTIVE' then 'Works CRM leads and clients.'
      when 'EMPLOYEE' then 'Own attendance, tasks, performance and salary only.'
      when 'INTERN' then 'Same as employee; usually time-bound.'
    end
  from unnest(enum_range(null::app_role)) r
  on conflict do nothing;
$$;
revoke all on function seed_role_settings(uuid) from public, anon, authenticated;

select seed_role_settings(id) from organizations;

create or replace function organizations_after_insert() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin perform seed_role_settings(new.id); return new; end $$;
create trigger organizations_seed_roles after insert on organizations for each row execute function organizations_after_insert();

-- ---------------------------------------------------------------------------
-- Per-employee overrides
-- ---------------------------------------------------------------------------
create table employee_permission_overrides (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  permission text not null check (permission ~ '^[a-z_]+\.[a-z_]+$'),
  effect text not null check (effect in ('GRANT','DENY')),
  reason text not null check (length(reason) >= 5),
  expires_at timestamptz,
  granted_by uuid not null references employees(id),
  created_at timestamptz not null default now(),
  unique (employee_id, permission)
);
create index epo_employee_idx on employee_permission_overrides(employee_id);

-- ---------------------------------------------------------------------------
-- Hierarchy helpers
-- ---------------------------------------------------------------------------
create or replace function role_level(r app_role) returns int
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select level from role_settings where org_id = current_org_id() and role = r), default_role_level(r))
$$;

create or replace function my_level() returns int
language sql stable security definer set search_path = public, pg_temp as $$
  select case when current_role_name() is null then 0 else role_level(current_role_name()) end
$$;

create or replace function is_super_admin() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(current_role_name() = 'SUPER_ADMIN', false)
$$;

-- Only Super Admin may grant these to a role or a person.
create or replace function is_sensitive_permission(p text) returns boolean language sql immutable as $$
  select p like 'payroll.%' or p like 'salary.%' or p in ('roles.manage','audit.view','settings.manage')
$$;

-- Can the caller manage (assign / configure) this role at all?
create or replace function can_manage_role(r app_role) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select is_super_admin() or (r <> 'SUPER_ADMIN' and my_level() > role_level(r))
$$;

-- Effective permission check. Signature unchanged — every existing policy picks this up.
create or replace function has_perm(p text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((
    select case
      when e.role = 'SUPER_ADMIN' then true
      when exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p
                   and o.effect = 'DENY' and (o.expires_at is null or o.expires_at > now())) then false
      when exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p
                   and o.effect = 'GRANT' and (o.expires_at is null or o.expires_at > now())) then true
      else exists (select 1 from role_permissions rp where rp.org_id = e.org_id and rp.role = e.role and rp.permission = p)
    end
    from employees e where e.user_id = auth.uid() and e.status <> 'EXITED' limit 1), false)
$$;

-- Effective permission list for one employee, with where each one comes from.
create or replace function effective_permissions(p_employee uuid)
returns table(permission text, via text) language plpgsql stable security definer set search_path = public, pg_temp as $$
#variable_conflict use_column
declare v_e employees;
begin
  select * into v_e from employees where id = p_employee and org_id = current_org_id();
  if v_e.id is null then return; end if;
  if p_employee <> current_employee_id() and not has_perm('roles.manage') then
    raise exception 'roles.manage required' using errcode = '42501';
  end if;
  if v_e.role = 'SUPER_ADMIN' then return query select '*'::text, 'Super Admin'::text; return; end if;
  return query
    with role_p as (select rp.permission from role_permissions rp where rp.org_id = v_e.org_id and rp.role = v_e.role),
    ov as (select o.permission, o.effect from employee_permission_overrides o
           where o.employee_id = v_e.id and (o.expires_at is null or o.expires_at > now()))
    select x.permission, x.via from (
      select r.permission, 'role'::text as via from role_p r where r.permission not in (select permission from ov where effect = 'DENY')
      union
      select o.permission, 'override'::text from ov o where o.effect = 'GRANT'
    ) x order by 1;
end $$;

-- Who holds a permission right now (role, override or Super Admin).
create or replace function permission_holders(p text)
returns table(employee_id uuid, full_name text, role app_role, via text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
#variable_conflict use_column
begin
  if not has_perm('roles.manage') then raise exception 'roles.manage required' using errcode = '42501'; end if;
  return query
    select e.id, e.full_name, e.role,
      case when e.role = 'SUPER_ADMIN' then 'Super Admin'
           when exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p and o.effect = 'GRANT'
                        and (o.expires_at is null or o.expires_at > now())) then 'override'
           else 'role' end
    from employees e
    where e.org_id = current_org_id() and e.status <> 'EXITED' and (
      e.role = 'SUPER_ADMIN'
      or (not exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p and o.effect = 'DENY'
                      and (o.expires_at is null or o.expires_at > now()))
          and (exists (select 1 from role_permissions rp where rp.org_id = e.org_id and rp.role = e.role and rp.permission = p)
               or exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p and o.effect = 'GRANT'
                          and (o.expires_at is null or o.expires_at > now())))))
    order by default_role_level(e.role) desc, e.full_name;
end $$;

-- App shell context now returns EFFECTIVE permissions and the caller's level.
create or replace function my_context() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'employee_id', e.id, 'org_id', e.org_id, 'org_name', o.name, 'timezone', o.timezone,
    'full_name', e.full_name, 'email', e.official_email, 'designation', e.designation,
    'role', e.role, 'role_level', role_level(e.role), 'photo_url', e.photo_url,
    'permissions', case when e.role = 'SUPER_ADMIN' then to_jsonb(array['*'])
      else coalesce((select jsonb_agg(ep.permission order by ep.permission) from effective_permissions(e.id) ep), '[]'::jsonb) end
  )
  from employees e join organizations o on o.id = e.org_id
  where e.user_id = auth.uid() and e.status <> 'EXITED'
  limit 1
$$;

-- ---------------------------------------------------------------------------
-- Hierarchy enforcement on employees (replaces the Block 1 guard)
-- ---------------------------------------------------------------------------
create or replace function employees_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); v_sa boolean := is_super_admin();
begin
  if auth.uid() is null then return new; end if;   -- service role / migrations
  if tg_op = 'UPDATE' then
    if new.org_id <> old.org_id then raise exception 'org_id is immutable' using errcode='42501'; end if;
    if new.user_id is distinct from old.user_id and not v_sa and my_level() < 90 then
      raise exception 'only administrators can relink accounts' using errcode='42501';
    end if;
    if new.role <> old.role and old.id = v_me then
      raise exception 'you cannot change your own role' using errcode='42501';
    end if;
    -- Nobody edits a colleague at or above their own level (Super Admin excepted).
    if old.id <> v_me and not v_sa and role_level(old.role) >= my_level() then
      raise exception 'you can only manage people below your level' using errcode='42501';
    end if;
    if new.role <> old.role and not has_perm('roles.manage') and not has_perm('people.manage') then
      raise exception 'people.manage required to change roles' using errcode='42501';
    end if;
  end if;
  if (tg_op = 'INSERT' or new.role <> old.role) and not can_manage_role(new.role) then
    raise exception 'you can only assign roles below your own level' using errcode='42501';
  end if;
  return new;
end $$;

-- Never lose the last Super Admin.
create or replace function protect_last_super_admin() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if old.role = 'SUPER_ADMIN' and old.status <> 'EXITED'
     and (tg_op = 'DELETE' or new.role <> 'SUPER_ADMIN' or new.status = 'EXITED')
     and not exists (select 1 from employees e where e.org_id = old.org_id and e.id <> old.id
                     and e.role = 'SUPER_ADMIN' and e.status <> 'EXITED') then
    raise exception 'cannot remove the last active Super Admin' using errcode='42501';
  end if;
  return coalesce(new, old);
end $$;
create trigger employees_last_sa before update or delete on employees for each row execute function protect_last_super_admin();

-- ---------------------------------------------------------------------------
-- Role-permission matrix: hierarchy + no-escalation
-- ---------------------------------------------------------------------------
drop policy role_permissions_write on role_permissions;
create policy role_permissions_insert on role_permissions for insert to authenticated
  with check (org_id = current_org_id() and role <> 'SUPER_ADMIN' and (
    is_super_admin()
    or (has_perm('roles.manage') and can_manage_role(role) and has_perm(permission) and not is_sensitive_permission(permission))));
create policy role_permissions_delete on role_permissions for delete to authenticated
  using (org_id = current_org_id() and role <> 'SUPER_ADMIN' and (
    is_super_admin()
    or (has_perm('roles.manage') and can_manage_role(role) and not is_sensitive_permission(permission))));

-- Role settings: everyone reads (labels in the UI); only Super Admin edits.
alter table role_settings enable row level security;
create policy rs_read on role_settings for select to authenticated using (org_id = current_org_id());
create policy rs_write on role_settings for update to authenticated
  using (org_id = current_org_id() and is_super_admin())
  with check (org_id = current_org_id() and is_super_admin());

-- Overrides: Super Admin writes; roles.manage reads; employees read their own.
alter table employee_permission_overrides enable row level security;
create policy epo_read on employee_permission_overrides for select to authenticated
  using (org_id = current_org_id() and (employee_id = current_employee_id() or has_perm('roles.manage')));
create policy epo_write on employee_permission_overrides for all to authenticated
  using (org_id = current_org_id() and is_super_admin() and employee_id <> current_employee_id())
  with check (org_id = current_org_id() and is_super_admin() and employee_id <> current_employee_id()
              and granted_by = current_employee_id()
              and not exists (select 1 from employees t where t.id = employee_id and t.role = 'SUPER_ADMIN'));

create or replace function overrides_audit() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform _audit(coalesce(new.org_id, old.org_id), 'permission.override.' || lower(tg_op), 'employee',
    coalesce(new.employee_id, old.employee_id)::text,
    jsonb_build_object('permission', coalesce(new.permission, old.permission), 'effect', coalesce(new.effect, old.effect),
                       'reason', coalesce(new.reason, old.reason), 'expires_at', coalesce(new.expires_at, old.expires_at)));
  return coalesce(new, old);
end $$;
create trigger overrides_audit_trg after insert or update or delete on employee_permission_overrides
  for each row execute function overrides_audit();

create or replace function role_settings_audit() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform _audit(new.org_id, 'role.settings_updated', 'role', new.role::text,
    jsonb_build_object('level', jsonb_build_array(old.level, new.level), 'label', jsonb_build_array(old.label, new.label)));
  return new;
end $$;
create trigger role_settings_audit_trg after update on role_settings for each row execute function role_settings_audit();

-- >>> 0007_notification_prefs_integrations.sql
-- =============================================================================
-- 0007 Notification preferences, daily digest, integration status
--   • Each employee chooses per category how EMAIL reaches them: IMMEDIATE, DIGEST or MUTED.
--     In-app notifications are always recorded (the notification center is the record).
--     SYSTEM emails (security, account) can never be muted.
--   • DIGEST items are collected and sent as one daily email by build_daily_digests().
--   • integration_status records real test results — nothing is shown as "connected" until tested.
-- =============================================================================

create or replace function notification_categories() returns text[] language sql immutable as $$
  select array['ATTENDANCE','TASKS','PROJECTS','CRM','MEETINGS','APPROVALS','LEAVE','PAYROLL',
               'PERFORMANCE','CHAT','ANNOUNCEMENTS','TRAINING','INTEGRATIONS','SYSTEM']
$$;

-- Which category an email template belongs to (template keys are "<area>.<event>").
create or replace function template_category(p_template text) returns text language sql immutable as $$
  select case split_part(p_template, '.', 1)
    when 'lead' then 'CRM' when 'task' then 'TASKS' when 'project' then 'PROJECTS'
    when 'payroll' then 'PAYROLL' when 'leave' then 'LEAVE' when 'approval' then 'APPROVALS'
    when 'meeting' then 'MEETINGS' when 'performance' then 'PERFORMANCE' when 'attendance' then 'ATTENDANCE'
    when 'announcement' then 'ANNOUNCEMENTS' when 'chat' then 'CHAT' when 'training' then 'TRAINING'
    when 'integration' then 'INTEGRATIONS'
    else 'SYSTEM' end
$$;

create table notification_preferences (
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  category text not null check (category = any (notification_categories())),
  channel text not null default 'EMAIL' check (channel in ('EMAIL')),
  mode text not null check (mode in ('IMMEDIATE','DIGEST','MUTED')),
  updated_at timestamptz not null default now(),
  primary key (employee_id, category, channel),
  check (category <> 'SYSTEM' or mode = 'IMMEDIATE')
);

-- Defaults when an employee hasn't chosen: chat goes to the digest, everything else immediately.
create or replace function default_email_mode(p_category text) returns text language sql immutable as $$
  select case when p_category = 'CHAT' then 'DIGEST' else 'IMMEDIATE' end
$$;

create or replace function email_mode(p_employee uuid, p_category text) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select case when p_category = 'SYSTEM' then 'IMMEDIATE' else coalesce(
    (select mode from notification_preferences where employee_id = p_employee and category = p_category and channel = 'EMAIL'),
    default_email_mode(p_category)) end
$$;

create table notification_digest_items (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  category text not null,
  template text not null,
  payload jsonb not null default '{}',
  dedupe_key text not null,
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  unique (employee_id, dedupe_key)
);
create index digest_pending_idx on notification_digest_items(employee_id) where sent_at is null;

-- enqueue_email now honours preferences. Emails without a recipient employee (e.g. the enquiry
-- acknowledgement to a lead, or ALERT_EMAIL) are always sent.
create or replace function enqueue_email(p_org uuid, p_to text, p_recipient uuid, p_template text, p_payload jsonb, p_dedupe text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare v_cat text := template_category(p_template); v_mode text := 'IMMEDIATE';
begin
  if p_to is null or length(trim(p_to)) < 3 then return; end if;
  if p_recipient is not null then v_mode := email_mode(p_recipient, v_cat); end if;
  if v_mode = 'DIGEST' then
    insert into notification_digest_items(org_id, employee_id, category, template, payload, dedupe_key)
    values (p_org, p_recipient, v_cat, p_template, coalesce(p_payload, '{}'), p_dedupe)
    on conflict (employee_id, dedupe_key) do nothing;
    return;
  end if;
  insert into email_outbox(org_id, to_email, recipient_employee_id, template, payload, dedupe_key, status, last_error)
  values (p_org, lower(trim(p_to)), p_recipient, p_template, coalesce(p_payload,'{}'), p_dedupe,
          case when v_mode = 'MUTED' then 'SKIPPED'::email_status else 'QUEUED'::email_status end,
          case when v_mode = 'MUTED' then 'muted by recipient preference' end)
  on conflict (org_id, dedupe_key) do nothing;
end $$;
revoke all on function enqueue_email(uuid,text,uuid,text,jsonb,text) from public, anon, authenticated;

-- One digest email per employee with pending items. Service role only (cron).
create or replace function build_daily_digests() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record; n int := 0; v_day text := to_char(now() at time zone 'Asia/Kolkata', 'YYYY-MM-DD');
begin
  for r in
    select i.employee_id, i.org_id, e.official_email, e.full_name,
           jsonb_agg(jsonb_build_object('category', i.category, 'template', i.template, 'payload', i.payload, 'at', i.created_at)
                     order by i.created_at) as items,
           array_agg(i.id) as ids
    from notification_digest_items i join employees e on e.id = i.employee_id
    where i.sent_at is null and e.status <> 'EXITED'
    group by i.employee_id, i.org_id, e.official_email, e.full_name
  loop
    insert into email_outbox(org_id, to_email, recipient_employee_id, template, payload, dedupe_key)
    values (r.org_id, lower(r.official_email), r.employee_id, 'digest.daily',
            jsonb_build_object('name', r.full_name, 'date', v_day, 'items', r.items),
            'digest:' || r.employee_id || ':' || v_day)
    on conflict (org_id, dedupe_key) do nothing;
    update notification_digest_items set sent_at = now() where id = any (r.ids);
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function build_daily_digests() from public, anon, authenticated;
grant execute on function build_daily_digests() to service_role;

-- ---------------------------------------------------------------------------
-- Integration status (results of real tests and real deliveries)
-- ---------------------------------------------------------------------------
create table integration_status (
  org_id uuid not null references organizations(id) on delete cascade,
  key text not null check (key ~ '^[a-z_]{2,40}$'),
  last_test_at timestamptz,
  last_test_ok boolean,
  last_success_at timestamptz,
  last_failure_at timestamptz,
  last_error text,
  failure_count int not null default 0,
  updated_at timestamptz not null default now(),
  primary key (org_id, key)
);

create or replace function _integration_result(p_org uuid, p_key text, p_ok boolean, p_error text, p_is_test boolean)
returns void language sql security definer set search_path = public, pg_temp as $$
  insert into integration_status(org_id, key, last_test_at, last_test_ok, last_success_at, last_failure_at, last_error, failure_count)
  values (p_org, p_key, case when p_is_test then now() end, case when p_is_test then p_ok end,
          case when p_ok then now() end, case when not p_ok then now() end,
          case when not p_ok then left(p_error, 500) end, case when p_ok then 0 else 1 end)
  on conflict (org_id, key) do update set
    last_test_at   = case when p_is_test then now() else integration_status.last_test_at end,
    last_test_ok   = case when p_is_test then p_ok else integration_status.last_test_ok end,
    last_success_at= case when p_ok then now() else integration_status.last_success_at end,
    last_failure_at= case when not p_ok then now() else integration_status.last_failure_at end,
    last_error     = case when p_ok then integration_status.last_error else left(p_error, 500) end,
    failure_count  = case when p_ok then 0 else integration_status.failure_count + 1 end,
    updated_at = now();
$$;
revoke all on function _integration_result(uuid,text,boolean,text,boolean) from public, anon, authenticated;

-- Called by the Integrations panel after a live test (settings.manage only).
create or replace function record_integration_test(p_key text, p_ok boolean, p_error text default null)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not has_perm('settings.manage') then raise exception 'settings.manage required' using errcode='42501'; end if;
  perform _integration_result(current_org_id(), p_key, p_ok, p_error, true);
  perform log_audit('integration.tested', 'integration', p_key, jsonb_build_object('ok', p_ok, 'error', left(p_error, 200)));
end $$;

-- Called by workers (service role) after real deliveries / cron runs.
create or replace function record_integration_event(p_org uuid, p_key text, p_ok boolean, p_error text default null)
returns void language sql security definer set search_path = public, pg_temp as $$
  select _integration_result(p_org, p_key, p_ok, p_error, false);
$$;
revoke all on function record_integration_event(uuid,text,boolean,text) from public, anon, authenticated;
grant execute on function record_integration_event(uuid,text,boolean,text) to service_role;

-- Re-queue emails that FAILED (they were never delivered, so a retry can't double-send).
create or replace function retry_failed_emails() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  if not has_perm('settings.manage') then raise exception 'settings.manage required' using errcode='42501'; end if;
  update email_outbox set status = 'QUEUED', attempts = 0, next_attempt_at = now(), last_error = null
  where org_id = current_org_id() and status = 'FAILED';
  get diagnostics n = row_count;
  perform log_audit('integration.email_retry', 'email_outbox', null, jsonb_build_object('requeued', n));
  return n;
end $$;

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------
alter table notification_preferences enable row level security;
alter table notification_digest_items enable row level security;
alter table integration_status enable row level security;

create policy np_read on notification_preferences for select to authenticated using (employee_id = current_employee_id());
create policy np_write on notification_preferences for all to authenticated
  using (employee_id = current_employee_id())
  with check (employee_id = current_employee_id() and org_id = current_org_id());

create policy ndi_read on notification_digest_items for select to authenticated using (employee_id = current_employee_id());

create policy is_read on integration_status for select to authenticated
  using (org_id = current_org_id() and has_perm('settings.manage'));

-- >>> 0008_hr_recruitment.sql
-- =============================================================================
-- 0008 HR lifecycle + recruitment. All records are organization-scoped.
-- =============================================================================
create type candidate_stage as enum ('APPLIED','SCREENING','INTERVIEW','OFFER','HIRED','REJECTED','WITHDRAWN');
create type interview_result as enum ('PENDING','PASS','FAIL','ON_HOLD');

create table candidates (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  full_name text not null check (length(trim(full_name)) between 2 and 120),
  email text not null check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  phone text,
  role_applied text not null check (length(trim(role_applied)) between 2 and 120),
  department_id uuid references departments(id) on delete set null,
  source text not null default 'DIRECT' check (source in ('DIRECT','REFERRAL','JOB_BOARD','LINKEDIN','WEBSITE','OTHER')),
  stage candidate_stage not null default 'APPLIED',
  resume_path text,
  expected_salary_paise bigint check (expected_salary_paise is null or expected_salary_paise >= 0),
  notice_period_days int check (notice_period_days is null or notice_period_days between 0 and 365),
  owner_id uuid references employees(id) on delete set null,
  notes text,
  rejection_reason text,
  converted_employee_id uuid references employees(id) on delete set null,
  created_by uuid references employees(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (org_id, email, role_applied),
  check ((stage = 'HIRED') = (converted_employee_id is not null) or stage <> 'HIRED')
);
create index candidates_org_stage_idx on candidates(org_id, stage, created_at desc);
create index candidates_owner_idx on candidates(owner_id, stage);

create table candidate_interviews (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  candidate_id uuid not null references candidates(id) on delete cascade,
  interviewer_id uuid references employees(id) on delete set null,
  scheduled_at timestamptz not null,
  interview_type text not null default 'TECHNICAL' check (interview_type in ('SCREENING','TECHNICAL','CULTURE','FINAL','OTHER')),
  result interview_result not null default 'PENDING',
  score numeric(5,2) check (score is null or score between 0 and 100),
  feedback text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index candidate_interviews_candidate_idx on candidate_interviews(candidate_id, scheduled_at desc);

create table employment_events (
  id bigint generated always as identity primary key,
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  event_type text not null check (event_type in ('JOINED','PROBATION_STARTED','CONFIRMED','PROMOTED','TRANSFERRED','STATUS_CHANGED','RESIGNED','NOTICE_STARTED','EXIT_CLEARED','EXITED','NOTE')),
  effective_date date not null default current_date,
  details jsonb not null default '{}',
  note text,
  actor_id uuid references employees(id) on delete set null,
  created_at timestamptz not null default now()
);
create index employment_events_employee_idx on employment_events(employee_id, effective_date desc, id desc);

create table onboarding_checklist_items (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  title text not null check (length(trim(title)) between 2 and 160),
  category text not null default 'GENERAL' check (category in ('DOCUMENTS','IT_ACCESS','HR_ORIENTATION','TEAM_SETUP','GENERAL')),
  due_date date,
  completed_at timestamptz,
  completed_by uuid references employees(id) on delete set null,
  created_at timestamptz not null default now()
);
create index onboarding_employee_idx on onboarding_checklist_items(employee_id, completed_at);

-- Record initial join event for future employee inserts. Existing staff are backfilled once.
insert into employment_events(org_id, employee_id, event_type, effective_date, details)
select e.org_id, e.id, 'JOINED', e.joining_date, jsonb_build_object('source','migration_backfill')
from employees e where not exists (
  select 1 from employment_events ev where ev.employee_id=e.id and ev.event_type='JOINED'
);

create or replace function employee_lifecycle_event() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'INSERT' then
    insert into employment_events(org_id, employee_id, event_type, effective_date, details, actor_id)
    values (new.org_id, new.id, 'JOINED', new.joining_date,
      jsonb_build_object('status',new.status,'employment_type',new.employment_type), current_employee_id());
    if new.status='PROBATION' then
      insert into employment_events(org_id, employee_id, event_type, effective_date, details, actor_id)
      values (new.org_id, new.id, 'PROBATION_STARTED', new.joining_date, '{}'::jsonb, current_employee_id());
    end if;
  elsif new.status is distinct from old.status then
    insert into employment_events(org_id, employee_id, event_type, effective_date, details, actor_id)
    values (new.org_id, new.id,
      case when old.status='PROBATION' and new.status='ACTIVE' then 'CONFIRMED' when new.status='PROBATION' then 'PROBATION_STARTED' when new.status='NOTICE' then 'NOTICE_STARTED' when new.status='EXITED' then 'EXITED' else 'STATUS_CHANGED' end,
      coalesce(new.exit_date, current_date), jsonb_build_object('from',old.status,'to',new.status), current_employee_id());
  elsif new.department_id is distinct from old.department_id or new.designation is distinct from old.designation then
    insert into employment_events(org_id, employee_id, event_type, effective_date, details, actor_id)
    values (new.org_id, new.id, case when new.department_id is distinct from old.department_id then 'TRANSFERRED' else 'PROMOTED' end,
      current_date, jsonb_build_object('department_from',old.department_id,'department_to',new.department_id,'designation_from',old.designation,'designation_to',new.designation), current_employee_id());
  end if;
  return new;
end $$;
create trigger employee_lifecycle_event_trg after insert or update of status, department_id, designation on employees
for each row execute function employee_lifecycle_event();

create or replace function candidates_touch_updated_at() returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
create trigger candidates_touch before update on candidates for each row execute function candidates_touch_updated_at();
create trigger interviews_touch before update on candidate_interviews for each row execute function candidates_touch_updated_at();

alter table candidates enable row level security;
alter table candidate_interviews enable row level security;
alter table employment_events enable row level security;
alter table onboarding_checklist_items enable row level security;

create policy candidates_read on candidates for select to authenticated
using (org_id=current_org_id() and (has_perm('recruit.view') or has_perm('recruit.manage')));
create policy candidates_insert on candidates for insert to authenticated
with check (org_id=current_org_id() and has_perm('recruit.manage') and created_by=current_employee_id());
create policy candidates_update on candidates for update to authenticated
using (org_id=current_org_id() and has_perm('recruit.manage'))
with check (org_id=current_org_id() and has_perm('recruit.manage'));
create policy candidates_delete on candidates for delete to authenticated
using (org_id=current_org_id() and has_perm('recruit.manage'));

create policy interviews_read on candidate_interviews for select to authenticated
using (org_id=current_org_id() and (has_perm('recruit.view') or has_perm('recruit.manage')));
create policy interviews_write on candidate_interviews for all to authenticated
using (org_id=current_org_id() and has_perm('recruit.manage'))
with check (org_id=current_org_id() and has_perm('recruit.manage'));

create policy employment_events_read on employment_events for select to authenticated
using (org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('people.manage') or has_perm('people.view_all') or (has_perm('people.view_team') and is_in_my_team(employee_id))));
-- Events are written only by triggers / trusted service role; no client write policy.
create policy onboarding_read on onboarding_checklist_items for select to authenticated
using (org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('people.manage') or (has_perm('people.view_team') and is_in_my_team(employee_id))));
create policy onboarding_insert on onboarding_checklist_items for insert to authenticated
with check (org_id=current_org_id() and has_perm('people.manage'));
create policy onboarding_update on onboarding_checklist_items for update to authenticated
using (org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('people.manage')))
with check (org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('people.manage')) and completed_by=current_employee_id());
create policy onboarding_delete on onboarding_checklist_items for delete to authenticated
using (org_id=current_org_id() and has_perm('people.manage'));

-- Extend default role permissions for existing and future organizations.
insert into role_permissions(org_id, role, permission)
select o.id, r.role, p.permission
from organizations o
cross join (values ('ADMIN'::app_role),('HR_MANAGER'::app_role)) r(role)
cross join (values ('recruit.view'),('recruit.manage')) p(permission)
on conflict do nothing;

create or replace function seed_recruitment_permissions() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into role_permissions(org_id, role, permission) values
    (new.id,'ADMIN','recruit.view'),(new.id,'ADMIN','recruit.manage'),
    (new.id,'HR_MANAGER','recruit.view'),(new.id,'HR_MANAGER','recruit.manage')
  on conflict do nothing;
  return new;
end $$;
create trigger organizations_seed_recruitment after insert on organizations
for each row execute function seed_recruitment_permissions();

-- Candidate stage transitions are auditable.
create or replace function candidate_audit_event() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op='INSERT' then
    perform _audit(new.org_id,'recruit.candidate.created','candidate',new.id::text,jsonb_build_object('stage',new.stage));
  elsif new.stage is distinct from old.stage then
    perform _audit(new.org_id,'recruit.candidate.stage_changed','candidate',new.id::text,jsonb_build_object('from',old.stage,'to',new.stage));
  end if;
  return new;
end $$;
create trigger candidate_audit_trg after insert or update on candidates for each row execute function candidate_audit_event();

-- Atomic candidate-to-employee conversion; no partially hired candidate if insert fails.
create or replace function hire_candidate(
  p_candidate uuid, p_employee_code text, p_joining_date date,
  p_employment_type employment_type default 'FULL_TIME'
) returns uuid language plpgsql security definer set search_path = public, pg_temp as $$
declare c candidates; v_employee uuid;
begin
  if not has_perm('recruit.manage') or not has_perm('people.manage') then
    raise exception 'recruit.manage and people.manage required' using errcode='42501';
  end if;
  select * into c from candidates where id=p_candidate and org_id=current_org_id() for update;
  if c.id is null then raise exception 'candidate not found' using errcode='P0002'; end if;
  if c.stage='HIRED' or c.converted_employee_id is not null then raise exception 'candidate already hired' using errcode='P0001'; end if;
  if c.stage <> 'OFFER' then raise exception 'candidate must reach OFFER stage before hiring' using errcode='P0001'; end if;
  if p_employee_code is null or upper(trim(p_employee_code)) !~ '^[A-Z0-9-]{2,20}$' then raise exception 'invalid employee ID' using errcode='P0001'; end if;
  if p_joining_date is null then raise exception 'joining date is required' using errcode='P0001'; end if;
  insert into employees(org_id,employee_code,full_name,official_email,phone,designation,department_id,role,joining_date,employment_type,status)
  values(c.org_id,upper(trim(p_employee_code)),c.full_name,lower(c.email),c.phone,c.role_applied,c.department_id,'EMPLOYEE',p_joining_date,p_employment_type,'PROBATION')
  returning id into v_employee;
  insert into onboarding_checklist_items(org_id,employee_id,title,category)
  values
    (c.org_id,v_employee,'Collect identity and employment documents','DOCUMENTS'),
    (c.org_id,v_employee,'Create official email and system access','IT_ACCESS'),
    (c.org_id,v_employee,'Complete HR policies and handbook orientation','HR_ORIENTATION'),
    (c.org_id,v_employee,'Introduce team, manager and reporting process','TEAM_SETUP'),
    (c.org_id,v_employee,'Confirm workstation and required tools','IT_ACCESS');
  update candidates set stage='HIRED',converted_employee_id=v_employee where id=c.id;
  perform _audit(c.org_id,'recruit.candidate.hired','candidate',c.id::text,jsonb_build_object('employee_id',v_employee,'employee_code',upper(trim(p_employee_code))));
  return v_employee;
end $$;
revoke all on function hire_candidate(uuid,text,date,employment_type) from public, anon;
grant execute on function hire_candidate(uuid,text,date,employment_type) to authenticated;


-- Reject cross-organization foreign-key references even when a caller guesses UUIDs.
create or replace function guard_recruitment_org_refs() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_table_name='candidates' then
    if new.department_id is not null and not exists(select 1 from departments d where d.id=new.department_id and d.org_id=new.org_id) then raise exception 'department is outside this organization' using errcode='23514'; end if;
    if new.owner_id is not null and not exists(select 1 from employees e where e.id=new.owner_id and e.org_id=new.org_id) then raise exception 'recruiter is outside this organization' using errcode='23514'; end if;
  elsif tg_table_name='candidate_interviews' then
    if not exists(select 1 from candidates c where c.id=new.candidate_id and c.org_id=new.org_id and c.stage not in ('HIRED','REJECTED','WITHDRAWN')) then raise exception 'candidate is unavailable for interview' using errcode='23514'; end if;
    if new.interviewer_id is not null and not exists(select 1 from employees e where e.id=new.interviewer_id and e.org_id=new.org_id) then raise exception 'interviewer is outside this organization' using errcode='23514'; end if;
  elsif tg_table_name='onboarding_checklist_items' then
    if not exists(select 1 from employees e where e.id=new.employee_id and e.org_id=new.org_id) then raise exception 'employee is outside this organization' using errcode='23514'; end if;
    if new.completed_by is not null and not exists(select 1 from employees e where e.id=new.completed_by and e.org_id=new.org_id) then raise exception 'completer is outside this organization' using errcode='23514'; end if;
  end if;
  return new;
end $$;
create trigger candidates_org_guard before insert or update on candidates for each row execute function guard_recruitment_org_refs();
create trigger interviews_org_guard before insert or update on candidate_interviews for each row execute function guard_recruitment_org_refs();
create trigger onboarding_org_guard before insert or update on onboarding_checklist_items for each row execute function guard_recruitment_org_refs();


-- A converted hire is terminal; only hire_candidate may set HIRED + employee link.
create or replace function protect_hired_candidate() returns trigger
language plpgsql as $$
begin
  if old.stage='HIRED' or old.converted_employee_id is not null then
    raise exception 'a hired candidate cannot be changed' using errcode='P0001';
  end if;
  if new.stage='HIRED' and new.converted_employee_id is null then
    raise exception 'use the hire workflow to convert a candidate' using errcode='P0001';
  end if;
  return new;
end $$;
create trigger candidates_protect_hired before update on candidates
for each row execute function protect_hired_candidate();

-- Candidate conversion link is writable only inside the SECURITY DEFINER hire RPC.
-- Restrict authenticated table grants as well as RLS so callers cannot forge a hire.
revoke insert, update on candidates from authenticated;
grant insert (org_id,full_name,email,phone,role_applied,department_id,source,stage,resume_path,expected_salary_paise,notice_period_days,owner_id,notes,rejection_reason,created_by)
  on candidates to authenticated;
grant update (stage,rejection_reason,owner_id,notes,resume_path,expected_salary_paise,notice_period_days)
  on candidates to authenticated;

-- Employees may complete checklist status only; HR owns checklist content.
revoke update on onboarding_checklist_items from authenticated;
grant update (completed_at,completed_by) on onboarding_checklist_items to authenticated;

-- >>> 0009_hr_documents_probation_exit.sql
-- =============================================================================
-- 0009 HR completion: private employee documents, probation reviews, exit clearance
-- =============================================================================
create table employee_documents (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  category text not null check (category in ('IDENTITY','EDUCATION','EMPLOYMENT','TAX','BANK','POLICY','OTHER')),
  title text not null check (length(trim(title)) between 2 and 160),
  storage_path text not null unique,
  original_name text not null check (length(original_name) between 1 and 255),
  mime_type text not null,
  size_bytes bigint not null check (size_bytes between 1 and 10485760),
  expires_on date,
  uploaded_by uuid references employees(id) on delete set null,
  created_at timestamptz not null default now(),
  check (storage_path like org_id::text || '/' || employee_id::text || '/%')
);
create index employee_documents_employee_idx on employee_documents(org_id, employee_id, created_at desc);

create table probation_reviews (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  reviewer_id uuid references employees(id) on delete set null,
  due_date date not null,
  reviewed_on date,
  status text not null default 'DRAFT' check (status in ('DRAFT','SUBMITTED','APPROVED','CANCELLED')),
  recommendation text check (recommendation in ('CONFIRM','EXTEND','EXIT')),
  ratings jsonb not null default '{}' check (jsonb_typeof(ratings)='object'),
  comments text,
  next_review_date date,
  approved_by uuid references employees(id) on delete set null,
  approved_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (next_review_date is null or next_review_date > due_date),
  check ((status <> 'APPROVED') or (recommendation is not null and approved_at is not null))
);
create index probation_reviews_employee_idx on probation_reviews(org_id, employee_id, due_date desc);

create table exit_clearance_items (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  category text not null check (category in ('MANAGER','IT','FINANCE','HR','ADMIN','OTHER')),
  title text not null check (length(trim(title)) between 2 and 160),
  owner_id uuid references employees(id) on delete set null,
  due_date date,
  completed_at timestamptz,
  completed_by uuid references employees(id) on delete set null,
  notes text,
  created_at timestamptz not null default now(),
  check ((completed_at is null) = (completed_by is null))
);
create index exit_clearance_employee_idx on exit_clearance_items(org_id, employee_id, completed_at);

create or replace function hr_updated_at() returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
create trigger probation_reviews_touch before update on probation_reviews for each row execute function hr_updated_at();

-- Private bucket. Never expose employee documents through public URLs.
insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('employee-private','employee-private',false,10485760,
  array['application/pdf','image/jpeg','image/png','image/webp','application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document'])
on conflict (id) do update set public=false, file_size_limit=10485760,
  allowed_mime_types=excluded.allowed_mime_types;

alter table employee_documents enable row level security;
alter table probation_reviews enable row level security;
alter table exit_clearance_items enable row level security;

create policy employee_documents_read on employee_documents for select to authenticated
using (org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('people.manage') or (has_perm('people.view_team') and is_in_my_team(employee_id))));
create policy employee_documents_insert on employee_documents for insert to authenticated
with check (org_id=current_org_id() and has_perm('people.manage') and uploaded_by=current_employee_id());
create policy employee_documents_delete on employee_documents for delete to authenticated
using (org_id=current_org_id() and has_perm('people.manage'));

create policy probation_reviews_read on probation_reviews for select to authenticated
using (org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('people.manage') or (has_perm('people.view_team') and is_in_my_team(employee_id))));
create policy probation_reviews_insert on probation_reviews for insert to authenticated
with check (org_id=current_org_id() and has_perm('people.manage') and reviewer_id=current_employee_id());
create policy probation_reviews_update on probation_reviews for update to authenticated
using (org_id=current_org_id() and has_perm('people.manage'))
with check (org_id=current_org_id() and has_perm('people.manage'));
create policy probation_reviews_delete on probation_reviews for delete to authenticated
using (org_id=current_org_id() and has_perm('people.manage') and status='DRAFT');

create policy exit_clearance_read on exit_clearance_items for select to authenticated
using (org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('people.manage') or (has_perm('people.view_team') and is_in_my_team(employee_id))));
create policy exit_clearance_insert on exit_clearance_items for insert to authenticated
with check (org_id=current_org_id() and has_perm('people.manage'));
create policy exit_clearance_update on exit_clearance_items for update to authenticated
using (org_id=current_org_id() and has_perm('people.manage'))
with check (org_id=current_org_id() and has_perm('people.manage'));
create policy exit_clearance_delete on exit_clearance_items for delete to authenticated
using (org_id=current_org_id() and has_perm('people.manage') and completed_at is null);

-- Storage paths are org_id/employee_id/document_id-filename. The bucket is private.
create policy employee_private_read on storage.objects for select to authenticated
using (bucket_id='employee-private' and (storage.foldername(name))[1]=current_org_id()::text and exists (
  select 1 from employees e where e.id::text=(storage.foldername(name))[2] and e.org_id=current_org_id()
  and (e.id=current_employee_id() or has_perm('people.manage') or (has_perm('people.view_team') and is_in_my_team(e.id)))
));
create policy employee_private_insert on storage.objects for insert to authenticated
with check (bucket_id='employee-private' and (storage.foldername(name))[1]=current_org_id()::text and has_perm('people.manage') and exists (
  select 1 from employees e where e.id::text=(storage.foldername(name))[2] and e.org_id=current_org_id()
));
create policy employee_private_delete on storage.objects for delete to authenticated
using (bucket_id='employee-private' and (storage.foldername(name))[1]=current_org_id()::text and has_perm('people.manage'));

-- Record auditable HR events for probation approvals and exit checklist completion.
create or replace function audit_hr_record() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
  insert into audit_events(org_id,actor_employee_id,actor_user_id,action,entity,entity_id,metadata)
  values (coalesce(new.org_id,old.org_id),current_employee_id(),auth.uid(),
    lower(tg_table_name)||'.'||lower(tg_op),tg_table_name,coalesce(new.id,old.id)::text,
    jsonb_build_object('employee_id',coalesce(new.employee_id,old.employee_id)));
  if tg_op='DELETE' then return old; else return new; end if;
end $$;
create trigger probation_reviews_audit after insert or update or delete on probation_reviews for each row execute function audit_hr_record();
create trigger exit_clearance_audit after insert or update or delete on exit_clearance_items for each row execute function audit_hr_record();
create trigger employee_documents_audit after insert or delete on employee_documents for each row execute function audit_hr_record();

-- Issue controlled employment letters from an immutable employee-data snapshot.
create table employee_letters (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  letter_type text not null check (letter_type in ('OFFER','APPOINTMENT','EXPERIENCE','RELIEVING')),
  reference_no text not null,
  issued_on date not null default current_date,
  snapshot jsonb not null check (jsonb_typeof(snapshot)='object'),
  status text not null default 'ISSUED' check (status in ('ISSUED','REVOKED')),
  issued_by uuid references employees(id) on delete set null,
  revoked_at timestamptz,
  revoked_by uuid references employees(id) on delete set null,
  created_at timestamptz not null default now(),
  unique(org_id, reference_no),
  check ((status='REVOKED') = (revoked_at is not null))
);
create index employee_letters_employee_idx on employee_letters(org_id, employee_id, issued_on desc);
alter table employee_letters enable row level security;
create policy employee_letters_read on employee_letters for select to authenticated
using (org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('people.manage')));
create policy employee_letters_insert on employee_letters for insert to authenticated
with check (org_id=current_org_id() and has_perm('people.manage') and issued_by=current_employee_id() and status='ISSUED');
create policy employee_letters_update on employee_letters for update to authenticated
using (org_id=current_org_id() and has_perm('people.manage'))
with check (org_id=current_org_id() and has_perm('people.manage'));
create trigger employee_letters_audit after insert or update on employee_letters for each row execute function audit_hr_record();

-- State transitions are RPC-only so callers cannot forge a probation approval
-- or update the employee status outside the same database transaction.
create or replace function submit_probation_review(p_review_id uuid, p_comments text default null)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare r probation_reviews;
begin
  if not has_perm('people.manage') then raise exception 'people.manage required' using errcode='42501'; end if;
  select * into r from probation_reviews where id=p_review_id and org_id=current_org_id() for update;
  if not found or r.status<>'DRAFT' then raise exception 'review is missing or not in draft' using errcode='P0001'; end if;
  update probation_reviews set status='SUBMITTED', reviewed_on=current_date, comments=left(p_comments,4000)
  where id=p_review_id and org_id=current_org_id();
end $$;

create or replace function decide_probation_review(p_review_id uuid, p_recommendation text, p_comments text default null, p_next_review_date date default null)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare r probation_reviews; emp_status employment_status;
begin
  if not has_perm('people.manage') then raise exception 'people.manage required' using errcode='42501'; end if;
  if p_recommendation is null or p_recommendation not in ('CONFIRM','EXTEND','EXIT') then raise exception 'invalid recommendation'; end if;
  select * into r from probation_reviews where id=p_review_id and org_id=current_org_id() for update;
  if not found or r.status<>'SUBMITTED' then raise exception 'review is missing or not submitted' using errcode='P0001'; end if;
  select status into emp_status from employees where id=r.employee_id and org_id=current_org_id() for update;
  if emp_status is distinct from 'PROBATION'::employment_status then raise exception 'employee is not currently on probation' using errcode='P0001'; end if;
  if p_recommendation='EXTEND' and (p_next_review_date is null or p_next_review_date<=r.due_date) then
    raise exception 'extension requires a next review date after the current due date';
  end if;
  update probation_reviews set status='APPROVED', recommendation=p_recommendation,
    comments=left(p_comments,4000), reviewed_on=current_date,
    next_review_date=case when p_recommendation='EXTEND' then p_next_review_date else null end,
    approved_by=current_employee_id(), approved_at=now()
  where id=p_review_id and org_id=current_org_id();
  if p_recommendation='CONFIRM' then
    update employees set status='ACTIVE' where id=r.employee_id and org_id=current_org_id() and status='PROBATION';
  elsif p_recommendation='EXIT' then
    update employees set status='NOTICE' where id=r.employee_id and org_id=current_org_id() and status='PROBATION';
  end if;
end $$;

create or replace function revoke_employee_letter(p_letter_id uuid)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
  if not has_perm('people.manage') then raise exception 'people.manage required' using errcode='42501'; end if;
  update employee_letters set status='REVOKED', revoked_at=now(), revoked_by=current_employee_id()
  where id=p_letter_id and org_id=current_org_id() and status='ISSUED';
  if not found then raise exception 'issued letter not found' using errcode='P0001'; end if;
end $$;

revoke all on function submit_probation_review(uuid,text), decide_probation_review(uuid,text,text,date), revoke_employee_letter(uuid) from public, anon;
grant execute on function submit_probation_review(uuid,text), decide_probation_review(uuid,text,text,date), revoke_employee_letter(uuid) to authenticated;
revoke update, delete on probation_reviews from authenticated;
revoke update on employee_letters from authenticated;

-- Enforce organization boundaries on every employee/reviewer/actor foreign key.
create or replace function guard_hr_org_refs() returns trigger language plpgsql as $$
begin
  if not exists (select 1 from employees e where e.id=new.employee_id and e.org_id=new.org_id) then
    raise exception 'employee must belong to the same organization' using errcode='23514';
  end if;
  if tg_table_name='employee_documents' and new.uploaded_by is not null and not exists (select 1 from employees e where e.id=new.uploaded_by and e.org_id=new.org_id) then
    raise exception 'uploader must belong to the same organization' using errcode='23514';
  end if;
  if tg_table_name='probation_reviews' then
    if new.reviewer_id is not null and not exists (select 1 from employees e where e.id=new.reviewer_id and e.org_id=new.org_id) then raise exception 'reviewer must belong to the same organization' using errcode='23514'; end if;
    if new.approved_by is not null and not exists (select 1 from employees e where e.id=new.approved_by and e.org_id=new.org_id) then raise exception 'approver must belong to the same organization' using errcode='23514'; end if;
  end if;
  if tg_table_name='exit_clearance_items' then
    if new.owner_id is not null and not exists (select 1 from employees e where e.id=new.owner_id and e.org_id=new.org_id) then raise exception 'clearance owner must belong to the same organization' using errcode='23514'; end if;
    if new.completed_by is not null and not exists (select 1 from employees e where e.id=new.completed_by and e.org_id=new.org_id) then raise exception 'clearance actor must belong to the same organization' using errcode='23514'; end if;
  end if;
  if tg_table_name='employee_letters' then
    if new.issued_by is not null and not exists (select 1 from employees e where e.id=new.issued_by and e.org_id=new.org_id) then raise exception 'issuer must belong to the same organization' using errcode='23514'; end if;
    if new.revoked_by is not null and not exists (select 1 from employees e where e.id=new.revoked_by and e.org_id=new.org_id) then raise exception 'revoker must belong to the same organization' using errcode='23514'; end if;
  end if;
  return new;
end $$;
create trigger employee_documents_org_guard before insert or update on employee_documents for each row execute function guard_hr_org_refs();
create trigger probation_reviews_org_guard before insert or update on probation_reviews for each row execute function guard_hr_org_refs();
create trigger exit_clearance_org_guard before insert or update on exit_clearance_items for each row execute function guard_hr_org_refs();
create trigger employee_letters_org_guard before insert or update on employee_letters for each row execute function guard_hr_org_refs();

-- >>> 0010_finance_erp.sql
-- Block 04: Finance ERP. All monetary values are stored as numeric(14,2) in org currency.
create table vendors (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  name text not null check (length(trim(name)) between 2 and 160), contact_name text, email text, phone text,
  tax_id text, address text, payment_terms text, bank_details jsonb not null default '{}',
  status text not null default 'ACTIVE' check (status in ('ACTIVE','ON_HOLD','ARCHIVED')),
  notes text, created_by uuid references employees(id), created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  unique(org_id,name), unique(org_id,tax_id)
);
create index vendors_org_status_idx on vendors(org_id,status);

create table finance_expenses (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  expense_code text not null, expense_type text not null check (expense_type in ('COMPANY_EXPENSE','REIMBURSEMENT')),
  employee_id uuid not null references employees(id), vendor_id uuid references vendors(id), project_id uuid references projects(id), department_id uuid references departments(id),
  category text not null check (length(trim(category)) between 2 and 80), description text not null check (length(trim(description)) between 3 and 1000),
  amount numeric(14,2) not null check (amount > 0), currency text not null default 'INR', expense_date date not null,
  receipt_path text, receipt_name text, receipt_mime text, receipt_size bigint check (receipt_size is null or receipt_size between 1 and 10485760),
  status text not null default 'DRAFT' check (status in ('DRAFT','SUBMITTED','MANAGER_APPROVED','APPROVED','REJECTED','PAID','CANCELLED')),
  manager_id uuid references employees(id), manager_decision_at timestamptz, manager_note text,
  finance_decided_by uuid references employees(id), finance_decision_at timestamptz, finance_note text,
  paid_by uuid references employees(id), paid_at timestamptz, payment_reference text, payment_method text, paid_on date,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  unique(org_id,expense_code), check ((status <> 'PAID') or (paid_at is not null and paid_by is not null and paid_on is not null and payment_reference is not null and payment_method is not null))
);
create index finance_expenses_org_date_idx on finance_expenses(org_id,expense_date desc);
create index finance_expenses_employee_idx on finance_expenses(employee_id,created_at desc);
create index finance_expenses_status_idx on finance_expenses(org_id,status);

create table client_invoices (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  invoice_number text not null, client_id uuid not null references clients(id), project_id uuid references projects(id),
  issue_date date not null, due_date date not null, currency text not null default 'INR',
  subtotal numeric(14,2) not null check (subtotal >= 0), tax_amount numeric(14,2) not null default 0 check (tax_amount >= 0),
  total_amount numeric(14,2) generated always as (subtotal + tax_amount) stored,
  status text not null default 'DRAFT' check (status in ('DRAFT','ISSUED','PARTIALLY_PAID','PAID','VOID','OVERDUE')),
  notes text, terms text, issued_by uuid references employees(id), created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  unique(org_id,invoice_number), check(due_date >= issue_date)
);
create table invoice_lines (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  invoice_id uuid not null references client_invoices(id) on delete cascade, description text not null,
  quantity numeric(12,3) not null check(quantity > 0), unit_price numeric(14,2) not null check(unit_price >= 0),
  line_total numeric(14,2) generated always as (round(quantity * unit_price,2)) stored
);
create index invoices_org_dates_idx on client_invoices(org_id,issue_date desc);

create table invoice_payments (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  invoice_id uuid not null references client_invoices(id), amount numeric(14,2) not null check(amount > 0),
  paid_on date not null, method text not null check(method in ('BANK_TRANSFER','UPI','CASH','CARD','CHEQUE','OTHER')),
  reference text not null, notes text, recorded_by uuid not null references employees(id), created_at timestamptz not null default now(),
  unique(org_id,reference)
);
create index invoice_payments_invoice_idx on invoice_payments(invoice_id,paid_on);

create table vendor_payments (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  vendor_id uuid not null references vendors(id), expense_id uuid references finance_expenses(id), amount numeric(14,2) not null check(amount > 0),
  paid_on date not null, method text not null check(method in ('BANK_TRANSFER','UPI','CASH','CARD','CHEQUE','OTHER')),
  reference text not null, notes text, recorded_by uuid not null references employees(id), created_at timestamptz not null default now(), unique(org_id,reference)
);

create table department_budgets (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  department_id uuid references departments(id), project_id uuid references projects(id), period_start date not null, period_end date not null,
  category text not null default 'GENERAL', amount numeric(14,2) not null check(amount >= 0), currency text not null default 'INR',
  created_by uuid not null references employees(id), created_at timestamptz not null default now(),
  check(period_end >= period_start), check(department_id is not null or project_id is not null),
  unique(org_id,department_id,project_id,period_start,category)
);
create index finance_budgets_period_idx on department_budgets(org_id,period_start,period_end);

create table bank_reconciliations (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  statement_date date not null, bank_account_label text not null, opening_balance numeric(14,2) not null default 0,
  closing_balance numeric(14,2) not null, status text not null default 'OPEN' check(status in ('OPEN','IN_REVIEW','RECONCILED','CLOSED')),
  notes text, created_by uuid not null references employees(id), reconciled_by uuid references employees(id), reconciled_at timestamptz, created_at timestamptz not null default now()
);
create table bank_statement_lines (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  reconciliation_id uuid not null references bank_reconciliations(id) on delete cascade, transaction_date date not null,
  description text not null, reference text, debit numeric(14,2) not null default 0 check(debit >= 0), credit numeric(14,2) not null default 0 check(credit >= 0),
  matched_type text check(matched_type in ('EXPENSE','VENDOR_PAYMENT','INVOICE_PAYMENT')), matched_id uuid, matched_at timestamptz, matched_by uuid references employees(id),
  check ((debit > 0 and credit = 0) or (credit > 0 and debit = 0))
);
create index bank_lines_recon_idx on bank_statement_lines(reconciliation_id,transaction_date);

-- Cross-tenant and relation guard. FK ids alone are not sufficient to establish tenant ownership.
create or replace function finance_org_guard() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
  if tg_table_name = 'vendors' then
    if new.created_by is not null and not exists(select 1 from employees where id=new.created_by and org_id=new.org_id) then raise exception 'cross-organisation vendor creator' using errcode='23514'; end if;
  elsif tg_table_name = 'finance_expenses' then
    if not exists(select 1 from employees where id=new.employee_id and org_id=new.org_id) then raise exception 'expense employee must belong to organisation' using errcode='23514'; end if;
    if new.vendor_id is not null and not exists(select 1 from vendors where id=new.vendor_id and org_id=new.org_id) then raise exception 'vendor organisation mismatch' using errcode='23514'; end if;
    if new.project_id is not null and not exists(select 1 from projects where id=new.project_id and org_id=new.org_id) then raise exception 'project organisation mismatch' using errcode='23514'; end if;
    if new.department_id is not null and not exists(select 1 from departments where id=new.department_id and org_id=new.org_id) then raise exception 'department organisation mismatch' using errcode='23514'; end if;
    if new.manager_id is not null and not exists(select 1 from employees where id=new.manager_id and org_id=new.org_id) then raise exception 'manager organisation mismatch' using errcode='23514'; end if;
    if new.finance_decided_by is not null and not exists(select 1 from employees where id=new.finance_decided_by and org_id=new.org_id) then raise exception 'finance approver organisation mismatch' using errcode='23514'; end if;
    if new.paid_by is not null and not exists(select 1 from employees where id=new.paid_by and org_id=new.org_id) then raise exception 'payer organisation mismatch' using errcode='23514'; end if;
    if new.receipt_path is not null and (new.receipt_path not like new.org_id::text||'/'||new.employee_id::text||'/%' or not exists(select 1 from storage.objects where bucket_id='finance-receipts' and name=new.receipt_path)) then raise exception 'receipt path must be a private object uploaded for this employee' using errcode='23514'; end if;
    if (new.receipt_path is null and (new.receipt_name is not null or new.receipt_mime is not null or new.receipt_size is not null)) or (new.receipt_path is not null and (new.receipt_name is null or new.receipt_mime is null or new.receipt_size is null)) then raise exception 'receipt metadata is incomplete' using errcode='23514'; end if;
    if new.receipt_mime is not null and new.receipt_mime not in ('application/pdf','image/jpeg','image/png','image/webp') then raise exception 'unsupported receipt type' using errcode='23514'; end if;
  elsif tg_table_name = 'client_invoices' then
    if not exists(select 1 from clients where id=new.client_id and org_id=new.org_id) then raise exception 'client organisation mismatch' using errcode='23514'; end if;
    if new.project_id is not null and not exists(select 1 from projects where id=new.project_id and org_id=new.org_id) then raise exception 'project organisation mismatch' using errcode='23514'; end if;
    if new.issued_by is not null and not exists(select 1 from employees where id=new.issued_by and org_id=new.org_id) then raise exception 'issuer organisation mismatch' using errcode='23514'; end if;
  elsif tg_table_name = 'invoice_lines' then
    if not exists(select 1 from client_invoices where id=new.invoice_id and org_id=new.org_id) then raise exception 'invoice organisation mismatch' using errcode='23514'; end if;
  elsif tg_table_name = 'invoice_payments' then
    if not exists(select 1 from client_invoices where id=new.invoice_id and org_id=new.org_id) then raise exception 'invoice organisation mismatch' using errcode='23514'; end if;
  elsif tg_table_name = 'vendor_payments' then
    if not exists(select 1 from vendors where id=new.vendor_id and org_id=new.org_id) then raise exception 'vendor organisation mismatch' using errcode='23514'; end if;
    if new.expense_id is not null and not exists(select 1 from finance_expenses where id=new.expense_id and org_id=new.org_id) then raise exception 'expense organisation mismatch' using errcode='23514'; end if;
  elsif tg_table_name = 'department_budgets' then
    if new.department_id is not null and not exists(select 1 from departments where id=new.department_id and org_id=new.org_id) then raise exception 'department organisation mismatch' using errcode='23514'; end if;
    if new.project_id is not null and not exists(select 1 from projects where id=new.project_id and org_id=new.org_id) then raise exception 'project organisation mismatch' using errcode='23514'; end if;
    if not exists(select 1 from employees where id=new.created_by and org_id=new.org_id) then raise exception 'budget creator organisation mismatch' using errcode='23514'; end if;
  elsif tg_table_name = 'bank_statement_lines' then
    if not exists(select 1 from bank_reconciliations where id=new.reconciliation_id and org_id=new.org_id and status='OPEN') then raise exception 'statement lines can only be added to an open reconciliation' using errcode='23514'; end if;
  end if;
  return new;
end $$;
create trigger vendors_org_guard before insert or update on vendors for each row execute function finance_org_guard();
create trigger finance_expenses_org_guard before insert or update on finance_expenses for each row execute function finance_org_guard();
create trigger client_invoices_org_guard before insert or update on client_invoices for each row execute function finance_org_guard();
create trigger invoice_lines_org_guard before insert or update on invoice_lines for each row execute function finance_org_guard();
create trigger invoice_payments_org_guard before insert or update on invoice_payments for each row execute function finance_org_guard();
create trigger vendor_payments_org_guard before insert or update on vendor_payments for each row execute function finance_org_guard();
create trigger department_budgets_org_guard before insert or update on department_budgets for each row execute function finance_org_guard();
create trigger bank_statement_lines_org_guard before insert or update on bank_statement_lines for each row execute function finance_org_guard();

-- RPCs enforce a two-step approval chain and immutable payment evidence.
create or replace function finance_expense_decide(p_expense uuid,p_decision text,p_note text default null)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare e finance_expenses;
begin
 select * into e from finance_expenses where id=p_expense and org_id=current_org_id() for update;
 if e.id is null then raise exception 'expense not found'; end if;
 if p_decision not in ('APPROVE','REJECT') then raise exception 'invalid decision'; end if;
 if e.status not in ('SUBMITTED','MANAGER_APPROVED') then raise exception 'expense is not awaiting this decision'; end if;
 if e.status='SUBMITTED' then
   if e.employee_id=current_employee_id() or not (has_perm('finance.approve_manager') and (has_perm('finance.approve_all') or is_in_my_team(e.employee_id))) then raise exception 'manager approval permission required' using errcode='42501'; end if;
   if p_decision='REJECT' then update finance_expenses set status='REJECTED',manager_id=current_employee_id(),manager_decision_at=now(),manager_note=p_note,updated_at=now() where id=e.id;
   else update finance_expenses set status='MANAGER_APPROVED',manager_id=current_employee_id(),manager_decision_at=now(),manager_note=p_note,updated_at=now() where id=e.id; end if;
 else
   if e.employee_id=current_employee_id() or not has_perm('finance.approve') then raise exception 'finance approval permission required' using errcode='42501'; end if;
   if e.manager_id=current_employee_id() then raise exception 'manager and finance approval must be different people' using errcode='42501'; end if;
   if p_decision='REJECT' then update finance_expenses set status='REJECTED',finance_decided_by=current_employee_id(),finance_decision_at=now(),finance_note=p_note,updated_at=now() where id=e.id;
   else update finance_expenses set status='APPROVED',finance_decided_by=current_employee_id(),finance_decision_at=now(),finance_note=p_note,updated_at=now() where id=e.id; end if;
 end if;
 perform log_audit('finance.expense_'||lower(p_decision),'finance_expense',e.id::text,jsonb_build_object('stage',e.status,'amount',e.amount,'note',p_note));
end $$;
revoke all on function finance_expense_decide(uuid,text,text) from public,anon;
grant execute on function finance_expense_decide(uuid,text,text) to authenticated;

create or replace function finance_mark_expense_paid(p_expense uuid,p_reference text,p_method text,p_paid_on date)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare e finance_expenses;
begin
 if not has_perm('finance.pay') then raise exception 'finance.pay required' using errcode='42501'; end if;
 select * into e from finance_expenses where id=p_expense and org_id=current_org_id() for update;
 if e.id is null or e.status <> 'APPROVED' then raise exception 'only approved expenses can be paid'; end if;
 if p_paid_on is null or length(trim(p_reference))<3 or p_method not in ('BANK_TRANSFER','UPI','CASH','CARD','CHEQUE','OTHER') then raise exception 'valid payment reference and method required'; end if;
 update finance_expenses set status='PAID',payment_reference=trim(p_reference),payment_method=p_method,paid_on=p_paid_on,paid_by=current_employee_id(),paid_at=now(),updated_at=now() where id=e.id;
 perform log_audit('finance.expense_paid','finance_expense',e.id::text,jsonb_build_object('amount',e.amount,'reference',p_reference));
end $$;
revoke all on function finance_mark_expense_paid(uuid,text,text,date) from public,anon;
grant execute on function finance_mark_expense_paid(uuid,text,text,date) to authenticated;

create or replace function finance_record_invoice_payment(p_invoice uuid,p_amount numeric,p_paid_on date,p_method text,p_reference text,p_notes text default null)
returns uuid language plpgsql security definer set search_path=public,pg_temp as $$
declare i client_invoices; paid numeric(14,2); new_id uuid;
begin
 if not (has_perm('finance.manage') or has_perm('finance.pay')) then raise exception 'finance.manage required' using errcode='42501'; end if;
 select * into i from client_invoices where id=p_invoice and org_id=current_org_id() for update;
 if i.id is null or i.status not in ('ISSUED','PARTIALLY_PAID','OVERDUE') then raise exception 'invoice is not receivable'; end if;
 select coalesce(sum(amount),0) into paid from invoice_payments where invoice_id=i.id;
 if p_amount<=0 or p_amount > i.total_amount-paid then raise exception 'payment exceeds outstanding invoice balance'; end if;
 if p_method not in ('BANK_TRANSFER','UPI','CASH','CARD','CHEQUE','OTHER') or length(trim(p_reference))<3 then raise exception 'payment method and reference required'; end if;
 insert into invoice_payments(org_id,invoice_id,amount,paid_on,method,reference,notes,recorded_by) values(i.org_id,i.id,p_amount,p_paid_on,p_method,trim(p_reference),p_notes,current_employee_id()) returning id into new_id;
 select coalesce(sum(amount),0) into paid from invoice_payments where invoice_id=i.id;
 update client_invoices set status=case when paid>=i.total_amount then 'PAID' else 'PARTIALLY_PAID' end,updated_at=now() where id=i.id;
 perform log_audit('finance.invoice_payment_recorded','client_invoice',i.id::text,jsonb_build_object('payment_id',new_id,'amount',p_amount,'reference',p_reference));
 return new_id;
end $$;
revoke all on function finance_record_invoice_payment(uuid,numeric,date,text,text,text) from public,anon;
grant execute on function finance_record_invoice_payment(uuid,numeric,date,text,text,text) to authenticated;

-- Tenant-scoped RLS. Employee self-service is restricted to own submitted expenses.
alter table vendors enable row level security;
create policy vendors_finance_read on vendors for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage') or has_perm('finance.pay')));
create policy vendors_finance_write on vendors for all to authenticated using(org_id=current_org_id() and has_perm('finance.manage')) with check(org_id=current_org_id() and has_perm('finance.manage'));
alter table finance_expenses enable row level security;
create policy finance_expenses_read on finance_expenses for select to authenticated using(org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('finance.view') or has_perm('finance.manage') or has_perm('finance.approve') or has_perm('finance.pay') or has_perm('finance.export') or has_perm('finance.approve_all') or (has_perm('finance.approve_manager') and is_in_my_team(employee_id))));
create policy finance_expenses_insert on finance_expenses for insert to authenticated with check(org_id=current_org_id() and employee_id=current_employee_id() and status in ('DRAFT','SUBMITTED') and manager_id is null and manager_decision_at is null and finance_decided_by is null and finance_decision_at is null and paid_by is null and paid_at is null and paid_on is null and payment_reference is null and payment_method is null and manager_note is null and finance_note is null  );
revoke delete on finance_expenses from authenticated;

alter table client_invoices enable row level security;
create policy invoices_read on client_invoices for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage') or has_perm('finance.pay')));
alter table invoice_lines enable row level security;
create policy invoice_lines_read on invoice_lines for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage') or has_perm('finance.pay')));
alter table invoice_payments enable row level security;
create policy invoice_payments_read on invoice_payments for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage') or has_perm('finance.pay') or has_perm('finance.export')));
create policy invoice_payments_insert on invoice_payments for insert to authenticated with check(false); -- all payments use transaction-safe RPC
alter table vendor_payments enable row level security;
create policy vendor_payments_read on vendor_payments for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage') or has_perm('finance.pay') or has_perm('finance.export')));
create policy vendor_payments_insert on vendor_payments for insert to authenticated with check(org_id=current_org_id() and has_perm('finance.pay') and recorded_by=current_employee_id());
alter table department_budgets enable row level security;
create policy budgets_read on department_budgets for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage')));
create policy budgets_write on department_budgets for all to authenticated using(org_id=current_org_id() and has_perm('finance.manage')) with check(org_id=current_org_id() and has_perm('finance.manage'));
alter table bank_reconciliations enable row level security;
create policy reconciliation_read on bank_reconciliations for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage')));
create policy reconciliation_insert on bank_reconciliations for insert to authenticated with check(org_id=current_org_id() and has_perm('finance.manage') and status='OPEN' and created_by=current_employee_id() and reconciled_by is null and reconciled_at is null);
alter table bank_statement_lines enable row level security;
create policy statement_lines_read on bank_statement_lines for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage')));
create policy statement_lines_insert on bank_statement_lines for insert to authenticated with check(org_id=current_org_id() and has_perm('finance.manage') and matched_type is null and matched_id is null and matched_at is null and matched_by is null);

-- Private receipt bucket; the expense row is the authoritative access check.
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('finance-receipts','finance-receipts',false,10485760,array['application/pdf','image/jpeg','image/png','image/webp'])
on conflict(id) do update set public=false,file_size_limit=10485760,allowed_mime_types=excluded.allowed_mime_types;
create policy finance_receipts_read on storage.objects for select to authenticated using(bucket_id='finance-receipts' and exists(
 select 1 from finance_expenses e where e.receipt_path=name and e.org_id=current_org_id() and
 (e.employee_id=current_employee_id() or has_perm('finance.view') or has_perm('finance.manage') or has_perm('finance.approve') or has_perm('finance.pay') or has_perm('finance.export') or has_perm('finance.approve_all') or (has_perm('finance.approve_manager') and is_in_my_team(e.employee_id)))
));
create policy finance_receipts_insert on storage.objects for insert to authenticated with check(bucket_id='finance-receipts' and (storage.foldername(name))[1]=current_org_id()::text and (storage.foldername(name))[2]=current_employee_id()::text and lower(storage.extension(name)) in ('pdf','jpg','jpeg','png','webp'));
create policy finance_receipts_delete on storage.objects for delete to authenticated using(bucket_id='finance-receipts' and (storage.foldername(name))[1]=current_org_id()::text and (storage.foldername(name))[2]=current_employee_id()::text and not exists(select 1 from finance_expenses e where e.receipt_path=name and e.org_id=current_org_id()));

-- Audit all finance master/ledger mutations, excluding receipt bytes.
create or replace function finance_audit_trigger() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if tg_op='DELETE' then
   perform _audit(old.org_id,'finance.'||lower(tg_op),tg_table_name,old.id::text,jsonb_build_object('status',old.status));
   return old;
 else
   perform _audit(new.org_id,'finance.'||lower(tg_op),tg_table_name,new.id::text,jsonb_build_object('status',new.status));
   return new;
 end if;
end $$;
create trigger finance_expenses_audit after insert or update or delete on finance_expenses for each row execute function finance_audit_trigger();
create trigger finance_invoices_audit after insert or update or delete on client_invoices for each row execute function finance_audit_trigger();
create trigger finance_vendors_audit after insert or update or delete on vendors for each row execute function finance_audit_trigger();

-- Read-only report views, scoped by the underlying RLS-protected tables.
create view finance_monthly_summary with (security_invoker=true) as
select org_id,date_trunc('month',expense_date)::date as month,
 sum(amount) filter(where status in ('APPROVED','PAID')) as approved_expenditure,
 sum(amount) filter(where status='PAID') as paid_expenditure,
 count(*) filter(where status in ('SUBMITTED','MANAGER_APPROVED')) as pending_approvals
from finance_expenses group by org_id,date_trunc('month',expense_date)::date;
create view finance_invoice_balances with (security_invoker=true) as
select i.id,i.org_id,i.invoice_number,i.client_id,i.issue_date,i.due_date,i.currency,i.total_amount,
 case when i.status in ('ISSUED','PARTIALLY_PAID') and i.due_date<current_date then 'OVERDUE' else i.status end as status,
 coalesce(sum(p.amount),0)::numeric(14,2) paid_amount,(i.total_amount-coalesce(sum(p.amount),0))::numeric(14,2) outstanding_amount
from client_invoices i left join invoice_payments p on p.invoice_id=i.id group by i.id;

-- Cross-tenant validation for reconciliation headers and payment actors.
create or replace function finance_org_guard_more() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if tg_table_name='bank_reconciliations' then
   if not exists(select 1 from employees where id=new.created_by and org_id=new.org_id) then raise exception 'creator organisation mismatch' using errcode='23514'; end if;
   if new.reconciled_by is not null and not exists(select 1 from employees where id=new.reconciled_by and org_id=new.org_id) then raise exception 'reconciler organisation mismatch' using errcode='23514'; end if;
 elsif tg_table_name='invoice_payments' then
   if not exists(select 1 from employees where id=new.recorded_by and org_id=new.org_id) then raise exception 'recorder organisation mismatch' using errcode='23514'; end if;
 elsif tg_table_name='vendor_payments' then
   if not exists(select 1 from employees where id=new.recorded_by and org_id=new.org_id) then raise exception 'recorder organisation mismatch' using errcode='23514'; end if;
 end if;
 return new;
end $$;
create trigger bank_reconciliations_org_guard before insert or update on bank_reconciliations for each row execute function finance_org_guard_more();
create trigger invoice_payments_org_guard_more before insert or update on invoice_payments for each row execute function finance_org_guard_more();
create trigger vendor_payments_org_guard_more before insert or update on vendor_payments for each row execute function finance_org_guard_more();

-- Default company administrators receive the finance operations set; additional
-- Finance/Accounts users should be granted the exact permissions by Super Admin.
insert into role_permissions(org_id,role,permission)
select o.id,'ADMIN'::app_role,p.permission from organizations o
cross join (values ('finance.view'),('finance.manage'),('finance.approve_manager'),('finance.approve_all'),('finance.approve'),('finance.pay'),('finance.export')) as p(permission)
on conflict do nothing;

-- Restrict sensitive state changes to transaction-safe RPCs; RLS alone cannot
-- constrain which columns a caller updates.
revoke update on finance_expenses from authenticated;
revoke update, delete on client_invoices from authenticated;
revoke update on invoice_payments from authenticated;
revoke update on vendor_payments from authenticated;
revoke update on bank_statement_lines from authenticated;
revoke update on bank_reconciliations from authenticated;

create or replace function finance_create_invoice(
 p_client_id uuid,p_project_id uuid,p_invoice_number text,p_issue_date date,p_due_date date,
 p_description text,p_quantity numeric,p_unit_price numeric,p_tax_amount numeric,p_notes text default null
) returns uuid language plpgsql security definer set search_path=public,pg_temp as $$
declare v_id uuid; v_org uuid:=current_org_id(); v_subtotal numeric(14,2);
begin
 if not has_perm('finance.manage') then raise exception 'finance.manage required' using errcode='42501'; end if;
 if v_org is null or not exists(select 1 from clients where id=p_client_id and org_id=v_org) then raise exception 'client not found in this organisation'; end if;
 if p_project_id is not null and not exists(select 1 from projects where id=p_project_id and org_id=v_org) then raise exception 'project not found in this organisation'; end if;
 if p_due_date<p_issue_date or length(trim(p_invoice_number))<2 or length(trim(p_description))<2 or p_quantity<=0 or p_unit_price<0 or p_tax_amount<0 then raise exception 'invalid invoice details'; end if;
 v_subtotal:=round(p_quantity*p_unit_price,2);
 insert into client_invoices(org_id,invoice_number,client_id,project_id,issue_date,due_date,subtotal,tax_amount,status,notes,issued_by)
 values(v_org,trim(p_invoice_number),p_client_id,p_project_id,p_issue_date,p_due_date,v_subtotal,p_tax_amount,'DRAFT',p_notes,current_employee_id()) returning id into v_id;
 insert into invoice_lines(org_id,invoice_id,description,quantity,unit_price) values(v_org,v_id,trim(p_description),p_quantity,p_unit_price);
 perform log_audit('finance.invoice_draft_created','client_invoice',v_id::text,jsonb_build_object('invoice_number',p_invoice_number,'total',v_subtotal+p_tax_amount));
 return v_id;
end $$;
revoke all on function finance_create_invoice(uuid,uuid,text,date,date,text,numeric,numeric,numeric,text) from public,anon;
grant execute on function finance_create_invoice(uuid,uuid,text,date,date,text,numeric,numeric,numeric,text) to authenticated;
revoke insert,update,delete on client_invoices from authenticated;
revoke insert,update,delete on invoice_lines from authenticated;

create or replace function finance_issue_invoice(p_invoice uuid)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare i client_invoices; n int; line_sum numeric(14,2);
begin
 if not has_perm('finance.manage') then raise exception 'finance.manage required' using errcode='42501'; end if;
 select * into i from client_invoices where id=p_invoice and org_id=current_org_id() for update;
 if i.id is null or i.status<>'DRAFT' then raise exception 'only draft invoices can be issued'; end if;
 select count(*),coalesce(sum(line_total),0) into n,line_sum from invoice_lines where invoice_id=i.id and org_id=i.org_id;
 if n=0 or i.total_amount<=0 or round(line_sum,2)<>round(i.subtotal,2) then raise exception 'invoice lines must exist and equal the invoice subtotal'; end if;
 update client_invoices set status='ISSUED',updated_at=now() where id=i.id;
 perform log_audit('finance.invoice_issued','client_invoice',i.id::text,jsonb_build_object('total',i.total_amount));
end $$;
revoke all on function finance_issue_invoice(uuid) from public,anon;
grant execute on function finance_issue_invoice(uuid) to authenticated;

create or replace function finance_match_statement_line(p_line uuid,p_type text,p_id uuid)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare l bank_statement_lines; amount numeric(14,2); expected_side text;
begin
 if not has_perm('finance.manage') then raise exception 'finance.manage required' using errcode='42501'; end if;
 select * into l from bank_statement_lines where id=p_line and org_id=current_org_id() for update;
 if l.id is null or l.matched_id is not null or not exists(select 1 from bank_reconciliations r where r.id=l.reconciliation_id and r.org_id=l.org_id and r.status='OPEN') then raise exception 'statement line missing, closed or already matched'; end if;
 if p_type='EXPENSE' then
   select e.amount into amount from finance_expenses e where e.id=p_id and e.org_id=l.org_id and e.status='PAID'; expected_side:='DEBIT';
 elsif p_type='VENDOR_PAYMENT' then
   select p.amount into amount from vendor_payments p where p.id=p_id and p.org_id=l.org_id; expected_side:='DEBIT';
 elsif p_type='INVOICE_PAYMENT' then
   select p.amount into amount from invoice_payments p where p.id=p_id and p.org_id=l.org_id; expected_side:='CREDIT';
 else raise exception 'invalid match type'; end if;
 if amount is null then raise exception 'matching ledger transaction not found'; end if;
 if round(amount,2)<>round(case when expected_side='DEBIT' then l.debit else l.credit end,2) then raise exception 'statement amount or debit/credit direction does not match'; end if;
 update bank_statement_lines set matched_type=p_type,matched_id=p_id,matched_at=now(),matched_by=current_employee_id() where id=l.id;
 perform log_audit('finance.statement_line_matched','bank_statement_line',l.id::text,jsonb_build_object('matched_type',p_type,'matched_id',p_id));
end $$;
revoke all on function finance_match_statement_line(uuid,text,uuid) from public,anon;
grant execute on function finance_match_statement_line(uuid,text,uuid) to authenticated;

create or replace function finance_close_reconciliation(p_reconciliation uuid)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare r bank_reconciliations; line_count int; matched_count int; movement numeric(14,2);
begin
 if not has_perm('finance.manage') then raise exception 'finance.manage required' using errcode='42501'; end if;
 select * into r from bank_reconciliations where id=p_reconciliation and org_id=current_org_id() for update;
 if r.id is null or r.status not in ('OPEN','IN_REVIEW') then raise exception 'reconciliation is not open'; end if;
 select count(*),count(*) filter(where matched_id is not null),coalesce(sum(credit-debit),0) into line_count,matched_count,movement from bank_statement_lines where reconciliation_id=r.id and org_id=r.org_id;
 if line_count=0 or line_count<>matched_count then raise exception 'all statement lines must be matched before closing'; end if;
 if round(r.opening_balance+movement,2)<>round(r.closing_balance,2) then raise exception 'statement movement does not reconcile to closing balance'; end if;
 update bank_reconciliations set status='RECONCILED',reconciled_by=current_employee_id(),reconciled_at=now() where id=r.id;
 perform log_audit('finance.reconciliation_closed','bank_reconciliation',r.id::text,jsonb_build_object('lines',line_count,'movement',movement));
end $$;
revoke all on function finance_close_reconciliation(uuid) from public,anon;
grant execute on function finance_close_reconciliation(uuid) to authenticated;

create or replace function finance_audit_ledger() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare v jsonb; v_id text; v_org uuid;
begin
 v:=case when tg_op='DELETE' then to_jsonb(old) else to_jsonb(new) end;
 v_id:=v->>'id'; v_org:=(v->>'org_id')::uuid;
 perform _audit(v_org,'finance.'||lower(tg_table_name)||'.'||lower(tg_op),tg_table_name,v_id,
   jsonb_build_object('status',v->>'status','amount',v->>'amount','reference',v->>'reference'));
 if tg_op='DELETE' then return old; else return new; end if;
end $$;
create trigger finance_invoice_payments_audit after insert or update or delete on invoice_payments for each row execute function finance_audit_ledger();
create trigger finance_vendor_payments_audit after insert or update or delete on vendor_payments for each row execute function finance_audit_ledger();
create trigger finance_budgets_audit after insert or update or delete on department_budgets for each row execute function finance_audit_ledger();
create trigger finance_reconciliations_audit after insert or update or delete on bank_reconciliations for each row execute function finance_audit_ledger();
create trigger finance_statement_lines_audit after insert or update or delete on bank_statement_lines for each row execute function finance_audit_ledger();

-- Finance operators must be able to choose the org's clients/projects on invoices and cost allocations.
create policy finance_clients_read on clients for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage')));
create policy finance_projects_read on projects for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage')));

-- Avoid duplicate budget rows when one of the optional dimensions is NULL.
create unique index department_budgets_project_unique on department_budgets(org_id,project_id,period_start,category) where department_id is null;
create unique index department_budgets_department_unique on department_budgets(org_id,department_id,period_start,category) where project_id is null;

-- Keep the SQL grant guard aligned with the application permission catalogue.
create or replace function is_sensitive_permission(p text) returns boolean language sql immutable as $$
  select p like 'payroll.%' or p like 'salary.%' or p like 'finance.%'
      or p in ('roles.manage','audit.view','settings.manage')
$$;

-- >>> 0011_operations_communication.sql
-- Block 05: Projects & Operations + internal communication workspace.
-- All objects are tenant-scoped. Messages are append-only; time approvals are RPC-only.

create table project_milestones (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  project_id uuid not null references projects(id) on delete cascade, title text not null check(length(trim(title)) between 2 and 180),
  description text, owner_id uuid references employees(id) on delete set null, due_date date,
  status text not null default 'PENDING' check(status in ('PENDING','IN_PROGRESS','COMPLETED','AT_RISK')),
  sort_order int not null default 0, created_by uuid not null references employees(id), created_at timestamptz not null default now(),
  completed_at timestamptz
);
create index project_milestones_project_idx on project_milestones(project_id,sort_order,due_date);

create table project_updates (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  project_id uuid not null references projects(id) on delete cascade, author_id uuid not null references employees(id),
  update_type text not null default 'UPDATE' check(update_type in ('UPDATE','RISK','DECISION','MILESTONE')),
  body text not null check(length(trim(body)) between 2 and 5000), created_at timestamptz not null default now()
);
create index project_updates_feed_idx on project_updates(project_id,created_at desc);

create table project_time_entries (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  project_id uuid not null references projects(id) on delete cascade, task_id uuid references tasks(id) on delete set null,
  employee_id uuid not null references employees(id), work_date date not null, hours numeric(6,2) not null check(hours > 0 and hours <= 24),
  notes text not null check(length(trim(notes)) between 2 and 1000), billable boolean not null default true,
  status text not null default 'SUBMITTED' check(status in ('SUBMITTED','APPROVED','REJECTED')),
  decided_by uuid references employees(id), decided_at timestamptz, decision_note text, created_at timestamptz not null default now(),
  check ((status='SUBMITTED' and decided_by is null and decided_at is null) or (status<>'SUBMITTED' and decided_by is not null and decided_at is not null))
);
create index project_time_entries_project_idx on project_time_entries(project_id,work_date desc);
create index project_time_entries_employee_idx on project_time_entries(employee_id,work_date desc);

create or replace function is_project_workspace_member(p_project uuid) returns boolean
language sql stable security definer set search_path=public,pg_temp as $$
 select exists(select 1 from projects p where p.id=p_project and p.org_id=current_org_id()
   and (p.manager_id=current_employee_id() or exists(select 1 from project_members pm where pm.project_id=p.id and pm.employee_id=current_employee_id())))
$$;
revoke all on function is_project_workspace_member(uuid) from public,anon;
grant execute on function is_project_workspace_member(uuid) to authenticated;

alter table project_milestones enable row level security;
alter table project_updates enable row level security;
alter table project_time_entries enable row level security;
create policy milestone_read on project_milestones for select to authenticated using(org_id=current_org_id() and (has_perm('projects.view_all') or is_project_workspace_member(project_id)));
create policy milestone_write on project_milestones for all to authenticated using(org_id=current_org_id() and (has_perm('projects.manage') or exists(select 1 from projects p where p.id=project_id and p.manager_id=current_employee_id()))) with check(org_id=current_org_id() and (has_perm('projects.manage') or exists(select 1 from projects p where p.id=project_id and p.manager_id=current_employee_id())));
create policy project_update_read on project_updates for select to authenticated using(org_id=current_org_id() and (has_perm('projects.view_all') or is_project_workspace_member(project_id)));
create policy project_update_insert on project_updates for insert to authenticated with check(org_id=current_org_id() and author_id=current_employee_id() and is_project_workspace_member(project_id));
create policy project_time_read on project_time_entries for select to authenticated using(org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('projects.view_all') or has_perm('projects.manage') or is_project_workspace_member(project_id)));
create policy project_time_insert on project_time_entries for insert to authenticated with check(org_id=current_org_id() and employee_id=current_employee_id() and status='SUBMITTED' and decided_by is null and is_project_workspace_member(project_id));

create or replace function decide_project_time_entry(p_entry uuid,p_approve boolean,p_note text default null) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare v project_time_entries;
begin
 if not (has_perm('projects.manage') or has_perm('projects.time_approve')) then raise exception 'project time approval permission required' using errcode='42501'; end if;
 select * into v from project_time_entries where id=p_entry and org_id=current_org_id() for update;
 if v.id is null or v.status<>'SUBMITTED' then raise exception 'time entry unavailable or already decided'; end if;
 if v.employee_id=current_employee_id() then raise exception 'cannot approve your own time entry' using errcode='42501'; end if;
 update project_time_entries set status=case when p_approve then 'APPROVED' else 'REJECTED' end,
  decided_by=current_employee_id(),decided_at=now(),decision_note=left(p_note,1000) where id=p_entry;
 perform _audit(current_org_id(),case when p_approve then 'project.time.approved' else 'project.time.rejected' end,'project_time_entry',p_entry::text,jsonb_build_object('hours',v.hours,'project_id',v.project_id));
end $$;
revoke all on function decide_project_time_entry(uuid,boolean,text) from public,anon;
grant execute on function decide_project_time_entry(uuid,boolean,text) to authenticated;

-- Communication: channels include org-wide, department, project, private group and direct conversations.
create table chat_channels (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 name text not null check(length(trim(name)) between 1 and 100), description text,
 channel_type text not null check(channel_type in ('PUBLIC','DEPARTMENT','PROJECT','GROUP','DIRECT')),
 department_id uuid references departments(id) on delete cascade, project_id uuid references projects(id) on delete cascade,
 direct_key text, created_by uuid not null references employees(id), archived_at timestamptz,
 created_at timestamptz not null default now(),
 check ((channel_type='DEPARTMENT')=(department_id is not null)),
 check ((channel_type='PROJECT')=(project_id is not null)),
 check ((channel_type='DIRECT')=(direct_key is not null)),
 unique(org_id,direct_key)
);
create index chat_channels_org_type_idx on chat_channels(org_id,channel_type,created_at desc);

create table chat_channel_members (
 channel_id uuid not null references chat_channels(id) on delete cascade,
 employee_id uuid not null references employees(id) on delete cascade,
 member_role text not null default 'MEMBER' check(member_role in ('OWNER','MODERATOR','MEMBER')),
 joined_at timestamptz not null default now(), last_read_at timestamptz,
 primary key(channel_id,employee_id)
);
create index chat_members_employee_idx on chat_channel_members(employee_id,channel_id);

create table chat_messages (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 channel_id uuid not null references chat_channels(id) on delete cascade,
 author_id uuid not null references employees(id), body text not null check(length(trim(body)) between 1 and 10000),
 parent_message_id uuid references chat_messages(id) on delete set null,
 edited_at timestamptz, deleted_at timestamptz, created_at timestamptz not null default now()
);
create index chat_messages_channel_idx on chat_messages(channel_id,created_at desc);

create table chat_reactions (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 message_id uuid not null references chat_messages(id) on delete cascade, employee_id uuid not null references employees(id) on delete cascade,
 reaction text not null check(reaction in ('👍','❤️','😂','🎉','👀','🙏')), created_at timestamptz not null default now(), unique(message_id,employee_id,reaction)
);
create index chat_reactions_message_idx on chat_reactions(message_id);

create or replace function is_chat_member(p_channel uuid) returns boolean
language sql stable security definer set search_path=public,pg_temp as $$
 select exists(select 1 from chat_channel_members m join chat_channels c on c.id=m.channel_id
  where m.channel_id=p_channel and m.employee_id=current_employee_id() and c.org_id=current_org_id() and c.archived_at is null)
$$;
revoke all on function is_chat_member(uuid) from public,anon;
grant execute on function is_chat_member(uuid) to authenticated;

alter table chat_channels enable row level security;
alter table chat_channel_members enable row level security;
alter table chat_messages enable row level security;
alter table chat_reactions enable row level security;
create policy chat_channels_read on chat_channels for select to authenticated using(org_id=current_org_id() and archived_at is null and
 (channel_type='PUBLIC' or (channel_type='DEPARTMENT' and department_id=(select department_id from employees where id=current_employee_id())) or is_chat_member(id)));
create policy chat_channels_create on chat_channels for insert to authenticated with check(org_id=current_org_id() and created_by=current_employee_id() and (has_perm('communication.manage') or channel_type in ('GROUP','DIRECT')));
create policy chat_channels_manage on chat_channels for update to authenticated using(org_id=current_org_id() and (created_by=current_employee_id() or has_perm('communication.manage'))) with check(org_id=current_org_id());
create policy chat_members_read on chat_channel_members for select to authenticated using(is_chat_member(channel_id) or employee_id=current_employee_id() or has_perm('communication.manage'));
create policy chat_members_add on chat_channel_members for insert to authenticated with check(employee_id=current_employee_id() or exists(select 1 from chat_channels c where c.id=channel_id and c.created_by=current_employee_id()) or has_perm('communication.manage'));
create policy chat_members_update_self on chat_channel_members for update to authenticated using(employee_id=current_employee_id()) with check(employee_id=current_employee_id());
create policy chat_messages_read on chat_messages for select to authenticated using(org_id=current_org_id() and is_chat_member(channel_id));
create policy chat_messages_insert on chat_messages for insert to authenticated with check(org_id=current_org_id() and author_id=current_employee_id() and is_chat_member(channel_id) and deleted_at is null and edited_at is null);
create policy chat_messages_edit_own on chat_messages for update to authenticated using(author_id=current_employee_id() and created_at>now()-interval '15 minutes' and is_chat_member(channel_id)) with check(author_id=current_employee_id() and created_at>now()-interval '15 minutes' and is_chat_member(channel_id));
create policy chat_reactions_read on chat_reactions for select to authenticated using(org_id=current_org_id() and exists(select 1 from chat_messages m where m.id=message_id and is_chat_member(m.channel_id)));
create policy chat_reactions_add on chat_reactions for insert to authenticated with check(org_id=current_org_id() and employee_id=current_employee_id() and exists(select 1 from chat_messages m where m.id=message_id and is_chat_member(m.channel_id)));
create policy chat_reactions_remove on chat_reactions for delete to authenticated using(employee_id=current_employee_id() and org_id=current_org_id());

-- A private bucket: object path is org/channel/employee/filename. Membership is checked for reads.
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
 values('chat-files','chat-files',false,15728640,array['application/pdf','image/jpeg','image/png','image/webp','text/plain','application/zip'])
 on conflict(id) do update set public=false,file_size_limit=15728640,allowed_mime_types=excluded.allowed_mime_types;
create policy chat_files_read on storage.objects for select to authenticated using(bucket_id='chat-files' and split_part(name,'/',1)=current_org_id()::text and is_chat_member(split_part(name,'/',2)::uuid));
create policy chat_files_insert on storage.objects for insert to authenticated with check(bucket_id='chat-files' and split_part(name,'/',1)=current_org_id()::text and split_part(name,'/',3)=current_employee_id()::text and is_chat_member(split_part(name,'/',2)::uuid));
create policy chat_files_delete on storage.objects for delete to authenticated using(bucket_id='chat-files' and split_part(name,'/',1)=current_org_id()::text and split_part(name,'/',3)=current_employee_id()::text);

-- Permission catalogue additions; existing organisations receive them too.
insert into role_permissions(org_id,role,permission)
select o.id, r.role, p.permission from organizations o
cross join (values ('ADMIN'::app_role),('OPERATIONS_MANAGER'::app_role),('PROJECT_MANAGER'::app_role),('DEPARTMENT_MANAGER'::app_role),('TEAM_LEAD'::app_role)) r(role)
cross join (values ('communication.view'),('communication.send'),('projects.time_log'),('projects.time_approve'),('projects.updates')) p(permission)
on conflict do nothing;
insert into role_permissions(org_id,role,permission)
select o.id, r.role, p.permission from organizations o
cross join (values ('EMPLOYEE'::app_role),('INTERN'::app_role),('SALES_EXECUTIVE'::app_role)) r(role)
cross join (values ('communication.view'),('communication.send'),('projects.time_log'),('projects.updates')) p(permission)
on conflict do nothing;
insert into role_permissions(org_id,role,permission)
select o.id, 'HR_MANAGER'::app_role, p.permission from organizations o
cross join (values ('communication.view'),('communication.send'),('projects.updates')) p(permission)
on conflict do nothing;

-- Keep message records in the Supabase Realtime publication for clients that enable realtime auth.
do $$ begin
 if exists(select 1 from pg_publication where pubname='supabase_realtime') and not exists(
   select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='chat_messages') then
   alter publication supabase_realtime add table public.chat_messages;
 end if;
end $$;

-- Message attachments are private and visible only to channel members.
create table chat_attachments (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 channel_id uuid not null references chat_channels(id) on delete cascade, message_id uuid not null references chat_messages(id) on delete cascade,
 uploaded_by uuid not null references employees(id), storage_path text not null unique, file_name text not null,
 mime_type text not null check(mime_type in ('application/pdf','image/jpeg','image/png','image/webp','text/plain','application/zip')),
 file_size bigint not null check(file_size between 1 and 15728640), created_at timestamptz not null default now()
);
alter table chat_attachments enable row level security;
create policy chat_attachments_read on chat_attachments for select to authenticated using(org_id=current_org_id() and is_chat_member(channel_id));
create policy chat_attachments_insert on chat_attachments for insert to authenticated with check(org_id=current_org_id() and uploaded_by=current_employee_id() and is_chat_member(channel_id) and exists(select 1 from chat_messages m where m.id=chat_attachments.message_id and m.channel_id=chat_attachments.channel_id and m.author_id=current_employee_id()));
create policy chat_members_public_join on chat_channel_members for insert to authenticated with check(employee_id=current_employee_id() and exists(select 1 from chat_channels c where c.id=channel_id and c.org_id=current_org_id() and c.channel_type in ('PUBLIC','DEPARTMENT')));
drop policy chat_members_public_join on chat_channel_members;
create policy chat_members_public_join on chat_channel_members for insert to authenticated with check(
 employee_id=current_employee_id() and exists(select 1 from chat_channels c where c.id=channel_id and c.org_id=current_org_id() and
  (c.channel_type='PUBLIC' or (c.channel_type='DEPARTMENT' and c.department_id=(select e.department_id from employees e where e.id=current_employee_id())))));

create or replace function open_direct_conversation(p_employee uuid) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_key text; v_channel uuid; v_other employees;
begin
 if p_employee=current_employee_id() then raise exception 'cannot open a direct conversation with yourself'; end if;
 select * into v_other from employees where id=p_employee and org_id=current_org_id() and status<>'EXITED';
 if v_other.id is null then raise exception 'employee not found in this organisation'; end if;
 v_key:=least(current_employee_id()::text,p_employee::text)||':'||greatest(current_employee_id()::text,p_employee::text);
 insert into chat_channels(org_id,name,channel_type,direct_key,created_by)
 values(current_org_id(),v_other.full_name,'DIRECT',v_key,current_employee_id())
 on conflict(org_id,direct_key) do update set direct_key=excluded.direct_key returning id into v_channel;
 insert into chat_channel_members(channel_id,employee_id,member_role) values(v_channel,current_employee_id(),'OWNER'),(v_channel,p_employee,'MEMBER') on conflict do nothing;
 return v_channel;
end $$;
revoke all on function open_direct_conversation(uuid) from public,anon;
grant execute on function open_direct_conversation(uuid) to authenticated;

-- Company announcements (separate from chat so important notices remain discoverable).
create table company_announcements (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 title text not null check(length(trim(title)) between 3 and 180), body text not null check(length(trim(body)) between 3 and 10000),
 audience text not null default 'ALL' check(audience in ('ALL','DEPARTMENT','PROJECT')),
 department_id uuid references departments(id) on delete cascade, project_id uuid references projects(id) on delete cascade,
 pinned boolean not null default false, published_at timestamptz not null default now(), expires_at timestamptz,
 created_by uuid not null references employees(id), created_at timestamptz not null default now(),
 check ((audience='DEPARTMENT')=(department_id is not null)), check ((audience='PROJECT')=(project_id is not null))
);
create index announcements_feed_idx on company_announcements(org_id,pinned desc,published_at desc);
alter table company_announcements enable row level security;
create policy announcements_read on company_announcements for select to authenticated using(org_id=current_org_id() and published_at<=now() and (expires_at is null or expires_at>now()) and (audience='ALL' or (audience='DEPARTMENT' and department_id=(select department_id from employees where id=current_employee_id())) or (audience='PROJECT' and is_project_workspace_member(project_id))));
create policy announcements_write on company_announcements for all to authenticated using(org_id=current_org_id() and has_perm('communication.manage')) with check(org_id=current_org_id() and created_by=current_employee_id() and has_perm('communication.manage'));

-- Project managers can create a project channel and seed membership from the workspace roster.
drop policy chat_channels_create on chat_channels;
create policy chat_channels_create on chat_channels for insert to authenticated with check(org_id=current_org_id() and created_by=current_employee_id() and
 (has_perm('communication.manage') or channel_type in ('GROUP','DIRECT') or (channel_type='PROJECT' and has_perm('projects.manage'))));
insert into role_permissions(org_id,role,permission)
select o.id,r.role,'projects.workspace_view' from organizations o
cross join (values ('EMPLOYEE'::app_role),('INTERN'::app_role),('SALES_EXECUTIVE'::app_role),('TEAM_LEAD'::app_role),('DEPARTMENT_MANAGER'::app_role),('PROJECT_MANAGER'::app_role),('OPERATIONS_MANAGER'::app_role),('ADMIN'::app_role)) r(role)
on conflict do nothing;
drop policy chat_channels_read on chat_channels;
create policy chat_channels_read on chat_channels for select to authenticated using(org_id=current_org_id() and archived_at is null and
 (created_by=current_employee_id() or channel_type='PUBLIC' or (channel_type='DEPARTMENT' and department_id=(select department_id from employees where id=current_employee_id())) or is_chat_member(id)));
insert into role_permissions(org_id,role,permission)
select o.id,r.role,'communication.manage' from organizations o
cross join (values ('ADMIN'::app_role),('OPERATIONS_MANAGER'::app_role),('HR_MANAGER'::app_role)) r(role)
on conflict do nothing;
-- Project managers may maintain membership of the matching project channel.
drop policy chat_members_add on chat_channel_members;
create policy chat_members_add on chat_channel_members for insert to authenticated with check(
 employee_id=current_employee_id() or has_perm('communication.manage') or
 exists(select 1 from chat_channels c where c.id=channel_id and c.created_by=current_employee_id()) or
 (has_perm('projects.manage') and exists(select 1 from chat_channels c where c.id=channel_id and c.channel_type='PROJECT' and has_perm('projects.manage'))));

create or replace function open_direct_conversation(p_employee uuid) returns uuid
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_key text; v_channel uuid; v_other employees;
begin
 if p_employee=current_employee_id() then raise exception 'cannot open a direct conversation with yourself'; end if;
 select * into v_other from employees where id=p_employee and org_id=current_org_id() and status<>'EXITED';
 if v_other.id is null then raise exception 'employee not found in this organisation'; end if;
 v_key:=least(current_employee_id()::text,p_employee::text)||':'||greatest(current_employee_id()::text,p_employee::text);
 insert into chat_channels(org_id,name,channel_type,direct_key,created_by)
 values(current_org_id(),'Direct message','DIRECT',v_key,current_employee_id())
 on conflict(org_id,direct_key) do update set direct_key=excluded.direct_key returning id into v_channel;
 insert into chat_channel_members(channel_id,employee_id,member_role) values(v_channel,current_employee_id(),'OWNER'),(v_channel,p_employee,'MEMBER') on conflict do nothing;
 return v_channel;
end $$;

-- Tighten channel membership: only public/department self-join, channel creator,
-- communication managers, or project managers managing a project room can add members.
drop policy chat_members_add on chat_channel_members;
create policy chat_members_add on chat_channel_members for insert to authenticated with check(
 has_perm('communication.manage') or
 exists(select 1 from chat_channels c where c.id=channel_id and c.created_by=current_employee_id()) or
 (has_perm('projects.manage') and exists(select 1 from chat_channels c where c.id=channel_id and c.channel_type='PROJECT')));
drop policy chat_channels_create on chat_channels;
create policy chat_channels_create on chat_channels for insert to authenticated with check(org_id=current_org_id() and created_by=current_employee_id() and
 (has_perm('communication.manage') or channel_type='GROUP' or (channel_type='PROJECT' and has_perm('projects.manage'))));

create or replace function operations_org_guard() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if tg_table_name='project_milestones' then
  if not exists(select 1 from projects p where p.id=new.project_id and p.org_id=new.org_id) then raise exception 'milestone project organisation mismatch' using errcode='23514'; end if;
  if new.owner_id is not null and not exists(select 1 from employees e where e.id=new.owner_id and e.org_id=new.org_id) then raise exception 'milestone owner organisation mismatch' using errcode='23514'; end if;
  if not exists(select 1 from employees e where e.id=new.created_by and e.org_id=new.org_id) then raise exception 'milestone creator organisation mismatch' using errcode='23514'; end if;
 elsif tg_table_name='project_updates' then
  if not exists(select 1 from projects p where p.id=new.project_id and p.org_id=new.org_id) or not exists(select 1 from employees e where e.id=new.author_id and e.org_id=new.org_id) then raise exception 'project update organisation mismatch' using errcode='23514'; end if;
 elsif tg_table_name='project_time_entries' then
  if not exists(select 1 from projects p where p.id=new.project_id and p.org_id=new.org_id) or not exists(select 1 from employees e where e.id=new.employee_id and e.org_id=new.org_id) then raise exception 'time entry organisation mismatch' using errcode='23514'; end if;
  if new.task_id is not null and not exists(select 1 from tasks t where t.id=new.task_id and t.org_id=new.org_id and t.project_id=new.project_id) then raise exception 'time entry task must belong to the same project' using errcode='23514'; end if;
  if new.decided_by is not null and not exists(select 1 from employees e where e.id=new.decided_by and e.org_id=new.org_id) then raise exception 'time approver organisation mismatch' using errcode='23514'; end if;
 elsif tg_table_name='chat_channels' then
  if not exists(select 1 from employees e where e.id=new.created_by and e.org_id=new.org_id) then raise exception 'channel creator organisation mismatch' using errcode='23514'; end if;
  if new.project_id is not null and not exists(select 1 from projects p where p.id=new.project_id and p.org_id=new.org_id) then raise exception 'channel project organisation mismatch' using errcode='23514'; end if;
  if new.department_id is not null and not exists(select 1 from departments d where d.id=new.department_id and d.org_id=new.org_id) then raise exception 'channel department organisation mismatch' using errcode='23514'; end if;
 elsif tg_table_name='chat_channel_members' then
  if not exists(select 1 from chat_channels c join employees e on e.id=new.employee_id where c.id=new.channel_id and c.org_id=e.org_id) then raise exception 'channel member organisation mismatch' using errcode='23514'; end if;
 elsif tg_table_name='chat_messages' then
  if not exists(select 1 from chat_channels c where c.id=new.channel_id and c.org_id=new.org_id) or not exists(select 1 from employees e where e.id=new.author_id and e.org_id=new.org_id) then raise exception 'message organisation mismatch' using errcode='23514'; end if;
  if new.parent_message_id is not null and not exists(select 1 from chat_messages m where m.id=new.parent_message_id and m.channel_id=new.channel_id) then raise exception 'reply parent must belong to the same channel' using errcode='23514'; end if;
 elsif tg_table_name='chat_attachments' then
  if not exists(select 1 from chat_messages m where m.id=new.message_id and m.channel_id=new.channel_id and m.org_id=new.org_id and m.author_id=new.uploaded_by) then raise exception 'attachment message mismatch' using errcode='23514'; end if;
  if new.storage_path not like new.org_id::text||'/'||new.channel_id::text||'/'||new.uploaded_by::text||'/%' or not exists(select 1 from storage.objects o where o.bucket_id='chat-files' and o.name=new.storage_path) then raise exception 'attachment must reference the uploader private object' using errcode='23514'; end if;
 elsif tg_table_name='chat_reactions' then
  if not exists(select 1 from chat_messages m where m.id=new.message_id and m.org_id=new.org_id) or not exists(select 1 from employees e where e.id=new.employee_id and e.org_id=new.org_id) then raise exception 'reaction organisation mismatch' using errcode='23514'; end if;
 elsif tg_table_name='company_announcements' then
  if not exists(select 1 from employees e where e.id=new.created_by and e.org_id=new.org_id) then raise exception 'announcement author organisation mismatch' using errcode='23514'; end if;
  if new.department_id is not null and not exists(select 1 from departments d where d.id=new.department_id and d.org_id=new.org_id) then raise exception 'announcement department mismatch' using errcode='23514'; end if;
  if new.project_id is not null and not exists(select 1 from projects p where p.id=new.project_id and p.org_id=new.org_id) then raise exception 'announcement project mismatch' using errcode='23514'; end if;
 end if;
 return new;
end $$;
create trigger project_milestones_org_guard before insert or update on project_milestones for each row execute function operations_org_guard();
create trigger project_updates_org_guard before insert or update on project_updates for each row execute function operations_org_guard();
create trigger project_time_org_guard before insert or update on project_time_entries for each row execute function operations_org_guard();
create trigger chat_channels_org_guard before insert or update on chat_channels for each row execute function operations_org_guard();
create trigger chat_members_org_guard before insert or update on chat_channel_members for each row execute function operations_org_guard();
create trigger chat_messages_org_guard before insert or update on chat_messages for each row execute function operations_org_guard();
create trigger chat_attachments_org_guard before insert or update on chat_attachments for each row execute function operations_org_guard();
create trigger chat_reactions_org_guard before insert or update on chat_reactions for each row execute function operations_org_guard();
create trigger announcements_org_guard before insert or update on company_announcements for each row execute function operations_org_guard();

-- Keep the permission seeder current for organisations bootstrapped after migration 0011.
create or replace function seed_default_permissions(p_org uuid) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare
 m jsonb := jsonb_build_object(
  'ADMIN',jsonb_build_array('people.view_all','people.manage','attendance.view_all','attendance.approve','attendance.manage','leave.view_all','leave.approve','leave.manage','tasks.view_all','tasks.manage','tasks.review','projects.view_all','projects.manage','projects.workspace_view','projects.time_log','projects.time_approve','projects.updates','crm.view_all','crm.manage','crm.assign','clients.view_all','clients.manage','performance.view_all','performance.review','performance.configure','reports.view_org','settings.manage','roles.manage','audit.view','finance.view','finance.manage','finance.approve_manager','finance.approve_all','finance.approve','finance.pay','finance.export','communication.view','communication.send','communication.manage'),
  'HR_MANAGER',jsonb_build_array('people.view_all','people.manage','attendance.view_all','attendance.approve','attendance.manage','leave.view_all','leave.approve','leave.manage','performance.view_all','performance.review','performance.configure','payroll.view_all','payroll.manage','payroll.export','salary.manage','reports.view_org','audit.view','communication.view','communication.send','communication.manage','projects.workspace_view'),
  'OPERATIONS_MANAGER',jsonb_build_array('people.view_all','attendance.view_all','attendance.approve','leave.view_all','leave.approve','tasks.view_all','tasks.manage','tasks.review','projects.view_all','projects.manage','projects.workspace_view','projects.time_log','projects.time_approve','projects.updates','clients.view_all','performance.view_all','performance.review','reports.view_org','communication.view','communication.send','communication.manage'),
  'DEPARTMENT_MANAGER',jsonb_build_array('people.view_team','attendance.view_team','attendance.approve','leave.approve','tasks.view_team','tasks.manage','tasks.review','projects.manage','projects.workspace_view','projects.time_log','projects.time_approve','projects.updates','performance.view_team','performance.review','communication.view','communication.send'),
  'TEAM_LEAD',jsonb_build_array('people.view_team','attendance.view_team','attendance.approve','leave.approve','tasks.view_team','tasks.manage','tasks.review','projects.workspace_view','projects.time_log','projects.time_approve','projects.updates','performance.view_team','performance.review','communication.view','communication.send'),
  'SALES_EXECUTIVE',jsonb_build_array('crm.manage','clients.view_all','projects.workspace_view','projects.time_log','projects.updates','communication.view','communication.send'),
  'PROJECT_MANAGER',jsonb_build_array('tasks.view_team','tasks.manage','tasks.review','projects.view_all','projects.manage','projects.workspace_view','projects.time_log','projects.time_approve','projects.updates','clients.view_all','communication.view','communication.send'),
  'EMPLOYEE',jsonb_build_array('projects.workspace_view','projects.time_log','projects.updates','communication.view','communication.send'),
  'INTERN',jsonb_build_array('projects.workspace_view','projects.time_log','projects.updates','communication.view','communication.send')
 ); r text; p text;
begin
 for r in select jsonb_object_keys(m) loop
  for p in select jsonb_array_elements_text(m->r) loop
   insert into role_permissions(org_id,role,permission) values(p_org,r::app_role,p) on conflict do nothing;
  end loop;
 end loop;
end $$;
create or replace function project_member_org_guard() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if not exists(select 1 from projects p join employees e on e.id=new.employee_id where p.id=new.project_id and p.org_id=e.org_id) then
  raise exception 'project member must belong to the same organisation' using errcode='23514';
 end if;
 return new;
end $$;
create trigger project_members_org_guard before insert or update on project_members for each row execute function project_member_org_guard();

create or replace function notify_chat_message() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare v_name text;
begin
 select name into v_name from chat_channels where id=new.channel_id;
 insert into notifications(org_id,recipient_id,category,title,body,link,dedupe_key)
 select new.org_id,m.employee_id,'CHAT_MESSAGE','New message in '||coalesce(v_name,'team chat'),left(new.body,180),'/chat/'||new.channel_id::text,'chat:'||new.id::text||':'||m.employee_id::text
 from chat_channel_members m where m.channel_id=new.channel_id and m.employee_id<>new.author_id
 on conflict(recipient_id,dedupe_key) do nothing;
 return new;
end $$;
create trigger chat_message_notify after insert on chat_messages for each row execute function notify_chat_message();

create or replace function notify_announcement() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 insert into notifications(org_id,recipient_id,category,title,body,link,dedupe_key)
 select new.org_id,e.id,'ANNOUNCEMENT',new.title,left(new.body,180),'/announcements','announcement:'||new.id::text||':'||e.id::text
 from employees e where e.org_id=new.org_id and e.status<>'EXITED' and e.id<>new.created_by and
  (new.audience='ALL' or (new.audience='DEPARTMENT' and e.department_id=new.department_id) or (new.audience='PROJECT' and exists(select 1 from project_members pm where pm.project_id=new.project_id and pm.employee_id=e.id)))
 on conflict(recipient_id,dedupe_key) do nothing;
 perform _audit(new.org_id,'communication.announcement.published','company_announcement',new.id::text,jsonb_build_object('audience',new.audience,'pinned',new.pinned));
 return new;
end $$;
create trigger announcement_notify after insert on company_announcements for each row execute function notify_announcement();

-- Align RLS with the app's granular communication/project permissions.
drop policy chat_channels_read on chat_channels;
create policy chat_channels_read on chat_channels for select to authenticated using(org_id=current_org_id() and has_perm('communication.view') and archived_at is null and
 (created_by=current_employee_id() or channel_type='PUBLIC' or (channel_type='DEPARTMENT' and department_id=(select department_id from employees where id=current_employee_id())) or is_chat_member(id) or (channel_type='PROJECT' and has_perm('projects.manage'))));
drop policy chat_channels_create on chat_channels;
create policy chat_channels_create on chat_channels for insert to authenticated with check(org_id=current_org_id() and created_by=current_employee_id() and
 (has_perm('communication.manage') or (channel_type='GROUP' and has_perm('communication.send')) or (channel_type='PROJECT' and has_perm('projects.manage'))));
drop policy chat_members_public_join on chat_channel_members;
create policy chat_members_public_join on chat_channel_members for insert to authenticated with check(
 has_perm('communication.view') and employee_id=current_employee_id() and exists(select 1 from chat_channels c where c.id=channel_id and c.org_id=current_org_id() and
  (c.channel_type='PUBLIC' or (c.channel_type='DEPARTMENT' and c.department_id=(select e.department_id from employees e where e.id=current_employee_id())))));
drop policy chat_members_read on chat_channel_members;
create policy chat_members_read on chat_channel_members for select to authenticated using(has_perm('communication.view') and (is_chat_member(channel_id) or employee_id=current_employee_id() or has_perm('communication.manage')));
drop policy chat_members_update_self on chat_channel_members;
create policy chat_members_update_self on chat_channel_members for update to authenticated using(has_perm('communication.view') and employee_id=current_employee_id()) with check(has_perm('communication.view') and employee_id=current_employee_id());
drop policy chat_messages_read on chat_messages;
create policy chat_messages_read on chat_messages for select to authenticated using(org_id=current_org_id() and has_perm('communication.view') and is_chat_member(channel_id));
drop policy chat_messages_insert on chat_messages;
create policy chat_messages_insert on chat_messages for insert to authenticated with check(org_id=current_org_id() and has_perm('communication.send') and author_id=current_employee_id() and is_chat_member(channel_id) and deleted_at is null and edited_at is null);
drop policy chat_messages_edit_own on chat_messages;
create policy chat_messages_edit_own on chat_messages for update to authenticated using(has_perm('communication.send') and author_id=current_employee_id() and created_at>now()-interval '15 minutes' and is_chat_member(channel_id)) with check(org_id=current_org_id() and has_perm('communication.send') and author_id=current_employee_id() and created_at>now()-interval '15 minutes' and is_chat_member(channel_id));
drop policy chat_reactions_read on chat_reactions;
create policy chat_reactions_read on chat_reactions for select to authenticated using(org_id=current_org_id() and has_perm('communication.view') and exists(select 1 from chat_messages m where m.id=message_id and is_chat_member(m.channel_id)));
drop policy chat_reactions_add on chat_reactions;
create policy chat_reactions_add on chat_reactions for insert to authenticated with check(org_id=current_org_id() and has_perm('communication.send') and employee_id=current_employee_id() and exists(select 1 from chat_messages m where m.id=message_id and is_chat_member(m.channel_id)));
drop policy chat_attachments_read on chat_attachments;
create policy chat_attachments_read on chat_attachments for select to authenticated using(org_id=current_org_id() and has_perm('communication.view') and is_chat_member(channel_id));
drop policy chat_attachments_insert on chat_attachments;
create policy chat_attachments_insert on chat_attachments for insert to authenticated with check(org_id=current_org_id() and has_perm('communication.send') and uploaded_by=current_employee_id() and is_chat_member(channel_id) and exists(select 1 from chat_messages m where m.id=chat_attachments.message_id and m.channel_id=chat_attachments.channel_id and m.author_id=current_employee_id()));
drop policy announcements_read on company_announcements;
create policy announcements_read on company_announcements for select to authenticated using(org_id=current_org_id() and has_perm('communication.view') and published_at<=now() and (expires_at is null or expires_at>now()) and (audience='ALL' or (audience='DEPARTMENT' and department_id=(select department_id from employees where id=current_employee_id())) or (audience='PROJECT' and is_project_workspace_member(project_id))));
drop policy project_update_insert on project_updates;
create policy project_update_insert on project_updates for insert to authenticated with check(org_id=current_org_id() and has_perm('projects.updates') and author_id=current_employee_id() and is_project_workspace_member(project_id));
drop policy project_time_insert on project_time_entries;
create policy project_time_insert on project_time_entries for insert to authenticated with check(org_id=current_org_id() and has_perm('projects.time_log') and employee_id=current_employee_id() and status='SUBMITTED' and decided_by is null and is_project_workspace_member(project_id));

create unique index chat_project_channel_unique on chat_channels(org_id,project_id) where channel_type='PROJECT';
drop policy chat_files_read on storage.objects;
create policy chat_files_read on storage.objects for select to authenticated using(bucket_id='chat-files' and has_perm('communication.view') and split_part(name,'/',1)=current_org_id()::text and is_chat_member(split_part(name,'/',2)::uuid));
drop policy chat_files_insert on storage.objects;
create policy chat_files_insert on storage.objects for insert to authenticated with check(bucket_id='chat-files' and has_perm('communication.send') and split_part(name,'/',1)=current_org_id()::text and split_part(name,'/',3)=current_employee_id()::text and is_chat_member(split_part(name,'/',2)::uuid));

drop policy chat_reactions_remove on chat_reactions;
create policy chat_reactions_remove on chat_reactions for delete to authenticated using(employee_id=current_employee_id() and org_id=current_org_id() and has_perm('communication.send'));
drop policy chat_files_delete on storage.objects;
create policy chat_files_delete on storage.objects for delete to authenticated using(bucket_id='chat-files' and has_perm('communication.send') and split_part(name,'/',1)=current_org_id()::text and split_part(name,'/',3)=current_employee_id()::text);

create or replace function chat_message_update_guard() returns trigger language plpgsql as $$
begin
 if old.id<>new.id or old.org_id<>new.org_id or old.channel_id<>new.channel_id or old.author_id<>new.author_id or old.created_at<>new.created_at or old.parent_message_id is distinct from new.parent_message_id then raise exception 'message identity and thread cannot be changed'; end if;
 return new;
end $$;
create trigger chat_message_update_guard before update on chat_messages for each row execute function chat_message_update_guard();

-- Read receipts are the only mutable membership column. Prevent self-promotion and
-- prevent a creator from changing a private group into a public channel via direct UPDATE.
revoke update on chat_channel_members from authenticated;
grant update(last_read_at) on chat_channel_members to authenticated;
revoke update on chat_channels from authenticated;
drop policy chat_members_public_join on chat_channel_members;
create policy chat_members_public_join on chat_channel_members for insert to authenticated with check(
 has_perm('communication.view') and employee_id=current_employee_id() and member_role='MEMBER' and exists(select 1 from chat_channels c where c.id=channel_id and c.org_id=current_org_id() and
  (c.channel_type='PUBLIC' or (c.channel_type='DEPARTMENT' and c.department_id=(select e.department_id from employees e where e.id=current_employee_id())))));

create or replace function chat_message_update_guard() returns trigger language plpgsql as $$
begin
 if old.id<>new.id or old.org_id<>new.org_id or old.channel_id<>new.channel_id or old.author_id<>new.author_id or old.created_at<>new.created_at or old.parent_message_id is distinct from new.parent_message_id then raise exception 'message identity and thread cannot be changed'; end if;
 if old.body is distinct from new.body then new.edited_at:=now(); end if;
 return new;
end $$;
drop policy project_time_read on project_time_entries;
create policy project_time_read on project_time_entries for select to authenticated using(org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('projects.view_all') or has_perm('projects.manage') or has_perm('projects.time_approve') or is_project_workspace_member(project_id)));
create or replace function project_org_guard() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if new.manager_id is not null and not exists(select 1 from employees e where e.id=new.manager_id and e.org_id=new.org_id) then raise exception 'project manager must belong to the organisation' using errcode='23514'; end if;
 if new.client_id is not null and not exists(select 1 from clients c where c.id=new.client_id and c.org_id=new.org_id) then raise exception 'project client must belong to the organisation' using errcode='23514'; end if;
 return new;
end $$;
create trigger projects_org_guard before insert or update on projects for each row execute function project_org_guard();

-- >>> 0012_chat_security_access_controls.sql
-- Block 06: hardened communication controls, moderation workflow and permission auditing.
-- All administrative mutations are permission-checked in PostgreSQL; client UI is not trusted.

-- New granular permissions. Existing role defaults are deliberately conservative.
insert into role_permissions(org_id,role,permission)
select o.id,r.role,'communication.moderate' from organizations o
cross join (values ('SUPER_ADMIN'::app_role),('ADMIN'::app_role),('HR_MANAGER'::app_role)) r(role)
on conflict do nothing;
insert into role_permissions(org_id,role,permission)
select o.id,r.role,'communication.channel_manage' from organizations o
cross join (values ('SUPER_ADMIN'::app_role),('ADMIN'::app_role),('HR_MANAGER'::app_role),('OPERATIONS_MANAGER'::app_role)) r(role)
on conflict do nothing;

-- Reports are visible only to designated moderators. Reporters can see their own reports.
create table chat_message_reports (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 channel_id uuid not null references chat_channels(id) on delete cascade,
 message_id uuid not null references chat_messages(id) on delete cascade,
 reporter_id uuid not null references employees(id) on delete cascade,
 reason text not null check(reason in ('HARASSMENT','SPAM','CONFIDENTIAL_DATA','INAPPROPRIATE','OTHER')),
 details text check(details is null or length(details)<=2000),
 status text not null default 'OPEN' check(status in ('OPEN','REVIEWING','DISMISSED','ACTIONED')),
 reviewed_by uuid references employees(id), reviewed_at timestamptz, resolution text,
 created_at timestamptz not null default now(),
 unique(message_id,reporter_id),
 check ((status in ('OPEN','REVIEWING') and reviewed_by is null and reviewed_at is null) or (status in ('DISMISSED','ACTIONED') and reviewed_by is not null and reviewed_at is not null))
);
create index chat_reports_queue_idx on chat_message_reports(org_id,status,created_at desc);
alter table chat_message_reports enable row level security;
create policy chat_reports_insert on chat_message_reports for insert to authenticated with check(
 org_id=current_org_id() and reporter_id=current_employee_id() and has_perm('communication.view') and
 exists(select 1 from chat_messages m where m.id=chat_message_reports.message_id and m.channel_id=chat_message_reports.channel_id and m.org_id=current_org_id() and m.author_id<>current_employee_id()) and is_chat_member(channel_id));
create policy chat_reports_read on chat_message_reports for select to authenticated using(
 org_id=current_org_id() and (reporter_id=current_employee_id() or has_perm('communication.moderate')));

create table chat_moderation_events (
 id bigint generated always as identity primary key, org_id uuid not null references organizations(id) on delete cascade,
 actor_id uuid references employees(id) on delete set null, action text not null,
 channel_id uuid references chat_channels(id) on delete set null, message_id uuid references chat_messages(id) on delete set null,
 target_employee_id uuid references employees(id) on delete set null, details jsonb not null default '{}', created_at timestamptz not null default now()
);
create index chat_moderation_events_org_idx on chat_moderation_events(org_id,created_at desc);
alter table chat_moderation_events enable row level security;
create policy chat_moderation_events_read on chat_moderation_events for select to authenticated using(org_id=current_org_id() and has_perm('communication.moderate'));

-- Membership changes are RPC-only; clients cannot self-promote or add arbitrary people with table writes.
revoke insert,delete,update on chat_channel_members from authenticated;
grant update(last_read_at) on chat_channel_members to authenticated;
drop policy if exists chat_members_add on chat_channel_members;
drop policy if exists chat_members_public_join on chat_channel_members;
drop policy if exists chat_members_update_self on chat_channel_members;
create policy chat_members_public_join on chat_channel_members for insert to authenticated with check(
 has_perm('communication.view') and employee_id=current_employee_id() and member_role='MEMBER' and exists(
  select 1 from chat_channels c where c.id=channel_id and c.org_id=current_org_id() and c.archived_at is null and
  (c.channel_type='PUBLIC' or (c.channel_type='DEPARTMENT' and c.department_id=(select e.department_id from employees e where e.id=current_employee_id())))));
drop policy if exists chat_members_read on chat_channel_members;
create policy chat_members_read on chat_channel_members for select to authenticated using(
 exists(select 1 from chat_channels c where c.id=channel_id and c.org_id=current_org_id()) and
 (has_perm('communication.view') or has_perm('communication.moderate')) and (employee_id=current_employee_id() or is_chat_member(channel_id) or has_perm('communication.channel_manage')));
create policy chat_members_read_receipt_update on chat_channel_members for update to authenticated
 using(has_perm('communication.view') and employee_id=current_employee_id() and is_chat_member(channel_id))
 with check(has_perm('communication.view') and employee_id=current_employee_id() and is_chat_member(channel_id));

create or replace function manage_chat_member(p_channel uuid,p_employee uuid,p_action text,p_role text default 'MEMBER') returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare v chat_channels; v_actor_role text; v_target_role text;
begin
 if p_action not in ('ADD','REMOVE','ROLE','LEAVE') or p_role not in ('OWNER','MODERATOR','MEMBER') or (p_action='ROLE' and p_role='OWNER') then raise exception 'invalid membership operation' using errcode='22023'; end if;
 select * into v from chat_channels where id=p_channel and org_id=current_org_id() and archived_at is null for update;
 if v.id is null then raise exception 'channel unavailable' using errcode='42501'; end if;
 if p_action='LEAVE' then
  if p_employee<>current_employee_id() or v.channel_type='DIRECT' then raise exception 'only self-leave is allowed; direct-message membership is immutable' using errcode='42501'; end if;
 elsif not (has_perm('communication.channel_manage') or (v.channel_type='PROJECT' and has_perm('projects.manage') and is_project_workspace_member(v.project_id)) or v.created_by=current_employee_id() or exists(select 1 from chat_channel_members m where m.channel_id=p_channel and m.employee_id=current_employee_id() and m.member_role in ('OWNER','MODERATOR'))) then
  raise exception 'channel owner or channel management permission required' using errcode='42501'; end if;
 if not exists(select 1 from employees e where e.id=p_employee and e.org_id=current_org_id() and e.status<>'EXITED') then raise exception 'employee is not active in this organisation' using errcode='23503'; end if;
 if p_action in ('ADD','ROLE') and v.channel_type='DEPARTMENT' and p_employee<>v.created_by and not exists(select 1 from employees e where e.id=p_employee and e.department_id=v.department_id) then raise exception 'department channels can include only department members' using errcode='42501'; end if;
 if p_action in ('ADD','ROLE') and v.channel_type='PROJECT' and not exists(select 1 from projects p where p.id=v.project_id and p.org_id=current_org_id() and (p.manager_id=p_employee or exists(select 1 from project_members pm where pm.project_id=p.id and pm.employee_id=p_employee))) then raise exception 'project channels can include only project roster members' using errcode='42501'; end if;
 if v.channel_type='DIRECT' then raise exception 'direct-message membership is immutable' using errcode='42501'; end if;
 if p_role='OWNER' and (p_action<>'ADD' or p_employee<>v.created_by) then raise exception 'only the channel creator may hold owner role' using errcode='42501'; end if;
 if p_employee=current_employee_id() and p_action='ROLE' then raise exception 'cannot change your own membership role' using errcode='42501'; end if;
 select member_role into v_target_role from chat_channel_members where channel_id=p_channel and employee_id=p_employee;
 if p_action='ADD' then
  insert into chat_channel_members(channel_id,employee_id,member_role) values(p_channel,p_employee,p_role) on conflict(channel_id,employee_id) do nothing;
 elsif p_action in ('REMOVE','LEAVE') then
  if v_target_role='OWNER' then raise exception 'channel owner cannot be removed; archive the channel instead' using errcode='42501'; end if;
  delete from chat_channel_members where channel_id=p_channel and employee_id=p_employee;
 elsif p_action='ROLE' then
  if v_target_role is null or v_target_role='OWNER' then raise exception 'membership unavailable or owner role is immutable' using errcode='42501'; end if;
  update chat_channel_members set member_role=p_role where channel_id=p_channel and employee_id=p_employee;
 end if;
 insert into chat_moderation_events(org_id,actor_id,action,channel_id,target_employee_id,details)
 values(current_org_id(),current_employee_id(),'MEMBER_'||p_action,p_channel,p_employee,jsonb_build_object('role',p_role));
end $$;
revoke all on function manage_chat_member(uuid,uuid,text,text) from public,anon;
grant execute on function manage_chat_member(uuid,uuid,text,text) to authenticated;

create or replace function moderate_chat_message(p_message uuid,p_action text,p_reason text default null) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare v chat_messages;
begin
 if not has_perm('communication.moderate') then raise exception 'communication moderation permission required' using errcode='42501'; end if;
 if p_action not in ('HIDE','RESTORE') then raise exception 'invalid moderation action' using errcode='22023'; end if;
 select * into v from chat_messages where id=p_message and org_id=current_org_id() for update;
 if v.id is null then raise exception 'message unavailable' using errcode='42501'; end if;
 if p_action='HIDE' then update chat_messages set deleted_at=coalesce(deleted_at,now()) where id=p_message;
 else update chat_messages set deleted_at=null where id=p_message; end if;
 insert into chat_moderation_events(org_id,actor_id,action,channel_id,message_id,details)
 values(current_org_id(),current_employee_id(),'MESSAGE_'||p_action,v.channel_id,p_message,jsonb_build_object('reason',left(coalesce(p_reason,''),1000)));
 update chat_message_reports set status='ACTIONED',reviewed_by=current_employee_id(),reviewed_at=now(),resolution=left(coalesce(p_reason,'Message moderated'),2000)
 where message_id=p_message and status in ('OPEN','REVIEWING') and p_action='HIDE';
end $$;
revoke all on function moderate_chat_message(uuid,text,text) from public,anon;
grant execute on function moderate_chat_message(uuid,text,text) to authenticated;

create or replace function review_chat_report(p_report uuid,p_status text,p_resolution text default null) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare v chat_message_reports;
begin
 if not has_perm('communication.moderate') then raise exception 'communication moderation permission required' using errcode='42501'; end if;
 if p_status not in ('REVIEWING','DISMISSED') then raise exception 'invalid report status' using errcode='22023'; end if;
 select * into v from chat_message_reports where id=p_report and org_id=current_org_id() for update;
 if v.id is null or v.status in ('ACTIONED','DISMISSED') then raise exception 'report unavailable or already resolved'; end if;
 update chat_message_reports set status=p_status,reviewed_by=case when p_status='DISMISSED' then current_employee_id() else null end,
  reviewed_at=case when p_status='DISMISSED' then now() else null end,resolution=left(coalesce(p_resolution,''),2000) where id=p_report;
 insert into chat_moderation_events(org_id,actor_id,action,channel_id,message_id,details)
 values(current_org_id(),current_employee_id(),'REPORT_'||p_status,v.channel_id,v.message_id,jsonb_build_object('report_id',p_report,'resolution',left(coalesce(p_resolution,''),1000)));
end $$;
revoke all on function review_chat_report(uuid,text,text) from public,anon;
grant execute on function review_chat_report(uuid,text,text) to authenticated;

-- Channel archive is a controlled action and does not permit changing channel type/org identity.
create or replace function archive_chat_channel(p_channel uuid) returns void
language plpgsql security definer set search_path=public,pg_temp as $$
declare v chat_channels;
begin
 select * into v from chat_channels where id=p_channel and org_id=current_org_id() for update;
 if v.id is null then raise exception 'channel unavailable'; end if;
 if not (has_perm('communication.channel_manage') or (v.channel_type='PROJECT' and has_perm('projects.manage') and is_project_workspace_member(v.project_id)) or v.created_by=current_employee_id() or exists(select 1 from chat_channel_members m where m.channel_id=p_channel and m.employee_id=current_employee_id() and m.member_role='OWNER')) then
  raise exception 'channel owner or channel management permission required' using errcode='42501'; end if;
 update chat_channels set archived_at=coalesce(archived_at,now()) where id=p_channel;
 insert into chat_moderation_events(org_id,actor_id,action,channel_id) values(current_org_id(),current_employee_id(),'CHANNEL_ARCHIVED',p_channel);
end $$;
revoke all on function archive_chat_channel(uuid) from public,anon;
grant execute on function archive_chat_channel(uuid) to authenticated;

-- Prevent direct table writes from bypassing message moderation and report workflow.
drop policy if exists chat_messages_edit_own on chat_messages;
create policy chat_messages_edit_own on chat_messages for update to authenticated using(
 org_id=current_org_id() and has_perm('communication.send') and author_id=current_employee_id() and created_at>now()-interval '15 minutes' and is_chat_member(channel_id))
 with check(org_id=current_org_id() and has_perm('communication.send') and author_id=current_employee_id() and created_at>now()-interval '15 minutes' and is_chat_member(channel_id));

-- Ensure the app's permission catalogue and database seed stay aligned.

-- Explicit grants: RLS still limits self-join/report reads to the policies above.
grant insert on chat_channel_members to authenticated;
grant select,insert on chat_message_reports to authenticated;
grant select on chat_moderation_events to authenticated;

create or replace function chat_report_org_guard() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if not exists(select 1 from chat_channels c join chat_messages m on m.channel_id=c.id
   join employees e on e.id=new.reporter_id where c.id=new.channel_id and m.id=new.message_id and
   c.org_id=new.org_id and m.org_id=new.org_id and e.org_id=new.org_id and m.author_id<>new.reporter_id) then
  raise exception 'report entities must belong to the same organisation and cannot target self' using errcode='23514';
 end if;
 return new;
end $$;
create trigger chat_report_org_guard before insert or update on chat_message_reports for each row execute function chat_report_org_guard();

-- Organisations created after this migration receive the new communication controls too.
create or replace function seed_chat_permissions(p_org uuid) returns void
language sql security definer set search_path=public,pg_temp as $$
 insert into role_permissions(org_id,role,permission)
 select p_org,r.role,p.permission from
 (values ('ADMIN'::app_role),('HR_MANAGER'::app_role),('OPERATIONS_MANAGER'::app_role)) r(role)
 cross join (values ('communication.channel_manage'),('communication.moderate')) p(permission)
 on conflict do nothing;
$$;
revoke all on function seed_chat_permissions(uuid) from public,anon,authenticated;
create or replace function organizations_seed_chat_permissions() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin perform seed_chat_permissions(new.id); return new; end $$;
create trigger organizations_seed_chat_permissions after insert on organizations for each row execute function organizations_seed_chat_permissions();

-- Moderation and channel administration are security-sensitive grants: Super Admin
-- may delegate them, but lower-level role managers cannot pass them on.
create or replace function is_sensitive_permission(p text) returns boolean language sql immutable as $$
 select p like 'payroll.%' or p like 'salary.%' or p like 'finance.%'
   or p in ('roles.manage','audit.view','settings.manage','communication.moderate','communication.channel_manage')
$$;

-- Moderators can inspect reported/private conversations without joining them; they remain read-only.
drop policy if exists chat_channels_read on chat_channels;
create policy chat_channels_read on chat_channels for select to authenticated using(
 org_id=current_org_id() and (has_perm('communication.view') or has_perm('communication.moderate')) and archived_at is null and
 (created_by=current_employee_id() or channel_type='PUBLIC' or
  (channel_type='DEPARTMENT' and department_id=(select department_id from employees where id=current_employee_id())) or
  is_chat_member(id) or has_perm('communication.channel_manage') or (has_perm('communication.moderate') and exists(select 1 from chat_message_reports r where r.channel_id=chat_channels.id and r.org_id=current_org_id() and r.status in ('OPEN','REVIEWING','ACTIONED')))));
drop policy if exists chat_messages_read on chat_messages;
create policy chat_messages_read on chat_messages for select to authenticated using(
 org_id=current_org_id() and (has_perm('communication.view') or has_perm('communication.moderate')) and (is_chat_member(channel_id) or (has_perm('communication.moderate') and exists(select 1 from chat_message_reports r where r.channel_id=chat_messages.channel_id and r.org_id=current_org_id() and r.status in ('OPEN','REVIEWING','ACTIONED')))));
drop policy if exists chat_attachments_read on chat_attachments;
create policy chat_attachments_read on chat_attachments for select to authenticated using(
 org_id=current_org_id() and (has_perm('communication.view') or has_perm('communication.moderate')) and (is_chat_member(channel_id) or (has_perm('communication.moderate') and exists(select 1 from chat_message_reports r where r.channel_id=chat_attachments.channel_id and r.org_id=current_org_id() and r.status in ('OPEN','REVIEWING','ACTIONED')))));
drop policy if exists chat_files_read on storage.objects;
create policy chat_files_read on storage.objects for select to authenticated using(
 bucket_id='chat-files' and (has_perm('communication.view') or has_perm('communication.moderate')) and split_part(name,'/',1)=current_org_id()::text and
 (is_chat_member(split_part(name,'/',2)::uuid) or (has_perm('communication.moderate') and exists(select 1 from chat_attachments a join chat_message_reports r on r.message_id=a.message_id where a.storage_path=name and r.org_id=current_org_id() and r.status in ('OPEN','REVIEWING','ACTIONED')))));
-- Moderator read access to member roster is org-scoped and does not grant mutation rights.
drop policy if exists chat_members_read on chat_channel_members;
create policy chat_members_read on chat_channel_members for select to authenticated using(
 exists(select 1 from chat_channels c where c.id=channel_id and c.org_id=current_org_id()) and
 (has_perm('communication.view') or has_perm('communication.moderate')) and (employee_id=current_employee_id() or is_chat_member(channel_id) or has_perm('communication.channel_manage') or (has_perm('communication.moderate') and exists(select 1 from chat_message_reports r where r.channel_id=chat_channel_members.channel_id and r.org_id=current_org_id() and r.status in ('OPEN','REVIEWING','ACTIONED')))));

-- >>> 0013_executive_reporting.sql
-- Block 07: Executive reporting access. Financial details remain separately gated by finance.view.
insert into role_permissions(org_id, role, permission)
select o.id, r.role, 'executive.view'
from organizations o
cross join (values ('ADMIN'::app_role), ('OPERATIONS_MANAGER'::app_role)) r(role)
on conflict do nothing;

create or replace function seed_executive_permissions(p_org uuid)
returns void language sql security definer set search_path=public,pg_temp as $$
  insert into role_permissions(org_id, role, permission)
  select p_org, r.role, 'executive.view'
  from (values ('ADMIN'::app_role), ('OPERATIONS_MANAGER'::app_role)) r(role)
  on conflict do nothing;
$$;
revoke all on function seed_executive_permissions(uuid) from public,anon,authenticated;

create or replace function organizations_seed_executive_permissions()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
  perform seed_executive_permissions(new.id);
  return new;
end $$;
create trigger organizations_seed_executive_permissions
  after insert on organizations for each row execute function organizations_seed_executive_permissions();

-- Indexes support date-bounded executive reports without introducing denormalized financial copies.
create index if not exists invoices_org_status_issue_idx on client_invoices(org_id, status, issue_date);
create index if not exists invoice_payments_org_paid_idx on invoice_payments(org_id, paid_on);
create index if not exists finance_expenses_org_paid_idx on finance_expenses(org_id, paid_on) where status='PAID';
create index if not exists tasks_org_created_status_idx on tasks(org_id, created_at, status);
create index if not exists projects_org_deadline_status_idx on projects(org_id, deadline, status);

-- Reporting permission is not an implicit grant to payroll, finance, employee PII, or audit data.

-- >>> 0014_workforce_collaboration_calendar.sql
-- Block 08: workforce operations — teams, schedules, time allocation, quality, meetings and calendar.
-- Attendance punches remain authoritative in attendance_events via record_attendance().

create table org_teams (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  department_id uuid references departments(id) on delete set null, name text not null check(length(name) between 2 and 100),
  description text, lead_employee_id uuid references employees(id) on delete set null,
  is_active boolean not null default true, created_by uuid references employees(id), created_at timestamptz not null default now(),
  unique(org_id, name), unique(id, org_id)
);
create table org_team_members (
  org_id uuid not null references organizations(id) on delete cascade,
  team_id uuid not null, employee_id uuid not null references employees(id) on delete cascade,
  member_role text not null default 'MEMBER' check(member_role in ('LEAD','MANAGER','MEMBER')),
  joined_at timestamptz not null default now(), primary key(team_id, employee_id),
  foreign key(team_id, org_id) references org_teams(id, org_id) on delete cascade
);
create index org_team_members_employee_idx on org_team_members(org_id, employee_id);

create table work_groups (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  name text not null check(length(name) between 2 and 100), description text,
  group_type text not null default 'WORKING' check(group_type in ('WORKING','PROJECT','SOCIAL','COMMITTEE')),
  is_private boolean not null default false, owner_id uuid not null references employees(id),
  created_at timestamptz not null default now(), unique(org_id, name), unique(id, org_id)
);
create table work_group_members (
  org_id uuid not null references organizations(id) on delete cascade, group_id uuid not null,
  employee_id uuid not null references employees(id) on delete cascade,
  member_role text not null default 'MEMBER' check(member_role in ('OWNER','MODERATOR','MEMBER')),
  joined_at timestamptz not null default now(), primary key(group_id, employee_id),
  foreign key(group_id, org_id) references work_groups(id, org_id) on delete cascade
);

create table schedule_assignments (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade, shift_id uuid not null references shifts(id) on delete restrict,
  effective_from date not null, effective_to date, assigned_by uuid references employees(id), created_at timestamptz not null default now(),
  check(effective_to is null or effective_to >= effective_from)
);
create index schedule_assignments_employee_date_idx on schedule_assignments(employee_id, effective_from, effective_to);

create table task_time_entries (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  task_id uuid references tasks(id) on delete set null, project_id uuid references projects(id) on delete set null,
  work_date date not null, started_at timestamptz, ended_at timestamptz,
  minutes integer not null check(minutes between 1 and 1440), description text not null check(length(description) between 3 and 1000),
  billable boolean not null default false, status request_status not null default 'PENDING',
  approved_by uuid references employees(id), approved_at timestamptz, created_at timestamptz not null default now(),
  check(task_id is not null), check(ended_at is null or started_at is null or ended_at > started_at),
  check((status = 'APPROVED' and approved_by is not null and approved_at is not null) or status <> 'APPROVED')
);
create index task_time_entries_employee_date_idx on task_time_entries(org_id, employee_id, work_date desc);
create index task_time_entries_status_idx on task_time_entries(org_id, status, work_date);

create table quality_checklists (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  name text not null check(length(name) between 2 and 120), description text,
  criteria jsonb not null default '[]'::jsonb check(jsonb_typeof(criteria)='array'),
  is_active boolean not null default true, created_by uuid references employees(id), created_at timestamptz not null default now(), unique(org_id, name)
);
create table quality_assessments (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  task_id uuid references tasks(id) on delete set null, project_id uuid references projects(id) on delete set null,
  employee_id uuid not null references employees(id) on delete cascade, reviewer_id uuid not null references employees(id),
  checklist_id uuid references quality_checklists(id) on delete set null,
  score numeric(5,2) not null check(score between 0 and 100), outcome text not null check(outcome in ('PASS','REWORK','FAIL')),
  findings text, evidence jsonb not null default '[]'::jsonb check(jsonb_typeof(evidence)='array'), assessed_at timestamptz not null default now(),
  check(task_id is not null or project_id is not null), check(employee_id <> reviewer_id)
);
create index quality_assessments_employee_idx on quality_assessments(org_id, employee_id, assessed_at desc);

create table calendar_events (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  title text not null check(length(title) between 2 and 200), description text,
  event_type text not null default 'MEETING' check(event_type in ('MEETING','FOCUS','DEADLINE','LEAVE','HOLIDAY','TRAINING','OTHER')),
  visibility text not null default 'INVITEES' check(visibility in ('ORG','DEPARTMENT','TEAM','INVITEES','PRIVATE')),
  starts_at timestamptz not null, ends_at timestamptz not null, all_day boolean not null default false,
  location text, meeting_url text, department_id uuid references departments(id) on delete cascade,
  team_id uuid references org_teams(id) on delete cascade, project_id uuid references projects(id) on delete set null,
  organizer_id uuid not null references employees(id), recurrence_rule text,
  status text not null default 'SCHEDULED' check(status in ('SCHEDULED','CANCELLED','COMPLETED')),
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  check(ends_at > starts_at), check(meeting_url is null or meeting_url ~ '^https?://'),
  check((visibility='DEPARTMENT')=(department_id is not null)), check((visibility='TEAM')=(team_id is not null))
);
create index calendar_events_org_start_idx on calendar_events(org_id, starts_at) where status <> 'CANCELLED';
create table calendar_attendees (
  event_id uuid not null references calendar_events(id) on delete cascade,
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  response text not null default 'NEEDS_ACTION' check(response in ('NEEDS_ACTION','ACCEPTED','DECLINED','TENTATIVE')),
  responded_at timestamptz, primary key(event_id, employee_id)
);
create index calendar_attendees_employee_idx on calendar_attendees(org_id, employee_id, event_id);

create table meeting_notes (
  id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
  event_id uuid not null unique references calendar_events(id) on delete cascade,
  agenda text, minutes text, decisions jsonb not null default '[]'::jsonb check(jsonb_typeof(decisions)='array'),
  action_items jsonb not null default '[]'::jsonb check(jsonb_typeof(action_items)='array'),
  updated_by uuid references employees(id), updated_at timestamptz not null default now()
);

-- Scope helpers. Team membership grants team visibility, never cross-organisation access.
create or replace function can_view_team(p_team uuid) returns boolean language sql stable security definer set search_path=public,pg_temp as $$
 select exists(select 1 from org_teams t where t.id=p_team and t.org_id=current_org_id() and
   (has_perm('teams.view_all') or exists(select 1 from org_team_members m where m.team_id=t.id and m.employee_id=current_employee_id()) or t.lead_employee_id=current_employee_id()))
$$;
create or replace function can_manage_team(p_team uuid) returns boolean language sql stable security definer set search_path=public,pg_temp as $$
 select exists(select 1 from org_teams t where t.id=p_team and t.org_id=current_org_id() and
   (has_perm('teams.manage') or (has_perm('teams.manage_team') and (t.lead_employee_id=current_employee_id() or exists(select 1 from org_team_members m where m.team_id=t.id and m.employee_id=current_employee_id() and m.member_role in ('LEAD','MANAGER'))))))
$$;

-- Team and group tables.
alter table org_teams enable row level security; alter table org_team_members enable row level security;
alter table work_groups enable row level security; alter table work_group_members enable row level security;
alter table schedule_assignments enable row level security; alter table task_time_entries enable row level security;
alter table quality_checklists enable row level security; alter table quality_assessments enable row level security;
alter table calendar_events enable row level security; alter table calendar_attendees enable row level security; alter table meeting_notes enable row level security;

create policy teams_read on org_teams for select to authenticated using(org_id=current_org_id() and (has_perm('teams.view_all') or lead_employee_id=current_employee_id() or can_manage_team(id) or exists(select 1 from org_team_members m where m.team_id=id and m.employee_id=current_employee_id())));
create policy teams_insert on org_teams for insert to authenticated with check(org_id=current_org_id() and has_perm('teams.manage'));
create policy teams_update on org_teams for update to authenticated using(org_id=current_org_id() and (has_perm('teams.manage') or can_manage_team(id))) with check(org_id=current_org_id() and (has_perm('teams.manage') or can_manage_team(id)));
create policy team_members_read on org_team_members for select to authenticated using(org_id=current_org_id() and (has_perm('teams.view_all') or employee_id=current_employee_id() or can_view_team(team_id) or can_manage_team(team_id)));
create policy team_members_manage on org_team_members for all to authenticated using(org_id=current_org_id() and can_manage_team(team_id)) with check(org_id=current_org_id() and can_manage_team(team_id));

create policy groups_read on work_groups for select to authenticated using(org_id=current_org_id() and (not is_private or owner_id=current_employee_id() or exists(select 1 from work_group_members m where m.group_id=id and m.employee_id=current_employee_id()) or has_perm('teams.view_all')));
create policy groups_insert on work_groups for insert to authenticated with check(org_id=current_org_id() and owner_id=current_employee_id() and has_perm('teams.create_group'));
create policy groups_update on work_groups for update to authenticated using(org_id=current_org_id() and (owner_id=current_employee_id() or has_perm('teams.manage'))) with check(org_id=current_org_id() and (owner_id=current_employee_id() or has_perm('teams.manage')));
create policy group_members_read on work_group_members for select to authenticated using(org_id=current_org_id() and (employee_id=current_employee_id() or exists(select 1 from work_groups g where g.id=group_id and (not g.is_private or g.owner_id=current_employee_id() or has_perm('teams.view_all'))) or has_perm('teams.view_all')));
create policy group_members_manage on work_group_members for all to authenticated using(org_id=current_org_id() and (has_perm('teams.manage') or exists(select 1 from work_groups g where g.id=group_id and g.owner_id=current_employee_id()))) with check(org_id=current_org_id() and (has_perm('teams.manage') or exists(select 1 from work_groups g where g.id=group_id and g.owner_id=current_employee_id())));

create policy schedule_read on schedule_assignments for select to authenticated using(org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('attendance.view_all') or (has_perm('attendance.view_team') and is_in_my_team(employee_id))));
create policy schedule_manage on schedule_assignments for all to authenticated using(org_id=current_org_id() and has_perm('attendance.manage')) with check(org_id=current_org_id() and has_perm('attendance.manage'));

create policy time_entries_read on task_time_entries for select to authenticated using(org_id=current_org_id() and (employee_id=current_employee_id() or has_perm('time.view_all') or (has_perm('time.view_team') and is_in_my_team(employee_id))));
create policy time_entries_insert on task_time_entries for insert to authenticated with check(org_id=current_org_id() and employee_id=current_employee_id() and status='PENDING' and approved_by is null and exists(select 1 from tasks t where t.id=task_id and t.assignee_id=current_employee_id()));
create policy time_entries_update on task_time_entries for update to authenticated using(org_id=current_org_id() and employee_id=current_employee_id() and status='PENDING') with check(org_id=current_org_id() and employee_id=current_employee_id() and status='PENDING' and approved_by is null and exists(select 1 from tasks t where t.id=task_id and t.assignee_id=current_employee_id()));

create policy quality_checklists_read on quality_checklists for select to authenticated using(org_id=current_org_id() and (has_perm('tasks.review') or is_active));
create policy quality_checklists_manage on quality_checklists for all to authenticated using(org_id=current_org_id() and has_perm('quality.manage')) with check(org_id=current_org_id() and has_perm('quality.manage'));
create policy quality_assessments_read on quality_assessments for select to authenticated using(org_id=current_org_id() and (employee_id=current_employee_id() or reviewer_id=current_employee_id() or has_perm('quality.view_all') or (has_perm('quality.view_team') and is_in_my_team(employee_id))));
create policy quality_assessments_insert on quality_assessments for insert to authenticated with check(org_id=current_org_id() and reviewer_id=current_employee_id() and employee_id<>current_employee_id() and has_perm('quality.review'));

create policy calendar_read on calendar_events for select to authenticated using(org_id=current_org_id() and (visibility='ORG' or organizer_id=current_employee_id() or exists(select 1 from calendar_attendees a where a.event_id=id and a.employee_id=current_employee_id()) or (visibility='DEPARTMENT' and department_id=(select department_id from employees where id=current_employee_id())) or (visibility='TEAM' and team_id is not null and can_view_team(team_id)) or (visibility='PRIVATE' and organizer_id=current_employee_id())));
create policy calendar_insert on calendar_events for insert to authenticated with check(org_id=current_org_id() and organizer_id=current_employee_id() and has_perm('calendar.create'));
create policy calendar_update on calendar_events for update to authenticated using(org_id=current_org_id() and (organizer_id=current_employee_id() or has_perm('calendar.manage'))) with check(org_id=current_org_id() and (organizer_id=current_employee_id() or has_perm('calendar.manage')));
create policy attendees_read on calendar_attendees for select to authenticated using(org_id=current_org_id() and (employee_id=current_employee_id() or exists(select 1 from calendar_events e where e.id=event_id and (e.organizer_id=current_employee_id() or e.visibility='ORG' or has_perm('calendar.manage')))));
create policy attendees_insert on calendar_attendees for insert to authenticated with check(org_id=current_org_id() and exists(select 1 from calendar_events e where e.id=event_id and e.org_id=current_org_id() and (e.organizer_id=current_employee_id() or has_perm('calendar.manage'))));
create policy attendees_update_self on calendar_attendees for update to authenticated using(org_id=current_org_id() and employee_id=current_employee_id()) with check(org_id=current_org_id() and employee_id=current_employee_id());
create policy meeting_notes_read on meeting_notes for select to authenticated using(org_id=current_org_id() and exists(select 1 from calendar_events e where e.id=event_id and (e.organizer_id=current_employee_id() or exists(select 1 from calendar_attendees a where a.event_id=e.id and a.employee_id=current_employee_id()) or has_perm('calendar.manage'))));
create policy meeting_notes_write on meeting_notes for all to authenticated using(org_id=current_org_id() and (has_perm('calendar.manage') or exists(select 1 from calendar_events e where e.id=event_id and e.organizer_id=current_employee_id()))) with check(org_id=current_org_id() and (has_perm('calendar.manage') or exists(select 1 from calendar_events e where e.id=event_id and e.organizer_id=current_employee_id())));

-- Approval RPC prevents self-approval and prevents changing approved/rejected records.
create or replace function decide_task_time_entry(p_id uuid,p_approve boolean) returns task_time_entries
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_row task_time_entries; v_me uuid:=current_employee_id();
begin
 select * into v_row from task_time_entries where id=p_id and org_id=current_org_id() for update;
 if v_row.id is null then raise exception 'time entry not found' using errcode='P0002'; end if;
 if v_row.status<>'PENDING' then raise exception 'time entry already decided' using errcode='P0001'; end if;
 if v_row.employee_id=v_me then raise exception 'cannot approve your own time' using errcode='42501'; end if;
 if not (has_perm('time.approve_all') or (has_perm('time.approve_team') and is_in_my_team(v_row.employee_id))) then raise exception 'not authorized' using errcode='42501'; end if;
 update task_time_entries set status=case when p_approve then 'APPROVED'::request_status else 'REJECTED'::request_status end,
  approved_by=case when p_approve then v_me else null end, approved_at=case when p_approve then now() else null end
 where id=p_id returning * into v_row;
 perform _audit(v_row.org_id,case when p_approve then 'time.approved' else 'time.rejected' end,'task_time_entry',v_row.id::text,jsonb_build_object('employee_id',v_row.employee_id,'minutes',v_row.minutes));
 return v_row;
end $$;
revoke all on function decide_task_time_entry(uuid,boolean) from public,anon;
grant execute on function decide_task_time_entry(uuid,boolean) to authenticated;

-- Permission grants for default roles and future organisations.
insert into role_permissions(org_id,role,permission)
select o.id,r.role,p.permission from organizations o
cross join (values ('SUPER_ADMIN'::app_role),('ADMIN'::app_role),('OPERATIONS_MANAGER'::app_role),('DEPARTMENT_MANAGER'::app_role),('TEAM_LEAD'::app_role)) r(role)
cross join (values ('teams.view_all'),('time.view_all'),('time.view_team'),('time.approve_all'),('time.approve_team'),('quality.view_all'),('quality.view_team'),('quality.review'),('calendar.manage')) p(permission)
where (r.role in ('SUPER_ADMIN','ADMIN','OPERATIONS_MANAGER') or p.permission in ('time.view_team','time.approve_team','quality.view_team','quality.review'))
on conflict do nothing;
insert into role_permissions(org_id,role,permission)
select o.id,r.role,p.permission from organizations o
cross join (values ('SUPER_ADMIN'::app_role),('ADMIN'::app_role),('OPERATIONS_MANAGER'::app_role),('DEPARTMENT_MANAGER'::app_role),('TEAM_LEAD'::app_role)) r(role)
cross join (values ('teams.manage'),('teams.manage_team'),('teams.create_group'),('calendar.create'),('quality.manage')) p(permission)
where r.role in ('SUPER_ADMIN','ADMIN','OPERATIONS_MANAGER') or p.permission in ('teams.manage_team','teams.create_group','calendar.create')
on conflict do nothing;

create or replace function seed_workforce_collaboration_permissions(p_org uuid) returns void language sql security definer set search_path=public,pg_temp as $$
 insert into role_permissions(org_id,role,permission)
 select p_org,r.role,p.permission from
 (values ('SUPER_ADMIN'::app_role),('ADMIN'::app_role),('OPERATIONS_MANAGER'::app_role),('DEPARTMENT_MANAGER'::app_role),('TEAM_LEAD'::app_role)) r(role)
 cross join (values ('teams.view_all'),('time.view_all'),('time.view_team'),('time.approve_all'),('time.approve_team'),('quality.view_all'),('quality.view_team'),('quality.review'),('calendar.manage')) p(permission)
 where r.role in ('SUPER_ADMIN','ADMIN','OPERATIONS_MANAGER') or p.permission in ('time.view_team','time.approve_team','quality.view_team','quality.review')
 on conflict do nothing;
 insert into role_permissions(org_id,role,permission)
 select p_org,r.role,p.permission from (values ('SUPER_ADMIN'::app_role),('ADMIN'::app_role),('OPERATIONS_MANAGER'::app_role),('DEPARTMENT_MANAGER'::app_role),('TEAM_LEAD'::app_role)) r(role)
 cross join (values ('teams.manage'),('teams.manage_team'),('teams.create_group'),('calendar.create'),('quality.manage')) p(permission)
 where r.role in ('SUPER_ADMIN','ADMIN','OPERATIONS_MANAGER') or p.permission in ('teams.manage_team','teams.create_group','calendar.create')
 on conflict do nothing;
 insert into role_permissions(org_id,role,permission)
 select p_org,r.role,'calendar.create' from unnest(enum_range(null::app_role)) as r(role)
 on conflict do nothing;
end $$;
revoke all on function seed_workforce_collaboration_permissions(uuid) from public,anon,authenticated;
create or replace function organizations_seed_workforce_collaboration_permissions() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin perform seed_workforce_collaboration_permissions(new.id); return new; end $$;
create trigger organizations_seed_workforce_collaboration_permissions after insert on organizations for each row execute function organizations_seed_workforce_collaboration_permissions();

-- Protect immutable ownership/org identity and log key business records.
create or replace function workforce_org_guard() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if tg_op='UPDATE' and new.org_id is distinct from old.org_id then raise exception 'organisation cannot be changed' using errcode='42501'; end if;
 if auth.uid() is not null and new.org_id<>current_org_id() then raise exception 'cross-organisation write denied' using errcode='42501'; end if;
 return new;
end $$;
create trigger workforce_org_guard_teams before insert or update on org_teams for each row execute function workforce_org_guard();
create trigger workforce_org_guard_groups before insert or update on work_groups for each row execute function workforce_org_guard();
create trigger workforce_org_guard_calendar before insert or update on calendar_events for each row execute function workforce_org_guard();
create trigger workforce_org_guard_time before insert or update on task_time_entries for each row execute function workforce_org_guard();
create trigger workforce_org_guard_quality before insert or update on quality_assessments for each row execute function workforce_org_guard();

-- Ensure the consolidated SQL remains a deterministic concatenation of source migrations.

-- Break policy recursion through security-definer visibility helpers.
create or replace function can_access_work_group(p_group uuid) returns boolean language sql stable security definer set search_path=public,pg_temp as $$
 select exists(select 1 from work_groups g where g.id=p_group and g.org_id=current_org_id() and
   (not g.is_private or g.owner_id=current_employee_id() or has_perm('teams.view_all') or has_perm('teams.manage') or exists(select 1 from work_group_members m where m.group_id=g.id and m.employee_id=current_employee_id())))
$$;
drop policy groups_read on work_groups;
create policy groups_read on work_groups for select to authenticated using(org_id=current_org_id() and can_access_work_group(id));
drop policy group_members_read on work_group_members;
create policy group_members_read on work_group_members for select to authenticated using(org_id=current_org_id() and (employee_id=current_employee_id() or can_access_work_group(group_id)));

create or replace function can_view_calendar_event(p_event uuid) returns boolean language sql stable security definer set search_path=public,pg_temp as $$
 select exists(select 1 from calendar_events e where e.id=p_event and e.org_id=current_org_id() and
   (has_perm('calendar.manage') or e.visibility='ORG' or e.organizer_id=current_employee_id() or
    exists(select 1 from calendar_attendees a where a.event_id=e.id and a.employee_id=current_employee_id()) or
    (e.visibility='DEPARTMENT' and e.department_id=(select department_id from employees where id=current_employee_id())) or
    (e.visibility='TEAM' and e.team_id is not null and can_view_team(e.team_id))))
$$;
drop policy calendar_read on calendar_events;
create policy calendar_read on calendar_events for select to authenticated using(org_id=current_org_id() and can_view_calendar_event(id));
drop policy attendees_read on calendar_attendees;
create policy attendees_read on calendar_attendees for select to authenticated using(org_id=current_org_id() and (employee_id=current_employee_id() or can_view_calendar_event(event_id) or has_perm('calendar.manage')));
drop policy meeting_notes_read on meeting_notes;
create policy meeting_notes_read on meeting_notes for select to authenticated using(org_id=current_org_id() and can_view_calendar_event(event_id));
drop policy quality_assessments_insert on quality_assessments;
create policy quality_assessments_insert on quality_assessments for insert to authenticated with check(org_id=current_org_id() and reviewer_id=current_employee_id() and employee_id<>current_employee_id() and (has_perm('quality.review') or has_perm('tasks.review')));

-- Enforce tenant consistency for every relationship that is not covered by a composite foreign key.
create or replace function workforce_relationship_guard() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare v_org uuid;
begin
 if tg_op='UPDATE' and new.org_id is distinct from old.org_id then raise exception 'organisation cannot be changed' using errcode='42501'; end if;
 if auth.uid() is not null and new.org_id<>current_org_id() then raise exception 'cross-organisation write denied' using errcode='42501'; end if;
 if tg_table_name='org_teams' then
   if new.created_by is not null then select org_id into v_org from employees where id=new.created_by; if v_org is distinct from new.org_id then raise exception 'team creator must belong to this organisation'; end if; end if;
   if new.lead_employee_id is not null then select org_id into v_org from employees where id=new.lead_employee_id; if v_org is distinct from new.org_id then raise exception 'team lead must belong to this organisation'; end if; end if;
   if new.department_id is not null then select org_id into v_org from departments where id=new.department_id; if v_org is distinct from new.org_id then raise exception 'team department must belong to this organisation'; end if; end if;
 elsif tg_table_name='org_team_members' then
   select org_id into v_org from employees where id=new.employee_id; if v_org is distinct from new.org_id then raise exception 'team member must belong to this organisation'; end if;
 elsif tg_table_name='work_groups' then
   if tg_op='UPDATE' and new.owner_id is distinct from old.owner_id then raise exception 'group ownership transfer is not available; create a new group or contact an administrator' using errcode='42501'; end if;
   select org_id into v_org from employees where id=new.owner_id; if v_org is distinct from new.org_id then raise exception 'group owner must belong to this organisation'; end if;
 elsif tg_table_name='work_group_members' then
   select org_id into v_org from employees where id=new.employee_id; if v_org is distinct from new.org_id then raise exception 'group member must belong to this organisation'; end if;
 elsif tg_table_name='schedule_assignments' then
   select org_id into v_org from employees where id=new.employee_id; if v_org is distinct from new.org_id then raise exception 'schedule employee must belong to this organisation'; end if;
   select org_id into v_org from shifts where id=new.shift_id; if v_org is distinct from new.org_id then raise exception 'shift must belong to this organisation'; end if;
   if new.assigned_by is not null then select org_id into v_org from employees where id=new.assigned_by; if v_org is distinct from new.org_id then raise exception 'schedule assigner must belong to this organisation'; end if; end if;
   perform pg_advisory_xact_lock(hashtext(new.employee_id::text));
   if exists(select 1 from schedule_assignments a where a.employee_id=new.employee_id and a.id<>coalesce(new.id,'00000000-0000-0000-0000-000000000000'::uuid) and daterange(a.effective_from,coalesce(a.effective_to,'infinity'::date),'[]') && daterange(new.effective_from,coalesce(new.effective_to,'infinity'::date),'[]')) then raise exception 'schedule dates overlap an existing assignment' using errcode='23P01'; end if;
 elsif tg_table_name='task_time_entries' then
   select org_id into v_org from employees where id=new.employee_id; if v_org is distinct from new.org_id then raise exception 'time owner must belong to this organisation'; end if;
   if new.task_id is not null then select org_id into v_org from tasks where id=new.task_id; if v_org is distinct from new.org_id then raise exception 'task must belong to this organisation'; end if; end if;
   if new.project_id is not null then select org_id into v_org from projects where id=new.project_id; if v_org is distinct from new.org_id then raise exception 'project must belong to this organisation'; end if; if new.task_id is not null and not exists(select 1 from tasks where id=new.task_id and project_id=new.project_id) then raise exception 'selected project must match the task project'; end if; end if;
   if new.approved_by is not null then select org_id into v_org from employees where id=new.approved_by; if v_org is distinct from new.org_id then raise exception 'approver must belong to this organisation'; end if; end if;
 elsif tg_table_name='quality_checklists' then
   if new.created_by is not null then select org_id into v_org from employees where id=new.created_by; if v_org is distinct from new.org_id then raise exception 'checklist creator must belong to this organisation'; end if; end if;
 elsif tg_table_name='quality_assessments' then
   select org_id into v_org from employees where id=new.employee_id; if v_org is distinct from new.org_id then raise exception 'assessed employee must belong to this organisation'; end if;
   select org_id into v_org from employees where id=new.reviewer_id; if v_org is distinct from new.org_id then raise exception 'reviewer must belong to this organisation'; end if;
   if new.task_id is not null then select org_id into v_org from tasks where id=new.task_id; if v_org is distinct from new.org_id then raise exception 'task must belong to this organisation'; end if; end if;
   if new.project_id is not null then select org_id into v_org from projects where id=new.project_id; if v_org is distinct from new.org_id then raise exception 'project must belong to this organisation'; end if; if new.task_id is not null and not exists(select 1 from tasks where id=new.task_id and project_id=new.project_id) then raise exception 'selected project must match the task project'; end if; end if;
   if new.checklist_id is not null then select org_id into v_org from quality_checklists where id=new.checklist_id; if v_org is distinct from new.org_id then raise exception 'quality checklist must belong to this organisation'; end if; end if;
 elsif tg_table_name='calendar_events' then
   select org_id into v_org from employees where id=new.organizer_id; if v_org is distinct from new.org_id then raise exception 'organizer must belong to this organisation'; end if;
   if new.department_id is not null then select org_id into v_org from departments where id=new.department_id; if v_org is distinct from new.org_id then raise exception 'department must belong to this organisation'; end if; end if;
   if new.team_id is not null then select org_id into v_org from org_teams where id=new.team_id; if v_org is distinct from new.org_id then raise exception 'team must belong to this organisation'; end if; end if;
   if new.project_id is not null then select org_id into v_org from projects where id=new.project_id; if v_org is distinct from new.org_id then raise exception 'project must belong to this organisation'; end if; end if;
 elsif tg_table_name='calendar_attendees' then
   if tg_op='UPDATE' and (new.event_id is distinct from old.event_id or new.employee_id is distinct from old.employee_id) then raise exception 'invitation identity cannot be changed' using errcode='42501'; end if;
   select org_id into v_org from employees where id=new.employee_id; if v_org is distinct from new.org_id then raise exception 'attendee must belong to this organisation'; end if;
   select org_id into v_org from calendar_events where id=new.event_id; if v_org is distinct from new.org_id then raise exception 'event must belong to this organisation'; end if;
 elsif tg_table_name='meeting_notes' then
   select org_id into v_org from calendar_events where id=new.event_id; if v_org is distinct from new.org_id then raise exception 'meeting must belong to this organisation'; end if;
   if new.updated_by is not null then select org_id into v_org from employees where id=new.updated_by; if v_org is distinct from new.org_id then raise exception 'meeting editor must belong to this organisation'; end if; end if;
 end if;
 return new;
end $$;
create trigger workforce_relationship_guard_teams before insert or update on org_teams for each row execute function workforce_relationship_guard();
create trigger workforce_relationship_guard_team_members before insert or update on org_team_members for each row execute function workforce_relationship_guard();
create trigger workforce_relationship_guard_groups before insert or update on work_groups for each row execute function workforce_relationship_guard();
create trigger workforce_relationship_guard_group_members before insert or update on work_group_members for each row execute function workforce_relationship_guard();
create trigger workforce_relationship_guard_schedules before insert or update on schedule_assignments for each row execute function workforce_relationship_guard();
create trigger workforce_relationship_guard_time before insert or update on task_time_entries for each row execute function workforce_relationship_guard();
create trigger workforce_relationship_guard_quality_checklists before insert or update on quality_checklists for each row execute function workforce_relationship_guard();
create trigger workforce_relationship_guard_quality before insert or update on quality_assessments for each row execute function workforce_relationship_guard();
create trigger workforce_relationship_guard_events before insert or update on calendar_events for each row execute function workforce_relationship_guard();
create trigger workforce_relationship_guard_attendees before insert or update on calendar_attendees for each row execute function workforce_relationship_guard();
create trigger workforce_relationship_guard_notes before insert or update on meeting_notes for each row execute function workforce_relationship_guard();

-- Every employee can schedule personal/invitee events; organisation-wide calendar administration stays gated.
insert into role_permissions(org_id,role,permission)
select o.id,r.role,'calendar.create' from organizations o cross join unnest(enum_range(null::app_role)) as r(role) on conflict do nothing;

-- Rebuild aggregate migration in source order.

create or replace function notify_calendar_invitation() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare v_title text; v_start timestamptz; v_organizer uuid;
begin
 select title,starts_at,organizer_id into v_title,v_start,v_organizer from calendar_events where id=new.event_id;
 if new.employee_id<>v_organizer and new.response='NEEDS_ACTION' then
   insert into notifications(org_id,recipient_id,category,title,body,link,dedupe_key)
   values(new.org_id,new.employee_id,'MEETINGS','Meeting invitation: '||coalesce(v_title,'Meeting'),'You have been invited to a meeting.','/calendar','calendar-invite:'||new.event_id::text||':'||new.employee_id::text)
   on conflict(recipient_id,dedupe_key) do nothing;
 end if;
 return new;
end $$;
create trigger calendar_invitation_notify after insert on calendar_attendees for each row execute function notify_calendar_invitation();

-- Keep database delegation rules aligned with the application permission catalogue.
create or replace function is_sensitive_permission(p text) returns boolean language sql immutable as $$
 select p like 'payroll.%' or p like 'salary.%' or p like 'finance.%'
   or p in ('roles.manage','audit.view','settings.manage','communication.moderate','communication.channel_manage',
            'teams.manage','time.approve_all','quality.manage','calendar.manage')
$$;

create or replace function join_public_work_group(p_group uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare v_group work_groups;
begin
 select * into v_group from work_groups where id=p_group and org_id=current_org_id() for update;
 if v_group.id is null then raise exception 'group not found' using errcode='P0002'; end if;
 if v_group.is_private then raise exception 'private groups require an invitation' using errcode='42501'; end if;
 insert into work_group_members(org_id,group_id,employee_id,member_role) values(v_group.org_id,v_group.id,current_employee_id(),'MEMBER') on conflict(group_id,employee_id) do nothing;
end $$;
create or replace function leave_work_group(p_group uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 delete from work_group_members m using work_groups g where m.group_id=g.id and m.org_id=current_org_id() and m.group_id=p_group and m.employee_id=current_employee_id() and m.member_role<>'OWNER' and g.is_private=false;
 if not found then raise exception 'you cannot leave this group or it is private' using errcode='42501'; end if;
end $$;
revoke all on function join_public_work_group(uuid) from public,anon;
revoke all on function leave_work_group(uuid) from public,anon;
grant execute on function join_public_work_group(uuid),leave_work_group(uuid) to authenticated;

revoke all on function can_view_team(uuid),can_manage_team(uuid),can_access_work_group(uuid),can_view_calendar_event(uuid) from public,anon;
grant execute on function can_view_team(uuid),can_manage_team(uuid),can_access_work_group(uuid),can_view_calendar_event(uuid) to authenticated;
revoke all on function workforce_org_guard(),workforce_relationship_guard(),organizations_seed_workforce_collaboration_permissions(),notify_calendar_invitation() from public,anon,authenticated;

create or replace function protect_team_and_group_owners() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if tg_table_name='org_team_members' then
   if old.member_role='LEAD' or exists(select 1 from org_teams t where t.id=old.team_id and t.lead_employee_id=old.employee_id) then
     raise exception 'transfer team leadership before removing the team lead' using errcode='42501';
   end if;
 elsif tg_table_name='work_group_members' then
   if old.member_role='OWNER' or exists(select 1 from work_groups g where g.id=old.group_id and g.owner_id=old.employee_id) then
     raise exception 'group ownership cannot be removed from the owner' using errcode='42501';
   end if;
 end if;
 return old;
end $$;
create trigger protect_team_lead_membership before delete on org_team_members for each row execute function protect_team_and_group_owners();
create trigger protect_group_owner_membership before delete on work_group_members for each row execute function protect_team_and_group_owners();
revoke all on function protect_team_and_group_owners() from public,anon,authenticated;

create or replace function transfer_org_team_lead(p_team uuid,p_employee uuid) returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare v_team org_teams; v_me uuid:=current_employee_id(); v_org uuid;
begin
 select * into v_team from org_teams where id=p_team and org_id=current_org_id() for update;
 if v_team.id is null then raise exception 'team not found' using errcode='P0002'; end if;
 if not can_manage_team(p_team) then raise exception 'team management permission required' using errcode='42501'; end if;
 select org_id into v_org from employees where id=p_employee and status<>'EXITED';
 if v_org is distinct from current_org_id() then raise exception 'new team lead must be an active employee in this organisation' using errcode='23514'; end if;
 if v_team.lead_employee_id is not null and v_team.lead_employee_id<>p_employee then
   update org_team_members set member_role='MEMBER' where team_id=p_team and employee_id=v_team.lead_employee_id;
 end if;
 update org_teams set lead_employee_id=p_employee where id=p_team;
 insert into org_team_members(org_id,team_id,employee_id,member_role) values(current_org_id(),p_team,p_employee,'LEAD')
 on conflict(team_id,employee_id) do update set member_role='LEAD';
 perform _audit(current_org_id(),'team.lead.transferred','org_team',p_team::text,jsonb_build_object('from',v_team.lead_employee_id,'to',p_employee));
end $$;
revoke all on function transfer_org_team_lead(uuid,uuid) from public,anon;
grant execute on function transfer_org_team_lead(uuid,uuid) to authenticated;

create or replace function notify_calendar_response() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare v_title text; v_organizer uuid; v_name text;
begin
 if new.response is distinct from old.response then
   select title,organizer_id into v_title,v_organizer from calendar_events where id=new.event_id;
   select full_name into v_name from employees where id=new.employee_id;
   if v_organizer is not null and v_organizer<>new.employee_id then
     insert into notifications(org_id,recipient_id,category,title,body,link,dedupe_key)
     values(new.org_id,v_organizer,'MEETINGS','Meeting response: '||coalesce(v_name,'An attendee'),coalesce(v_name,'An attendee')||' responded '||lower(new.response)||' to '||coalesce(v_title,'your meeting'),'/meetings','calendar-response:'||new.event_id::text||':'||new.employee_id::text||':'||new.response)
     on conflict(recipient_id,dedupe_key) do nothing;
   end if;
 end if;
 return new;
end $$;
create trigger calendar_response_notify after update of response on calendar_attendees for each row execute function notify_calendar_response();
revoke all on function notify_calendar_response() from public,anon,authenticated;

-- Atomic event + attendee creation: an event is never left half-created when an invite fails.
create or replace function create_calendar_event(
 p_title text,p_description text,p_event_type text,p_visibility text,p_starts_at timestamptz,p_ends_at timestamptz,
 p_location text default null,p_meeting_url text default null,p_department uuid default null,p_team uuid default null,p_attendees uuid[] default '{}'
) returns uuid language plpgsql security definer set search_path=public,pg_temp as $$
declare v_org uuid:=current_org_id(); v_me uuid:=current_employee_id(); v_event uuid;
begin
 if v_me is null or not (has_perm('calendar.create') or has_perm('calendar.manage')) then raise exception 'calendar creation permission required' using errcode='42501'; end if;
 if length(trim(coalesce(p_title,'')))<2 or length(p_title)>200 or length(coalesce(p_description,''))>3000 or length(coalesce(p_location,''))>200 or coalesce(array_length(p_attendees,1),0)>100 or p_ends_at<=p_starts_at then raise exception 'invalid calendar event details'; end if;
 if p_visibility='DEPARTMENT' and p_department is null then raise exception 'department required for department event'; end if;
 if p_visibility='TEAM' and p_team is null then raise exception 'team required for team event'; end if;
 if exists(select 1 from unnest(coalesce(p_attendees,'{}'::uuid[])) a(id) left join employees e on e.id=a.id and e.org_id=v_org and e.status<>'EXITED' where e.id is null) then raise exception 'all invitees must be active employees in this organisation' using errcode='23514'; end if;
 insert into calendar_events(org_id,title,description,event_type,visibility,starts_at,ends_at,location,meeting_url,department_id,team_id,organizer_id)
 values(v_org,trim(p_title),nullif(p_description,''),p_event_type,p_visibility,p_starts_at,p_ends_at,nullif(p_location,''),nullif(p_meeting_url,''),p_department,p_team,v_me)
 returning id into v_event;
 insert into calendar_attendees(event_id,org_id,employee_id,response)
 select v_event,v_org,a.employee_id,case when a.employee_id=v_me then 'ACCEPTED' else 'NEEDS_ACTION' end
 from (select distinct unnest(array_append(coalesce(p_attendees,'{}'::uuid[]),v_me)) as employee_id) a;
 perform _audit(v_org,'calendar.event.created','calendar_event',v_event::text,jsonb_build_object('event_type',p_event_type,'visibility',p_visibility,'attendee_count',coalesce(array_length(p_attendees,1),0)));
 return v_event;
end $$;
revoke all on function create_calendar_event(text,text,text,text,timestamptz,timestamptz,text,text,uuid,uuid,uuid[]) from public,anon;
grant execute on function create_calendar_event(text,text,text,text,timestamptz,timestamptz,text,text,uuid,uuid,uuid[]) to authenticated;

-- >>> 0015_advanced_calendar_time_quality_exports.sql
-- Block 09: advanced calendar, evidence, timer sessions, provider connections and exports.
create table calendar_provider_connections (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 employee_id uuid not null references employees(id) on delete cascade,
 provider text not null check(provider in ('GOOGLE','MICROSOFT')), account_email text,
 access_token_enc text not null, refresh_token_enc text, expires_at timestamptz,
 scopes text[] not null default '{}', sync_enabled boolean not null default true,
 last_synced_at timestamptz, sync_cursor text, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
 unique(org_id,employee_id,provider)
);
create table calendar_sync_links (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 employee_id uuid not null references employees(id) on delete cascade, event_id uuid not null references calendar_events(id) on delete cascade,
 provider text not null check(provider in ('GOOGLE','MICROSOFT')), external_event_id text not null,
 external_etag text, last_synced_at timestamptz not null default now(), sync_error text,
 unique(event_id,provider), unique(employee_id,provider,external_event_id)
);
create table calendar_email_deliveries (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 event_id uuid not null references calendar_events(id) on delete cascade, attendee_id uuid not null references employees(id) on delete cascade,
 email text not null, status text not null default 'QUEUED' check(status in ('QUEUED','SENT','FAILED')),
 provider_message_id text, attempts int not null default 0, last_error text, sent_at timestamptz,
 created_at timestamptz not null default now(), unique(event_id,attendee_id)
);
create table quality_evidence (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 assessment_id uuid not null references quality_assessments(id) on delete cascade,
 uploaded_by uuid not null references employees(id), storage_path text not null,
 file_name text not null check(length(file_name) between 1 and 240), mime_type text not null,
 size_bytes bigint not null check(size_bytes between 1 and 15728640), sha256 text,
 created_at timestamptz not null default now(), unique(assessment_id,storage_path)
);
alter table calendar_provider_connections enable row level security;
alter table calendar_sync_links enable row level security;
alter table calendar_email_deliveries enable row level security;
alter table quality_evidence enable row level security;
create policy calendar_connections_self on calendar_provider_connections for all to authenticated using(org_id=current_org_id() and employee_id=current_employee_id()) with check(org_id=current_org_id() and employee_id=current_employee_id());
create policy calendar_sync_links_self on calendar_sync_links for select to authenticated using(org_id=current_org_id() and employee_id=current_employee_id());
create policy calendar_email_deliveries_read on calendar_email_deliveries for select to authenticated using(org_id=current_org_id() and (attendee_id=current_employee_id() or has_perm('calendar.manage')));
create policy quality_evidence_read on quality_evidence for select to authenticated using(org_id=current_org_id() and exists(select 1 from quality_assessments a where a.id=assessment_id and (a.employee_id=current_employee_id() or a.reviewer_id=current_employee_id() or has_perm('quality.view_all') or has_perm('quality.view_team'))));
create policy quality_evidence_insert on quality_evidence for insert to authenticated with check(org_id=current_org_id() and uploaded_by=current_employee_id() and exists(select 1 from quality_assessments a where a.id=assessment_id and a.reviewer_id=current_employee_id()));
create trigger workforce_org_guard_provider_connections before insert or update on calendar_provider_connections for each row execute function workforce_org_guard();
create trigger workforce_org_guard_sync_links before insert or update on calendar_sync_links for each row execute function workforce_org_guard();
create trigger workforce_org_guard_email_deliveries before insert or update on calendar_email_deliveries for each row execute function workforce_org_guard();
create trigger workforce_org_guard_quality_evidence before insert or update on quality_evidence for each row execute function workforce_org_guard();
create index calendar_provider_connections_lookup on calendar_provider_connections(org_id,employee_id,provider);
create index quality_evidence_assessment_idx on quality_evidence(assessment_id,created_at);
-- Private evidence bucket; object paths are org/assessment/uuid-filename.
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('quality-evidence','quality-evidence',false,15728640,array['application/pdf','image/jpeg','image/png','image/webp','text/plain','application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'])
on conflict(id) do update set public=false,file_size_limit=15728640,allowed_mime_types=excluded.allowed_mime_types;
create policy quality_evidence_storage_read on storage.objects for select to authenticated using(bucket_id='quality-evidence' and (storage.foldername(name))[1]=current_org_id()::text and exists(select 1 from quality_assessments a where a.id=((storage.foldername(name))[2])::uuid and (a.employee_id=current_employee_id() or a.reviewer_id=current_employee_id() or has_perm('quality.view_all') or has_perm('quality.view_team'))));
create policy quality_evidence_storage_insert on storage.objects for insert to authenticated with check(bucket_id='quality-evidence' and (storage.foldername(name))[1]=current_org_id()::text and exists(select 1 from quality_assessments a where a.id=((storage.foldername(name))[2])::uuid and a.reviewer_id=current_employee_id()));
create policy quality_evidence_storage_delete on storage.objects for delete to authenticated using(bucket_id='quality-evidence' and (storage.foldername(name))[1]=current_org_id()::text and exists(select 1 from quality_assessments a where a.id=((storage.foldername(name))[2])::uuid and a.reviewer_id=current_employee_id()));
-- Extend the timer workflow without changing the approved timesheet contract.
create index task_time_active_timer_idx on task_time_entries(org_id,employee_id,started_at) where started_at is not null and ended_at is null;

alter table calendar_events add column recurrence_series_id uuid references calendar_events(id) on delete cascade;
alter table calendar_events add column recurrence_index integer not null default 0 check(recurrence_index>=0);
create unique index calendar_recurrence_occurrence_unique on calendar_events(recurrence_series_id,recurrence_index) where recurrence_series_id is not null;
create unique index task_time_one_active_timer_per_employee on task_time_entries(org_id,employee_id) where started_at is not null and ended_at is null;

-- Atomic recurring series creation. Supported rules are deliberately bounded and explicit.
create or replace function create_calendar_event(
 p_title text,p_description text,p_event_type text,p_visibility text,p_starts_at timestamptz,p_ends_at timestamptz,
 p_location text,p_meeting_url text,p_department uuid,p_team uuid,p_attendees uuid[],p_recurrence text
) returns uuid language plpgsql security definer set search_path=public,pg_temp as $$
declare v_org uuid:=current_org_id(); v_me uuid:=current_employee_id(); v_master uuid; v_event uuid; v_count int:=1; v_freq text; v_start timestamptz; v_end timestamptz; i int;
begin
 if v_me is null or not (has_perm('calendar.create') or has_perm('calendar.manage')) then raise exception 'calendar creation permission required' using errcode='42501'; end if;
 if length(trim(coalesce(p_title,'')))<2 or length(p_title)>200 or length(coalesce(p_description,''))>3000 or length(coalesce(p_location,''))>200 or coalesce(array_length(p_attendees,1),0)>100 or p_ends_at<=p_starts_at then raise exception 'invalid calendar event details'; end if;
 if p_visibility='DEPARTMENT' and p_department is null then raise exception 'department required for department event'; end if;
 if p_visibility='TEAM' and p_team is null then raise exception 'team required for team event'; end if;
 if exists(select 1 from unnest(coalesce(p_attendees,'{}'::uuid[])) a(id) left join employees e on e.id=a.id and e.org_id=v_org and e.status<>'EXITED' where e.id is null) then raise exception 'all invitees must be active employees in this organisation' using errcode='23514'; end if;
 if nullif(p_recurrence,'') is not null then
   if p_recurrence !~ '^(DAILY|WEEKLY|MONTHLY):([1-9]|[1-4][0-9]|5[0-2])$' then raise exception 'unsupported recurrence rule; choose a supported bounded series'; end if;
   v_freq:=split_part(p_recurrence,':',1); v_count:=split_part(p_recurrence,':',2)::int;
 end if;
 for i in 0..v_count-1 loop
   v_start:=case v_freq when 'DAILY' then p_starts_at+(i||' days')::interval when 'WEEKLY' then p_starts_at+(i||' weeks')::interval when 'MONTHLY' then p_starts_at+(i||' months')::interval else p_starts_at end;
   v_end:=v_start+(p_ends_at-p_starts_at);
   insert into calendar_events(org_id,title,description,event_type,visibility,starts_at,ends_at,location,meeting_url,department_id,team_id,organizer_id,recurrence_rule,recurrence_index)
   values(v_org,trim(p_title),nullif(p_description,''),p_event_type,p_visibility,v_start,v_end,nullif(p_location,''),nullif(p_meeting_url,''),p_department,p_team,v_me,case when v_count>1 then p_recurrence else null end,i)
   returning id into v_event;
   if i=0 then v_master:=v_event; update calendar_events set recurrence_series_id=v_master where id=v_master;
   else update calendar_events set recurrence_series_id=v_master where id=v_event; end if;
   insert into calendar_attendees(event_id,org_id,employee_id,response)
   select v_event,v_org,a.employee_id,case when a.employee_id=v_me then 'ACCEPTED' else 'NEEDS_ACTION' end
   from (select distinct unnest(array_append(coalesce(p_attendees,'{}'::uuid[]),v_me)) as employee_id) a;
   insert into calendar_email_deliveries(org_id,event_id,attendee_id,email)
   select v_org,v_event,e.id,e.official_email from employees e where e.org_id=v_org and e.id=any(coalesce(p_attendees,'{}'::uuid[])) and e.id<>v_me and coalesce(e.official_email,'')<>'' on conflict(event_id,attendee_id) do nothing;
 end loop;
 perform _audit(v_org,'calendar.event.created','calendar_event',v_master::text,jsonb_build_object('event_type',p_event_type,'visibility',p_visibility,'attendee_count',coalesce(array_length(p_attendees,1),0),'occurrences',v_count));
 return v_master;
end $$;
revoke all on function create_calendar_event(text,text,text,text,timestamptz,timestamptz,text,text,uuid,uuid,uuid[],text) from public,anon;
grant execute on function create_calendar_event(text,text,text,text,timestamptz,timestamptz,text,text,uuid,uuid,uuid[],text) to authenticated;
alter table calendar_events drop constraint if exists calendar_events_recurrence_series_id_fkey;
create trigger calendar_events_touch before update on calendar_events for each row execute function touch_updated_at();

-- Queue claiming is concurrency-safe and retries use bounded exponential backoff.
alter table calendar_email_deliveries drop constraint if exists calendar_email_deliveries_status_check;
alter table calendar_email_deliveries add constraint calendar_email_deliveries_status_check check(status in ('QUEUED','SENDING','SENT','FAILED'));
alter table calendar_email_deliveries add column if not exists next_attempt_at timestamptz not null default now();
alter table calendar_email_deliveries add column if not exists locked_at timestamptz;
create or replace function claim_calendar_email_deliveries(p_limit integer default 50)
returns setof calendar_email_deliveries language plpgsql security definer set search_path=public,pg_temp as $$
begin
 return query with picked as (
  select id from calendar_email_deliveries
  where attempts<5 and next_attempt_at<=now() and (status in ('QUEUED','FAILED') or (status='SENDING' and locked_at<now()-interval '10 minutes'))
  order by created_at for update skip locked limit greatest(1,least(coalesce(p_limit,50),100))
 ) update calendar_email_deliveries d set status='SENDING',locked_at=now(),attempts=d.attempts+1 from picked where d.id=picked.id returning d.*;
end $$;
revoke all on function claim_calendar_email_deliveries(integer) from public,anon,authenticated;
grant execute on function claim_calendar_email_deliveries(integer) to service_role;

create or replace function decide_task_time_entry(p_id uuid,p_approve boolean) returns task_time_entries
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_row task_time_entries; v_me uuid:=current_employee_id();
begin
 select * into v_row from task_time_entries where id=p_id and org_id=current_org_id() for update;
 if v_row.id is null then raise exception 'time entry not found' using errcode='P0002'; end if;
 if v_row.status<>'PENDING' then raise exception 'time entry already decided' using errcode='P0001'; end if;
 if v_row.started_at is not null and v_row.ended_at is null then raise exception 'cannot approve an active timer' using errcode='P0001'; end if;
 if v_row.employee_id=v_me then raise exception 'cannot approve your own time' using errcode='42501'; end if;
 if not (has_perm('time.approve_all') or (has_perm('time.approve_team') and is_in_my_team(v_row.employee_id))) then raise exception 'not authorized' using errcode='42501'; end if;
 update task_time_entries set status=case when p_approve then 'APPROVED'::request_status else 'REJECTED'::request_status end,
  approved_by=case when p_approve then v_me else null end, approved_at=case when p_approve then now() else null end
 where id=p_id returning * into v_row;
 perform _audit(v_row.org_id,case when p_approve then 'time.approved' else 'time.rejected' end,'task_time_entry',v_row.id::text,jsonb_build_object('employee_id',v_row.employee_id,'minutes',v_row.minutes));
 return v_row;
end $$;
revoke all on function decide_task_time_entry(uuid,boolean) from public,anon;
grant execute on function decide_task_time_entry(uuid,boolean) to authenticated;
alter table calendar_provider_connections add column if not exists last_error text;
alter table quality_evidence add constraint quality_evidence_sha256_format check(sha256 is null or sha256 ~ '^[0-9a-f]{64}$');
create or replace function quality_evidence_path_guard() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare v_org uuid; v_reviewer uuid;
begin
 select org_id,reviewer_id into v_org,v_reviewer from quality_assessments where id=new.assessment_id;
 if v_org is null or v_org<>new.org_id or v_reviewer<>new.uploaded_by or new.storage_path not like new.org_id::text||'/'||new.assessment_id::text||'/%' then raise exception 'invalid quality evidence relationship or storage path' using errcode='42501'; end if;
 return new;
end $$;
create trigger quality_evidence_path_guard before insert or update on quality_evidence for each row execute function quality_evidence_path_guard();
revoke all on function quality_evidence_path_guard() from public,anon,authenticated;
-- Never expose encrypted provider credentials to browser clients, even as ciphertext.
revoke all on table calendar_provider_connections from anon,authenticated;
grant select(id,org_id,employee_id,provider,account_email,expires_at,scopes,sync_enabled,last_synced_at,last_error,created_at,updated_at) on table calendar_provider_connections to authenticated;

-- >>> 0016_workflow_automation_sla.sql
-- Block 10: auditable workflow automation and SLA scheduling foundation.
create table if not exists workflow_rules (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 name text not null check(length(trim(name)) between 3 and 120), event_key text not null check(length(event_key) between 3 and 100),
 enabled boolean not null default true, conditions jsonb not null default '{}'::jsonb check(jsonb_typeof(conditions)='object'),
 actions jsonb not null default '[]'::jsonb check(jsonb_typeof(actions)='array' and jsonb_array_length(actions)<=20),
 cooldown_minutes integer not null default 0 check(cooldown_minutes between 0 and 10080),
 created_by uuid references employees(id), updated_by uuid references employees(id),
 created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
 unique(org_id,id)
);
create table if not exists workflow_runs (
 id uuid primary key default gen_random_uuid(), org_id uuid not null references organizations(id) on delete cascade,
 rule_id uuid not null, event_key text not null, idempotency_key text not null,
 status text not null default 'QUEUED' check(status in ('QUEUED','RUNNING','SUCCEEDED','PARTIAL','FAILED','CANCELLED')),
 payload jsonb not null default '{}'::jsonb check(jsonb_typeof(payload)='object'),
 result jsonb not null default '{}'::jsonb check(jsonb_typeof(result)='object'),
 attempts integer not null default 0 check(attempts between 0 and 10), next_attempt_at timestamptz not null default now(),
 locked_at timestamptz, started_at timestamptz, finished_at timestamptz, error_message text,
 created_at timestamptz not null default now(),
 foreign key(org_id,rule_id) references workflow_rules(org_id,id) on delete cascade,
 unique(org_id,idempotency_key)
);
create index workflow_runs_queue_idx on workflow_runs(next_attempt_at,created_at) where status in ('QUEUED','FAILED');
create index workflow_rules_event_idx on workflow_rules(org_id,event_key) where enabled;
alter table workflow_rules enable row level security;
alter table workflow_runs enable row level security;
create policy workflow_rules_read on workflow_rules for select to authenticated using(org_id=current_org_id() and (has_perm('settings.manage')));
create policy workflow_rules_manage on workflow_rules for all to authenticated using(org_id=current_org_id() and (has_perm('settings.manage'))) with check(org_id=current_org_id() and (has_perm('settings.manage')));
create policy workflow_runs_read on workflow_runs for select to authenticated using(org_id=current_org_id() and (has_perm('settings.manage')));
-- Runs are written by trusted server workers only; no client-side mutation policy.
revoke all on workflow_runs from anon,authenticated;
grant select on workflow_runs to authenticated;
revoke all on workflow_rules from anon;
create or replace function enqueue_workflow_event(p_event_key text,p_idempotency_key text,p_payload jsonb default '{}'::jsonb)
returns integer language plpgsql security definer set search_path=public,pg_temp as $$
declare v_org uuid:=current_org_id(); v_count integer:=0; r workflow_rules;
begin
 if v_org is null or not (has_perm('settings.manage')) then raise exception 'workflow management permission required' using errcode='42501'; end if;
 if p_event_key is null or length(p_event_key) not between 3 and 100 or p_idempotency_key is null or length(p_idempotency_key) not between 8 and 200 or jsonb_typeof(coalesce(p_payload,'{}'::jsonb))<>'object' then raise exception 'invalid workflow event'; end if;
 for r in select * from workflow_rules where org_id=v_org and enabled and event_key=p_event_key loop
   insert into workflow_runs(org_id,rule_id,event_key,idempotency_key,payload)
   values(v_org,r.id,p_event_key,r.id::text||':'||p_idempotency_key,coalesce(p_payload,'{}'::jsonb))
   on conflict(org_id,idempotency_key) do nothing;
   if found then v_count:=v_count+1; end if;
 end loop;
 return v_count;
end $$;
revoke all on function enqueue_workflow_event(text,text,jsonb) from public,anon;
grant execute on function enqueue_workflow_event(text,text,jsonb) to authenticated;
create or replace function claim_workflow_runs(p_limit integer default 25)
returns setof workflow_runs language plpgsql security definer set search_path=public,pg_temp as $$
begin
 return query with picked as (
  select id from workflow_runs where attempts<5 and next_attempt_at<=now()
   and (status in ('QUEUED','FAILED') or (status='RUNNING' and locked_at<now()-interval '15 minutes'))
  order by created_at for update skip locked limit greatest(1,least(coalesce(p_limit,25),100))
 ) update workflow_runs w set status='RUNNING',attempts=w.attempts+1,locked_at=now(),started_at=coalesce(w.started_at,now()),error_message=null
 from picked where w.id=picked.id returning w.*;
end $$;
revoke all on function claim_workflow_runs(integer) from public,anon,authenticated;
grant execute on function claim_workflow_runs(integer) to service_role;
create or replace function finish_workflow_run(p_id uuid,p_status text,p_result jsonb default '{}'::jsonb,p_error text default null)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if p_status not in ('SUCCEEDED','PARTIAL','FAILED','CANCELLED') or jsonb_typeof(coalesce(p_result,'{}'::jsonb))<>'object' then raise exception 'invalid workflow result'; end if;
 update workflow_runs set status=p_status,result=coalesce(p_result,'{}'::jsonb),error_message=left(p_error,2000),finished_at=case when p_status in ('SUCCEEDED','PARTIAL','CANCELLED') or attempts>=5 then now() else null end,locked_at=null,
  next_attempt_at=case when p_status='FAILED' and attempts<5 then now()+make_interval(mins=>least(60,power(2,attempts)::integer*2)) else next_attempt_at end
 where id=p_id and status='RUNNING';
 if not found then raise exception 'workflow run is not currently running'; end if;
end $$;
revoke all on function finish_workflow_run(uuid,text,jsonb,text) from public,anon,authenticated;
grant execute on function finish_workflow_run(uuid,text,jsonb,text) to service_role;

-- >>> 0017_workflow_builder_execution.sql
-- Block 11: typed, auditable workflow configuration and execution support.
-- Arbitrary code/SQL actions are intentionally not supported.
create index if not exists workflow_runs_org_created_idx on workflow_runs(org_id, created_at desc);
create index if not exists workflow_rules_org_updated_idx on workflow_rules(org_id, updated_at desc);

create or replace function validate_workflow_rule_actions()
returns trigger language plpgsql set search_path=public,pg_temp as $$
declare a jsonb; t text;
begin
 if jsonb_typeof(new.actions)<>'array' or jsonb_array_length(new.actions)>10 then raise exception 'Workflow must contain at most 10 actions'; end if;
 for a in select value from jsonb_array_elements(new.actions) loop
   if jsonb_typeof(a)<>'object' then raise exception 'Each workflow action must be an object'; end if;
   t:=a->>'type';
   if t not in ('notify_actor') then raise exception 'Unsupported workflow action type: %',coalesce(t,'(missing)'); end if;
   if length(coalesce(a->>'title','')) not between 1 and 120 or length(coalesce(a->>'body','')) not between 1 and 1000 then raise exception 'Notification action requires a title (1-120) and body (1-1000)'; end if;
   if coalesce(a->>'link','')<>'' and (a->>'link') !~ '^/' then raise exception 'Workflow notification links must be relative paths'; end if;
 end loop;
 new.updated_at:=now();
 return new;
end $$;
drop trigger if exists workflow_rule_actions_validate on workflow_rules;
create trigger workflow_rule_actions_validate before insert or update of actions,name,event_key,enabled on workflow_rules for each row execute function validate_workflow_rule_actions();

-- Keep the action registry intentionally narrow and deterministic.
comment on column workflow_rules.actions is 'Typed action array. Block 11 supports notify_actor only; no arbitrary code, URLs, SQL or user-selected recipients.';
comment on function claim_workflow_runs(integer) is 'Service-role-only queue claim. Process with the typed Block 11 action registry.';

-- Authenticated business actions may enqueue only as themselves; this removes the
-- Block 10 settings.manage-only limitation without allowing actor impersonation.
create or replace function enqueue_workflow_event(p_event_key text,p_idempotency_key text,p_payload jsonb default '{}'::jsonb)
returns integer language plpgsql security definer set search_path=public,pg_temp as $$
declare v_org uuid:=current_org_id(); v_actor uuid:=current_employee_id(); v_count integer:=0; r workflow_rules;
begin
 if v_org is null or v_actor is null then raise exception 'active employee context required' using errcode='42501'; end if;
 if p_event_key is null or length(p_event_key) not between 3 and 100 or p_idempotency_key is null or length(p_idempotency_key) not between 8 and 200 or jsonb_typeof(coalesce(p_payload,'{}'::jsonb))<>'object' then raise exception 'invalid workflow event'; end if;
 if coalesce(p_payload->>'actor_employee_id','')<>v_actor::text then raise exception 'event actor must match the signed-in employee' using errcode='42501'; end if;
 for r in select * from workflow_rules where org_id=v_org and enabled and event_key=p_event_key loop
   insert into workflow_runs(org_id,rule_id,event_key,idempotency_key,payload)
   values(v_org,r.id,p_event_key,r.id::text||':'||p_idempotency_key,coalesce(p_payload,'{}'::jsonb))
   on conflict(org_id,idempotency_key) do nothing;
   if found then v_count:=v_count+1; end if;
 end loop;
 return v_count;
end $$;
revoke all on function enqueue_workflow_event(text,text,jsonb) from public,anon;
grant execute on function enqueue_workflow_event(text,text,jsonb) to authenticated;

-- >>> 0018_integration_control_centre.sql
-- Block 13: durable per-organisation integration diagnostics history.
create table integration_check_runs (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  integration_key text not null check (integration_key ~ '^[a-z_]{2,40}$'),
  status text not null check (status in ('HEALTHY','FAILED','PARTIAL')),
  latency_ms integer check (latency_ms is null or latency_ms >= 0),
  message text not null check (length(message) between 1 and 500),
  details jsonb not null default '{}'::jsonb,
  checked_by uuid references employees(id) on delete set null,
  created_at timestamptz not null default now()
);
create index integration_check_runs_org_time_idx on integration_check_runs(org_id, created_at desc);
create index integration_check_runs_key_time_idx on integration_check_runs(org_id, integration_key, created_at desc);
alter table integration_check_runs enable row level security;
create policy integration_check_runs_read on integration_check_runs for select to authenticated
  using (org_id = current_org_id() and has_perm('settings.manage'));
create policy integration_check_runs_insert on integration_check_runs for insert to authenticated
  with check (org_id = current_org_id() and checked_by = current_employee_id() and has_perm('settings.manage'));

-- >>> 0019_realtime_chat_notifications.sql
-- Block 14: secure Realtime channels for chat, notification delivery and read receipts.

-- Postgres Changes must include old values so unread counters can react to read transitions.
alter table public.notifications replica identity full;
alter table public.chat_reactions replica identity full;
alter table public.chat_channel_members replica identity full;
alter table public.chat_messages replica identity full;

-- Ensure the relevant tables are published. Chat messages were published in Block 5;
-- these additions are idempotent for fresh and already-provisioned projects.
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='chat_reactions') then
      alter publication supabase_realtime add table public.chat_reactions;
    end if;
    if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='notifications') then
      alter publication supabase_realtime add table public.notifications;
    end if;
    if not exists (select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='chat_channel_members') then
      alter publication supabase_realtime add table public.chat_channel_members;
    end if;
  end if;
end $$;

-- Private Realtime topic authorization. A user can only subscribe to a chat topic
-- when they are an active member of that exact channel in their current org.
create or replace function public.can_access_chat_realtime_topic()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select case
    when realtime.topic() ~ '^chat:[0-9a-fA-F-]{36}$' then exists (
      select 1
      from public.chat_channels c
      join public.chat_channel_members m on m.channel_id = c.id
      where c.id = split_part(realtime.topic(), ':', 2)::uuid
        and c.org_id = public.current_org_id()
        and m.employee_id = public.current_employee_id()
    )
    else false
  end;
$$;
revoke all on function public.can_access_chat_realtime_topic() from public, anon;
grant execute on function public.can_access_chat_realtime_topic() to authenticated;

do $$
begin
  if to_regclass('realtime.messages') is not null then
    execute 'drop policy if exists "OPDesk chat topic members read" on realtime.messages';
    execute 'drop policy if exists "OPDesk chat topic members send" on realtime.messages';
    execute 'create policy "OPDesk chat topic members read" on realtime.messages for select to authenticated using (public.can_access_chat_realtime_topic())';
    execute 'create policy "OPDesk chat topic members send" on realtime.messages for insert to authenticated with check (public.can_access_chat_realtime_topic())';
  end if;
end $$;

-- The application still uses the existing RLS policies on notifications and chat tables.
-- No service-role access is granted to browser clients.

-- >>> 0020_business_workflow_sla_execution.sql
-- Block 15: business-event routing and bounded SLA execution.
-- The event payload can identify a target employee, but the worker must validate
-- that target is active and belongs to the same organisation before delivery.
create or replace function validate_workflow_rule_actions()
returns trigger language plpgsql set search_path=public,pg_temp as $$
declare a jsonb; t text;
begin
 if jsonb_typeof(new.actions)<>'array' or jsonb_array_length(new.actions)>10 then raise exception 'Workflow must contain at most 10 actions'; end if;
 for a in select value from jsonb_array_elements(new.actions) loop
   if jsonb_typeof(a)<>'object' then raise exception 'Each workflow action must be an object'; end if;
   t:=a->>'type';
   if t not in ('notify_actor','notify_target') then raise exception 'Unsupported workflow action type: %',coalesce(t,'(missing)'); end if;
   if length(coalesce(a->>'title','')) not between 1 and 120 or length(coalesce(a->>'body','')) not between 1 and 1000 then raise exception 'Notification action requires a title (1-120) and body (1-1000)'; end if;
   if coalesce(a->>'link','')<>'' and (a->>'link') !~ '^/' then raise exception 'Workflow notification links must be relative paths'; end if;
 end loop;
 new.updated_at:=now(); return new;
end $$;
comment on column workflow_rules.actions is 'Block 15 typed registry: notify_actor and notify_target. Target resolves only payload.target_employee_id and is validated active within the same organisation by the worker.';
create index if not exists workflow_runs_sla_lookup_idx on workflow_runs(org_id,event_key,created_at desc);

-- >>> 0021_advanced_workflow_approvals.sql
-- Block 16: durable approval cases and manager escalation metadata.
create table if not exists workflow_approval_cases (
 id uuid primary key default gen_random_uuid(),
 org_id uuid not null references organizations(id) on delete cascade,
 workflow_run_id uuid not null references workflow_runs(id) on delete cascade,
 subject text not null check (length(subject) between 1 and 180),
 details text not null default '' check (length(details)<=2000),
 requester_id uuid not null references employees(id),
 approver_id uuid not null references employees(id),
 status text not null default 'PENDING' check (status in ('PENDING','APPROVED','REJECTED','ESCALATED','CANCELLED')),
 due_at timestamptz not null,
 escalation_level integer not null default 0 check (escalation_level between 0 and 3),
 decided_at timestamptz,
 decision_note text,
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(),
 unique(workflow_run_id)
);
create index if not exists workflow_approval_pending_idx on workflow_approval_cases(org_id,due_at) where status='PENDING';
alter table workflow_approval_cases enable row level security;
create policy workflow_approval_read on workflow_approval_cases for select using (
 org_id=current_org_id() and (has_perm('settings.manage') or requester_id=current_employee_id() or approver_id=current_employee_id())
);
create policy workflow_approval_decide on workflow_approval_cases for update using (
 org_id=current_org_id() and approver_id=current_employee_id() and status='PENDING'
) with check (org_id=current_org_id() and approver_id=current_employee_id());

create or replace function validate_workflow_rule_actions()
returns trigger language plpgsql set search_path=public,pg_temp as $$
declare a jsonb; t text;
begin
 if jsonb_typeof(new.actions)<>'array' or jsonb_array_length(new.actions)>10 then raise exception 'Workflow must contain at most 10 actions'; end if;
 for a in select value from jsonb_array_elements(new.actions) loop
   if jsonb_typeof(a)<>'object' then raise exception 'Each workflow action must be an object'; end if;
   t:=a->>'type';
   if t not in ('notify_actor','notify_target','notify_manager','create_approval') then raise exception 'Unsupported workflow action type: %',coalesce(t,'(missing)'); end if;
   if t in ('notify_actor','notify_target','notify_manager') and (length(coalesce(a->>'title','')) not between 1 and 120 or length(coalesce(a->>'body','')) not between 1 and 1000) then raise exception 'Notification action requires a title and body'; end if;
   if t='create_approval' and (length(coalesce(a->>'subject','')) not between 1 and 180 or coalesce((a->>'sla_hours')::int,0) not between 1 and 720) then raise exception 'Approval action requires subject and SLA between 1 and 720 hours'; end if;
   if coalesce(a->>'link','')<>'' and (a->>'link') !~ '^/' then raise exception 'Workflow notification links must be relative paths'; end if;
 end loop;
 new.updated_at:=now(); return new;
end $$;
comment on table workflow_approval_cases is 'Block 16 auditable approval requests created by typed workflow actions.';

-- >>> 0022_block17_repair.sql
-- =============================================================================
-- 0022 Repair (Block 17)
-- Forward-only fixes for three defects found in the Block 16 audit. Safe to run on any
-- database that has 0001–0021 applied, fully or partly. Idempotent: running it twice is harmless.
--
--  1. 0009 guard_hr_org_refs() read NEW.uploaded_by on tables without that column, so every
--     probation review, exit-clearance item and employment letter insert failed.
--  2. 0014 seed_workforce_collaboration_permissions() ended with END inside a LANGUAGE SQL body
--     (END = COMMIT), so creating a NEW organisation (bootstrap) failed.
--  3. 0010 stopped at a syntax error (line 252). Everything after it — finance report views,
--     org guards, column revokes, invoice/reconciliation functions, audit triggers, finance read
--     policies and budget indexes — was never created. It is replayed here idempotently.
-- =============================================================================

-- 1 ---------------------------------------------------------------------------
create or replace function guard_hr_org_refs() returns trigger language plpgsql as $$
declare r jsonb := to_jsonb(new);
  ref_columns text[] := array['uploaded_by','reviewer_id','approved_by','owner_id','completed_by','issued_by','revoked_by'];
  col text;
begin
  if not exists (select 1 from employees e where e.id = new.employee_id and e.org_id = new.org_id) then
    raise exception 'employee must belong to the same organization' using errcode = '23514';
  end if;
  foreach col in array ref_columns loop
    if r ? col and (r ->> col) is not null
       and not exists (select 1 from employees e where e.id = (r ->> col)::uuid and e.org_id = new.org_id) then
      raise exception '% must belong to the same organization', replace(col, '_', ' ') using errcode = '23514';
    end if;
  end loop;
  return new;
end $$;

-- 2 ---------------------------------------------------------------------------
create or replace function seed_workforce_collaboration_permissions(p_org uuid) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into role_permissions(org_id, role, permission)
  select p_org, r.role, p.permission
  from (values ('SUPER_ADMIN'::app_role),('ADMIN'::app_role),('OPERATIONS_MANAGER'::app_role),('DEPARTMENT_MANAGER'::app_role),('TEAM_LEAD'::app_role)) r(role)
  cross join (values ('teams.view_all'),('time.view_all'),('time.view_team'),('time.approve_all'),('time.approve_team'),('quality.view_all'),('quality.view_team'),('quality.review'),('calendar.manage')) p(permission)
  where r.role in ('SUPER_ADMIN','ADMIN','OPERATIONS_MANAGER') or p.permission in ('time.view_team','time.approve_team','quality.view_team','quality.review')
  on conflict do nothing;
  insert into role_permissions(org_id, role, permission)
  select p_org, r.role, p.permission
  from (values ('SUPER_ADMIN'::app_role),('ADMIN'::app_role),('OPERATIONS_MANAGER'::app_role),('DEPARTMENT_MANAGER'::app_role),('TEAM_LEAD'::app_role)) r(role)
  cross join (values ('teams.manage'),('teams.manage_team'),('teams.create_group'),('calendar.create'),('quality.manage')) p(permission)
  where r.role in ('SUPER_ADMIN','ADMIN','OPERATIONS_MANAGER') or p.permission in ('teams.manage_team','teams.create_group','calendar.create')
  on conflict do nothing;
  insert into role_permissions(org_id, role, permission)
  select p_org, r.role, 'calendar.create' from unnest(enum_range(null::app_role)) as r(role)
  on conflict do nothing;
$$;
revoke all on function seed_workforce_collaboration_permissions(uuid) from public, anon, authenticated;

-- 3 --- replay of 0010 from its report views to the end (idempotent) ----------
-- Read-only report views, scoped by the underlying RLS-protected tables.
create or replace view finance_monthly_summary with (security_invoker=true) as
select org_id,date_trunc('month',expense_date)::date as month,
 sum(amount) filter(where status in ('APPROVED','PAID')) as approved_expenditure,
 sum(amount) filter(where status='PAID') as paid_expenditure,
 count(*) filter(where status in ('SUBMITTED','MANAGER_APPROVED')) as pending_approvals
from finance_expenses group by org_id,date_trunc('month',expense_date)::date;
create or replace view finance_invoice_balances with (security_invoker=true) as
select i.id,i.org_id,i.invoice_number,i.client_id,i.issue_date,i.due_date,i.currency,i.total_amount,
 case when i.status in ('ISSUED','PARTIALLY_PAID') and i.due_date<current_date then 'OVERDUE' else i.status end as status,
 coalesce(sum(p.amount),0)::numeric(14,2) paid_amount,(i.total_amount-coalesce(sum(p.amount),0))::numeric(14,2) outstanding_amount
from client_invoices i left join invoice_payments p on p.invoice_id=i.id group by i.id;

-- Cross-tenant validation for reconciliation headers and payment actors.
create or replace function finance_org_guard_more() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
 if tg_table_name='bank_reconciliations' then
   if not exists(select 1 from employees where id=new.created_by and org_id=new.org_id) then raise exception 'creator organisation mismatch' using errcode='23514'; end if;
   if new.reconciled_by is not null and not exists(select 1 from employees where id=new.reconciled_by and org_id=new.org_id) then raise exception 'reconciler organisation mismatch' using errcode='23514'; end if;
 elsif tg_table_name='invoice_payments' then
   if not exists(select 1 from employees where id=new.recorded_by and org_id=new.org_id) then raise exception 'recorder organisation mismatch' using errcode='23514'; end if;
 elsif tg_table_name='vendor_payments' then
   if not exists(select 1 from employees where id=new.recorded_by and org_id=new.org_id) then raise exception 'recorder organisation mismatch' using errcode='23514'; end if;
 end if;
 return new;
end $$;
drop trigger if exists bank_reconciliations_org_guard on bank_reconciliations;
create trigger bank_reconciliations_org_guard before insert or update on bank_reconciliations for each row execute function finance_org_guard_more();
drop trigger if exists invoice_payments_org_guard_more on invoice_payments;
create trigger invoice_payments_org_guard_more before insert or update on invoice_payments for each row execute function finance_org_guard_more();
drop trigger if exists vendor_payments_org_guard_more on vendor_payments;
create trigger vendor_payments_org_guard_more before insert or update on vendor_payments for each row execute function finance_org_guard_more();

-- Default company administrators receive the finance operations set; additional
-- Finance/Accounts users should be granted the exact permissions by Super Admin.
insert into role_permissions(org_id,role,permission)
select o.id,'ADMIN'::app_role,p.permission from organizations o
cross join (values ('finance.view'),('finance.manage'),('finance.approve_manager'),('finance.approve_all'),('finance.approve'),('finance.pay'),('finance.export')) as p(permission)
on conflict do nothing;

-- Restrict sensitive state changes to transaction-safe RPCs; RLS alone cannot
-- constrain which columns a caller updates.
revoke update on finance_expenses from authenticated;
revoke update, delete on client_invoices from authenticated;
revoke update on invoice_payments from authenticated;
revoke update on vendor_payments from authenticated;
revoke update on bank_statement_lines from authenticated;
revoke update on bank_reconciliations from authenticated;

create or replace function finance_create_invoice(
 p_client_id uuid,p_project_id uuid,p_invoice_number text,p_issue_date date,p_due_date date,
 p_description text,p_quantity numeric,p_unit_price numeric,p_tax_amount numeric,p_notes text default null
) returns uuid language plpgsql security definer set search_path=public,pg_temp as $$
declare v_id uuid; v_org uuid:=current_org_id(); v_subtotal numeric(14,2);
begin
 if not has_perm('finance.manage') then raise exception 'finance.manage required' using errcode='42501'; end if;
 if v_org is null or not exists(select 1 from clients where id=p_client_id and org_id=v_org) then raise exception 'client not found in this organisation'; end if;
 if p_project_id is not null and not exists(select 1 from projects where id=p_project_id and org_id=v_org) then raise exception 'project not found in this organisation'; end if;
 if p_due_date<p_issue_date or length(trim(p_invoice_number))<2 or length(trim(p_description))<2 or p_quantity<=0 or p_unit_price<0 or p_tax_amount<0 then raise exception 'invalid invoice details'; end if;
 v_subtotal:=round(p_quantity*p_unit_price,2);
 insert into client_invoices(org_id,invoice_number,client_id,project_id,issue_date,due_date,subtotal,tax_amount,status,notes,issued_by)
 values(v_org,trim(p_invoice_number),p_client_id,p_project_id,p_issue_date,p_due_date,v_subtotal,p_tax_amount,'DRAFT',p_notes,current_employee_id()) returning id into v_id;
 insert into invoice_lines(org_id,invoice_id,description,quantity,unit_price) values(v_org,v_id,trim(p_description),p_quantity,p_unit_price);
 perform log_audit('finance.invoice_draft_created','client_invoice',v_id::text,jsonb_build_object('invoice_number',p_invoice_number,'total',v_subtotal+p_tax_amount));
 return v_id;
end $$;
revoke all on function finance_create_invoice(uuid,uuid,text,date,date,text,numeric,numeric,numeric,text) from public,anon;
grant execute on function finance_create_invoice(uuid,uuid,text,date,date,text,numeric,numeric,numeric,text) to authenticated;
revoke insert,update,delete on client_invoices from authenticated;
revoke insert,update,delete on invoice_lines from authenticated;

create or replace function finance_issue_invoice(p_invoice uuid)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare i client_invoices; n int; line_sum numeric(14,2);
begin
 if not has_perm('finance.manage') then raise exception 'finance.manage required' using errcode='42501'; end if;
 select * into i from client_invoices where id=p_invoice and org_id=current_org_id() for update;
 if i.id is null or i.status<>'DRAFT' then raise exception 'only draft invoices can be issued'; end if;
 select count(*),coalesce(sum(line_total),0) into n,line_sum from invoice_lines where invoice_id=i.id and org_id=i.org_id;
 if n=0 or i.total_amount<=0 or round(line_sum,2)<>round(i.subtotal,2) then raise exception 'invoice lines must exist and equal the invoice subtotal'; end if;
 update client_invoices set status='ISSUED',updated_at=now() where id=i.id;
 perform log_audit('finance.invoice_issued','client_invoice',i.id::text,jsonb_build_object('total',i.total_amount));
end $$;
revoke all on function finance_issue_invoice(uuid) from public,anon;
grant execute on function finance_issue_invoice(uuid) to authenticated;

create or replace function finance_match_statement_line(p_line uuid,p_type text,p_id uuid)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare l bank_statement_lines; amount numeric(14,2); expected_side text;
begin
 if not has_perm('finance.manage') then raise exception 'finance.manage required' using errcode='42501'; end if;
 select * into l from bank_statement_lines where id=p_line and org_id=current_org_id() for update;
 if l.id is null or l.matched_id is not null or not exists(select 1 from bank_reconciliations r where r.id=l.reconciliation_id and r.org_id=l.org_id and r.status='OPEN') then raise exception 'statement line missing, closed or already matched'; end if;
 if p_type='EXPENSE' then
   select e.amount into amount from finance_expenses e where e.id=p_id and e.org_id=l.org_id and e.status='PAID'; expected_side:='DEBIT';
 elsif p_type='VENDOR_PAYMENT' then
   select p.amount into amount from vendor_payments p where p.id=p_id and p.org_id=l.org_id; expected_side:='DEBIT';
 elsif p_type='INVOICE_PAYMENT' then
   select p.amount into amount from invoice_payments p where p.id=p_id and p.org_id=l.org_id; expected_side:='CREDIT';
 else raise exception 'invalid match type'; end if;
 if amount is null then raise exception 'matching ledger transaction not found'; end if;
 if round(amount,2)<>round(case when expected_side='DEBIT' then l.debit else l.credit end,2) then raise exception 'statement amount or debit/credit direction does not match'; end if;
 update bank_statement_lines set matched_type=p_type,matched_id=p_id,matched_at=now(),matched_by=current_employee_id() where id=l.id;
 perform log_audit('finance.statement_line_matched','bank_statement_line',l.id::text,jsonb_build_object('matched_type',p_type,'matched_id',p_id));
end $$;
revoke all on function finance_match_statement_line(uuid,text,uuid) from public,anon;
grant execute on function finance_match_statement_line(uuid,text,uuid) to authenticated;

create or replace function finance_close_reconciliation(p_reconciliation uuid)
returns void language plpgsql security definer set search_path=public,pg_temp as $$
declare r bank_reconciliations; line_count int; matched_count int; movement numeric(14,2);
begin
 if not has_perm('finance.manage') then raise exception 'finance.manage required' using errcode='42501'; end if;
 select * into r from bank_reconciliations where id=p_reconciliation and org_id=current_org_id() for update;
 if r.id is null or r.status not in ('OPEN','IN_REVIEW') then raise exception 'reconciliation is not open'; end if;
 select count(*),count(*) filter(where matched_id is not null),coalesce(sum(credit-debit),0) into line_count,matched_count,movement from bank_statement_lines where reconciliation_id=r.id and org_id=r.org_id;
 if line_count=0 or line_count<>matched_count then raise exception 'all statement lines must be matched before closing'; end if;
 if round(r.opening_balance+movement,2)<>round(r.closing_balance,2) then raise exception 'statement movement does not reconcile to closing balance'; end if;
 update bank_reconciliations set status='RECONCILED',reconciled_by=current_employee_id(),reconciled_at=now() where id=r.id;
 perform log_audit('finance.reconciliation_closed','bank_reconciliation',r.id::text,jsonb_build_object('lines',line_count,'movement',movement));
end $$;
revoke all on function finance_close_reconciliation(uuid) from public,anon;
grant execute on function finance_close_reconciliation(uuid) to authenticated;

create or replace function finance_audit_ledger() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare v jsonb; v_id text; v_org uuid;
begin
 v:=case when tg_op='DELETE' then to_jsonb(old) else to_jsonb(new) end;
 v_id:=v->>'id'; v_org:=(v->>'org_id')::uuid;
 perform _audit(v_org,'finance.'||lower(tg_table_name)||'.'||lower(tg_op),tg_table_name,v_id,
   jsonb_build_object('status',v->>'status','amount',v->>'amount','reference',v->>'reference'));
 if tg_op='DELETE' then return old; else return new; end if;
end $$;
drop trigger if exists finance_invoice_payments_audit on invoice_payments;
create trigger finance_invoice_payments_audit after insert or update or delete on invoice_payments for each row execute function finance_audit_ledger();
drop trigger if exists finance_vendor_payments_audit on vendor_payments;
create trigger finance_vendor_payments_audit after insert or update or delete on vendor_payments for each row execute function finance_audit_ledger();
drop trigger if exists finance_budgets_audit on department_budgets;
create trigger finance_budgets_audit after insert or update or delete on department_budgets for each row execute function finance_audit_ledger();
drop trigger if exists finance_reconciliations_audit on bank_reconciliations;
create trigger finance_reconciliations_audit after insert or update or delete on bank_reconciliations for each row execute function finance_audit_ledger();
drop trigger if exists finance_statement_lines_audit on bank_statement_lines;
create trigger finance_statement_lines_audit after insert or update or delete on bank_statement_lines for each row execute function finance_audit_ledger();

-- Finance operators must be able to choose the org's clients/projects on invoices and cost allocations.
drop policy if exists finance_clients_read on clients;
create policy finance_clients_read on clients for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage')));
drop policy if exists finance_projects_read on projects;
create policy finance_projects_read on projects for select to authenticated using(org_id=current_org_id() and (has_perm('finance.view') or has_perm('finance.manage')));

-- Avoid duplicate budget rows when one of the optional dimensions is NULL.
create unique index if not exists department_budgets_project_unique on department_budgets(org_id,project_id,period_start,category) where department_id is null;
create unique index if not exists department_budgets_department_unique on department_budgets(org_id,department_id,period_start,category) where project_id is null;

-- Keep the SQL grant guard aligned with the application permission catalogue.

-- Keep the newest sensitive-permission rule (0014), never the older 0010 one.
create or replace function is_sensitive_permission(p text) returns boolean language sql immutable as $$
 select p like 'payroll.%' or p like 'salary.%' or p like 'finance.%'
   or p in ('roles.manage','audit.view','settings.manage','communication.moderate','communication.channel_manage',
            'teams.manage','time.approve_all','quality.manage','calendar.manage')
$$;

-- >>> 0023_integrations_channels.sql
-- =============================================================================
-- 0023 Integrations & delivery channels (Block 17)
--
-- One durable queue (delivery_outbox) for every outbound channel except email:
--   WHATSAPP · PUSH (web push) · SLACK · TEAMS · WEBHOOK
-- Rules that hold for every channel:
--   • The business record is saved first; a delivery is a separate queued row (event-first).
--   • Personal channels (WhatsApp, Push) respect each employee's per-category preference and opt-in.
--   • Organisation channels (Slack, Teams, Webhooks) receive ONLY allow-listed events, never salaries.
--   • Workers run with the service role; employees can't read or write any delivery row.
--   • Inbound webhooks (Meta Lead Ads, Razorpay, WhatsApp status) are idempotent by external id.
--   • Nothing marks a salary or invoice PAID automatically — verified events are shown for a
--     human to confirm (existing payroll/finance rules stay in force).
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. Preferences gain WhatsApp and Push channels
-- ---------------------------------------------------------------------------
alter table notification_preferences drop constraint if exists notification_preferences_channel_check;
alter table notification_preferences add constraint notification_preferences_channel_check
  check (channel in ('EMAIL','WHATSAPP','PUSH'));
-- DIGEST only makes sense for email
alter table notification_preferences drop constraint if exists notification_preferences_digest_email_only;
alter table notification_preferences add constraint notification_preferences_digest_email_only
  check (channel = 'EMAIL' or mode in ('IMMEDIATE','MUTED'));

-- Defaults when an employee hasn't chosen.
--   WhatsApp: on only for time-sensitive categories (and only after opt-in).
--   Push: on for everything (and only after the browser subscribed).
create or replace function default_channel_mode(p_channel text, p_category text) returns text language sql immutable as $$
  select case
    when p_channel = 'EMAIL' then default_email_mode(p_category)
    when p_channel = 'WHATSAPP' then case when p_category in ('APPROVALS','LEAVE','PAYROLL','ATTENDANCE','MEETINGS','SYSTEM') then 'IMMEDIATE' else 'MUTED' end
    when p_channel = 'PUSH' then 'IMMEDIATE'
    else 'MUTED' end
$$;

create or replace function channel_mode(p_employee uuid, p_channel text, p_category text) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(
    (select mode from notification_preferences where employee_id = p_employee and category = p_category and channel = p_channel),
    default_channel_mode(p_channel, p_category))
$$;

-- Map free-form notification categories onto preference categories.
create or replace function preference_category(p_category text) returns text language sql immutable as $$
  select case
    when upper(p_category) = any (notification_categories()) then upper(p_category)
    when upper(p_category) in ('WORKFLOW','SLA') then 'APPROVALS'
    when upper(p_category) in ('COMMUNICATION','MESSAGES') then 'CHAT'
    when upper(p_category) in ('FINANCE','EXPENSES') then 'APPROVALS'
    when upper(p_category) in ('CALENDAR') then 'MEETINGS'
    else 'SYSTEM' end
$$;

-- ---------------------------------------------------------------------------
-- 2. Opt-ins and subscriptions (employee-owned)
-- ---------------------------------------------------------------------------
create table whatsapp_optins (
  employee_id uuid primary key references employees(id) on delete cascade,
  org_id uuid not null references organizations(id) on delete cascade,
  phone_e164 text not null check (phone_e164 ~ '^\+[1-9][0-9]{7,14}$'),
  opted_in boolean not null default true,
  opted_in_at timestamptz not null default now(),
  opted_out_at timestamptz,
  updated_at timestamptz not null default now()
);

create table push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  endpoint text not null unique check (endpoint ~ '^https://'),
  p256dh text not null,
  auth_secret text not null,
  user_agent text,
  created_at timestamptz not null default now(),
  last_success_at timestamptz,
  revoked_at timestamptz
);
create index push_subscriptions_employee_idx on push_subscriptions(employee_id) where revoked_at is null;

-- ---------------------------------------------------------------------------
-- 3. Organisation channel settings + outbound webhook endpoints
-- ---------------------------------------------------------------------------
create or replace function org_event_keys() returns text[] language sql immutable as $$
  select array['lead.created','lead.won','employee.joined','leave.approved','payroll.approved',
               'announcement.published','task.completed','integration.failing']
$$;

create table integration_settings (
  org_id uuid not null references organizations(id) on delete cascade,
  key text not null check (key in ('slack','teams')),
  enabled boolean not null default false,
  events text[] not null default array['lead.created','lead.won','employee.joined','announcement.published','integration.failing'],
  updated_by uuid references employees(id),
  updated_at timestamptz not null default now(),
  primary key (org_id, key),
  check (events <@ org_event_keys())
);

create table webhook_endpoints (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  name text not null check (length(name) between 2 and 80),
  url text not null check (url ~ '^https://[^/@\s]+(/[^\s]*)?$' and length(url) <= 500),
  secret text not null check (length(secret) >= 32),
  events text[] not null check (array_length(events, 1) >= 1 and events <@ org_event_keys()),
  enabled boolean not null default true,
  consecutive_failures int not null default 0,
  disabled_reason text,
  last_success_at timestamptz,
  last_failure_at timestamptz,
  created_by uuid references employees(id),
  created_at timestamptz not null default now()
);
create index webhook_endpoints_org_idx on webhook_endpoints(org_id) where enabled;

-- ---------------------------------------------------------------------------
-- 4. Delivery queue (all non-email channels)
-- ---------------------------------------------------------------------------
create type delivery_channel as enum ('WHATSAPP','PUSH','SLACK','TEAMS','WEBHOOK');

create table delivery_outbox (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  channel delivery_channel not null,
  recipient_employee_id uuid references employees(id) on delete set null,
  target_ref uuid,                           -- push_subscriptions.id / webhook_endpoints.id
  event_key text not null,
  payload jsonb not null default '{}',
  status email_status not null default 'QUEUED',
  attempts int not null default 0,
  max_attempts int not null default 5 check (max_attempts between 1 and 10),
  next_attempt_at timestamptz not null default now(),
  last_error text,
  provider_message_id text,
  dedupe_key text not null,
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  unique (org_id, dedupe_key)
);
create index delivery_outbox_due_idx on delivery_outbox(next_attempt_at) where status in ('QUEUED','FAILED');
create index delivery_outbox_provider_idx on delivery_outbox(provider_message_id) where provider_message_id is not null;
create index delivery_outbox_org_channel_idx on delivery_outbox(org_id, channel, created_at desc);

create or replace function enqueue_delivery(p_org uuid, p_channel delivery_channel, p_recipient uuid, p_target uuid,
                                            p_event text, p_payload jsonb, p_dedupe text)
returns void language sql security definer set search_path = public, pg_temp as $$
  insert into delivery_outbox(org_id, channel, recipient_employee_id, target_ref, event_key, payload, dedupe_key)
  values (p_org, p_channel, p_recipient, p_target, p_event, coalesce(p_payload, '{}'), p_dedupe)
  on conflict (org_id, dedupe_key) do nothing;
$$;
revoke all on function enqueue_delivery(uuid,delivery_channel,uuid,uuid,text,jsonb,text) from public, anon, authenticated;

create or replace function claim_delivery_batch(p_limit int default 50)
returns setof delivery_outbox language sql security definer set search_path = public, pg_temp as $$
  update delivery_outbox set status = 'SENDING', attempts = attempts + 1
  where id in (
    select id from delivery_outbox
    where status in ('QUEUED','FAILED') and next_attempt_at <= now() and attempts < max_attempts
    order by next_attempt_at limit greatest(1, least(p_limit, 200)) for update skip locked)
  returning *;
$$;
revoke all on function claim_delivery_batch(int) from public, anon, authenticated;
grant execute on function claim_delivery_batch(int) to service_role;

create or replace function retry_failed_deliveries(p_channel delivery_channel default null) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare n int;
begin
  if not has_perm('settings.manage') then raise exception 'settings.manage required' using errcode='42501'; end if;
  update delivery_outbox set status = 'QUEUED', attempts = 0, next_attempt_at = now(), last_error = null
  where org_id = current_org_id() and status = 'FAILED' and (p_channel is null or channel = p_channel);
  get diagnostics n = row_count;
  perform log_audit('integration.delivery_retry', 'delivery_outbox', coalesce(p_channel::text, 'ALL'), jsonb_build_object('requeued', n));
  return n;
end $$;

-- ---------------------------------------------------------------------------
-- 5. Personal fan-out: every notification → WhatsApp / Push per preference
-- ---------------------------------------------------------------------------
create or replace function notifications_fanout() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_cat text := preference_category(new.category); s record; v_optin whatsapp_optins;
  v_payload jsonb := jsonb_build_object('title', left(new.title, 120), 'body', left(coalesce(new.body, ''), 300),
                                        'link', coalesce(new.link, '/notifications'), 'notification_id', new.id, 'category', v_cat);
begin
  -- Payroll never carries amounts outside the app: drop the body for payroll notifications.
  if v_cat = 'PAYROLL' then v_payload := v_payload || jsonb_build_object('body', 'Open VSM Ops to view it securely.'); end if;

  if channel_mode(new.recipient_id, 'PUSH', v_cat) = 'IMMEDIATE' then
    for s in select id from push_subscriptions where employee_id = new.recipient_id and revoked_at is null loop
      perform enqueue_delivery(new.org_id, 'PUSH', new.recipient_id, s.id, 'notification.' || lower(v_cat), v_payload,
                               'push:' || new.id || ':' || s.id);
    end loop;
  end if;

  select * into v_optin from whatsapp_optins where employee_id = new.recipient_id and opted_in;
  if v_optin.employee_id is not null and channel_mode(new.recipient_id, 'WHATSAPP', v_cat) = 'IMMEDIATE' then
    perform enqueue_delivery(new.org_id, 'WHATSAPP', new.recipient_id, null, 'notification.' || lower(v_cat),
                             v_payload || jsonb_build_object('to', v_optin.phone_e164), 'wa:' || new.id);
  end if;
  return new;
end $$;
create trigger notifications_fanout_trg after insert on notifications for each row execute function notifications_fanout();

-- ---------------------------------------------------------------------------
-- 6. Organisation fan-out: allow-listed events → Slack / Teams / Webhooks
-- ---------------------------------------------------------------------------
create or replace function emit_org_event(p_org uuid, p_event text, p_payload jsonb, p_dedupe text)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare st integration_settings; ep record;
  v_payload jsonb := coalesce(p_payload, '{}') || jsonb_build_object('event', p_event, 'occurred_at', now());
begin
  if not (p_event = any (org_event_keys())) then raise exception 'event % is not allow-listed', p_event; end if;
  -- Defence in depth: organisation channels must never carry money amounts.
  v_payload := v_payload - 'amount' - 'net_amount' - 'gross_amount' - 'salary' - 'base_monthly';
  for st in select * from integration_settings where org_id = p_org and enabled and p_event = any (events) loop
    perform enqueue_delivery(p_org, upper(st.key)::delivery_channel, null, null, p_event, v_payload, st.key || ':' || p_dedupe);
  end loop;
  for ep in select id from webhook_endpoints where org_id = p_org and enabled and p_event = any (events) loop
    perform enqueue_delivery(p_org, 'WEBHOOK', null, ep.id, p_event, v_payload, 'wh:' || ep.id || ':' || p_dedupe);
  end loop;
end $$;
revoke all on function emit_org_event(uuid,text,jsonb,text) from public, anon, authenticated;

create or replace function org_events_from_leads() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'INSERT' and new.duplicate_of is null then
    perform emit_org_event(new.org_id, 'lead.created', jsonb_build_object('lead_id', new.id, 'name', new.name,
      'company', new.company, 'service', new.service_interest, 'source', new.source, 'link', '/leads/' || new.id), 'lead.created:' || new.id);
  elsif tg_op = 'UPDATE' and new.status = 'WON' and old.status <> 'WON' then
    perform emit_org_event(new.org_id, 'lead.won', jsonb_build_object('lead_id', new.id, 'name', new.name, 'company', new.company,
      'link', '/leads/' || new.id), 'lead.won:' || new.id);
  end if;
  return new;
end $$;
create trigger org_events_leads after insert or update on leads for each row execute function org_events_from_leads();

create or replace function org_events_from_employees() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform emit_org_event(new.org_id, 'employee.joined', jsonb_build_object('employee_id', new.id, 'name', new.full_name,
    'designation', new.designation, 'joining_date', new.joining_date), 'employee.joined:' || new.id);
  return new;
end $$;
create trigger org_events_employees after insert on employees for each row execute function org_events_from_employees();

create or replace function org_events_from_leave() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_name text;
begin
  if new.status = 'APPROVED' and old.status <> 'APPROVED' then
    select full_name into v_name from employees where id = new.employee_id;
    -- Who is away and when — never the reason or the leave type.
    perform emit_org_event(new.org_id, 'leave.approved', jsonb_build_object('name', v_name, 'from', new.start_date,
      'to', new.end_date, 'half_day', new.half_day), 'leave.approved:' || new.id);
  end if;
  return new;
end $$;
create trigger org_events_leave after update on leave_requests for each row execute function org_events_from_leave();

create or replace function org_events_from_payroll() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.status = 'APPROVED' and old.status <> 'APPROVED' then
    perform emit_org_event(new.org_id, 'payroll.approved', jsonb_build_object('run_id', new.id,
      'period_start', new.period_start, 'period_end', new.period_end,
      'employees', (select count(*) from payroll_entries where run_id = new.id)), 'payroll.approved:' || new.id);
  end if;
  return new;
end $$;
create trigger org_events_payroll after update on payroll_runs for each row execute function org_events_from_payroll();

create or replace function org_events_from_announcements() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.audience = 'ALL' then   -- department/project announcements stay internal
    perform emit_org_event(new.org_id, 'announcement.published', jsonb_build_object('announcement_id', new.id,
      'title', new.title, 'link', '/announcements'), 'announcement:' || new.id);
  end if;
  return new;
end $$;
create trigger org_events_announcements after insert on company_announcements for each row execute function org_events_from_announcements();

create or replace function org_events_from_tasks() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_name text;
begin
  if new.status = 'COMPLETED' and old.status <> 'COMPLETED' then
    select full_name into v_name from employees where id = new.assignee_id;
    perform emit_org_event(new.org_id, 'task.completed', jsonb_build_object('task_id', new.id, 'title', new.title,
      'assignee', v_name, 'quality', new.quality_score), 'task.completed:' || new.id);
  end if;
  return new;
end $$;
create trigger org_events_tasks after update on tasks for each row execute function org_events_from_tasks();

-- Integration failing 3 times in a row → one alert per failure streak.
create or replace function org_events_from_integration_status() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.failure_count = 3 and coalesce(old.failure_count, 0) < 3 and new.key not in ('slack','teams','webhooks') then
    perform emit_org_event(new.org_id, 'integration.failing', jsonb_build_object('integration', new.key,
      'error', left(new.last_error, 200), 'link', '/settings/integrations'),
      'integration.failing:' || new.key || ':' || to_char(new.last_failure_at, 'YYYYMMDDHH24MI'));
  end if;
  return new;
end $$;
create trigger org_events_integration after insert or update on integration_status for each row execute function org_events_from_integration_status();

-- ---------------------------------------------------------------------------
-- 7. Inbound webhooks (Meta Lead Ads, Razorpay, WhatsApp delivery status)
-- ---------------------------------------------------------------------------
create table inbound_webhook_events (
  id uuid primary key default gen_random_uuid(),
  org_id uuid references organizations(id) on delete cascade,
  provider text not null check (provider in ('META_LEADS','RAZORPAY','WHATSAPP')),
  external_id text not null,
  event_type text not null,
  payload jsonb not null,
  status text not null default 'RECEIVED' check (status in ('RECEIVED','PROCESSED','IGNORED','FAILED')),
  error text,
  match_kind text check (match_kind in ('INVOICE','PAYROLL_ENTRY','LEAD','DELIVERY')),
  match_id uuid,
  received_at timestamptz not null default now(),
  processed_at timestamptz,
  unique (provider, external_id)
);
create index inbound_events_org_idx on inbound_webhook_events(org_id, provider, received_at desc);

-- Campaign leads (Meta Lead Ads) → CRM. Service role only. Same dedupe as website intake.
create or replace function ingest_campaign_lead(p_org_slug text, p jsonb) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_org uuid; v_lead leads; r record;
begin
  select id into v_org from organizations where slug = p_org_slug;
  if v_org is null then raise exception 'unknown organization'; end if;
  insert into leads(org_id, name, email, phone, company, service_interest, description, source, source_detail)
  values (v_org, left(coalesce(nullif(p->>'name',''), 'Meta lead'), 200), nullif(lower(trim(p->>'email')),''),
          nullif(p->>'phone',''), nullif(p->>'company',''), nullif(p->>'service',''), left(p->>'message', 5000),
          'CAMPAIGN', left('Meta Lead Ads · form ' || coalesce(p->>'form_id','?') || coalesce(' · ad ' || (p->>'ad_id'), ''), 300))
  returning * into v_lead;
  for r in select e.id from employees e where e.org_id = v_org and e.status <> 'EXITED'
           and (e.role = 'SUPER_ADMIN' or exists (select 1 from role_permissions rp where rp.org_id = v_org and rp.role = e.role and rp.permission = 'crm.assign'))
  loop
    perform notify(v_org, r.id, 'CRM', 'New campaign lead: ' || v_lead.name, coalesce(v_lead.service_interest, 'Meta Lead Ads'),
                   '/leads/' || v_lead.id, 'lead:' || v_lead.id);
  end loop;
  return jsonb_build_object('lead_id', v_lead.id, 'duplicate', v_lead.duplicate_of is not null, 'org_id', v_org);
end $$;
revoke all on function ingest_campaign_lead(text,jsonb) from public, anon, authenticated;
grant execute on function ingest_campaign_lead(text,jsonb) to service_role;

-- ---------------------------------------------------------------------------
-- 8. RLS
-- ---------------------------------------------------------------------------
alter table whatsapp_optins enable row level security;
alter table push_subscriptions enable row level security;
alter table integration_settings enable row level security;
alter table webhook_endpoints enable row level security;
alter table delivery_outbox enable row level security;
alter table inbound_webhook_events enable row level security;

create policy wa_own on whatsapp_optins for all to authenticated
  using (employee_id = current_employee_id())
  with check (employee_id = current_employee_id() and org_id = current_org_id());
create policy wa_admin_read on whatsapp_optins for select to authenticated
  using (org_id = current_org_id() and has_perm('settings.manage'));

create policy push_own on push_subscriptions for all to authenticated
  using (employee_id = current_employee_id())
  with check (employee_id = current_employee_id() and org_id = current_org_id());

create policy is_settings_admin on integration_settings for all to authenticated
  using (org_id = current_org_id() and has_perm('settings.manage'))
  with check (org_id = current_org_id() and has_perm('settings.manage'));

create policy webhooks_admin on webhook_endpoints for all to authenticated
  using (org_id = current_org_id() and has_perm('settings.manage'))
  with check (org_id = current_org_id() and has_perm('settings.manage'));
-- The signing secret is shown once at creation; afterwards nobody reads it through the API.
-- (A column revoke is ignored while a table-level SELECT exists, so re-grant column by column.)
revoke select on webhook_endpoints from authenticated, anon;
grant select (id, org_id, name, url, events, enabled, consecutive_failures, disabled_reason,
              last_success_at, last_failure_at, created_by, created_at) on webhook_endpoints to authenticated;

create policy delivery_admin_read on delivery_outbox for select to authenticated
  using (org_id = current_org_id() and has_perm('settings.manage'));

create policy inbound_admin_read on inbound_webhook_events for select to authenticated
  using (org_id = current_org_id() and (has_perm('settings.manage') or (provider = 'RAZORPAY' and has_perm('finance.view'))));

-- Audit configuration changes on organisation channels
create or replace function audit_integration_config() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v jsonb := to_jsonb(coalesce(new, old));
begin
  perform _audit((v->>'org_id')::uuid, 'integration.config.' || lower(tg_op), tg_table_name,
    coalesce(v->>'id', v->>'key'), jsonb_build_object('enabled', v->'enabled', 'events', v->'events', 'name', v->'name'));
  return coalesce(new, old);
end $$;
create trigger audit_integration_settings after insert or update or delete on integration_settings for each row execute function audit_integration_config();
create trigger audit_webhook_endpoints after insert or update or delete on webhook_endpoints for each row execute function audit_integration_config();

-- >>> 0024_block18_people_teams_live.sql
-- =============================================================================
-- VSM Growth Operations — 0024 Block 18
--   1. Exactly one Super Admin per organisation, protected from removal by anyone using the API
--   2. Automatic employee IDs (VSM-0001, VSM-0002 …)
--   3. Company posts (designations) with department, default role, team and responsibilities
--   4. SEO / Editing / Developers teams, each with a linked chat group kept in sync
--   5. Demo-employee flag, password-reset permission and audit
--   6. Chat inbox: unread summary, mark-read clears chat notifications; category fix
--   7. Live sync: more tables in the realtime publication
-- Idempotent: safe to run more than once.
-- =============================================================================

-- 1 ---------------------------------------------------------------------------
-- "Owner session" = SQL Editor / psql as postgres with no end-user JWT. The app (authenticator →
-- authenticated / service_role) can never pass this check, even through SECURITY DEFINER functions,
-- because session_user stays 'authenticator'.
create or replace function is_owner_session() returns boolean language sql stable as $$
  select auth.uid() is null and session_user in ('postgres', 'supabase_admin')
     and coalesce(nullif(current_setting('role', true), ''), 'none') in ('none', 'postgres', 'supabase_admin')
$$;
revoke all on function is_owner_session() from public, anon, authenticated, service_role;

do $$
begin
  if exists (select 1 from employees where role = 'SUPER_ADMIN' and status <> 'EXITED' group by org_id having count(*) > 1) then
    raise notice 'More than one active Super Admin exists in an organisation; one_super_admin index NOT created. Demote extras in the SQL Editor and re-run.';
  elsif not exists (select 1 from pg_indexes where indexname = 'one_super_admin_per_org') then
    create unique index one_super_admin_per_org on employees(org_id) where role = 'SUPER_ADMIN' and status <> 'EXITED';
  end if;
end $$;

create or replace function protect_super_admin() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if is_owner_session() then return coalesce(new, old); end if;   -- break-glass from the SQL Editor only
  if tg_op = 'INSERT' then
    if new.role = 'SUPER_ADMIN' and exists (select 1 from employees where org_id = new.org_id and role = 'SUPER_ADMIN' and status <> 'EXITED') then
      raise exception 'This organisation already has its Super Admin. There can only be one.' using errcode = '42501';
    end if;
    return new;
  end if;
  if tg_op = 'DELETE' then
    if old.role = 'SUPER_ADMIN' then raise exception 'The Super Admin cannot be deleted.' using errcode = '42501'; end if;
    return old;
  end if;
  -- UPDATE
  if new.role = 'SUPER_ADMIN' and old.role <> 'SUPER_ADMIN' then
    raise exception 'Super Admin cannot be granted from the app. There is only one.' using errcode = '42501';
  end if;
  if old.role = 'SUPER_ADMIN' then
    if new.role <> 'SUPER_ADMIN' then raise exception 'The Super Admin role cannot be removed or changed.' using errcode = '42501'; end if;
    if new.status <> old.status and new.status in ('EXITED', 'NOTICE') then
      raise exception 'The Super Admin cannot be deactivated.' using errcode = '42501';
    end if;
    if new.user_id is distinct from old.user_id then raise exception 'The Super Admin login cannot be relinked.' using errcode = '42501'; end if;
    if new.official_email <> old.official_email and current_employee_id() is distinct from old.id then
      raise exception 'Only the Super Admin can change their own email.' using errcode = '42501';
    end if;
    if new.manager_id is not null then new.manager_id := null; end if;    -- nobody "manages" the Super Admin
  end if;
  return new;
end $$;
drop trigger if exists employees_protect_sa on employees;
create trigger employees_protect_sa before insert or update or delete on employees for each row execute function protect_super_admin();

-- Super Admin overrides can never be used to restrict them either.
create or replace function block_sa_overrides() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if exists (select 1 from employees where id = new.employee_id and role = 'SUPER_ADMIN') and not is_owner_session() then
    raise exception 'Super Admin permissions cannot be overridden.' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists overrides_block_sa on employee_permission_overrides;
create trigger overrides_block_sa before insert or update on employee_permission_overrides for each row execute function block_sa_overrides();

-- The Super Admin's login cannot be deleted through the Auth API either.
create or replace function protect_super_admin_auth_user() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if exists (select 1 from public.employees where user_id = old.id and role = 'SUPER_ADMIN') and not public.is_owner_session() then
    raise exception 'The Super Admin login cannot be deleted.' using errcode = '42501';
  end if;
  return old;
end $$;
do $$
begin
  execute 'drop trigger if exists protect_sa_auth_user on auth.users';
  execute 'create trigger protect_sa_auth_user before delete on auth.users for each row execute function public.protect_super_admin_auth_user()';
exception when insufficient_privilege then
  raise notice 'Could not add the auth.users guard (insufficient privilege); employees-level protection is still active.';
end $$;

-- 2 ---------------------------------------------------------------------------
create or replace function next_employee_code(p_org uuid) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select 'VSM-' || lpad((coalesce(max(nullif(regexp_replace(employee_code, '\D', '', 'g'), '')::int), 0) + 1)::text, 4, '0')
  from employees where org_id = p_org and employee_code ~ '^VSM-\d+$'
$$;
grant execute on function next_employee_code(uuid) to authenticated;

create or replace function assign_employee_code() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.employee_code is null or btrim(new.employee_code) = '' then
    perform pg_advisory_xact_lock(hashtext('employee_code:' || new.org_id::text));
    new.employee_code := next_employee_code(new.org_id);
  else
    new.employee_code := upper(btrim(new.employee_code));
  end if;
  return new;
end $$;
drop trigger if exists employees_assign_code on employees;
create trigger employees_assign_code before insert on employees for each row execute function assign_employee_code();

-- 3 ---------------------------------------------------------------------------
alter table employees add column if not exists is_demo boolean not null default false;
alter table org_teams add column if not exists chat_channel_id uuid references chat_channels(id) on delete set null;
alter table org_teams add column if not exists team_key text;
create unique index if not exists org_teams_key_idx on org_teams(org_id, team_key) where team_key is not null;

create table if not exists designations (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  title text not null check (length(title) between 2 and 80),
  department_id uuid references departments(id) on delete set null,
  default_role app_role not null default 'EMPLOYEE',
  team_key text,
  team_role text not null default 'MEMBER' check (team_role in ('LEAD','MANAGER','MEMBER')),
  reports_to text,
  responsibilities text[] not null default '{}',
  kpis text[] not null default '{}',
  sort int not null default 100,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (org_id, title)
);
alter table designations enable row level security;
drop policy if exists designations_read on designations;
create policy designations_read on designations for select to authenticated using (org_id = current_org_id());
drop policy if exists designations_manage on designations;
create policy designations_manage on designations for all to authenticated
  using (org_id = current_org_id() and has_perm('people.manage'))
  with check (org_id = current_org_id() and has_perm('people.manage') and default_role <> 'SUPER_ADMIN');

-- Company structure for VSM Growth / VSM Scholars. Safe to call again — it only adds what is missing.
create or replace function seed_vsm_structure(p_org uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_owner uuid; t record; v_team uuid; v_chan uuid;
begin
  select id into v_owner from employees where org_id = p_org and role = 'SUPER_ADMIN' and status <> 'EXITED' limit 1;

  insert into role_permissions(org_id, role, permission)
  select p_org, r::app_role, 'people.reset_password' from unnest(array['ADMIN','HR_MANAGER']) r on conflict do nothing;

  insert into departments(org_id, name)
  select p_org, d from unnest(array['Management','Human Resources','SEO','Content & Editing','Development','Sales','Accounts','Training (VSM Scholars)']) d
  on conflict (org_id, name) do nothing;

  insert into designations(org_id, title, department_id, default_role, team_key, team_role, reports_to, responsibilities, kpis, sort)
  select p_org, x.title, (select id from departments where org_id = p_org and name = x.dept), x.role::app_role, x.team, x.trole, x.reports,
         x.resp, x.kpis, x.sort
  from (values
    ('Founder & CEO','Management','SUPER_ADMIN',null,'MEMBER',null,
      array['Company direction, clients and final approvals'], array['Revenue','Client retention'], 1),
    ('Co-Founder','Management','ADMIN',null,'MEMBER','Founder & CEO',
      array['Operations, delivery and growth'], array['Delivery on time','Team utilisation'], 2),
    ('HR Manager','Human Resources','HR_MANAGER',null,'MEMBER','Co-Founder',
      array['Hiring and onboarding','Attendance, leave and payroll inputs','Policies, letters and exits'],
      array['Time to hire','Attendance compliance','Payroll on time'], 10),
    ('Operations Manager','Management','OPERATIONS_MANAGER',null,'MEMBER','Co-Founder',
      array['Daily operations','Approvals and SLAs','Client delivery tracking'], array['SLA breaches','Overdue tasks'], 11),
    ('SEO Manager','SEO','DEPARTMENT_MANAGER','seo','LEAD','Co-Founder',
      array['SEO strategy per client','Assign and review SEO tasks','Monthly client SEO reports'],
      array['Keyword rankings','Organic traffic growth','Report on time'], 20),
    ('SEO Executive','SEO','EMPLOYEE','seo','MEMBER','SEO Manager',
      array['Keyword research and on-page SEO','Technical audits and fixes','Off-page / backlinks and Google Business Profile','Daily update with work done'],
      array['Tasks closed on time','Pages optimised','Backlinks built','Ranking movement'], 21),
    ('Content Writer','Content & Editing','EMPLOYEE','editing','MEMBER','Editing Lead',
      array['Blogs, captions and website copy (Hinglish/English)'], array['Pieces delivered','Revisions per piece'], 30),
    ('Editing Lead','Content & Editing','TEAM_LEAD','editing','LEAD','Co-Founder',
      array['Reel and video pipeline','Quality checks before client delivery'], array['On-time delivery','First-pass approval rate'], 31),
    ('Video Editor','Content & Editing','EMPLOYEE','editing','MEMBER','Editing Lead',
      array['Reels and YouTube edits','Motion graphics and captions','Upload-ready exports'], array['Videos delivered','Revisions per video'], 32),
    ('Graphic Designer','Content & Editing','EMPLOYEE','editing','MEMBER','Editing Lead',
      array['Posts, carousels and brand creatives'], array['Creatives delivered','Revisions per creative'], 33),
    ('Tech Lead','Development','TEAM_LEAD','developers','LEAD','Co-Founder',
      array['Architecture and code reviews','Deployments and hosting'], array['Release on time','Production incidents'], 40),
    ('Web Developer','Development','EMPLOYEE','developers','MEMBER','Tech Lead',
      array['Client websites (WordPress / Next.js)','Speed, SEO-ready markup and bug fixes'], array['Tickets closed','Page speed score'], 41),
    ('Social Media Manager','Content & Editing','EMPLOYEE','editing','MEMBER','Editing Lead',
      array['Content calendars, posting and community'], array['Posts on schedule','Engagement rate'], 50),
    ('Sales Executive','Sales','SALES_EXECUTIVE',null,'MEMBER','Co-Founder',
      array['Lead follow-up in CRM','Proposals and closures'], array['Leads contacted','Conversions'], 60),
    ('Course Counsellor','Training (VSM Scholars)','EMPLOYEE',null,'MEMBER','Co-Founder',
      array['Student enquiries and admissions'], array['Admissions','Follow-up time'], 70),
    ('Trainer','Training (VSM Scholars)','EMPLOYEE',null,'MEMBER','Co-Founder',
      array['Batches for Digital Marketing, Graphic Design, Video Editing'], array['Batch completion','Student feedback'], 71),
    ('Accounts Executive','Accounts','EMPLOYEE',null,'MEMBER','Co-Founder',
      array['Invoices, expenses and reconciliation'], array['Receivables days','Reconciliation on time'], 80),
    ('Intern','Content & Editing','INTERN',null,'MEMBER','Editing Lead',
      array['Learning tasks assigned by the team lead'], array['Tasks completed'], 90)
  ) as x(title, dept, role, team, trole, reports, resp, kpis, sort)
  on conflict (org_id, title) do nothing;

  for t in select * from (values ('seo','SEO Team','SEO','SEO execution, audits and client reporting'),
                                 ('editing','Editing Team','Content & Editing','Reels, videos, design and content'),
                                 ('developers','Developers Team','Development','Websites, web apps and hosting')) as v(key, name, dept, descr) loop
    select id, chat_channel_id into v_team, v_chan from org_teams where org_id = p_org and (team_key = t.key or name = t.name) limit 1;
    if v_team is null then
      insert into org_teams(org_id, department_id, name, description, team_key, created_by)
      values (p_org, (select id from departments where org_id = p_org and name = t.dept), t.name, t.descr, t.key, v_owner)
      returning id into v_team;
    else
      update org_teams set team_key = coalesce(team_key, t.key) where id = v_team;
    end if;
    if v_chan is null and v_owner is not null then
      insert into chat_channels(org_id, name, description, channel_type, created_by)
      values (p_org, t.name, t.descr || ' · team group', 'GROUP', v_owner) returning id into v_chan;
      update org_teams set chat_channel_id = v_chan where id = v_team;
      insert into chat_channel_members(channel_id, employee_id, member_role) values (v_chan, v_owner, 'OWNER') on conflict do nothing;
      insert into chat_channel_members(channel_id, employee_id)
        select v_chan, m.employee_id from org_team_members m where m.team_id = v_team on conflict do nothing;
    end if;
  end loop;
end $$;
revoke all on function seed_vsm_structure(uuid) from public, anon, authenticated;

-- Team membership → chat group membership (join and leave automatically).
create or replace function sync_team_chat() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_chan uuid;
begin
  select chat_channel_id into v_chan from org_teams where id = coalesce(new.team_id, old.team_id);
  if v_chan is null then return coalesce(new, old); end if;
  if tg_op = 'INSERT' then
    insert into chat_channel_members(channel_id, employee_id, member_role)
    values (v_chan, new.employee_id, case when new.member_role = 'LEAD' then 'MODERATOR' else 'MEMBER' end) on conflict do nothing;
  elsif tg_op = 'DELETE' then
    delete from chat_channel_members where channel_id = v_chan and employee_id = old.employee_id and member_role <> 'OWNER';
  end if;
  return coalesce(new, old);
end $$;
drop trigger if exists team_members_chat_sync on org_team_members;
create trigger team_members_chat_sync after insert or delete on org_team_members for each row execute function sync_team_chat();

-- Post → department + team, as per the company workflow (only fills what is empty / missing).
create or replace function apply_designation_dept() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_dept uuid;
begin
  if new.designation is not null and new.department_id is null then
    select department_id into v_dept from designations where org_id = new.org_id and lower(title) = lower(new.designation) and is_active;
    new.department_id := v_dept;
  end if;
  return new;
end $$;
drop trigger if exists employees_apply_designation_dept on employees;
create trigger employees_apply_designation_dept before insert or update of designation on employees
  for each row execute function apply_designation_dept();

create or replace function apply_designation() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare d designations; v_team uuid;
begin
  if new.designation is null or new.status = 'EXITED' then return new; end if;
  if tg_op = 'UPDATE' and new.designation is not distinct from old.designation then return new; end if;
  select * into d from designations where org_id = new.org_id and lower(title) = lower(new.designation) and is_active;
  if d.id is null or d.team_key is null then return new; end if;
  select id into v_team from org_teams where org_id = new.org_id and team_key = d.team_key and is_active;
  if v_team is null then return new; end if;
  insert into org_team_members(org_id, team_id, employee_id, member_role) values (new.org_id, v_team, new.id, d.team_role)
  on conflict (team_id, employee_id) do update set member_role = excluded.member_role;
  if d.team_role = 'LEAD' then update org_teams set lead_employee_id = new.id where id = v_team and lead_employee_id is null; end if;
  return new;
end $$;
drop trigger if exists employees_apply_designation on employees;
create trigger employees_apply_designation after insert or update of designation on employees for each row execute function apply_designation();

-- New organisations get the structure as soon as their Super Admin exists.
create or replace function seed_structure_on_sa() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then perform seed_vsm_structure(new.org_id); end if;
  return new;
end $$;
drop trigger if exists employees_seed_structure on employees;
create trigger employees_seed_structure after insert on employees for each row execute function seed_structure_on_sa();

do $$ declare o record; begin
  for o in select id from organizations loop perform seed_vsm_structure(o.id); end loop;
end $$;

-- 5 ---------------------------------------------------------------------------
create or replace function is_sensitive_permission(p text) returns boolean language sql immutable as $$
 select p like 'payroll.%' or p like 'salary.%' or p like 'finance.%'
   or p in ('roles.manage','audit.view','settings.manage','communication.moderate','communication.channel_manage',
            'teams.manage','time.approve_all','quality.manage','calendar.manage','people.reset_password')
$$;
insert into role_permissions(org_id, role, permission)
select o.id, r.role::app_role, 'people.reset_password' from organizations o cross join (values ('ADMIN'), ('HR_MANAGER')) r(role)
on conflict do nothing;

-- Who may reset whose password. Nobody resets the Super Admin (they use "Forgot password" themselves),
-- nobody resets someone at or above their own level, and you use the normal flow for yourself.
create or replace function can_reset_password(p_target uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((
    select t.role <> 'SUPER_ADMIN' and t.org_id = current_org_id() and t.id <> current_employee_id()
       and t.status <> 'EXITED' and has_perm('people.reset_password')
       and (current_role_name() = 'SUPER_ADMIN' or role_level(t.role) < my_level())
    from employees t where t.id = p_target), false)
$$;
grant execute on function can_reset_password(uuid) to authenticated;

-- 6 ---------------------------------------------------------------------------
create or replace function preference_category(p_category text) returns text language sql immutable as $$
  select case
    when upper(p_category) = any (notification_categories()) then upper(p_category)
    when upper(p_category) in ('WORKFLOW','SLA','FINANCE','EXPENSES') then 'APPROVALS'
    when upper(p_category) in ('COMMUNICATION','MESSAGES','CHAT_MESSAGE','CHAT_MENTION') or upper(p_category) like 'CHAT%' then 'CHAT'
    when upper(p_category) like 'ANNOUNCEMENT%' then 'ANNOUNCEMENTS'
    when upper(p_category) in ('CALENDAR') or upper(p_category) like 'MEETING%' then 'MEETINGS'
    else 'SYSTEM' end
$$;

create or replace function chat_unread_summary()
returns table(channel_id uuid, unread int, last_message_at timestamptz)
language sql stable security definer set search_path = public, pg_temp as $$
  select m.channel_id,
         (select count(*)::int from chat_messages x where x.channel_id = m.channel_id and x.deleted_at is null
            and x.author_id <> m.employee_id and x.created_at > coalesce(m.last_read_at, m.joined_at)),
         (select max(created_at) from chat_messages x where x.channel_id = m.channel_id and x.deleted_at is null)
  from chat_channel_members m join chat_channels c on c.id = m.channel_id and c.archived_at is null
  where m.employee_id = current_employee_id()
$$;
grant execute on function chat_unread_summary() to authenticated;

create or replace function mark_chat_read(p_channel uuid) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); n int;
begin
  update chat_channel_members set last_read_at = now() where channel_id = p_channel and employee_id = v_me;
  if not found then raise exception 'not a member of this conversation' using errcode = '42501'; end if;
  update notifications set read_at = now()
   where recipient_id = v_me and read_at is null and category like 'CHAT%' and link = '/chat/' || p_channel::text;
  get diagnostics n = row_count;
  return n;
end $$;
grant execute on function mark_chat_read(uuid) to authenticated;

-- 7 ---------------------------------------------------------------------------
do $$ declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['attendance_events','tasks','leave_requests','attendance_corrections','workflow_approval_cases','chat_messages'] loop
      if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

-- >>> 0025_attendance_today.sql
-- =============================================================================
-- 0025 — One source of truth for "today's punches".
-- record_attendance() decides with the organisation's timezone; the screens now read through the
-- SAME definition, so the clock can never show "Not clocked in" while the button says "Already clocked in".
-- =============================================================================
create or replace function attendance_day_start(p_org uuid) returns timestamptz
language sql stable security definer set search_path = public, pg_temp as $$
  select (date_trunc('day', now() at time zone tz)) at time zone tz
  from (select coalesce((select timezone from organizations where id = p_org), 'Asia/Kolkata') tz) x
$$;
grant execute on function attendance_day_start(uuid) to authenticated;

create or replace function my_attendance_today()
returns table(event_type attendance_event_type, occurred_at timestamptz, source text)
language sql stable security definer set search_path = public, pg_temp as $$
  select a.event_type, a.occurred_at, a.source from attendance_events a
  where a.employee_id = current_employee_id() and a.occurred_at >= attendance_day_start(current_org_id())
  order by a.occurred_at, a.created_at
$$;
grant execute on function my_attendance_today() to authenticated;

-- Friendlier, state-aware messages (same rules as before).
create or replace function record_attendance(p_type attendance_event_type, p_source text default 'WEB')
returns attendance_events language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_emp uuid := current_employee_id();
  v_org uuid := current_org_id();
  v_last attendance_events;
  v_row attendance_events;
begin
  if v_emp is null then raise exception 'Your login is not linked to an active employee profile.' using errcode='42501'; end if;
  if p_source not in ('WEB','MOBILE') then raise exception 'invalid source'; end if;
  perform pg_advisory_xact_lock(hashtext(v_emp::text));
  select * into v_last from attendance_events
   where employee_id = v_emp and occurred_at >= attendance_day_start(v_org)
   order by occurred_at desc, created_at desc limit 1;

  if v_last.id is not null and now() - v_last.created_at < interval '30 seconds' then
    raise exception 'Saved a moment ago — wait a few seconds before the next punch.' using errcode='P0001';
  end if;
  if p_type = 'CLOCK_IN' and v_last.id is not null and v_last.event_type <> 'CLOCK_OUT' then
    raise exception 'You are already clocked in (since %).', to_char(v_last.occurred_at at time zone
      coalesce((select timezone from organizations where id = v_org), 'Asia/Kolkata'), 'HH24:MI') using errcode='P0001';
  elsif p_type = 'CLOCK_OUT' and (v_last.id is null or v_last.event_type not in ('CLOCK_IN','BREAK_END')) then
    if v_last.event_type = 'BREAK_START' then raise exception 'End your break before clocking out.' using errcode='P0001'; end if;
    raise exception 'You are not clocked in.' using errcode='P0001';
  elsif p_type = 'BREAK_START' and (v_last.id is null or v_last.event_type not in ('CLOCK_IN','BREAK_END')) then
    raise exception 'Clock in before starting a break.' using errcode='P0001';
  elsif p_type = 'BREAK_END' and (v_last.id is null or v_last.event_type <> 'BREAK_START') then
    raise exception 'No break in progress.' using errcode='P0001';
  end if;

  insert into attendance_events(org_id, employee_id, event_type, occurred_at, source, created_by)
  values (v_org, v_emp, p_type, date_trunc('second', now()), p_source, v_emp)
  returning * into v_row;
  return v_row;
end $$;

-- >>> 0026_activity_profile.sql
-- =============================================================================
-- 0026 — Employee activity timeline (profile → Activity) and a compact "who am I" for the profile menu.
-- Visible to: the employee themself, their managers (team), HR (people.manage) and auditors (audit.view).
-- Shows WHAT happened and WHEN — never audit metadata (it can hold personal or salary fields).
-- =============================================================================
create or replace function employee_activity(p_emp uuid, p_limit int default 60)
returns table(at timestamptz, kind text, title text, detail text, actor text)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from employees where id = p_emp and org_id = current_org_id()) then return; end if;
  if not (p_emp = current_employee_id() or has_perm('audit.view') or has_perm('people.manage') or is_in_my_team(p_emp)) then
    raise exception 'You can''t view this person''s activity.' using errcode = '42501';
  end if;
  return query
  select * from (
    select a.created_at, 'AUDIT'::text, initcap(replace(replace(a.action, '.', ' · '), '_', ' ')),
           a.entity || coalesce(' ' || left(a.entity_id, 8), ''), coalesce(x.full_name, 'System')
      from audit_events a left join employees x on x.id = a.actor_employee_id
     where a.org_id = current_org_id() and (a.actor_employee_id = p_emp or (a.entity = 'employee' and a.entity_id = p_emp::text))
    union all
    select e.occurred_at, 'ATTENDANCE', initcap(replace(e.event_type::text, '_', ' ')), e.source, null
      from attendance_events e where e.employee_id = p_emp and e.occurred_at > now() - interval '45 days'
    union all
    select t.completed_at, 'TASK', 'Completed task', t.title, null
      from tasks t where t.assignee_id = p_emp and t.completed_at is not null
    union all
    select l.created_at, 'LEAVE', 'Leave ' || lower(l.status::text), lt.name || ' · ' || l.start_date || ' → ' || l.end_date, null
      from leave_requests l join leave_types lt on lt.id = l.leave_type_id where l.employee_id = p_emp
  ) feed
  order by 1 desc
  limit least(greatest(p_limit, 1), 200);
end $$;
grant execute on function employee_activity(uuid, int) to authenticated;

-- Live sync for the Operations Center CRM tile.
do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'leads') then
    alter publication supabase_realtime add table public.leads;
  end if;
end $$;

-- >>> 0027_block19_hardening.sql
-- =============================================================================
-- 0027 · Block 19 — hardening: app error log, auth rate-limit helper, housekeeping.
-- =============================================================================
create table if not exists app_errors (
  id bigint generated always as identity primary key,
  occurred_at timestamptz not null default now(),
  kind text not null default 'SERVER' check (kind in ('SERVER','CLIENT','ACTION','CRON')),
  path text check (length(path) <= 300),
  method text check (length(method) <= 10),
  message text not null check (length(message) <= 1000),
  digest text check (length(digest) <= 100),
  stack text check (length(stack) <= 4000)
);
create index if not exists app_errors_time_idx on app_errors(occurred_at desc);
alter table app_errors enable row level security;
drop policy if exists app_errors_read on app_errors;
create policy app_errors_read on app_errors for select to authenticated using (has_perm('settings.manage'));
revoke insert, update, delete on app_errors from authenticated;

-- One call for route handlers: returns true when the caller is still within the limit.
create or replace function auth_rate_ok(p_kind text, p_key text, p_limit int, p_window_seconds int)
returns boolean language sql security definer set search_path = public, pg_temp as $$
  select hit_rate_limit(left(p_kind || ':' || coalesce(p_key, '?'), 200), p_limit, p_window_seconds)
$$;
revoke all on function auth_rate_ok(text, text, int, int) from public, anon, authenticated;

-- Daily housekeeping, called by the cron route (service role).
create or replace function ops_housekeeping() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare a int; b int;
begin
  delete from app_errors where occurred_at < now() - interval '30 days'; get diagnostics a = row_count;
  delete from rate_limits where window_start < now() - interval '1 day'; get diagnostics b = row_count;
  return jsonb_build_object('errors_pruned', a, 'rate_limits_pruned', b);
end $$;
revoke all on function ops_housekeeping() from public, anon, authenticated;

-- >>> 0028_block20_field_attendance.sql
-- =============================================================================
-- 0028 · Block 20 — field attendance: office geofences, selfie-on-punch, offline punches, review of flagged punches.
-- =============================================================================
create table if not exists attendance_settings (
  org_id uuid primary key references organizations(id) on delete cascade,
  geofence_mode text not null default 'WARN' check (geofence_mode in ('OFF','WARN','ENFORCE')),
  selfie_mode text not null default 'OFF' check (selfie_mode in ('OFF','OPTIONAL','REQUIRED')),
  require_location boolean not null default false,
  allow_offline boolean not null default true,
  offline_max_hours int not null default 12 check (offline_max_hours between 1 and 48),
  updated_by uuid references employees(id), updated_at timestamptz not null default now()
);
create table if not exists office_locations (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  name text not null check (length(name) between 2 and 80),
  address text check (length(address) <= 300),
  latitude numeric(9,6) not null check (latitude between -90 and 90),
  longitude numeric(9,6) not null check (longitude between -180 and 180),
  radius_m int not null default 150 check (radius_m between 30 and 5000),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (org_id, name)
);
alter table employees add column if not exists remote_allowed boolean not null default false;
alter table attendance_events add column if not exists latitude numeric(9,6);
alter table attendance_events add column if not exists longitude numeric(9,6);
alter table attendance_events add column if not exists accuracy_m int;
alter table attendance_events add column if not exists office_id uuid references office_locations(id) on delete set null;
alter table attendance_events add column if not exists distance_m int;
alter table attendance_events add column if not exists inside_geofence boolean;
alter table attendance_events add column if not exists selfie_path text;
alter table attendance_events add column if not exists offline boolean not null default false;
alter table attendance_events add column if not exists client_occurred_at timestamptz;
alter table attendance_events add column if not exists flag text;
alter table attendance_events add column if not exists reviewed_by uuid references employees(id);
alter table attendance_events add column if not exists reviewed_at timestamptz;
alter table attendance_events add column if not exists review_note text;
create index if not exists attendance_flagged_idx on attendance_events(org_id, occurred_at desc) where flag is not null and reviewed_at is null;

alter table attendance_settings enable row level security;
alter table office_locations enable row level security;
drop policy if exists attendance_settings_read on attendance_settings;
create policy attendance_settings_read on attendance_settings for select to authenticated using (org_id = current_org_id());
drop policy if exists attendance_settings_write on attendance_settings;
create policy attendance_settings_write on attendance_settings for all to authenticated
  using (org_id = current_org_id() and has_perm('attendance.manage')) with check (org_id = current_org_id() and has_perm('attendance.manage'));
drop policy if exists offices_read on office_locations;
create policy offices_read on office_locations for select to authenticated using (org_id = current_org_id());
drop policy if exists offices_write on office_locations;
create policy offices_write on office_locations for all to authenticated
  using (org_id = current_org_id() and has_perm('attendance.manage')) with check (org_id = current_org_id() and has_perm('attendance.manage'));

insert into attendance_settings(org_id) select id from organizations on conflict do nothing;

-- Great-circle distance in metres.
create or replace function distance_m(lat1 numeric, lon1 numeric, lat2 numeric, lon2 numeric) returns int
language sql immutable as $$
  select round(2 * 6371000 * asin(sqrt(
    power(sin(radians((lat2 - lat1) / 2)), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians((lon2 - lon1) / 2)), 2))))::int
$$;

create or replace function record_attendance_v2(
  p_type attendance_event_type, p_source text default 'WEB',
  p_lat numeric default null, p_lng numeric default null, p_accuracy int default null,
  p_selfie_path text default null, p_offline_at timestamptz default null
) returns attendance_events language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_emp employees; v_org uuid := current_org_id();
  s attendance_settings; v_last attendance_events; v_row attendance_events;
  v_office office_locations; v_dist int; v_inside boolean; v_flag text; v_at timestamptz := date_trunc('second', now());
  v_offline boolean := false; v_tz text;
begin
  select * into v_emp from employees where id = current_employee_id() and status <> 'EXITED';
  if v_emp.id is null then raise exception 'Your login is not linked to an active employee profile.' using errcode='42501'; end if;
  if p_source not in ('WEB','MOBILE') then raise exception 'invalid source'; end if;
  select * into s from attendance_settings where org_id = v_org;
  if s.org_id is null then s.geofence_mode := 'WARN'; s.selfie_mode := 'OFF'; s.require_location := false; s.allow_offline := true; s.offline_max_hours := 12; end if;
  select coalesce(timezone, 'Asia/Kolkata') into v_tz from organizations where id = v_org;
  perform pg_advisory_xact_lock(hashtext(v_emp.id::text));

  -- Offline punch: the phone saved it while there was no internet. Accepted within the window, always flagged.
  if p_offline_at is not null then
    if not s.allow_offline then raise exception 'Offline punches are switched off. Punch again now.' using errcode='P0001'; end if;
    if p_offline_at > now() + interval '2 minutes' or p_offline_at < now() - make_interval(hours => s.offline_max_hours) then
      raise exception 'That offline punch is too old to accept. Ask your manager for a correction.' using errcode='P0001';
    end if;
    v_at := date_trunc('second', p_offline_at); v_offline := true; v_flag := 'Offline punch';
  end if;

  select * into v_last from attendance_events
   where employee_id = v_emp.id and occurred_at >= attendance_day_start(v_org)
   order by occurred_at desc, created_at desc limit 1;
  if v_offline and v_last.id is not null and v_at <= v_last.occurred_at then
    raise exception 'That offline punch is older than your last punch.' using errcode='P0001';
  end if;
  if not v_offline and v_last.id is not null and now() - v_last.created_at < interval '30 seconds' then
    raise exception 'Saved a moment ago — wait a few seconds before the next punch.' using errcode='P0001';
  end if;
  if p_type = 'CLOCK_IN' and v_last.id is not null and v_last.event_type <> 'CLOCK_OUT' then
    raise exception 'You are already clocked in (since %).', to_char(v_last.occurred_at at time zone v_tz, 'HH24:MI') using errcode='P0001';
  elsif p_type = 'CLOCK_OUT' and (v_last.id is null or v_last.event_type not in ('CLOCK_IN','BREAK_END')) then
    if v_last.event_type = 'BREAK_START' then raise exception 'End your break before clocking out.' using errcode='P0001'; end if;
    raise exception 'You are not clocked in.' using errcode='P0001';
  elsif p_type = 'BREAK_START' and (v_last.id is null or v_last.event_type not in ('CLOCK_IN','BREAK_END')) then
    raise exception 'Clock in before starting a break.' using errcode='P0001';
  elsif p_type = 'BREAK_END' and (v_last.id is null or v_last.event_type <> 'BREAK_START') then
    raise exception 'No break in progress.' using errcode='P0001';
  end if;

  -- Location & geofence (only for clock-in / clock-out).
  if p_lat is not null and p_lng is not null then
    if p_lat not between -90 and 90 or p_lng not between -180 and 180 then raise exception 'invalid location'; end if;
    select o.* into v_office from office_locations o where o.org_id = v_org and o.is_active
     order by distance_m(p_lat, p_lng, o.latitude, o.longitude) limit 1;
    if v_office.id is not null then
      v_dist := distance_m(p_lat, p_lng, v_office.latitude, v_office.longitude);
      v_inside := v_dist <= v_office.radius_m + least(coalesce(p_accuracy, 0), 100);
    end if;
  elsif s.require_location and p_type in ('CLOCK_IN','CLOCK_OUT') and not v_offline then
    raise exception 'Location is required to punch. Allow location access in your browser and try again.' using errcode='P0001';
  end if;
  if p_type in ('CLOCK_IN','CLOCK_OUT') and v_office.id is not null and not coalesce(v_inside, false) and not v_emp.remote_allowed then
    if s.geofence_mode = 'ENFORCE' and not v_offline then
      raise exception 'You are % m from %. Punch from the office, or ask your manager for a remote-work correction.', v_dist, v_office.name using errcode='P0001';
    elsif s.geofence_mode <> 'OFF' then
      v_flag := concat_ws(' · ', v_flag, format('Outside %s (%s m)', v_office.name, v_dist));
    end if;
  end if;
  if p_type in ('CLOCK_IN','CLOCK_OUT') and v_office.id is null and s.geofence_mode <> 'OFF' and p_lat is null
     and exists (select 1 from office_locations where org_id = v_org and is_active) and not v_emp.remote_allowed then
    v_flag := concat_ws(' · ', v_flag, 'No location shared');
  end if;

  -- Selfie (stored privately in attendance-selfies/<org>/<employee>/…).
  if p_selfie_path is not null and p_selfie_path not like v_org::text || '/' || v_emp.id::text || '/%' then
    raise exception 'invalid selfie path' using errcode='42501';
  end if;
  if s.selfie_mode = 'REQUIRED' and p_type = 'CLOCK_IN' and p_selfie_path is null and not v_offline then
    raise exception 'A selfie is required to clock in.' using errcode='P0001';
  end if;

  insert into attendance_events(org_id, employee_id, event_type, occurred_at, source, created_by, latitude, longitude, accuracy_m,
                                office_id, distance_m, inside_geofence, selfie_path, offline, client_occurred_at, flag)
  values (v_org, v_emp.id, p_type, v_at, p_source, v_emp.id, p_lat, p_lng, p_accuracy,
          v_office.id, v_dist, v_inside, p_selfie_path, v_offline, p_offline_at, v_flag)
  returning * into v_row;
  return v_row;
end $$;
grant execute on function record_attendance_v2(attendance_event_type, text, numeric, numeric, int, text, timestamptz) to authenticated;

-- The old entry point keeps working and follows the same rules.
create or replace function record_attendance(p_type attendance_event_type, p_source text default 'WEB')
returns attendance_events language sql security definer set search_path = public, pg_temp as $$
  select * from record_attendance_v2(p_type, p_source)
$$;

create or replace function review_punch(p_event uuid, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v attendance_events;
begin
  select * into v from attendance_events where id = p_event and org_id = current_org_id();
  if v.id is null then raise exception 'not found'; end if;
  if v.employee_id = current_employee_id() then raise exception 'You cannot review your own punch.' using errcode='42501'; end if;
  if not (has_perm('attendance.manage') or (has_perm('attendance.approve') and is_in_my_team(v.employee_id))) then
    raise exception 'attendance.approve required' using errcode='42501';
  end if;
  update attendance_events set reviewed_by = current_employee_id(), reviewed_at = now(), review_note = left(p_note, 300) where id = p_event;
  perform log_audit('attendance.punch_reviewed', 'attendance_event', p_event::text, jsonb_build_object('flag', v.flag));
end $$;
grant execute on function review_punch(uuid, text) to authenticated;

-- Private selfie bucket.
insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('attendance-selfies', 'attendance-selfies', false, 2097152, array['image/jpeg','image/webp','image/png'])
on conflict (id) do nothing;
drop policy if exists selfies_insert_own on storage.objects;
create policy selfies_insert_own on storage.objects for insert to authenticated
  with check (bucket_id = 'attendance-selfies' and (storage.foldername(name))[1] = current_org_id()::text
              and (storage.foldername(name))[2] = current_employee_id()::text);
drop policy if exists selfies_read on storage.objects;
create policy selfies_read on storage.objects for select to authenticated
  using (bucket_id = 'attendance-selfies' and (storage.foldername(name))[1] = current_org_id()::text
         and ((storage.foldername(name))[2] = current_employee_id()::text or has_perm('attendance.manage')
              or (has_perm('attendance.approve') and (storage.foldername(name))[2] ~ '^[0-9a-f-]{36}$'
                   and is_in_my_team(((storage.foldername(name))[2])::uuid))));

-- >>> 0029_block21_india_payroll.sql
-- =============================================================================
-- 0029 · Block 21 — Indian payroll: statutory settings (PF / ESI / PT / TDS), employee statutory & bank details,
-- statutory columns on payroll entries. Calculation lives in src/lib/engines/statutory.ts (unit-tested).
-- Defaults reflect rules in force in Nov 2026: EPF wage ceiling ₹25,000 (from 17 Sep 2026), ESI ₹21,000 at
-- 0.75% / 3.25%, new-regime slabs FY 2026-27 with ₹75,000 standard deduction and Section 87A rebate up to ₹12 lakh.
-- Every number is editable in Payroll → Statutory settings. Uttar Pradesh levies no professional tax, so PT is off.
-- =============================================================================
create table if not exists payroll_statutory_settings (
  org_id uuid primary key references organizations(id) on delete cascade,
  pf_enabled boolean not null default true,
  pf_employee_rate numeric(5,2) not null default 12 check (pf_employee_rate between 0 and 20),
  pf_employer_rate numeric(5,2) not null default 12 check (pf_employer_rate between 0 and 20),
  pf_wage_ceiling numeric(12,2) not null default 25000 check (pf_wage_ceiling >= 0),
  pf_restrict_to_ceiling boolean not null default true,
  esi_enabled boolean not null default true,
  esi_employee_rate numeric(5,2) not null default 0.75 check (esi_employee_rate between 0 and 5),
  esi_employer_rate numeric(5,2) not null default 3.25 check (esi_employer_rate between 0 and 10),
  esi_wage_limit numeric(12,2) not null default 21000 check (esi_wage_limit >= 0),
  pt_enabled boolean not null default false,
  pt_state text not null default 'UP',
  pt_slabs jsonb not null default '[]',            -- [{"upto": 10000, "amount": 0}, {"upto": null, "amount": 200}]
  tds_enabled boolean not null default true,
  standard_deduction numeric(12,2) not null default 75000,
  rebate_limit numeric(12,2) not null default 1200000,
  cess_rate numeric(5,2) not null default 4,
  new_regime_slabs jsonb not null default
    '[{"upto":400000,"rate":0},{"upto":800000,"rate":5},{"upto":1200000,"rate":10},{"upto":1600000,"rate":15},{"upto":2000000,"rate":20},{"upto":2400000,"rate":25},{"upto":null,"rate":30}]',
  bank_format text not null default 'GENERIC' check (bank_format in ('GENERIC','HDFC','ICICI','SBI','AXIS','KOTAK')),
  debit_account_last4 text check (debit_account_last4 ~ '^\d{4}$'),
  updated_by uuid references employees(id), updated_at timestamptz not null default now()
);
insert into payroll_statutory_settings(org_id) select id from organizations on conflict do nothing;

create table if not exists employee_statutory (
  employee_id uuid primary key references employees(id) on delete cascade,
  org_id uuid not null references organizations(id) on delete cascade,
  pan text check (pan ~ '^[A-Z]{5}[0-9]{4}[A-Z]$'),
  uan text check (uan ~ '^\d{12}$'),
  esic_ip text check (esic_ip ~ '^\d{10}$'),
  pf_opted_out boolean not null default false,
  esi_exempt boolean not null default false,
  tax_regime text not null default 'NEW' check (tax_regime in ('NEW','OLD')),
  tds_monthly_override numeric(12,2) check (tds_monthly_override >= 0),
  bank_account_holder text check (length(bank_account_holder) <= 120),
  bank_account_no text check (bank_account_no ~ '^\d{9,18}$'),
  bank_ifsc text check (bank_ifsc ~ '^[A-Z]{4}0[A-Z0-9]{6}$'),
  bank_name text check (length(bank_name) <= 80),
  updated_by uuid references employees(id), updated_at timestamptz not null default now()
);
alter table payroll_entries add column if not exists statutory jsonb not null default '{}';
alter table payroll_entries add column if not exists employee_statutory_amount numeric(12,2) not null default 0;
alter table payroll_entries add column if not exists employer_contribution_amount numeric(12,2) not null default 0;

alter table payroll_statutory_settings enable row level security;
alter table employee_statutory enable row level security;
drop policy if exists statutory_settings_read on payroll_statutory_settings;
create policy statutory_settings_read on payroll_statutory_settings for select to authenticated
  using (org_id = current_org_id() and (has_perm('payroll.view_all') or has_perm('payroll.manage')));
drop policy if exists statutory_settings_write on payroll_statutory_settings;
create policy statutory_settings_write on payroll_statutory_settings for all to authenticated
  using (org_id = current_org_id() and has_perm('payroll.manage')) with check (org_id = current_org_id() and has_perm('payroll.manage'));
-- Bank and tax IDs: the employee sees their own; only payroll managers see or change anyone's.
drop policy if exists emp_statutory_read on employee_statutory;
create policy emp_statutory_read on employee_statutory for select to authenticated
  using (org_id = current_org_id() and (employee_id = current_employee_id() or has_perm('payroll.manage')));
drop policy if exists emp_statutory_write on employee_statutory;
create policy emp_statutory_write on employee_statutory for all to authenticated
  using (org_id = current_org_id() and has_perm('payroll.manage') and employee_id <> current_employee_id())
  with check (org_id = current_org_id() and has_perm('payroll.manage') and employee_id <> current_employee_id());

create or replace function audit_employee_statutory() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  -- never log the numbers themselves
  perform log_audit('payroll.statutory_details_' || lower(tg_op), 'employee', coalesce(new.employee_id, old.employee_id)::text,
    jsonb_build_object('bank_changed', tg_op = 'UPDATE' and new.bank_account_no is distinct from old.bank_account_no));
  return coalesce(new, old);
end $$;
drop trigger if exists employee_statutory_audit on employee_statutory;
create trigger employee_statutory_audit after insert or update or delete on employee_statutory for each row execute function audit_employee_statutory();

-- >>> 0030_block22_google_workspace.sql
-- =============================================================================
-- 0030 · Block 22 — Google Workspace: tokens never readable from the browser, two-way calendar sync queue,
-- external busy blocks, Drive copies of documents, workspace settings (Gmail sender, Drive folder).
-- =============================================================================
-- Tokens: the signed-in user may see/delete their own connection, never the encrypted token columns.
revoke all on calendar_provider_connections from anon, authenticated;
grant select (id, org_id, employee_id, provider, account_email, expires_at, scopes, sync_enabled, last_synced_at, last_error, created_at, updated_at)
  on calendar_provider_connections to authenticated;
grant update (sync_enabled) on calendar_provider_connections to authenticated;
grant delete on calendar_provider_connections to authenticated;

-- One Google copy per participant (was: one per event).
alter table calendar_sync_links drop constraint if exists calendar_sync_links_event_id_provider_key;
create unique index if not exists calendar_sync_links_event_emp_provider on calendar_sync_links(event_id, employee_id, provider);
-- Events imported FROM Google are marked so they are never pushed back (no duplicates / loops).
alter table calendar_events add column if not exists external_source text check (external_source in ('GOOGLE','MICROSOFT'));

create table if not exists google_workspace_settings (
  org_id uuid primary key references organizations(id) on delete cascade,
  gmail_sender_employee_id uuid references employees(id) on delete set null,
  drive_enabled boolean not null default false,
  drive_folder_id text check (drive_folder_id ~ '^[A-Za-z0-9_-]{10,100}$'),
  calendar_two_way boolean not null default true,
  updated_by uuid references employees(id), updated_at timestamptz not null default now()
);
insert into google_workspace_settings(org_id) select id from organizations on conflict do nothing;
alter table google_workspace_settings enable row level security;
drop policy if exists gws_read on google_workspace_settings;
create policy gws_read on google_workspace_settings for select to authenticated using (org_id = current_org_id());
drop policy if exists gws_write on google_workspace_settings;
create policy gws_write on google_workspace_settings for all to authenticated
  using (org_id = current_org_id() and has_perm('settings.manage')) with check (org_id = current_org_id() and has_perm('settings.manage'));

-- Push queue: VSM meetings → each participant's connected Google calendar.
create table if not exists calendar_sync_queue (
  id bigint generated always as identity primary key,
  org_id uuid not null references organizations(id) on delete cascade,
  event_id uuid not null,
  employee_id uuid not null references employees(id) on delete cascade,
  op text not null check (op in ('UPSERT','DELETE')),
  status text not null default 'QUEUED' check (status in ('QUEUED','SENDING','DONE','FAILED','SKIPPED')),
  attempts int not null default 0, last_error text, next_attempt_at timestamptz not null default now(),
  created_at timestamptz not null default now(), done_at timestamptz
);
create unique index if not exists cal_sync_pending_uniq on calendar_sync_queue(event_id, employee_id) where status in ('QUEUED','SENDING');
alter table calendar_sync_queue enable row level security;
drop policy if exists cal_sync_admin on calendar_sync_queue;
create policy cal_sync_admin on calendar_sync_queue for select to authenticated using (org_id = current_org_id() and has_perm('settings.manage'));
revoke insert, update, delete on calendar_sync_queue from authenticated;

create or replace function enqueue_calendar_sync(p_event uuid, p_op text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_org uuid;
begin
  select org_id into v_org from calendar_events where id = p_event;
  if v_org is null then return; end if;
  insert into calendar_sync_queue(org_id, event_id, employee_id, op)
  select v_org, p_event, x.emp, p_op from (
    select organizer_id emp from calendar_events where id = p_event
    union select employee_id from calendar_attendees where event_id = p_event) x
  join calendar_provider_connections c on c.employee_id = x.emp and c.provider = 'GOOGLE' and c.sync_enabled
  on conflict (event_id, employee_id) where status in ('QUEUED','SENDING') do update set op = excluded.op, next_attempt_at = now();
end $$;
revoke all on function enqueue_calendar_sync(uuid, text) from public, anon, authenticated;

create or replace function calendar_events_sync_trg() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from google_workspace_settings where org_id = coalesce(new.org_id, old.org_id) and calendar_two_way) then
    return coalesce(new, old);
  end if;
  if coalesce(new.external_source, old.external_source) is not null then return coalesce(new, old); end if;
  if tg_op = 'DELETE' then
    insert into calendar_sync_queue(org_id, event_id, employee_id, op)
    select old.org_id, old.id, l.employee_id, 'DELETE' from calendar_sync_links l where l.event_id = old.id and l.provider = 'GOOGLE'
    on conflict (event_id, employee_id) where status in ('QUEUED','SENDING') do update set op = 'DELETE', next_attempt_at = now();
  else
    perform enqueue_calendar_sync(new.id, case when new.status = 'CANCELLED' then 'DELETE' else 'UPSERT' end);
  end if;
  return coalesce(new, old);
end $$;
drop trigger if exists calendar_events_sync on calendar_events;
create trigger calendar_events_sync after insert or update or delete on calendar_events for each row execute function calendar_events_sync_trg();

create or replace function calendar_attendees_sync_trg() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'DELETE' then
    insert into calendar_sync_queue(org_id, event_id, employee_id, op)
    select old.org_id, old.event_id, old.employee_id, 'DELETE'
     where exists (select 1 from calendar_sync_links l where l.event_id = old.event_id and l.employee_id = old.employee_id)
    on conflict (event_id, employee_id) where status in ('QUEUED','SENDING') do update set op = 'DELETE', next_attempt_at = now();
  elsif not exists (select 1 from calendar_events e where e.id = new.event_id and e.external_source is not null) then
    perform enqueue_calendar_sync(new.event_id, 'UPSERT');
  end if;
  return coalesce(new, old);
end $$;
drop trigger if exists calendar_attendees_sync on calendar_attendees;
create trigger calendar_attendees_sync after insert or delete on calendar_attendees for each row execute function calendar_attendees_sync_trg();

create or replace function claim_calendar_sync(p_limit int default 25) returns setof calendar_sync_queue
language sql security definer set search_path = public, pg_temp as $$
  update calendar_sync_queue q set status = 'SENDING', attempts = q.attempts + 1
  where q.id in (select id from calendar_sync_queue where status = 'QUEUED' and next_attempt_at <= now()
                 order by id limit greatest(1, least(p_limit, 100)) for update skip locked)
  returning q.*
$$;
revoke all on function claim_calendar_sync(int) from public, anon, authenticated;

-- Drive copies of employee documents.
create table if not exists google_drive_files (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_document_id uuid not null references employee_documents(id) on delete cascade,
  drive_file_id text not null, web_view_link text check (web_view_link ~ '^https://'),
  uploaded_by uuid references employees(id), created_at timestamptz not null default now(),
  unique (employee_document_id)
);
alter table google_drive_files enable row level security;
drop policy if exists gdrive_read on google_drive_files;
create policy gdrive_read on google_drive_files for select to authenticated
  using (org_id = current_org_id() and exists (select 1 from employee_documents d where d.id = employee_document_id));
revoke insert, update, delete on google_drive_files from authenticated;

-- >>> 0031_block23_vsm_scholars.sql
-- =============================================================================
-- 0031 · Block 23 — VSM Scholars: courses, batches, students & counselling pipeline, enrolments, fees & receipts,
-- class attendance, certificates with public QR verification, referrals. Post-based access (Course Counsellor,
-- Trainer) via designations.grants.
-- =============================================================================
-- Post-based permissions: a post can carry extra (non-sensitive) permissions, e.g. Course Counsellor → scholars.manage.
alter table designations add column if not exists grants text[] not null default '{}';
create or replace function has_perm(p text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((
    select case
      when e.role = 'SUPER_ADMIN' then true
      when exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p
                   and o.effect = 'DENY' and (o.expires_at is null or o.expires_at > now())) then false
      when exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p
                   and o.effect = 'GRANT' and (o.expires_at is null or o.expires_at > now())) then true
      when exists (select 1 from role_permissions rp where rp.org_id = e.org_id and rp.role = e.role and rp.permission = p) then true
      else not is_sensitive_permission(p) and exists (
        select 1 from designations d where d.org_id = e.org_id and d.is_active and e.designation is not null
          and lower(d.title) = lower(e.designation) and p = any(d.grants))
    end
    from employees e where e.user_id = auth.uid() and e.status <> 'EXITED' limit 1), false)
$$;

create table if not exists scholar_courses (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  code text not null check (code ~ '^[A-Z]{2,6}$'),
  name text not null check (length(name) between 3 and 120),
  duration_weeks int check (duration_weeks between 1 and 104),
  fee numeric(12,2) check (fee >= 0),
  description text, is_active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (org_id, code)
);
create table if not exists scholar_batches (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  course_id uuid not null references scholar_courses(id),
  name text not null check (length(name) between 2 and 80),
  trainer_id uuid references employees(id) on delete set null,
  starts_on date not null, ends_on date,
  schedule text check (length(schedule) <= 120),
  mode text not null default 'OFFLINE' check (mode in ('OFFLINE','ONLINE','HYBRID')),
  location text check (length(location) <= 80),
  capacity int not null default 25 check (capacity between 1 and 500),
  status text not null default 'PLANNED' check (status in ('PLANNED','RUNNING','COMPLETED','CANCELLED')),
  created_at timestamptz not null default now(),
  check (ends_on is null or ends_on >= starts_on), unique (org_id, name)
);
create table if not exists scholar_students (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  full_name text not null check (length(full_name) between 2 and 120),
  phone text not null check (phone ~ '^\+?[0-9]{10,13}$'),
  email text check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  city text check (length(city) <= 80),
  source text not null default 'WALK_IN' check (source in ('WALK_IN','WEBSITE','INSTAGRAM','REFERRAL','AFFILIATE','CAMPAIGN','OTHER')),
  stage text not null default 'ENQUIRY' check (stage in ('ENQUIRY','COUNSELLED','DEMO','ENROLLED','ALUMNI','DROPPED','LOST')),
  counsellor_id uuid references employees(id) on delete set null,
  interested_course_id uuid references scholar_courses(id) on delete set null,
  next_follow_up_at timestamptz,
  notes text check (length(notes) <= 4000),
  referral_code text not null default upper(substr(md5(gen_random_uuid()::text), 1, 8)),
  referred_by uuid references scholar_students(id) on delete set null,
  affiliate_code text check (affiliate_code ~ '^[A-Za-z0-9_-]{3,32}$'),
  lost_reason text,
  created_by uuid references employees(id), created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  unique (org_id, phone), unique (referral_code)
);
create index if not exists scholar_students_stage_idx on scholar_students(org_id, stage, next_follow_up_at);
create table if not exists scholar_enrollments (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  student_id uuid not null references scholar_students(id) on delete cascade,
  batch_id uuid not null references scholar_batches(id),
  fee_total numeric(12,2) not null check (fee_total >= 0),
  discount numeric(12,2) not null default 0 check (discount >= 0),
  status text not null default 'ACTIVE' check (status in ('ACTIVE','COMPLETED','DROPPED')),
  enrolled_at timestamptz not null default now(), completed_at timestamptz,
  created_by uuid references employees(id),
  check (discount <= fee_total), unique (student_id, batch_id)
);
create sequence if not exists scholar_receipt_seq;
create table if not exists scholar_fee_payments (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  enrollment_id uuid not null references scholar_enrollments(id) on delete cascade,
  amount numeric(12,2) not null check (amount > 0),
  due_on date not null,
  status text not null default 'DUE' check (status in ('DUE','PAID','WAIVED')),
  paid_on date, method text check (method in ('CASH','UPI','BANK','RAZORPAY','CARD','OTHER')),
  reference text check (length(reference) <= 120),
  receipt_no text unique,
  recorded_by uuid references employees(id), confirmed_by uuid references employees(id), confirmed_at timestamptz,
  created_at timestamptz not null default now(),
  check (status <> 'PAID' or (paid_on is not null and method is not null and receipt_no is not null and confirmed_by is not null))
);
create table if not exists scholar_sessions (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  batch_id uuid not null references scholar_batches(id) on delete cascade,
  session_date date not null, topic text check (length(topic) <= 200),
  marked_by uuid references employees(id), created_at timestamptz not null default now(),
  unique (batch_id, session_date)
);
create table if not exists scholar_session_attendance (
  session_id uuid not null references scholar_sessions(id) on delete cascade,
  student_id uuid not null references scholar_students(id) on delete cascade,
  org_id uuid not null references organizations(id) on delete cascade,
  present boolean not null,
  primary key (session_id, student_id)
);
create sequence if not exists scholar_certificate_seq;
create table if not exists scholar_certificates (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  enrollment_id uuid not null unique references scholar_enrollments(id) on delete cascade,
  certificate_no text not null unique,
  verify_code text not null unique default lower(substr(replace(gen_random_uuid()::text, '-', ''), 1, 12)),
  grade text check (grade in ('A+','A','B','C','PASS')),
  issued_on date not null default current_date,
  issued_by uuid references employees(id),
  revoked_at timestamptz, revoked_reason text check (length(revoked_reason) <= 300)
);
create table if not exists scholar_referral_rewards (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  referrer_id uuid not null references scholar_students(id) on delete cascade,
  referred_id uuid not null unique references scholar_students(id) on delete cascade,
  amount numeric(12,2) not null default 0 check (amount >= 0),
  status text not null default 'PENDING' check (status in ('PENDING','APPROVED','PAID','REJECTED')),
  created_at timestamptz not null default now(), decided_by uuid references employees(id)
);

-- RLS
alter table scholar_courses enable row level security;
alter table scholar_batches enable row level security;
alter table scholar_students enable row level security;
alter table scholar_enrollments enable row level security;
alter table scholar_fee_payments enable row level security;
alter table scholar_sessions enable row level security;
alter table scholar_session_attendance enable row level security;
alter table scholar_certificates enable row level security;
alter table scholar_referral_rewards enable row level security;

create or replace function is_my_batch(p_batch uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from scholar_batches b where b.id = p_batch and b.trainer_id = current_employee_id())
$$;

do $$ declare t text;
begin
  foreach t in array array['scholar_courses','scholar_batches','scholar_students','scholar_enrollments','scholar_fee_payments',
                           'scholar_sessions','scholar_session_attendance','scholar_certificates','scholar_referral_rewards'] loop
    execute format('drop policy if exists %I on %I', t || '_read', t);
    execute format('drop policy if exists %I on %I', t || '_write', t);
  end loop;
end $$;
create policy scholar_courses_read on scholar_courses for select to authenticated using (org_id = current_org_id() and (has_perm('scholars.view') or has_perm('scholars.teach')));
create policy scholar_courses_write on scholar_courses for all to authenticated using (org_id = current_org_id() and has_perm('scholars.admin')) with check (org_id = current_org_id() and has_perm('scholars.admin'));
create policy scholar_batches_read on scholar_batches for select to authenticated using (org_id = current_org_id() and (has_perm('scholars.view') or trainer_id = current_employee_id()));
create policy scholar_batches_write on scholar_batches for all to authenticated using (org_id = current_org_id() and has_perm('scholars.admin')) with check (org_id = current_org_id() and has_perm('scholars.admin'));
create policy scholar_students_read on scholar_students for select to authenticated using (org_id = current_org_id() and (has_perm('scholars.view')
  or exists (select 1 from scholar_enrollments en join scholar_batches b on b.id = en.batch_id where en.student_id = scholar_students.id and b.trainer_id = current_employee_id())));
create policy scholar_students_write on scholar_students for all to authenticated using (org_id = current_org_id() and has_perm('scholars.manage')) with check (org_id = current_org_id() and has_perm('scholars.manage'));
create policy scholar_enrollments_read on scholar_enrollments for select to authenticated using (org_id = current_org_id() and (has_perm('scholars.view') or is_my_batch(batch_id)));
create policy scholar_enrollments_write on scholar_enrollments for all to authenticated using (org_id = current_org_id() and has_perm('scholars.manage')) with check (org_id = current_org_id() and has_perm('scholars.manage'));
create policy scholar_fee_payments_read on scholar_fee_payments for select to authenticated using (org_id = current_org_id() and (has_perm('scholars.fees') or has_perm('scholars.manage')));
create policy scholar_fee_payments_write on scholar_fee_payments for insert to authenticated with check (org_id = current_org_id() and has_perm('scholars.manage') and status = 'DUE');
create policy scholar_sessions_read on scholar_sessions for select to authenticated using (org_id = current_org_id() and (has_perm('scholars.view') or is_my_batch(batch_id)));
create policy scholar_sessions_write on scholar_sessions for all to authenticated using (org_id = current_org_id() and (has_perm('scholars.admin') or is_my_batch(batch_id))) with check (org_id = current_org_id() and (has_perm('scholars.admin') or is_my_batch(batch_id)));
create policy scholar_session_attendance_read on scholar_session_attendance for select to authenticated using (org_id = current_org_id() and exists (select 1 from scholar_sessions s where s.id = session_id));
create policy scholar_session_attendance_write on scholar_session_attendance for all to authenticated
  using (org_id = current_org_id() and exists (select 1 from scholar_sessions s where s.id = session_id and (has_perm('scholars.admin') or is_my_batch(s.batch_id))))
  with check (org_id = current_org_id() and exists (select 1 from scholar_sessions s where s.id = session_id and (has_perm('scholars.admin') or is_my_batch(s.batch_id))));
create policy scholar_certificates_read on scholar_certificates for select to authenticated using (org_id = current_org_id() and has_perm('scholars.view'));
create policy scholar_referral_rewards_read on scholar_referral_rewards for select to authenticated using (org_id = current_org_id() and has_perm('scholars.view'));
revoke insert, update, delete on scholar_certificates, scholar_referral_rewards from authenticated;
revoke update, delete on scholar_fee_payments from authenticated;

-- Fees are confirmed only by someone with scholars.fees, with a method + reference; receipt numbers are sequential.
create or replace function scholar_confirm_payment(p_payment uuid, p_method text, p_reference text, p_paid_on date default current_date)
returns scholar_fee_payments language plpgsql security definer set search_path = public, pg_temp as $$
declare v scholar_fee_payments; y text := to_char(coalesce(p_paid_on, current_date), 'YYYY');
begin
  if not has_perm('scholars.fees') then raise exception 'scholars.fees required' using errcode='42501'; end if;
  if p_method not in ('CASH','UPI','BANK','RAZORPAY','CARD','OTHER') then raise exception 'invalid method'; end if;
  if p_method <> 'CASH' and coalesce(btrim(p_reference), '') = '' then raise exception 'Enter the UPI / bank / Razorpay reference.' using errcode='P0001'; end if;
  if p_paid_on > current_date then raise exception 'Payment date cannot be in the future.' using errcode='P0001'; end if;
  update scholar_fee_payments set status = 'PAID', method = p_method, reference = nullif(btrim(p_reference), ''), paid_on = p_paid_on,
         receipt_no = 'VSMS-' || y || '-' || lpad(nextval('scholar_receipt_seq')::text, 5, '0'),
         confirmed_by = current_employee_id(), confirmed_at = now()
   where id = p_payment and org_id = current_org_id() and status = 'DUE' returning * into v;
  if v.id is null then raise exception 'Payment not found or already settled.' using errcode='P0001'; end if;
  perform log_audit('scholars.fee_confirmed', 'scholar_fee_payment', v.id::text, jsonb_build_object('receipt', v.receipt_no, 'method', p_method));
  return v;
end $$;
grant execute on function scholar_confirm_payment(uuid, text, text, date) to authenticated;

create or replace function scholar_waive_payment(p_payment uuid, p_reason text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not has_perm('scholars.fees') then raise exception 'scholars.fees required' using errcode='42501'; end if;
  if length(coalesce(p_reason, '')) < 5 then raise exception 'Give a reason (5+ characters).' using errcode='P0001'; end if;
  update scholar_fee_payments set status = 'WAIVED', confirmed_by = current_employee_id(), confirmed_at = now()
   where id = p_payment and org_id = current_org_id() and status = 'DUE';
  if not found then raise exception 'Payment not found or already settled.' using errcode='P0001'; end if;
  perform log_audit('scholars.fee_waived', 'scholar_fee_payment', p_payment::text, jsonb_build_object('reason', left(p_reason, 200)));
end $$;
grant execute on function scholar_waive_payment(uuid, text) to authenticated;

-- Certificates: only for an enrolment whose fees are settled and attendance ≥ the threshold (default 75%).
create or replace function scholar_issue_certificate(p_enrollment uuid, p_grade text default 'PASS', p_min_attendance int default 75)
returns scholar_certificates language plpgsql security definer set search_path = public, pg_temp as $$
declare en scholar_enrollments; c scholar_certificates; v_total int; v_present int; v_due int;
begin
  if not has_perm('scholars.certify') then raise exception 'scholars.certify required' using errcode='42501'; end if;
  select * into en from scholar_enrollments where id = p_enrollment and org_id = current_org_id();
  if en.id is null then raise exception 'Enrolment not found.'; end if;
  select count(*) into v_due from scholar_fee_payments where enrollment_id = en.id and status = 'DUE';
  if v_due > 0 then raise exception 'Fees are still due (% instalment(s)). Settle or waive them first.', v_due using errcode='P0001'; end if;
  select count(*), count(*) filter (where a.present) into v_total, v_present
    from scholar_sessions s left join scholar_session_attendance a on a.session_id = s.id and a.student_id = en.student_id
   where s.batch_id = en.batch_id;
  if v_total > 0 and v_present * 100 < v_total * greatest(0, least(p_min_attendance, 100)) then
    raise exception 'Attendance is % (needs %).', round(v_present * 100.0 / v_total) || '%', p_min_attendance || '%' using errcode='P0001';
  end if;
  insert into scholar_certificates(org_id, enrollment_id, certificate_no, grade, issued_by)
  values (en.org_id, en.id, 'VSMS-C-' || to_char(current_date, 'YYYY') || '-' || lpad(nextval('scholar_certificate_seq')::text, 4, '0'),
          p_grade, current_employee_id())
  on conflict (enrollment_id) do nothing returning * into c;
  if c.id is null then select * into c from scholar_certificates where enrollment_id = en.id; return c; end if;
  update scholar_enrollments set status = 'COMPLETED', completed_at = coalesce(completed_at, now()) where id = en.id;
  update scholar_students set stage = 'ALUMNI', updated_at = now() where id = en.student_id;
  perform log_audit('scholars.certificate_issued', 'scholar_certificate', c.id::text, jsonb_build_object('no', c.certificate_no));
  return c;
end $$;
grant execute on function scholar_issue_certificate(uuid, text, int) to authenticated;

create or replace function scholar_revoke_certificate(p_certificate uuid, p_reason text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not has_perm('scholars.certify') then raise exception 'scholars.certify required' using errcode='42501'; end if;
  update scholar_certificates set revoked_at = now(), revoked_reason = left(p_reason, 300)
   where id = p_certificate and org_id = current_org_id() and revoked_at is null;
  perform log_audit('scholars.certificate_revoked', 'scholar_certificate', p_certificate::text, '{}');
end $$;
grant execute on function scholar_revoke_certificate(uuid, text) to authenticated;

-- Public verification (anyone with the QR link). Returns only what is printed on the certificate.
create or replace function verify_certificate(p_code text)
returns table(certificate_no text, student_name text, course text, batch text, starts_on date, ends_on date, issued_on date, grade text, status text)
language sql stable security definer set search_path = public, pg_temp as $$
  select c.certificate_no, s.full_name, co.name, b.name, b.starts_on, b.ends_on, c.issued_on, c.grade,
         case when c.revoked_at is null then 'VALID' else 'REVOKED' end
  from scholar_certificates c
  join scholar_enrollments en on en.id = c.enrollment_id
  join scholar_students s on s.id = en.student_id
  join scholar_batches b on b.id = en.batch_id
  join scholar_courses co on co.id = b.course_id
  where c.verify_code = lower(btrim(p_code)) and p_code ~* '^[0-9a-f]{12}$'
$$;
grant execute on function verify_certificate(text) to anon, authenticated;

-- Referral reward row when a referred student enrols (amount set later by an admin).
create or replace function scholar_referral_on_enrol() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_ref uuid;
begin
  select referred_by into v_ref from scholar_students where id = new.student_id;
  if v_ref is not null then
    insert into scholar_referral_rewards(org_id, referrer_id, referred_id) values (new.org_id, v_ref, new.student_id) on conflict do nothing;
  end if;
  update scholar_students set stage = 'ENROLLED', updated_at = now() where id = new.student_id and stage in ('ENQUIRY','COUNSELLED','DEMO');
  return new;
end $$;
drop trigger if exists scholar_enrollment_referral on scholar_enrollments;
create trigger scholar_enrollment_referral after insert on scholar_enrollments for each row execute function scholar_referral_on_enrol();

-- Seed: courses (fees left blank on purpose — set them in VSM Scholars → Courses), permissions, post grants.
create or replace function seed_scholars(p_org uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform seed_vsm_structure(p_org);  -- posts must exist before their grants are set (trigger order is alphabetical)
  insert into scholar_courses(org_id, code, name, duration_weeks, description) values
    (p_org, 'DM', 'Digital Marketing', 12, 'SEO, social media, Meta & Google Ads, content and analytics'),
    (p_org, 'GD', 'Graphic Design', 12, 'Design principles, Photoshop, Illustrator, Canva and brand creatives'),
    (p_org, 'VE', 'Video Editing', 10, 'Premiere Pro, After Effects basics, reels, YouTube and motion graphics')
  on conflict (org_id, code) do nothing;
  insert into role_permissions(org_id, role, permission)
  select p_org, r.role::app_role, r.perm from (values
    ('ADMIN','scholars.view'),('ADMIN','scholars.manage'),('ADMIN','scholars.admin'),('ADMIN','scholars.fees'),('ADMIN','scholars.certify'),
    ('OPERATIONS_MANAGER','scholars.view'),('OPERATIONS_MANAGER','scholars.manage'),('OPERATIONS_MANAGER','scholars.admin'),
    ('OPERATIONS_MANAGER','scholars.fees'),('OPERATIONS_MANAGER','scholars.certify'),
    ('DEPARTMENT_MANAGER','scholars.view')) r(role, perm)
  on conflict do nothing;
  update designations set grants = array(select distinct unnest(grants || array['scholars.view','scholars.manage']))
   where org_id = p_org and title = 'Course Counsellor';
  update designations set grants = array(select distinct unnest(grants || array['scholars.teach']))
   where org_id = p_org and title = 'Trainer';
  update designations set grants = array(select distinct unnest(grants || array['scholars.view','scholars.fees']))
   where org_id = p_org and title = 'Accounts Executive';
end $$;
revoke all on function seed_scholars(uuid) from public, anon, authenticated;
do $$ declare o record; begin for o in select id from organizations loop perform seed_scholars(o.id); end loop; end $$;

create or replace function seed_scholars_on_sa() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then
    perform seed_scholars(new.org_id);
    insert into attendance_settings(org_id) values (new.org_id) on conflict do nothing;
    insert into payroll_statutory_settings(org_id) values (new.org_id) on conflict do nothing;
    insert into google_workspace_settings(org_id) values (new.org_id) on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists employees_seed_scholars on employees;
create trigger employees_seed_scholars after insert on employees for each row execute function seed_scholars_on_sa();

-- Audit trail for the money and student records.
drop trigger if exists scholar_students_touch on scholar_students;
create trigger scholar_students_touch before update on scholar_students for each row execute function touch_updated_at();

-- >>> 0032_block25_okr_kpi_reviews.sql
-- =============================================================================
-- 0032 · Block 25 — Performance & growth: OKRs (company → team → personal) with check-ins, KPI definitions per post
-- (auto-calculated from tasks/attendance/CRM/Scholars where possible, manual + verified otherwise), 360° review
-- cycles with anonymous peer feedback, and training records.
-- =============================================================================

-- ---------- OKRs ----------
create table if not exists okr_objectives (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  title text not null check (length(trim(title)) between 3 and 200),
  description text check (length(description) <= 2000),
  level text not null check (level in ('COMPANY','TEAM','PERSONAL')),
  team_id uuid references org_teams(id) on delete cascade,
  owner_id uuid not null references employees(id),
  parent_id uuid references okr_objectives(id) on delete set null,
  period_start date not null, period_end date not null,
  status text not null default 'ACTIVE' check (status in ('DRAFT','ACTIVE','CLOSED')),
  created_by uuid not null references employees(id),
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  check (period_end > period_start),
  check ((level = 'TEAM') = (team_id is not null))
);
create index if not exists okr_objectives_period on okr_objectives(org_id, period_start, period_end);
create table if not exists okr_key_results (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  objective_id uuid not null references okr_objectives(id) on delete cascade,
  title text not null check (length(trim(title)) between 3 and 200),
  metric text not null default 'NUMBER' check (metric in ('NUMBER','PERCENT','CURRENCY','BOOLEAN')),
  start_value numeric(14,2) not null default 0,
  target_value numeric(14,2) not null,
  current_value numeric(14,2) not null default 0,
  unit text check (length(unit) <= 20),
  weight int not null default 1 check (weight between 1 and 10),
  owner_id uuid references employees(id) on delete set null,
  confidence text not null default 'ON_TRACK' check (confidence in ('ON_TRACK','AT_RISK','OFF_TRACK')),
  updated_at timestamptz not null default now(),
  check (target_value <> start_value)
);
create table if not exists okr_checkins (
  id bigint generated always as identity primary key,
  org_id uuid not null references organizations(id) on delete cascade,
  key_result_id uuid not null references okr_key_results(id) on delete cascade,
  value numeric(14,2) not null,
  confidence text not null check (confidence in ('ON_TRACK','AT_RISK','OFF_TRACK')),
  note text check (length(note) <= 1000),
  author_id uuid not null references employees(id),
  created_at timestamptz not null default now()
);
drop trigger if exists okr_objectives_touch on okr_objectives;
create trigger okr_objectives_touch before update on okr_objectives for each row execute function touch_updated_at();

-- Progress 0–100 for one key result (works for "lower is better" KRs where target < start).
create or replace function okr_kr_progress(p_start numeric, p_target numeric, p_current numeric) returns numeric
language sql immutable as $$
  select round(greatest(0, least(1, (p_current - p_start) / nullif(p_target - p_start, 0))) * 100, 1)
$$;
create or replace function okr_objective_progress(p_objective uuid) returns numeric
language sql stable security definer set search_path = public, pg_temp as $$
  select round(sum(okr_kr_progress(start_value, target_value, current_value) * weight) / nullif(sum(weight), 0), 1)
    from okr_key_results where objective_id = p_objective
$$;
grant execute on function okr_kr_progress(numeric, numeric, numeric), okr_objective_progress(uuid) to authenticated;

-- Who may edit an objective: OKR managers for anything; team leads/managers for their team; the owner and the
-- owner's managers for personal OKRs.
create or replace function can_edit_objective(p_objective uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from okr_objectives o where o.id = p_objective and o.org_id = current_org_id() and (
    has_perm('okr.manage')
    or (o.level = 'TEAM' and exists (select 1 from org_team_members m where m.team_id = o.team_id
          and m.employee_id = current_employee_id() and m.member_role in ('LEAD','MANAGER')))
    or (o.level = 'PERSONAL' and (o.owner_id = current_employee_id() or is_in_my_team(o.owner_id)))))
$$;
grant execute on function can_edit_objective(uuid) to authenticated;

alter table okr_objectives enable row level security;
alter table okr_key_results enable row level security;
alter table okr_checkins enable row level security;
-- Company and team OKRs are visible to everyone in the company (alignment); personal ones to the owner, their managers and HR/performance.
drop policy if exists okr_read on okr_objectives;
create policy okr_read on okr_objectives for select to authenticated using (org_id = current_org_id() and (
  level in ('COMPANY','TEAM') or owner_id = current_employee_id() or is_in_my_team(owner_id)
  or has_perm('performance.view_all') or has_perm('okr.manage')));
drop policy if exists okr_insert on okr_objectives;
create policy okr_insert on okr_objectives for insert to authenticated with check (org_id = current_org_id() and created_by = current_employee_id() and (
  has_perm('okr.manage')
  or (level = 'TEAM' and exists (select 1 from org_team_members m where m.team_id = okr_objectives.team_id
        and m.employee_id = current_employee_id() and m.member_role in ('LEAD','MANAGER')))
  or (level = 'PERSONAL' and (owner_id = current_employee_id() or is_in_my_team(owner_id)))));
drop policy if exists okr_update on okr_objectives;
create policy okr_update on okr_objectives for update to authenticated using (can_edit_objective(id)) with check (org_id = current_org_id());
drop policy if exists okr_delete on okr_objectives;
create policy okr_delete on okr_objectives for delete to authenticated using (can_edit_objective(id) and status = 'DRAFT');
revoke update on okr_objectives from authenticated;
grant update (title, description, parent_id, period_start, period_end, status, owner_id) on okr_objectives to authenticated;

drop policy if exists kr_read on okr_key_results;
create policy kr_read on okr_key_results for select to authenticated
  using (org_id = current_org_id() and exists (select 1 from okr_objectives o where o.id = objective_id));
drop policy if exists kr_write on okr_key_results;
create policy kr_write on okr_key_results for all to authenticated
  using (org_id = current_org_id() and can_edit_objective(objective_id))
  with check (org_id = current_org_id() and can_edit_objective(objective_id));
revoke update on okr_key_results from authenticated;
grant update (title, metric, start_value, target_value, unit, weight, owner_id) on okr_key_results to authenticated;

drop policy if exists checkin_read on okr_checkins;
create policy checkin_read on okr_checkins for select to authenticated
  using (org_id = current_org_id() and exists (select 1 from okr_key_results k where k.id = key_result_id));
revoke insert, update, delete on okr_checkins from authenticated;

-- Check-in: the KR owner or anyone who can edit the objective. Updates the KR's current value.
create or replace function okr_checkin(p_kr uuid, p_value numeric, p_confidence text, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare k okr_key_results; o okr_objectives;
begin
  select * into k from okr_key_results where id = p_kr and org_id = current_org_id() for update;
  if k.id is null then raise exception 'Unknown key result.' using errcode = '42501'; end if;
  select * into o from okr_objectives where id = k.objective_id;
  if not (k.owner_id = current_employee_id() or can_edit_objective(o.id)) then
    raise exception 'Only the key result owner or the objective''s editors can check in.' using errcode = '42501';
  end if;
  if o.status <> 'ACTIVE' then raise exception 'This objective is not active.'; end if;
  if p_confidence not in ('ON_TRACK','AT_RISK','OFF_TRACK') then raise exception 'Unknown confidence.'; end if;
  if k.metric = 'BOOLEAN' and p_value not in (0, 1) then raise exception 'Use 0 (not done) or 1 (done).'; end if;
  insert into okr_checkins(org_id, key_result_id, value, confidence, note, author_id)
  values (k.org_id, k.id, p_value, p_confidence, nullif(trim(p_note), ''), current_employee_id());
  update okr_key_results set current_value = p_value, confidence = p_confidence, updated_at = now() where id = k.id;
  if o.owner_id <> current_employee_id() then
    perform notify(o.org_id, o.owner_id, 'PERFORMANCE', 'OKR check-in · ' || left(k.title, 80),
      p_confidence || coalesce(' — ' || left(p_note, 100), ''), '/performance/okrs?o=' || o.id, 'okr-ci-' || currval(pg_get_serial_sequence('okr_checkins','id')));
  end if;
end $$;
grant execute on function okr_checkin(uuid, numeric, text, text) to authenticated;

-- ---------- KPIs per post ----------
create table if not exists kpi_definitions (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  designation_id uuid references designations(id) on delete cascade,  -- null = applies to everyone
  name text not null check (length(trim(name)) between 2 and 120),
  unit text check (length(unit) <= 20),
  direction text not null default 'HIGHER' check (direction in ('HIGHER','LOWER')),
  target numeric(14,2),
  source text not null default 'MANUAL' check (source in ('MANUAL','TASKS_COMPLETED','TASKS_ON_TIME_PCT','ATTENDANCE_DAYS',
    'DAILY_UPDATES','LEADS_CONTACTED','LEADS_WON','SCHOLAR_ADMISSIONS','PROJECT_HOURS','TASK_QUALITY_AVG')),
  weight int not null default 1 check (weight between 1 and 10),
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);
create unique index if not exists kpi_definitions_uq on kpi_definitions(org_id, coalesce(designation_id, '00000000-0000-0000-0000-000000000000'::uuid), lower(name));

create table if not exists kpi_values (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  kpi_id uuid not null references kpi_definitions(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  period_month date not null check (extract(day from period_month) = 1),
  value numeric(14,2) not null,
  source text not null default 'MANUAL' check (source in ('MANUAL','AUTO')),
  note text check (length(note) <= 500),
  entered_by uuid references employees(id),
  verified_by uuid references employees(id), verified_at timestamptz,
  updated_at timestamptz not null default now(),
  unique (kpi_id, employee_id, period_month),
  check (verified_by is null or verified_by <> employee_id)
);

-- Auto value for one employee and month. Pure read of existing records; never writes.
create or replace function kpi_auto_value(p_source text, p_emp uuid, p_start date, p_end date) returns numeric
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare v numeric; tz text;
begin
  select o.timezone into tz from employees e join organizations o on o.id = e.org_id where e.id = p_emp;
  tz := coalesce(tz, 'Asia/Kolkata');
  case p_source
    when 'TASKS_COMPLETED' then
      select count(*) into v from tasks where assignee_id = p_emp and status = 'COMPLETED'
        and (completed_at at time zone tz)::date between p_start and p_end;
    when 'TASKS_ON_TIME_PCT' then
      select round(100.0 * count(*) filter (where deadline is null or completed_at <= deadline) / nullif(count(*), 0), 1) into v
        from tasks where assignee_id = p_emp and status = 'COMPLETED' and (completed_at at time zone tz)::date between p_start and p_end;
    when 'TASK_QUALITY_AVG' then
      select round(avg(quality_score), 1) into v from tasks where assignee_id = p_emp and status = 'COMPLETED'
        and quality_score is not null and (completed_at at time zone tz)::date between p_start and p_end;
    when 'ATTENDANCE_DAYS' then
      select count(distinct (occurred_at at time zone tz)::date) into v from attendance_events
        where employee_id = p_emp and event_type = 'CLOCK_IN' and (occurred_at at time zone tz)::date between p_start and p_end;
    when 'DAILY_UPDATES' then
      select count(*) into v from daily_updates where employee_id = p_emp and work_date between p_start and p_end;
    when 'LEADS_CONTACTED' then
      select count(distinct lead_id) into v from lead_activities where actor_id = p_emp and kind in ('CALL','EMAIL','MEETING','NOTE')
        and (created_at at time zone tz)::date between p_start and p_end;
    when 'LEADS_WON' then
      select count(distinct l.id) into v from leads l join lead_activities a on a.lead_id = l.id and a.kind = 'STATUS'
        where l.assigned_to = p_emp and l.status = 'WON' and (a.created_at at time zone tz)::date between p_start and p_end;
    when 'SCHOLAR_ADMISSIONS' then
      select count(*) into v from scholar_enrollments en join scholar_students s on s.id = en.student_id
        where coalesce(s.counsellor_id, en.created_by) = p_emp and (en.enrolled_at at time zone tz)::date between p_start and p_end;
    when 'PROJECT_HOURS' then
      select coalesce(sum(hours), 0) into v from project_time_entries where employee_id = p_emp and status = 'APPROVED'
        and work_date between p_start and p_end;
    else v := null;
  end case;
  return v;
end $$;
revoke all on function kpi_auto_value(text, uuid, date, date) from public, anon, authenticated;

-- Recalculate AUTO KPI values for a month (default: this month). KPI managers, or the scheduler (service role).
create or replace function kpi_refresh(p_org uuid, p_month date default null) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_start date := date_trunc('month', coalesce(p_month, (now() at time zone 'Asia/Kolkata')::date))::date;
        v_end date := (date_trunc('month', coalesce(p_month, (now() at time zone 'Asia/Kolkata')::date)) + interval '1 month - 1 day')::date;
        r record; v numeric; n int := 0;
begin
  if auth.uid() is not null and not (p_org = current_org_id() and has_perm('kpi.manage')) then
    raise exception 'Only KPI managers can recalculate KPIs.' using errcode = '42501';
  end if;
  for r in select k.id as kpi_id, k.source, e.id as emp from kpi_definitions k
             join employees e on e.org_id = k.org_id and e.status <> 'EXITED'
              and (k.designation_id is null or exists (select 1 from designations d where d.id = k.designation_id and lower(d.title) = lower(e.designation)))
            where k.org_id = p_org and k.is_active and k.source <> 'MANUAL' loop
    v := kpi_auto_value(r.source, r.emp, v_start, v_end);
    if v is null then continue; end if;
    insert into kpi_values(org_id, kpi_id, employee_id, period_month, value, source)
    values (p_org, r.kpi_id, r.emp, v_start, v, 'AUTO')
    on conflict (kpi_id, employee_id, period_month) do update set value = excluded.value, updated_at = now()
      where kpi_values.source = 'AUTO';
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function kpi_refresh(uuid, date) from public, anon;
grant execute on function kpi_refresh(uuid, date) to authenticated;

alter table kpi_definitions enable row level security;
alter table kpi_values enable row level security;
drop policy if exists kpi_def_read on kpi_definitions;
create policy kpi_def_read on kpi_definitions for select to authenticated using (org_id = current_org_id());
drop policy if exists kpi_def_write on kpi_definitions;
create policy kpi_def_write on kpi_definitions for all to authenticated
  using (org_id = current_org_id() and has_perm('kpi.manage')) with check (org_id = current_org_id() and has_perm('kpi.manage'));
drop policy if exists kpi_val_read on kpi_values;
create policy kpi_val_read on kpi_values for select to authenticated using (org_id = current_org_id() and (
  employee_id = current_employee_id() or is_in_my_team(employee_id) or has_perm('performance.view_all') or has_perm('kpi.manage')));
-- Manual values: the employee (unverified), their managers, or KPI managers. AUTO values only come from kpi_refresh().
drop policy if exists kpi_val_insert on kpi_values;
create policy kpi_val_insert on kpi_values for insert to authenticated with check (org_id = current_org_id() and source = 'MANUAL'
  and entered_by = current_employee_id() and verified_by is null and verified_at is null
  and (employee_id = current_employee_id() or is_in_my_team(employee_id) or has_perm('kpi.manage'))
  and exists (select 1 from kpi_definitions k where k.id = kpi_id and k.source = 'MANUAL' and k.org_id = current_org_id()));
drop policy if exists kpi_val_update on kpi_values;
create policy kpi_val_update on kpi_values for update to authenticated
  using (org_id = current_org_id() and source = 'MANUAL' and verified_at is null
         and (employee_id = current_employee_id() or is_in_my_team(employee_id) or has_perm('kpi.manage')))
  with check (org_id = current_org_id() and source = 'MANUAL');
revoke update on kpi_values from authenticated;
grant update (value, note, entered_by) on kpi_values to authenticated;

create or replace function kpi_verify(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v kpi_values;
begin
  select * into v from kpi_values where id = p_id and org_id = current_org_id() for update;
  if v.id is null then raise exception 'Unknown KPI value.' using errcode = '42501'; end if;
  if v.employee_id = current_employee_id() then raise exception 'You can''t verify your own KPI.' using errcode = '42501'; end if;
  if not (is_in_my_team(v.employee_id) or has_perm('kpi.manage')) then raise exception 'Only their manager can verify.' using errcode = '42501'; end if;
  update kpi_values set verified_by = current_employee_id(), verified_at = now() where id = p_id;
end $$;
grant execute on function kpi_verify(uuid) to authenticated;

-- ---------- 360° reviews ----------
create table if not exists review_cycles (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  name text not null check (length(trim(name)) between 3 and 120),
  period_start date not null, period_end date not null,
  questions jsonb not null default '[{"key":"quality","label":"Quality of work"},{"key":"ownership","label":"Ownership & reliability"},{"key":"communication","label":"Communication"},{"key":"teamwork","label":"Teamwork & helpfulness"},{"key":"growth","label":"Learning & growth"}]',
  anonymous_peers boolean not null default true,
  peers_per_person int not null default 2 check (peers_per_person between 0 and 6),
  status text not null default 'DRAFT' check (status in ('DRAFT','OPEN','CLOSED')),
  due_on date,
  created_by uuid not null references employees(id),
  created_at timestamptz not null default now(),
  check (period_end >= period_start), check (jsonb_typeof(questions) = 'array' and jsonb_array_length(questions) between 1 and 12)
);
create table if not exists review_assignments (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  cycle_id uuid not null references review_cycles(id) on delete cascade,
  subject_id uuid not null references employees(id) on delete cascade,
  reviewer_id uuid not null references employees(id) on delete cascade,
  relation text not null check (relation in ('SELF','MANAGER','PEER','REPORT')),
  status text not null default 'PENDING' check (status in ('PENDING','SUBMITTED','DECLINED')),
  ratings jsonb, strengths text check (length(strengths) <= 3000), improvements text check (length(improvements) <= 3000),
  submitted_at timestamptz,
  unique (cycle_id, subject_id, reviewer_id),
  check ((relation = 'SELF') = (subject_id = reviewer_id))
);
alter table review_cycles enable row level security;
alter table review_assignments enable row level security;
drop policy if exists cycles_read on review_cycles;
create policy cycles_read on review_cycles for select to authenticated using (org_id = current_org_id() and (status <> 'DRAFT' or has_perm('reviews.manage')));
drop policy if exists cycles_write on review_cycles;
create policy cycles_write on review_cycles for all to authenticated
  using (org_id = current_org_id() and has_perm('reviews.manage'))
  with check (org_id = current_org_id() and has_perm('reviews.manage') and status = 'DRAFT');
revoke update on review_cycles from authenticated;
grant update (name, period_start, period_end, questions, anonymous_peers, peers_per_person, due_on) on review_cycles to authenticated;
-- Reviewers see only their own forms. Subjects never read raw rows — they get review_summary(), which hides peers.
drop policy if exists assignments_read on review_assignments;
create policy assignments_read on review_assignments for select to authenticated
  using (org_id = current_org_id() and (reviewer_id = current_employee_id() or has_perm('reviews.manage')));
revoke insert, update, delete on review_assignments from authenticated;

create or replace function review_cycle_open(p_cycle uuid) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare c review_cycles; e record; p record; n int := 0;
begin
  select * into c from review_cycles where id = p_cycle and org_id = current_org_id() for update;
  if c.id is null or not has_perm('reviews.manage') then raise exception 'Only HR can open review cycles.' using errcode = '42501'; end if;
  if c.status <> 'DRAFT' then raise exception 'This cycle is already open.'; end if;
  for e in select id, manager_id from employees where org_id = c.org_id and status <> 'EXITED' and role <> 'SUPER_ADMIN' loop
    insert into review_assignments(org_id, cycle_id, subject_id, reviewer_id, relation) values (c.org_id, c.id, e.id, e.id, 'SELF') on conflict do nothing;
    if e.manager_id is not null then
      insert into review_assignments(org_id, cycle_id, subject_id, reviewer_id, relation) values (c.org_id, c.id, e.id, e.manager_id, 'MANAGER') on conflict do nothing;
    end if;
    insert into review_assignments(org_id, cycle_id, subject_id, reviewer_id, relation)
      select c.org_id, c.id, e.id, r.id, 'REPORT' from employees r where r.manager_id = e.id and r.status <> 'EXITED' on conflict do nothing;
    for p in select distinct m2.employee_id as id from org_team_members m1 join org_team_members m2 on m2.team_id = m1.team_id
               join employees pe on pe.id = m2.employee_id and pe.status <> 'EXITED'
              where m1.employee_id = e.id and m2.employee_id <> e.id
                and m2.employee_id is distinct from e.manager_id
                and not exists (select 1 from employees r where r.id = m2.employee_id and r.manager_id = e.id)
              order by 1 limit c.peers_per_person loop
      insert into review_assignments(org_id, cycle_id, subject_id, reviewer_id, relation) values (c.org_id, c.id, e.id, p.id, 'PEER') on conflict do nothing;
    end loop;
  end loop;
  update review_cycles set status = 'OPEN' where id = c.id;
  for e in select reviewer_id, count(*) as k from review_assignments where cycle_id = c.id group by reviewer_id loop
    perform notify(c.org_id, e.reviewer_id, 'PERFORMANCE', '360° review open · ' || c.name,
      e.k || ' form' || case when e.k > 1 then 's' else '' end || ' to fill' || coalesce(' by ' || to_char(c.due_on, 'DD Mon'), ''),
      '/performance/reviews', 'rev-open-' || c.id);
    n := n + e.k;
  end loop;
  perform log_audit('reviews.cycle_opened', 'review_cycle', c.id::text, jsonb_build_object('forms', n));
  return n;
end $$;

create or replace function review_cycle_close(p_cycle uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not has_perm('reviews.manage') then raise exception 'Only HR can close review cycles.' using errcode = '42501'; end if;
  update review_cycles set status = 'CLOSED' where id = p_cycle and org_id = current_org_id() and status = 'OPEN';
  if not found then raise exception 'Only open cycles can be closed.'; end if;
  perform log_audit('reviews.cycle_closed', 'review_cycle', p_cycle::text, '{}');
end $$;

create or replace function review_submit(p_assignment uuid, p_ratings jsonb, p_strengths text, p_improvements text) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare a review_assignments; c review_cycles; q jsonb; v numeric;
begin
  select * into a from review_assignments where id = p_assignment and reviewer_id = current_employee_id() for update;
  if a.id is null then raise exception 'This review form is not yours.' using errcode = '42501'; end if;
  select * into c from review_cycles where id = a.cycle_id;
  if c.status <> 'OPEN' then raise exception 'This review cycle is closed.'; end if;
  if jsonb_typeof(p_ratings) <> 'object' then raise exception 'Ratings missing.'; end if;
  for q in select * from jsonb_array_elements(c.questions) loop
    v := (p_ratings ->> (q ->> 'key'))::numeric;
    if v is null or v < 1 or v > 5 or v <> trunc(v) then raise exception 'Rate "%" from 1 to 5.', q ->> 'label'; end if;
  end loop;
  if length(trim(coalesce(p_strengths, ''))) < 3 then raise exception 'Write at least one strength.'; end if;
  update review_assignments set ratings = (select jsonb_object_agg(q2 ->> 'key', (p_ratings ->> (q2 ->> 'key'))::int) from jsonb_array_elements(c.questions) q2),
         strengths = trim(p_strengths), improvements = nullif(trim(p_improvements), ''), status = 'SUBMITTED', submitted_at = now()
   where id = a.id;
end $$;

-- Summary for one person. The subject sees it only after the cycle closes; peers and reports are anonymous
-- (and their comments are shown only when at least 2 such reviewers responded). Managers in the reporting line
-- and HR can see it any time; HR (reviews.manage) also sees who wrote what.
create or replace function review_summary(p_cycle uuid, p_subject uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare c review_cycles; v_hr boolean := has_perm('reviews.manage'); v_anon_n int; v_out jsonb;
begin
  select * into c from review_cycles where id = p_cycle and org_id = current_org_id();
  if c.id is null then return null; end if;
  if not (v_hr or is_in_my_team(p_subject) or (p_subject = current_employee_id() and c.status = 'CLOSED')) then
    raise exception 'You can''t see this review yet.' using errcode = '42501';
  end if;
  select count(*) into v_anon_n from review_assignments where cycle_id = c.id and subject_id = p_subject
     and relation in ('PEER','REPORT') and status = 'SUBMITTED';
  select jsonb_build_object(
    'cycle', c.name, 'status', c.status, 'questions', c.questions,
    'by_relation', coalesce((select jsonb_object_agg(rel, avgs) from (
        select relation as rel, jsonb_object_agg(k, round(av, 2)) as avgs from (
          select a.relation, r.key as k, avg(r.value::numeric) as av
            from review_assignments a, jsonb_each_text(a.ratings) r
           where a.cycle_id = c.id and a.subject_id = p_subject and a.status = 'SUBMITTED'
             and (a.relation not in ('PEER','REPORT') or v_anon_n >= 2 or v_hr)
           group by a.relation, r.key) s group by relation) t), '{}'),
    'responses', (select count(*) from review_assignments where cycle_id = c.id and subject_id = p_subject and status = 'SUBMITTED'),
    'expected', (select count(*) from review_assignments where cycle_id = c.id and subject_id = p_subject),
    'comments', coalesce((select jsonb_agg(jsonb_build_object('relation', a.relation, 'strengths', a.strengths, 'improvements', a.improvements,
                  'by', case when v_hr or not c.anonymous_peers or a.relation in ('SELF','MANAGER')
                             then (select full_name from employees where id = a.reviewer_id) end)
                  order by a.relation, md5(a.id::text))
                  from review_assignments a where a.cycle_id = c.id and a.subject_id = p_subject and a.status = 'SUBMITTED'
                   and (a.relation not in ('PEER','REPORT') or v_anon_n >= 2 or v_hr)), '[]')
  ) into v_out;
  return v_out;
end $$;
grant execute on function review_cycle_open(uuid), review_cycle_close(uuid), review_submit(uuid, jsonb, text, text), review_summary(uuid, uuid) to authenticated;

-- ---------- Training records ----------
create table if not exists training_records (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  title text not null check (length(trim(title)) between 3 and 160),
  provider text check (length(provider) <= 120),
  kind text not null default 'COURSE' check (kind in ('COURSE','WORKSHOP','CERTIFICATION','INTERNAL','ON_THE_JOB')),
  status text not null default 'PLANNED' check (status in ('PLANNED','IN_PROGRESS','COMPLETED','DROPPED')),
  started_on date, completed_on date,
  hours numeric(6,1) check (hours between 0 and 2000),
  certificate_url text check (certificate_url is null or certificate_url ~ '^https://'),
  notes text check (length(notes) <= 1000),
  assigned_by uuid references employees(id),
  verified_by uuid references employees(id), verified_at timestamptz,
  created_by uuid not null references employees(id),
  created_at timestamptz not null default now(),
  check (completed_on is null or started_on is null or completed_on >= started_on),
  check (status <> 'COMPLETED' or completed_on is not null),
  check (verified_by is null or verified_by <> employee_id)
);
alter table training_records enable row level security;
drop policy if exists training_read on training_records;
create policy training_read on training_records for select to authenticated using (org_id = current_org_id() and (
  employee_id = current_employee_id() or is_in_my_team(employee_id) or has_perm('training.manage') or has_perm('performance.view_all')));
drop policy if exists training_insert on training_records;
create policy training_insert on training_records for insert to authenticated with check (org_id = current_org_id()
  and created_by = current_employee_id() and verified_by is null and verified_at is null
  and (employee_id = current_employee_id() or is_in_my_team(employee_id) or has_perm('training.manage')));
drop policy if exists training_update on training_records;
create policy training_update on training_records for update to authenticated
  using (org_id = current_org_id() and verified_at is null
         and (employee_id = current_employee_id() or is_in_my_team(employee_id) or has_perm('training.manage')))
  with check (org_id = current_org_id());
revoke update on training_records from authenticated;
grant update (title, provider, kind, status, started_on, completed_on, hours, certificate_url, notes) on training_records to authenticated;

create or replace function training_verify(p_id uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare t training_records;
begin
  select * into t from training_records where id = p_id and org_id = current_org_id() for update;
  if t.id is null then raise exception 'Unknown training record.' using errcode = '42501'; end if;
  if t.employee_id = current_employee_id() then raise exception 'You can''t verify your own training.' using errcode = '42501'; end if;
  if not (is_in_my_team(t.employee_id) or has_perm('training.manage')) then raise exception 'Only their manager or HR can verify.' using errcode = '42501'; end if;
  if t.status <> 'COMPLETED' then raise exception 'Only completed training can be verified.'; end if;
  update training_records set verified_by = current_employee_id(), verified_at = now() where id = p_id;
end $$;
grant execute on function training_verify(uuid) to authenticated;

create or replace function notify_training_assigned() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.employee_id <> new.created_by then
    update training_records set assigned_by = new.created_by where id = new.id;
    perform notify(new.org_id, new.employee_id, 'TRAINING', 'Training assigned · ' || left(new.title, 90),
      coalesce(new.provider, 'Internal'), '/performance/training', 'training-' || new.id);
  end if;
  return new;
end $$;
drop trigger if exists training_records_assigned on training_records;
create trigger training_records_assigned after insert on training_records for each row execute function notify_training_assigned();

-- ---------- Permissions & seeds ----------
create or replace function seed_growth(p_org uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare d record; k text; v_src text; v_unit text; v_dir text;
begin
  insert into role_permissions(org_id, role, permission)
  select p_org, r.role::app_role, r.perm from (values
    ('ADMIN','okr.manage'),('ADMIN','kpi.manage'),('ADMIN','reviews.manage'),('ADMIN','training.manage'),
    ('OPERATIONS_MANAGER','okr.manage'),('OPERATIONS_MANAGER','kpi.manage'),
    ('HR_MANAGER','reviews.manage'),('HR_MANAGER','training.manage'),('HR_MANAGER','kpi.manage')) r(role, perm)
  on conflict do nothing;
  -- KPIs from each post's KPI list; known ones are calculated automatically from the app's own records.
  for d in select id, kpis from designations where org_id = p_org and is_active loop
    foreach k in array d.kpis loop
      v_src := case lower(k)
        when 'tasks closed on time' then 'TASKS_ON_TIME_PCT' when 'on-time delivery' then 'TASKS_ON_TIME_PCT'
        when 'delivery on time' then 'TASKS_ON_TIME_PCT' when 'report on time' then 'TASKS_ON_TIME_PCT'
        when 'tickets closed' then 'TASKS_COMPLETED' when 'release on time' then 'TASKS_ON_TIME_PCT'
        when 'leads contacted' then 'LEADS_CONTACTED' when 'conversions' then 'LEADS_WON'
        when 'admissions' then 'SCHOLAR_ADMISSIONS' when 'overdue tasks' then 'MANUAL'
        else 'MANUAL' end;
      v_unit := case when v_src = 'TASKS_ON_TIME_PCT' or k ilike '%rate%' or k ilike '%compliance%' then '%' end;
      v_dir := case when k ilike 'revisions%' or k ilike '%incidents%' or k ilike '%breaches%' or k ilike 'overdue%'
                      or k ilike 'time to%' or k ilike '%follow-up time%' then 'LOWER' else 'HIGHER' end;
      insert into kpi_definitions(org_id, designation_id, name, unit, direction, source)
      values (p_org, d.id, k, v_unit, v_dir, v_src) on conflict do nothing;
    end loop;
  end loop;
  -- Everyone: attendance days and daily updates.
  insert into kpi_definitions(org_id, designation_id, name, unit, source) values
    (p_org, null, 'Days present', 'days', 'ATTENDANCE_DAYS'), (p_org, null, 'Daily updates submitted', 'updates', 'DAILY_UPDATES')
  on conflict do nothing;
end $$;
revoke all on function seed_growth(uuid) from public, anon, authenticated;
do $$ declare o record; begin for o in select id from organizations loop perform seed_growth(o.id); end loop; end $$;

create or replace function seed_growth_on_sa() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then perform seed_growth(new.org_id); end if;
  return new;
end $$;
-- "employees_seed_t…" sorts after "employees_seed_scholars", so posts exist before their KPIs are copied.
drop trigger if exists employees_seed_training_growth on employees;
create trigger employees_seed_training_growth after insert on employees for each row execute function seed_growth_on_sa();

-- People in the signed-in person's reporting line (for pickers; RLS still decides what data is visible).
create or replace function my_team_ids() returns uuid[]
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(array_agg(e.id), '{}') from employees e
   where e.org_id = current_org_id() and e.status <> 'EXITED' and e.id <> current_employee_id() and is_in_my_team(e.id)
$$;
revoke all on function my_team_ids() from public, anon;
grant execute on function my_team_ids() to authenticated;

-- >>> 0033_block26_ai_assistant.sql
-- =============================================================================
-- 0033 · Block 26 — AI assistant (Claude API). Settings + budget caps + usage metering.
-- Prompts and answers are NOT stored; only token counts per request. The assistant reads data through the
-- signed-in user's own session, so it can never see more than that person can already see.
-- =============================================================================
create table if not exists ai_settings (
  org_id uuid primary key references organizations(id) on delete cascade,
  enabled boolean not null default false,
  model text not null default 'claude-sonnet-5-5' check (model ~ '^claude-[a-z0-9.-]{3,60}$'),
  monthly_token_budget int not null default 3000000 check (monthly_token_budget between 10000 and 500000000),
  per_user_daily_requests int not null default 40 check (per_user_daily_requests between 1 and 1000),
  default_language text not null default 'HINGLISH' check (default_language in ('HINGLISH','ENGLISH','HINDI')),
  updated_at timestamptz not null default now()
);
insert into ai_settings(org_id) select id from organizations on conflict do nothing;
alter table ai_settings enable row level security;
drop policy if exists ai_settings_read on ai_settings;
create policy ai_settings_read on ai_settings for select to authenticated using (org_id = current_org_id());
drop policy if exists ai_settings_write on ai_settings;
create policy ai_settings_write on ai_settings for update to authenticated
  using (org_id = current_org_id() and has_perm('settings.manage')) with check (org_id = current_org_id() and has_perm('settings.manage'));
revoke insert, delete on ai_settings from authenticated;

create table if not exists ai_usage (
  id bigint generated always as identity primary key,
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  feature text not null check (feature in ('ASK','DAILY_SUMMARY','CLIENT_REPORT','DRAFT')),
  model text not null,
  input_tokens int not null default 0 check (input_tokens >= 0),
  output_tokens int not null default 0 check (output_tokens >= 0),
  tool_calls int not null default 0,
  ok boolean not null default true,
  created_at timestamptz not null default now()
);
create index if not exists ai_usage_org_time on ai_usage(org_id, created_at);
alter table ai_usage enable row level security;
drop policy if exists ai_usage_read on ai_usage;
create policy ai_usage_read on ai_usage for select to authenticated
  using (org_id = current_org_id() and (employee_id = current_employee_id() or has_perm('settings.manage')));
revoke insert, update, delete on ai_usage from authenticated;

-- Can the signed-in employee make one more AI request right now?
create or replace function ai_quota() returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare s ai_settings; v_emp uuid := current_employee_id(); v_month bigint; v_today int; v_reason text;
begin
  if v_emp is null then raise exception 'Not signed in.' using errcode = '42501'; end if;
  select * into s from ai_settings where org_id = current_org_id();
  select coalesce(sum(input_tokens + output_tokens), 0) into v_month from ai_usage
   where org_id = current_org_id() and created_at >= date_trunc('month', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
  select count(*) into v_today from ai_usage where employee_id = v_emp
   and created_at >= date_trunc('day', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
  v_reason := case
    when s.org_id is null or not s.enabled then 'The AI assistant is switched off. An admin can turn it on in Settings → AI assistant.'
    when not has_perm('ai.use') then 'Your role doesn''t include the AI assistant.'
    when v_month >= s.monthly_token_budget then 'This month''s AI budget is used up. An admin can raise it in Settings → AI assistant.'
    when v_today >= s.per_user_daily_requests then 'You''ve reached today''s AI request limit. It resets at midnight.'
  end;
  return jsonb_build_object('allowed', v_reason is null, 'reason', v_reason, 'model', s.model, 'language', s.default_language,
    'month_tokens', v_month, 'month_budget', s.monthly_token_budget, 'today', v_today, 'daily_limit', s.per_user_daily_requests);
end $$;

create or replace function ai_record_usage(p_feature text, p_model text, p_in int, p_out int, p_tools int, p_ok boolean) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if current_employee_id() is null then raise exception 'Not signed in.' using errcode = '42501'; end if;
  insert into ai_usage(org_id, employee_id, feature, model, input_tokens, output_tokens, tool_calls, ok)
  values (current_org_id(), current_employee_id(), p_feature, left(p_model, 80), greatest(0, coalesce(p_in, 0)),
          greatest(0, coalesce(p_out, 0)), greatest(0, coalesce(p_tools, 0)), coalesce(p_ok, true));
end $$;
revoke all on function ai_quota(), ai_record_usage(text, text, int, int, int, boolean) from public, anon;
grant execute on function ai_quota(), ai_record_usage(text, text, int, int, int, boolean) to authenticated;

-- Everyone may use it once an admin switches it on (it only sees what they can see). Interns excluded by default.
insert into role_permissions(org_id, role, permission)
select o.id, r.role::app_role, 'ai.use' from organizations o
cross join (values ('ADMIN'),('HR_MANAGER'),('OPERATIONS_MANAGER'),('DEPARTMENT_MANAGER'),('TEAM_LEAD'),('SALES_EXECUTIVE'),
                   ('PROJECT_MANAGER'),('EMPLOYEE')) r(role)
on conflict do nothing;

create or replace function seed_ai_on_sa() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then
    insert into ai_settings(org_id) values (new.org_id) on conflict do nothing;
    insert into role_permissions(org_id, role, permission)
    select new.org_id, r.role::app_role, 'ai.use' from (values ('ADMIN'),('HR_MANAGER'),('OPERATIONS_MANAGER'),('DEPARTMENT_MANAGER'),
      ('TEAM_LEAD'),('SALES_EXECUTIVE'),('PROJECT_MANAGER'),('EMPLOYEE')) r(role) on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists employees_seed_u_ai on employees;
create trigger employees_seed_u_ai after insert on employees for each row execute function seed_ai_on_sa();

-- >>> 0034_block27_reports.sql
-- =============================================================================
-- 0034 · Block 27 — Reports & BI: report catalogue with one permission per report, on-demand and scheduled runs
-- (daily / weekly / monthly in IST), files kept in a private bucket, recipients told by in-app notification and an
-- email that carries ONLY a link (never figures), and a monthly accountant pack.
-- =============================================================================

-- Client GST details for the accountant's sales register.
alter table clients add column if not exists gstin text check (gstin is null or gstin ~ '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9A-Z]Z[0-9A-Z]$');
alter table clients add column if not exists state_code text check (state_code is null or state_code ~ '^[0-9]{2}$');

-- Same rules as has_perm(), for an arbitrary employee (used to re-check recipients at delivery time). Keep in sync.
create or replace function employee_has_perm(p_emp uuid, p text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((
    select case
      when e.role = 'SUPER_ADMIN' then true
      when exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p
                   and o.effect = 'DENY' and (o.expires_at is null or o.expires_at > now())) then false
      when exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p
                   and o.effect = 'GRANT' and (o.expires_at is null or o.expires_at > now())) then true
      when exists (select 1 from role_permissions rp where rp.org_id = e.org_id and rp.role = e.role and rp.permission = p) then true
      else not is_sensitive_permission(p) and exists (
        select 1 from designations d where d.org_id = e.org_id and d.is_active and e.designation is not null
          and lower(d.title) = lower(e.designation) and p = any(d.grants))
    end
    from employees e where e.id = p_emp and e.status <> 'EXITED'), false)
$$;
revoke all on function employee_has_perm(uuid, text) from public, anon, authenticated;

create or replace function report_types() returns text[] language sql immutable as $$
  select array['ATTENDANCE_SUMMARY','TASK_DELIVERY','CRM_FUNNEL','PNL_MONTHLY','SCHOLARS_ADMISSIONS','KPI_SUMMARY']
$$;
-- The permission a person needs to see each report (and to receive it).
create or replace function report_type_perm(p_type text) returns text language sql immutable as $$
  select case p_type
    when 'ATTENDANCE_SUMMARY' then 'attendance.manage' when 'TASK_DELIVERY' then 'reports.view_org'
    when 'CRM_FUNNEL' then 'crm.view_all' when 'PNL_MONTHLY' then 'finance.view'
    when 'SCHOLARS_ADMISSIONS' then 'scholars.view' when 'KPI_SUMMARY' then 'performance.view_all' end
$$;
grant execute on function report_types(), report_type_perm(text) to authenticated;

create table if not exists report_schedules (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  name text not null check (length(trim(name)) between 3 and 120),
  report_type text not null check (report_type = any (report_types())),
  format text not null default 'XLSX' check (format in ('XLSX','PDF','CSV')),
  frequency text not null check (frequency in ('DAILY','WEEKLY','MONTHLY')),
  weekday int check (weekday between 1 and 7),        -- ISO: 1 = Monday
  month_day int check (month_day between 1 and 28),
  hour_local int not null default 9 check (hour_local between 0 and 23),
  recipients uuid[] not null default '{}' check (cardinality(recipients) between 1 and 30),
  active boolean not null default true,
  next_run_at timestamptz,
  last_run_at timestamptz,
  created_by uuid not null references employees(id),
  created_at timestamptz not null default now(),
  check (frequency <> 'WEEKLY' or weekday is not null),
  check (frequency <> 'MONTHLY' or month_day is not null)
);
create table if not exists report_runs (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  schedule_id uuid references report_schedules(id) on delete set null,
  report_type text not null check (report_type = any (report_types())),
  format text not null check (format in ('XLSX','PDF','CSV')),
  period_start date not null, period_end date not null,
  status text not null default 'QUEUED' check (status in ('QUEUED','RUNNING','READY','FAILED')),
  file_path text, row_count int, error text,
  requested_by uuid references employees(id) on delete set null,
  attempts int not null default 0,
  created_at timestamptz not null default now(), finished_at timestamptz,
  check (period_end >= period_start)
);
create index if not exists report_runs_queue on report_runs(status, created_at) where status in ('QUEUED','RUNNING');

-- Next run time for a schedule (all schedules are in the organisation's local time, IST by default).
create or replace function report_next_run(p_freq text, p_weekday int, p_month_day int, p_hour int, p_tz text, p_after timestamptz)
returns timestamptz language plpgsql stable as $$
declare v_local timestamp := (p_after at time zone p_tz); v_day date := v_local::date; v_try timestamp; i int;
begin
  for i in 0..62 loop
    v_try := (v_day + i) + make_interval(hours => p_hour);
    if v_try <= v_local then continue; end if;
    if p_freq = 'DAILY'
       or (p_freq = 'WEEKLY' and extract(isodow from v_try) = p_weekday)
       or (p_freq = 'MONTHLY' and extract(day from v_try) = p_month_day) then
      return v_try at time zone p_tz;
    end if;
  end loop;
  return null;
end $$;

-- The period a scheduled run covers: yesterday (daily), last Mon–Sun (weekly), last calendar month (monthly).
create or replace function report_period(p_freq text, p_at timestamptz, p_tz text, out p_start date, out p_end date)
language plpgsql stable as $$
declare d date := (p_at at time zone p_tz)::date;
begin
  if p_freq = 'DAILY' then p_start := d - 1; p_end := d - 1;
  elsif p_freq = 'WEEKLY' then p_end := d - extract(isodow from d)::int; p_start := p_end - 6;
  else p_start := (date_trunc('month', d) - interval '1 month')::date; p_end := (date_trunc('month', d) - interval '1 day')::date;
  end if;
end $$;

create or replace function report_schedule_defaults() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_tz text; r uuid;
begin
  -- The creator must be allowed to see this report; recipients must belong to the same organisation.
  if auth.uid() is not null and not has_perm(report_type_perm(new.report_type)) then
    raise exception 'You don''t have access to this report, so you can''t schedule it.' using errcode = '42501';
  end if;
  foreach r in array new.recipients loop
    if not exists (select 1 from employees where id = r and org_id = new.org_id and status <> 'EXITED') then
      raise exception 'Unknown recipient.';
    end if;
  end loop;
  select timezone into v_tz from organizations where id = new.org_id;
  if tg_op = 'INSERT' or new.frequency is distinct from old.frequency or new.weekday is distinct from old.weekday
     or new.month_day is distinct from old.month_day or new.hour_local is distinct from old.hour_local
     or (new.active and not old.active) then
    new.next_run_at := report_next_run(new.frequency, new.weekday, new.month_day, new.hour_local, coalesce(v_tz, 'Asia/Kolkata'), now());
  end if;
  return new;
end $$;
drop trigger if exists report_schedules_defaults on report_schedules;
create trigger report_schedules_defaults before insert or update on report_schedules for each row execute function report_schedule_defaults();

alter table report_schedules enable row level security;
alter table report_runs enable row level security;
drop policy if exists schedules_read on report_schedules;
create policy schedules_read on report_schedules for select to authenticated
  using (org_id = current_org_id() and (has_perm('reports.schedule') or current_employee_id() = any(recipients)));
drop policy if exists schedules_write on report_schedules;
create policy schedules_write on report_schedules for all to authenticated
  using (org_id = current_org_id() and has_perm('reports.schedule') and has_perm(report_type_perm(report_type)))
  with check (org_id = current_org_id() and has_perm('reports.schedule') and has_perm(report_type_perm(report_type)));
revoke update on report_schedules from authenticated;
grant update (name, format, frequency, weekday, month_day, hour_local, recipients, active) on report_schedules to authenticated;
-- A report file is readable by anyone who holds that report's permission.
drop policy if exists runs_read on report_runs;
create policy runs_read on report_runs for select to authenticated
  using (org_id = current_org_id() and has_perm(report_type_perm(report_type)));
revoke insert, update, delete on report_runs from authenticated;

-- On-demand run from the app.
create or replace function report_request(p_type text, p_format text, p_start date, p_end date) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_id uuid;
begin
  if not has_perm(report_type_perm(p_type)) then raise exception 'You don''t have access to this report.' using errcode = '42501'; end if;
  if p_end < p_start or p_end - p_start > 400 then raise exception 'Pick a period of up to about 13 months.'; end if;
  if not hit_rate_limit('report-req:' || current_employee_id(), 30, 3600) then raise exception 'Too many reports in an hour.'; end if;
  insert into report_runs(org_id, report_type, format, period_start, period_end, requested_by)
  values (current_org_id(), p_type, coalesce(p_format, 'XLSX'), p_start, p_end, current_employee_id()) returning id into v_id;
  return v_id;
end $$;
grant execute on function report_request(text, text, date, date) to authenticated;

-- Scheduler (service role): queue due schedules and move their next run forward.
create or replace function claim_due_reports(p_limit int default 10) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare s record; v_tz text; per record; n int := 0;
begin
  for s in select * from report_schedules where active and next_run_at is not null and next_run_at <= now()
            order by next_run_at limit p_limit for update skip locked loop
    select timezone into v_tz from organizations where id = s.org_id;
    select * into per from report_period(s.frequency, s.next_run_at, coalesce(v_tz, 'Asia/Kolkata'));
    insert into report_runs(org_id, schedule_id, report_type, format, period_start, period_end)
    values (s.org_id, s.id, s.report_type, s.format, per.p_start, per.p_end);
    update report_schedules set last_run_at = now(),
      next_run_at = report_next_run(s.frequency, s.weekday, s.month_day, s.hour_local, coalesce(v_tz, 'Asia/Kolkata'), now())
     where id = s.id;
    n := n + 1;
  end loop;
  return n;
end $$;
create or replace function claim_report_runs(p_limit int default 5) returns setof report_runs
language sql security definer set search_path = public, pg_temp as $$
  update report_runs set status = 'RUNNING', attempts = attempts + 1
   where id in (select id from report_runs
                 where (status = 'QUEUED' or (status = 'RUNNING' and created_at < now() - interval '15 minutes' and attempts < 3))
                 order by created_at limit p_limit for update skip locked)
  returning *
$$;
-- Tell recipients the file is ready: in-app + an email with a link only. Recipients who lost the permission are skipped.
create or replace function report_run_finished(p_run uuid, p_ok boolean, p_path text, p_rows int, p_error text) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare r report_runs; s report_schedules; v_emp record; n int := 0; v_label text;
begin
  update report_runs set status = case when p_ok then 'READY' else 'FAILED' end, file_path = p_path, row_count = p_rows,
         error = left(p_error, 500), finished_at = now() where id = p_run returning * into r;
  if r.id is null or not p_ok then return 0; end if;
  v_label := initcap(replace(r.report_type, '_', ' ')) || ' · ' || to_char(r.period_start, 'DD Mon') ||
             case when r.period_end <> r.period_start then ' – ' || to_char(r.period_end, 'DD Mon YYYY') else to_char(r.period_start, ' YYYY') end;
  if r.schedule_id is not null then
    select * into s from report_schedules where id = r.schedule_id;
    for v_emp in select e.id, e.full_name, e.official_email from employees e
                  where e.id = any(s.recipients) and e.status <> 'EXITED' and employee_has_perm(e.id, report_type_perm(r.report_type)) loop
      perform notify(r.org_id, v_emp.id, 'SYSTEM', 'Report ready · ' || s.name, v_label, '/reports?run=' || r.id, 'report-' || r.id);
      perform enqueue_email(r.org_id, v_emp.official_email, v_emp.id, 'report.ready',
        jsonb_build_object('name', split_part(v_emp.full_name, ' ', 1), 'report', s.name, 'period', v_label, 'run_id', r.id),
        'report-' || r.id || '-' || v_emp.id);
      n := n + 1;
    end loop;
  elsif r.requested_by is not null then
    perform notify(r.org_id, r.requested_by, 'SYSTEM', 'Report ready', v_label, '/reports?run=' || r.id, 'report-' || r.id);
  end if;
  return n;
end $$;
revoke all on function claim_due_reports(int), claim_report_runs(int), report_run_finished(uuid, boolean, text, int, text) from public, anon, authenticated;

-- ---------- Report data ----------
-- Returns {"title", "columns": [...], "rows": [[...]], "notes": [...]}. Aggregates only; never per-person salaries.
-- Callable by the service role (scheduler) or by a signed-in person who holds the report's permission.
create or replace function report_data(p_org uuid, p_type text, p_start date, p_end date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare tz text; v jsonb; v_notes jsonb := '[]';
begin
  if auth.uid() is not null and not (p_org = current_org_id() and has_perm(report_type_perm(p_type))) then
    raise exception 'You don''t have access to this report.' using errcode = '42501';
  end if;
  select timezone into tz from organizations where id = p_org;
  tz := coalesce(tz, 'Asia/Kolkata');
  if p_type = 'ATTENDANCE_SUMMARY' then
    with ev as (
      select a.employee_id, a.event_type, a.occurred_at, (a.occurred_at at time zone tz)::date as d,
             lead(a.event_type) over w as next_type, lead(a.occurred_at) over w as next_at
        from attendance_events a where a.org_id = p_org and (a.occurred_at at time zone tz)::date between p_start and p_end
      window w as (partition by a.employee_id, (a.occurred_at at time zone tz)::date order by a.occurred_at)),
    agg as (
      select employee_id, count(distinct d) filter (where event_type = 'CLOCK_IN') as days,
             round(sum(extract(epoch from (next_at - occurred_at)) / 3600) filter (where event_type in ('CLOCK_IN','BREAK_END') and next_type in ('CLOCK_OUT','BREAK_START'))::numeric, 1) as hours,
             count(distinct d) filter (where event_type = 'CLOCK_IN' and not exists (select 1 from ev e2 where e2.employee_id = ev.employee_id and e2.d = ev.d and e2.event_type = 'CLOCK_OUT')) as no_clockout
        from ev group by employee_id)
    select jsonb_build_object('title', 'Attendance summary',
      'columns', jsonb_build_array('Employee ID','Name','Department','Days present','Hours worked','Days without clock-out','Leave days (approved)','Corrections pending'),
      'rows', coalesce(jsonb_agg(jsonb_build_array(e.employee_code, e.full_name, dp.name, coalesce(a.days, 0), coalesce(a.hours, 0), coalesce(a.no_clockout, 0),
          (select coalesce(sum(case when l.half_day then 0.5 else (least(l.end_date, p_end) - greatest(l.start_date, p_start) + 1) end), 0)
             from leave_requests l where l.employee_id = e.id and l.status = 'APPROVED' and l.start_date <= p_end and l.end_date >= p_start),
          (select count(*) from attendance_corrections c where c.employee_id = e.id and c.status = 'PENDING'))
          order by dp.name nulls last, e.full_name), '[]'))
      into v
      from employees e left join departments dp on dp.id = e.department_id left join agg a on a.employee_id = e.id
     where e.org_id = p_org and e.status <> 'EXITED';
  elsif p_type = 'TASK_DELIVERY' then
    select jsonb_build_object('title', 'Task delivery',
      'columns', jsonb_build_array('Employee ID','Name','Post','Completed','On time %','Avg quality','Reopened','Open & overdue'),
      'rows', coalesce(jsonb_agg(jsonb_build_array(e.employee_code, e.full_name, e.designation,
          (select count(*) from tasks t where t.assignee_id = e.id and t.status = 'COMPLETED' and (t.completed_at at time zone tz)::date between p_start and p_end),
          (select round(100.0 * count(*) filter (where t.deadline is null or t.completed_at <= t.deadline) / nullif(count(*), 0), 1)
             from tasks t where t.assignee_id = e.id and t.status = 'COMPLETED' and (t.completed_at at time zone tz)::date between p_start and p_end),
          (select round(avg(t.quality_score), 1) from tasks t where t.assignee_id = e.id and t.status = 'COMPLETED' and (t.completed_at at time zone tz)::date between p_start and p_end),
          (select coalesce(sum(t.reopen_count), 0) from tasks t where t.assignee_id = e.id and (t.completed_at at time zone tz)::date between p_start and p_end),
          (select count(*) from tasks t where t.assignee_id = e.id and t.status not in ('COMPLETED','CANCELLED') and t.deadline < now()))
          order by e.full_name), '[]'))
      into v from employees e where e.org_id = p_org and e.status <> 'EXITED';
  elsif p_type = 'CRM_FUNNEL' then
    select jsonb_build_object('title', 'CRM funnel',
      'columns', jsonb_build_array('Source','New leads','Contacted','Qualified','Proposal','Negotiation','Won','Lost','Win rate %'),
      'rows', coalesce(jsonb_agg(jsonb_build_array(src, n, contacted, qualified, proposal, negotiation, won, lost,
                round(100.0 * won / nullif(won + lost, 0), 1)) order by n desc), '[]'))
      into v from (
        select source::text as src, count(*) as n,
               count(*) filter (where status not in ('NEW')) as contacted,
               count(*) filter (where status in ('QUALIFIED','PROPOSAL','NEGOTIATION','WON')) as qualified,
               count(*) filter (where status in ('PROPOSAL','NEGOTIATION','WON')) as proposal,
               count(*) filter (where status in ('NEGOTIATION','WON')) as negotiation,
               count(*) filter (where status = 'WON') as won, count(*) filter (where status = 'LOST') as lost
          from leads where org_id = p_org and duplicate_of is null and (created_at at time zone tz)::date between p_start and p_end
         group by source) f;
    v_notes := jsonb_build_array('Leads created in the period, by where they came from, and how far each has got (as of today). Duplicates excluded.');
  elsif p_type = 'PNL_MONTHLY' then
    with lines as (
      select 1 as o, 'Income' as section, 'Invoiced (taxable value)' as item,
             coalesce(sum(subtotal), 0) as amount from client_invoices
        where org_id = p_org and status not in ('DRAFT','VOID') and issue_date between p_start and p_end
      union all select 2, 'Income', 'GST on invoices (not income)', coalesce(sum(tax_amount), 0) from client_invoices
        where org_id = p_org and status not in ('DRAFT','VOID') and issue_date between p_start and p_end
      union all select 3, 'Cash', 'Client payments received', coalesce(sum(amount), 0) from invoice_payments
        where org_id = p_org and paid_on between p_start and p_end
      union all select 4, 'Income', 'VSM Scholars fees collected', coalesce(sum(amount), 0) from scholar_fee_payments
        where org_id = p_org and status = 'PAID' and paid_on between p_start and p_end
      union all select 10, 'Expenses', 'Expense: ' || category, sum(amount) from finance_expenses
        where org_id = p_org and status in ('APPROVED','PAID') and expense_date between p_start and p_end group by category
      union all select 20, 'Expenses', 'Payroll cost (gross + employer PF/ESI, approved runs, company total)',
             coalesce(sum(pe.gross_amount + pe.employer_contribution_amount), 0)
        from payroll_entries pe join payroll_runs pr on pr.id = pe.run_id
       where pr.org_id = p_org and pr.status in ('APPROVED','PROCESSED','PAID') and pr.period_start >= p_start and pr.period_end <= p_end
      union all select 30, 'Cash', 'Vendor payments made', coalesce(sum(amount), 0) from vendor_payments
        where org_id = p_org and paid_on between p_start and p_end)
    select jsonb_build_object('title', 'Profit & loss (management view)', 'columns', jsonb_build_array('Section','Item','Amount (Rs.)'),
      'rows', (select coalesce(jsonb_agg(jsonb_build_array(section, item, round(amount, 2)) order by o, item), '[]') from lines)
              || jsonb_build_array(jsonb_build_array('Result', 'Operating profit (invoiced + Scholars fees − expenses − payroll)',
                   (select round(coalesce(sum(case when o in (1, 4) then amount when o in (10, 20) then -amount else 0 end), 0), 2) from lines))))
      into v;
    v_notes := jsonb_build_array('Management view on accrual for invoices and cash for fees; not a statutory P&L. Payroll is a single company total — no individual salaries.');
  elsif p_type = 'SCHOLARS_ADMISSIONS' then
    select jsonb_build_object('title', 'VSM Scholars admissions',
      'columns', jsonb_build_array('Course','New enquiries','Enrolled','Conversion %','Fees collected (Rs.)','Fees outstanding (Rs.)'),
      'rows', coalesce(jsonb_agg(jsonb_build_array(c.name, x.enq, x.enr, round(100.0 * x.enr / nullif(x.enq, 0), 1), x.paid, x.due) order by c.code), '[]'))
      into v from scholar_courses c cross join lateral (select
        (select count(*) from scholar_students s where s.org_id = p_org and s.interested_course_id = c.id and (s.created_at at time zone tz)::date between p_start and p_end) as enq,
        (select count(*) from scholar_enrollments en join scholar_batches b on b.id = en.batch_id where b.course_id = c.id and (en.enrolled_at at time zone tz)::date between p_start and p_end) as enr,
        (select coalesce(sum(f.amount), 0) from scholar_fee_payments f join scholar_enrollments en on en.id = f.enrollment_id join scholar_batches b on b.id = en.batch_id
          where b.course_id = c.id and f.status = 'PAID' and f.paid_on between p_start and p_end) as paid,
        (select coalesce(sum(f.amount), 0) from scholar_fee_payments f join scholar_enrollments en on en.id = f.enrollment_id join scholar_batches b on b.id = en.batch_id
          where b.course_id = c.id and f.status = 'DUE' and f.due_on <= p_end) as due) x
     where c.org_id = p_org;
  elsif p_type = 'KPI_SUMMARY' then
    select jsonb_build_object('title', 'KPI summary',
      'columns', jsonb_build_array('Employee ID','Name','Post','KPI','Month','Value','Target','Status','Source','Verified'),
      'rows', coalesce(jsonb_agg(jsonb_build_array(e.employee_code, e.full_name, e.designation, k.name, to_char(kv.period_month, 'Mon YYYY'), kv.value, k.target,
          case when k.target is null then '-' when (k.direction = 'HIGHER' and kv.value >= k.target) or (k.direction = 'LOWER' and kv.value <= k.target) then 'Met' else 'Below' end,
          kv.source, case when kv.source = 'AUTO' or kv.verified_at is not null then 'Yes' else 'No' end)
          order by e.full_name, k.name, kv.period_month), '[]'))
      into v from kpi_values kv join kpi_definitions k on k.id = kv.kpi_id join employees e on e.id = kv.employee_id
     where kv.org_id = p_org and kv.period_month between date_trunc('month', p_start)::date and p_end;
  else
    raise exception 'Unknown report.';
  end if;
  return v || jsonb_build_object('notes', v_notes, 'period_start', p_start, 'period_end', p_end, 'type', p_type);
end $$;
revoke all on function report_data(uuid, text, date, date) from public, anon;
grant execute on function report_data(uuid, text, date, date) to authenticated;

-- ---------- Accountant pack (one month, multi-sheet) ----------
create or replace function accountant_pack(p_org uuid, p_start date, p_end date) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare v_payroll boolean;
begin
  if auth.uid() is not null and not (p_org = current_org_id() and has_perm('finance.export')) then
    raise exception 'Only people with finance export rights can download the accountant pack.' using errcode = '42501';
  end if;
  v_payroll := auth.uid() is null or has_perm('payroll.export');
  return jsonb_build_object(
    'Sales register', jsonb_build_array(jsonb_build_array('Invoice no','Date','Client','Client GSTIN','State','Taxable value','GST','Total','Status'))
      || coalesce((select jsonb_agg(jsonb_build_array(i.invoice_number, i.issue_date, c.name, c.gstin, c.state_code, i.subtotal, i.tax_amount, i.total_amount, i.status)
           order by i.issue_date, i.invoice_number) from client_invoices i join clients c on c.id = i.client_id
           where i.org_id = p_org and i.status not in ('DRAFT') and i.issue_date between p_start and p_end), '[]'),
    'Receipts', jsonb_build_array(jsonb_build_array('Date','Invoice no','Client','Amount','Method','Reference'))
      || coalesce((select jsonb_agg(jsonb_build_array(p.paid_on, i.invoice_number, c.name, p.amount, p.method, p.reference) order by p.paid_on)
           from invoice_payments p join client_invoices i on i.id = p.invoice_id join clients c on c.id = i.client_id
           where p.org_id = p_org and p.paid_on between p_start and p_end), '[]'),
    'Expenses', jsonb_build_array(jsonb_build_array('Code','Date','Type','Category','Description','Vendor','Amount','Status','Paid on','Reference'))
      || coalesce((select jsonb_agg(jsonb_build_array(x.expense_code, x.expense_date, x.expense_type, x.category, x.description,
             (select name from vendors where id = x.vendor_id), x.amount, x.status, x.paid_on, x.payment_reference) order by x.expense_date)
           from finance_expenses x where x.org_id = p_org and x.status in ('APPROVED','PAID') and x.expense_date between p_start and p_end), '[]'),
    'Vendor payments', jsonb_build_array(jsonb_build_array('Date','Vendor','Amount','Method','Reference'))
      || coalesce((select jsonb_agg(jsonb_build_array(vp.paid_on, v.name, vp.amount, vp.method, vp.reference) order by vp.paid_on)
           from vendor_payments vp join vendors v on v.id = vp.vendor_id where vp.org_id = p_org and vp.paid_on between p_start and p_end), '[]'),
    'Scholars fees', jsonb_build_array(jsonb_build_array('Receipt no','Paid on','Amount','Method','Reference'))
      || coalesce((select jsonb_agg(jsonb_build_array(f.receipt_no, f.paid_on, f.amount, f.method, f.reference) order by f.paid_on)
           from scholar_fee_payments f where f.org_id = p_org and f.status = 'PAID' and f.paid_on between p_start and p_end), '[]'),
    'Payroll totals', case when v_payroll then
         jsonb_build_array(jsonb_build_array('Run period','Status','Employees','Gross','Employee PF','Employee ESI','PT','TDS','Other deductions','Net pay','Employer PF','Employer ESI'))
      || coalesce((select jsonb_agg(jsonb_build_array(to_char(pr.period_start, 'DD Mon') || ' - ' || to_char(pr.period_end, 'DD Mon YYYY'), pr.status, x.n, x.gross,
             x.pf, x.esi, x.pt, x.tds, x.other, x.net, x.epf, x.eesi) order by pr.period_start)
           from payroll_runs pr cross join lateral (select count(*) as n, sum(gross_amount) as gross,
             sum(coalesce((statutory->>'pfEmployee')::numeric, 0)) as pf, sum(coalesce((statutory->>'esiEmployee')::numeric, 0)) as esi,
             sum(coalesce((statutory->>'pt')::numeric, 0)) as pt, sum(coalesce((statutory->>'tds')::numeric, 0)) as tds,
             sum(deductions_amount - employee_statutory_amount) as other, sum(net_amount) as net,
             sum(coalesce((statutory->>'pfEmployer')::numeric, 0)) as epf, sum(coalesce((statutory->>'esiEmployer')::numeric, 0)) as eesi
             from payroll_entries where run_id = pr.id) x
           where pr.org_id = p_org and pr.status in ('APPROVED','PROCESSED','PAID') and pr.period_start <= p_end and pr.period_end >= p_start), '[]')
      else jsonb_build_array(jsonb_build_array('Payroll totals need payroll export rights.')) end
  );
end $$;
revoke all on function accountant_pack(uuid, date, date) from public, anon;
grant execute on function accountant_pack(uuid, date, date) to authenticated;

-- Private bucket for generated files (read only through the app's signed links).
insert into storage.buckets(id, name, public) values ('reports', 'reports', false) on conflict (id) do nothing;

insert into role_permissions(org_id, role, permission)
select o.id, r.role::app_role, 'reports.schedule' from organizations o cross join (values ('ADMIN'),('OPERATIONS_MANAGER'),('HR_MANAGER')) r(role)
on conflict do nothing;
create or replace function seed_reports_on_sa() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then
    insert into role_permissions(org_id, role, permission)
    select new.org_id, r.role::app_role, 'reports.schedule' from (values ('ADMIN'),('OPERATIONS_MANAGER'),('HR_MANAGER')) r(role) on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists employees_seed_v_reports on employees;
create trigger employees_seed_v_reports after insert on employees for each row execute function seed_reports_on_sa();

-- >>> 0035_owners_onboarding_kyc.sql
-- =============================================================================
-- 0035 · Owners, who-can-add-whom, admins in every group, KYC onboarding, public profile cards.
--  • Owners: at most 2 per organisation — the Super Admin plus one co-owner chosen by the Super Admin. Full access.
--  • Adding people: people.manage (HR Manager / Admin) adds anyone below their level; people.onboard (HR post)
--    adds executives, employees and interns; people.add_team (managers / team leads) adds executives, employees
--    and interns who report to themselves. Employees can add nobody, and nobody deletes employees (exit instead).
--  • Owners and Admins are automatically members of every group chat.
--  • KYC: personal details form + supporting documents → HR verifies (kyc.verify). Auto chat message on joining.
--  • employee_card(): the basic, non-sensitive profile anyone in the company may see (for chat name links).
-- =============================================================================

-- ---------- Owners ----------
alter table employees add column if not exists is_owner boolean not null default false;
update employees set is_owner = true where role = 'SUPER_ADMIN' and not is_owner;

create or replace function guard_owners() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then new.is_owner := true; return new; end if;
  if tg_op = 'UPDATE' and new.is_owner is not distinct from old.is_owner then return new; end if;
  if tg_op = 'INSERT' and not new.is_owner then return new; end if;
  if auth.uid() is not null and not is_super_admin() and not is_owner_session() then
    raise exception 'Only the Super Admin can choose the co-owner.' using errcode = '42501';
  end if;
  if new.is_owner then
    if new.role not in ('ADMIN') then raise exception 'A co-owner must have the Admin role.' using errcode = '23514'; end if;
    if (select count(*) from employees where org_id = new.org_id and is_owner and status <> 'EXITED' and id <> new.id) >= 2 then
      raise exception 'There can only be 2 owners (the Super Admin and one co-owner).' using errcode = '23514';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists employees_guard_owners on employees;
create trigger employees_guard_owners before insert or update of is_owner, role on employees for each row execute function guard_owners();

-- has_perm: owners have every permission (same as the Super Admin). Keep employee_has_perm() in sync.
create or replace function has_perm(p text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((
    select case
      when e.role = 'SUPER_ADMIN' or e.is_owner then true
      when exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p
                   and o.effect = 'DENY' and (o.expires_at is null or o.expires_at > now())) then false
      when exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p
                   and o.effect = 'GRANT' and (o.expires_at is null or o.expires_at > now())) then true
      when exists (select 1 from role_permissions rp where rp.org_id = e.org_id and rp.role = e.role and rp.permission = p) then true
      else not is_sensitive_permission(p) and exists (
        select 1 from designations d where d.org_id = e.org_id and d.is_active and e.designation is not null
          and lower(d.title) = lower(e.designation) and p = any(d.grants))
    end
    from employees e where e.user_id = auth.uid() and e.status <> 'EXITED' limit 1), false)
$$;
create or replace function employee_has_perm(p_emp uuid, p text) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((
    select case
      when e.role = 'SUPER_ADMIN' or e.is_owner then true
      when exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p
                   and o.effect = 'DENY' and (o.expires_at is null or o.expires_at > now())) then false
      when exists (select 1 from employee_permission_overrides o where o.employee_id = e.id and o.permission = p
                   and o.effect = 'GRANT' and (o.expires_at is null or o.expires_at > now())) then true
      when exists (select 1 from role_permissions rp where rp.org_id = e.org_id and rp.role = e.role and rp.permission = p) then true
      else not is_sensitive_permission(p) and exists (
        select 1 from designations d where d.org_id = e.org_id and d.is_active and e.designation is not null
          and lower(d.title) = lower(e.designation) and p = any(d.grants))
    end
    from employees e where e.id = p_emp and e.status <> 'EXITED'), false)
$$;
revoke all on function employee_has_perm(uuid, text) from public, anon, authenticated;

create or replace function my_context() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'employee_id', e.id, 'org_id', e.org_id, 'org_name', o.name, 'timezone', o.timezone,
    'full_name', e.full_name, 'email', e.official_email, 'designation', e.designation,
    'role', e.role, 'role_level', role_level(e.role), 'photo_url', e.photo_url, 'is_owner', e.is_owner,
    'employee_code', e.employee_code,
    'permissions', case when e.role = 'SUPER_ADMIN' or e.is_owner then to_jsonb(array['*'])
      else coalesce((select jsonb_agg(ep.permission order by ep.permission) from effective_permissions(e.id) ep), '[]'::jsonb) end
  )
  from employees e join organizations o on o.id = e.org_id
  where e.user_id = auth.uid() and e.status <> 'EXITED'
  limit 1
$$;

-- KYC data (Aadhaar/PAN/bank) is sensitive: only the Super Admin may delegate kyc.* beyond the seeded roles,
-- and a post can never grant it.
create or replace function is_sensitive_permission(p text) returns boolean language sql immutable as $$
 select p like 'payroll.%' or p like 'salary.%' or p like 'finance.%' or p like 'kyc.%'
   or p in ('roles.manage','audit.view','settings.manage','communication.moderate','communication.channel_manage',
            'teams.manage','time.approve_all','quality.manage','calendar.manage','people.reset_password')
$$;

-- ---------- Who may add whom ----------
create or replace function can_add_employee(p_role app_role, p_manager uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select current_employee_id() is not null and (
    (has_perm('people.manage') and can_manage_role(p_role))
    or (p_role in ('SALES_EXECUTIVE','EMPLOYEE','INTERN') and has_perm('people.onboard'))
    or (p_role in ('SALES_EXECUTIVE','EMPLOYEE','INTERN') and has_perm('people.add_team') and p_manager = current_employee_id()))
$$;
grant execute on function can_add_employee(app_role, uuid) to authenticated;

drop policy if exists employees_insert on employees;
create policy employees_insert on employees for insert to authenticated
  with check (org_id = current_org_id() and can_add_employee(role, manager_id) and not is_owner);
-- Nobody deletes people from the app: they are exited (records stay for payroll, audit and law).
revoke delete on employees from authenticated;

create or replace function employees_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); v_sa boolean := is_super_admin();
begin
  if auth.uid() is null then return new; end if;   -- service role / migrations
  if tg_op = 'UPDATE' then
    if new.org_id <> old.org_id then raise exception 'org_id is immutable' using errcode='42501'; end if;
    if new.user_id is distinct from old.user_id and not v_sa and my_level() < 90 then
      raise exception 'only administrators can relink accounts' using errcode='42501';
    end if;
    if new.role <> old.role and old.id = v_me then
      raise exception 'you cannot change your own role' using errcode='42501';
    end if;
    -- Nobody edits a colleague at or above their own level (Super Admin excepted); owners only by the Super Admin.
    if old.id <> v_me and not v_sa and (role_level(old.role) >= my_level() or old.is_owner) then
      raise exception 'you can only manage people below your level' using errcode='42501';
    end if;
    if new.role <> old.role and not has_perm('roles.manage') and not has_perm('people.manage') then
      raise exception 'people.manage required to change roles' using errcode='42501';
    end if;
    if new.role <> old.role and not can_manage_role(new.role) then
      raise exception 'you can only assign roles below your own level' using errcode='42501';
    end if;
  else
    if not can_add_employee(new.role, new.manager_id) then
      raise exception 'You can''t add someone with that role. Managers add executives and interns to their own team; HR adds everyone else.' using errcode='42501';
    end if;
  end if;
  return new;
end $$;

create or replace function seed_access_0035(p_org uuid) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into role_permissions(org_id, role, permission)
  select p_org, r.role::app_role, r.perm from (values
    ('ADMIN','people.onboard'),('HR_MANAGER','people.onboard'),
    ('OPERATIONS_MANAGER','people.add_team'),('DEPARTMENT_MANAGER','people.add_team'),('TEAM_LEAD','people.add_team'),('PROJECT_MANAGER','people.add_team'),
    ('ADMIN','kyc.verify'),('HR_MANAGER','kyc.verify')) r(role, perm)
  on conflict do nothing
$$;
revoke all on function seed_access_0035(uuid) from public, anon, authenticated;
select seed_access_0035(id) from organizations;
create or replace function seed_access_on_sa() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then perform seed_access_0035(new.org_id); end if;
  return new;
end $$;
drop trigger if exists employees_seed_w_access on employees;
create trigger employees_seed_w_access after insert on employees for each row execute function seed_access_on_sa();
-- The HR post (not the HR Manager role) can onboard executives and interns.
update designations set grants = (select array_agg(distinct g) from unnest(grants || array['people.onboard','people.view_all']) g)
 where lower(title) in ('hr executive','hr', 'hr generalist', 'hr associate') and not ('people.onboard' = any(grants));

-- ---------- Owners & Admins are in every group ----------
create or replace function add_leaders_to_channel() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.channel_type = 'DIRECT' then return new; end if;
  insert into chat_channel_members(channel_id, employee_id, member_role)
  select new.id, e.id, 'MODERATOR' from employees e
   where e.org_id = new.org_id and e.status <> 'EXITED' and (e.is_owner or e.role in ('SUPER_ADMIN','ADMIN'))
  on conflict do nothing;
  return new;
end $$;
drop trigger if exists chat_channels_add_leaders on chat_channels;
create trigger chat_channels_add_leaders after insert on chat_channels for each row execute function add_leaders_to_channel();
-- A new owner/admin joins every existing group.
create or replace function add_leader_to_channels() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.status <> 'EXITED' and (new.is_owner or new.role in ('SUPER_ADMIN','ADMIN'))
     and (tg_op = 'INSERT' or not (old.is_owner or old.role in ('SUPER_ADMIN','ADMIN'))) then
    insert into chat_channel_members(channel_id, employee_id, member_role)
    select c.id, new.id, 'MODERATOR' from chat_channels c where c.org_id = new.org_id and c.channel_type <> 'DIRECT' and c.archived_at is null
    on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists employees_join_all_groups on employees;
create trigger employees_join_all_groups after insert or update of role, is_owner on employees for each row execute function add_leader_to_channels();
insert into chat_channel_members(channel_id, employee_id, member_role)
select c.id, e.id, 'MODERATOR' from chat_channels c join employees e on e.org_id = c.org_id
 where c.channel_type <> 'DIRECT' and c.archived_at is null and e.status <> 'EXITED' and (e.is_owner or e.role in ('SUPER_ADMIN','ADMIN'))
on conflict do nothing;

-- ---------- Public profile card ----------
-- What any colleague may see about anyone in the company (no salary, documents, KYC or personal contact details).
create or replace function employee_card(p_emp uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', e.id, 'full_name', e.full_name, 'employee_code', e.employee_code, 'designation', e.designation,
    'role', e.role, 'is_owner', e.is_owner, 'photo_url', e.photo_url, 'official_email', e.official_email, 'status', e.status,
    'work_location', e.work_location, 'joining_date', e.joining_date,
    'department', (select name from departments where id = e.department_id),
    'manager', (select jsonb_build_object('id', m.id, 'full_name', m.full_name) from employees m where m.id = e.manager_id),
    'teams', coalesce((select jsonb_agg(jsonb_build_object('name', t.name, 'role', tm.member_role) order by t.name)
                       from org_team_members tm join org_teams t on t.id = tm.team_id where tm.employee_id = e.id), '[]'))
  from employees e where e.id = p_emp and e.org_id = current_org_id() and current_employee_id() is not null
$$;
revoke all on function employee_card(uuid) from public, anon;
grant execute on function employee_card(uuid) to authenticated;

-- ---------- KYC ----------
create or replace function kyc_required_docs() returns text[] language sql immutable as $$
  select array['PHOTO','AADHAAR','PAN','ADDRESS_PROOF','BANK_PROOF','EDUCATION']
$$;

create table if not exists kyc_profiles (
  employee_id uuid primary key references employees(id) on delete cascade,
  org_id uuid not null references organizations(id) on delete cascade,
  status text not null default 'NOT_STARTED' check (status in ('NOT_STARTED','DRAFT','SUBMITTED','CHANGES_REQUESTED','VERIFIED')),
  date_of_birth date check (date_of_birth between '1940-01-01' and current_date - interval '16 years'),
  father_name text check (length(father_name) <= 120),
  personal_email text check (personal_email is null or personal_email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  personal_phone text check (personal_phone is null or personal_phone ~ '^\+?[0-9]{10,13}$'),
  current_address text check (length(current_address) <= 400),
  permanent_address text check (length(permanent_address) <= 400),
  emergency_name text check (length(emergency_name) <= 120),
  emergency_relation text check (length(emergency_relation) <= 40),
  emergency_phone text check (emergency_phone is null or emergency_phone ~ '^\+?[0-9]{10,13}$'),
  blood_group text check (blood_group is null or blood_group in ('A+','A-','B+','B-','AB+','AB-','O+','O-')),
  highest_education text check (length(highest_education) <= 160),
  pan text check (pan is null or pan ~ '^[A-Z]{5}[0-9]{4}[A-Z]$'),
  aadhaar_last4 text check (aadhaar_last4 is null or aadhaar_last4 ~ '^[0-9]{4}$'),   -- never the full Aadhaar number
  bank_account_holder text check (length(bank_account_holder) <= 120),
  bank_account_no text check (bank_account_no is null or bank_account_no ~ '^[0-9]{9,18}$'),
  bank_ifsc text check (bank_ifsc is null or bank_ifsc ~ '^[A-Z]{4}0[A-Z0-9]{6}$'),
  declaration_accepted boolean not null default false,
  requested_at timestamptz, submitted_at timestamptz,
  reviewed_by uuid references employees(id), reviewed_at timestamptz,
  review_note text check (length(review_note) <= 1000),
  updated_at timestamptz not null default now()
);
create table if not exists kyc_documents (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  doc_type text not null check (doc_type in ('PHOTO','AADHAAR','PAN','ADDRESS_PROOF','BANK_PROOF','EDUCATION','EXPERIENCE','RELIEVING','OTHER')),
  storage_path text not null unique,
  original_name text not null check (length(original_name) between 1 and 255),
  mime_type text not null check (mime_type in ('application/pdf','image/jpeg','image/png','image/webp')),
  size_bytes bigint not null check (size_bytes between 1 and 5242880),
  status text not null default 'PENDING' check (status in ('PENDING','VERIFIED','REJECTED','REPLACED')),
  review_note text check (length(review_note) <= 500),
  reviewed_by uuid references employees(id), reviewed_at timestamptz,
  uploaded_at timestamptz not null default now(),
  check (storage_path like org_id::text || '/' || employee_id::text || '/%')
);
create index if not exists kyc_documents_emp on kyc_documents(employee_id, doc_type, uploaded_at desc);
drop trigger if exists kyc_profiles_touch on kyc_profiles;
create trigger kyc_profiles_touch before update on kyc_profiles for each row execute function touch_updated_at();

alter table kyc_profiles enable row level security;
alter table kyc_documents enable row level security;
drop policy if exists kyc_read on kyc_profiles;
create policy kyc_read on kyc_profiles for select to authenticated
  using (org_id = current_org_id() and (employee_id = current_employee_id() or has_perm('kyc.verify')));
drop policy if exists kyc_self_update on kyc_profiles;
create policy kyc_self_update on kyc_profiles for update to authenticated
  using (employee_id = current_employee_id() and status in ('NOT_STARTED','DRAFT','CHANGES_REQUESTED'))
  with check (employee_id = current_employee_id() and status in ('NOT_STARTED','DRAFT','CHANGES_REQUESTED'));
revoke insert, update, delete on kyc_profiles from authenticated;
grant update (date_of_birth, father_name, personal_email, personal_phone, current_address, permanent_address, emergency_name,
  emergency_relation, emergency_phone, blood_group, highest_education, pan, aadhaar_last4, bank_account_holder, bank_account_no,
  bank_ifsc, declaration_accepted) on kyc_profiles to authenticated;
drop policy if exists kyc_docs_read on kyc_documents;
create policy kyc_docs_read on kyc_documents for select to authenticated
  using (org_id = current_org_id() and (employee_id = current_employee_id() or has_perm('kyc.verify')));
drop policy if exists kyc_docs_insert on kyc_documents;
create policy kyc_docs_insert on kyc_documents for insert to authenticated
  with check (org_id = current_org_id() and employee_id = current_employee_id() and status = 'PENDING' and reviewed_by is null
              and exists (select 1 from kyc_profiles k where k.employee_id = current_employee_id() and k.status in ('NOT_STARTED','DRAFT','CHANGES_REQUESTED')));
revoke update, delete on kyc_documents from authenticated;

-- A new upload of the same type replaces the older pending/rejected one (nothing is deleted).
create or replace function kyc_doc_replace() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  update kyc_documents set status = 'REPLACED'
   where employee_id = new.employee_id and doc_type = new.doc_type and id <> new.id and status in ('PENDING','REJECTED')
     and new.doc_type not in ('EDUCATION','EXPERIENCE','OTHER');
  update kyc_profiles set status = 'DRAFT' where employee_id = new.employee_id and status = 'NOT_STARTED';
  return new;
end $$;
drop trigger if exists kyc_documents_replace on kyc_documents;
create trigger kyc_documents_replace after insert on kyc_documents for each row execute function kyc_doc_replace();
create or replace function kyc_profile_draft() returns trigger language plpgsql as $$
begin
  if new.status = 'NOT_STARTED' and old.status = 'NOT_STARTED' then new.status := 'DRAFT'; end if;
  return new;
end $$;
drop trigger if exists kyc_profiles_draft on kyc_profiles;
create trigger kyc_profiles_draft before update on kyc_profiles for each row execute function kyc_profile_draft();

insert into storage.buckets(id, name, public) values ('kyc-documents', 'kyc-documents', false) on conflict (id) do nothing;
drop policy if exists "kyc upload own" on storage.objects;
create policy "kyc upload own" on storage.objects for insert to authenticated
  with check (bucket_id = 'kyc-documents' and (storage.foldername(name))[1] = current_org_id()::text
              and (storage.foldername(name))[2] = current_employee_id()::text);
drop policy if exists "kyc read" on storage.objects;
create policy "kyc read" on storage.objects for select to authenticated
  using (bucket_id = 'kyc-documents' and (storage.foldername(name))[1] = current_org_id()::text
         and ((storage.foldername(name))[2] = current_employee_id()::text or has_perm('kyc.verify')));

-- Send the "please complete your KYC" chat message (from the sender to the employee) + notification.
create or replace function kyc_send_request(p_emp uuid, p_sender uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare e employees; v_key text; v_ch uuid; v_first text;
begin
  select * into e from employees where id = p_emp;
  if e.id is null or e.role = 'SUPER_ADMIN' or p_sender is null or p_sender = p_emp then return; end if;
  if not exists (select 1 from employees where id = p_sender and org_id = e.org_id and status <> 'EXITED') then return; end if;
  insert into kyc_profiles(employee_id, org_id) values (e.id, e.org_id) on conflict do nothing;
  update kyc_profiles set requested_at = now() where employee_id = e.id;
  v_key := least(p_sender::text, p_emp::text) || ':' || greatest(p_sender::text, p_emp::text);
  insert into chat_channels(org_id, name, channel_type, direct_key, created_by)
  values (e.org_id, 'Direct message', 'DIRECT', v_key, p_sender)
  on conflict (org_id, direct_key) do update set direct_key = excluded.direct_key returning id into v_ch;
  insert into chat_channel_members(channel_id, employee_id, member_role) values (v_ch, p_sender, 'OWNER'), (v_ch, p_emp, 'MEMBER') on conflict do nothing;
  v_first := split_part(e.full_name, ' ', 1);
  insert into chat_messages(org_id, channel_id, author_id, body) values (e.org_id, v_ch, p_sender,
    'Hi ' || v_first || ' 👋 VSM family mein welcome! Please apna KYC complete kar do — Menu → My KYC (/kyc).' || chr(10) ||
    'Form mein personal details, emergency contact aur bank details bharo, aur ye documents upload karo:' || chr(10) ||
    '• Passport-size photo' || chr(10) || '• Aadhaar (masked copy — sirf last 4 digits dikhne chahiye)' || chr(10) ||
    '• PAN card' || chr(10) || '• Address proof' || chr(10) || '• Cancelled cheque / passbook' || chr(10) || '• Highest qualification certificate' || chr(10) ||
    'Submit karte hi HR verify karega. Koi doubt ho toh yahin message karo.');
  perform notify(e.org_id, e.id, 'SYSTEM', 'Complete your KYC', 'Fill the form and upload your documents so HR can verify them.', '/kyc', 'kyc-request-' || e.id || '-' || to_char(now(), 'YYYYMMDDHH24MI'));
end $$;
revoke all on function kyc_send_request(uuid, uuid) from public, anon, authenticated;

create or replace function kyc_on_employee_created() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then return new; end if;
  insert into kyc_profiles(employee_id, org_id) values (new.id, new.org_id) on conflict do nothing;
  if current_employee_id() is not null then perform kyc_send_request(new.id, current_employee_id()); end if;
  return new;
end $$;
drop trigger if exists employees_kyc_request on employees;
create trigger employees_kyc_request after insert on employees for each row execute function kyc_on_employee_created();
insert into kyc_profiles(employee_id, org_id) select id, org_id from employees where role <> 'SUPER_ADMIN' and status <> 'EXITED' on conflict do nothing;

-- HR: (re)send the KYC reminder.
create or replace function kyc_remind(p_emp uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not has_perm('kyc.verify') and not has_perm('people.manage') then raise exception 'Only HR can send KYC reminders.' using errcode = '42501'; end if;
  if not exists (select 1 from employees where id = p_emp and org_id = current_org_id()) then raise exception 'Unknown employee.' using errcode = '42501'; end if;
  if exists (select 1 from kyc_profiles where employee_id = p_emp and status = 'VERIFIED') then raise exception 'KYC is already verified.'; end if;
  perform kyc_send_request(p_emp, current_employee_id());
end $$;

-- Employee submits: checks the required fields and documents.
create or replace function kyc_submit() returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare k kyc_profiles; v_missing text[]; d text; v_hr record;
begin
  select * into k from kyc_profiles where employee_id = current_employee_id() for update;
  if k.employee_id is null then raise exception 'No KYC form for your account.' using errcode = '42501'; end if;
  if k.status not in ('NOT_STARTED','DRAFT','CHANGES_REQUESTED') then raise exception 'Your KYC is already submitted.'; end if;
  v_missing := array_remove(array[
    case when k.date_of_birth is null then 'date of birth' end, case when k.father_name is null then 'father''s name' end,
    case when k.personal_phone is null then 'personal phone' end, case when k.current_address is null then 'current address' end,
    case when k.permanent_address is null then 'permanent address' end, case when k.emergency_name is null or k.emergency_phone is null then 'emergency contact' end,
    case when k.pan is null then 'PAN' end, case when k.aadhaar_last4 is null then 'Aadhaar last 4 digits' end,
    case when k.bank_account_no is null or k.bank_ifsc is null or k.bank_account_holder is null then 'bank details' end,
    case when not k.declaration_accepted then 'the declaration' end], null);
  foreach d in array kyc_required_docs() loop
    if not exists (select 1 from kyc_documents where employee_id = k.employee_id and doc_type = d and status in ('PENDING','VERIFIED')) then
      v_missing := v_missing || (lower(replace(d, '_', ' ')) || ' document');
    end if;
  end loop;
  if cardinality(v_missing) > 0 then raise exception 'Still missing: %.', array_to_string(v_missing, ', '); end if;
  update kyc_profiles set status = 'SUBMITTED', submitted_at = now() where employee_id = k.employee_id;
  for v_hr in select e.id from employees e where e.org_id = k.org_id and e.status <> 'EXITED' and e.id <> k.employee_id
                and employee_has_perm(e.id, 'kyc.verify') and e.role <> 'SUPER_ADMIN' loop
    perform notify(k.org_id, v_hr.id, 'SYSTEM', 'KYC submitted · ' || (select full_name from employees where id = k.employee_id),
      'Documents are ready to verify.', '/people/kyc?e=' || k.employee_id, 'kyc-sub-' || k.employee_id || '-' || extract(epoch from now())::bigint);
  end loop;
end $$;

-- HR reviews one document.
create or replace function kyc_review_document(p_doc uuid, p_decision text, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare d kyc_documents;
begin
  select * into d from kyc_documents where id = p_doc and org_id = current_org_id() for update;
  if d.id is null or not has_perm('kyc.verify') then raise exception 'Only HR can verify KYC documents.' using errcode = '42501'; end if;
  if d.employee_id = current_employee_id() then raise exception 'You can''t verify your own documents.' using errcode = '42501'; end if;
  if p_decision not in ('VERIFIED','REJECTED') then raise exception 'Unknown decision.'; end if;
  if p_decision = 'REJECTED' and length(trim(coalesce(p_note, ''))) < 3 then raise exception 'Say why the document is rejected.'; end if;
  update kyc_documents set status = p_decision, review_note = nullif(trim(p_note), ''), reviewed_by = current_employee_id(), reviewed_at = now() where id = p_doc;
end $$;

-- HR decides the whole KYC. Verified → PAN/bank copied into payroll details where those are still empty.
create or replace function kyc_review(p_emp uuid, p_decision text, p_note text default null) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare k kyc_profiles; d text; v_sender uuid := current_employee_id();
begin
  select * into k from kyc_profiles where employee_id = p_emp and org_id = current_org_id() for update;
  if k.employee_id is null or not has_perm('kyc.verify') then raise exception 'Only HR can verify KYC.' using errcode = '42501'; end if;
  if p_emp = current_employee_id() then raise exception 'You can''t verify your own KYC.' using errcode = '42501'; end if;
  if k.status <> 'SUBMITTED' then raise exception 'Only submitted KYC can be reviewed.'; end if;
  if p_decision = 'VERIFIED' then
    foreach d in array kyc_required_docs() loop
      if not exists (select 1 from kyc_documents where employee_id = p_emp and doc_type = d and status = 'VERIFIED') then
        raise exception 'Verify every required document first (% is not verified).', lower(replace(d, '_', ' '));
      end if;
    end loop;
    update kyc_profiles set status = 'VERIFIED', reviewed_by = v_sender, reviewed_at = now(), review_note = nullif(trim(p_note), '') where employee_id = p_emp;
    insert into employee_statutory(employee_id, org_id) values (p_emp, k.org_id) on conflict do nothing;
    update employee_statutory set pan = coalesce(pan, k.pan), bank_account_no = coalesce(bank_account_no, k.bank_account_no),
           bank_ifsc = coalesce(bank_ifsc, k.bank_ifsc), bank_account_holder = coalesce(bank_account_holder, k.bank_account_holder)
     where employee_id = p_emp;
    perform notify(k.org_id, p_emp, 'SYSTEM', 'KYC verified ✓', 'Thanks — HR has verified your documents.', '/kyc', 'kyc-ok-' || p_emp);
  elsif p_decision = 'CHANGES_REQUESTED' then
    if length(trim(coalesce(p_note, ''))) < 3 then raise exception 'Tell them what to fix.'; end if;
    update kyc_profiles set status = 'CHANGES_REQUESTED', reviewed_by = v_sender, reviewed_at = now(), review_note = trim(p_note) where employee_id = p_emp;
    perform notify(k.org_id, p_emp, 'SYSTEM', 'KYC needs changes', left(trim(p_note), 160), '/kyc', 'kyc-chg-' || p_emp || '-' || extract(epoch from now())::bigint);
  else
    raise exception 'Unknown decision.';
  end if;
  perform log_audit('kyc.' || lower(p_decision), 'employee', p_emp::text, '{}');   -- no numbers in the audit log
end $$;
revoke all on function kyc_submit(), kyc_review_document(uuid, text, text), kyc_review(uuid, text, text), kyc_remind(uuid) from public, anon;
grant execute on function kyc_submit(), kyc_review_document(uuid, text, text), kyc_review(uuid, text, text), kyc_remind(uuid) to authenticated;

-- Employees can't delete key results (even on their own OKR); OKR admins and managers of the owner can.
drop policy if exists kr_write on okr_key_results;
drop policy if exists kr_insert on okr_key_results;
create policy kr_insert on okr_key_results for insert to authenticated
  with check (org_id = current_org_id() and can_edit_objective(objective_id));
drop policy if exists kr_update on okr_key_results;
create policy kr_update on okr_key_results for update to authenticated
  using (org_id = current_org_id() and can_edit_objective(objective_id)) with check (org_id = current_org_id() and can_edit_objective(objective_id));
drop policy if exists kr_delete on okr_key_results;
create policy kr_delete on okr_key_results for delete to authenticated
  using (org_id = current_org_id() and (has_perm('okr.manage')
         or exists (select 1 from okr_objectives o where o.id = objective_id and o.owner_id <> current_employee_id() and can_edit_objective(o.id))));

-- Teams the signed-in person may add members to (for the "Add to team" picker).
create or replace function my_manageable_teams() returns table(id uuid, name text)
language sql stable security definer set search_path = public, pg_temp as $$
  select t.id, t.name from org_teams t where t.org_id = current_org_id() and t.is_active and can_manage_team(t.id) order by t.name
$$;
revoke all on function my_manageable_teams() from public, anon;
grant execute on function my_manageable_teams() to authenticated;

-- >>> 0036_duplicate_lookup.sql
-- =============================================================================
-- 0036 · Say WHO already uses an email / Employee ID when adding someone fails as a duplicate.
-- Only for people allowed to add employees; returns the minimum needed to find the existing record.
-- =============================================================================
create or replace function find_employee_conflict(p_email text, p_code text) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', e.id, 'employee_code', e.employee_code, 'full_name', e.full_name, 'status', e.status,
           'official_email', e.official_email,
           'field', case when lower(e.official_email) = lower(btrim(coalesce(p_email, ''))) then 'email' else 'code' end)
  from employees e
  where e.org_id = current_org_id()
    and (has_perm('people.manage') or has_perm('people.onboard') or has_perm('people.add_team'))
    and (lower(e.official_email) = lower(btrim(coalesce(p_email, '')))
         or (nullif(btrim(coalesce(p_code, '')), '') is not null and upper(e.employee_code) = upper(btrim(p_code))))
  order by (lower(e.official_email) = lower(btrim(coalesce(p_email, '')))) desc
  limit 1
$$;
revoke all on function find_employee_conflict(text, text) from public, anon;
grant execute on function find_employee_conflict(text, text) to authenticated;

-- >>> 0037_employee_links_repair.sql
-- =============================================================================
-- 0037 · Make sure the employee → manager / department / shift links exist on every database, then ask the
-- Supabase API (PostgREST) to reload its schema cache so the app can use them straight away.
-- Safe to run any number of times.
-- =============================================================================
do $$
begin
  if not exists (select 1 from pg_constraint c join pg_attribute a on a.attrelid = c.conrelid and a.attnum = any(c.conkey)
                 where c.conrelid = 'public.employees'::regclass and c.contype = 'f' and a.attname = 'manager_id') then
    update employees e set manager_id = null where manager_id is not null and not exists (select 1 from employees m where m.id = e.manager_id);
    alter table employees add constraint employees_manager_id_fkey foreign key (manager_id) references employees(id) on delete set null;
  end if;
  if not exists (select 1 from pg_constraint c join pg_attribute a on a.attrelid = c.conrelid and a.attnum = any(c.conkey)
                 where c.conrelid = 'public.employees'::regclass and c.contype = 'f' and a.attname = 'department_id') then
    update employees e set department_id = null where department_id is not null and not exists (select 1 from departments d where d.id = e.department_id);
    alter table employees add constraint employees_department_id_fkey foreign key (department_id) references departments(id) on delete set null;
  end if;
  if not exists (select 1 from pg_constraint c join pg_attribute a on a.attrelid = c.conrelid and a.attnum = any(c.conkey)
                 where c.conrelid = 'public.employees'::regclass and c.contype = 'f' and a.attname = 'shift_id') then
    update employees e set shift_id = null where shift_id is not null and not exists (select 1 from shifts s where s.id = e.shift_id);
    alter table employees add constraint employees_shift_id_fkey foreign key (shift_id) references shifts(id) on delete set null;
  end if;
end $$;

notify pgrst, 'reload schema';

-- >>> 0038_auth_login_lookup.sql
-- =============================================================================
-- 0038 · Find an existing Supabase login by email (service role only), so a welcome email can re-use a login left
-- over from an earlier attempt instead of failing with "already registered". Never callable from the browser.
-- =============================================================================
create or replace function auth_login_for_email(p_email text) returns jsonb
language sql stable security definer set search_path = public, auth, pg_temp as $$
  select jsonb_build_object('user_id', u.id,
           'employee_id', e.id, 'employee_name', e.full_name, 'employee_org', e.org_id, 'is_super_admin', coalesce(e.role = 'SUPER_ADMIN', false))
  from auth.users u left join public.employees e on e.user_id = u.id
  where lower(u.email) = lower(btrim(p_email))
  limit 1
$$;
revoke all on function auth_login_for_email(text) from public, anon, authenticated;

-- >>> 0039_chat_files_delivery.sql
-- =============================================================================
-- 0039 · Chat: any file type up to 50 MB (direct browser upload), and "delivered" ticks.
-- 50 MB is the Supabase Free-plan per-file maximum; on Pro raise it in Storage settings and here.
-- =============================================================================
update storage.buckets set allowed_mime_types = null, file_size_limit = 52428800 where id = 'chat-files';

do $$
declare c record;
begin
  for c in select conname from pg_constraint where conrelid = 'public.chat_attachments'::regclass and contype = 'c'
            and (pg_get_constraintdef(oid) ilike '%mime_type%' or pg_get_constraintdef(oid) ilike '%file_size%') loop
    execute format('alter table chat_attachments drop constraint %I', c.conname);
  end loop;
end $$;
alter table chat_attachments add constraint chat_attachments_mime_type_check check (length(mime_type) between 3 and 200);
alter table chat_attachments add constraint chat_attachments_file_size_check check (file_size between 1 and 52428800);
alter table chat_attachments drop constraint if exists chat_attachments_file_name_check;
alter table chat_attachments add constraint chat_attachments_file_name_check check (length(file_name) between 1 and 255);

-- Delivered = the person's app has been open since the message arrived (refreshed by the app every ~20 s).
alter table chat_channel_members add column if not exists last_delivered_at timestamptz;
create or replace function chat_mark_delivered() returns void
language sql security definer set search_path = public, pg_temp as $$
  update chat_channel_members set last_delivered_at = now()
   where employee_id = current_employee_id() and (last_delivered_at is null or last_delivered_at < now() - interval '15 seconds')
$$;
revoke all on function chat_mark_delivered() from public, anon;
grant execute on function chat_mark_delivered() to authenticated;

-- >>> 0040_chat_unread_email_team_tasks.sql
-- =============================================================================
-- 0040 · (A) Email people about chat messages unseen for 2+ hours. (B) Assign tasks to a whole team.
-- =============================================================================

-- ---------- (A) Unread chat reminder emails ----------
-- One email per person per batch: "You have N unread messages in X, Y". No message text in the email.
-- A person is emailed again only when NEW messages have waited 2 hours since the previous reminder.
-- Respects Notification settings → Chat → Email (muted / digest).
create table if not exists chat_unread_reminders (
  employee_id uuid primary key references employees(id) on delete cascade,
  org_id uuid not null references organizations(id) on delete cascade,
  last_sent_at timestamptz not null
);
alter table chat_unread_reminders enable row level security;
revoke insert, update, delete on chat_unread_reminders from authenticated, anon;  -- RLS with no policy: nobody reads it from the app

create or replace function chat_send_unread_reminders(p_hours int default 2) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record; n int := 0;
begin
  for r in
    with unread as (
      select mb.employee_id, c.org_id, c.id as channel_id, c.channel_type, c.name as channel_name,
             count(*) as cnt, min(m.created_at) as oldest, max(m.created_at) as newest
        from chat_channel_members mb
        join chat_channels c on c.id = mb.channel_id and c.archived_at is null
        join chat_messages m on m.channel_id = c.id and m.author_id <> mb.employee_id and m.deleted_at is null
                            and m.created_at > coalesce(mb.last_read_at, '-infinity'::timestamptz)
       group by mb.employee_id, c.org_id, c.id, c.channel_type, c.name)
    select u.employee_id, u.org_id, e.official_email, e.full_name, sum(u.cnt)::int as total,
           jsonb_agg(jsonb_build_object(
             'name', case when u.channel_type = 'DIRECT' then coalesce((
                       select o.full_name from chat_channel_members x join employees o on o.id = x.employee_id
                        where x.channel_id = u.channel_id and x.employee_id <> u.employee_id limit 1), 'Direct message')
                     else u.channel_name end,
             'count', u.cnt, 'channel_id', u.channel_id) order by u.newest desc) as chats
      from unread u
      join employees e on e.id = u.employee_id and e.status <> 'EXITED' and e.user_id is not null
      left join chat_unread_reminders rr on rr.employee_id = u.employee_id
     group by u.employee_id, u.org_id, e.official_email, e.full_name, rr.last_sent_at
    having min(u.oldest) < now() - make_interval(hours => p_hours)
       -- something new has waited the full time since the last reminder
       and bool_or(u.newest > coalesce(rr.last_sent_at, '-infinity'::timestamptz)
                   and exists (select 1 from chat_messages m2 where m2.channel_id = u.channel_id
                                 and m2.author_id <> u.employee_id and m2.deleted_at is null
                                 and m2.created_at > coalesce(rr.last_sent_at, '-infinity'::timestamptz)
                                 and m2.created_at < now() - make_interval(hours => p_hours)
                                 and m2.created_at > coalesce((select last_read_at from chat_channel_members z
                                                               where z.channel_id = u.channel_id and z.employee_id = u.employee_id), '-infinity'::timestamptz)))
  loop
    -- Sent straight away (not held for the daily digest); skipped only if the person muted chat emails.
    if not exists (select 1 from notification_preferences np where np.employee_id = r.employee_id
                    and np.category = 'CHAT' and np.channel = 'EMAIL' and np.mode = 'MUTED') then
      insert into email_outbox(org_id, to_email, recipient_employee_id, template, payload, dedupe_key, status)
      values (r.org_id, lower(trim(r.official_email)), r.employee_id, 'chat.unread_reminder',
              jsonb_build_object('name', split_part(r.full_name, ' ', 1), 'total', r.total, 'chats',
                (select jsonb_agg(x) from (select x from jsonb_array_elements(r.chats) x limit 5) s)),
              'chat-unread-' || r.employee_id || '-' || to_char(now(), 'YYYYMMDDHH24MI'), 'QUEUED')
      on conflict (org_id, dedupe_key) do nothing;
    end if;
    insert into chat_unread_reminders(employee_id, org_id, last_sent_at) values (r.employee_id, r.org_id, now())
    on conflict (employee_id) do update set last_sent_at = excluded.last_sent_at;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function chat_send_unread_reminders(int) from public, anon, authenticated;

-- ---------- (B) Team tasks ----------
alter table tasks add column if not exists team_id uuid references org_teams(id) on delete set null;
create index if not exists tasks_team_open on tasks(team_id) where team_id is not null and assignee_id is null;

-- HR can assign tasks as well (managers, admins and owners already can).
create or replace function seed_tasks_hr(p_org uuid) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into role_permissions(org_id, role, permission)
  values (p_org, 'HR_MANAGER', 'tasks.manage') on conflict do nothing
$$;
revoke all on function seed_tasks_hr(uuid) from public, anon, authenticated;
select seed_tasks_hr(id) from organizations;
create or replace function seed_tasks_hr_on_sa() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then perform seed_tasks_hr(new.org_id); end if;
  return new;
end $$;
drop trigger if exists employees_seed_x_tasks on employees;
create trigger employees_seed_x_tasks after insert on employees for each row execute function seed_tasks_hr_on_sa();

-- A shared (unclaimed) team task is visible to that team's members.
create or replace function can_see_task(t tasks) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select t.assignee_id = current_employee_id()
      or t.assigned_by = current_employee_id()
      or has_perm('tasks.view_all')
      or (has_perm('tasks.view_team') and t.assignee_id is not null and is_in_my_team(t.assignee_id))
      or (t.team_id is not null and exists (select 1 from org_team_members m where m.team_id = t.team_id and m.employee_id = current_employee_id()))
      or exists (select 1 from project_members pm where pm.project_id = t.project_id and pm.employee_id = current_employee_id())
      or exists (select 1 from projects p where p.id = t.project_id and p.manager_id = current_employee_id())
$$;

-- Who may give work to a whole team: its lead/manager, HR, admins and owners (all with tasks.manage).
create or replace function can_assign_team(p_team uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select has_perm('tasks.manage') and exists (select 1 from org_teams t where t.id = p_team and t.org_id = current_org_id())
     and (can_manage_team(p_team) or has_perm('tasks.view_all') or has_perm('people.manage'))
$$;
grant execute on function can_assign_team(uuid) to authenticated;

-- Same rules as before, plus: claiming a shared team task goes through claim_team_task() only.
create or replace function tasks_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); v_manager boolean;
begin
  new.updated_at := now();
  if auth.uid() is null then return new; end if;
  if tg_op = 'UPDATE' and coalesce(current_setting('app.claiming', true), '') = 'on' then return new; end if;
  v_manager := has_perm('tasks.manage') and (new.assigned_by = v_me or has_perm('tasks.view_all') or is_in_my_team(new.assignee_id)
               or (new.team_id is not null and can_assign_team(new.team_id)));
  if tg_op = 'INSERT' then
    if not v_manager and new.assignee_id is distinct from v_me then
      raise exception 'tasks.manage required to assign work to others' using errcode='42501';
    end if;
    if new.team_id is not null and new.assignee_id is null and not can_assign_team(new.team_id) then
      raise exception 'You can''t give work to that team.' using errcode='42501';
    end if;
    new.assigned_by := v_me;
    new.quality_score := null; new.reviewed_by := null; new.reviewed_at := null;
    if new.status = 'COMPLETED' then new.status := 'TODO'; end if;
    return new;
  end if;
  if (new.quality_score is distinct from old.quality_score or new.reviewed_by is distinct from old.reviewed_by
      or new.reopen_count <> old.reopen_count)
     and coalesce(current_setting('app.in_review', true), '') <> 'on' then
    raise exception 'use review_task() to review work' using errcode='42501';
  end if;
  if new.status = 'COMPLETED' and old.status <> 'COMPLETED' and coalesce(current_setting('app.in_review', true), '') <> 'on' then
    raise exception 'tasks are completed through review' using errcode='42501';
  end if;
  if not v_manager then
    if old.assignee_id is distinct from v_me then raise exception 'not your task' using errcode='42501'; end if;
    if (new.title, new.description, new.assignee_id, new.deadline, new.priority, new.project_id, new.estimated_hours, new.team_id)
       is distinct from (old.title, old.description, old.assignee_id, old.deadline, old.priority, old.project_id, old.estimated_hours, old.team_id)
       and old.assigned_by is distinct from v_me then
      raise exception 'only the assigning manager can edit task details' using errcode='42501';
    end if;
    if new.status = 'CANCELLED' and old.assigned_by is distinct from v_me then
      raise exception 'only the assigning manager can cancel' using errcode='42501';
    end if;
  end if;
  if new.status = 'IN_PROGRESS' and new.started_at is null then new.started_at := now(); end if;
  if new.status = 'REVIEW' and old.status <> 'REVIEW' then new.submitted_at := now(); end if;
  return new;
end $$;

-- Create work for a team: 'EACH' = one task per member; 'SHARED' = one task anyone in the team can claim.
create or replace function create_team_task(p_team uuid, p_mode text, p_title text, p_description text, p_priority text,
                                            p_deadline timestamptz, p_estimate numeric, p_project uuid) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); t org_teams; m record; n int := 0; v_id uuid;
begin
  select * into t from org_teams where id = p_team and org_id = current_org_id();
  if t.id is null or not can_assign_team(p_team) then raise exception 'You can''t give work to that team.' using errcode = '42501'; end if;
  if p_mode not in ('EACH','SHARED') then raise exception 'Choose how to assign the task.'; end if;
  if length(trim(coalesce(p_title, ''))) < 2 then raise exception 'Give the task a title.'; end if;
  if p_project is not null and not exists (select 1 from projects where id = p_project and org_id = current_org_id()) then
    raise exception 'Unknown project.';
  end if;
  if p_mode = 'EACH' then
    for m in select tm.employee_id from org_team_members tm join employees e on e.id = tm.employee_id and e.status <> 'EXITED'
              where tm.team_id = p_team and tm.employee_id <> v_me loop
      insert into tasks(org_id, title, description, assignee_id, assigned_by, team_id, project_id, priority, deadline, estimated_hours, status)
      values (t.org_id, trim(p_title), nullif(trim(p_description), ''), m.employee_id, v_me, p_team, p_project,
              coalesce(p_priority, 'MEDIUM')::priority_level, p_deadline, p_estimate, 'TODO');
      n := n + 1;
    end loop;
    if n = 0 then raise exception 'That team has no other members yet.'; end if;
  else
    insert into tasks(org_id, title, description, assignee_id, assigned_by, team_id, project_id, priority, deadline, estimated_hours, status)
    values (t.org_id, trim(p_title), nullif(trim(p_description), ''), null, v_me, p_team, p_project,
            coalesce(p_priority, 'MEDIUM')::priority_level, p_deadline, p_estimate, 'TODO')
    returning id into v_id;
    for m in select tm.employee_id from org_team_members tm join employees e on e.id = tm.employee_id and e.status <> 'EXITED'
              where tm.team_id = p_team and tm.employee_id <> v_me loop
      perform notify(t.org_id, m.employee_id, 'TASKS', 'New team task · ' || t.name, trim(p_title) || ' — first to claim it owns it.',
                     '/tasks?view=open', 'team-task:' || v_id || ':' || m.employee_id);
    end loop;
    n := 1;
  end if;
  perform log_audit('task.team_created', 'org_team', p_team::text, jsonb_build_object('mode', p_mode, 'tasks', n));
  return n;
end $$;

-- A team member takes a shared task.
create or replace function claim_team_task(p_task uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare tk tasks;
begin
  select * into tk from tasks where id = p_task and org_id = current_org_id() for update;
  if tk.id is null or tk.team_id is null then raise exception 'Unknown task.' using errcode = '42501'; end if;
  if not exists (select 1 from org_team_members where team_id = tk.team_id and employee_id = current_employee_id()) then
    raise exception 'Only members of that team can claim it.' using errcode = '42501';
  end if;
  if tk.assignee_id is not null then raise exception 'Someone already claimed this task.'; end if;
  if tk.status in ('COMPLETED','CANCELLED') then raise exception 'This task is closed.'; end if;
  perform set_config('app.claiming', 'on', true);
  update tasks set assignee_id = current_employee_id() where id = p_task;
  perform set_config('app.claiming', 'off', true);
  if tk.assigned_by is not null and tk.assigned_by <> current_employee_id() then
    perform notify(tk.org_id, tk.assigned_by, 'TASKS', 'Claimed · ' || tk.title,
      (select full_name from employees where id = current_employee_id()) || ' took this team task.', '/tasks?focus=' || tk.id,
      'task-claimed:' || tk.id);
  end if;
end $$;
revoke all on function create_team_task(uuid, text, text, text, text, timestamptz, numeric, uuid), claim_team_task(uuid) from public, anon;
grant execute on function create_team_task(uuid, text, text, text, text, timestamptz, numeric, uuid), claim_team_task(uuid) to authenticated;

-- ---------- (C) Salary day ----------
-- Day of the month salary is paid. Default = the day of (joining date + 7 days): joins 1 Jan → paid on the 8th.
-- HR can set it when adding someone or edit it later. Short months pay on their last day (31 → 28/29 Feb, 30 Apr…).
alter table employees add column if not exists salary_day smallint check (salary_day between 1 and 31);
create or replace function default_salary_day(p_joining date) returns smallint language sql immutable as $$
  select extract(day from coalesce(p_joining, current_date) + 7)::smallint
$$;
create or replace function set_salary_day() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'INSERT' then
    -- Only HR / payroll choose a custom day; everyone else gets the default.
    if new.salary_day is null or (auth.uid() is not null and not (has_perm('people.manage') or has_perm('payroll.manage'))) then
      new.salary_day := default_salary_day(new.joining_date);
    end if;
  elsif new.joining_date is distinct from old.joining_date and new.salary_day is not distinct from old.salary_day
        and old.salary_day = default_salary_day(old.joining_date) then
    new.salary_day := default_salary_day(new.joining_date);   -- was on the default: follow the new joining date
  elsif new.salary_day is null then
    new.salary_day := default_salary_day(new.joining_date);
  end if;
  return new;
end $$;
drop trigger if exists employees_salary_day on employees;
create trigger employees_salary_day before insert or update of salary_day, joining_date on employees
  for each row execute function set_salary_day();
update employees set salary_day = default_salary_day(joining_date) where salary_day is null;

-- Next salary date on or after p_from for a pay day (clamped to the month's last day).
create or replace function next_salary_date(p_day int, p_from date default current_date) returns date
language sql immutable as $$
  with m as (select date_trunc('month', p_from)::date as m0),
  c as (select least(p_day, extract(day from (m0 + interval '1 month - 1 day'))::int) as d0,
               least(p_day, extract(day from (m0 + interval '2 month - 1 day'))::int) as d1, m0 from m)
  select case when (m0 + d0 - 1) >= p_from then m0 + d0 - 1
              else (m0 + interval '1 month')::date + d1 - 1 end from c
$$;
grant execute on function default_salary_day(date), next_salary_date(int, date) to authenticated;

-- >>> 0041_assets_inventory.sql
-- =============================================================================
-- VSM Growth Operations — 0041 Assets & inventory (Block 30)
-- Laptops, cameras, phones, SIMs and other kit issued to people; acknowledgement of receipt; returns (also at
-- exit); repairs and servicing; purchase details kept apart so only asset managers / finance see the cost.
--
-- Rules:
--   * Status and holder change only through the RPCs below (issue / return / repair), never by a plain UPDATE.
--   * Nothing is deleted: kit is RETIRED or marked LOST. DELETE is revoked.
--   * An employee sees only the kit they hold; managers see their team's kit; assets.view sees all.
--   * Exit: starting an exit adds one IT clearance item per held asset; returning the asset ticks it; an
--     employee cannot be marked EXITED while still holding kit (return it or mark it LOST first).
-- =============================================================================

create table if not exists assets (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  asset_tag text not null check (asset_tag ~ '^[A-Z0-9][A-Z0-9-]{1,30}$'),
  name text not null check (length(trim(name)) between 2 and 120),
  category text not null check (category in ('LAPTOP','DESKTOP','MONITOR','PHONE','TABLET','SIM','CAMERA','LENS',
    'LIGHTING','AUDIO','STORAGE','NETWORK','ACCESSORY','FURNITURE','VEHICLE','SOFTWARE','OTHER')),
  brand text check (brand is null or length(brand) <= 80),
  model text check (model is null or length(model) <= 120),
  serial_no text check (serial_no is null or length(serial_no) <= 120),
  identifier text check (identifier is null or length(identifier) <= 120), -- IMEI, SIM number, licence key ref…
  status text not null default 'IN_STOCK' check (status in ('IN_STOCK','ISSUED','IN_REPAIR','LOST','RETIRED')),
  condition text not null default 'GOOD' check (condition in ('NEW','GOOD','FAIR','DAMAGED')),
  location text check (location is null or length(location) <= 120),
  warranty_until date,
  current_holder_id uuid references employees(id) on delete set null,
  issued_at timestamptz,
  notes text check (notes is null or length(notes) <= 2000),
  created_by uuid references employees(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (org_id, asset_tag),
  check ((status = 'ISSUED') = (current_holder_id is not null) or status = 'IN_REPAIR')
);
create unique index if not exists assets_serial_uq on assets(org_id, lower(serial_no)) where serial_no is not null;
create index if not exists assets_holder_idx on assets(org_id, current_holder_id) where current_holder_id is not null;
create index if not exists assets_status_idx on assets(org_id, status, category);

-- Purchase details: cost and vendor stay out of the employee-visible table.
create table if not exists asset_financials (
  asset_id uuid primary key references assets(id) on delete cascade,
  org_id uuid not null references organizations(id) on delete cascade,
  purchase_date date,
  purchase_cost numeric(12,2) check (purchase_cost is null or purchase_cost >= 0),
  vendor text check (vendor is null or length(vendor) <= 120),
  invoice_ref text check (invoice_ref is null or length(invoice_ref) <= 80),
  useful_life_months int not null default 36 check (useful_life_months between 1 and 240),
  updated_at timestamptz not null default now()
);

create table if not exists asset_assignments (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  asset_id uuid not null references assets(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  issued_by uuid references employees(id) on delete set null,
  issued_at timestamptz not null default now(),
  condition_out text not null check (condition_out in ('NEW','GOOD','FAIR','DAMAGED')),
  expected_return date,
  issue_note text check (issue_note is null or length(issue_note) <= 1000),
  acknowledged_at timestamptz,
  returned_at timestamptz,
  returned_to uuid references employees(id) on delete set null,
  condition_in text check (condition_in is null or condition_in in ('NEW','GOOD','FAIR','DAMAGED','LOST')),
  return_note text check (return_note is null or length(return_note) <= 1000),
  check ((returned_at is null) = (condition_in is null))
);
-- One open assignment per asset.
create unique index if not exists asset_assignments_open_uq on asset_assignments(asset_id) where returned_at is null;
create index if not exists asset_assignments_emp_idx on asset_assignments(org_id, employee_id, issued_at desc);

create table if not exists asset_maintenance (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  asset_id uuid not null references assets(id) on delete cascade,
  kind text not null check (kind in ('ISSUE','REPAIR','SERVICE','INSPECTION','UPGRADE')),
  status text not null default 'OPEN' check (status in ('OPEN','IN_PROGRESS','DONE','CANCELLED')),
  description text not null check (length(trim(description)) between 3 and 2000),
  vendor text check (vendor is null or length(vendor) <= 120),
  cost numeric(12,2) check (cost is null or cost >= 0),
  reported_by uuid references employees(id) on delete set null,
  opened_at timestamptz not null default now(),
  closed_at timestamptz,
  closed_by uuid references employees(id) on delete set null,
  resolution text check (resolution is null or length(resolution) <= 2000),
  next_due date,
  check ((status in ('DONE','CANCELLED')) = (closed_at is not null))
);
create index if not exists asset_maintenance_asset_idx on asset_maintenance(asset_id, opened_at desc);
create index if not exists asset_maintenance_open_idx on asset_maintenance(org_id, status) where status in ('OPEN','IN_PROGRESS');

-- Exit clearance items can point at the asset they are about.
alter table exit_clearance_items add column if not exists asset_id uuid references assets(id) on delete set null;
create unique index if not exists exit_clearance_asset_uq on exit_clearance_items(employee_id, asset_id) where asset_id is not null;

-- ---------------------------------------------------------------------------
-- Permissions
-- ---------------------------------------------------------------------------
create or replace function seed_assets(p_org uuid) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into role_permissions(org_id, role, permission)
  select p_org, r.role::app_role, r.perm from (values
    ('ADMIN','assets.view'),('ADMIN','assets.manage'),
    ('HR_MANAGER','assets.view'),('HR_MANAGER','assets.manage'),
    ('OPERATIONS_MANAGER','assets.view'),('OPERATIONS_MANAGER','assets.manage')) r(role, perm)
  on conflict do nothing
$$;
revoke all on function seed_assets(uuid) from public, anon, authenticated;
select seed_assets(id) from organizations;
create or replace function seed_assets_on_sa() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then perform seed_assets(new.org_id); end if;
  return new;
end $$;
drop trigger if exists employees_seed_y_assets on employees;
create trigger employees_seed_y_assets after insert on employees for each row execute function seed_assets_on_sa();

create or replace function can_see_asset(p_holder uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select has_perm('assets.view') or has_perm('assets.manage')
      or p_holder = current_employee_id()
      or (p_holder is not null and has_perm('people.view_team') and is_in_my_team(p_holder))
$$;
revoke all on function can_see_asset(uuid) from public, anon;
grant execute on function can_see_asset(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Row security
-- ---------------------------------------------------------------------------
alter table assets enable row level security;
alter table asset_financials enable row level security;
alter table asset_assignments enable row level security;
alter table asset_maintenance enable row level security;

drop policy if exists assets_read on assets;
create policy assets_read on assets for select to authenticated
  using (org_id = current_org_id() and can_see_asset(current_holder_id));
drop policy if exists assets_insert on assets;
create policy assets_insert on assets for insert to authenticated
  with check (org_id = current_org_id() and has_perm('assets.manage'));
drop policy if exists assets_update on assets;
create policy assets_update on assets for update to authenticated
  using (org_id = current_org_id() and has_perm('assets.manage'))
  with check (org_id = current_org_id() and has_perm('assets.manage'));

drop policy if exists asset_fin_read on asset_financials;
create policy asset_fin_read on asset_financials for select to authenticated
  using (org_id = current_org_id() and (has_perm('assets.manage') or has_perm('finance.view') or has_perm('finance.manage')));
drop policy if exists asset_fin_write on asset_financials;
create policy asset_fin_write on asset_financials for insert to authenticated
  with check (org_id = current_org_id() and has_perm('assets.manage'));
drop policy if exists asset_fin_update on asset_financials;
create policy asset_fin_update on asset_financials for update to authenticated
  using (org_id = current_org_id() and has_perm('assets.manage'))
  with check (org_id = current_org_id() and has_perm('assets.manage'));

drop policy if exists asset_assign_read on asset_assignments;
create policy asset_assign_read on asset_assignments for select to authenticated
  using (org_id = current_org_id() and (employee_id = current_employee_id() or can_see_asset(employee_id)));

drop policy if exists asset_maint_read on asset_maintenance;
create policy asset_maint_read on asset_maintenance for select to authenticated
  using (org_id = current_org_id() and (
    reported_by = current_employee_id()
    or exists (select 1 from assets a where a.id = asset_id and can_see_asset(a.current_holder_id))));
drop policy if exists asset_maint_insert on asset_maintenance;
create policy asset_maint_insert on asset_maintenance for insert to authenticated
  with check (org_id = current_org_id() and has_perm('assets.manage') and reported_by = current_employee_id());

-- Writes to assignments and maintenance status go through the functions below.
revoke insert, update, delete on asset_assignments from authenticated, anon;
revoke update, delete on asset_maintenance from authenticated, anon;
revoke delete on assets, asset_financials from authenticated, anon;

-- ---------------------------------------------------------------------------
-- Guards: auto tag, org refs, status/holder only via RPC
-- ---------------------------------------------------------------------------
create or replace function assets_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_n int;
begin
  if tg_op = 'INSERT' then
    if new.asset_tag is null or trim(new.asset_tag) = '' then
      perform pg_advisory_xact_lock(hashtext('asset_tag:' || new.org_id::text));
      select coalesce(max(nullif(regexp_replace(asset_tag, '^AST-0*', ''), '')::int), 0) + 1 into v_n
        from assets where org_id = new.org_id and asset_tag ~ '^AST-[0-9]+$';
      new.asset_tag := 'AST-' || lpad(v_n::text, 4, '0');
    end if;
    new.asset_tag := upper(trim(new.asset_tag));
    new.created_by := coalesce(new.created_by, current_employee_id());
    if coalesce(current_setting('app.asset_rpc', true), '') <> 'on' then
      new.status := case when new.status in ('IN_STOCK','RETIRED') then new.status else 'IN_STOCK' end;
      new.current_holder_id := null; new.issued_at := null;
    end if;
  else
    if new.org_id <> old.org_id then raise exception 'assets cannot move between organisations' using errcode='42501'; end if;
    if coalesce(current_setting('app.asset_rpc', true), '') <> 'on' then
      if new.current_holder_id is distinct from old.current_holder_id or new.issued_at is distinct from old.issued_at then
        raise exception 'issue or return the asset instead of editing the holder' using errcode='P0001';
      end if;
      if new.status is distinct from old.status then
        -- Plain edits may only retire stock kit or bring retired/lost kit back to stock.
        if not ((old.status = 'IN_STOCK' and new.status = 'RETIRED')
             or (old.status in ('RETIRED','LOST') and new.status = 'IN_STOCK')) then
          raise exception 'use Issue, Return or Repair to change this asset''s status' using errcode='P0001';
        end if;
      end if;
    end if;
    new.updated_at := now();
  end if;
  return new;
end $$;
drop trigger if exists assets_guard on assets;
create trigger assets_guard before insert or update on assets for each row execute function assets_guard();

create or replace function asset_fin_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from assets a where a.id = new.asset_id and a.org_id = new.org_id) then
    raise exception 'asset not found' using errcode='P0002';
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists asset_fin_guard on asset_financials;
create trigger asset_fin_guard before insert or update on asset_financials for each row execute function asset_fin_guard();

create or replace function asset_maint_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if not exists (select 1 from assets a where a.id = new.asset_id and a.org_id = new.org_id) then
    raise exception 'asset not found' using errcode='P0002';
  end if;
  return new;
end $$;
drop trigger if exists asset_maint_guard on asset_maintenance;
create trigger asset_maint_guard before insert on asset_maintenance for each row execute function asset_maint_guard();

-- Audit trail on every change.
create or replace function audit_asset_row() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  perform _audit(new.org_id, 'asset.' || lower(tg_table_name) || '.' || lower(tg_op), tg_table_name, new.id::text, '{}'::jsonb);
  return null;
end $$;
drop trigger if exists assets_audit on assets;
create trigger assets_audit after insert or update on assets for each row execute function audit_asset_row();
drop trigger if exists asset_maint_audit on asset_maintenance;
create trigger asset_maint_audit after insert or update on asset_maintenance for each row execute function audit_asset_row();

-- ---------------------------------------------------------------------------
-- Actions
-- ---------------------------------------------------------------------------
create or replace function asset_issue(p_asset uuid, p_employee uuid, p_condition text default null,
                                       p_expected_return date default null, p_note text default null)
returns asset_assignments language plpgsql security definer set search_path = public, pg_temp as $$
declare v_a assets; v_e employees; v_row asset_assignments; v_me uuid := current_employee_id();
begin
  if not has_perm('assets.manage') then raise exception 'not authorized to issue assets' using errcode='42501'; end if;
  select * into v_a from assets where id = p_asset and org_id = current_org_id() for update;
  if v_a.id is null then raise exception 'asset not found' using errcode='P0002'; end if;
  if v_a.status <> 'IN_STOCK' then raise exception 'only in-stock assets can be issued (this one is %)', lower(replace(v_a.status,'_',' ')) using errcode='P0001'; end if;
  select * into v_e from employees where id = p_employee and org_id = v_a.org_id;
  if v_e.id is null then raise exception 'employee not found' using errcode='P0002'; end if;
  if v_e.status = 'EXITED' then raise exception 'cannot issue to someone who has exited' using errcode='P0001'; end if;
  if p_expected_return is not null and p_expected_return < current_date then raise exception 'expected return date is in the past' using errcode='P0001'; end if;

  insert into asset_assignments(org_id, asset_id, employee_id, issued_by, condition_out, expected_return, issue_note)
  values (v_a.org_id, v_a.id, v_e.id, v_me, coalesce(p_condition, v_a.condition), p_expected_return, nullif(trim(p_note), ''))
  returning * into v_row;

  perform set_config('app.asset_rpc', 'on', true);
  update assets set status = 'ISSUED', current_holder_id = v_e.id, issued_at = v_row.issued_at,
    condition = coalesce(p_condition, condition) where id = v_a.id;
  perform set_config('app.asset_rpc', 'off', true);

  perform notify(v_a.org_id, v_e.id, 'SYSTEM', 'Asset issued to you: ' || v_a.name,
    v_a.asset_tag || ' — please open My assets and confirm you received it.', '/my-assets', 'asset.issue:' || v_row.id);
  perform _audit(v_a.org_id, 'asset.issued', 'asset', v_a.id::text, jsonb_build_object('employee_id', v_e.id, 'assignment_id', v_row.id));
  return v_row;
end $$;

create or replace function asset_return(p_asset uuid, p_condition text, p_note text default null)
returns asset_assignments language plpgsql security definer set search_path = public, pg_temp as $$
declare v_a assets; v_row asset_assignments; v_me uuid := current_employee_id(); v_status text;
begin
  if not has_perm('assets.manage') then raise exception 'not authorized to take returns' using errcode='42501'; end if;
  if p_condition is null or p_condition not in ('NEW','GOOD','FAIR','DAMAGED','LOST') then
    raise exception 'choose the condition it came back in' using errcode='P0001';
  end if;
  if p_condition in ('DAMAGED','LOST') and coalesce(trim(p_note), '') = '' then
    raise exception 'add a note when an asset comes back damaged or is lost' using errcode='P0001';
  end if;
  select * into v_a from assets where id = p_asset and org_id = current_org_id() for update;
  if v_a.id is null then raise exception 'asset not found' using errcode='P0002'; end if;
  select * into v_row from asset_assignments where asset_id = v_a.id and returned_at is null for update;
  if v_row.id is null then raise exception 'this asset is not issued to anyone' using errcode='P0001'; end if;

  update asset_assignments set returned_at = now(), returned_to = v_me, condition_in = p_condition,
    return_note = nullif(trim(p_note), '') where id = v_row.id returning * into v_row;

  v_status := case p_condition when 'LOST' then 'LOST' when 'DAMAGED' then 'IN_REPAIR' else 'IN_STOCK' end;
  perform set_config('app.asset_rpc', 'on', true);
  update assets set status = v_status, current_holder_id = null, issued_at = null,
    condition = case when p_condition = 'LOST' then condition else p_condition end where id = v_a.id;
  perform set_config('app.asset_rpc', 'off', true);

  if p_condition = 'DAMAGED' then
    insert into asset_maintenance(org_id, asset_id, kind, description, reported_by)
    values (v_a.org_id, v_a.id, 'REPAIR', 'Returned damaged: ' || trim(p_note), v_me);
  end if;

  -- Tick the matching exit clearance item, if there is one.
  update exit_clearance_items set completed_at = now(), completed_by = v_me,
    notes = coalesce(notes || E'\n', '') || 'Returned ' || lower(p_condition) || ' on ' || to_char(now() at time zone 'Asia/Kolkata', 'DD Mon YYYY')
  where employee_id = v_row.employee_id and asset_id = v_a.id and completed_at is null;

  perform _audit(v_a.org_id, 'asset.returned', 'asset', v_a.id::text,
    jsonb_build_object('employee_id', v_row.employee_id, 'condition', p_condition, 'assignment_id', v_row.id));
  return v_row;
end $$;

-- The holder confirms they received the item.
create or replace function asset_acknowledge(p_assignment uuid)
returns asset_assignments language plpgsql security definer set search_path = public, pg_temp as $$
declare v_row asset_assignments;
begin
  select * into v_row from asset_assignments where id = p_assignment and org_id = current_org_id() for update;
  if v_row.id is null then raise exception 'not found' using errcode='P0002'; end if;
  if v_row.employee_id <> current_employee_id() then raise exception 'only the person holding it can confirm receipt' using errcode='42501'; end if;
  if v_row.returned_at is not null then raise exception 'this item has already been returned' using errcode='P0001'; end if;
  if v_row.acknowledged_at is null then
    update asset_assignments set acknowledged_at = now() where id = v_row.id returning * into v_row;
    perform _audit(v_row.org_id, 'asset.acknowledged', 'asset', v_row.asset_id::text, jsonb_build_object('assignment_id', v_row.id));
  end if;
  return v_row;
end $$;

-- Anyone holding an asset (or an asset manager) can report a problem with it.
create or replace function asset_report_issue(p_asset uuid, p_description text)
returns asset_maintenance language plpgsql security definer set search_path = public, pg_temp as $$
declare v_a assets; v_row asset_maintenance; v_me uuid := current_employee_id(); r record;
begin
  select * into v_a from assets where id = p_asset and org_id = current_org_id();
  if v_a.id is null then raise exception 'asset not found' using errcode='P0002'; end if;
  if not (v_a.current_holder_id = v_me or has_perm('assets.manage')) then
    raise exception 'you can only report problems with kit you hold' using errcode='42501';
  end if;
  if coalesce(length(trim(p_description)), 0) < 3 then raise exception 'describe the problem' using errcode='P0001'; end if;
  if (select count(*) from asset_maintenance where reported_by = v_me and opened_at > now() - interval '1 hour') >= 10 then
    raise exception 'too many reports in the last hour' using errcode='P0001';
  end if;
  insert into asset_maintenance(org_id, asset_id, kind, description, reported_by)
  values (v_a.org_id, v_a.id, 'ISSUE', left(trim(p_description), 2000), v_me) returning * into v_row;
  for r in
    select e.id from employees e
    where e.org_id = v_a.org_id and e.status <> 'EXITED' and e.id <> v_me and employee_has_perm(e.id, 'assets.manage')
    limit 20
  loop
    perform notify(v_a.org_id, r.id, 'SYSTEM', 'Problem reported: ' || v_a.name || ' (' || v_a.asset_tag || ')',
      left(trim(p_description), 140), '/assets/' || v_a.id, 'asset.issue_report:' || v_row.id);
  end loop;
  return v_row;
end $$;

-- Move a maintenance ticket along. Sending kit for repair parks it as IN_REPAIR; closing it puts it back.
create or replace function asset_maintenance_update(p_id uuid, p_status text, p_resolution text default null,
                                                    p_cost numeric default null, p_vendor text default null, p_next_due date default null)
returns asset_maintenance language plpgsql security definer set search_path = public, pg_temp as $$
declare v_m asset_maintenance; v_a assets; v_me uuid := current_employee_id(); v_open int;
begin
  if not has_perm('assets.manage') then raise exception 'not authorized' using errcode='42501'; end if;
  if p_status not in ('OPEN','IN_PROGRESS','DONE','CANCELLED') then raise exception 'unknown status' using errcode='P0001'; end if;
  select * into v_m from asset_maintenance where id = p_id and org_id = current_org_id() for update;
  if v_m.id is null then raise exception 'not found' using errcode='P0002'; end if;
  if v_m.status in ('DONE','CANCELLED') then raise exception 'this ticket is already closed' using errcode='P0001'; end if;
  if p_cost is not null and p_cost < 0 then raise exception 'cost cannot be negative' using errcode='P0001'; end if;

  update asset_maintenance set status = p_status,
    resolution = coalesce(nullif(trim(p_resolution), ''), resolution),
    cost = coalesce(p_cost, cost), vendor = coalesce(nullif(trim(p_vendor), ''), vendor),
    next_due = coalesce(p_next_due, next_due),
    closed_at = case when p_status in ('DONE','CANCELLED') then now() end,
    closed_by = case when p_status in ('DONE','CANCELLED') then v_me end
  where id = v_m.id returning * into v_m;

  select * into v_a from assets where id = v_m.asset_id for update;
  perform set_config('app.asset_rpc', 'on', true);
  if p_status = 'IN_PROGRESS' and v_a.status = 'IN_STOCK' then
    update assets set status = 'IN_REPAIR' where id = v_a.id;
  elsif p_status in ('DONE','CANCELLED') and v_a.status = 'IN_REPAIR' then
    select count(*) into v_open from asset_maintenance where asset_id = v_a.id and status in ('OPEN','IN_PROGRESS');
    if v_open = 0 then
      update assets set status = case when current_holder_id is not null then 'ISSUED' else 'IN_STOCK' end,
        condition = case when p_status = 'DONE' and condition = 'DAMAGED' then 'GOOD' else condition end
      where id = v_a.id;
    end if;
  end if;
  perform set_config('app.asset_rpc', 'off', true);
  return v_m;
end $$;

-- What an employee holds (safe columns only; used by My assets and the profile).
create or replace function my_assets(p_employee uuid default null)
returns table (assignment_id uuid, asset_id uuid, asset_tag text, name text, category text, brand text, model text,
               serial_no text, condition text, issued_at timestamptz, expected_return date, acknowledged_at timestamptz,
               open_issues int)
language sql stable security definer set search_path = public, pg_temp as $$
  select s.id, a.id, a.asset_tag, a.name, a.category, a.brand, a.model, a.serial_no, a.condition,
         s.issued_at, s.expected_return, s.acknowledged_at,
         (select count(*)::int from asset_maintenance m where m.asset_id = a.id and m.status in ('OPEN','IN_PROGRESS'))
  from asset_assignments s join assets a on a.id = s.asset_id
  where s.returned_at is null and s.org_id = current_org_id()
    and s.employee_id = coalesce(p_employee, current_employee_id())
    and (coalesce(p_employee, current_employee_id()) = current_employee_id() or can_see_asset(coalesce(p_employee, current_employee_id())))
  order by s.issued_at desc
$$;

-- ---------------------------------------------------------------------------
-- Exit integration
-- ---------------------------------------------------------------------------
create or replace function asset_exit_items(p_employee uuid) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_n int;
begin
  insert into exit_clearance_items(org_id, employee_id, category, title, asset_id)
  select a.org_id, a.current_holder_id, 'IT', left('Return ' || a.name || ' (' || a.asset_tag || ')', 160), a.id
  from assets a where a.current_holder_id = p_employee and a.status in ('ISSUED','IN_REPAIR')
  on conflict do nothing;
  get diagnostics v_n = row_count;
  return v_n;
end $$;
revoke all on function asset_exit_items(uuid) from public, anon, authenticated;

create or replace function employees_asset_exit() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_held int;
begin
  if new.status is distinct from old.status then
    if new.status = 'NOTICE' then perform asset_exit_items(new.id); end if;
    if new.status = 'EXITED' then
      select count(*) into v_held from assets where current_holder_id = new.id;
      if v_held > 0 then
        raise exception '% still holds % asset(s). Take them back (or mark them lost) under Assets first.', new.full_name, v_held
          using errcode = 'P0001';
      end if;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists employees_asset_exit on employees;
create trigger employees_asset_exit before update of status on employees for each row execute function employees_asset_exit();

-- Exit items created when HR adds exit clearance manually also pick up held kit.
create or replace function exit_clearance_pull_assets() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.asset_id is null and pg_trigger_depth() = 1 then perform asset_exit_items(new.employee_id); end if;
  return null;
end $$;
drop trigger if exists exit_clearance_pull_assets on exit_clearance_items;
create trigger exit_clearance_pull_assets after insert on exit_clearance_items for each row execute function exit_clearance_pull_assets();

-- ---------------------------------------------------------------------------
-- Grants
-- ---------------------------------------------------------------------------
grant select, insert, update on assets, asset_financials to authenticated;
grant select on asset_assignments to authenticated;
grant select, insert on asset_maintenance to authenticated;
revoke all on function asset_issue(uuid, uuid, text, date, text) from public, anon;
revoke all on function asset_return(uuid, text, text) from public, anon;
revoke all on function asset_acknowledge(uuid) from public, anon;
revoke all on function asset_report_issue(uuid, text) from public, anon;
revoke all on function asset_maintenance_update(uuid, text, text, numeric, text, date) from public, anon;
revoke all on function my_assets(uuid) from public, anon;
grant execute on function asset_issue(uuid, uuid, text, date, text), asset_return(uuid, text, text),
  asset_acknowledge(uuid), asset_report_issue(uuid, text),
  asset_maintenance_update(uuid, text, text, numeric, text, date), my_assets(uuid) to authenticated;

do $$ begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    begin alter publication supabase_realtime add table assets; exception when duplicate_object then null; end;
    begin alter publication supabase_realtime add table asset_assignments; exception when duplicate_object then null; end;
  end if;
end $$;

-- >>> 0042_salary_day_fixed.sql
-- =============================================================================
-- VSM Growth Operations — 0042 Salary date fixed per person
-- The salary day is suggested from joining date + 7 when someone is added, then saved for that person and
-- never moves on its own. Only HR (post), HR Manager, owners and admins (plus the Super Admin) may set or
-- change it — the new permission people.salary_day.
-- =============================================================================

create or replace function seed_salary_day_perm(p_org uuid) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into role_permissions(org_id, role, permission)
  values (p_org, 'ADMIN', 'people.salary_day'), (p_org, 'HR_MANAGER', 'people.salary_day')
  on conflict do nothing
$$;
revoke all on function seed_salary_day_perm(uuid) from public, anon, authenticated;
select seed_salary_day_perm(id) from organizations;
create or replace function seed_salary_day_on_sa() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then perform seed_salary_day_perm(new.org_id); end if;
  return new;
end $$;
drop trigger if exists employees_seed_z_salary_day on employees;
create trigger employees_seed_z_salary_day after insert on employees for each row execute function seed_salary_day_on_sa();

-- The HR post gets it too (same posts that can onboard).
update designations set grants = (select array_agg(distinct g) from unnest(grants || array['people.salary_day']) g)
 where lower(title) in ('hr executive','hr', 'hr generalist', 'hr associate') and not ('people.salary_day' = any(grants));

create or replace function set_salary_day() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_allowed boolean := auth.uid() is null or has_perm('people.salary_day');
begin
  if tg_op = 'INSERT' then
    if new.salary_day is null or not v_allowed then
      new.salary_day := default_salary_day(new.joining_date);
    end if;
  else
    if new.salary_day is null then
      new.salary_day := coalesce(old.salary_day, default_salary_day(new.joining_date));
    end if;
    if new.salary_day is distinct from old.salary_day and not v_allowed then
      raise exception 'Only HR, the HR Manager, owners and admins can change the salary date' using errcode = '42501';
    end if;
    -- A changed joining date no longer moves the salary date: it stays what was saved for this person.
  end if;
  return new;
end $$;

-- >>> 0043_platform_activity_log.sql
-- =============================================================================
-- VSM Growth Operations — 0043 Platform-wide activity log, chat-report alerts, English KYC message
--
-- 1) Every create / update / delete on every organisation table now lands in audit_events, whoever or whatever
--    did it: a person in the app, an integration or cron job (service key), or the database itself.
--    * Values are NOT copied (no salaries, message text, documents). Updates record which fields changed, plus
--      a few safe headline fields (status, role, title, name…), truncated.
--    * Tables that already write their own audit rows keep them and are skipped, so nothing is logged twice.
--    * Noisy internals (notification fan-out, read receipts, sync queues, usage counters) are skipped.
--    * Future migrations call audit_attach_all() at the end so new tables are covered too.
-- 2) Reporting a chat message alerts the moderators AND admins / owners / Super Admin; the reporter hears back
--    when it is reviewed.
-- 3) The automatic "complete your KYC" chat message is in plain English.
-- =============================================================================

create index if not exists audit_actor_time_idx on audit_events(org_id, actor_employee_id, created_at desc);
create index if not exists audit_action_time_idx on audit_events(org_id, action, created_at desc);

create or replace function audit_any_change() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  n jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
  o jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  r jsonb;
  v_org uuid;
  v_id text;
  v_changed text[];
  v_meta jsonb := '{}';
  v_claims jsonb;
  v_source text;
begin
  if coalesce(current_setting('app.audit_off', true), '') = 'on' then return null; end if;
  r := coalesce(n, o);
  begin v_org := (r->>'org_id')::uuid; exception when others then return null; end;
  if v_org is null then return null; end if;
  -- During an organisation delete cascade the parent row is already gone: nothing to log against.
  if tg_op = 'DELETE' and not exists (select 1 from organizations where id = v_org) then return null; end if;

  v_id := coalesce(r->>'id', r->>'employee_id', r->>'asset_id', r->>'channel_id');

  if tg_op = 'UPDATE' then
    select array_agg(k order by k) into v_changed
      from jsonb_object_keys(n) k
     where k not in ('updated_at', 'last_seen_at', 'last_activity_at', 'search_vector') and n->k is distinct from o->k;
    if v_changed is null then return null; end if;           -- touch-only update: not an activity
    v_meta := jsonb_build_object('changed', to_jsonb(v_changed));
  end if;

  -- A few safe, short headline fields so the log reads well without exposing contents.
  v_meta := v_meta || coalesce((
    select jsonb_object_agg(k, case when jsonb_typeof(r->k) = 'string' then to_jsonb(left(r->>k, 120)) else r->k end)
      from unnest(array['status','role','decision','kind','category','channel_type','template','reason','title','name',
                        'full_name','asset_tag','employee_code','event_type','provider','direction']) k
     where r ? k and jsonb_typeof(r->k) in ('string','boolean','number')
  ), '{}');

  begin
    v_claims := nullif(current_setting('request.jwt.claims', true), '')::jsonb;
  exception when others then v_claims := null;
  end;
  v_source := case
    when auth.uid() is not null then 'user'
    when coalesce(v_claims->>'role', current_setting('request.jwt.claim.role', true)) = 'service_role' then 'integration'
    else 'system' end;

  insert into audit_events(org_id, actor_employee_id, actor_user_id, action, entity, entity_id, metadata)
  values (v_org, current_employee_id(), auth.uid(),
          tg_table_name || '.' || case tg_op when 'INSERT' then 'created' when 'UPDATE' then 'updated' else 'deleted' end,
          tg_table_name, v_id, v_meta || jsonb_build_object('source', v_source));
  return null;
end $$;
revoke all on function audit_any_change() from public, anon, authenticated;

-- Attach the generic logger to every org table that isn't audited yet.
create or replace function audit_attach_all() returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare t record; v_n int := 0;
begin
  for t in
    select c.relname
      from pg_class c join pg_namespace ns on ns.oid = c.relnamespace
     where ns.nspname = 'public' and c.relkind = 'r'
       and exists (select 1 from pg_attribute a where a.attrelid = c.oid and a.attname = 'org_id' and not a.attisdropped)
       and c.relname not in (
         'audit_events', 'notifications', 'notification_digest_items', 'chat_unread_reminders', 'ai_usage',
         'calendar_sync_queue', 'performance_snapshots', 'kpi_values', 'integration_status', 'push_subscriptions')
       -- already writes its own audit rows
       and not exists (select 1 from pg_trigger tg join pg_proc p on p.oid = tg.tgfoid
                        where tg.tgrelid = c.oid and not tg.tgisinternal and p.proname ilike '%audit%' and p.proname <> 'audit_any_change')
  loop
    execute format('drop trigger if exists zz_activity_log on %I', t.relname);
    execute format('create trigger zz_activity_log after insert or update or delete on %I for each row execute function audit_any_change()', t.relname);
    v_n := v_n + 1;
  end loop;
  return v_n;
end $$;
revoke all on function audit_attach_all() from public, anon, authenticated;
select audit_attach_all();

-- Sign-in / sign-out / failed sign-in, written by the app (failed attempts via the service key).
create or replace function audit_auth_event(p_action text, p_email text, p_ip text default null, p_detail text default null)
returns void language plpgsql security definer set search_path = public, pg_temp as $$
declare e employees;
begin
  if p_action not in ('auth.sign_in', 'auth.sign_out', 'auth.sign_in_failed') then raise exception 'unknown auth event'; end if;
  select * into e from employees where lower(official_email) = lower(trim(p_email)) order by (status = 'EXITED'), created_at desc limit 1;
  if e.id is null then return; end if;   -- unknown email: nothing to attach it to (and no enumeration)
  insert into audit_events(org_id, actor_employee_id, actor_user_id, action, entity, entity_id, metadata)
  values (e.org_id, case when p_action = 'auth.sign_in_failed' then null else e.id end, auth.uid(), p_action, 'employee', e.id::text,
          jsonb_strip_nulls(jsonb_build_object('ip', left(p_ip, 64), 'detail', left(p_detail, 120),
                                               'source', case when p_action = 'auth.sign_in_failed' then 'integration' else 'user' end)));
end $$;
revoke all on function audit_auth_event(text, text, text, text) from public, anon, authenticated;
grant execute on function audit_auth_event(text, text, text, text) to service_role;

-- ---------------------------------------------------------------------------
-- Chat reports reach moderators + admins / owners / Super Admin
-- ---------------------------------------------------------------------------
create or replace function chat_report_alert() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record; v_who text; v_ch text;
begin
  select full_name into v_who from employees where id = new.reporter_id;
  select coalesce(name, 'a chat') into v_ch from chat_channels where id = new.channel_id;
  if tg_op = 'INSERT' then
    for r in
      select e.id from employees e
       where e.org_id = new.org_id and e.status <> 'EXITED' and e.id <> new.reporter_id
         and (e.role in ('SUPER_ADMIN', 'ADMIN') or e.is_owner or employee_has_perm(e.id, 'communication.moderate'))
       limit 50
    loop
      perform notify(new.org_id, r.id, 'SYSTEM', 'Chat message reported: ' || replace(initcap(new.reason), '_', ' '),
        coalesce(v_who, 'Someone') || ' reported a message in ' || v_ch || '. Review it in Chat moderation.',
        '/settings/chat-moderation', 'chat-report:' || new.id || ':' || r.id);
    end loop;
  elsif new.status is distinct from old.status and new.status in ('DISMISSED', 'ACTIONED') then
    perform notify(new.org_id, new.reporter_id, 'SYSTEM', 'Your chat report was reviewed',
      case new.status when 'ACTIONED' then 'Thanks — action was taken on the message you reported.'
                      else 'Thanks — the moderation team reviewed the message and closed the report.' end,
      '/chat/' || new.channel_id, 'chat-report-done:' || new.id);
  end if;
  return null;
end $$;
drop trigger if exists chat_report_alert on chat_message_reports;
create trigger chat_report_alert after insert or update of status on chat_message_reports
  for each row execute function chat_report_alert();

-- Admins, owners and the Super Admin can always open the moderation queue (and the reported messages).
create or replace function seed_moderation_for_admins(p_org uuid) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into role_permissions(org_id, role, permission)
  values (p_org, 'ADMIN', 'communication.moderate'), (p_org, 'ADMIN', 'audit.view')
  on conflict do nothing
$$;
revoke all on function seed_moderation_for_admins(uuid) from public, anon, authenticated;
select seed_moderation_for_admins(id) from organizations;
create or replace function seed_moderation_on_sa() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.role = 'SUPER_ADMIN' then perform seed_moderation_for_admins(new.org_id); end if;
  return new;
end $$;
drop trigger if exists employees_seed_z_moderation on employees;
create trigger employees_seed_z_moderation after insert on employees for each row execute function seed_moderation_on_sa();

-- ---------------------------------------------------------------------------
-- KYC request message in English
-- ---------------------------------------------------------------------------
create or replace function kyc_send_request(p_emp uuid, p_sender uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare e employees; v_key text; v_ch uuid; v_first text;
begin
  select * into e from employees where id = p_emp;
  if e.id is null or e.role = 'SUPER_ADMIN' or p_sender is null or p_sender = p_emp then return; end if;
  if not exists (select 1 from employees where id = p_sender and org_id = e.org_id and status <> 'EXITED') then return; end if;
  insert into kyc_profiles(employee_id, org_id) values (e.id, e.org_id) on conflict do nothing;
  update kyc_profiles set requested_at = now() where employee_id = e.id;
  v_key := least(p_sender::text, p_emp::text) || ':' || greatest(p_sender::text, p_emp::text);
  insert into chat_channels(org_id, name, channel_type, direct_key, created_by)
  values (e.org_id, 'Direct message', 'DIRECT', v_key, p_sender)
  on conflict (org_id, direct_key) do update set direct_key = excluded.direct_key returning id into v_ch;
  insert into chat_channel_members(channel_id, employee_id, member_role) values (v_ch, p_sender, 'OWNER'), (v_ch, p_emp, 'MEMBER') on conflict do nothing;
  v_first := split_part(e.full_name, ' ', 1);
  insert into chat_messages(org_id, channel_id, author_id, body) values (e.org_id, v_ch, p_sender,
    'Hi ' || v_first || ', welcome to VSM! 👋 Please complete your KYC: open the menu and go to My KYC (/kyc).' || chr(10) ||
    'Fill in your personal details, emergency contact and bank details, then upload these documents:' || chr(10) ||
    '• Passport-size photo' || chr(10) ||
    '• Aadhaar (masked copy — only the last 4 digits should be visible)' || chr(10) ||
    '• PAN card' || chr(10) || '• Address proof' || chr(10) || '• Cancelled cheque or bank passbook' || chr(10) ||
    '• Highest qualification certificate' || chr(10) ||
    'HR will verify everything once you submit. If you have any questions, just reply here.');
  perform notify(e.org_id, e.id, 'SYSTEM', 'Complete your KYC', 'Fill the form and upload your documents so HR can verify them.', '/kyc', 'kyc-request-' || e.id || '-' || to_char(now(), 'YYYYMMDDHH24MI'));
end $$;
revoke all on function kyc_send_request(uuid, uuid) from public, anon, authenticated;

-- >>> 0044_chat_archive_large_files.sql
-- =============================================================================
-- VSM Growth Operations — 0044 Archived chats you can open + 10 GB chat files
-- 1) Archived conversations stay readable (read-only) for their members, moderators, admins, owners and the
--    Super Admin, and can be restored by the same people who could archive them.
-- 2) Chat files up to 10 GB (resumable upload from the browser). Supabase also needs the project's
--    Storage → Settings → "Global file size limit" at 10 GB or more (Pro plan; Free is capped at 50 MB).
-- =============================================================================

update storage.buckets set file_size_limit = 10737418240, allowed_mime_types = null where id = 'chat-files';
alter table chat_attachments drop constraint if exists chat_attachments_file_size_check;
alter table chat_attachments add constraint chat_attachments_file_size_check check (file_size between 1 and 10737418240);

-- Who may look at / restore an archived conversation.
create or replace function can_view_archived_chat(p_channel uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (
    select 1 from chat_channels c
     where c.id = p_channel and c.org_id = current_org_id() and c.archived_at is not null
       and (has_perm('communication.moderate') or has_perm('communication.channel_manage')
            or exists (select 1 from chat_channel_members m where m.channel_id = c.id and m.employee_id = current_employee_id())))
$$;
revoke all on function can_view_archived_chat(uuid) from public, anon;
grant execute on function can_view_archived_chat(uuid) to authenticated;

create or replace function my_archived_chats()
returns table (id uuid, name text, channel_type text, archived_at timestamptz, other_name text, messages int, last_message_at timestamptz,
               can_restore boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select c.id, c.name, c.channel_type::text, c.archived_at,
         (select e.full_name from chat_channel_members m join employees e on e.id = m.employee_id
           where m.channel_id = c.id and m.employee_id <> current_employee_id() order by e.full_name limit 1),
         (select count(*)::int from chat_messages x where x.channel_id = c.id and x.deleted_at is null),
         (select max(x.created_at) from chat_messages x where x.channel_id = c.id),
         (has_perm('communication.channel_manage') or c.created_by = current_employee_id()
          or exists (select 1 from chat_channel_members m where m.channel_id = c.id and m.employee_id = current_employee_id() and m.member_role = 'OWNER')
          or (c.channel_type = 'PROJECT' and has_perm('projects.manage')))
    from chat_channels c
   where c.org_id = current_org_id() and c.archived_at is not null and can_view_archived_chat(c.id)
   order by c.archived_at desc
   limit 200
$$;
revoke all on function my_archived_chats() from public, anon;
grant execute on function my_archived_chats() to authenticated;

-- Read-only history (newest 500). Attachment paths are returned so the server can sign them after this check.
create or replace function archived_chat_history(p_channel uuid)
returns table (id uuid, body text, author_name text, author_id uuid, created_at timestamptz, deleted boolean,
               attachments jsonb)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not can_view_archived_chat(p_channel) then raise exception 'conversation not available' using errcode = '42501'; end if;
  return query
    select * from (
      select m.id, case when m.deleted_at is null then m.body else null end, e.full_name, m.author_id, m.created_at,
             m.deleted_at is not null,
             coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'file_name', a.file_name, 'mime_type', a.mime_type,
                                                          'file_size', a.file_size, 'storage_path', a.storage_path))
                         from chat_attachments a where a.message_id = m.id and m.deleted_at is null), '[]'::jsonb)
        from chat_messages m left join employees e on e.id = m.author_id
       where m.channel_id = p_channel
       order by m.created_at desc
       limit 500) t
    order by t.created_at;
end $$;
revoke all on function archived_chat_history(uuid) from public, anon;
grant execute on function archived_chat_history(uuid) to authenticated;

create or replace function unarchive_chat_channel(p_channel uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v chat_channels;
begin
  select * into v from chat_channels where id = p_channel and org_id = current_org_id() for update;
  if v.id is null or v.archived_at is null then raise exception 'conversation is not archived'; end if;
  if not (has_perm('communication.channel_manage') or v.created_by = current_employee_id()
          or (v.channel_type = 'PROJECT' and has_perm('projects.manage'))
          or exists (select 1 from chat_channel_members m where m.channel_id = p_channel and m.employee_id = current_employee_id() and m.member_role = 'OWNER')) then
    raise exception 'only the channel owner or a chat manager can restore it' using errcode = '42501';
  end if;
  update chat_channels set archived_at = null where id = p_channel;
  insert into chat_moderation_events(org_id, actor_id, action, channel_id) values (v.org_id, current_employee_id(), 'CHANNEL_RESTORED', p_channel);
end $$;
revoke all on function unarchive_chat_channel(uuid) from public, anon;
grant execute on function unarchive_chat_channel(uuid) to authenticated;

select audit_attach_all();

-- >>> 0045_performance_indexes.sql
-- =============================================================================
-- VSM Growth Operations — 0045 Speed: indexes for the lookups the app makes most
-- Foreign keys that pages filter or join on had no index, so Postgres scanned whole tables (and RLS checks
-- like "is this in my team" repeated those scans per row). Each index below backs a real filter/join.
-- Unread notifications get a partial index for the bell/badge counts that every page asks for.
-- =============================================================================

do $$ begin if to_regclass('public.chat_attachments') is not null then execute 'create index if not exists chat_attachments_message_id_fk_idx on public.chat_attachments(message_id)'; end if; end $$;
do $$ begin if to_regclass('public.chat_messages') is not null then execute 'create index if not exists chat_messages_author_id_fk_idx on public.chat_messages(author_id)'; end if; end $$;
do $$ begin if to_regclass('public.chat_messages') is not null then execute 'create index if not exists chat_messages_parent_message_id_fk_idx on public.chat_messages(parent_message_id)'; end if; end $$;
do $$ begin if to_regclass('public.chat_message_reports') is not null then execute 'create index if not exists chat_message_reports_channel_id_fk_idx on public.chat_message_reports(channel_id)'; end if; end $$;
do $$ begin if to_regclass('public.chat_channels') is not null then execute 'create index if not exists chat_channels_project_id_fk_idx on public.chat_channels(project_id)'; end if; end $$;
do $$ begin if to_regclass('public.chat_channels') is not null then execute 'create index if not exists chat_channels_department_id_fk_idx on public.chat_channels(department_id)'; end if; end $$;
do $$ begin if to_regclass('public.chat_reactions') is not null then execute 'create index if not exists chat_reactions_employee_id_fk_idx on public.chat_reactions(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.leads') is not null then execute 'create index if not exists leads_assigned_to_fk_idx on public.leads(assigned_to)'; end if; end $$;
do $$ begin if to_regclass('public.lead_activities') is not null then execute 'create index if not exists lead_activities_lead_id_fk_idx on public.lead_activities(lead_id)'; end if; end $$;
do $$ begin if to_regclass('public.leave_requests') is not null then execute 'create index if not exists leave_requests_leave_type_id_fk_idx on public.leave_requests(leave_type_id)'; end if; end $$;
do $$ begin if to_regclass('public.invoice_lines') is not null then execute 'create index if not exists invoice_lines_invoice_id_fk_idx on public.invoice_lines(invoice_id)'; end if; end $$;
do $$ begin if to_regclass('public.client_invoices') is not null then execute 'create index if not exists client_invoices_client_id_fk_idx on public.client_invoices(client_id)'; end if; end $$;
do $$ begin if to_regclass('public.client_invoices') is not null then execute 'create index if not exists client_invoices_project_id_fk_idx on public.client_invoices(project_id)'; end if; end $$;
do $$ begin if to_regclass('public.projects') is not null then execute 'create index if not exists projects_client_id_fk_idx on public.projects(client_id)'; end if; end $$;
do $$ begin if to_regclass('public.projects') is not null then execute 'create index if not exists projects_manager_id_fk_idx on public.projects(manager_id)'; end if; end $$;
do $$ begin if to_regclass('public.project_members') is not null then execute 'create index if not exists project_members_employee_id_fk_idx on public.project_members(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.project_time_entries') is not null then execute 'create index if not exists project_time_entries_task_id_fk_idx on public.project_time_entries(task_id)'; end if; end $$;
do $$ begin if to_regclass('public.employee_documents') is not null then execute 'create index if not exists employee_documents_employee_id_fk_idx on public.employee_documents(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.employee_letters') is not null then execute 'create index if not exists employee_letters_employee_id_fk_idx on public.employee_letters(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.payroll_adjustments') is not null then execute 'create index if not exists payroll_adjustments_employee_id_fk_idx on public.payroll_adjustments(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.payroll_entries') is not null then execute 'create index if not exists payroll_entries_structure_id_fk_idx on public.payroll_entries(structure_id)'; end if; end $$;
do $$ begin if to_regclass('public.performance_review_requests') is not null then execute 'create index if not exists performance_review_requests_employee_id_fk_idx on public.performance_review_requests(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.probation_reviews') is not null then execute 'create index if not exists probation_reviews_employee_id_fk_idx on public.probation_reviews(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.okr_key_results') is not null then execute 'create index if not exists okr_key_results_objective_id_fk_idx on public.okr_key_results(objective_id)'; end if; end $$;
do $$ begin if to_regclass('public.okr_checkins') is not null then execute 'create index if not exists okr_checkins_key_result_id_fk_idx on public.okr_checkins(key_result_id)'; end if; end $$;
do $$ begin if to_regclass('public.okr_objectives') is not null then execute 'create index if not exists okr_objectives_owner_id_fk_idx on public.okr_objectives(owner_id)'; end if; end $$;
do $$ begin if to_regclass('public.okr_objectives') is not null then execute 'create index if not exists okr_objectives_parent_id_fk_idx on public.okr_objectives(parent_id)'; end if; end $$;
do $$ begin if to_regclass('public.okr_key_results') is not null then execute 'create index if not exists okr_key_results_owner_id_fk_idx on public.okr_key_results(owner_id)'; end if; end $$;
do $$ begin if to_regclass('public.org_team_members') is not null then execute 'create index if not exists org_team_members_employee_id_fk_idx on public.org_team_members(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.org_teams') is not null then execute 'create index if not exists org_teams_lead_employee_id_fk_idx on public.org_teams(lead_employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.calendar_attendees') is not null then execute 'create index if not exists calendar_attendees_employee_id_fk_idx on public.calendar_attendees(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.calendar_events') is not null then execute 'create index if not exists calendar_events_organizer_id_fk_idx on public.calendar_events(organizer_id)'; end if; end $$;
do $$ begin if to_regclass('public.calendar_events') is not null then execute 'create index if not exists calendar_events_project_id_fk_idx on public.calendar_events(project_id)'; end if; end $$;
do $$ begin if to_regclass('public.kpi_values') is not null then execute 'create index if not exists kpi_values_employee_id_fk_idx on public.kpi_values(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.quality_assessments') is not null then execute 'create index if not exists quality_assessments_employee_id_fk_idx on public.quality_assessments(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.quality_assessments') is not null then execute 'create index if not exists quality_assessments_task_id_fk_idx on public.quality_assessments(task_id)'; end if; end $$;
do $$ begin if to_regclass('public.quality_assessments') is not null then execute 'create index if not exists quality_assessments_project_id_fk_idx on public.quality_assessments(project_id)'; end if; end $$;
do $$ begin if to_regclass('public.employees') is not null then execute 'create index if not exists employees_shift_id_fk_idx on public.employees(shift_id)'; end if; end $$;
do $$ begin if to_regclass('public.departments') is not null then execute 'create index if not exists departments_head_employee_id_fk_idx on public.departments(head_employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.review_assignments') is not null then execute 'create index if not exists review_assignments_reviewer_id_fk_idx on public.review_assignments(reviewer_id)'; end if; end $$;
do $$ begin if to_regclass('public.review_assignments') is not null then execute 'create index if not exists review_assignments_subject_id_fk_idx on public.review_assignments(subject_id)'; end if; end $$;
do $$ begin if to_regclass('public.exit_clearance_items') is not null then execute 'create index if not exists exit_clearance_items_owner_id_fk_idx on public.exit_clearance_items(owner_id)'; end if; end $$;
do $$ begin if to_regclass('public.task_events') is not null then execute 'create index if not exists task_events_task_id_fk_idx on public.task_events(task_id)'; end if; end $$;
do $$ begin if to_regclass('public.task_time_entries') is not null then execute 'create index if not exists task_time_entries_task_id_fk_idx on public.task_time_entries(task_id)'; end if; end $$;
do $$ begin if to_regclass('public.task_time_entries') is not null then execute 'create index if not exists task_time_entries_employee_id_fk_idx on public.task_time_entries(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.training_records') is not null then execute 'create index if not exists training_records_employee_id_fk_idx on public.training_records(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.scholar_batches') is not null then execute 'create index if not exists scholar_batches_course_id_fk_idx on public.scholar_batches(course_id)'; end if; end $$;
do $$ begin if to_regclass('public.scholar_enrollments') is not null then execute 'create index if not exists scholar_enrollments_batch_id_fk_idx on public.scholar_enrollments(batch_id)'; end if; end $$;
do $$ begin if to_regclass('public.scholar_fee_payments') is not null then execute 'create index if not exists scholar_fee_payments_enrollment_id_fk_idx on public.scholar_fee_payments(enrollment_id)'; end if; end $$;
do $$ begin if to_regclass('public.scholar_session_attendance') is not null then execute 'create index if not exists scholar_session_attendance_student_id_fk_idx on public.scholar_session_attendance(student_id)'; end if; end $$;
do $$ begin if to_regclass('public.scholar_students') is not null then execute 'create index if not exists scholar_students_counsellor_id_fk_idx on public.scholar_students(counsellor_id)'; end if; end $$;
do $$ begin if to_regclass('public.vendor_payments') is not null then execute 'create index if not exists vendor_payments_vendor_id_fk_idx on public.vendor_payments(vendor_id)'; end if; end $$;
do $$ begin if to_regclass('public.vendor_payments') is not null then execute 'create index if not exists vendor_payments_expense_id_fk_idx on public.vendor_payments(expense_id)'; end if; end $$;
do $$ begin if to_regclass('public.finance_expenses') is not null then execute 'create index if not exists finance_expenses_vendor_id_fk_idx on public.finance_expenses(vendor_id)'; end if; end $$;
do $$ begin if to_regclass('public.finance_expenses') is not null then execute 'create index if not exists finance_expenses_project_id_fk_idx on public.finance_expenses(project_id)'; end if; end $$;
do $$ begin if to_regclass('public.work_group_members') is not null then execute 'create index if not exists work_group_members_employee_id_fk_idx on public.work_group_members(employee_id)'; end if; end $$;
do $$ begin if to_regclass('public.workflow_approval_cases') is not null then execute 'create index if not exists workflow_approval_cases_approver_id_fk_idx on public.workflow_approval_cases(approver_id)'; end if; end $$;
do $$ begin if to_regclass('public.workflow_approval_cases') is not null then execute 'create index if not exists workflow_approval_cases_requester_id_fk_idx on public.workflow_approval_cases(requester_id)'; end if; end $$;
do $$ begin if to_regclass('public.schedule_assignments') is not null then execute 'create index if not exists schedule_assignments_shift_id_fk_idx on public.schedule_assignments(shift_id)'; end if; end $$;
do $$ begin if to_regclass('public.salary_structures') is not null then execute 'create index if not exists salary_structures_incentive_policy_id_fk_idx on public.salary_structures(incentive_policy_id)'; end if; end $$;
do $$ begin if to_regclass('public.candidates') is not null then execute 'create index if not exists candidates_department_id_fk_idx on public.candidates(department_id)'; end if; end $$;
do $$ begin if to_regclass('public.candidate_interviews') is not null then execute 'create index if not exists candidate_interviews_interviewer_id_fk_idx on public.candidate_interviews(interviewer_id)'; end if; end $$;
do $$ begin if to_regclass('public.company_announcements') is not null then execute 'create index if not exists company_announcements_department_id_fk_idx on public.company_announcements(department_id)'; end if; end $$;
do $$ begin if to_regclass('public.designations') is not null then execute 'create index if not exists designations_department_id_fk_idx on public.designations(department_id)'; end if; end $$;
do $$ begin if to_regclass('public.asset_maintenance') is not null then execute 'create index if not exists asset_maintenance_reported_by_fk_idx on public.asset_maintenance(reported_by)'; end if; end $$;

create index if not exists notifications_unread_idx on notifications(recipient_id, created_at desc) where read_at is null;
create index if not exists chat_members_employee_idx on chat_channel_members(employee_id, channel_id);
create index if not exists employees_user_active_idx on employees(user_id) where status <> 'EXITED';
create index if not exists employees_manager_active_idx on employees(manager_id) where status <> 'EXITED';

analyze;

-- ---------------------------------------------------------------------------
-- RLS: evaluate "who am I" / "my org" / "do I have permission X" once per query, not once per row.
-- (Supabase performance advisor: wrap stable auth helpers in a sub-select so Postgres caches them as an initplan.)
-- Only argument-free / literal-argument calls are wrapped; row-dependent checks are left exactly as they were.
-- ---------------------------------------------------------------------------
create or replace function rls_wrap_expr(e text) returns text language plpgsql immutable as $$
begin
  if e is null then return null; end if;
  e := regexp_replace(e, '(\(\s*SELECT\s+)?current_org_id\(\)(\s+AS\s+current_org_id\s*\))?', '(SELECT current_org_id())', 'gi');
  e := regexp_replace(e, '(\(\s*SELECT\s+)?current_employee_id\(\)(\s+AS\s+current_employee_id\s*\))?', '(SELECT current_employee_id())', 'gi');
  e := regexp_replace(e, '(\(\s*SELECT\s+)?auth\.uid\(\)(\s+AS\s+uid\s*\))?', '(SELECT auth.uid())', 'gi');
  e := regexp_replace(e, '(\(\s*SELECT\s+)?has_perm\((''[^'']*''(::text)?)\)(\s+AS\s+has_perm\s*\))?', '(SELECT has_perm(\2))', 'gi');
  return e;
end $$;

-- Tables that another policy looks into (… FROM x / JOIN x) are skipped: giving their policies a sub-select makes
-- Postgres treat the chain as recursive ("infinite recursion detected in policy").
do $$
declare p record; v_using text; v_check text; v_sql text; v_skip text[];
begin
  select coalesce(array_agg(distinct lower(m[1])), '{}') into v_skip
    from pg_policies pp,
         regexp_matches(coalesce(pp.qual, '') || ' ' || coalesce(pp.with_check, ''), '(?:FROM|JOIN)\s+(?:public\.)?([a-z_][a-z0-9_]*)', 'gi') m
   where pp.schemaname = 'public';
  for p in select schemaname, tablename, policyname, qual, with_check from pg_policies
            where schemaname = 'public' and not (tablename = any (v_skip)) loop
    v_using := rls_wrap_expr(p.qual);
    v_check := rls_wrap_expr(p.with_check);
    if v_using is not distinct from p.qual and v_check is not distinct from p.with_check then continue; end if;
    v_sql := format('alter policy %I on %I.%I', p.policyname, p.schemaname, p.tablename);
    if v_using is not null then v_sql := v_sql || ' using (' || v_using || ')'; end if;
    if v_check is not null then v_sql := v_sql || ' with check (' || v_check || ')'; end if;
    execute v_sql;
  end loop;
end $$;
drop function rls_wrap_expr(text);

-- >>> 0046_daily_update_alerts_sessions.sql
-- =============================================================================
-- VSM Growth Operations — 0046 Daily-update alerts + dates, one-active-session check
-- 1) Daily updates
--    * Submitting (or editing) an update notifies the person's manager — or HR if they have no manager.
--    * A manager's feedback notifies the employee.
--    * The update can be for any day from 7 days ago to today (India time), never the future; edits allowed
--      in that window until the manager has reviewed it.
-- 2) Sessions: the app can ask how many OTHER sign-ins a person has that were active in the last 2 hours
--    (service key only), so signing in while the panel is open elsewhere asks you to close those first.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. Daily updates
-- ---------------------------------------------------------------------------
create or replace function ist_today() returns date language sql stable as $$
  select (now() at time zone 'Asia/Kolkata')::date
$$;

drop policy if exists du_update_own on daily_updates;
create policy du_update_own on daily_updates for update to authenticated
  using (employee_id = current_employee_id() and work_date >= ist_today() - 7 and reviewed_by is null)
  with check (employee_id = current_employee_id() and reviewed_by is null);

create or replace function daily_update_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  -- The author writing their own update: today or up to 7 days back, never the future.
  if new.employee_id = current_employee_id() then
    if new.work_date > ist_today() then
      raise exception 'You can''t write an update for a future date' using errcode = 'P0001';
    end if;
    if new.work_date < ist_today() - 7 then
      raise exception 'Updates can be added for the last 7 days only' using errcode = 'P0001';
    end if;
    if tg_op = 'UPDATE' and new.work_date is distinct from old.work_date then
      raise exception 'Pick the date before you save — an existing update can''t move to another day' using errcode = 'P0001';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists daily_update_guard on daily_updates;
create trigger daily_update_guard before insert or update on daily_updates for each row execute function daily_update_guard();

create or replace function daily_update_alert() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare e employees; r record; v_day text;
begin
  select * into e from employees where id = new.employee_id;
  v_day := to_char(new.work_date, 'DD Mon');
  -- The manager left feedback → tell the author.
  if tg_op = 'UPDATE' and new.manager_comment is not null and new.manager_comment is distinct from old.manager_comment then
    perform notify(new.org_id, new.employee_id, 'TASKS', 'Feedback on your daily update (' || v_day || ')',
      left(new.manager_comment, 140), '/daily-updates?date=' || new.work_date, 'du-feedback:' || new.id || ':' || md5(new.manager_comment));
    return null;
  end if;
  -- The author submitted or edited it → tell their manager (or HR when there is none). Edits re-notify at most hourly.
  if new.employee_id is distinct from current_employee_id() and tg_op = 'UPDATE' then return null; end if;
  if tg_op = 'UPDATE' and new.completed is not distinct from old.completed and new.in_progress is not distinct from old.in_progress
     and new.blockers is not distinct from old.blockers and new.tomorrow is not distinct from old.tomorrow
     and new.minutes_spent is not distinct from old.minutes_spent then
    return null;
  end if;
  for r in
    select m.id from employees m
     where m.org_id = new.org_id and m.status <> 'EXITED' and m.id <> new.employee_id
       and (m.id = e.manager_id
            or (e.manager_id is null and (m.role in ('HR_MANAGER') or employee_has_perm(m.id, 'people.view_all')) and m.role <> 'SUPER_ADMIN'))
     limit 10
  loop
    perform notify(new.org_id, r.id, 'TASKS',
      case when tg_op = 'INSERT' then 'Daily update from ' else 'Daily update edited by ' end || e.full_name || ' (' || v_day || ')',
      case when coalesce(new.blockers, '') <> '' then 'Blocker: ' || left(new.blockers, 120) else left(new.completed, 140) end,
      '/daily-updates?view=team', 'du:' || new.id || ':' || r.id || ':' || to_char(now(), 'YYYYMMDDHH24'));
  end loop;
  return null;
end $$;
drop trigger if exists daily_update_alert on daily_updates;
create trigger daily_update_alert after insert or update on daily_updates for each row execute function daily_update_alert();

-- ---------------------------------------------------------------------------
-- 2. Other active sign-ins (Supabase keeps sessions in auth.sessions)
-- ---------------------------------------------------------------------------
create or replace function auth_other_sessions(p_user uuid, p_current uuid) returns int
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare v int := 0;
begin
  if to_regclass('auth.sessions') is null then return 0; end if;
  -- "Active" = refreshed in the last 2 hours: an open panel refreshes its token about every hour.
  execute $q$
    select count(*)::int from auth.sessions s
     where s.user_id = $1 and s.id is distinct from $2
       and (s.not_after is null or s.not_after > now())
       and coalesce(s.refreshed_at, s.updated_at, s.created_at) > now() - interval '2 hours'
  $q$ into v using p_user, p_current;
  return v;
end $$;
revoke all on function auth_other_sessions(uuid, uuid) from public, anon, authenticated;
grant execute on function auth_other_sessions(uuid, uuid) to service_role;

select audit_attach_all();

