# User stories: Habits, schedules and activity logging

Source: docs/PLAN.md

These stories cover `activity-service`, which owns habits, schedules, activity logs and daily completion. They belong to build phase 3 (Core domain), with the frontend parts in phase 4.

Habits and logs belong to the user, not to any tenant. All dates are UTC, and weeks run Monday to Sunday (ISO).

## US-HABIT-01: Create a habit

**Description**
As a user, I want to create a habit, so that I can track it in HabitLoop.

**Acceptance criteria**
1. `activity-service` stores the habit in `activities.habits`. The owner is the calling user (`req.ctx.userId`), never a user ID sent in the request body.
2. The habit belongs to the user, not to any tenant.
3. A habit name must be unique for that user across **all** of their habits, including archived ones. Challenge habits (`source = 'challenge'`) are exempt from this rule.
4. The habit can have a `preferred_time`, which is its start time of day.
5. The habit's category is chosen from a dropdown of the interests catalog and stored as an interest ID. `activity-service` checks the ID with `user-service` over REST, through a Redis cache.
6. A new habit starts with the status `active`.
7. A habit the user creates has `source = 'user'`. A habit created by joining a challenge has `source = 'challenge'`, with `source_challenge_id` set to that challenge.
8. All habits are "build" habits. "Avoid" habits are out of scope.
9. Row-level security limits `activities.habits` to the calling user's own rows (`user_id = current_setting('app.user_id')::uuid`).
10. The request body is validated with a Joi schema in `activity-service`.
11. The frontend offers a "create habit" form action.

**Plan reference:** §1 Habits (tenant-agnostic: Joining a challenge, Category), §3 Postgres (RDS), §4 Services, §6 Validation (Joi), §8 Frontend (Form actions)

## US-HABIT-02: Set or change a habit's schedule

**Description**
As a user, I want to set and later change my habit's schedule, so that HabitLoop knows when I plan to do it.

**Acceptance criteria**
1. Schedules are stored in `activities.schedules` as a history, so past days are judged by the schedule that applied on that day.
2. A user can schedule only their own habits. Schedules are user-scoped by row-level security.
3. A schedule change applies immediately, from today.
4. If the schedule is changed several times on the same day, the latest change is kept.
5. `days_of_week` uses ISO numbering: 1 is Monday and 7 is Sunday.
6. The request body is validated with a Joi schema in `activity-service`.
7. A challenge habit (`source = 'challenge'`) can't be edited and its schedule can't be changed by the participant.

**Plan reference:** §1 Habits (tenant-agnostic: Schedule changes, Dates and times), §3 Postgres (RDS), §4 Services, §6 Validation (Joi)

## US-HABIT-03: Pause and resume a habit

**Description**
As a user, I want to pause a habit and resume it later, so that time off doesn't count against my streak.

**Acceptance criteria**
1. A user can pause one of their `active` habits, which sets its status to `paused`. They can later resume it, which sets the status back to `active`.
2. Days while a habit is paused don't count toward streaks.
3. A habit that is paused and resumed on the same day isn't paused on that day.
4. A paused habit can still be logged. Those logs count for analytics but not toward streaks.

**Plan reference:** §1 Habits (tenant-agnostic)

## US-HABIT-04: Archive and restore a habit

**Description**
As a user, I want to archive a habit I no longer track and restore it later, so that my habit list stays tidy without losing the habit.

**Acceptance criteria**
1. A user can archive one of their habits, including a paused one. Its status becomes `archived`.
2. Archiving a paused habit ends its pause.
3. An archived habit can still be logged.
4. Restoring an archived habit sets its status to `active`.
5. An archived habit keeps its name. No new habit can be created with the same name while the archived habit exists.

**Plan reference:** §1 Habits (tenant-agnostic)

## US-ACTIVITY-01: Log an activity

**Description**
As a user, I want to log an activity against one of my habits, so that what I do is recorded and counted.

**Acceptance criteria**
1. `activity-service` stores the log in `activities.activity_logs`. The owner is the calling user.
2. Every log belongs to one of the user's habits.
3. A log can be dated only today (UTC). Backdated logs are rejected, so the user has to enter a day's data before it ends.
4. Logs are user-scoped by row-level security. A user can log against and read only their own habits and logs.
5. `activity-service` emits `activity.logged` on the `habitloop` EventBridge bus after the log is stored.
6. The habit's `habit_days` row for today is updated (US-ACTIVITY-04).
7. Logs don't have notes. Notes are out of scope.
8. The request body is validated with a Joi schema in `activity-service`.
9. The frontend offers a "log activity" form action. After a log, the dashboard refreshes with `invalidate()`.

**Plan reference:** §1 Habits (tenant-agnostic), §3 Postgres (RDS), §4 Services, §6 Validation (Joi), §8 Frontend

## US-ACTIVITY-02: Undo an activity log

**Description**
As a user, I want to undo an activity I logged by mistake, so that my records stay accurate.

**Acceptance criteria**
1. A user can undo only their own logs, and only logs dated today.
2. Undoing soft-deletes the log, so it no longer counts anywhere.
3. The habit's `habit_days` row for today is recalculated.
4. An undone log can't be restored.

**Plan reference:** §1 Habits (tenant-agnostic)

## US-ACTIVITY-03: Record activity logs from partner events

**Description**
As the system, I want each normalized partner event to become an activity log exactly once, so that wearable data counts toward the user's activity without duplicates.

**Acceptance criteria**
1. `activity-service` exposes the internal endpoint `POST /internal/logs`, which the `partner-event-normalizer` Lambda calls.
2. Each call carries an `Idempotency-Key` of the form `provider:externalEventId`.
3. A repeated call with an `Idempotency-Key` that has already been processed doesn't create a second activity log.
4. A partner event that isn't dated today (UTC) creates no activity log. Its raw event is marked `IGNORED`.
5. A newly created log emits `activity.logged`, the same as a manual log.

**Plan reference:** §1 Habits (Logging window), §4 Services, §5 Integration event pipeline, §10 Trade-offs addressed (Idempotency and retries)

## US-ACTIVITY-04: Track daily habit completion

**Description**
As the activity service, I want to keep a per-day completion record for each habit and announce changes, so that analytics can calculate streaks and summaries.

**Acceptance criteria**
1. `activity-service` keeps one `habit_days` row per habit for each day that has logs.
2. Right after each UTC day ends, a job adds a row with a total of 0 for each habit that was due that day, wasn't paused or archived, and had no log, so missed days are recorded.
3. A day can't change after it ends.
4. Whether a day is complete is decided from the schedule that applied that day, any pauses, and the units.
5. Whenever a day's total or completion changes, `activity-service` emits `activity.day.updated`. That includes the rows the end-of-day job adds for missed days.
6. Analytics consumes `activity.day.updated` and owns streaks and summaries in DynamoDB.

**Plan reference:** §1 Habits (Daily completion), §3 DynamoDB, §4 Services

## US-ACTIVITY-05: Mark weekly completion for times-per-week habits

**Description**
As the activity service, I want to mark whether each `times_per_week` habit met its weekly target when the week ends, so that analytics can track weekly habits.

**Acceptance criteria**
1. For `times_per_week` habits, completion is decided once per ISO week, after the week ends at the end of Sunday (UTC).
2. The result is stored in `habit_weeks`, and `activity-service` emits `activity.week.updated`.
3. Analytics consumes `activity.week.updated`.

**Plan reference:** §1 Habits (Weekly completion), §4 Services

## US-ACTIVITY-06: Keep habits and logs private from tenants

**Description**
As a user, I want my habits and activity logs to stay private from tenant admins, so that joining an organization doesn't expose my personal data.

**Acceptance criteria**
1. Tenant owners and admins can't see a user's habits, schedules or raw activity logs.
2. Tenant owners and admins see only **challenge progress**.
3. This is enforced by user-scoped row-level security on the `activities` tables, not only by application code.

**Plan reference:** §1 Habits (tenant-agnostic), §3 Postgres (RDS), §10 Trade-offs addressed (Data isolation)

## Out of scope

- "Avoid" habits.
- Notes on activity logs.
- Per-unit daily limits (`max_per_day`).
- Backdated logging or editing of logs and habits.
