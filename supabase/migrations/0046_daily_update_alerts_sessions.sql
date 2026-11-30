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
