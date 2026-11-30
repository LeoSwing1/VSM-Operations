-- =============================================================================
-- VSM Growth Operations — 0047 Daily task board
-- 1) Every task can belong to a work day (task_date). Tasks with a deadline get that day automatically.
-- 2) Daily routines: a manager / TL / HR / admin sets a task once ("every Mon–Sat, due 6 PM") for a person or a
--    whole team; the system creates that day's task each morning (skips holidays and approved leave).
-- 3) Task board: per person for a day — done / awaiting approval / in progress / not started / behind,
--    hours, who approved it and when, clock-in and daily-update status. Activity feed of the day.
-- 4) Automation: approval / send-back / blocked notifications (→ in-app, push, WhatsApp per preferences),
--    morning "today's tasks" note, 6:30 PM nudges to people with open work and to their managers,
--    and a day summary to Slack / Teams / webhooks (event task.daily_summary).
-- 5) HR managers can see, assign and approve tasks for everyone.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. Work day on tasks
-- ---------------------------------------------------------------------------
alter table tasks add column if not exists task_date date;
alter table tasks add column if not exists recurring_id uuid;
create index if not exists tasks_day_idx on tasks(org_id, task_date, assignee_id) where task_date is not null;

create or replace function org_tz(p_org uuid) returns text
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select timezone from organizations where id = p_org), 'Asia/Kolkata')
$$;

create or replace function tasks_set_day() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if tg_op = 'UPDATE' and new.deadline is distinct from old.deadline and old.deadline is not null
     and new.task_date is not distinct from old.task_date
     and old.task_date = (old.deadline at time zone org_tz(old.org_id))::date then
    new.task_date := null;                                -- was following the deadline: follow the new one
  end if;
  if new.task_date is null and new.deadline is not null then
    new.task_date := (new.deadline at time zone org_tz(new.org_id))::date;
  end if;
  return new;
end $$;
drop trigger if exists tasks_set_day_trg on tasks;
create trigger tasks_set_day_trg before insert or update on tasks for each row execute function tasks_set_day();

-- Backfill (quietly — not a user action).
select set_config('app.audit_off', 'on', true);
update tasks t set task_date = (t.deadline at time zone org_tz(t.org_id))::date
 where t.task_date is null and t.deadline is not null;
select set_config('app.audit_off', 'off', true);

-- ---------------------------------------------------------------------------
-- 2. HR managers: see, assign and approve everyone's tasks
-- ---------------------------------------------------------------------------
create or replace function seed_tasks_hr(p_org uuid) returns void
language sql security definer set search_path = public, pg_temp as $$
  insert into role_permissions(org_id, role, permission)
  values (p_org, 'HR_MANAGER', 'tasks.manage'), (p_org, 'HR_MANAGER', 'tasks.view_all'), (p_org, 'HR_MANAGER', 'tasks.review')
  on conflict do nothing
$$;
revoke all on function seed_tasks_hr(uuid) from public, anon, authenticated;
select seed_tasks_hr(id) from organizations;

-- Same rules as 0040, plus: the work day is a task detail (only the assigning manager moves it), and the
-- routine link is set by the system only. People with tasks.manage + people.manage (HR) can assign anyone.
create or replace function tasks_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); v_manager boolean;
begin
  new.updated_at := now();
  if auth.uid() is null then return new; end if;
  if tg_op = 'UPDATE' and coalesce(current_setting('app.claiming', true), '') = 'on' then return new; end if;
  v_manager := has_perm('tasks.manage') and (new.assigned_by = v_me or has_perm('tasks.view_all') or has_perm('people.manage')
               or is_in_my_team(new.assignee_id) or (new.team_id is not null and can_assign_team(new.team_id)));
  if tg_op = 'INSERT' then
    -- Routine tasks come from task_recurring_generate(), which has already checked who may assign them.
    if coalesce(current_setting('app.recurring', true), '') = 'on' and new.recurring_id is not null then
      new.quality_score := null; new.reviewed_by := null; new.reviewed_at := null; new.status := 'TODO';
      return new;
    end if;
    if not v_manager and new.assignee_id is distinct from v_me then
      raise exception 'tasks.manage required to assign work to others' using errcode='42501';
    end if;
    if new.team_id is not null and new.assignee_id is null and not can_assign_team(new.team_id) then
      raise exception 'You can''t give work to that team.' using errcode='42501';
    end if;
    new.recurring_id := null;
    new.assigned_by := v_me;
    new.quality_score := null; new.reviewed_by := null; new.reviewed_at := null;
    if new.status = 'COMPLETED' then new.status := 'TODO'; end if;
    return new;
  end if;
  new.recurring_id := old.recurring_id;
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
    if (new.title, new.description, new.assignee_id, new.deadline, new.priority, new.project_id, new.estimated_hours, new.team_id, new.task_date)
       is distinct from (old.title, old.description, old.assignee_id, old.deadline, old.priority, old.project_id, old.estimated_hours, old.team_id, old.task_date)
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

-- ---------------------------------------------------------------------------
-- 3. Notifications on the task's life (approved, sent back, blocked). Routine tasks are announced once per
--    morning instead of one "New task" + email each.
-- ---------------------------------------------------------------------------
create or replace function tasks_notify() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_email text; v_by text;
begin
  if new.assignee_id is not null and (tg_op = 'INSERT' or new.assignee_id is distinct from old.assignee_id)
     and new.assignee_id is distinct from current_employee_id() and new.recurring_id is null then
    perform notify(new.org_id, new.assignee_id, 'TASKS', 'New task: ' || new.title,
                   case when new.task_date is not null then 'For ' || to_char(new.task_date, 'DD Mon') end,
                   '/tasks?focus=' || new.id, 'task.assigned:' || new.id || ':' || new.assignee_id);
    select official_email into v_email from employees where id = new.assignee_id;
    perform enqueue_email(new.org_id, v_email, new.assignee_id, 'task.assigned',
      jsonb_build_object('task_id', new.id, 'title', new.title, 'deadline', new.deadline),
      'task.assigned:' || new.id || ':' || new.assignee_id);
  end if;
  if tg_op = 'UPDATE' then
    if new.status = 'REVIEW' and old.status <> 'REVIEW' and new.assigned_by is not null then
      perform notify(new.org_id, new.assigned_by, 'TASKS', 'Ready for approval: ' || new.title,
                     (select full_name from employees where id = new.assignee_id) || ' submitted it.',
                     '/tasks/board?date=' || coalesce(new.task_date, (now() at time zone org_tz(new.org_id))::date),
                     'task.review:' || new.id || ':' || new.reopen_count);
    end if;
    if new.status = 'BLOCKED' and old.status <> 'BLOCKED' and new.assigned_by is not null
       and new.assigned_by is distinct from new.assignee_id then
      perform notify(new.org_id, new.assigned_by, 'TASKS', 'Blocked: ' || new.title,
                     (select full_name from employees where id = new.assignee_id) || ' is stuck on this — check in with them.',
                     '/tasks?focus=' || new.id, 'task.blocked:' || new.id || ':' || coalesce(new.started_at::text, '') || ':' || new.reopen_count);
    end if;
    if new.reviewed_at is distinct from old.reviewed_at and new.assignee_id is not null then
      select full_name into v_by from employees where id = new.reviewed_by;
      if new.status = 'COMPLETED' then
        perform notify(new.org_id, new.assignee_id, 'TASKS', '✅ Approved: ' || new.title,
                       'Approved by ' || coalesce(v_by, 'your manager') || coalesce(' · quality ' || round(new.quality_score)::text, '')
                       || coalesce(' — ' || nullif(trim(new.review_note), ''), ''),
                       '/tasks/board', 'task.approved:' || new.id);
      else
        perform notify(new.org_id, new.assignee_id, 'TASKS', '↩ Sent back: ' || new.title,
                       coalesce(v_by, 'Your manager') || ' asked for changes' || coalesce(': ' || nullif(trim(new.review_note), ''), '.'),
                       '/tasks?focus=' || new.id, 'task.reopened:' || new.id || ':' || new.reopen_count);
      end if;
    end if;
  end if;
  return new;
end $$;

-- Slack / Teams / webhooks: say who approved it; new day-summary event.
create or replace function org_event_keys() returns text[] language sql immutable as $$
  select array['lead.created','lead.won','employee.joined','leave.approved','payroll.approved',
               'announcement.published','task.completed','task.daily_summary','integration.failing']
$$;

create or replace function org_events_from_tasks() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_name text; v_by text;
begin
  if new.status = 'COMPLETED' and old.status <> 'COMPLETED' then
    select full_name into v_name from employees where id = new.assignee_id;
    select full_name into v_by from employees where id = new.reviewed_by;
    perform emit_org_event(new.org_id, 'task.completed', jsonb_build_object('task_id', new.id, 'title', new.title,
      'assignee', v_name, 'approved_by', v_by, 'quality', new.quality_score, 'link', '/tasks/board'), 'task.completed:' || new.id);
  end if;
  return new;
end $$;

-- ---------------------------------------------------------------------------
-- 4. Daily routines
-- ---------------------------------------------------------------------------
create table if not exists task_recurring (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  title text not null check (length(trim(title)) between 2 and 300),
  description text check (description is null or length(description) <= 5000),
  assignee_id uuid references employees(id) on delete cascade,
  team_id uuid references org_teams(id) on delete cascade,
  project_id uuid references projects(id) on delete set null,
  priority priority_level not null default 'MEDIUM',
  estimated_hours numeric(5,2) check (estimated_hours is null or estimated_hours between 0 and 24),
  due_time time not null default '18:00',
  weekdays smallint[] not null default '{1,2,3,4,5,6}'
    check (cardinality(weekdays) between 1 and 7 and weekdays <@ '{1,2,3,4,5,6,7}'::smallint[]),
  start_date date not null default (now() at time zone 'Asia/Kolkata')::date,
  end_date date,
  active boolean not null default true,
  created_by uuid references employees(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((assignee_id is null) <> (team_id is null)),
  check (end_date is null or end_date >= start_date)
);
create index if not exists task_recurring_org_idx on task_recurring(org_id) where active;
create unique index if not exists tasks_routine_day_uq on tasks(recurring_id, task_date, assignee_id) where recurring_id is not null;
do $$ begin
  alter table tasks add constraint tasks_recurring_fk foreign key (recurring_id) references task_recurring(id) on delete set null;
exception when duplicate_object then null; end $$;

-- Who may give a routine to this person / team.
create or replace function can_assign_to(p_emp uuid) returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select has_perm('tasks.manage') and exists (select 1 from employees e where e.id = p_emp and e.org_id = current_org_id())
     and (p_emp = current_employee_id() or has_perm('tasks.view_all') or has_perm('people.manage') or is_in_my_team(p_emp))
$$;
grant execute on function can_assign_to(uuid) to authenticated;

create or replace function task_recurring_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  new.updated_at := now();
  if auth.uid() is null then return new; end if;
  if new.org_id is distinct from current_org_id() then raise exception 'wrong organisation' using errcode = '42501'; end if;
  if new.assignee_id is not null and not can_assign_to(new.assignee_id) then
    raise exception 'You can''t give daily work to that person.' using errcode = '42501';
  end if;
  if new.team_id is not null and not can_assign_team(new.team_id) then
    raise exception 'You can''t give daily work to that team.' using errcode = '42501';
  end if;
  if tg_op = 'INSERT' then new.created_by := current_employee_id();
  else new.created_by := old.created_by; new.created_at := old.created_at; end if;
  return new;
end $$;
drop trigger if exists task_recurring_guard_trg on task_recurring;
create trigger task_recurring_guard_trg before insert or update on task_recurring for each row execute function task_recurring_guard();

alter table task_recurring enable row level security;
drop policy if exists tr_read on task_recurring;
create policy tr_read on task_recurring for select to authenticated using (
  org_id = (select current_org_id()) and (
    created_by = (select current_employee_id()) or assignee_id = (select current_employee_id())
    or (select has_perm('tasks.view_all'))
    or ((select has_perm('tasks.view_team')) and assignee_id is not null and is_in_my_team(assignee_id))
    or (team_id is not null and exists (select 1 from org_team_members tm where tm.team_id = task_recurring.team_id
                                          and tm.employee_id = (select current_employee_id())))
    or (team_id is not null and can_assign_team(team_id))));
drop policy if exists tr_insert on task_recurring;
create policy tr_insert on task_recurring for insert to authenticated
  with check (org_id = (select current_org_id()) and (select has_perm('tasks.manage')));
drop policy if exists tr_update on task_recurring;
create policy tr_update on task_recurring for update to authenticated
  using (org_id = (select current_org_id()) and (select has_perm('tasks.manage'))
         and (created_by = (select current_employee_id()) or (select has_perm('tasks.view_all'))))
  with check (org_id = (select current_org_id()));
drop policy if exists tr_delete on task_recurring;
create policy tr_delete on task_recurring for delete to authenticated
  using (org_id = (select current_org_id()) and (select has_perm('tasks.manage'))
         and (created_by = (select current_employee_id()) or (select has_perm('tasks.view_all'))));
revoke all on task_recurring from anon;
grant select, insert, update, delete on task_recurring to authenticated;

-- Create a day's routine tasks for one organisation (optionally one routine). Idempotent.
-- Skips holidays, the routine's off days, exited people, and anyone on approved leave that day.
create or replace function task_recurring_generate(p_org uuid, p_day date, p_routine uuid default null) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare r task_recurring; m record; v_tz text := org_tz(p_org); v_id uuid; v_new uuid[] := '{}'; a record;
begin
  if exists (select 1 from holidays where org_id = p_org and holiday_date = p_day) then return 0; end if;
  perform set_config('app.recurring', 'on', true);
  for r in select * from task_recurring tr
            where tr.org_id = p_org and tr.active and (p_routine is null or tr.id = p_routine)
              and p_day >= tr.start_date and (tr.end_date is null or p_day <= tr.end_date)
              and extract(isodow from p_day)::smallint = any (tr.weekdays) loop
    for m in select e.id from employees e
              where e.org_id = p_org and e.status <> 'EXITED'
                and ((r.assignee_id is not null and e.id = r.assignee_id)
                  or (r.team_id is not null and e.id is distinct from r.created_by
                      and exists (select 1 from org_team_members tm where tm.team_id = r.team_id and tm.employee_id = e.id)))
                and not exists (select 1 from leave_requests lr where lr.employee_id = e.id and lr.status = 'APPROVED'
                                  and p_day between lr.start_date and lr.end_date and not coalesce(lr.half_day, false)) loop
      v_id := null;
      insert into tasks(org_id, title, description, assignee_id, assigned_by, team_id, project_id, priority, deadline,
                        estimated_hours, status, task_date, recurring_id)
      values (p_org, r.title, r.description, m.id, r.created_by, r.team_id, r.project_id, r.priority,
              (p_day + r.due_time) at time zone v_tz, r.estimated_hours, 'TODO', p_day, r.id)
      on conflict (recurring_id, task_date, assignee_id) where recurring_id is not null do nothing
      returning id into v_id;
      if v_id is not null then v_new := v_new || v_id; end if;
    end loop;
  end loop;
  perform set_config('app.recurring', 'off', true);
  -- One note per person: "Today's tasks · 3"
  for a in select t.assignee_id, count(*) n, string_agg('• ' || t.title, E'\n' order by t.deadline, t.title) titles
             from tasks t where t.org_id = p_org and t.task_date = p_day and t.recurring_id is not null
              and t.assignee_id in (select assignee_id from tasks where id = any (v_new))
            group by t.assignee_id loop
    perform notify(p_org, a.assignee_id, 'TASKS', 'Your daily tasks · ' || a.n, left(a.titles, 900),
                   '/tasks/board?date=' || p_day, 'daily-tasks:' || p_day || ':' || a.n);
  end loop;
  return cardinality(v_new);
end $$;
revoke all on function task_recurring_generate(uuid, date, uuid) from public, anon, authenticated;
grant execute on function task_recurring_generate(uuid, date, uuid) to service_role;

-- Right after saving a routine: create today's task now instead of waiting for tomorrow.
create or replace function task_routine_start(p_routine uuid) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare r task_recurring;
begin
  select * into r from task_recurring where id = p_routine and org_id = current_org_id();
  if r.id is null or not has_perm('tasks.manage')
     or not (r.created_by = current_employee_id() or has_perm('tasks.view_all')) then
    raise exception 'Unknown routine.' using errcode = '42501';
  end if;
  return task_recurring_generate(r.org_id, (now() at time zone org_tz(r.org_id))::date, r.id);
end $$;
revoke all on function task_routine_start(uuid) from public, anon;
grant execute on function task_routine_start(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- 5. Board + activity (scoped: yourself; your team with tasks.view_team; everyone with tasks.view_all)
-- ---------------------------------------------------------------------------
drop function if exists task_board(date, uuid);   -- 0048 widens it; keeps re-runs of the catch-up safe
create or replace function task_board(p_day date, p_team uuid default null)
returns table(employee_id uuid, full_name text, designation text, manager_name text,
              total int, done int, awaiting int, in_progress int, todo int, blocked int, overdue int, carried int,
              est_hours numeric, actual_hours numeric, logged_minutes int,
              first_started_at timestamptz, last_submitted_at timestamptz,
              last_approved_at timestamptz, last_approved_by text,
              on_leave boolean, clocked_in boolean, update_done boolean, state text)
language sql stable security definer set search_path = public, pg_temp as $$
  with me as (
    select current_employee_id() as id, current_org_id() as org, org_tz(current_org_id()) as tz,
           has_perm('tasks.view_all') as all_ok, has_perm('tasks.view_team') as team_ok
  ), ppl as (
    select e.id, e.full_name, e.designation, mg.full_name as mgr
      from employees e cross join me left join employees mg on mg.id = e.manager_id
     where e.org_id = me.org and e.status <> 'EXITED' and me.id is not null
       and (e.id = me.id or me.all_ok or (me.team_ok and is_in_my_team(e.id)))
       and (p_team is null or exists (select 1 from org_team_members tm where tm.team_id = p_team and tm.employee_id = e.id))
  ), t as (
    select tk.* from tasks tk join ppl on ppl.id = tk.assignee_id
     where tk.org_id = (select org from me) and tk.task_date = p_day and tk.status <> 'CANCELLED'
  ), agg as (
    select t.assignee_id,
           count(*)::int as total,
           count(*) filter (where status = 'COMPLETED')::int as done,
           count(*) filter (where status = 'REVIEW')::int as awaiting,
           count(*) filter (where status = 'IN_PROGRESS')::int as in_progress,
           count(*) filter (where status in ('TODO','BACKLOG'))::int as todo,
           count(*) filter (where status = 'BLOCKED')::int as blocked,
           count(*) filter (where status not in ('COMPLETED','REVIEW') and deadline < now())::int as overdue,
           sum(estimated_hours) as est_hours, sum(actual_hours) as actual_hours,
           min(started_at) as first_started_at, max(submitted_at) as last_submitted_at,
           max(reviewed_at) filter (where status = 'COMPLETED') as last_approved_at
      from t group by t.assignee_id
  ), carry as (
    select tk.assignee_id, count(*)::int as carried
      from tasks tk join ppl on ppl.id = tk.assignee_id
     where tk.org_id = (select org from me) and tk.task_date < p_day and tk.task_date >= p_day - 30
       and tk.status not in ('COMPLETED','CANCELLED','REVIEW')
     group by tk.assignee_id
  ), mins as (
    select te.employee_id, sum(te.minutes)::int as m
      from task_time_entries te join ppl on ppl.id = te.employee_id
     where te.work_date = p_day and te.status <> 'REJECTED'
     group by te.employee_id
  )
  select p.id, p.full_name, p.designation, p.mgr,
         coalesce(a.total, 0), coalesce(a.done, 0), coalesce(a.awaiting, 0), coalesce(a.in_progress, 0),
         coalesce(a.todo, 0), coalesce(a.blocked, 0), coalesce(a.overdue, 0), coalesce(c.carried, 0),
         a.est_hours, a.actual_hours, coalesce(mi.m, 0),
         a.first_started_at, a.last_submitted_at, a.last_approved_at,
         (select rv.full_name from t join employees rv on rv.id = t.reviewed_by
           where t.assignee_id = p.id and t.status = 'COMPLETED' order by t.reviewed_at desc nulls last limit 1),
         lv.on_leave, ci.clocked_in, du.update_done,
         case
           when lv.on_leave and coalesce(a.total, 0) = 0 then 'ON_LEAVE'
           when coalesce(a.total, 0) = 0 then 'NO_TASKS'
           when a.done = a.total then 'DONE'
           when a.done + a.awaiting = a.total then 'AWAITING'
           when a.overdue > 0 or p_day < (now() at time zone (select tz from me))::date then 'BEHIND'
           when a.blocked > 0 then 'BLOCKED'
           when a.in_progress + a.done + a.awaiting > 0 then 'IN_PROGRESS'
           else 'NOT_STARTED'
         end
    from ppl p
    left join agg a on a.assignee_id = p.id
    left join carry c on c.assignee_id = p.id
    left join mins mi on mi.employee_id = p.id
    cross join lateral (select exists (select 1 from leave_requests lr where lr.employee_id = p.id and lr.status = 'APPROVED'
                                         and p_day between lr.start_date and lr.end_date) as on_leave) lv
    cross join lateral (select exists (select 1 from attendance_events ae where ae.employee_id = p.id and ae.event_type = 'CLOCK_IN'
                                         and ae.occurred_at >= (p_day::timestamp at time zone (select tz from me))
                                         and ae.occurred_at < ((p_day + 1)::timestamp at time zone (select tz from me))) as clocked_in) ci
    cross join lateral (select exists (select 1 from daily_updates d where d.employee_id = p.id and d.work_date = p_day) as update_done) du
   order by p.full_name
$$;
revoke all on function task_board(date, uuid) from public, anon;
grant execute on function task_board(date, uuid) to authenticated;

create or replace function task_activity(p_day date, p_limit int default 80)
returns table(happened_at timestamptz, kind text, from_status task_status, to_status task_status, note text,
              task_id uuid, title text, actor_id uuid, actor_name text, assignee_id uuid, assignee_name text,
              quality numeric, routine boolean)
language sql stable security definer set search_path = public, pg_temp as $$
  select ev.created_at, ev.kind, ev.from_status, ev.to_status, ev.note, t.id, t.title,
         ev.actor_id, a.full_name, t.assignee_id, s.full_name, t.quality_score, t.recurring_id is not null
    from task_events ev
    join tasks t on t.id = ev.task_id
    left join employees a on a.id = ev.actor_id
    left join employees s on s.id = t.assignee_id
   where ev.org_id = current_org_id()
     and ev.created_at >= (p_day::timestamp at time zone org_tz(current_org_id()))
     and ev.created_at < ((p_day + 1)::timestamp at time zone org_tz(current_org_id()))
     and can_see_task(t)
   order by ev.created_at desc
   limit least(greatest(coalesce(p_limit, 80), 1), 200)
$$;
revoke all on function task_activity(date, int) from public, anon;
grant execute on function task_activity(date, int) to authenticated;

-- ---------------------------------------------------------------------------
-- 6. Evening close (from 6:30 PM local): nudge people with open work, tell their managers who is pending,
--    and post the day summary to Slack / Teams / webhooks. Safe to call every 5 minutes (deduped).
-- ---------------------------------------------------------------------------
create or replace function task_day_close(p_org uuid, p_day date) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record; n int := 0; v_people int; v_done int; v_await int; v_pending text[];
begin
  create temp table if not exists _task_day (assignee_id uuid, full_name text, manager_id uuid, total int, open_n int, await_n int)
    on commit drop;
  truncate _task_day;
  insert into _task_day
  select t.assignee_id, e.full_name, e.manager_id, count(*)::int,
         count(*) filter (where t.status not in ('COMPLETED','REVIEW'))::int,
         count(*) filter (where t.status = 'REVIEW')::int
    from tasks t join employees e on e.id = t.assignee_id and e.status <> 'EXITED'
   where t.org_id = p_org and t.task_date = p_day and t.status <> 'CANCELLED'
   group by t.assignee_id, e.full_name, e.manager_id;

  for r in select * from _task_day where open_n > 0 loop
    perform notify(p_org, r.assignee_id, 'TASKS', r.open_n || ' of ' || r.total || ' tasks still open today',
                   'Finish them or submit them for approval before you sign off.',
                   '/tasks/board?date=' || p_day, 'task-nudge:' || p_day);
    n := n + 1;
  end loop;

  for r in select manager_id, count(*)::int c,
                  string_agg(full_name || ' (' || open_n || ' open)', ', ' order by full_name) names
             from _task_day where open_n > 0 and manager_id is not null group by manager_id loop
    perform notify(p_org, r.manager_id, 'TASKS',
                   r.c || case when r.c = 1 then ' person hasn''t' else ' people haven''t' end || ' finished today''s tasks',
                   left(r.names, 900), '/tasks/board?date=' || p_day || '&filter=pending', 'task-team-nudge:' || p_day);
  end loop;

  select count(*), count(*) filter (where open_n = 0 and await_n = 0), coalesce(sum(await_n), 0),
         (array_agg(full_name order by full_name) filter (where open_n > 0))[1:15]
    into v_people, v_done, v_await, v_pending from _task_day;
  if v_people > 0 then
    perform emit_org_event(p_org, 'task.daily_summary', jsonb_build_object('date', p_day, 'people', v_people,
      'all_done', v_done, 'awaiting', v_await, 'pending', coalesce(to_jsonb(v_pending), '[]'::jsonb),
      'link', '/tasks/board?date=' || p_day), 'task.daily_summary:' || p_day);
  end if;
  return n;
end $$;
revoke all on function task_day_close(uuid, date) from public, anon, authenticated;
grant execute on function task_day_close(uuid, date) to service_role;

-- Called by the 5-minute cron: from 7 AM create today's routine tasks; from 6:30 PM run the evening close.
create or replace function task_board_tick() returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare o record; v_local timestamp; g int := 0; c int := 0;
begin
  for o in select id, coalesce(timezone, 'Asia/Kolkata') tz from organizations loop
    v_local := now() at time zone o.tz;
    if v_local::time >= time '07:00' and extract(isodow from v_local) between 1 and 7 then
      g := g + task_recurring_generate(o.id, v_local::date, null);
    end if;
    if v_local::time >= time '18:30' then
      c := c + task_day_close(o.id, v_local::date);
    end if;
  end loop;
  return jsonb_build_object('generated', g, 'nudged', c);
end $$;
revoke all on function task_board_tick() from public, anon, authenticated;
grant execute on function task_board_tick() to service_role;

select audit_attach_all();
