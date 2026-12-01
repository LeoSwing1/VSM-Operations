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

# Block 50 — Mini chat + sign-in alerts with location

- Floating chat is a real mini chat: newest conversations on top, tap → messages + reply box inside the window (marks read,
  live updates, Enter to send, Expand ↗ to the full chat). Red fading rings + red badge on new messages.
  `/api/chat/inbox` falls back to the older RPCs when 0049 isn't applied yet.
- Migration `0050_sign_in_alerts_location.sql`: `login_policy` (location required, email the person, email admins — on/on/off),
  `login_events` (IP, device, GPS, accuracy, IP city), `record_sign_in` + `login_requires_location` (service key only).
- `/login/location` asks the browser for its position once per sign-in; `/auth/location` records it (service key — approved:
  a security log the browser must not fake), emails the person (and admins if switched on) and sets an HttpOnly cookie =
  HMAC(session id). The middleware sends sessions without it to `/login/location`. Fails open if the database isn't updated.
- Email `auth.sign_in` / `auth.sign_in_admin` with a signed map image `/api/public/map` (OpenStreetMap tiles + pin, sharp).
- `/settings/sign-ins`: everyone sees their own; audit.view sees all with map thumbnails; settings.manage edits the rules.
- Verified: vitest 253, DB suite 578 (normal + strict), catch_up applied twice on the simulated live DB, tsc, next build.

# Block 51 — Team today (clickable dashboard)

- `src/lib/engines/roster.ts` (pure, tested) + `src/lib/data/roster.ts`: who's working / on break / clocked out / not in yet / absent /
  on leave / off, late minutes, early leave, outside-office, flags, daily update, today's tasks — scoped by row-level security
  (your team; everyone for HR/admin). Dashboard cards and `/attendance/today` share it.
- Dashboard "Organisation / My team today": 6 clickable cards → `/attendance/today?filter=…`.
- `/attendance/today`: date + team filters, 8 clickable filter tiles, per-person rows with nudges (clock in / late / clock out /
  daily update), Message (direct chat) and Call. Migration `0051_team_today_nudges.sql`: `nudge_teammate()` (team-scoped, once a day).
