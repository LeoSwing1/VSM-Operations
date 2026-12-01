-- =============================================================================
-- VSM Growth Operations — 0051 Team today: nudges
-- From the "Team today" roster a manager / TL / HR / admin can nudge someone who is late, hasn't clocked in,
-- forgot to clock out or hasn't written their daily update. The person gets a notification (in-app, plus push /
-- WhatsApp per their settings). Only for people the caller manages; once per kind per person per day.
-- =============================================================================
create or replace function nudge_teammate(p_employee uuid, p_kind text) returns boolean
language plpgsql security definer set search_path = public, pg_temp as $$
declare me uuid := current_employee_id(); e employees; v_me text; v_day date; v_title text; v_body text; v_link text;
begin
  select * into e from employees where id = p_employee and org_id = current_org_id() and status <> 'EXITED';
  if e.id is null or me is null or e.id = me then raise exception 'Unknown person.' using errcode = '42501'; end if;
  if not (has_perm('attendance.view_all') or has_perm('people.view_all') or is_in_my_team(e.id)) then
    raise exception 'You can only nudge people in your team.' using errcode = '42501';
  end if;
  select full_name into v_me from employees where id = me;
  v_day := (now() at time zone org_tz(e.org_id))::date;
  case p_kind
    when 'CLOCK_IN' then v_title := 'Please clock in'; v_body := v_me || ' noticed you haven''t clocked in yet today.'; v_link := '/attendance';
    when 'CLOCK_OUT' then v_title := 'Did you forget to clock out?'; v_body := v_me || ' asked you to clock out (or fix it with a correction).'; v_link := '/attendance';
    when 'DAILY_UPDATE' then v_title := 'Please send your daily update'; v_body := v_me || ' is waiting for today''s update on your tasks.'; v_link := '/daily-updates';
    when 'LATE' then v_title := 'You were late today'; v_body := v_me || ' noticed a late clock-in — please be on time tomorrow, or apply for a correction if it''s wrong.'; v_link := '/attendance';
    else raise exception 'Unknown nudge.' using errcode = 'P0001';
  end case;
  if exists (select 1 from notifications where recipient_id = e.id and dedupe_key = 'nudge:' || p_kind || ':' || v_day) then
    return false;   -- already nudged for this today
  end if;
  perform notify(e.org_id, e.id, 'ATTENDANCE', v_title, v_body, v_link, 'nudge:' || p_kind || ':' || v_day);
  perform log_audit('attendance.nudged', 'employee', e.id::text, jsonb_build_object('kind', p_kind));
  return true;
end $$;
revoke all on function nudge_teammate(uuid, text) from public, anon;
grant execute on function nudge_teammate(uuid, text) to authenticated;
