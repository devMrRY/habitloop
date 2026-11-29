# User stories: Analytics (analytics-service)

Source: docs/PLAN.md

These stories cover `analytics-service`. It consumes activity events and owns daily rollups, streaks, challenge progress, leaderboards and ranks in DynamoDB. It also serves the dashboard queries. The stories belong to build phase 6 (Analytics & recommendations), with the dashboard UI in phase 4.

Habits are tenant-agnostic, so a user's rollups and streaks are keyed by user. Challenge progress and leaderboards are keyed by the challenge's tenant.

## US-ANALYTICS-01: Build daily rollups from day updates

**Description**
As the analytics service, I want to turn each `activity.day.updated` event into a per-habit daily rollup, so that dashboards and recommendations can use a user's daily activity.

**Acceptance criteria**
1. `analytics-service` consumes `activity.day.updated` from the `habitloop` EventBridge bus.
2. Each event updates the user's daily rollup item in DynamoDB, with `PK = USER#<userId>` and `SK = DAY#<yyyy-mm-dd>#HABIT#<habitId>`.
3. Days are UTC calendar dates.
4. Logs for paused habits are included in rollups, because analytics uses all of a user's logs.
5. The missed-day rows from the end-of-day job (total 0) are recorded like any other day.
6. An event is applied only when its `version` is newer than the stored one, using a conditional write. Duplicate and stale events change nothing.
7. Habit details (name, `goal_type`, unit, status, `source_challenge_id`) come from `activity-service` over REST, with a Redis cache in between. There are no replica tables.
8. The event payload is validated with the shared Joi event schema from `packages/common`.

**Plan reference:** §1 Habits (Daily completion, Pausing), §1 Analytics, §3 DynamoDB, §4 Services, §6 Validation (Joi)

## US-ANALYTICS-02: Track habit streaks

**Description**
As the analytics service, I want to keep a streak for each habit, so that users can see how consistently they keep their habits.

**Acceptance criteria**
1. `analytics-service` owns streaks. Each habit has a **current** and a **longest** streak, stored in DynamoDB with `PK = USER#<userId>` and `SK = STREAK#HABIT#<habitId>`.
2. The streak is updated from `activity.day.updated`, and from `activity.week.updated` for `times_per_week` habits.
3. A missed day breaks the streak. A missed day is a due day whose `activity.day.updated` shows it wasn't completed, including the end-of-day job's total-0 rows.
4. Paused days don't count toward streaks, and neither do logs made while the habit was paused.
5. Streaks are counted in weeks for `times_per_week` habits and in days for every other habit.
6. Non-due, paused and archived days are skipped. They neither extend nor break the streak.
7. When an event arrives out of order, the streak is recalculated from the stored history.
8. Archived habits keep their streaks and history in analytics.

**Plan reference:** §1 Habits (Daily completion, Weekly completion, Pausing), §1 Analytics, §3 DynamoDB

## US-ANALYTICS-03: Track challenge progress for participants

**Description**
As the analytics service, I want to keep each participant's progress in a challenge, so that progress and leaderboards can be shown without exposing other personal data.

**Acceptance criteria**
1. Logs for a challenge habit (`source = 'challenge'`) count toward its challenge.
2. Each participant's progress is stored in DynamoDB with `PK = TENANT#<tenantId>#CHALLENGE#<challengeId>` and `SK = USER#<userId>`. `tenantId` is the challenge's tenant.
3. Progress is the number of completed periods within the challenge's dates, which include the end date:
   - completed days for `daily` and `specific_days` challenges, from `activity.day.updated`;
   - completed ISO weeks for `times_per_week` challenges, from `activity.week.updated`.
4. Challenge dates, tenant, frequency and participant status come from `challenge-service` over REST, with a Redis cache in between.
5. Progress contains challenge data only, never the participant's other habits or raw logs.

**Plan reference:** §1 Habits (Joining a challenge, Privacy), §1 Challenges (Status, Leaderboards and ranks), §3 DynamoDB

## US-ANALYTICS-04: Rank challenge participants live

**Description**
As a participant, I want to see a challenge leaderboard that updates as people log, so that I can compare my progress while the challenge runs.

**Acceptance criteria**
1. Participants are ranked within the challenge by their number of completed periods (US-ANALYTICS-03).
2. Ranks update as `activity.day.updated` and `activity.week.updated` arrive.
3. Tied participants share a rank under standard competition ranking (1, 1, 3), and are sorted by name, ascending.
4. Display names come from `user-service` over REST, with a Redis cache in between.
5. Each progress item carries a GSI (`GSI1PK = CHALLENGE#<challengeId>`, `GSI1SK = <999999 − completed periods, zero-padded>#<userId>`), so a query returns participants sorted by score, highest first. Ranks are worked out when the leaderboard is read and aren't stored.
6. `analytics-service` consumes `challenge.left`, `challenge.cancelled` and `challenge.participant.failed`. Participants who left, were cancelled or failed are removed from the leaderboard.
7. A removed participant's GSI attributes are removed, so they drop off the leaderboard. Their progress item is kept.

**Plan reference:** §1 Challenges (Leaderboards and ranks), §3 DynamoDB

## US-ANALYTICS-05: Set final ranks when a challenge ends

**Description**
As the analytics service, I want to fix each participant's final rank when a challenge ends, so that the result is kept after the challenge is over.

**Acceptance criteria**
1. `challenge-service`'s daily job emits `challenge.completed` when a challenge completes, after its end date ends.
2. `analytics-service` consumes `challenge.completed` and sets each remaining participant's final rank.
3. Final ranks use the same metric and tie rules as live ranks (US-ANALYTICS-04).

**Plan reference:** §1 Challenges (Status, Leaderboards and ranks), §3 DynamoDB

## US-ANALYTICS-06: View my dashboard

**Description**
As a user, I want to see my activity summaries and streaks on my dashboard, so that I can follow my progress.

**Acceptance criteria**
1. `analytics-service` serves the dashboard queries from its DynamoDB rollups and streaks.
2. Personal analytics are for the user only. A user sees only their own analytics. The service reads the user from `req.ctx.userId`, never from the request.
3. The dashboard shows a current and a longest streak for each habit.
4. Custom date ranges are out of scope.
5. The `/dashboard` route shows the data with the `activity-summary` and `chart-widget` Lit components.
6. After the user logs an activity, the dashboard refreshes with `invalidate()`. Device events arrive by SSE or polling.

**Plan reference:** §1 Analytics, §2 Service trust, §4 Services, §8 Frontend, §10 Trade-offs addressed (Data isolation)

## US-ANALYTICS-07: View challenge progress as a tenant admin

**Description**
As a tenant owner or admin, I want to see participants' progress in my tenant's challenges, so that I can follow how a challenge is going without seeing anyone's personal data.

**Acceptance criteria**
1. Challenge progress is visible to the challenge's participants and to the tenant owners and admins of the challenge's tenant.
2. They never see a participant's other habits, schedules or raw activity logs.
3. Progress is read under the caller's active tenant (`req.ctx.tenantId`), never a tenant ID sent in the request.

**Plan reference:** §1 Habits (Privacy), §3 DynamoDB, §10 Trade-offs addressed (Data isolation)

## US-ANALYTICS-08: Announce analytics updates

**Description**
As the analytics service, I want to announce when a user's analytics change, so that the recommendation service can act on fresh data.

**Acceptance criteria**
1. `analytics-service` emits `analytics.updated` on the `habitloop` bus, batched per user: at most one event per user per 5-minute window.
2. The event carries `{ userId, windowStart, windowEnd, habits: [{ habitId, categoryInterestId, source, currentStreak, longestStreak, streakUnit, weekRate, trend }] }`, listing only the habits that changed in the window.
3. The recommendation service consumes it. Analytics feeds recommendations in the event pipeline.
4. The event payload is validated with the shared Joi event schema from `packages/common`.

**Plan reference:** §1 Analytics, §4 Services, §5 Integration event pipeline, §6 Validation (Joi)

## US-ANALYTICS-09: Handle event failures

**Description**
As the system, I want failed analytics events to be retried and then kept aside, so that no update is lost silently.

**Acceptance criteria**
1. Events that `analytics-service` fails to process are retried under the EventBridge retry policy.
2. Events that still fail go to the SQS dead-letter queue, which has an alarm on its depth.
3. Logs are structured JSON and carry `requestId`, `userId` and `tenantId` from the gateway through the event.

**Plan reference:** §5 Integration event pipeline, §9 Build phases (7. AWS: CloudWatch), §10 Trade-offs addressed (Idempotency and retries, Observability)

## US-ANALYTICS-10: See my completion trends

**Description**
As a user, I want to see how my completion rate changes week by week, so that I can tell whether I'm getting more consistent.

**Acceptance criteria**
1. The weekly completion rate is completed due days divided by due days. For `times_per_week` habits, a week counts as completed when `activity.week.updated` shows the weekly goal was met.
2. Trends are shown per habit and overall, for the last 8 ISO weeks, as a line chart in `chart-widget`.
3. A trend arrow compares this week with the average of the previous weeks. Within ±5 percentage points is flat; above is up and below is down.
4. Archived habits are included.
5. Trends are built from the user's weekly items (`PK = USER#<userId>`, `SK = WEEK#<monday>#HABIT#<habitId>`).
6. A user sees only their own trends.

**Plan reference:** §1 Analytics (Completion trends), §3 DynamoDB, §8 Frontend

## US-ANALYTICS-11: Compare myself with my cohort

**Description**
As a user, I want to compare my completion rate in a habit category with the average of other people tracking that category, so that I know how I'm doing relative to others.

**Acceptance criteria**
1. A cohort is every user who tracks habits in the same category (interest), across all of HabitLoop. Cohorts aren't per tenant.
2. Challenge habits and archived habits count. A user is in a category's cohort for a 4-week window if they had at least one due day in that category during the window.
3. A nightly job (job role) writes each category's user count and average 4-week completion rate to DynamoDB (`PK = COHORT#<interestId>`, `SK = WEEK#<monday>`).
4. The user sees their own 4-week completion rate for the category next to the cohort average.
5. No other user's individual data is ever shown.
6. An insight is shown only when the cohort has at least 10 users.

**Plan reference:** §1 Analytics (Cohort insights), §3 DynamoDB
