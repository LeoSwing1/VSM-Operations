-- =============================================================================
-- VSM Growth Operations — 0048 Team work → team chat → daily updates (one simple loop)
-- 1) A manager / TL / HR / admin gives a task to a TEAM for a day or a week (assign_team_work).
--    Everyone in the team gets their own copy + a notification, and the team chat gets
--    "📌 Priya assigned a task to Developers Team …".
-- 2) Members ACKNOWLEDGE it (posted in the team chat as a reply; the manager hears when all have).
-- 3) Every day members submit their daily update with a status for EACH open task (worked on it / finished /
--    blocked / not started). Finishing sends the task for approval. The update and every submission /
--    approval are posted in the team chat.
-- 4) Rules (task_policy, on by default): you can't clock out until today's daily update is in, and the
--    update must report on every open task. Admins can switch either off.
-- 5) The task board counts week tasks on every day of their week and shows who has no update.
-- Auto chat posts don't fire "new message" notifications (people already get the task notification).
-- =============================================================================

-- ---------------------------------------------------------------------------
-- 1. Rules
-- ---------------------------------------------------------------------------
create table if not exists task_policy (
  org_id uuid primary key references organizations(id) on delete cascade,
  require_update_to_clock_out boolean not null default true,
  require_task_status boolean not null default true,
  updated_by uuid references employees(id) on delete set null,
  updated_at timestamptz not null default now()
);
insert into task_policy(org_id) select id from organizations on conflict do nothing;
alter table task_policy enable row level security;
drop policy if exists task_policy_read on task_policy;
create policy task_policy_read on task_policy for select to authenticated using (org_id = (select current_org_id()));
drop policy if exists task_policy_write on task_policy;
create policy task_policy_write on task_policy for update to authenticated
  using (org_id = (select current_org_id()) and ((select has_perm('tasks.view_all')) or (select has_perm('settings.manage'))))
  with check (org_id = (select current_org_id()));
revoke all on task_policy from anon;
grant select, update on task_policy to authenticated;

create or replace function task_policy_of(p_org uuid) returns task_policy
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce((select tp from task_policy tp where tp.org_id = p_org), row(p_org, true, true, null, now())::task_policy)
$$;

create or replace function task_policy_stamp() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  new.updated_at := now(); new.updated_by := current_employee_id(); new.org_id := old.org_id;
  return new;
end $$;
drop trigger if exists task_policy_stamp_trg on task_policy;
create trigger task_policy_stamp_trg before update on task_policy for each row execute function task_policy_stamp();

-- New organisations get the rules row too.
create or replace function task_policy_seed() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin insert into task_policy(org_id) values (new.id) on conflict do nothing; return new; end $$;
drop trigger if exists organizations_task_policy on organizations;
create trigger organizations_task_policy after insert on organizations for each row execute function task_policy_seed();

-- ---------------------------------------------------------------------------
-- 2. Team assignments (a day or a week)
-- ---------------------------------------------------------------------------
create table if not exists task_assignments (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  team_id uuid not null references org_teams(id) on delete cascade,
  title text not null check (length(trim(title)) between 2 and 300),
  description text check (description is null or length(description) <= 5000),
  priority priority_level not null default 'MEDIUM',
  start_date date not null,
  due_at timestamptz not null,
  estimated_hours numeric(6,2) check (estimated_hours is null or estimated_hours between 0 and 200),
  chat_message_id uuid references chat_messages(id) on delete set null,
  created_by uuid references employees(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists task_assignments_team_idx on task_assignments(org_id, team_id, start_date desc);

alter table tasks add column if not exists assignment_id uuid references task_assignments(id) on delete set null;
alter table tasks add column if not exists work_start date;          -- first day of a week task (null = single day)
alter table tasks add column if not exists acknowledged_at timestamptz;
create index if not exists tasks_assignment_idx on tasks(assignment_id) where assignment_id is not null;
create index if not exists tasks_span_idx on tasks(org_id, work_start, task_date) where work_start is not null;

-- assignment / work_start / acknowledgement are set by the system only.
create or replace function tasks_team_fields_guard() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if auth.uid() is null or coalesce(current_setting('app.team_work', true), '') = 'on' then return new; end if;
  if tg_op = 'INSERT' then
    new.assignment_id := null; new.work_start := null; new.acknowledged_at := null;
  else
    new.assignment_id := old.assignment_id; new.work_start := old.work_start;
    if new.acknowledged_at is distinct from old.acknowledged_at then new.acknowledged_at := old.acknowledged_at; end if;
    -- Starting or finishing work counts as acknowledging it.
    if new.acknowledged_at is null and new.status in ('IN_PROGRESS','REVIEW','BLOCKED') and new.assignee_id = current_employee_id() then
      new.acknowledged_at := now();
    end if;
  end if;
  return new;
end $$;
drop trigger if exists tasks_team_fields_trg on tasks;
create trigger tasks_team_fields_trg before insert or update on tasks for each row execute function tasks_team_fields_guard();

alter table task_assignments enable row level security;
drop policy if exists ta_read on task_assignments;
create policy ta_read on task_assignments for select to authenticated using (
  org_id = (select current_org_id()) and (
    created_by = (select current_employee_id()) or (select has_perm('tasks.view_all'))
    or exists (select 1 from org_team_members m where m.team_id = task_assignments.team_id and m.employee_id = (select current_employee_id()))
    or can_assign_team(team_id)));
revoke all on task_assignments from anon;
grant select on task_assignments to authenticated;

-- ---------------------------------------------------------------------------
-- 3. Team chat helpers
-- ---------------------------------------------------------------------------
-- Auto posts stay quiet (no "new message" notification) — the task / update notifications already went out.
create or replace function notify_chat_message() returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare v_name text;
begin
 if coalesce(current_setting('app.chat_quiet', true), '') = 'on' then return new; end if;
 select name into v_name from chat_channels where id=new.channel_id;
 insert into notifications(org_id,recipient_id,category,title,body,link,dedupe_key)
 select new.org_id,m.employee_id,'CHAT_MESSAGE','New message in '||coalesce(v_name,'team chat'),left(new.body,180),'/chat/'||new.channel_id::text,'chat:'||new.id::text||':'||m.employee_id::text
 from chat_channel_members m where m.channel_id=new.channel_id and m.employee_id<>new.author_id
 on conflict(recipient_id,dedupe_key) do nothing;
 return new;
end $$;

-- The team's chat group, created (with all members) the first time it's needed.
create or replace function ensure_team_chat(p_team uuid, p_actor uuid) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare t org_teams; v_chan uuid; v_owner uuid;
begin
  select * into t from org_teams where id = p_team for update;
  if t.id is null then return null; end if;
  v_chan := t.chat_channel_id;
  if v_chan is not null and exists (select 1 from chat_channels where id = v_chan and archived_at is null) then return v_chan; end if;
  v_owner := coalesce(t.lead_employee_id, p_actor, t.created_by);
  if v_owner is null then return null; end if;
  insert into chat_channels(org_id, name, description, channel_type, created_by)
  values (t.org_id, left(t.name, 100), coalesce(t.description || ' · ', '') || 'team group', 'GROUP', v_owner) returning id into v_chan;
  update org_teams set chat_channel_id = v_chan where id = p_team;
  insert into chat_channel_members(channel_id, employee_id, member_role) values (v_chan, v_owner, 'OWNER') on conflict do nothing;
  insert into chat_channel_members(channel_id, employee_id, member_role)
    select v_chan, m.employee_id, case when m.member_role in ('LEAD','MANAGER') then 'MODERATOR' else 'MEMBER' end
      from org_team_members m join employees e on e.id = m.employee_id and e.status <> 'EXITED'
     where m.team_id = p_team on conflict do nothing;
  return v_chan;
end $$;
revoke all on function ensure_team_chat(uuid, uuid) from public, anon, authenticated;

-- Post into a team's chat as a person (the manager joins the group if they weren't in it).
create or replace function post_team_chat(p_team uuid, p_author uuid, p_body text, p_parent uuid default null) returns uuid
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_chan uuid; v_id uuid; v_org uuid;
begin
  if p_author is null or p_team is null then return null; end if;
  v_chan := ensure_team_chat(p_team, p_author);
  if v_chan is null then return null; end if;
  select org_id into v_org from chat_channels where id = v_chan;
  insert into chat_channel_members(channel_id, employee_id, member_role) values (v_chan, p_author, 'MEMBER') on conflict do nothing;
  if p_parent is not null and not exists (select 1 from chat_messages where id = p_parent and channel_id = v_chan) then p_parent := null; end if;
  perform set_config('app.chat_quiet', 'on', true);
  insert into chat_messages(org_id, channel_id, author_id, body, parent_message_id)
  values (v_org, v_chan, p_author, left(p_body, 10000), p_parent) returning id into v_id;
  perform set_config('app.chat_quiet', 'off', true);
  return v_id;
end $$;
revoke all on function post_team_chat(uuid, uuid, text, uuid) from public, anon, authenticated;

create or replace function fmt_when(p_at timestamptz, p_org uuid) returns text
language sql stable set search_path = public, pg_temp as $$
  select to_char(p_at at time zone org_tz(p_org), 'Dy DD Mon, HH12:MI AM')
$$;

-- ---------------------------------------------------------------------------
-- 4. Assign work to a team (day or week) → copies + notifications + team chat post
-- ---------------------------------------------------------------------------
create or replace function assign_team_work(p_team uuid, p_title text, p_description text, p_priority text,
                                            p_start date, p_due timestamptz, p_estimate numeric default null) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_me uuid := current_employee_id(); t org_teams; v_a uuid; m record; n int := 0; v_msg uuid;
        v_tz text; v_due_day date; v_names text; v_me_name text;
begin
  select * into t from org_teams where id = p_team and org_id = current_org_id();
  if t.id is null or not can_assign_team(p_team) then raise exception 'You can''t give work to that team.' using errcode = '42501'; end if;
  if length(trim(coalesce(p_title, ''))) < 2 then raise exception 'Give the task a title.' using errcode = 'P0001'; end if;
  if p_due is null then raise exception 'Pick a due date.' using errcode = 'P0001'; end if;
  v_tz := org_tz(t.org_id);
  v_due_day := (p_due at time zone v_tz)::date;
  if p_start is null then p_start := v_due_day; end if;
  if v_due_day < p_start then raise exception 'The due date is before the start date.' using errcode = 'P0001'; end if;
  if v_due_day - p_start > 31 then raise exception 'Keep team work to a month or less — split longer work.' using errcode = 'P0001'; end if;
  if p_start < (now() at time zone v_tz)::date - 7 then raise exception 'That start date is too far in the past.' using errcode = 'P0001'; end if;

  insert into task_assignments(org_id, team_id, title, description, priority, start_date, due_at, estimated_hours, created_by)
  values (t.org_id, p_team, trim(p_title), nullif(trim(p_description), ''), coalesce(p_priority, 'MEDIUM')::priority_level,
          p_start, p_due, p_estimate, v_me)
  returning id into v_a;

  perform set_config('app.team_work', 'on', true);
  for m in select tm.employee_id from org_team_members tm join employees e on e.id = tm.employee_id and e.status <> 'EXITED'
            where tm.team_id = p_team and tm.employee_id is distinct from v_me order by e.full_name loop
    insert into tasks(org_id, title, description, assignee_id, assigned_by, team_id, priority, deadline, estimated_hours,
                      status, task_date, work_start, assignment_id)
    values (t.org_id, trim(p_title), nullif(trim(p_description), ''), m.employee_id, v_me, p_team,
            coalesce(p_priority, 'MEDIUM')::priority_level, p_due, p_estimate, 'TODO', v_due_day,
            case when p_start < v_due_day then p_start end, v_a);
    n := n + 1;
  end loop;
  perform set_config('app.team_work', 'off', true);
  if n = 0 then raise exception 'That team has no other members yet — add people in Teams & groups first.' using errcode = 'P0001'; end if;

  select full_name into v_me_name from employees where id = v_me;
  select string_agg(e.full_name, ', ' order by e.full_name) into v_names
    from tasks k join employees e on e.id = k.assignee_id where k.assignment_id = v_a;
  v_msg := post_team_chat(p_team, v_me,
    '📌 ' || coalesce(v_me_name, 'Your manager') || ' assigned a task to ' || t.name
    || case when p_start < v_due_day then ' for ' || to_char(p_start, 'DD Mon') || ' – ' || to_char(v_due_day, 'DD Mon')
            else ' for ' || to_char(v_due_day, 'Dy DD Mon') end || E'\n\n'
    || '“' || trim(p_title) || '”'
    || coalesce(E'\n' || left(nullif(trim(p_description), ''), 1500), '') || E'\n\n'
    || '⏰ Due ' || fmt_when(p_due, t.org_id)
    || case when coalesce(p_priority, 'MEDIUM') in ('HIGH','URGENT') then ' · ' || initcap(p_priority) || ' priority' else '' end
    || coalesce(' · est. ' || p_estimate::text || ' h each', '') || E'\n'
    || '👥 ' || v_names || ' — you''ve all been notified.' || E'\n'
    || '👉 Acknowledge it on the panel (Tasks → Team work) and report progress in your daily update every day.');
  update task_assignments set chat_message_id = v_msg where id = v_a;
  perform log_audit('task.team_assigned', 'task_assignment', v_a::text, jsonb_build_object('team', p_team, 'people', n));
  return n;
end $$;
revoke all on function assign_team_work(uuid, text, text, text, date, timestamptz, numeric) from public, anon;
grant execute on function assign_team_work(uuid, text, text, text, date, timestamptz, numeric) to authenticated;

-- A member confirms they've seen the work.
create or replace function acknowledge_task(p_task uuid) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare k tasks; a task_assignments; v_name text; v_left int;
begin
  select * into k from tasks where id = p_task and org_id = current_org_id();
  if k.id is null or k.assignee_id is distinct from current_employee_id() then raise exception 'Not your task.' using errcode = '42501'; end if;
  if k.acknowledged_at is not null then return; end if;
  perform set_config('app.team_work', 'on', true);
  update tasks set acknowledged_at = now() where id = p_task;
  perform set_config('app.team_work', 'off', true);
  select full_name into v_name from employees where id = k.assignee_id;
  if k.assignment_id is not null then
    select * into a from task_assignments where id = k.assignment_id;
    perform post_team_chat(a.team_id, k.assignee_id, '👍 ' || v_name || ' acknowledged “' || k.title || '”', a.chat_message_id);
    select count(*) into v_left from tasks where assignment_id = a.id and acknowledged_at is null and status <> 'CANCELLED';
    if v_left = 0 and a.created_by is not null then
      perform notify(a.org_id, a.created_by, 'TASKS', 'Everyone acknowledged: ' || a.title,
                     'All team members have seen the task.', '/tasks/team', 'assignment-acked:' || a.id);
    end if;
  elsif k.assigned_by is not null and k.assigned_by <> k.assignee_id then
    perform notify(k.org_id, k.assigned_by, 'TASKS', v_name || ' acknowledged: ' || k.title, null, '/tasks?focus=' || k.id, 'task-acked:' || k.id);
  end if;
end $$;
revoke all on function acknowledge_task(uuid) from public, anon;
grant execute on function acknowledge_task(uuid) to authenticated;

-- Submissions, approvals and send-backs of team work show up in the team chat (as replies to the assignment).
create or replace function tasks_team_chat() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare a task_assignments; v_who text; v_by text; v_body text;
begin
  if new.assignment_id is null or new.status = old.status then return new; end if;
  select * into a from task_assignments where id = new.assignment_id;
  if a.id is null then return new; end if;
  select full_name into v_who from employees where id = new.assignee_id;
  if new.status = 'REVIEW' then
    v_body := '📤 ' || v_who || ' submitted “' || new.title || '” for approval'
              || coalesce(' · ' || new.actual_hours::text || ' h', '');
    perform post_team_chat(a.team_id, new.assignee_id, v_body, a.chat_message_id);
  elsif new.status = 'COMPLETED' and new.reviewed_by is not null then
    select full_name into v_by from employees where id = new.reviewed_by;
    perform post_team_chat(a.team_id, new.reviewed_by, '✅ ' || v_by || ' approved ' || v_who || '''s “' || new.title || '”'
              || coalesce(' · quality ' || round(new.quality_score)::text, ''), a.chat_message_id);
  elsif old.status = 'REVIEW' and new.status = 'IN_PROGRESS' and new.reviewed_by is not null then
    select full_name into v_by from employees where id = new.reviewed_by;
    perform post_team_chat(a.team_id, new.reviewed_by, '↩ ' || v_by || ' sent “' || new.title || '” back to ' || v_who
              || coalesce(' — ' || nullif(trim(new.review_note), ''), ''), a.chat_message_id);
  elsif new.status = 'BLOCKED' then
    perform post_team_chat(a.team_id, new.assignee_id, '⛔ ' || v_who || ' is blocked on “' || new.title || '”', a.chat_message_id);
  end if;
  return new;
end $$;
drop trigger if exists tasks_team_chat_trg on tasks;
create trigger tasks_team_chat_trg after update on tasks for each row execute function tasks_team_chat();

-- ---------------------------------------------------------------------------
-- 5. Daily update ↔ tasks
-- ---------------------------------------------------------------------------
alter table daily_updates add column if not exists chat_posted_at timestamptz;

create table if not exists daily_update_tasks (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references organizations(id) on delete cascade,
  update_id uuid not null references daily_updates(id) on delete cascade,
  task_id uuid not null references tasks(id) on delete cascade,
  employee_id uuid not null references employees(id) on delete cascade,
  outcome text not null check (outcome in ('WORKED','DONE','BLOCKED','NOT_STARTED')),
  note text check (note is null or length(note) <= 500),
  hours numeric(5,2) check (hours is null or hours between 0 and 24),
  created_at timestamptz not null default now(),
  unique (update_id, task_id)
);
create index if not exists daily_update_tasks_task_idx on daily_update_tasks(task_id);
alter table daily_update_tasks enable row level security;
drop policy if exists dut_read on daily_update_tasks;
create policy dut_read on daily_update_tasks for select to authenticated using (
  org_id = (select current_org_id()) and (
    employee_id = (select current_employee_id())
    or exists (select 1 from daily_updates d where d.id = daily_update_tasks.update_id)
    or exists (select 1 from tasks k where k.id = daily_update_tasks.task_id and k.assigned_by = (select current_employee_id()))));
revoke all on daily_update_tasks from anon;
grant select on daily_update_tasks to authenticated;

-- The open tasks a person must report on in their update for a day:
-- that day's tasks, anything still open from the last 30 days, and team / week work running that day.
create or replace function my_update_tasks(p_day date)
returns table(id uuid, title text, status task_status, priority priority_level, deadline timestamptz, task_date date,
              work_start date, assignment_id uuid, team_name text, assigned_by_name text, acknowledged_at timestamptz,
              actual_hours numeric, estimated_hours numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  select k.id, k.title, k.status, k.priority, k.deadline, k.task_date, k.work_start, k.assignment_id, ot.name,
         ab.full_name, k.acknowledged_at, k.actual_hours, k.estimated_hours
    from tasks k
    left join org_teams ot on ot.id = k.team_id
    left join employees ab on ab.id = k.assigned_by
   where k.org_id = current_org_id() and k.assignee_id = current_employee_id()
     and k.status in ('TODO','BACKLOG','IN_PROGRESS','BLOCKED')
     and ((k.task_date between p_day - 30 and p_day) or (k.work_start is not null and k.work_start <= p_day and k.task_date >= p_day))
   order by k.deadline nulls last, k.title
$$;
revoke all on function my_update_tasks(date) from public, anon;
grant execute on function my_update_tasks(date) to authenticated;

-- After the update row is saved: record a status for each task, move the tasks, post in the team chat(s).
-- p_items = [{"task_id": "...", "outcome": "WORKED|DONE|BLOCKED|NOT_STARTED", "note": "...", "hours": 2.5}, ...]
create or replace function daily_update_publish(p_update uuid, p_items jsonb) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare u daily_updates; me uuid := current_employee_id(); it jsonb; k tasks; v_out text; v_hours numeric; v_note text;
        v_missing text; n int := 0; v_lines text := ''; v_name text; v_body text; r record; v_first boolean;
begin
  select * into u from daily_updates where id = p_update and org_id = current_org_id();
  if u.id is null or u.employee_id is distinct from me then raise exception 'Not your update.' using errcode = '42501'; end if;
  if jsonb_typeof(coalesce(p_items, '[]'::jsonb)) <> 'array' then raise exception 'Bad task list.' using errcode = 'P0001'; end if;

  if (task_policy_of(u.org_id)).require_task_status then
    select string_agg('“' || t.title || '”', ', ') into v_missing
      from my_update_tasks(u.work_date) t
     where not exists (select 1 from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x where x->>'task_id' = t.id::text and x ? 'outcome')
       and not exists (select 1 from daily_update_tasks d where d.update_id = u.id and d.task_id = t.id);
    if v_missing is not null then
      raise exception 'Give a status for every task in your update: %', left(v_missing, 400) using errcode = 'P0001';
    end if;
  end if;

  v_first := u.chat_posted_at is null;
  for it in select * from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) loop
    v_out := upper(coalesce(it->>'outcome', ''));
    if v_out not in ('WORKED','DONE','BLOCKED','NOT_STARTED') then continue; end if;
    select * into k from tasks where id = (it->>'task_id')::uuid and org_id = u.org_id and assignee_id = me;
    if k.id is null then continue; end if;
    v_hours := case when coalesce(it->>'hours', '') ~ '^\d+(\.\d+)?$' then least((it->>'hours')::numeric, 24) end;
    v_note := nullif(left(trim(coalesce(it->>'note', '')), 500), '');
    insert into daily_update_tasks(org_id, update_id, task_id, employee_id, outcome, note, hours)
    values (u.org_id, u.id, k.id, me, v_out, v_note, v_hours)
    on conflict (update_id, task_id) do update set outcome = excluded.outcome, note = excluded.note, hours = excluded.hours;
    n := n + 1;
    if k.status in ('COMPLETED','CANCELLED') then continue; end if;
    if v_out = 'DONE' and k.status <> 'REVIEW' then
      if k.status in ('TODO','BACKLOG','BLOCKED') then update tasks set status = 'IN_PROGRESS' where id = k.id; end if;
      update tasks set status = 'REVIEW', actual_hours = coalesce(actual_hours, 0) + coalesce(v_hours, 0) where id = k.id;
    elsif v_out = 'WORKED' then
      update tasks set status = 'IN_PROGRESS',
                       actual_hours = case when v_hours is null then actual_hours else coalesce(actual_hours, 0) + v_hours end
       where id = k.id and status <> 'REVIEW';
    elsif v_out = 'BLOCKED' and k.status <> 'BLOCKED' then
      update tasks set status = 'BLOCKED' where id = k.id;
    end if;
  end loop;

  -- Team chat: one post per team the person is in.
  select full_name into v_name from employees where id = me;
  select string_agg(
           '• ' || t.title || ' — ' ||
           case d.outcome when 'DONE' then 'finished ✅ (sent for approval)' when 'WORKED' then 'worked on it'
                          when 'BLOCKED' then 'blocked ⛔' else 'not started' end
           || coalesce(' · ' || d.hours::text || ' h', '') || coalesce(' — ' || d.note, ''), E'\n' order by t.title)
    into v_lines
    from daily_update_tasks d join tasks t on t.id = d.task_id where d.update_id = u.id;
  v_body := '📝 Daily update — ' || v_name || ' · ' || to_char(u.work_date, 'Dy DD Mon')
            || case when v_first then '' else ' (updated)' end || E'\n'
            || '✅ Done: ' || left(u.completed, 700)
            || coalesce(E'\n🔄 In progress: ' || left(nullif(trim(u.in_progress), ''), 500), '')
            || coalesce(E'\n⛔ Blockers: ' || left(nullif(trim(u.blockers), ''), 400), '')
            || coalesce(E'\n➡️ Tomorrow: ' || left(nullif(trim(u.tomorrow), ''), 400), '')
            || coalesce(E'\n\nTasks:\n' || v_lines, '')
            || case when u.minutes_spent is not null
                    then E'\n⏱ ' || (u.minutes_spent / 60) || 'h ' || lpad((u.minutes_spent % 60)::text, 2, '0') || 'm' else '' end;
  for r in select tm.team_id from org_team_members tm join org_teams ot on ot.id = tm.team_id and ot.is_active
            where tm.employee_id = me loop
    perform post_team_chat(r.team_id, me, v_body, null);
  end loop;
  update daily_updates set chat_posted_at = now() where id = u.id;
  return n;
end $$;
revoke all on function daily_update_publish(uuid, jsonb) from public, anon;
grant execute on function daily_update_publish(uuid, jsonb) to authenticated;

-- ---------------------------------------------------------------------------
-- 6. No clock-out without today's daily update (live punches only; offline syncs and corrections pass)
-- ---------------------------------------------------------------------------
create or replace function attendance_require_update() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if new.event_type = 'CLOCK_OUT' and auth.uid() is not null and new.source in ('WEB','MOBILE')
     and new.employee_id = current_employee_id()
     and new.occurred_at > now() - interval '10 minutes'
     and (task_policy_of(new.org_id)).require_update_to_clock_out
     and not exists (select 1 from daily_updates d where d.employee_id = new.employee_id
                       and d.work_date = (new.occurred_at at time zone org_tz(new.org_id))::date) then
    raise exception 'Submit today''s daily update before you clock out — that''s how your work is counted.' using errcode = 'P0001';
  end if;
  return new;
end $$;
drop trigger if exists attendance_require_update_trg on attendance_events;
create trigger attendance_require_update_trg before insert on attendance_events for each row execute function attendance_require_update();

-- ---------------------------------------------------------------------------
-- 7. Task board: week / team work counts on every day it runs
-- ---------------------------------------------------------------------------
drop function if exists task_board(date, uuid);
create or replace function task_board(p_day date, p_team uuid default null)
returns table(employee_id uuid, full_name text, designation text, manager_name text,
              total int, done int, awaiting int, in_progress int, todo int, blocked int, overdue int, carried int,
              est_hours numeric, actual_hours numeric, logged_minutes int,
              first_started_at timestamptz, last_submitted_at timestamptz,
              last_approved_at timestamptz, last_approved_by text,
              on_leave boolean, clocked_in boolean, update_done boolean, state text,
              unacknowledged int, update_minutes int)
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
     where tk.org_id = (select org from me) and tk.status <> 'CANCELLED'
       and (tk.task_date = p_day or (tk.work_start is not null and tk.work_start <= p_day and tk.task_date >= p_day))
  ), agg as (
    select t.assignee_id,
           count(*)::int as total,
           count(*) filter (where status = 'COMPLETED')::int as done,
           count(*) filter (where status = 'REVIEW')::int as awaiting,
           count(*) filter (where status = 'IN_PROGRESS')::int as in_progress,
           count(*) filter (where status in ('TODO','BACKLOG'))::int as todo,
           count(*) filter (where status = 'BLOCKED')::int as blocked,
           count(*) filter (where status not in ('COMPLETED','REVIEW') and deadline < now())::int as overdue,
           count(*) filter (where assignment_id is not null and acknowledged_at is null and status not in ('COMPLETED','REVIEW'))::int as unack,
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
         lv.on_leave, ci.clocked_in, du.update_minutes is not null or du.has_update,
         case
           when lv.on_leave and coalesce(a.total, 0) = 0 then 'ON_LEAVE'
           when coalesce(a.total, 0) = 0 then 'NO_TASKS'
           when a.done = a.total then 'DONE'
           when a.done + a.awaiting = a.total then 'AWAITING'
           when a.overdue > 0 or (p_day < (now() at time zone (select tz from me))::date and a.done + a.awaiting < a.total
                                  and exists (select 1 from t where t.assignee_id = p.id and t.task_date <= p_day
                                                and t.status not in ('COMPLETED','REVIEW'))) then 'BEHIND'
           when a.blocked > 0 then 'BLOCKED'
           when a.in_progress + a.done + a.awaiting > 0 then 'IN_PROGRESS'
           else 'NOT_STARTED'
         end,
         coalesce(a.unack, 0), du.update_minutes
    from ppl p
    left join agg a on a.assignee_id = p.id
    left join carry c on c.assignee_id = p.id
    left join mins mi on mi.employee_id = p.id
    cross join lateral (select exists (select 1 from leave_requests lr where lr.employee_id = p.id and lr.status = 'APPROVED'
                                         and p_day between lr.start_date and lr.end_date) as on_leave) lv
    cross join lateral (select exists (select 1 from attendance_events ae where ae.employee_id = p.id and ae.event_type = 'CLOCK_IN'
                                         and ae.occurred_at >= (p_day::timestamp at time zone (select tz from me))
                                         and ae.occurred_at < ((p_day + 1)::timestamp at time zone (select tz from me))) as clocked_in) ci
    cross join lateral (select bool_or(true) as has_update, max(d.minutes_spent) as update_minutes
                          from daily_updates d where d.employee_id = p.id and d.work_date = p_day) du
   order by p.full_name
$$;
revoke all on function task_board(date, uuid) from public, anon;
grant execute on function task_board(date, uuid) to authenticated;

-- Evening close also chases missing daily updates (people who clocked in but wrote nothing).
create or replace function task_day_close(p_org uuid, p_day date) returns int
language plpgsql security definer set search_path = public, pg_temp as $$
declare r record; n int := 0; v_people int; v_done int; v_await int; v_pending text[]; v_noupd text[];
begin
  create temp table if not exists _task_day (assignee_id uuid, full_name text, manager_id uuid, total int, open_n int, await_n int)
    on commit drop;
  truncate _task_day;
  insert into _task_day
  select t.assignee_id, e.full_name, e.manager_id, count(*)::int,
         count(*) filter (where t.status not in ('COMPLETED','REVIEW'))::int,
         count(*) filter (where t.status = 'REVIEW')::int
    from tasks t join employees e on e.id = t.assignee_id and e.status <> 'EXITED'
   where t.org_id = p_org and t.status <> 'CANCELLED'
     and (t.task_date = p_day or (t.work_start is not null and t.work_start <= p_day and t.task_date >= p_day))
   group by t.assignee_id, e.full_name, e.manager_id;

  create temp table if not exists _no_update (employee_id uuid, full_name text, manager_id uuid) on commit drop;
  truncate _no_update;
  insert into _no_update
  select distinct e.id, e.full_name, e.manager_id
    from attendance_events ae join employees e on e.id = ae.employee_id and e.status <> 'EXITED'
   where ae.org_id = p_org and ae.event_type = 'CLOCK_IN'
     and ae.occurred_at >= (p_day::timestamp at time zone org_tz(p_org))
     and ae.occurred_at < ((p_day + 1)::timestamp at time zone org_tz(p_org))
     and not exists (select 1 from daily_updates d where d.employee_id = e.id and d.work_date = p_day);

  for r in select * from _task_day where open_n > 0 loop
    perform notify(p_org, r.assignee_id, 'TASKS', r.open_n || ' of ' || r.total || ' tasks still open today',
                   'Report on each one in your daily update, or submit it for approval.',
                   '/daily-updates?date=' || p_day, 'task-nudge:' || p_day);
    n := n + 1;
  end loop;
  for r in select * from _no_update loop
    perform notify(p_org, r.employee_id, 'TASKS', 'Your daily update for today is missing',
                   'Clocking in isn''t enough — write what you did on each task before you sign off.',
                   '/daily-updates?date=' || p_day, 'update-missing:' || p_day);
  end loop;

  for r in select mgr, string_agg(line, E'\n' order by line) lines, count(*)::int c from (
             select manager_id mgr, '• ' || full_name || ' — ' || open_n || ' task' || case when open_n = 1 then '' else 's' end || ' open' line
               from _task_day where open_n > 0 and manager_id is not null
             union all
             select manager_id, '• ' || full_name || ' — no daily update' from _no_update where manager_id is not null) x
            group by mgr loop
    perform notify(p_org, r.mgr, 'TASKS',
                   r.c || case when r.c = 1 then ' thing needs' else ' things need' end || ' your attention from today',
                   left(r.lines, 900), '/tasks/board?date=' || p_day || '&filter=pending', 'task-team-nudge:' || p_day);
  end loop;

  select count(*), count(*) filter (where open_n = 0 and await_n = 0), coalesce(sum(await_n), 0),
         (array_agg(full_name order by full_name) filter (where open_n > 0))[1:15]
    into v_people, v_done, v_await, v_pending from _task_day;
  select (array_agg(full_name order by full_name))[1:15] into v_noupd from _no_update;
  if v_people > 0 or v_noupd is not null then
    perform emit_org_event(p_org, 'task.daily_summary', jsonb_build_object('date', p_day, 'people', coalesce(v_people, 0),
      'all_done', coalesce(v_done, 0), 'awaiting', v_await, 'pending', coalesce(to_jsonb(v_pending), '[]'::jsonb),
      'no_update', coalesce(to_jsonb(v_noupd), '[]'::jsonb), 'link', '/tasks/board?date=' || p_day), 'task.daily_summary:' || p_day);
  end if;
  return n;
end $$;
revoke all on function task_day_close(uuid, date) from public, anon, authenticated;
grant execute on function task_day_close(uuid, date) to service_role;

select audit_attach_all();
