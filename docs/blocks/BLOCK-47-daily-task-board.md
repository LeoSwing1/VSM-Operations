# Block 47 — Daily task board

- Migration `0047_daily_task_board.sql`: `tasks.task_date` (derived from deadline), `task_recurring` routines with RLS,
  `task_board()`, `task_activity()`, `task_routine_start()`; service-only `task_recurring_generate()`, `task_day_close()`,
  `task_board_tick()`. HR managers get tasks.view_all + tasks.review. New org event `task.daily_summary`.
- Notifications: approved / sent back / blocked / ready for approval; one "Your daily tasks" note per person per morning;
  6:30 PM nudges to people with open work and their managers.
- Cron: `/api/cron/email` (5-min) calls `task_board_tick`; `/api/cron/tasks?slot=am|pm` daily backup.
- Pages: `/tasks/board`, `/tasks/routines`. Daily updates pre-fill from that day's tasks.
- Verified: vitest 235, DB suite 537 (normal + strict grants), tsc, next build.
