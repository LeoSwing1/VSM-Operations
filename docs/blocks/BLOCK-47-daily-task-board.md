# Block 47 — Daily task board

- Migration `0047_daily_task_board.sql`: `tasks.task_date` (derived from deadline), `task_recurring` routines with RLS,
  `task_board()`, `task_activity()`, `task_routine_start()`; service-only `task_recurring_generate()`, `task_day_close()`,
  `task_board_tick()`. HR managers get tasks.view_all + tasks.review. New org event `task.daily_summary`.
- Notifications: approved / sent back / blocked / ready for approval; one "Your daily tasks" note per person per morning;
  6:30 PM nudges to people with open work and their managers.
- Cron: `/api/cron/email` (5-min) calls `task_board_tick`; `/api/cron/tasks?slot=am|pm` daily backup.
- Pages: `/tasks/board`, `/tasks/routines`. Daily updates pre-fill from that day's tasks.
- Verified: vitest 235, DB suite 537 (normal + strict grants), tsc, next build.

# Block 48 — Team work → team chat → daily updates

- Migration `0048_team_work_chat_updates.sql`: `task_assignments` (team work for a day/week), `tasks.assignment_id /
  work_start / acknowledged_at`, `daily_update_tasks`, `task_policy` (clock-out needs today's update; update must give a
  status for every open task — both on by default). RPCs: `assign_team_work`, `acknowledge_task`, `my_update_tasks`,
  `daily_update_publish`. Auto posts in the team chat (assignment, acknowledgements, daily updates, submissions,
  approvals, send-backs, blocked) via `post_team_chat` (quiet — no extra "new message" pings).
- Pages: `/tasks/team` (Team work), daily update form lists every open task with a status; board shows week work,
  acknowledgement and each person's update; clock-out refusal links to the daily update.
- Verified: vitest 238, DB suite 561 (normal + strict grants), catch_up applied twice on the simulated live DB, tsc, next build.

# Block 49 — Floating chat, newest first

- Migration `0049_chat_inbox_latest.sql`: `my_chat_inbox()` — your conversations ordered by latest message, with preview and unread.
- `/api/chat/inbox`; `src/components/chat/floating-chat.tsx` (bottom-right on every page except /chat; unread badge; pop + fading rings
  for 7 s when a message arrives, soft ring while unread; panel with newest chats on top). Chat list page sorted newest first with previews.
- Verified: vitest 242, DB suite 565 (normal + strict), catch_up applied twice on the simulated live DB, tsc, next build.
