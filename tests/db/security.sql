-- =============================================================================
-- Security suite — runs against real Postgres with RLS enforced as `authenticated`.
-- Every check raises on failure; the script stops at the first failing check.
-- =============================================================================
\set S  '11111111-0000-0000-0000-000000000001'
\set H  '11111111-0000-0000-0000-000000000002'
\set M  '11111111-0000-0000-0000-000000000003'
\set O  '11111111-0000-0000-0000-000000000004'
\set A  '11111111-0000-0000-0000-000000000005'
\set B  '11111111-0000-0000-0000-000000000006'
\set X  '11111111-0000-0000-0000-000000000007'

create or replace function t_ok(cond boolean, label text) returns void language plpgsql as $$
begin
  if cond is distinct from true then raise exception 'FAIL: %', label; end if;
  raise notice 'PASS: %', label;
end $$;
create or replace function t_denied(stmt text, label text) returns void language plpgsql as $$
declare n int;
begin
  begin
    execute stmt; get diagnostics n = row_count;
  exception when others then
    raise notice 'PASS: % (blocked: %)', label, sqlerrm; return;
  end;
  -- RLS hides rows from UPDATE/DELETE instead of raising: 0 rows changed is also "blocked".
  if n = 0 and stmt ~* '^\s*(update|delete)' then raise notice 'PASS: % (blocked: 0 rows)', label; return; end if;
  raise exception 'FAIL: % — statement was allowed (% rows)', label, n;
end $$;
create or replace function t_rows(stmt text, expected int, label text) returns void language plpgsql as $$
declare n int;
begin
  execute stmt; get diagnostics n = row_count;
  if n <> expected then raise exception 'FAIL: % (affected %, expected %)', label, n, expected; end if;
  raise notice 'PASS: %', label;
end $$;
-- Passes when the query sees nothing OR is refused outright (projects without default table grants refuse anon).
create or replace function t_none(stmt text, label text) returns void language plpgsql as $$
declare n bigint;
begin
  begin execute stmt into n;
  exception when insufficient_privilege then raise notice 'PASS: % (refused)', label; return; end;
  if n <> 0 then raise exception 'FAIL: % (saw % rows)', label, n; end if;
  raise notice 'PASS: %', label;
end $$;
grant execute on function t_ok(boolean,text), t_denied(text,text), t_rows(text,int,text), t_none(text,text) to authenticated, anon;

-- ---------------------------------------------------------------------------
-- Fixtures (as postgres superuser; guards treat auth.uid() = null as system)
-- ---------------------------------------------------------------------------
insert into auth.users(id, email) values
 (:'S','founder@vsm.test'),(:'H','hr@vsm.test'),(:'M','mgr.dev@vsm.test'),(:'O','lead.sales@vsm.test'),
 (:'A','a@vsm.test'),(:'B','b@vsm.test'),(:'X','x@other.test');

select bootstrap_organization('VSM Growth','vsm-growth', :'S', 'Founder', 'founder@vsm.test') as org \gset
insert into departments(org_id, name) values (:'org','Development'), (:'org','Sales') on conflict (org_id, name) do nothing; -- 0024 seeds the VSM departments
select id as dev from departments where name='Development' \gset
select id as sales from departments where name='Sales' \gset

insert into employees(org_id,user_id,employee_code,full_name,official_email,role,department_id) values
 (:'org',:'H','VSM-0002','Hema HR','hr@vsm.test','HR_MANAGER',null),
 (:'org',:'M','VSM-0003','Manoj Manager','mgr.dev@vsm.test','TEAM_LEAD',:'dev'),
 (:'org',:'O','VSM-0004','Omkar Other','lead.sales@vsm.test','TEAM_LEAD',:'sales');
select id as e_s from employees where user_id=:'S' \gset
select id as e_h from employees where user_id=:'H' \gset
select id as e_m from employees where user_id=:'M' \gset
select id as e_o from employees where user_id=:'O' \gset
insert into employees(org_id,user_id,employee_code,full_name,official_email,role,department_id,manager_id) values
 (:'org',:'A','VSM-0005','Aman A','a@vsm.test','EMPLOYEE',:'dev',:'e_m'),
 (:'org',:'B','VSM-0006','Bhavna B','b@vsm.test','EMPLOYEE',:'sales',:'e_o');
select id as e_a from employees where user_id=:'A' \gset
select id as e_b from employees where user_id=:'B' \gset
update employees set status='PROBATION' where id in (:'e_a',:'e_b');

-- Second, unrelated organization
insert into organizations(name, slug) values ('Other Co','other-co') returning id as org2 \gset
insert into employees(org_id,user_id,employee_code,full_name,official_email,role)
  values (:'org2',:'X','OC-1','Xavier','x@other.test','SUPER_ADMIN');
select id as e_x from employees where user_id=:'X' \gset
-- 0048 rules (clock-out needs a daily update) are switched off for the older suites and tested on their own below.
update task_policy set require_update_to_clock_out = false, require_task_status = false;

insert into salary_structures(org_id,employee_id,effective_from,base_monthly,target_incentive) values
 (:'org',:'e_a','2026-01-01',30000,5000),(:'org',:'e_b','2026-01-01',42000,6000),(:'org',:'e_h','2026-01-01',55000,0);

insert into performance_policies(org_id,name,weights) values (:'org','Default',
 '{"task_completion":20,"task_quality":25,"on_time_delivery":15,"productivity":15,"attendance":10,"daily_updates":5,"manager_review":10}')
 returning id as pol \gset
insert into performance_snapshots(org_id,employee_id,policy_id,period_start,period_end,metrics,components,computed_score,final_score,coverage)
 values (:'org',:'e_b',:'pol','2026-10-01','2026-10-31','{}','{}',71,71,90) returning id as snap_b \gset
insert into manager_reviews(org_id,employee_id,reviewer_id,period_start,period_end,rating,shared_comments)
 values (:'org',:'e_b',:'e_o','2026-10-01','2026-10-31',72,'Good pipeline discipline') returning id as rev_b \gset
insert into manager_review_notes(review_id, org_id, private_notes) values (:'rev_b', :'org', 'CONFIDENTIAL: discuss PIP risk');

insert into leads(org_id,name,email,source) values (:'org','Website Lead','lead@example.com','WEBSITE');

-- HR completion fixtures: private docs, probation and exit clearance.
insert into employee_documents(id,org_id,employee_id,category,title,storage_path,original_name,mime_type,size_bytes,uploaded_by) values
 ('99999999-0000-0000-0000-000000000001',:'org',:'e_a','IDENTITY','A identity',''||:'org'||'/'||:'e_a'||'/doc-a-pan.pdf','pan.pdf','application/pdf',1200,:'e_h'),
 ('99999999-0000-0000-0000-000000000002',:'org',:'e_b','IDENTITY','B identity',''||:'org'||'/'||:'e_b'||'/doc-b-pan.pdf','pan.pdf','application/pdf',1300,:'e_h');
insert into storage.objects(bucket_id,name) values
 ('employee-private', :'org'||'/'||:'e_a'||'/doc-a-pan.pdf'),
 ('employee-private', :'org'||'/'||:'e_b'||'/doc-b-pan.pdf');
insert into probation_reviews(id,org_id,employee_id,reviewer_id,due_date,comments) values
 ('99999999-0000-0000-0000-000000000011',:'org',:'e_a',:'e_h','2026-12-01','A probation review'),
 ('99999999-0000-0000-0000-000000000012',:'org',:'e_b',:'e_h','2026-12-01','B probation review');
insert into exit_clearance_items(id,org_id,employee_id,category,title) values
 ('99999999-0000-0000-0000-000000000021',:'org',:'e_a','IT','Return laptop'),
 ('99999999-0000-0000-0000-000000000022',:'org',:'e_b','FINANCE','Clear advance');
insert into employee_letters(id,org_id,employee_id,letter_type,reference_no,issued_on,snapshot,issued_by) values
 ('99999999-0000-0000-0000-000000000031',:'org',:'e_a','APPOINTMENT','VSM/APPOINTMENT/2026/TESTA','2026-11-21','{"employee_name":"Aman A"}',:'e_h'),
 ('99999999-0000-0000-0000-000000000032',:'org',:'e_b','APPOINTMENT','VSM/APPOINTMENT/2026/TESTB','2026-11-21','{"employee_name":"Bhavna B"}',:'e_h');

-- Operations and communication fixtures.
insert into projects(id,org_id,name,manager_id,status) values
 ('88888888-0000-0000-0000-000000000001',:'org','Project Alpha',:'e_m','ACTIVE');
insert into project_members(project_id,employee_id) values ('88888888-0000-0000-0000-000000000001',:'e_m'),('88888888-0000-0000-0000-000000000001',:'e_a');
insert into project_milestones(id,org_id,project_id,title,created_by) values
 ('88888888-0000-0000-0000-000000000011',:'org','88888888-0000-0000-0000-000000000001','Alpha launch',:'e_m');
insert into chat_channels(id,org_id,name,channel_type,created_by) values
 ('88888888-0000-0000-0000-000000000021',:'org','Company chat','PUBLIC',:'e_m'),
 ('88888888-0000-0000-0000-000000000022',:'org','Private sales','GROUP',:'e_m'),
 ('88888888-0000-0000-0000-000000000023',:'org','Private no report','GROUP',:'e_m');
insert into chat_channel_members(channel_id,employee_id,member_role) values
 ('88888888-0000-0000-0000-000000000021',:'e_m','OWNER'),
 ('88888888-0000-0000-0000-000000000022',:'e_m','OWNER'),
 ('88888888-0000-0000-0000-000000000022',:'e_b','MEMBER'),
 ('88888888-0000-0000-0000-000000000023',:'e_m','OWNER');
insert into chat_messages(id,org_id,channel_id,author_id,body) values
 ('88888888-0000-0000-0000-000000000031',:'org','88888888-0000-0000-0000-000000000021',:'e_m','Welcome to VSM chat'),
 ('88888888-0000-0000-0000-000000000032',:'org','88888888-0000-0000-0000-000000000022',:'e_b','Private sales message'),
 ('88888888-0000-0000-0000-000000000033',:'org','88888888-0000-0000-0000-000000000023',:'e_m','Unreported private message');
insert into company_announcements(id,org_id,title,body,audience,pinned,created_by) values
 ('88888888-0000-0000-0000-000000000041',:'org','Company update','Welcome to the operations portal','ALL',true,:'e_s');

-- ===========================================================================
-- 1. Logged-out access
-- ===========================================================================
select set_config('request.jwt.claim.sub', '', false);
set role anon;
select t_none('select count(*) from employees', 'anon sees no employees');
select t_none('select count(*) from salary_structures', 'anon sees no salaries');
select t_none('select count(*) from leads', 'anon sees no leads');
select t_denied($$select record_attendance('CLOCK_IN')$$, 'anon cannot punch attendance');
select t_denied($$select ingest_enquiry('vsm-growth','{"name":"spam"}'::jsonb)$$, 'anon cannot call service-only enquiry intake');
reset role;

-- ===========================================================================
-- 2. Employee A — self-service isolation
-- ===========================================================================
select set_config('request.jwt.claim.sub', :'A', false);
set role authenticated;
select t_ok((select count(*) from salary_structures where employee_id = :'e_a') = 1, 'A sees own salary structure');
select t_ok((select count(*) from salary_structures where employee_id <> :'e_a') = 0, 'A cannot see anyone else''s salary');
select t_ok((select count(*) from employees) = 1, 'A sees only own full employee record');
select t_ok((select count(*) from employee_directory) = 6, 'A sees the safe org directory');
select t_ok((select count(*) from performance_snapshots) = 0, 'A cannot see B''s performance snapshot');
select t_ok((select count(*) from manager_reviews) = 0, 'A cannot see B''s manager review');
select t_ok((select count(*) from leads) = 0, 'A (no CRM perm) sees no leads');
select t_ok((select count(*) from employee_documents) = 1, 'A sees only own employee document metadata');
select t_ok((select count(*) from probation_reviews) = 1, 'A sees only own probation reviews');
select t_ok((select count(*) from exit_clearance_items) = 1, 'A sees only own exit clearance');
select t_ok((select count(*) from employee_letters) = 1, 'A sees only own issued letters');
select t_ok((select count(*) from storage.objects where bucket_id='employee-private') = 1, 'A can access only own private storage object');
select t_denied(format($$insert into employee_documents(org_id,employee_id,category,title,storage_path,original_name,mime_type,size_bytes,uploaded_by) values (%L,%L,'IDENTITY','forged','%s','fake.pdf','application/pdf',100,%L)$$, :'org', :'e_a', :'org'||'/'||:'e_a'||'/forged.pdf', :'e_a'), 'A cannot upload employee documents');
select t_denied(format($$update probation_reviews set status='APPROVED', recommendation='CONFIRM', approved_at=now() where employee_id=%L$$, :'e_a'), 'employee cannot forge probation approval');
select t_denied(format($$update employee_letters set status='REVOKED', revoked_at=now() where employee_id=%L$$, :'e_a'), 'employee cannot revoke employment letters');
select t_ok((select count(*) from audit_events) = 0, 'A cannot read audit log');
select t_ok((select count(*) from payroll_runs) = 0, 'A cannot list payroll runs');
select t_ok((select count(*) from projects where id='88888888-0000-0000-0000-000000000001') = 1, 'A sees a project they are a member of');
select t_ok((select count(*) from project_milestones where project_id='88888888-0000-0000-0000-000000000001') = 1, 'A sees project milestones');
select t_ok((select count(*) from chat_channels where id='88888888-0000-0000-0000-000000000021') = 1, 'A can discover public company channels');
select t_ok((select count(*) from chat_channels where id='88888888-0000-0000-0000-000000000022') = 0, 'A cannot discover a private group');
select t_ok((select count(*) from chat_messages where channel_id='88888888-0000-0000-0000-000000000021') = 0, 'A cannot read public channel messages before joining');
insert into chat_channel_members(channel_id,employee_id) values ('88888888-0000-0000-0000-000000000021',:'e_a');
select t_ok((select count(*) from chat_messages where channel_id='88888888-0000-0000-0000-000000000021') = 1, 'A reads public channel messages after joining');
select t_ok((select count(*) from chat_messages where channel_id='88888888-0000-0000-0000-000000000022') = 0, 'A cannot read private group messages');
select t_rows(format($q$insert into chat_messages(org_id,channel_id,author_id,body) values (%L,%L,%L,'Hello team')$q$,:'org','88888888-0000-0000-0000-000000000021',:'e_a'),1,'A can send a message in a joined channel');
select t_rows(format($q$insert into chat_message_reports(org_id,channel_id,message_id,reporter_id,reason,details) values (%L,%L,%L,%L,'SPAM','Test report')$q$,:'org','88888888-0000-0000-0000-000000000021','88888888-0000-0000-0000-000000000031',:'e_a'),1,'A can report another member message in a joined channel');
select t_ok((select count(*)=1 from chat_message_reports where reporter_id=:'e_a'),'A can view own message report');
select t_ok(is_sensitive_permission('communication.moderate') and is_sensitive_permission('communication.channel_manage'),'moderation and channel administration are protected grants');
select t_rows(format($q$insert into storage.objects(bucket_id,name) values ('chat-files',%L)$q$,:'org'||'/88888888-0000-0000-0000-000000000021/'||:'e_a'||'/a-note.txt'),1,'A can upload a private chat attachment to a joined channel');
select t_ok((select count(*) from storage.objects where bucket_id='chat-files')=1,'A can see own chat attachment object');
select t_ok((select count(*) from company_announcements where id='88888888-0000-0000-0000-000000000041')=1,'A can read company-wide announcement');
select t_denied(format($$insert into chat_channel_members(channel_id,employee_id) values (%L,%L)$$,'88888888-0000-0000-0000-000000000022',:'e_a'),'A cannot self-join a private group');
select t_denied(format($$insert into chat_channel_members(channel_id,employee_id) values (%L,%L)$$,'88888888-0000-0000-0000-000000000021',:'e_b'),'A cannot add another employee through direct membership writes');
select t_denied(format($$update chat_channel_members set member_role='OWNER' where channel_id=%L and employee_id=%L$$,'88888888-0000-0000-0000-000000000021',:'e_a'),'A cannot promote themself by changing a membership row');
select t_rows(format($q$insert into project_time_entries(org_id,project_id,employee_id,work_date,hours,notes) values (%L,%L,%L,current_date,2,'Build project module')$q$,:'org','88888888-0000-0000-0000-000000000001',:'e_a'),1,'A submits project time');
select id as time_a from project_time_entries where employee_id=:'e_a' and project_id='88888888-0000-0000-0000-000000000001' \gset
select t_denied(format($$update project_time_entries set status='APPROVED', decided_by=%L, decided_at=now() where id=%L$$, :'e_a', :'time_a'), 'employee cannot self-approve project time');
select t_rows(format($q$insert into project_updates(org_id,project_id,author_id,body) values (%L,%L,%L,'Delivery update')$q$,:'org','88888888-0000-0000-0000-000000000001',:'e_a'),1,'A posts project update');
select t_denied(format($$insert into attendance_events(org_id,employee_id,event_type,occurred_at) values (%L,%L,'CLOCK_IN',now())$$, :'org', :'e_a'),
  'A cannot write attendance events directly');
select t_denied(format($$insert into salary_structures(org_id,employee_id,effective_from,base_monthly) values (%L,%L,'2027-01-01',999999)$$, :'org', :'e_a'),
  'A cannot give themself a salary');
select t_rows(format($q$update employees set role='ADMIN' where id = %L$q$, :'e_a'), 0, 'A cannot change own role (update matches nothing)');
select t_rows(format($q$update salary_structures set base_monthly = 1 where employee_id = %L$q$, :'e_b'), 0, 'A cannot modify B''s salary');
select t_denied(format($$insert into employees(org_id,employee_code,full_name,official_email) values (%L,'H4X','Ghost','ghost@x.test')$$, :'org'),
  'A cannot create a hidden employee/admin');

reset role;
insert into projects(org_id, name, manager_id) values (:'org', 'VSM Website', :'e_m') returning id as proj \gset
insert into project_members(project_id, employee_id) values (:'proj', :'e_a');
insert into projects(org_id, name, manager_id) values (:'org', 'Sales Deck', :'e_o');
set role authenticated;
select t_ok((select count(*) from projects where name='Sales Deck') = 0 and (select count(*) from projects where name='VSM Website') = 1, 'A sees only projects they belong to (no policy recursion)');
select t_ok((select count(*) from project_members) >= 1, 'A reads membership of visible org projects');

-- Attendance state machine
select t_ok((select (record_attendance('CLOCK_IN')).event_type = 'CLOCK_IN'), 'A clocks in');
select t_denied($$select record_attendance('CLOCK_IN')$$, 'duplicate clock-in is rejected');
reset role;
update attendance_events set created_at = now() - interval '1 minute' where employee_id = :'e_a';  -- skip 30s throttle
set role authenticated;
select t_denied($$select record_attendance('BREAK_END')$$, 'cannot end a break that never started');
select t_ok((select (record_attendance('CLOCK_OUT')).event_type = 'CLOCK_OUT'), 'A clocks out');

-- Correction request + self-approval block
insert into attendance_corrections(org_id, employee_id, event_type, requested_time, reason)
  values (:'org', :'e_a', 'CLOCK_IN', now() - interval '1 day', 'Forgot to punch in yesterday morning');
select id as corr from attendance_corrections limit 1 \gset
select t_denied(format($$select decide_attendance_correction(%L, true)$$, :'corr'), 'A cannot approve own correction');
select t_denied(format($$insert into attendance_corrections(org_id,employee_id,event_type,requested_time,reason) values (%L,%L,'CLOCK_IN',now(),'pretend for B')$$, :'org', :'e_b'),
  'A cannot file corrections for B');

-- Tasks: cannot self-grade or self-complete
reset role;
insert into tasks(org_id,title,assignee_id,assigned_by,status) values (:'org','Landing page copy',:'e_a',:'e_m','IN_PROGRESS') returning id as task_a \gset
set role authenticated;
select t_denied(format($$update tasks set quality_score = 100 where id = %L$$, :'task_a'), 'A cannot set own quality score');
select t_denied(format($$update tasks set status = 'COMPLETED' where id = %L$$, :'task_a'), 'A cannot mark own task COMPLETED');
select t_rows(format($q$update tasks set status = 'REVIEW' where id = %L$q$, :'task_a'), 1, 'A submits task for review');
select t_denied(format($$select review_task(%L, true, 95)$$, :'task_a'), 'A cannot review own task');
reset role;

-- ===========================================================================
-- 3. Employee B — cannot read confidential notes about themself
-- ===========================================================================
select set_config('request.jwt.claim.sub', :'B', false);
set role authenticated;
select t_ok((select count(*) from performance_snapshots where employee_id = :'e_b') = 1, 'B sees own performance snapshot');
select t_ok((select count(*) from manager_reviews where employee_id = :'e_b') = 1, 'B sees own shared review comments');
select t_ok((select count(*) from manager_review_notes) = 0, 'B cannot read confidential manager notes about self');
select t_ok((select count(*) from salary_structures) = 1, 'B sees only own salary');
select t_ok((select count(*) from employee_documents) = 1, 'B cannot see A private document');
select t_ok((select count(*) from probation_reviews) = 1, 'B cannot see A probation review');
select t_ok((select count(*) from exit_clearance_items) = 1, 'B cannot see A exit clearance');
select t_ok((select count(*) from employee_letters) = 1, 'B cannot see A issued letter');
select t_ok((select count(*) from storage.objects where bucket_id='employee-private') = 1, 'B cannot access A private storage object');
select t_ok((select count(*) from attendance_events) = 0, 'B cannot see A''s attendance');
select t_ok((select count(*) from chat_channels where id='88888888-0000-0000-0000-000000000022') = 1, 'B sees the private group they belong to');
select t_ok((select count(*) from chat_messages where channel_id='88888888-0000-0000-0000-000000000022') = 1, 'B reads private group messages');
select t_ok((select count(*) from storage.objects where bucket_id='chat-files') = 0, 'B cannot read A private chat attachment');
select t_ok((select count(*) from company_announcements where id='88888888-0000-0000-0000-000000000041') = 1, 'B can read company-wide announcement');
reset role;

-- ===========================================================================
-- 4. Manager M (A's lead, Development) — team scope, NO salary
-- ===========================================================================
select set_config('request.jwt.claim.sub', :'M', false);
set role authenticated;
select t_ok((select count(*) from employees) = 2, 'M sees self + direct report A only');
select t_ok((select count(*) from employees where id = :'e_b') = 0, 'M cannot see employee in unrelated department');
select t_ok((select count(*) from salary_structures) = 0, 'M does NOT see direct report salaries');
select t_ok((select count(*) from performance_snapshots) = 0, 'M cannot see B''s (other team) performance');
select t_ok((select count(*) from attendance_events where employee_id = :'e_a') = 2, 'M sees A''s attendance');
select t_ok((select (decide_attendance_correction(:'corr', true, 'Verified with CCTV log')).status = 'APPROVED'), 'M approves A''s correction');
select t_ok((select count(*) from attendance_events where employee_id = :'e_a' and source = 'CORRECTION') = 1, 'approved correction created an event');
select t_denied(format($$select decide_attendance_correction(%L, false, 'again')$$, :'corr'), 'correction cannot be decided twice');
select t_ok((select (review_task(:'task_a', true, 82, 'Solid, minor typos')).quality_score = 82), 'M reviews A''s task with a quality score');
select decide_project_time_entry(:'time_a',true,'Approved by team lead');
select t_ok((select status from project_time_entries where id=:'time_a')='APPROVED', 'project time approval persisted');
select t_rows(format($q$insert into chat_message_reports(org_id,channel_id,message_id,reporter_id,reason,details) values (%L,%L,%L,%L,'INAPPROPRIATE','Private channel review test')$q$,:'org','88888888-0000-0000-0000-000000000022','88888888-0000-0000-0000-000000000032',:'e_m'),1,'M can report a message in a private channel they belong to');
reset role;
select t_ok((select count(*) from audit_events where action like 'attendance.correction.%') = 1, 'correction decision is audited');

-- ===========================================================================
-- 5. Other-department lead O
-- ===========================================================================
select set_config('request.jwt.claim.sub', :'O', false);
set role authenticated;
select t_ok((select count(*) from employees where id = :'e_a') = 0, 'O cannot see A (unrelated department)');
select t_ok((select count(*) from performance_snapshots where employee_id = :'e_b') = 1, 'O sees own report B''s performance');
select t_ok((select count(*) from manager_review_notes) = 1, 'O (reviewer) reads own confidential note');
select t_ok((select count(*) from salary_structures) = 0, 'O does NOT see B''s salary');
select t_ok((select count(*) from attendance_events where employee_id = :'e_a') = 0, 'O cannot see A''s attendance');
reset role;

-- ===========================================================================
-- 6. HR — payroll preparation, segregation of duties
-- ===========================================================================
select set_config('request.jwt.claim.sub', :'H', false);
set role authenticated;
select t_ok((select count(*) from salary_structures) = 3, 'HR sees all salary structures');
select t_ok((select count(*) from employee_documents) = 2, 'HR sees employee document metadata');
select t_ok((select count(*) from probation_reviews) = 2, 'HR sees probation review queue');
select t_ok((select count(*) from exit_clearance_items) = 2, 'HR sees exit clearance queue');
select t_ok((select count(*) from employee_letters) = 2, 'HR sees issued employment letters');
select t_denied(format($$insert into employee_documents(org_id,employee_id,category,title,storage_path,original_name,mime_type,size_bytes,uploaded_by) values (%L,%L,'IDENTITY','cross org','%s','bad.pdf','application/pdf',100,%L)$$, :'org', :'e_x', :'org'||'/'||:'e_x'||'/bad.pdf', :'e_h'), 'HR cannot attach a foreign-organization employee document');
select submit_probation_review('99999999-0000-0000-0000-000000000011','Reviewed by HR');
select decide_probation_review('99999999-0000-0000-0000-000000000011','CONFIRM','Confirmed after review',null);
select t_ok((select status='ACTIVE' from employees where id=:'e_a'), 'probation confirmation updates employee status atomically');
select submit_probation_review('99999999-0000-0000-0000-000000000012','Needs further time');
select decide_probation_review('99999999-0000-0000-0000-000000000012','EXTEND','Extend for another cycle','2027-01-15');
select t_ok((select status='PROBATION' from employees where id=:'e_b'), 'probation extension keeps employee on probation');
select t_ok((select next_review_date='2027-01-15' from probation_reviews where id='99999999-0000-0000-0000-000000000012'), 'probation extension stores next review date');
select revoke_employee_letter('99999999-0000-0000-0000-000000000031');
select t_ok((select status='REVOKED' from employee_letters where id='99999999-0000-0000-0000-000000000031'), 'HR revokes an issued letter through controlled RPC');
select t_denied(format($$update employees set role = 'ADMIN' where id = %L$$, :'e_h'), 'HR cannot promote self');
select t_denied(format($$update employees set role = 'ADMIN' where id = %L$$, :'e_a'), 'HR cannot grant ADMIN (super admin only)');
select t_rows(format($$update salary_structures set base_monthly = 99999 where employee_id = %L$$, :'e_h'), 0, 'HR cannot edit own salary');
insert into payroll_runs(org_id, period_start, period_end, created_by) values (:'org','2026-10-01','2026-10-31', :'e_h') returning id as run \gset
select id as ss_a from salary_structures where employee_id = :'e_a' \gset
select id as ss_b from salary_structures where employee_id = :'e_b' \gset
select id as ss_h from salary_structures where employee_id = :'e_h' \gset
insert into payroll_entries(org_id,run_id,employee_id,structure_id,period_days,employed_days,payable_days,base_amount,allowances_amount,
  incentive_amount,attendance_incentive_amount,deductions_amount,gross_amount,net_amount,breakdown) values
 (:'org',:'run',:'e_a',:'ss_a',31,31,31,30000,0,2500,0,0,32500,32500,'[]'),
 (:'org',:'run',:'e_b',:'ss_b',31,31,30,40645.16,0,3000,0,0,43645.16,43645.16,'[]');
select t_denied(format($$insert into payroll_entries(org_id,run_id,employee_id,structure_id,period_days,employed_days,payable_days,base_amount,allowances_amount,incentive_amount,attendance_incentive_amount,deductions_amount,gross_amount,net_amount,breakdown) values (%L,%L,%L,%L,31,31,31,55000,0,0,0,0,55000,55000,'[]')$$, :'org', :'run', :'e_h', :'ss_h'),
  'HR cannot write their own payroll entry');
select t_ok((select (payroll_transition(:'run','REVIEW')).status = 'REVIEW'), 'HR submits run for review');
select t_denied(format($$select payroll_transition(%L,'APPROVED')$$, :'run'), 'HR cannot approve a run they prepared');
reset role;

-- A cannot see their entry before approval
select set_config('request.jwt.claim.sub', :'A', false);
set role authenticated;
select t_ok((select count(*) from payroll_entries) = 0, 'A cannot see payslip before approval');
reset role;

-- ===========================================================================
-- 7. Super Admin approves; entries freeze; paid requires a reference
-- ===========================================================================
select set_config('request.jwt.claim.sub', :'S', false);
set role authenticated;
select t_ok((select count(*) from employees) = 6, 'Super admin sees whole org');
select t_ok((select count(*) from employees where org_id = :'org2') = 0, 'Super admin cannot see another organization');
select t_ok((select (payroll_transition(:'run','APPROVED')).status = 'APPROVED'), 'Super admin approves the run');
select t_rows(format($$update payroll_entries set net_amount = 1 where run_id = %L$$, :'run'), 0, 'approved entries cannot be edited through the API');
reset role;
select t_denied(format($$update payroll_entries set net_amount = 1 where run_id = %L$$, :'run'), 'approved entries locked even with RLS bypassed (trigger)');
set role authenticated;
select t_ok((select (payroll_transition(:'run','PROCESSED')).status = 'PROCESSED'), 'run processed');
select id as pe_a from payroll_entries where employee_id = :'e_a' \gset
select id as pe_b from payroll_entries where employee_id = :'e_b' \gset
select t_denied(format($$select mark_entry_paid(%L, '', 'UPI', current_date)$$, :'pe_a'), 'cannot mark paid without a reference');
select t_ok((select (mark_entry_paid(:'pe_a', 'UTR123456789', 'BANK_TRANSFER', current_date)).payment_status = 'PAID'), 'entry A paid with UTR');
select t_ok((select status from payroll_runs where id = :'run') = 'PROCESSED', 'run not PAID while an entry is unpaid');
select t_ok((select (mark_entry_paid(:'pe_b', 'UTR987654321', 'BANK_TRANSFER', current_date)).payment_status = 'PAID'), 'entry B paid');
select t_ok((select status from payroll_runs where id = :'run') = 'PAID', 'run auto-PAID once all entries confirmed');
select t_denied($$select payroll_transition((select id from payroll_runs limit 1),'PAID')$$, 'PAID cannot be forced manually');
reset role;

-- A now sees exactly their own entry
select set_config('request.jwt.claim.sub', :'A', false);
set role authenticated;
select t_ok((select count(*) from payroll_entries) = 1 and (select employee_id from payroll_entries) = :'e_a', 'A sees only own approved payslip');
select t_ok((select count(*) from notifications where category = 'PAYROLL') = 1, 'A got a payslip notification');
reset role;
select t_ok((select count(*) from email_outbox where template = 'payroll.payslip_available' and payload ? 'net_amount') = 0,
  'payslip emails carry no salary amounts');

-- Self-inclusion block: a run containing the approver's own salary
select set_config('request.jwt.claim.sub', :'H', false);
set role authenticated;
insert into payroll_runs(org_id, period_start, period_end, created_by) values (:'org','2026-11-01','2026-11-30', :'e_h') returning id as run2 \gset
reset role;
insert into salary_structures(org_id,employee_id,effective_from,base_monthly) values (:'org',:'e_s','2026-01-01',100000) returning id as ss_s \gset
insert into payroll_entries(org_id,run_id,employee_id,structure_id,period_days,employed_days,payable_days,base_amount,allowances_amount,
  incentive_amount,attendance_incentive_amount,deductions_amount,gross_amount,net_amount,breakdown)
  values (:'org',:'run2',:'e_s',:'ss_s',30,30,30,100000,0,0,0,0,100000,100000,'[]');
select set_config('request.jwt.claim.sub', :'H', false);
set role authenticated;
select payroll_transition(:'run2','REVIEW');
reset role;
select set_config('request.jwt.claim.sub', :'S', false);
set role authenticated;
select t_denied(format($$select payroll_transition(%L,'APPROVED')$$, :'run2'), 'approver cannot approve a run with their own salary');
reset role;

-- ===========================================================================
-- 8. Organization isolation
-- ===========================================================================
select set_config('request.jwt.claim.sub', :'X', false);
set role authenticated;
select t_ok((select count(*) from employees) = 1, 'other org admin sees only their own org');
select t_ok((select count(*) from salary_structures) = 0, 'other org admin sees no VSM salaries');
select t_ok((select count(*) from leads) = 0, 'other org admin sees no VSM leads');
reset role;

-- ===========================================================================
-- 9. Public enquiry intake (service role): persisted + deduped + queued
-- ===========================================================================
set role service_role;
select ingest_enquiry('vsm-growth', '{"name":"Rohit","email":"Lead@Example.com","service":"SEO","message":"Need SEO"}'::jsonb, 'alerts@vsm.test');
reset role;
select t_ok((select count(*) from leads where name='Rohit' and duplicate_of is not null) = 1, 'repeat enquiry flagged as duplicate');
select t_ok((select count(*) from email_outbox where template in ('lead.new_internal','lead.acknowledgement')) = 2, 'intake queued internal alert + acknowledgement');
select t_ok((select count(*) from notifications where category='CRM') >= 1, 'CRM notification created for assigners');

-- Performance weights must total 100
select t_denied(format($$insert into performance_policies(org_id,name,weights) values (%L,'Bad','{"task_quality":60}')$$, :'org'), 'weights not totalling 100 are rejected');

\echo '✔ security suite complete'

-- ===========================================================================
-- 10. Hierarchy & permission administration (0006)
-- ===========================================================================
\set D  '11111111-0000-0000-0000-000000000008'
insert into auth.users(id, email) values (:'D','admin@vsm.test');
insert into employees(org_id,user_id,employee_code,full_name,official_email,role)
  values (:'org',:'D','VSM-0008','Divya Admin','admin@vsm.test','ADMIN');
select id as e_d from employees where user_id=:'D' \gset

select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_denied(format($$insert into role_permissions(org_id,role,permission) values (%L,'EMPLOYEE','crm.view_all')$$, :'org'), 'HR (no roles.manage) cannot edit the permission matrix');
select t_denied(format($$update employees set designation='x' where id = %L$$, :'e_d'), 'HR cannot edit someone above their level (Admin)');
reset role;

select set_config('request.jwt.claim.sub', :'D', false); set role authenticated;
select t_rows(format($$insert into role_permissions(org_id,role,permission) values (%L,'EMPLOYEE','tasks.view_all')$$, :'org'), 1, 'Admin grants a permission they hold to a lower role');
select t_denied(format($$insert into role_permissions(org_id,role,permission) values (%L,'EMPLOYEE','payroll.view_all')$$, :'org'), 'Admin cannot grant sensitive payroll permission');
select t_denied(format($$insert into role_permissions(org_id,role,permission) values (%L,'EMPLOYEE','tasks.view_team')$$, :'org'), 'Admin cannot grant a permission they do not hold (no escalation)');
select t_denied(format($$insert into role_permissions(org_id,role,permission) values (%L,'ADMIN','crm.assign')$$, :'org'), 'Admin cannot change their own role''s permissions');
select t_denied(format($$insert into role_permissions(org_id,role,permission) values (%L,'SUPER_ADMIN','crm.assign')$$, :'org'), 'nobody edits Super Admin permissions');
select t_denied(format($$update employees set role='ADMIN' where id = %L$$, :'e_a'), 'Admin cannot create another Admin (same level)');
select t_rows(format($$update employees set role='TEAM_LEAD' where id = %L$$, :'e_a'), 1, 'Admin can promote an employee to a lower role');
select t_rows(format($$update employees set role='EMPLOYEE' where id = %L$$, :'e_a'), 1, 'Admin can demote back');
select t_denied(format($$insert into employee_permission_overrides(org_id,employee_id,permission,effect,reason,granted_by) values (%L,%L,'crm.view_all','GRANT','helping sales',%L)$$, :'org', :'e_a', :'e_d'), 'only Super Admin sets per-person overrides');
select t_ok((select count(*) from permission_holders('crm.assign')) >= 2, 'Admin can see who holds a permission');
select t_rows(format($$update role_settings set level = 85 where role = 'TEAM_LEAD' and org_id = %L$$, :'org'), 0, 'Admin cannot change role levels');
reset role;
delete from role_permissions where role='EMPLOYEE' and permission='tasks.view_all';

select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied($$select * from permission_holders('payroll.view_all')$$, 'employee cannot list permission holders');
select t_denied(format($$select * from effective_permissions(%L)$$, :'e_b'), 'employee cannot inspect someone else''s access');
select t_ok((select count(*) from leads) = 0, 'before override: A sees no leads');
reset role;

select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select t_rows(format($$insert into employee_permission_overrides(org_id,employee_id,permission,effect,reason,granted_by) values (%L,%L,'crm.view_all','GRANT','covering sales this week',%L)$$, :'org', :'e_a', :'e_s'), 1, 'Super Admin grants A a personal override');
select t_rows(format($$insert into employee_permission_overrides(org_id,employee_id,permission,effect,reason,granted_by) values (%L,%L,'attendance.view_team','DENY','under review',%L)$$, :'org', :'e_m', :'e_s'), 1, 'Super Admin denies M a role permission');
select t_denied(format($$insert into employee_permission_overrides(org_id,employee_id,permission,effect,reason,granted_by) values (%L,%L,'crm.view_all','DENY','test test',%L)$$, :'org', :'e_s', :'e_s'), 'cannot override yourself / a Super Admin');
select t_rows(format($$update role_settings set label = 'Content Lead' where role = 'TEAM_LEAD' and org_id = %L$$, :'org'), 1, 'Super Admin renames a role label');
select t_denied(format($$update role_settings set level = 100 where role = 'ADMIN' and org_id = %L$$, :'org'), 'no role can be raised to Super Admin level');
select t_denied(format($$update employees set role = 'ADMIN' where id = %L$$, :'e_s'), 'Super Admin cannot demote themselves');
reset role;

select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select count(*) from leads) > 0, 'GRANT override takes effect (A now sees leads)');
select t_ok((select (my_context()->'permissions') ? 'crm.view_all'), 'override shows in A''s effective permissions');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_ok((select count(*) from attendance_events where employee_id = :'e_a') = 0, 'DENY override beats role permission (M loses team attendance)');
reset role;
select t_ok((select count(*) from audit_events where action like 'permission.override.%') = 2, 'overrides are audited');
select t_denied(format($$update employees set status = 'EXITED' where id = %L$$, :'e_s'), 'the last Super Admin can never be exited (even by the system)');


-- ===========================================================================
-- 11. Notification preferences, digest, integration status (0007)
-- ===========================================================================
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_rows(format($$insert into notification_preferences(org_id,employee_id,category,mode) values (%L,%L,'TASKS','MUTED')$$, :'org', :'e_a'), 1, 'A sets own email preference');
select t_denied(format($$insert into notification_preferences(org_id,employee_id,category,mode) values (%L,%L,'TASKS','MUTED')$$, :'org', :'e_b'), 'A cannot set B''s preferences');
select t_denied(format($$insert into notification_preferences(org_id,employee_id,category,mode) values (%L,%L,'SYSTEM','MUTED')$$, :'org', :'e_a'), 'SYSTEM emails can never be muted');
select t_denied($$select enqueue_email(null,'x@y.z',null,'task.assigned','{}','hack')$$, 'employees cannot enqueue arbitrary emails');
select t_ok((select count(*) from integration_status) = 0, 'A cannot read integration status');
select t_denied($$select record_integration_test('email', true)$$, 'A cannot record integration tests');
select t_denied($$select retry_failed_emails()$$, 'A cannot re-queue emails');
reset role;

-- Muted: task assigned to A by M → in-app notification still created, email SKIPPED
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
insert into tasks(org_id,title,assignee_id) values (:'org','Muted email test',:'e_a') returning id as t_muted \gset
reset role;
select t_ok((select status from email_outbox where dedupe_key = 'task.assigned:' || :'t_muted' || ':' || :'e_a') = 'SKIPPED', 'muted category → email skipped (kept for traceability)');
select t_ok((select count(*) from notifications where dedupe_key = 'task.assigned:' || :'t_muted' || ':' || :'e_a') = 1, 'muted email still leaves the in-app notification');

-- Digest: switch to DIGEST → no outbox row, a digest item instead; build sends one email
update notification_preferences set mode = 'DIGEST' where employee_id = :'e_a' and category = 'TASKS';
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
insert into tasks(org_id,title,assignee_id) values (:'org','Digest test 1',:'e_a') returning id as t_d1 \gset
insert into tasks(org_id,title,assignee_id) values (:'org','Digest test 2',:'e_a') returning id as t_d2 \gset
reset role;
select t_ok((select count(*) from email_outbox where dedupe_key in ('task.assigned:' || :'t_d1' || ':' || :'e_a', 'task.assigned:' || :'t_d2' || ':' || :'e_a')) = 0, 'digest mode → no immediate email');
select t_ok((select count(*) from notification_digest_items where employee_id = :'e_a' and sent_at is null) = 2, 'digest mode → items collected');
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((select count(*) from notification_digest_items) = 0, 'B cannot see A''s digest items');
reset role;
set role service_role;
select t_ok(build_daily_digests() >= 1, 'digest builder runs (service role)');
reset role;
select t_ok((select jsonb_array_length(payload->'items') from email_outbox where template = 'digest.daily' and recipient_employee_id = :'e_a') = 2, 'one digest email carrying both items');
select t_ok((select count(*) from notification_digest_items where employee_id = :'e_a' and sent_at is null) = 0, 'digest items marked sent');
set role service_role;
select t_ok(build_daily_digests() = 0, 'running the builder again sends nothing twice');
reset role;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied($$select build_daily_digests()$$, 'employees cannot trigger digests');
reset role;

-- Integration status: admin records a real test; failures count up, success resets
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select record_integration_test('email', false, 'Brevo 401: key not valid');
select record_integration_test('email', false, 'Brevo 401: key not valid');
select t_ok((select failure_count from integration_status where key = 'email') = 2, 'failed tests are counted');
select record_integration_test('email', true);
select t_ok((select failure_count = 0 and last_test_ok from integration_status where key = 'email'), 'a passing test resets the failure count');
select t_ok((select count(*) from audit_events where action = 'integration.tested') = 3, 'integration tests are audited');
reset role;
update email_outbox set status = 'FAILED', next_attempt_at = 'infinity' where template = 'digest.daily';
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select t_ok(retry_failed_emails() >= 1, 'admin re-queues failed emails');
reset role;
select t_ok((select count(*) from email_outbox where status = 'FAILED') = 0, 'failed emails are queued again');


-- ==========================================================================
-- 12. Recruitment + employee lifecycle (0008)
-- ==========================================================================
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
insert into candidates(org_id,full_name,email,role_applied,department_id,created_by,owner_id)
values (:'org','Candidate One','candidate.one@vsm.test','SEO Executive',:'dev',:'e_h',:'e_h')
returning id as candidate1 \gset
select t_ok((select count(*) from candidates where id=:'candidate1')=1,'HR can create and read recruitment candidates');
insert into candidate_interviews(org_id,candidate_id,interviewer_id,scheduled_at,interview_type)
values (:'org',:'candidate1',:'e_m',now()+interval '1 day','TECHNICAL');
select t_ok((select count(*) from candidate_interviews where candidate_id=:'candidate1')=1,'HR can schedule candidate interviews');
select t_denied(format($$select hire_candidate(%L,'VSM-0098',current_date,'FULL_TIME')$$, :'candidate1'),'candidate cannot be hired before offer stage');
update candidates set stage='OFFER' where id=:'candidate1';
select hire_candidate(:'candidate1','VSM-0099',current_date,'FULL_TIME') as hired_employee \gset
select t_ok((select stage='HIRED' and converted_employee_id=:'hired_employee'::uuid from candidates where id=:'candidate1'),'candidate conversion is atomic and marks candidate hired');
select t_ok((select count(*)=5 from onboarding_checklist_items where employee_id=:'hired_employee'::uuid),'hiring creates onboarding checklist items');
select t_ok((select count(*)=1 from employment_events where employee_id=:'hired_employee'::uuid and event_type='JOINED'),'new employee joining event is recorded');
select t_ok((select count(*)=1 from employment_events where employee_id=:'hired_employee'::uuid and event_type='PROBATION_STARTED'),'new employee probation event is recorded');
select id as onboarding_item from onboarding_checklist_items where employee_id=:'hired_employee'::uuid limit 1 \gset
select t_rows(format($$update onboarding_checklist_items set completed_at=now(),completed_by=%L where id=%L$$, :'e_h', :'onboarding_item'),1,'HR can complete an onboarding checklist item');
select t_denied(format($$update onboarding_checklist_items set title='Forged task' where id=%L$$, :'onboarding_item'),'HR cannot edit checklist content through completion permission');
select t_denied(format($$select hire_candidate(%L,'VSM-0100',current_date,'FULL_TIME')$$, :'candidate1'),'candidate cannot be hired twice');
reset role;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select count(*) from candidates)=0,'ordinary employee cannot read recruitment records');
select t_ok((select count(*) from candidate_interviews)=0,'ordinary employee cannot read interview feedback');
reset role;
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
insert into candidates(org_id,full_name,email,role_applied,created_by) values (:'org','Candidate Two','candidate.two@vsm.test','Web Designer',:'e_h') returning id as candidate2 \gset
select t_denied(format($$insert into candidate_interviews(org_id,candidate_id,interviewer_id,scheduled_at) values (%L,%L,%L,now())$$, :'org', :'candidate2', :'e_x'),'interview cannot reference an employee in another organization');
reset role;

-- ===========================================================================
-- 13. Finance ERP (0010): employee isolation, approval chain, payment & bank match
-- ===========================================================================
insert into role_permissions(org_id,role,permission) values
 (:'org','TEAM_LEAD','finance.approve_manager'),
 (:'org','HR_MANAGER','finance.view'),(:'org','HR_MANAGER','finance.manage'),(:'org','HR_MANAGER','finance.approve'),(:'org','HR_MANAGER','finance.pay'),(:'org','HR_MANAGER','finance.export')
on conflict do nothing;
insert into clients(org_id,name) values (:'org','Finance Test Client') returning id as finance_client \gset
insert into vendors(org_id,name,created_by) values (:'org','Finance Test Vendor',:'e_h') returning id as finance_vendor \gset
insert into vendors(org_id,name,created_by) values (:'org2','Other Org Vendor',:'e_x') returning id as other_vendor \gset
insert into storage.objects(bucket_id,name) values ('finance-receipts',:'org'||'/'||:'e_a'||'/receipt-a.pdf'),('finance-receipts',:'org'||'/'||:'e_b'||'/receipt-b.pdf');
insert into finance_expenses(id,org_id,expense_code,expense_type,employee_id,vendor_id,project_id,department_id,category,description,amount,expense_date,receipt_path,receipt_name,receipt_mime,receipt_size,status)
 values
 ('88888888-0000-0000-0000-000000000001',:'org','EXP-TEST-A','REIMBURSEMENT',:'e_a',:'finance_vendor',:'proj',:'dev','Travel','Client meeting travel',200,'2026-11-20',:'org'||'/'||:'e_a'||'/receipt-a.pdf','receipt-a.pdf','application/pdf',1000,'SUBMITTED'),
 ('88888888-0000-0000-0000-000000000002',:'org','EXP-TEST-B','REIMBURSEMENT',:'e_b',null,null,:'sales','Meals','Sales meeting meal',300,'2026-11-20',:'org'||'/'||:'e_b'||'/receipt-b.pdf','receipt-b.pdf','application/pdf',1000,'SUBMITTED');
insert into client_invoices(id,org_id,invoice_number,client_id,issue_date,due_date,subtotal,tax_amount,status,issued_by)
 values ('88888888-0000-0000-0000-000000000011',:'org','VSM-TEST-INV',:'finance_client','2026-11-20','2026-12-20',200,0,'DRAFT',:'e_h');
insert into invoice_lines(org_id,invoice_id,description,quantity,unit_price) values (:'org','88888888-0000-0000-0000-000000000011','Test service',1,200);

select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select count(*) from finance_expenses)=1,'employee sees only own expense claims');
select t_ok((select count(*) from storage.objects where bucket_id='finance-receipts')=1,'employee sees only own private receipts');
select t_denied(format($$update finance_expenses set status='APPROVED' where id=%L$$,'88888888-0000-0000-0000-000000000001'),'employee cannot update expense approval state directly');
select t_denied(format($$insert into finance_expenses(org_id,expense_code,expense_type,employee_id,category,description,amount,expense_date) values (%L,'EXP-FORGE','REIMBURSEMENT',%L,'Travel','Claim for colleague',100,current_date)$$,:'org',:'e_b'),'employee cannot submit claim for another employee');
reset role;

select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_ok((select count(*) from finance_expenses)=1,'team lead sees direct report expense but not other department');
select t_ok((select count(*) from storage.objects where bucket_id='finance-receipts')=1,'team lead sees receipt for direct report only');
select finance_expense_decide('88888888-0000-0000-0000-000000000001','APPROVE','Manager checked receipt');
select t_ok((select status='MANAGER_APPROVED' from finance_expenses where id='88888888-0000-0000-0000-000000000001'),'manager approval advances claim one stage');
select t_denied($$select finance_expense_decide('88888888-0000-0000-0000-000000000001','APPROVE','second stage')$$,'manager cannot self-approve finance stage');
reset role;

select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_ok((select count(*)>=2 from chat_message_reports where status='OPEN'),'HR moderator can review reports from multiple channels');
select t_ok((select count(*)=1 from chat_messages where channel_id='88888888-0000-0000-0000-000000000022'),'HR moderator can inspect a reported private conversation without joining it');
select t_ok((select count(*)=0 from chat_messages where channel_id='88888888-0000-0000-0000-000000000023'),'HR moderator cannot read an unreported private conversation');
select moderate_chat_message('88888888-0000-0000-0000-000000000031','HIDE','Spam content');
select t_ok((select deleted_at is not null from chat_messages where id='88888888-0000-0000-0000-000000000031'),'authorized moderator can hide a reported message');
select t_ok((select status='ACTIONED' and reviewed_by=:'e_h' from chat_message_reports where reporter_id=:'e_a'),'moderation resolves linked reports with reviewer audit');
select t_ok((select count(*) from finance_expenses)=2,'finance can view company expense register');
select t_ok(is_sensitive_permission('finance.manage') and is_sensitive_permission('finance.pay'),'finance permissions are protected by the SQL sensitive-grant guard');
select t_ok((select count(*)=7 from role_permissions where org_id=:'org' and role='ADMIN' and permission like 'finance.%'),'default Admin role receives the documented finance permission set');
select finance_expense_decide('88888888-0000-0000-0000-000000000001','APPROVE','Finance verified');
select t_ok((select status='APPROVED' from finance_expenses where id='88888888-0000-0000-0000-000000000001'),'finance approval completes two-person chain');
select finance_mark_expense_paid('88888888-0000-0000-0000-000000000001','BANK-EXP-TEST','BANK_TRANSFER','2026-11-21');
select t_ok((select status='PAID' and paid_on='2026-11-21' from finance_expenses where id='88888888-0000-0000-0000-000000000001'),'approved expense payment is recorded');
select finance_issue_invoice('88888888-0000-0000-0000-000000000011');
select t_ok((select status='ISSUED' from client_invoices where id='88888888-0000-0000-0000-000000000011'),'draft invoice can be issued through controlled RPC');
select finance_record_invoice_payment('88888888-0000-0000-0000-000000000011',200,'2026-11-21','BANK_TRANSFER','BANK-INV-TEST','Test collection');
select t_ok((select status='PAID' from client_invoices where id='88888888-0000-0000-0000-000000000011'),'invoice payment marks invoice paid at exact balance');
select finance_create_invoice(:'finance_client',null,'VSM-CREATED-RPC','2026-11-21','2026-12-21','Monthly SEO services',1,500,90,'RPC-created draft') as rpc_invoice \gset
select t_ok((select status='DRAFT' from client_invoices where id=:'rpc_invoice') and (select count(*)=1 from invoice_lines where invoice_id=:'rpc_invoice'),'invoice RPC creates header and line atomically');
select t_denied($$insert into client_invoices(org_id,invoice_number,client_id,issue_date,due_date,subtotal,issued_by) values ('11111111-0000-0000-0000-000000000000','FORGED','11111111-0000-0000-0000-000000000000',current_date,current_date,10,'11111111-0000-0000-0000-000000000000')$$,'finance user cannot bypass invoice creation RPC');
insert into bank_reconciliations(id,org_id,statement_date,bank_account_label,opening_balance,closing_balance,created_by)
 values ('88888888-0000-0000-0000-000000000021',:'org','2026-11-21','Test current account',1000,1200,:'e_h');
insert into bank_statement_lines(id,org_id,reconciliation_id,transaction_date,description,reference,debit,credit)
 values ('88888888-0000-0000-0000-000000000022',:'org','88888888-0000-0000-0000-000000000021','2026-11-21','Client receipt','BANK-INV-TEST',0,200);
select finance_match_statement_line('88888888-0000-0000-0000-000000000022','INVOICE_PAYMENT',(select id from invoice_payments where reference='BANK-INV-TEST'));
select t_ok((select matched_id is not null from bank_statement_lines where id='88888888-0000-0000-0000-000000000022'),'bank statement line matched to invoice receipt');
select finance_close_reconciliation('88888888-0000-0000-0000-000000000021');
select t_ok((select status='RECONCILED' from bank_reconciliations where id='88888888-0000-0000-0000-000000000021'),'reconciliation closes only after amount and match checks');
select t_denied(format($$insert into bank_statement_lines(org_id,reconciliation_id,transaction_date,description,debit,credit) values (%L,%L,current_date,'Late line',1,0)$$,:'org','88888888-0000-0000-0000-000000000021'),'closed reconciliation rejects additional statement lines');
select t_denied(format($$insert into finance_expenses(org_id,expense_code,expense_type,employee_id,vendor_id,category,description,amount,expense_date) values (%L,'EXP-CROSS-VENDOR','COMPANY_EXPENSE',%L,%L,'Other','Cross-org vendor attempt',100,current_date)$$,:'org',:'e_h',:'other_vendor'),'finance expense cannot reference another organisation vendor');
reset role;

-- ===========================================================================
-- Block 17 regression: defects fixed by 0022
-- ===========================================================================
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_rows(format($$insert into probation_reviews(org_id,employee_id,reviewer_id,due_date,comments) values (%L,%L,%L,current_date+30,'Regression: probation insert works')$$, :'org', :'e_b', :'e_h'), 1, 'HR can create a probation review (0009 guard fixed)');
select t_rows(format($$insert into exit_clearance_items(org_id,employee_id,category,title) values (%L,%L,'IT','Regression: return laptop')$$, :'org', :'e_b'), 1, 'HR can create an exit-clearance item (0009 guard fixed)');
reset role;
select t_denied(format($$insert into probation_reviews(org_id,employee_id,reviewer_id,due_date,comments) values (%L,%L,%L,current_date+30,'cross-org reviewer')$$, :'org', :'e_b', (select id from employees where org_id = :'org2' limit 1)), 'reviewer from another organisation is still rejected');
insert into auth.users(id,email) values ('33333333-0000-0000-0000-000000000001','third@co.test');
set role service_role;
select t_ok((select count(*) from organizations) >= 2, 'context: existing organisations');
reset role;
select t_ok((select seed_workforce_collaboration_permissions(:'org2')) is null, 'workforce permission seeding runs without COMMIT error (0014 fixed)');
select t_ok((select count(*) from pg_views where viewname in ('finance_monthly_summary','finance_invoice_balances')) = 2, 'finance report views exist (0010 tail replayed)');
select t_ok(not has_table_privilege('authenticated','finance_expenses','UPDATE'), 'direct UPDATE on finance_expenses is revoked');

-- ===========================================================================
-- Block 17: integrations & delivery channels (0023)
-- ===========================================================================
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_rows(format($$insert into whatsapp_optins(employee_id,org_id,phone_e164) values (%L,%L,'+918279574755')$$, :'e_a', :'org'), 1, 'A opts in to WhatsApp with own number');
select t_denied(format($$insert into whatsapp_optins(employee_id,org_id,phone_e164) values (%L,%L,'+919999999999')$$, :'e_b', :'org'), 'A cannot opt B in to WhatsApp');
select t_rows(format($$insert into push_subscriptions(org_id,employee_id,endpoint,p256dh,auth_secret) values (%L,%L,'https://fcm.googleapis.com/fcm/send/test-a','p','a')$$, :'org', :'e_a'), 1, 'A registers a browser push subscription');
select t_denied(format($$insert into notification_preferences(org_id,employee_id,category,channel,mode) values (%L,%L,'TASKS','WHATSAPP','DIGEST')$$, :'org', :'e_a'), 'digest mode is email-only');
select t_ok((select count(*) from delivery_outbox) = 0, 'employees cannot read the delivery queue');
select t_denied(format($$insert into webhook_endpoints(org_id,name,url,secret,events) values (%L,'Zap','https://hooks.zapier.com/x',repeat('s',40),array['lead.created'])$$, :'org'), 'employees cannot create webhooks');
select t_denied($$select claim_delivery_batch(10)$$, 'employees cannot claim deliveries');
select t_denied($$select retry_failed_deliveries()$$, 'employees cannot re-queue deliveries');
select t_denied($$select ingest_campaign_lead('vsm-growth','{"name":"x"}'::jsonb)$$, 'campaign lead intake is service-only');
reset role;
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((select count(*) from whatsapp_optins) = 0 and (select count(*) from push_subscriptions) = 0, 'B cannot see A''s phone number or push subscriptions');
select t_denied($$insert into whatsapp_optins(employee_id,org_id,phone_e164) values ((select current_employee_id()),(select current_org_id()),'98765')$$, 'invalid phone numbers are rejected');
reset role;

-- Personal fan-out
select notify(:'org', :'e_a', 'APPROVALS', 'Leave request awaiting approval', null, '/approvals', 'b17:approval:1');
select t_ok((select count(*) from delivery_outbox where channel='WHATSAPP' and recipient_employee_id=:'e_a' and event_key='notification.approvals') = 1, 'approval notice → WhatsApp (opted in, default on)');
select t_ok((select count(*) from delivery_outbox where channel='PUSH' and recipient_employee_id=:'e_a' and event_key='notification.approvals') = 1, 'approval notice → browser push');
select notify(:'org', :'e_a', 'CRM', 'New enquiry', null, '/leads', 'b17:crm:1');
select t_ok((select count(*) from delivery_outbox where channel='WHATSAPP' and event_key='notification.crm') = 0, 'CRM notices are off for WhatsApp by default');
insert into notification_preferences(org_id,employee_id,category,channel,mode) values (:'org',:'e_a','TASKS','PUSH','MUTED');
select notify(:'org', :'e_a', 'TASKS', 'New task', null, '/tasks', 'b17:task:1');
select t_ok((select count(*) from delivery_outbox where channel='PUSH' and event_key='notification.tasks') = 0, 'muted push category is respected');
select notify(:'org', :'e_a', 'PAYROLL', 'Your payslip is available', 'Net pay 32,500', '/payroll/my-salary', 'b17:payroll:1');
select t_ok((select payload->>'body' from delivery_outbox where channel='WHATSAPP' and event_key='notification.payroll') not like '%32%', 'payroll WhatsApp never carries amounts');
select notify(:'org', :'e_b', 'APPROVALS', 'B approval', null, '/approvals', 'b17:approval:b');
select t_ok((select count(*) from delivery_outbox where recipient_employee_id=:'e_b') = 0, 'no opt-in, no subscription → nothing sent to B');

-- Organisation fan-out (Slack / Teams / webhooks)
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select t_rows(format($$insert into integration_settings(org_id,key,enabled,events) values (%L,'slack',true,array['lead.created','payroll.approved'])$$, :'org'), 1, 'Super Admin enables Slack for chosen events');
select t_denied(format($$insert into integration_settings(org_id,key,enabled,events) values (%L,'teams',true,array['salary.changed'])$$, :'org'), 'only allow-listed events can be configured');
select t_denied(format($$insert into webhook_endpoints(org_id,name,url,secret,events) values (%L,'Bad','http://insecure.example.com/hook',repeat('s',40),array['lead.created'])$$, :'org'), 'webhooks must use https');
select t_rows(format($$insert into webhook_endpoints(org_id,name,url,secret,events,created_by) values (%L,'n8n','https://n8n.example.com/webhook/vsm',repeat('s',40),array['lead.created'],%L)$$, :'org', :'e_s'), 1, 'Super Admin adds an https webhook');
select t_denied($$select secret from webhook_endpoints$$, 'webhook signing secret is unreadable after creation');
select t_ok((select count(*) from webhook_endpoints) = 1, 'admin still lists webhooks (without the secret)');
reset role;
insert into leads(org_id,name,email,source) values (:'org','Fanout Lead','fanout@example.com','MANUAL') returning id as fl \gset
select t_ok((select count(*) from delivery_outbox where channel='SLACK' and event_key='lead.created' and payload->>'lead_id' = :'fl') = 1, 'new lead → Slack');
select t_ok((select count(*) from delivery_outbox where channel='WEBHOOK' and event_key='lead.created' and payload->>'lead_id' = :'fl') = 1, 'new lead → subscribed webhook');
select t_ok((select count(*) from delivery_outbox where channel='TEAMS') = 0, 'Teams not enabled → nothing queued');
insert into leads(org_id,name,email,source) values (:'org','Fanout Dup','fanout@example.com','MANUAL');
select t_ok((select count(*) from delivery_outbox where channel='SLACK' and event_key='lead.created') = 1, 'duplicate lead does not re-announce');
select emit_org_event(:'org', 'payroll.approved', '{"run_id":"x","net_amount":99999,"salary":5}'::jsonb, 'b17:pr:1');
select t_ok((select not (payload ? 'net_amount') and not (payload ? 'salary') from delivery_outbox where channel='SLACK' and event_key='payroll.approved'), 'organisation channels never carry salary amounts');
select t_denied($$select emit_org_event((select id from organizations limit 1), 'salary.changed', '{}'::jsonb, 'x')$$, 'non-allow-listed events are refused');
select t_ok((select count(*) from audit_events where action like 'integration.config.%') >= 2, 'channel configuration changes are audited');

-- Service-role workers and inbound idempotency
set role service_role;
select t_ok((select count(*) from claim_delivery_batch(500)) >= 4, 'worker claims queued deliveries (service role)');
select t_ok((select (ingest_campaign_lead('vsm-growth','{"name":"Meta Person","email":"meta@example.com","form_id":"123"}'::jsonb))->>'lead_id' is not null), 'Meta campaign lead ingested (service role)');
reset role;
select t_ok((select source from leads where email='meta@example.com') = 'CAMPAIGN', 'campaign leads are tagged CAMPAIGN');
insert into inbound_webhook_events(org_id,provider,external_id,event_type,payload) values (:'org','RAZORPAY','pay_123','payment.captured','{}');
select t_denied(format($$insert into inbound_webhook_events(org_id,provider,external_id,event_type,payload) values (%L,'RAZORPAY','pay_123','payment.captured','{}')$$, :'org'), 'the same inbound event is never processed twice');
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
update delivery_outbox set status='FAILED' where channel='SLACK';
reset role;
update delivery_outbox set status='FAILED' where channel='SLACK';
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select t_ok(retry_failed_deliveries('SLACK') >= 1, 'admin re-queues failed Slack deliveries');
reset role;


-- ---------------------------------------------------------------------------
-- Block 18 — single protected Super Admin, employee IDs, posts → teams → chat, password reset, chat inbox
-- ---------------------------------------------------------------------------
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select t_denied(format($$update employees set role='ADMIN' where id=%L$$, :'e_s'), 'Super Admin cannot demote themself');
select t_denied(format($$update employees set status='EXITED' where id=%L$$, :'e_s'), 'Super Admin cannot be deactivated');
select t_denied(format($$delete from employees where id=%L$$, :'e_s'), 'Super Admin cannot be deleted');
select t_denied(format($$update employees set role='SUPER_ADMIN' where id=%L$$, :'e_h'), 'nobody can be promoted to a second Super Admin');
select t_denied(format($$insert into employee_permission_overrides(org_id,employee_id,permission,effect,reason,granted_by) values (%L,%L,'people.manage','DENY','testing',%L)$$, :'org', :'e_s', :'e_s'), 'Super Admin cannot be restricted by overrides');
select t_ok(can_reset_password(:'e_h'), 'Super Admin may reset the HR manager password');
select t_ok(not can_reset_password(:'e_s'), 'nobody resets the Super Admin password (not even via the panel)');
update employees set designation='Founder & CEO' where id=:'e_s';
select t_ok((select role from employees where id=:'e_s') = 'SUPER_ADMIN', 'Super Admin can still edit their own profile');
reset role;

select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_denied(format($$update employees set role='EMPLOYEE' where id=%L$$, :'e_s'), 'HR cannot change the Super Admin');
select t_denied(format($$update employees set user_id=null where id=%L$$, :'e_s'), 'HR cannot unlink the Super Admin login');
select t_ok(can_reset_password(:'e_a'), 'HR may reset an employee password');
select t_ok(not can_reset_password(:'e_s'), 'HR may not reset the Super Admin password');
select t_ok(not can_reset_password(:'e_h'), 'nobody resets their own password through the admin panel');
insert into employees(org_id,full_name,official_email,role,designation) values (:'org','Sana SEO','sana.seo@vsm.test','EMPLOYEE','SEO Executive');
select t_ok((select employee_code from employees where official_email='sana.seo@vsm.test') ~ '^VSM-\d{4}$', 'employee ID is generated automatically');
select t_ok((select employee_code from employees where official_email='sana.seo@vsm.test') = 'VSM-0100', 'employee IDs continue after the highest existing ID (VSM-0099 → VSM-0100)');
reset role;
select id as e_seo from employees where official_email='sana.seo@vsm.test' \gset
select t_ok((select d.name from employees e join departments d on d.id=e.department_id where e.id=:'e_seo') = 'SEO', 'SEO Executive post sets the SEO department');
select t_ok(exists(select 1 from org_team_members m join org_teams t on t.id=m.team_id where t.team_key='seo' and m.employee_id=:'e_seo'), 'SEO Executive joins the SEO Team');
select t_ok(exists(select 1 from org_teams t join chat_channel_members c on c.channel_id=t.chat_channel_id where t.team_key='seo' and c.employee_id=:'e_seo'), 'and is added to the SEO Team chat group');
select t_ok((select count(*) from org_teams where org_id=:'org' and team_key in ('seo','editing','developers') and chat_channel_id is not null) = 3, 'SEO, Editing and Developers teams exist with chat groups');
select t_ok((select count(*) from designations where org_id=:'org') >= 15, 'company posts are seeded');
delete from org_team_members m using org_teams t where t.id=m.team_id and t.team_key='seo' and m.employee_id=:'e_seo';
select t_ok(not exists(select 1 from org_teams t join chat_channel_members c on c.channel_id=t.chat_channel_id where t.team_key='seo' and c.employee_id=:'e_seo'), 'leaving the team removes them from the team chat');

select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok(not can_reset_password(:'e_b'), 'employees cannot reset colleagues passwords');
reset role;

set role service_role;
select t_denied(format($$update employees set role='ADMIN' where id=%L$$, :'e_s'), 'service role cannot demote the Super Admin either');
select t_denied(format($$insert into employees(org_id,full_name,official_email,role) values (%L,'Second Boss','boss2@vsm.test','SUPER_ADMIN')$$, :'org'), 'service role cannot create a second Super Admin');
reset role;
select set_config('request.jwt.claim.sub', '', false);
select t_ok(is_owner_session(), 'SQL Editor (owner) session is recognised for break-glass recovery');

-- Chat inbox
select id as seo_chan from org_teams where org_id=:'org' and team_key='seo' \gset
select chat_channel_id as seo_chat from org_teams where org_id=:'org' and team_key='seo' \gset
insert into chat_channel_members(channel_id, employee_id) values (:'seo_chat', :'e_h') on conflict do nothing;
insert into chat_messages(org_id, channel_id, author_id, body) values (:'org', :'seo_chat', :'e_s', 'Ranking report due Friday');
select t_ok(exists(select 1 from notifications where recipient_id=:'e_h' and category='CHAT_MESSAGE' and link='/chat/'||:'seo_chat' and read_at is null), 'a chat message notifies the team (inbox)');
select t_ok(preference_category('CHAT_MESSAGE') = 'CHAT', 'chat notifications follow the Chat preference');
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_ok((select unread from chat_unread_summary() where channel_id = :'seo_chat') = 1, 'chat inbox shows 1 unread message');
select t_ok(mark_chat_read(:'seo_chat') >= 1, 'opening the conversation marks its chat notifications read');
select t_ok(not exists(select 1 from notifications where category like 'CHAT%' and link='/chat/'||:'seo_chat' and read_at is null), 'no unread chat notifications remain for that conversation');
select t_ok((select unread from chat_unread_summary() where channel_id = :'seo_chat') = 0, 'and the unread count drops to 0');
reset role;


-- 0025: the screen and the Clock in button read the same "today"
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select record_attendance('CLOCK_IN');
select t_ok((select count(*) from my_attendance_today() where event_type='CLOCK_IN') = 1, 'my_attendance_today shows the clock-in the button just saved');
select t_ok(attendance_day_start(current_org_id()) <= now() and attendance_day_start(current_org_id()) > now() - interval '24 hours', 'day boundary is local midnight within the last 24 h');
reset role;


-- 0026: activity timeline visibility
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select count(*) from employee_activity(:'e_a')) >= 0, 'employees can see their own activity');
select t_denied(format($$select * from employee_activity(%L)$$, :'e_b'), 'employees cannot see a colleague''s activity');
reset role;
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_ok((select count(*) from employee_activity(:'e_a')) >= 0, 'HR can see an employee''s activity');
reset role;


-- ===========================================================================
-- Blocks 19–23
-- ===========================================================================
reset role; select set_config('request.jwt.claim.sub', '', false);
\set F '33333333-0000-0000-0000-0000000000f1'
insert into auth.users(id, email) values (:'F', 'field@vsm.test');
insert into employees(org_id, user_id, full_name, official_email, role, manager_id) values (:'org', :'F', 'Farah Field', 'field@vsm.test', 'EMPLOYEE', :'e_m');
select id as e_f from employees where user_id = :'F' \gset
insert into office_locations(org_id, name, latitude, longitude, radius_m) values (:'org', 'Meerut office', 28.984500, 77.706400, 150);
update attendance_settings set geofence_mode = 'ENFORCE', selfie_mode = 'OFF' where org_id = :'org';

-- Block 20: geofence, selfie path, offline window, review
select set_config('request.jwt.claim.sub', :'F', false); set role authenticated;
select t_denied($$select record_attendance_v2('CLOCK_IN','MOBILE', 28.6139, 77.2090, 20)$$, 'ENFORCE: clock-in 60 km away is refused');
select t_denied(format($$select record_attendance_v2('CLOCK_IN','MOBILE', 28.9846, 77.7065, 10, %L)$$, :'org' || '/' || :'e_a' || '/x.jpg'), 'cannot attach someone else''s selfie');
select t_denied($$select record_attendance_v2('CLOCK_IN','MOBILE', null, null, null, null, now() - interval '30 hours')$$, 'offline punch older than the window is refused');
select record_attendance_v2('CLOCK_IN','MOBILE', 28.9846, 77.7065, 10, :'org' || '/' || :'e_f' || '/in.jpg');
select t_ok((select inside_geofence and distance_m < 50 and office_id is not null and flag is null from attendance_events where employee_id = :'e_f' order by occurred_at desc limit 1), 'clock-in at the office is inside the geofence, unflagged');
reset role;
update attendance_settings set geofence_mode = 'WARN' where org_id = :'org';
update attendance_events set created_at = now() - interval '1 minute' where employee_id = :'e_f';
select set_config('request.jwt.claim.sub', :'F', false); set role authenticated;
select record_attendance_v2('CLOCK_OUT','MOBILE', 28.6139, 77.2090, 30);
select t_ok((select flag like 'Outside Meerut office%' and inside_geofence = false from attendance_events where employee_id = :'e_f' order by occurred_at desc, created_at desc limit 1), 'WARN: punch away from office is saved but flagged');
select id as flagged from attendance_events where employee_id = :'e_f' and flag is not null order by occurred_at desc, created_at desc limit 1 \gset
select t_denied(format($$select review_punch(%L)$$, :'flagged'), 'nobody reviews their own flagged punch');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select review_punch(:'flagged', 'Client visit, approved');
reset role;
select t_ok((select reviewed_by = :'e_m' from attendance_events where id = :'flagged'), 'the manager can review a flagged punch in their team');
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_denied(format($$select review_punch(%L)$$, :'flagged'), 'a colleague cannot review it');
select t_none($$select count(*) from storage.objects where bucket_id = 'attendance-selfies' and name like '%/' || current_setting('vsm.ef', true) || '/%'$$, 'selfies of others are not visible');
reset role;
select t_ok(distance_m(28.9845, 77.7064, 28.6139, 77.2090) between 55000 and 65000, 'distance helper: Meerut → Delhi ≈ 60 km');
update attendance_settings set geofence_mode = 'OFF' where org_id = :'org';

-- Block 21: statutory & bank details
insert into employee_statutory(employee_id, org_id, pan, uan, bank_account_no, bank_ifsc, bank_account_holder)
values (:'e_a', :'org', 'ABCDE1234F', '100200300400', '123456789012', 'HDFC0001234', 'Aman A');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select count(*) from employee_statutory) = 1, 'employees see only their own bank and tax details');
select t_denied(format($$update employee_statutory set bank_account_no = '999999999999' where employee_id = %L$$, :'e_a'), 'employees cannot change their own bank account');
select t_none('select count(*) from payroll_statutory_settings', 'employees do not see statutory settings');
select t_denied($$select access_token_enc from calendar_provider_connections$$, 'Google tokens are never readable from the app');
reset role;
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((select count(*) from employee_statutory) = 0, 'colleagues cannot see someone else''s bank details');
reset role;
select t_denied($$insert into employee_statutory(employee_id, org_id, pan) values ((select id from employees where official_email='b@vsm.test'), (select id from organizations where slug='vsm-growth'), 'BAD')$$, 'invalid PAN is rejected');
select t_ok((select pf_wage_ceiling = 25000 and esi_wage_limit = 21000 and standard_deduction = 75000 from payroll_statutory_settings where org_id = :'org'), 'statutory defaults: PF ceiling 25,000 · ESI 21,000 · std deduction 75,000');

-- Block 23: VSM Scholars
update employees set designation = 'Course Counsellor' where id = :'e_b';
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_none('select count(*) from scholar_students', 'regular employees do not see students');
reset role;
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok(has_perm('scholars.manage') and not has_perm('scholars.fees'), 'the Course Counsellor post grants scholars.manage, not fees');
insert into scholar_students(org_id, full_name, phone, source, interested_course_id)
values (:'org', 'Riya Student', '9876500001', 'INSTAGRAM', (select id from scholar_courses where org_id = :'org' and code = 'DM'));
reset role;
select id as stu from scholar_students where phone = '9876500001' \gset
insert into scholar_batches(org_id, course_id, name, trainer_id, starts_on) values (:'org', (select id from scholar_courses where org_id=:'org' and code='DM'), 'DM-Jan-27', :'e_m', current_date) returning id as batch \gset
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
insert into scholar_enrollments(org_id, student_id, batch_id, fee_total) values (:'org', :'stu', :'batch', 25000) returning id as enr \gset
insert into scholar_fee_payments(org_id, enrollment_id, amount, due_on) values (:'org', :'enr', 25000, current_date) returning id as fee \gset
select t_denied(format($$insert into scholar_fee_payments(org_id, enrollment_id, amount, due_on, status, paid_on, method, receipt_no, confirmed_by) values (%L,%L,1,current_date,'PAID',current_date,'CASH','X',%L)$$, :'org', :'enr', :'e_b'), 'counsellors cannot record a payment as paid directly');
select t_denied(format($$select scholar_confirm_payment(%L,'UPI','UTR123')$$, :'fee'), 'counsellors cannot confirm fees');
select t_ok((select stage from scholar_students where id = :'stu') = 'ENROLLED', 'enrolling moves the student to ENROLLED');
reset role;
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select t_denied(format($$select scholar_issue_certificate(%L)$$, :'enr'), 'no certificate while fees are due');
select t_denied(format($$select scholar_confirm_payment(%L,'UPI','')$$, :'fee'), 'UPI payment needs a reference');
select t_ok((select receipt_no ~ '^VSMS-\d{4}-\d{5}$' from scholar_confirm_payment(:'fee','UPI','UTR123456')), 'confirmed fee gets a sequential receipt number');
select verify_code as vcode from scholar_issue_certificate(:'enr', 'A') \gset
reset role;
select set_config('request.jwt.claim.sub', '', false); set role anon;
select t_ok((select status = 'VALID' and student_name = 'Riya Student' and course = 'Digital Marketing' from verify_certificate(:'vcode')), 'anyone can verify a certificate by its QR code');
select t_ok((select count(*) from verify_certificate('not-a-code')) = 0, 'bad codes reveal nothing');
select t_none('select count(*) from scholar_students', 'anon cannot list students');
reset role;
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select scholar_revoke_certificate((select id from scholar_certificates where verify_code = :'vcode'), 'Issued in error');
reset role;
select t_ok((select status from verify_certificate(:'vcode')) = 'REVOKED', 'revoked certificates show as REVOKED');
update designations set grants = grants || array['payroll.manage'] where org_id = :'org' and title = 'Course Counsellor';
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok(not has_perm('payroll.manage'), 'a post can never grant a sensitive permission');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_ok((select count(*) from scholar_students) = 1, 'trainers see students of their own batches');
reset role;
select set_config('request.jwt.claim.sub', '', false);

-- Blocks 25–27
-- ===========================================================================
-- Block 25: OKRs
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$insert into okr_objectives(org_id,title,level,owner_id,period_start,period_end,created_by) values (%L,'Grow revenue 30%%','COMPANY',%L,'2027-01-01','2027-03-31',%L)$$, :'org', :'e_a', :'e_a'), 'employees cannot create company OKRs');
insert into okr_objectives(org_id,title,level,owner_id,period_start,period_end,created_by)
values (:'org','Ship 20 SEO audits','PERSONAL',:'e_a','2027-01-01','2027-03-31',:'e_a') returning id as obj_a \gset
insert into okr_key_results(org_id, objective_id, title, start_value, target_value, owner_id) values (:'org', :'obj_a', 'Audits shipped', 0, 20, :'e_a') returning id as kr_a \gset
select okr_checkin(:'kr_a', 5, 'ON_TRACK', 'Week 2');
select t_ok(okr_objective_progress(:'obj_a') = 25, 'check-in moves the key result and objective progress (5/20 = 25%)');
select t_ok(okr_kr_progress(100, 60, 80) = 50, 'lower-is-better key results progress correctly');
reset role;
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((select count(*) from okr_objectives where id = :'obj_a') = 0, 'a colleague cannot see someone else''s personal OKR');
select t_denied(format($$select okr_checkin(%L, 20, 'ON_TRACK')$$, :'kr_a'), 'a colleague cannot check in on someone else''s key result');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_ok((select count(*) from okr_objectives where id = :'obj_a') = 1, 'the manager sees their report''s personal OKR');
reset role;
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
insert into okr_objectives(org_id,title,level,owner_id,period_start,period_end,created_by)
values (:'org','Become the #1 agency in Meerut','COMPANY',:'e_s','2027-01-01','2027-03-31',:'e_s') returning id as obj_c \gset
reset role;
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((select count(*) from okr_objectives where id = :'obj_c') = 1, 'company OKRs are visible to everyone');
reset role;

-- Block 25: KPIs
select set_config('request.jwt.claim.sub', '', false);
select t_ok((select count(*) from kpi_definitions k join designations d on d.id = k.designation_id where k.org_id = :'org' and d.title = 'SEO Executive') >= 4, 'KPIs are seeded from each post''s KPI list');
select t_ok((select source from kpi_definitions k join designations d on d.id = k.designation_id where k.org_id = :'org' and d.title = 'Course Counsellor' and k.name = 'Admissions') = 'SCHOLAR_ADMISSIONS', 'counsellor admissions are calculated automatically');
update scholar_students set counsellor_id = :'e_b' where id = :'stu'; -- the app sets this on every new student
select kpi_refresh(:'org') as kpi_n \gset
select t_ok((select value from kpi_values v join kpi_definitions k on k.id = v.kpi_id where v.employee_id = :'e_b' and k.name = 'Admissions') = 1, 'auto KPI counts the enrolment Bhavna made this month');
select k.id as kpi_manual from kpi_definitions k join designations d on d.id = k.designation_id where k.org_id = :'org' and d.title = 'Course Counsellor' and k.source = 'MANUAL' limit 1 \gset
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_denied(format($$select kpi_refresh(%L)$$, :'org'), 'employees cannot recalculate KPIs');
select t_denied(format($$insert into kpi_values(org_id,kpi_id,employee_id,period_month,value,source,entered_by) values (%L,%L,%L,date_trunc('month',current_date)::date,99,'AUTO',%L)$$, :'org', :'kpi_manual', :'e_b', :'e_b'), 'nobody can write an AUTO value by hand');
insert into kpi_values(org_id,kpi_id,employee_id,period_month,value,entered_by) values (:'org', :'kpi_manual', :'e_b', date_trunc('month',current_date)::date, 3, :'e_b') returning id as kv \gset
select t_denied(format($$select kpi_verify(%L)$$, :'kv'), 'nobody verifies their own KPI');
reset role;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select count(*) from kpi_values where employee_id = :'e_b') = 0, 'colleagues cannot see each other''s KPI values');
select t_denied(format($$select kpi_verify(%L)$$, :'kv'), 'a colleague cannot verify it');
reset role;
select set_config('request.jwt.claim.sub', :'O', false); set role authenticated;
select kpi_verify(:'kv');
select t_denied(format($$update kpi_values set value = 50 where id = %L$$, :'kv'), 'verified KPI values are locked');
reset role;

-- Block 25: 360° reviews
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$insert into review_cycles(org_id,name,period_start,period_end,created_by) values (%L,'Q1 2027','2027-01-01','2027-03-31',%L)$$, :'org', :'e_a'), 'employees cannot create review cycles');
reset role;
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
insert into review_cycles(org_id,name,period_start,period_end,created_by,peers_per_person) values (:'org','Q1 2027 360','2027-01-01','2027-03-31',:'e_h',2) returning id as cyc \gset
select review_cycle_open(:'cyc') > 0 as opened \gset
reset role;
select t_ok((select count(*) from review_assignments where cycle_id = :'cyc' and subject_id = :'e_a' and relation in ('SELF','MANAGER')) = 2, 'cycle creates self + manager reviews');
select t_ok((select count(*) from review_assignments where cycle_id = :'cyc' and subject_id = :'e_m' and relation = 'REPORT' and reviewer_id = :'e_a') = 1, 'reports review their manager (upward feedback)');
select id as ra_self from review_assignments where cycle_id = :'cyc' and subject_id = :'e_a' and relation = 'SELF' \gset
select id as ra_mgr from review_assignments where cycle_id = :'cyc' and subject_id = :'e_a' and relation = 'MANAGER' \gset
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$select review_submit(%L, '{"quality":5}', 'Great', null)$$, :'ra_self'), 'every question must be rated 1–5');
select review_submit(:'ra_self', '{"quality":4,"ownership":4,"communication":3,"teamwork":5,"growth":4}', 'Consistent audits', 'Speak up more');
select t_denied(format($$select review_submit(%L, '{"quality":1,"ownership":1,"communication":1,"teamwork":1,"growth":1}', 'x x x', null)$$, :'ra_mgr'), 'nobody can fill the manager''s form about themselves');
select t_ok((select count(*) from review_assignments) = (select count(*) from review_assignments where reviewer_id = :'e_a'), 'reviewers see only their own forms');
select t_denied(format($$select review_summary(%L, %L)$$, :'cyc', :'e_a'), 'the subject cannot see their summary while the cycle is open');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select review_submit(:'ra_mgr', '{"quality":5,"ownership":4,"communication":4,"teamwork":4,"growth":5}', 'Owns client audits end to end', null);
select t_ok((review_summary(:'cyc', :'e_a') -> 'by_relation' -> 'MANAGER' ->> 'quality')::numeric = 5, 'the manager sees the summary for their report');
reset role;
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_denied(format($$select review_summary(%L, %L)$$, :'cyc', :'e_a'), 'colleagues cannot see someone else''s 360 summary');
reset role;
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select review_cycle_close(:'cyc');
reset role;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((review_summary(:'cyc', :'e_a') ->> 'responses')::int = 2, 'after closing, the subject sees their own summary');
reset role;

-- Block 25: training records
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
insert into training_records(org_id, employee_id, title, provider, kind, status, started_on, completed_on, hours, created_by)
values (:'org', :'e_a', 'Google Analytics 4 certification', 'Google Skillshop', 'CERTIFICATION', 'COMPLETED', current_date - 10, current_date, 12, :'e_a') returning id as tr \gset
select t_denied(format($$select training_verify(%L)$$, :'tr'), 'nobody verifies their own training');
reset role;
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((select count(*) from training_records where employee_id = :'e_a') = 0, 'colleagues cannot see each other''s training');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select training_verify(:'tr');
reset role;
select t_ok((select verified_by = :'e_m' from training_records where id = :'tr'), 'the manager verifies completed training');

-- Block 26: AI assistant
select set_config('request.jwt.claim.sub', '', false);
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((ai_quota() ->> 'allowed')::boolean = false and ai_quota() ->> 'reason' like '%switched off%', 'AI is off until an admin enables it');
select t_denied($$update ai_settings set enabled = true$$, 'employees cannot switch the AI on');
select t_denied($$insert into ai_usage(org_id, employee_id, feature, model) values (current_org_id(), current_employee_id(), 'ASK', 'x')$$, 'usage rows cannot be written directly');
reset role;
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
update ai_settings set enabled = true, per_user_daily_requests = 2 where org_id = :'org';
reset role;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((ai_quota() ->> 'allowed')::boolean, 'once enabled, employees with ai.use can ask');
select ai_record_usage('ASK', 'claude-sonnet-5-5', 1200, 300, 2, true);
select ai_record_usage('ASK', 'claude-sonnet-5-5', 900, 200, 0, true);
select t_ok((ai_quota() ->> 'allowed')::boolean = false and ai_quota() ->> 'reason' like '%today%', 'the per-person daily limit is enforced');
reset role;
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((select count(*) from ai_usage) = 0, 'people see only their own AI usage');
reset role;

-- Block 27: reports
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$select report_data(%L, 'PNL_MONTHLY', '2026-11-01', '2026-11-30')$$, :'org'), 'employees cannot run the P&L report');
select t_denied(format($$select report_request('ATTENDANCE_SUMMARY', 'XLSX', '2026-11-01', '2026-11-30')$$), 'employees cannot request the attendance report');
select t_denied(format($$select accountant_pack(%L, '2026-11-01', '2026-11-30')$$, :'org'), 'employees cannot download the accountant pack');
select t_denied(format($$insert into report_schedules(org_id,name,report_type,frequency,recipients,created_by) values (%L,'Daily P&L','PNL_MONTHLY','DAILY',array[%L]::uuid[],%L)$$, :'org', :'e_a', :'e_a'), 'employees cannot schedule reports');
reset role;
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_ok((report_data(:'org', 'ATTENDANCE_SUMMARY', current_date - 7, current_date) -> 'columns' ->> 0) = 'Employee ID', 'HR can run the attendance summary');
select t_denied(format($$insert into report_schedules(org_id,name,report_type,frequency,recipients,created_by) values (%L,'Monthly P&L','PNL_MONTHLY','MONTHLY',array[%L]::uuid[],%L)$$, :'org', :'e_h', :'e_h'), 'HR cannot schedule a finance report they cannot see');
insert into report_schedules(org_id,name,report_type,format,frequency,weekday,hour_local,recipients,created_by)
values (:'org','Weekly attendance','ATTENDANCE_SUMMARY','XLSX','WEEKLY',1,9,array[:'e_h', :'e_a']::uuid[],:'e_h') returning id as sched \gset
select t_ok((select extract(isodow from next_run_at at time zone 'Asia/Kolkata') = 1 and extract(hour from next_run_at at time zone 'Asia/Kolkata') = 9 from report_schedules where id = :'sched'), 'weekly schedule lands on Monday 09:00 IST');
reset role;
select set_config('request.jwt.claim.sub', '', false);
select t_ok((select p_start = '2026-11-16' and p_end = '2026-11-22' from report_period('WEEKLY', '2026-11-23 03:30+00', 'Asia/Kolkata')), 'a Monday run covers last Monday–Sunday');
select t_ok((select p_start = '2026-10-01' and p_end = '2026-10-31' from report_period('MONTHLY', '2026-11-01 03:30+00', 'Asia/Kolkata')), 'a monthly run covers the previous calendar month');
update report_schedules set next_run_at = now() - interval '1 minute' where id = :'sched';
select claim_due_reports(10) as claimed \gset
select t_ok(:claimed = 1 and (select next_run_at > now() from report_schedules where id = :'sched'), 'the scheduler queues due reports and moves the next run forward');
select id as run from report_runs where schedule_id = :'sched' \gset
select t_ok(report_run_finished(:'run', true, :'org' || '/' || :'run' || '.xlsx', 7, null) = 1, 'only recipients who still hold the permission are notified (Aman is skipped)');
select t_ok((select count(*) from email_outbox where template = 'report.ready' and payload ->> 'run_id' = :'run' and payload::text !~ '[0-9]{4,}\.[0-9]{2}') = 1, 'the report email carries a link, not figures');
select t_ok((report_data(:'org', 'PNL_MONTHLY', '2026-11-01', '2026-11-30') -> 'rows' -> -1 ->> 0) = 'Result', 'P&L ends with the operating result line (service role)');
select t_ok(jsonb_array_length(accountant_pack(:'org', '2026-11-01', '2026-11-30') -> 'Payroll totals') >= 1, 'accountant pack builds all sheets');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select count(*) from report_runs) = 0, 'employees cannot list report files they have no right to');
reset role;
select set_config('request.jwt.claim.sub', '', false);

-- 0035: owners, who can add whom, groups, KYC, profile cards
-- ===========================================================================
reset role; select set_config('request.jwt.claim.sub', '', false);
select id as e_d2 from employees where official_email = 'admin@vsm.test' \gset
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_denied(format($$update employees set is_owner = true where id = %L$$, :'e_d2'), 'only the Super Admin can choose the co-owner');
reset role;
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
update employees set is_owner = true where id = :'e_d2';
select t_denied(format($$update employees set is_owner = true where id = %L$$, :'e_h'), 'a co-owner must be an Admin');
reset role;
\set D3 '11111111-0000-0000-0000-0000000000d3'
insert into auth.users(id, email) values (:'D3', 'admin3@vsm.test');
insert into employees(org_id, user_id, full_name, official_email, role) values (:'org', :'D3', 'Third Admin', 'admin3@vsm.test', 'ADMIN');
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select t_denied($$update employees set is_owner = true where official_email = 'admin3@vsm.test'$$, 'there can only be 2 owners');
reset role;
select set_config('request.jwt.claim.sub', :'D', false); set role authenticated;
select t_ok(has_perm('payroll.manage') and has_perm('kyc.verify') and (my_context() ->> 'is_owner')::boolean and my_context() -> 'permissions' ? '*', 'the co-owner has full access like the Super Admin');
reset role;

-- Who can add whom
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$insert into employees(org_id, full_name, official_email, role) values (%L, 'Nope', 'nope@vsm.test', 'INTERN')$$, :'org'), 'employees cannot add anyone');
select t_denied(format($$delete from employees where id = %L$$, :'e_b'), 'employees cannot delete anyone');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
insert into employees(org_id, full_name, official_email, role, manager_id, designation) values (:'org', 'Sonu SEO', 'sonu@vsm.test', 'EMPLOYEE', :'e_m', 'SEO Executive');
reset role;
select t_ok((select count(*) from kyc_profiles k join employees e on e.id = k.employee_id where e.official_email = 'sonu@vsm.test') = 1, 'a manager adds an executive to their own team; KYC form is created');
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_denied(format($$insert into employees(org_id, full_name, official_email, role, manager_id) values (%L, 'Other', 'other1@vsm.test', 'EMPLOYEE', %L)$$, :'org', :'e_o'), 'managers can only add people who report to them');
select t_denied(format($$insert into employees(org_id, full_name, official_email, role, manager_id) values (%L, 'Lead', 'lead2@vsm.test', 'TEAM_LEAD', %L)$$, :'org', :'e_m'), 'managers cannot add managers');
select t_denied(format($$delete from employees where official_email = 'sonu@vsm.test'$$), 'managers cannot delete people either');
reset role;
select t_ok((select count(*) from chat_messages m join chat_channels c on c.id = m.channel_id where c.channel_type = 'DIRECT' and m.author_id = :'e_m'
             and m.body like '%KYC%' and exists (select 1 from chat_channel_members x join employees e on e.id = x.employee_id where x.channel_id = c.id and e.official_email = 'sonu@vsm.test')) = 1,
  'new joiners get an automatic chat message asking for KYC');
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
insert into employees(org_id, full_name, official_email, role) values (:'org', 'Mona Manager', 'mona@vsm.test', 'DEPARTMENT_MANAGER');
select t_ok((select count(*) from employees where official_email = 'mona@vsm.test') = 1, 'HR Manager adds a manager');
select t_denied(format($$insert into employees(org_id, full_name, official_email, role) values (%L, 'Big', 'big@vsm.test', 'ADMIN')$$, :'org'), 'HR Manager cannot add an Admin');
select t_denied(format($$insert into employees(org_id, full_name, official_email, role, is_owner) values (%L, 'Own', 'own@vsm.test', 'EMPLOYEE', true)$$, :'org'), 'nobody adds an owner');
reset role;
insert into designations(org_id, title, grants) values (:'org', 'HR Executive', array['people.onboard','people.view_all']) on conflict do nothing;
update designations set grants = array['people.onboard','people.view_all'] where org_id = :'org' and title = 'HR Executive';
update employees set designation = 'HR Executive' where id = :'e_f';
select set_config('request.jwt.claim.sub', :'F', false); set role authenticated;
insert into employees(org_id, full_name, official_email, role) values (:'org', 'Isha Intern', 'isha@vsm.test', 'INTERN');
select t_ok((select count(*) from employees where official_email = 'isha@vsm.test') = 1, 'the HR post onboards interns and executives');
select t_denied(format($$insert into employees(org_id, full_name, official_email, role) values (%L, 'Mgr', 'mgr9@vsm.test', 'TEAM_LEAD')$$, :'org'), 'the HR post cannot add managers');
select t_ok(not has_perm('kyc.verify'), 'a post can never grant KYC access');
reset role;
update employees set designation = null where id = :'e_f';

-- Owners & admins are in every group
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
insert into chat_channels(org_id, name, channel_type, created_by) values (:'org', 'SEO war room', 'GROUP', :'e_m') returning id as grp \gset
reset role;
select t_ok((select count(*) from chat_channel_members where channel_id = :'grp' and employee_id in (:'e_s', :'e_d2')) = 2, 'Super Admin and co-owner join every new group automatically');

-- Profile card
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((employee_card(:'e_s') ->> 'full_name') is not null and employee_card(:'e_s') ->> 'salary' is null, 'anyone can open a colleague''s basic profile card');
reset role;

-- KYC flow (Aman)
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
update kyc_profiles set date_of_birth = '1999-05-01', father_name = 'R A', personal_phone = '9876543210', current_address = 'Meerut',
  permanent_address = 'Meerut', emergency_name = 'Mother', emergency_relation = 'Mother', emergency_phone = '9876543211',
  pan = 'ABCDE1234F', aadhaar_last4 = '1234', bank_account_holder = 'Aman A', bank_account_no = '123456789012', bank_ifsc = 'HDFC0001234'
 where employee_id = :'e_a';
select t_denied($$update kyc_profiles set status = 'VERIFIED'$$, 'employees cannot mark their own KYC verified');
select t_denied($$select kyc_submit()$$, 'submit is refused while documents/declaration are missing');
insert into kyc_documents(org_id, employee_id, doc_type, storage_path, original_name, mime_type, size_bytes)
select :'org', :'e_a', d, :'org' || '/' || :'e_a' || '/' || lower(d) || '.pdf', lower(d) || '.pdf', 'application/pdf', 1000 from unnest(kyc_required_docs()) d;
select t_denied(format($$insert into kyc_documents(org_id, employee_id, doc_type, storage_path, original_name, mime_type, size_bytes) values (%L,%L,'PAN','x/y/z.pdf','z.pdf','application/pdf',10)$$, :'org', :'e_b'), 'nobody uploads into someone else''s KYC');
select t_denied($$delete from kyc_documents$$, 'employees cannot delete uploaded documents');
update kyc_profiles set declaration_accepted = true where employee_id = :'e_a';
select kyc_submit();
select t_ok((select status from kyc_profiles where employee_id = :'e_a') = 'SUBMITTED', 'complete KYC can be submitted');
select t_denied($$update kyc_profiles set pan = 'ZZZZZ9999Z'$$, 'submitted KYC is locked for the employee');
reset role;
update kyc_profiles set pan = pan where employee_id = :'e_a';
select t_ok((select pan from kyc_profiles where employee_id = :'e_a') = 'ABCDE1234F', 'the locked PAN did not change');
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((select count(*) from kyc_profiles where employee_id = :'e_a') = 0, 'colleagues cannot see KYC');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_ok((select count(*) from kyc_documents where employee_id = :'e_a') = 0, 'managers cannot see KYC documents');
reset role;
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_denied(format($$select kyc_review(%L, 'VERIFIED')$$, :'e_a'), 'HR must verify each document before the KYC');
select kyc_review_document(id, 'VERIFIED') from kyc_documents where employee_id = :'e_a';
select kyc_review(:'e_a', 'VERIFIED', 'All good');
reset role;
select t_ok((select status = 'VERIFIED' and reviewed_by = :'e_h' from kyc_profiles where employee_id = :'e_a'), 'HR verifies the KYC');
select t_ok((select pan is not null and bank_ifsc is not null from employee_statutory where employee_id = :'e_a'), 'verified PAN and bank details reach payroll');
insert into kyc_profiles(employee_id, org_id) values (:'e_h', :'org') on conflict do nothing;
insert into kyc_documents(org_id, employee_id, doc_type, storage_path, original_name, mime_type, size_bytes)
values (:'org', :'e_h', 'PAN', :'org' || '/' || :'e_h' || '/pan.pdf', 'pan.pdf', 'application/pdf', 100);
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_denied(format($$select kyc_review_document(id, 'VERIFIED') from kyc_documents where employee_id = %L limit 1$$, :'e_h'), 'HR cannot verify their own KYC');
reset role;

-- Employees cannot delete company records: try every table as an employee, roll each attempt back.
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
do $$
declare r record; n int; hits text[] := '{}';
begin
  for r in select c.relname from pg_class c join pg_namespace s on s.oid = c.relnamespace
            where s.nspname = 'public' and c.relkind = 'r' and c.relname not like '\_%' order by 1 loop
    begin
      execute format('delete from public.%I', r.relname);
      get diagnostics n = row_count;
      raise exception 'deleted:%', n;
    exception when others then
      if sqlerrm like 'deleted:%' and split_part(sqlerrm, ':', 2)::int > 0 then hits := hits || (r.relname || '(' || split_part(sqlerrm, ':', 2) || ')'); end if;
    end;
  end loop;
  perform t_ok(not exists (select 1 from unnest(hits) h where split_part(h, '(', 1) not in ('notification_preferences','push_subscriptions','whatsapp_optins')),
    'employees can delete nothing except their own notification/push/WhatsApp settings: ' || array_to_string(hits, ', '));
end $$;
reset role;
select set_config('request.jwt.claim.sub', '', false);

-- 0036: duplicate lookup names the existing person, only for people who can add employees
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_ok((find_employee_conflict('SONU@vsm.test', '') ->> 'full_name') = 'Sonu SEO' and (find_employee_conflict('SONU@vsm.test', '') ->> 'field') = 'email', 'adding a duplicate email names who already has it');
reset role;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok(find_employee_conflict('sonu@vsm.test', '') is null, 'people who cannot add employees learn nothing from the lookup');
reset role;
select set_config('request.jwt.claim.sub', '', false);

-- 0038: login lookup is server-only
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select t_denied($$select auth_login_for_email('a@vsm.test')$$, 'the login lookup cannot be called from the app, even by the Super Admin');
reset role;
select set_config('request.jwt.claim.sub', '', false);
select t_ok((auth_login_for_email('A@VSM.TEST') ->> 'employee_name') = 'Aman A', 'the server finds an existing login by email (case-insensitive)');

-- 0039: any file type, delivered ticks
select t_ok((select allowed_mime_types is null and file_size_limit >= 52428800 from storage.buckets where id = 'chat-files'), 'chat files: any type, at least 50 MB');
select t_ok(not exists (select 1 from pg_constraint where conrelid = 'chat_attachments'::regclass and pg_get_constraintdef(oid) ilike '%application/zip%'), 'no file-type whitelist left on chat attachments');
select t_denied($$insert into chat_attachments(org_id, channel_id, message_id, uploaded_by, storage_path, file_name, mime_type, file_size) values (gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), 'x', 'big.mov', 'video/quicktime', 60000000)$$, 'files over 50 MB are refused');
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select chat_mark_delivered();
reset role;
select t_ok((select count(*) from chat_channel_members where employee_id = :'e_b' and last_delivered_at > now() - interval '1 minute') = (select count(*) from chat_channel_members where employee_id = :'e_b'), 'opening the app marks your chats delivered');
select set_config('request.jwt.claim.sub', '', false);

-- 0040: salary day, team tasks, unread chat reminder emails
-- Salary day
select t_ok(default_salary_day('2027-01-01') = 8 and default_salary_day('2026-11-28') = 5, 'salary day defaults to joining date + 7 days');
select t_ok(next_salary_date(31, '2027-02-10') = '2027-02-28' and next_salary_date(8, '2026-11-24') = '2026-12-08', 'next salary date clamps to short months');
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
insert into employees(org_id, full_name, official_email, role, joining_date, salary_day) values (:'org', 'Pay Day', 'payday@vsm.test', 'EMPLOYEE', '2027-01-01', 15);
insert into employees(org_id, full_name, official_email, role, joining_date) values (:'org', 'Auto Day', 'autoday@vsm.test', 'EMPLOYEE', '2027-01-01');
reset role;
select t_ok((select salary_day from employees where official_email = 'payday@vsm.test') = 15, 'HR can set a custom salary day when adding someone');
select t_ok((select salary_day from employees where official_email = 'autoday@vsm.test') = 8, 'left blank, the salary day is joining + 7 days (1 Jan → 8th)');
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
insert into employees(org_id, full_name, official_email, role, manager_id, joining_date, salary_day) values (:'org', 'Mgr Pick', 'mgrpick@vsm.test', 'EMPLOYEE', :'e_m', '2027-01-01', 2);
reset role;
select t_ok((select salary_day from employees where official_email = 'mgrpick@vsm.test') = 8, 'only HR/payroll choose a custom salary day; managers get the default');
update employees set joining_date = '2027-03-10' where official_email = 'autoday@vsm.test';
select t_ok((select salary_day from employees where official_email = 'autoday@vsm.test') = 8, 'the saved salary date stays fixed when the joining date is corrected');
select id as e_pay from employees where official_email = 'payday@vsm.test' \gset
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_denied(format($$update employees set salary_day = 20 where id = %L$$, :'e_pay'), 'managers cannot change a salary date');
reset role;
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
update employees set salary_day = 20 where id = :'e_pay';
reset role;
select t_ok((select salary_day from employees where id = :'e_pay') = 20, 'the HR Manager can change a salary date');
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
update employees set salary_day = 21 where id = :'e_pay';
reset role;
select t_ok((select salary_day from employees where id = :'e_pay') = 21, 'the Super Admin can change a salary date');

-- Team tasks
insert into org_teams(org_id, name, lead_employee_id, created_by) values (:'org', 'SEO Test Squad', :'e_m', :'e_s') returning id as seo \gset
insert into org_team_members(org_id, team_id, employee_id, member_role) values (:'org', :'seo', :'e_m', 'LEAD'), (:'org', :'seo', :'e_a', 'MEMBER'), (:'org', :'seo', :'e_f', 'MEMBER');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$select create_team_task(%L, 'EACH', 'x x', null, 'MEDIUM', null, null, null)$$, :'seo'), 'employees cannot give work to a team');
reset role;
select set_config('request.jwt.claim.sub', :'O', false); set role authenticated;
select t_denied(format($$select create_team_task(%L, 'EACH', 'x x', null, 'MEDIUM', null, null, null)$$, :'seo'), 'a lead of another team cannot give work to this team');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_ok(create_team_task(:'seo', 'EACH', 'Monthly SEO audit', null, 'HIGH', null, 2, null) = 2, 'the team lead gives a copy to each member');
select create_team_task(:'seo', 'SHARED', 'Fix client GMB listing', null, 'MEDIUM', null, null, null);
reset role;
select id as shared from tasks where title = 'Fix client GMB listing' \gset
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select count(*) from tasks where id = :'shared') = 1, 'team members see the shared task in the pool');
select claim_team_task(:'shared');
select t_denied(format($$select claim_team_task(%L)$$, :'shared'), 'a claimed task cannot be claimed again');
reset role;
select t_ok((select assignee_id = :'e_a' from tasks where id = :'shared'), 'the first member to claim owns it');
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((select count(*) from tasks where id = :'shared') = 0, 'people outside the team do not see its tasks');
reset role;
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_ok(create_team_task(:'seo', 'EACH', 'Submit appraisal form', null, 'LOW', null, null, null) = 3, 'HR can give work to any team');
reset role;

-- Unread chat reminders
select set_config('request.jwt.claim.sub', '', false);
insert into chat_channels(org_id, name, channel_type, direct_key, created_by) values (:'org', 'Direct message', 'DIRECT', 'rem-test', :'e_m') returning id as dmc \gset
insert into chat_channel_members(channel_id, employee_id) values (:'dmc', :'e_m'), (:'dmc', :'e_b') on conflict do nothing;
insert into chat_messages(org_id, channel_id, author_id, body, created_at) values (:'org', :'dmc', :'e_m', 'Old one', now() - interval '3 hours');
select t_ok(chat_send_unread_reminders(2) >= 1, 'messages unseen for 2+ hours trigger a reminder');
select t_ok((select count(*) from email_outbox where template = 'chat.unread_reminder' and recipient_employee_id = :'e_b' and payload::text not like '%Old one%') = 1, 'the reminder email names the chat, never the message text');
select t_ok(chat_send_unread_reminders(2) = 0, 'no repeat email until new messages wait 2 hours');
update chat_channel_members set last_read_at = now() where channel_id = :'dmc' and employee_id = :'e_b';
insert into chat_messages(org_id, channel_id, author_id, body, created_at) values (:'org', :'dmc', :'e_m', 'Fresh', now() - interval '10 minutes');
select t_ok(chat_send_unread_reminders(2) = 0, 'messages waiting under 2 hours do not trigger an email');
insert into notification_preferences(org_id, employee_id, category, channel, mode) values (:'org', :'e_a', 'CHAT', 'EMAIL', 'MUTED')
  on conflict (employee_id, category, channel) do update set mode = 'MUTED';
insert into chat_messages(org_id, channel_id, author_id, body, created_at)
  select :'org', c.id, :'e_m', 'Hello SEO', now() - interval '3 hours' from chat_channels c where c.channel_type <> 'DIRECT' and exists (select 1 from chat_channel_members x where x.channel_id = c.id and x.employee_id = :'e_a') limit 1;
select chat_send_unread_reminders(2);
select t_ok(not exists (select 1 from email_outbox where template = 'chat.unread_reminder' and recipient_employee_id = :'e_a'), 'people who muted chat emails get no reminder');

-- 0041: assets & inventory
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$insert into assets(org_id, name, category) values (%L, 'MacBook Air', 'LAPTOP')$$, :'org'), 'employees cannot add assets');
reset role;
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
insert into assets(org_id, name, category, brand, serial_no) values (:'org', 'MacBook Air M3', 'LAPTOP', 'Apple', 'C02XYZ1') returning id as lap, asset_tag as lap_tag \gset
insert into assets(org_id, name, category, identifier) values (:'org', 'Jio SIM', 'SIM', '9876500099') returning id as sim \gset
insert into asset_financials(asset_id, org_id, purchase_date, purchase_cost, vendor) values (:'lap', :'org', '2026-10-01', 114900, 'Croma');
select t_ok(:'lap_tag' ~ '^AST-\d{4}$', 'new assets get an automatic AST-0001 style tag');
select t_denied(format($$insert into assets(org_id, name, category, serial_no) values (%L, 'Clone', 'LAPTOP', 'c02xyz1')$$, :'org'), 'the same serial number cannot be registered twice');
select t_denied(format($$update assets set current_holder_id = %L, status = 'ISSUED' where id = %L$$, :'e_a', :'lap'), 'the holder cannot be set by editing — use Issue');
select asset_issue(:'lap', :'e_a', 'NEW', null, 'For client edits');
select t_denied(format($$select asset_issue(%L, %L)$$, :'lap', :'e_b'), 'an issued asset cannot be issued again');
select asset_issue(:'sim', :'e_a');
reset role;
select t_ok((select status = 'ISSUED' and current_holder_id = :'e_a' from assets where id = :'lap'), 'issuing marks the asset ISSUED to that person');
select t_ok(exists (select 1 from notifications where recipient_id = :'e_a' and link = '/my-assets'), 'the employee is notified to confirm receipt');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select count(*) from my_assets()) = 2, 'employees see the kit they hold');
select t_none('select count(*) from asset_financials', 'employees never see purchase cost');
select t_denied(format($$select asset_return(%L, 'GOOD')$$, :'lap'), 'employees cannot check kit back in themselves');
select asset_acknowledge((select assignment_id from my_assets() where asset_id = :'lap'));
select t_ok((select acknowledged_at is not null from my_assets() where asset_id = :'lap'), 'the holder confirms receipt');
select asset_report_issue(:'lap', 'Battery drains in 2 hours');
select t_denied(format($$delete from assets where id = %L$$, :'lap'), 'assets cannot be deleted');
reset role;
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((select count(*) from assets where id = :'lap') = 0, 'colleagues cannot see kit issued to someone else');
select t_denied(format($$select asset_report_issue(%L, 'not mine')$$, :'lap'), 'only the holder can report a problem with it');
select t_denied(format($$select asset_acknowledge((select id from asset_assignments where asset_id = %L limit 1))$$, :'lap'), 'only the holder can confirm receipt');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_ok((select count(*) from assets where current_holder_id = :'e_a') = 2, 'managers see the kit their team holds');
reset role;
select t_ok(exists (select 1 from notifications where recipient_id = :'e_h' and dedupe_key like 'asset.issue_report:%'), 'asset managers are told about reported problems');
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_denied(format($$select asset_return(%L, 'DAMAGED', '')$$, :'lap'), 'a damaged return needs a note');
select asset_return(:'lap', 'DAMAGED', 'Cracked hinge');
reset role;
select t_ok((select status = 'IN_REPAIR' and current_holder_id is null from assets where id = :'lap'), 'a damaged return goes to repair');
select t_ok((select count(*) from asset_maintenance where asset_id = :'lap' and status = 'OPEN') = 2, 'a repair ticket is opened automatically');
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select asset_maintenance_update(id, 'DONE', 'Hinge replaced', 4500, 'Apple service') from asset_maintenance where asset_id = :'lap' and status = 'OPEN';
reset role;
select t_ok((select status = 'IN_STOCK' and condition = 'GOOD' from assets where id = :'lap'), 'closing every repair ticket returns the asset to stock');

-- Exit: kit must come back
insert into employees(org_id, full_name, official_email, role, joining_date) values (:'org', 'Kit Exit', 'kitexit@vsm.test', 'EMPLOYEE', '2026-01-01') returning id as e_kx \gset
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select asset_issue(:'lap', :'e_kx');
reset role;
update employees set status = 'NOTICE' where id = :'e_kx';
select t_ok((select count(*) from exit_clearance_items where employee_id = :'e_kx' and asset_id = :'lap' and category = 'IT') = 1, 'notice period adds an IT clearance item for each asset held');
select t_denied(format($$update employees set status = 'EXITED' where id = %L$$, :'e_kx'), 'nobody can be marked exited while holding company kit');
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select asset_return(:'lap', 'GOOD');
reset role;
select t_ok((select completed_at is not null from exit_clearance_items where employee_id = :'e_kx' and asset_id = :'lap'), 'returning the asset ticks its clearance item');
update employees set status = 'EXITED' where id = :'e_kx';
select t_ok((select status = 'EXITED' from employees where id = :'e_kx'), 'once kit is back the exit goes through');
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_denied(format($$select asset_issue(%L, %L)$$, :'lap', :'e_kx'), 'kit cannot be issued to someone who has left');
reset role;

-- 0043: platform-wide activity log, chat-report alerts, English KYC message
select t_ok((select count(*) from notifications n join employees e on e.id = n.recipient_id where n.link = '/settings/chat-moderation' and e.role = 'SUPER_ADMIN') >= 1, 'a reported chat message alerts the Super Admin');
select t_ok(exists (select 1 from notifications where recipient_id = :'e_h' and link = '/settings/chat-moderation'), 'a reported chat message alerts the moderators');
select t_ok(exists (select 1 from notifications where recipient_id = :'e_a' and title = 'Your chat report was reviewed'), 'the reporter hears back when the report is reviewed');
select t_ok(exists (select 1 from audit_events where action = 'chat_messages.created' and actor_employee_id is not null), 'sending a chat message is logged (who and where)');
select t_ok(not exists (select 1 from audit_events where action like 'chat_messages.%' and metadata::text ilike '%body%'), 'message text is never copied into the log');
select t_ok(exists (select 1 from audit_events where action = 'tasks.updated' and metadata ? 'changed'), 'edits record which fields changed');
select t_ok(exists (select 1 from audit_events where action = 'leads.created'), 'CRM leads are logged');
select t_ok(exists (select 1 from audit_events where action = 'attendance_events.created'), 'clock-ins are logged');
select t_ok(not exists (select 1 from audit_events where action like 'salary_structures.%' and metadata::text ~ '"(ctc|basic|gross|net)'), 'salary amounts never appear in the log');
select t_ok((select count(*) from audit_events where action = 'employees.created') = 0, 'tables with their own audit trail are not logged twice');
select t_ok(exists (select 1 from audit_events where metadata->>'source' = 'system'), 'database-side activity is labelled System');
select set_config('request.jwt.claim.sub', '', false);
select set_config('request.jwt.claims', '{"role":"service_role"}', false);
insert into email_outbox(org_id, to_email, template, payload, dedupe_key) values (:'org', 'log-test@vsm.test', 'employee.welcome', '{}', 'log-test-1');
select set_config('request.jwt.claims', '', false);
select t_ok(exists (select 1 from audit_events where action = 'email_outbox.created' and metadata->>'source' = 'integration'), 'integration / cron activity is labelled Integration');
select audit_auth_event('auth.sign_in_failed', 'A@VSM.TEST', '10.0.0.1', 'wrong password');
select t_ok(exists (select 1 from audit_events where action = 'auth.sign_in_failed' and entity_id = :'e_a'), 'failed sign-ins are logged against the account');
select audit_auth_event('auth.sign_in_failed', 'nobody@nowhere.test');
select t_ok(not exists (select 1 from audit_events where action = 'auth.sign_in_failed' and metadata::text like '%nowhere%'), 'unknown emails are not logged');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_none('select count(*) from audit_events', 'employees cannot read the activity log');
select t_denied($$select audit_auth_event('auth.sign_in', 'a@vsm.test')$$, 'the app user cannot forge sign-in events');
select t_denied($$insert into audit_events(org_id, action, entity) select org_id, 'fake', 'x' from employees limit 1$$, 'nobody can write log rows directly');
reset role;
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select t_ok((select count(distinct coalesce(actor_employee_id::text, 'system')) from audit_events) >= 3, 'the Super Admin sees everyone''s activity, not just their own');
reset role;
select t_ok(exists (select 1 from pg_proc where proname = 'kyc_send_request' and prosrc like '%welcome to VSM!%' and prosrc not like '%kar do%'), 'the KYC request chat message is in English');

-- 0044: archived chats stay readable; restore; 10 GB files
select t_ok((select file_size_limit = 10737418240 from storage.buckets where id = 'chat-files'), 'chat files can be up to 10 GB');
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select archive_chat_channel(:'dmc');
select t_ok((select count(*) from chat_channels where id = :'dmc') = 0, 'an archived chat leaves the normal list');
select t_ok(exists (select 1 from my_archived_chats() where id = :'dmc' and can_restore), 'its owner finds it under Archived chats and can restore it');
select t_ok((select count(*) from archived_chat_history(:'dmc') where body = 'Old one') = 1, 'archived history stays readable for members');
reset role;
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok(exists (select 1 from my_archived_chats() where id = :'dmc' and not can_restore), 'other members can read it but not restore it');
select t_denied(format($$select unarchive_chat_channel(%L)$$, :'dmc'), 'a plain member cannot restore an archived chat');
select t_denied(format($$insert into chat_messages(org_id, channel_id, author_id, body) values (%L, %L, %L, 'hi')$$, :'org', :'dmc', :'e_b'), 'nobody can post into an archived chat');
reset role;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok(not exists (select 1 from my_archived_chats() where id = :'dmc'), 'non-members do not see someone else''s archived chat');
select t_denied(format($$select * from archived_chat_history(%L)$$, :'dmc'), 'non-members cannot read archived history');
reset role;
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select t_ok(exists (select 1 from my_archived_chats() where id = :'dmc'), 'the Super Admin sees every archived chat');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select unarchive_chat_channel(:'dmc');
select t_ok((select count(*) from chat_channels where id = :'dmc') = 1, 'restoring brings the chat back');
reset role;

-- 0046: daily-update alerts and dates; other active sessions
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
insert into daily_updates(org_id, employee_id, work_date, completed, blockers) values (:'org', :'e_a', ist_today(), 'Finished the client landing page', 'Waiting for logo files');
select t_denied(format($$insert into daily_updates(org_id, employee_id, work_date, completed) values (%L, %L, ist_today() + 1, 'Future work')$$, :'org', :'e_a'), 'no updates for a future date');
select t_denied(format($$insert into daily_updates(org_id, employee_id, work_date, completed) values (%L, %L, ist_today() - 8, 'Too old')$$, :'org', :'e_a'), 'updates only for the last 7 days');
insert into daily_updates(org_id, employee_id, work_date, completed) values (:'org', :'e_a', ist_today() - 3, 'Back-filled a missed day');
select t_ok((select count(*) from daily_updates where employee_id = :'e_a' and work_date = ist_today() - 3) = 1, 'an update can be added for an earlier day this week');
reset role;
select t_ok(exists (select 1 from notifications where recipient_id = :'e_m' and title like 'Daily update from Aman A%' and body like 'Blocker:%'), 'the manager is notified when an update is submitted (blockers first)');
select t_ok((select count(*) from notifications where recipient_id = :'e_a' and title like 'Daily update from%') = 0, 'the author is not notified about their own update');
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
update daily_updates set manager_comment = 'Ping the client for the logo', reviewed_by = :'e_m', reviewed_at = now() where employee_id = :'e_a' and work_date = ist_today();
reset role;
select t_ok(exists (select 1 from notifications where recipient_id = :'e_a' and title like 'Feedback on your daily update%'), 'the author is notified about manager feedback');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_none(format($$update daily_updates set completed = 'changed after review' where employee_id = %L and work_date = ist_today() returning 1$$, :'e_a'), 'a reviewed update is locked');
reset role;
-- other active sign-ins
create table if not exists auth.sessions (id uuid primary key, user_id uuid, not_after timestamptz, refreshed_at timestamp, updated_at timestamptz, created_at timestamptz default now());
insert into auth.sessions(id, user_id, updated_at) values ('00000000-0000-0000-0000-0000000000a1', :'A', now()), ('00000000-0000-0000-0000-0000000000a2', :'A', now()), ('00000000-0000-0000-0000-0000000000a3', :'A', now() - interval '3 days');
select t_ok(auth_other_sessions(:'A', '00000000-0000-0000-0000-0000000000a1') = 1, 'counts other sign-ins active in the last 2 hours (not stale ones)');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$select auth_other_sessions(%L, null)$$, :'B'), 'the app user cannot look up anyone''s sessions');
reset role;

-- 0047: daily task board, routines, approvals and nudges
select (ist_today() + 1) as d1 \gset
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
insert into task_recurring(org_id, title, assignee_id, weekdays, due_time, start_date) values (:'org', 'Post 2 reels and reply to DMs', :'e_a', '{1,2,3,4,5,6,7}', '17:00', ist_today()) returning id as rt \gset
reset role;
select t_ok((select created_by from task_recurring where id = :'rt') = :'e_m', 'a routine records who set it');
select set_config('request.jwt.claim.sub', :'O', false); set role authenticated;
select t_denied(format($$insert into task_recurring(org_id, title, assignee_id) values (%L, 'Not my team', %L)$$, :'org', :'e_a'), 'a team lead cannot give daily work to another team''s member');
select t_none(format($$select count(*) from task_recurring where id = %L having count(*) > 0$$, :'rt'), 'another team lead cannot see that routine');
reset role;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$insert into task_recurring(org_id, title, assignee_id) values (%L, 'Self routine', %L)$$, :'org', :'e_a'), 'employees cannot create routines');
select t_ok((select count(*) from task_recurring where id = :'rt') = 1, 'the assignee can see their routine');
select t_denied(format($$select task_routine_start(%L)$$, :'rt'), 'employees cannot run a routine');
select t_denied(format($$select task_recurring_generate(%L, ist_today(), null)$$, :'org'), 'the app user cannot run the generator');
reset role;
select t_ok(task_recurring_generate(:'org', :'d1'::date, null) = 1, 'the routine creates the day''s task');
select t_ok(task_recurring_generate(:'org', :'d1'::date, null) = 0, 'running it again creates nothing (idempotent)');
select id as rtask from tasks where recurring_id = :'rt' and task_date = :'d1' \gset
select t_ok((select assigned_by = :'e_m' and assignee_id = :'e_a' and status = 'TODO' from tasks where id = :'rtask'), 'the routine task is assigned by the routine''s owner');
select t_ok(exists (select 1 from notifications where recipient_id = :'e_a' and title = 'Your daily tasks · 1'), 'the assignee gets one "daily tasks" note');
select t_ok(not exists (select 1 from email_outbox where dedupe_key = 'task.assigned:' || :'rtask' || ':' || :'e_a'), 'no per-task email for routine tasks');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$update tasks set task_date = task_date + 1 where id = %L$$, :'rtask'), 'the assignee cannot move the work day');
update tasks set recurring_id = null where id = :'rtask';
update tasks set status = 'IN_PROGRESS' where id = :'rtask';
update tasks set status = 'REVIEW', actual_hours = 1.5 where id = :'rtask';
reset role;
select t_ok((select recurring_id from tasks where id = :'rtask') = :'rt', 'the routine link cannot be cleared by the assignee');
select t_ok(exists (select 1 from notifications where recipient_id = :'e_m' and title = 'Ready for approval: Post 2 reels and reply to DMs'), 'the manager is asked to approve');
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select review_task(:'rtask', true, 85, 'Good work') is not null as reviewed \gset
reset role;
select t_ok(exists (select 1 from notifications where recipient_id = :'e_a' and title = '✅ Approved: Post 2 reels and reply to DMs' and body like 'Approved by Manoj Manager · quality 85%'), 'the assignee is told who approved it');
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_ok((select state = 'DONE' and done = 1 and last_approved_by = 'Manoj Manager' and actual_hours = 1.5 from task_board(:'d1') where employee_id = :'e_a'), 'board: the manager sees the person as done, approved by them');
select t_ok(exists (select 1 from task_activity(ist_today()) where task_id = :'rtask' and kind = 'review.approved' and actor_name = 'Manoj Manager'), 'activity: "manager approved" is in today''s feed');
reset role;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select count(*) from task_board(:'d1')) = 1, 'board: an employee only sees their own row');
reset role;
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok(not exists (select 1 from task_board(:'d1') where employee_id = :'e_a'), 'board: other employees do not see you');
select t_ok(not exists (select 1 from task_activity(ist_today()) where task_id = :'rtask'), 'activity: other employees do not see your tasks');
reset role;
-- HR can assign and see anyone; a deadline sets the work day
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
insert into tasks(org_id, title, assignee_id, deadline, status) values (:'org', 'Collect KYC documents', :'e_b', ((:'d1')::date + time '15:00') at time zone 'Asia/Kolkata', 'TODO') returning id as htask \gset
select t_ok((select task_date from tasks where id = :'htask') = :'d1'::date, 'a task''s work day follows its deadline');
select t_ok((select state from task_board(:'d1') where employee_id = :'e_b') in ('NOT_STARTED','BEHIND'), 'board: HR sees everyone, with what is not done');
reset role;
select t_ok(task_day_close(:'org', :'d1'::date) >= 1, 'evening close nudges people with open work');
select t_ok(exists (select 1 from notifications where recipient_id = :'e_b' and title = '1 of 1 tasks still open today'), 'the person with open work is nudged');
select t_ok(exists (select 1 from notifications where recipient_id = :'e_o' and title like '% your attention from today' and body like '%• Bhavna B — 1 task open%'), 'their manager is told who is pending');
select t_ok(not exists (select 1 from notifications where recipient_id = :'e_a' and dedupe_key = 'task-nudge:' || :'d1'), 'people who finished are not nudged');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied($$select task_day_close(current_org_id(), ist_today())$$, 'the app user cannot run the evening close');
reset role;

-- 0048: team work → team chat → acknowledgements → daily updates; clock-out rule
insert into org_teams(org_id, name, lead_employee_id, created_by) values (:'org', 'QA Team', :'e_m', :'e_m') returning id as qa \gset
insert into org_team_members(org_id, team_id, employee_id, member_role) values (:'org', :'qa', :'e_m', 'LEAD'), (:'org', :'qa', :'e_a', 'MEMBER'), (:'org', :'qa', :'e_b', 'MEMBER');
select set_config('request.jwt.claim.sub', :'O', false); set role authenticated;
select t_denied(format($$select assign_team_work(%L, 'Not my team', null, 'MEDIUM', ist_today(), now() + interval '1 day')$$, :'qa'), 'a lead of another team cannot give work to this team');
reset role;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$select assign_team_work(%L, 'Self assign', null, 'MEDIUM', ist_today(), now() + interval '1 day')$$, :'qa'), 'members cannot give work to their team');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_ok(assign_team_work(:'qa', 'Build ANS landing page', 'Hero, services, EMI calculator', 'HIGH', ist_today(), ((ist_today() + 3) + time '18:00') at time zone 'Asia/Kolkata', 6) = 2, 'the lead gives week work to the team: one copy per member');
reset role;
select id as asg, chat_message_id as asg_msg from task_assignments where team_id = :'qa' \gset
select (select chat_channel_id from org_teams where id = :'qa') as qa_chan \gset
select t_ok(:'qa_chan' <> '' and exists (select 1 from chat_messages where id = :'asg_msg' and channel_id = :'qa_chan' and author_id = :'e_m' and body like '📌 Manoj Manager assigned a task to QA Team%Build ANS landing page%'), 'the team chat says who assigned what to the team');
select t_ok((select count(*) from chat_channel_members where channel_id = :'qa_chan' and employee_id in (:'e_m', :'e_a', :'e_b')) = 3, 'the team chat group has every member');
select t_ok(exists (select 1 from notifications where recipient_id = :'e_a' and title = 'New task: Build ANS landing page')
        and exists (select 1 from notifications where recipient_id = :'e_b' and title = 'New task: Build ANS landing page'), 'every member is notified');
select t_ok(not exists (select 1 from notifications where dedupe_key like 'chat:' || :'asg_msg' || ':%'), 'the auto chat post does not add a second "new message" ping');
select id as qa_a from tasks where assignment_id = :'asg' and assignee_id = :'e_a' \gset
select id as qa_b from tasks where assignment_id = :'asg' and assignee_id = :'e_b' \gset
select t_ok((select work_start = ist_today() and task_date = ist_today() + 3 from tasks where id = :'qa_a'), 'week work runs from the start day to the due day');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok(exists (select 1 from task_board(ist_today() + 1) where employee_id = :'e_a' and total >= 1 and unacknowledged >= 1), 'board: week work counts on every day of the week, unacknowledged');
update tasks set assignment_id = null, acknowledged_at = now() where id = :'qa_a';
select t_ok((select assignment_id = :'asg' and acknowledged_at is null from tasks where id = :'qa_a'), 'assignment and acknowledgement cannot be faked by a direct edit');
select t_denied(format($$select acknowledge_task(%L)$$, :'qa_b'), 'you cannot acknowledge someone else''s task');
select acknowledge_task(:'qa_a');
select t_ok(exists (select 1 from my_update_tasks(ist_today()) where id = :'qa_a'), 'the week task is in my daily-update list');
reset role;
select t_ok((select acknowledged_at is not null from tasks where id = :'qa_a'), 'a member acknowledges the task');
select t_ok(exists (select 1 from chat_messages where channel_id = :'qa_chan' and parent_message_id = :'asg_msg' and body = '👍 Aman A acknowledged “Build ANS landing page”'), 'the acknowledgement is posted in the team chat as a reply');
-- Rules on: no clock-out without an update; the update must cover every open task
update task_policy set require_update_to_clock_out = true, require_task_status = true where org_id = :'org';
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select (record_attendance('CLOCK_IN')).event_type as b_in \gset
reset role;
update attendance_events set occurred_at = occurred_at - interval '2 hours', created_at = created_at - interval '2 hours' where employee_id = :'e_b';
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
do $$ begin
  perform record_attendance('CLOCK_OUT');
  raise exception 'FAIL: clock-out without a daily update was allowed';
exception when others then
  if sqlerrm not like 'Submit today''s daily update before you clock out%' then raise exception 'FAIL: unexpected error %', sqlerrm; end if;
  raise notice 'PASS: you cannot clock out before submitting today''s daily update';
end $$;
insert into daily_updates(org_id, employee_id, work_date, completed, minutes_spent) values (:'org', :'e_b', ist_today(), 'Set up the landing page repo', 450) returning id as b_upd \gset
select t_denied(format($$select daily_update_publish(%L, '[]'::jsonb)$$, :'b_upd'), 'the update must give a status for every open task');
select t_ok(daily_update_publish(:'b_upd', format('[{"task_id":"%s","outcome":"DONE","hours":4,"note":"Hero + services done"}]', :'qa_b')::jsonb) = 1, 'the update reports on the task');
reset role;
select t_ok((select status = 'REVIEW' and actual_hours = 4 and acknowledged_at is not null from tasks where id = :'qa_b'), 'finishing in the update sends the task for approval (and counts as acknowledged)');
select t_ok(exists (select 1 from chat_messages where channel_id = :'qa_chan' and author_id = :'e_b' and body like '📝 Daily update — Bhavna B%Hero + services done%'), 'the daily update is posted in the team chat');
select t_ok(exists (select 1 from chat_messages where channel_id = :'qa_chan' and parent_message_id = :'asg_msg' and body like '📤 Bhavna B submitted “Build ANS landing page” for approval%'), 'the submission is posted in the team chat');
select set_config('request.jwt.claim.sub', :'B', false); set role authenticated;
select t_ok((select (record_attendance('CLOCK_OUT')).event_type = 'CLOCK_OUT'), 'with the update in, clock-out works');
reset role;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$select daily_update_publish(%L, '[]'::jsonb)$$, :'b_upd'), 'another member cannot publish your update');
reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select review_task(:'qa_b', true, 90, null) is not null as ok2 \gset
reset role;
select t_ok(exists (select 1 from chat_messages where channel_id = :'qa_chan' and parent_message_id = :'asg_msg' and body like '✅ Manoj Manager approved Bhavna B''s “Build ANS landing page” · quality 90'), 'the approval is posted in the team chat');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied($$update task_policy set require_update_to_clock_out = false$$, 'employees cannot switch the rules off') ;
reset role;
update task_policy set require_update_to_clock_out = false, require_task_status = false where org_id = :'org';

-- 0049: chat inbox newest first
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select channel_id from my_chat_inbox(50) limit 1) = :'qa_chan', 'chat inbox: the conversation with the newest message comes first');
select t_ok((select last_body like '✅ Manoj Manager approved%' from my_chat_inbox(50) where channel_id = :'qa_chan'), 'chat inbox: shows the latest message');
select t_ok((select unread >= 1 from my_chat_inbox(50) where channel_id = :'qa_chan'), 'chat inbox: counts unread messages');
reset role;
select set_config('request.jwt.claim.sub', :'X', false); set role authenticated;
select t_ok(not exists (select 1 from my_chat_inbox(50) where channel_id = :'qa_chan'), 'chat inbox: other organisations see nothing');
reset role;

-- 0050: sign-in alerts with location
select record_sign_in(:'A', 'sess-aaaa-0001', '49.36.10.20', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/131', 'Chrome on Windows', 28.98445, 77.70642, 18, 'Meerut', 'UP', 'in') ->> 'new' as si_new \gset
select t_ok(:'si_new' = 'true', 'a new session is recorded');
select t_ok((select latitude = 28.98445 and longitude = 77.70642 and accuracy_m = 18 and country = 'IN' and emailed from login_events where session_id = 'sess-aaaa-0001'), 'IP, device, GPS and city are stored');
select t_ok(exists (select 1 from email_outbox where template = 'auth.sign_in' and to_email = 'a@vsm.test' and payload->>'lat' = '28.984450'), 'the person gets a sign-in email with the location');
select t_ok((record_sign_in(:'A', 'sess-aaaa-0001', '49.36.10.20', 'x', 'Chrome on Windows', 28.99, 77.71, 12, null, null, null) ->> 'new') = 'false', 'the same session does not email twice');
select t_ok((select count(*) from email_outbox where template = 'auth.sign_in' and to_email = 'a@vsm.test') = 1 and (select latitude from login_events where session_id = 'sess-aaaa-0001') = 28.99, 'a re-shared position updates the record');
select t_ok(not exists (select 1 from email_outbox where template = 'auth.sign_in_admin'), 'admin copies are off by default');
update login_policy set email_admins = true where org_id = :'org';
select record_sign_in(:'B', 'sess-bbbb-0001', '1.2.3.4', 'x', 'Safari on iPhone', 28.6, 77.3, 30, 'Noida', 'UP', 'IN') is not null as b_si \gset
select t_ok(exists (select 1 from email_outbox where template = 'auth.sign_in_admin' and to_email = 'founder@vsm.test'), 'with admin copies on, the Super Admin gets one');
update login_policy set email_admins = false where org_id = :'org';
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_ok((select count(*) from login_events) = 1, 'an employee sees only their own sign-ins');
select t_denied(format($$select record_sign_in(%L, 'sess-fake-0001', '9.9.9.9', 'x', 'x', 0, 0, 1, null, null, null)$$, :'A'), 'the browser cannot write sign-in records');
select t_denied($$update login_policy set require_location = false$$, 'employees cannot switch off the location rule');
reset role;
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated;
select t_ok((select count(*) from login_events) >= 2, 'the Super Admin sees everyone''s sign-ins');
update login_policy set email_admins = true;
reset role;
select t_ok((select email_admins from login_policy where org_id = :'org'), 'the Super Admin can change the sign-in rules');
update login_policy set email_admins = false where org_id = :'org';
select t_ok(login_requires_location(:'A'), 'location is required by default');

-- 0051: nudges from Team today
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated;
select t_ok(nudge_teammate(:'e_a', 'CLOCK_IN'), 'a team lead can nudge someone in their team');
select t_ok(not nudge_teammate(:'e_a', 'CLOCK_IN'), 'the same nudge is sent once a day');
select t_denied(format($$select nudge_teammate(%L, 'CLOCK_IN')$$, :'e_b'), 'a team lead cannot nudge another team''s member');
select t_denied(format($$select nudge_teammate(%L, 'HACK')$$, :'e_a'), 'unknown nudge kinds are refused');
reset role;
select t_ok(exists (select 1 from notifications where recipient_id = :'e_a' and title = 'Please clock in' and body like 'Manoj Manager noticed%'), 'the person gets the nudge');
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated;
select t_denied(format($$select nudge_teammate(%L, 'CLOCK_IN')$$, :'e_b'), 'employees cannot nudge colleagues');
reset role;
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated;
select t_ok(nudge_teammate(:'e_b', 'DAILY_UPDATE'), 'HR can nudge anyone');
reset role;

-- Smoke: every public table is readable (subject to RLS) by every persona without policy errors.
create or replace function t_sweep(label text) returns void language plpgsql as $$
declare t record; n int;
begin
  for t in select tablename from pg_tables where schemaname = 'public' and tablename not like '\_%' loop
    execute format('select count(*) from public.%I', t.tablename) into n;
  end loop;
  raise notice 'PASS: sweep as % (all tables readable under RLS)', label;
end $$;
grant execute on function t_sweep(text) to authenticated;
select set_config('request.jwt.claim.sub', :'A', false); set role authenticated; select t_sweep('employee'); reset role;
select set_config('request.jwt.claim.sub', :'M', false); set role authenticated; select t_sweep('team lead'); reset role;
select set_config('request.jwt.claim.sub', :'H', false); set role authenticated; select t_sweep('hr'); reset role;
select set_config('request.jwt.claim.sub', :'S', false); set role authenticated; select t_sweep('super admin'); reset role;
\echo '✔ sweep complete'
