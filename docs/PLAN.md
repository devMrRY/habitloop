# HabitLoop — Architecture & Implementation Plan

Requirements: [assignment.md](../assignment.md). This document records the design decisions and build order.

---

## 1. Domain model

### Tenants
- A **tenant is an organization**.
- **HabitLoop** is the platform tenant. Every user joins it automatically at signup.
- After signup, a user can join **any number of other tenants**, so users and tenants have a many-to-many relationship.
- **Only HabitLoop admins can create tenants.** When creating one, the admin names its first owner.
- **Tenant directory:** any user can list tenants and request to join them without already being a member. The directory shows the tenants that have **public** communities related to the user's interests. Private communities never count toward the match.
- Each tenant has a **join policy**:

| `join_policy` | How a user joins |
|---|---|
| `OPEN` | Joins immediately from the tenant directory |
| `APPROVAL` | Sends a join request; a tenant owner or admin approves or rejects it |
| `INVITE` | Can join only with an invite from a tenant owner or admin (single-use token, expires) |

### Roles

| Level | Roles | Grants |
|---|---|---|
| Tenant | `OWNER`, `ADMIN`, `MEMBER` | Owners and admins manage members, invites, join requests, communities and tenant-wide challenges. In the HabitLoop tenant, admins are **platform admins**: they create tenants and platform challenges |
| Community | `ADMIN`, `MEMBER` | Community admins manage members, join requests, invites and community challenges |

- **Default role:** every new tenant membership gets the `MEMBER` role. This covers the automatic HabitLoop membership at signup and every tenant join.
- **Platform admins:** the seed creates the first HabitLoop admin. HabitLoop admins appoint further HabitLoop admins.
  - No admin can remove another admin's role.

### Communities
- A tenant can contain many communities. Each has a `name` and an optional `description`.
- Communities are tagged with interests from the global catalog. The tenant directory uses these tags (see Tenants).
- Community roles are `ADMIN` and `MEMBER`. **Tenant owners and admins are community admins by default** in every community of their tenant.
- Each community has:
  - a **visibility**: `PUBLIC` or `PRIVATE`. Private communities are **hidden from non-members**.
  - a **join policy**:
    - `OPEN`: join directly;
    - `APPROVAL`: send a request, which a community admin approves or rejects;
    - `INVITE`: direct invite from a community admin. The invite **expires 7 days after it is sent**.
  - a **status**: `active` or `archived`. **Archiving is permanent**: an archived community can't be restored.
- Only members of the tenant can join its communities. A member can **leave** a community on their own. Community admins can also add or remove members.
- **Community admins:**
  - Tenant owners, tenant admins and community admins can appoint a member as community `ADMIN`.
  - Only tenant owners and admins can remove a community admin. Community admins can't remove each other.
- **Archiving a community:**
  - its `scheduled` and `active` challenges are marked `cancelled` (`completed` ones stay `completed`);
  - their participants are marked `cancelled`, and the participants' challenge habits are archived;
  - pending join requests and invites are marked `cancelled`;
  - its members are marked `cancelled`.

### Interests
- There is a global catalog of interests, e.g. Running, Mindfulness, Reading, Sleep.
- **Onboarding:** right after the first login, a user with no interests is sent to `/onboarding/interests`.
  - The user must choose **at least one** interest.
  - The catalog includes an **"Other"** option for users who don't find the interest they want.
  - Users can't create their own interests. That is out of scope for now.
- **Later changes:** the user can edit interests manually in settings, or accept a suggestion from the Recommendation Service.

### Habits (tenant-agnostic)
- Habits, schedules and activity logs belong to the **user**, not to any tenant.
- **Joining a challenge** creates a habit for the user with `source = 'challenge'` and `source_challenge_id` set to that challenge. It is linked through `challenge_participants.habit_id`, and logs for that habit count toward the challenge.
  - The habit is built from the challenge's habit template and named `<habit_name>_challenge`.
  - It is created **asynchronously** (see Challenges → Participation).
  - **One habit per user per challenge:** if the user already has a habit for that challenge (for example after leaving and rejoining), it is restored to `active` instead of creating a duplicate.
  - **Challenge habits are uneditable by the participant.** The participant can't edit them, change their schedule, pause or resume them, or archive or restore them. They can still log them. Only challenge events change a challenge habit's status.
  - If the habit is created after the participant has already `failed`, it is archived.
  - Leaving or cancellation **archives** the challenge habit.
- **Privacy:** tenant admins see only **challenge progress**. They never see a user's other habits or raw logs.
- Wearable connections are also per user and tenant-agnostic.
- **One service:** `activity-service` owns habits, schedules, activity logs and daily completion. There is no separate habit service, and no replica tables or events between habits and activities.
- **Daily completion:**
  - `activity-service` keeps a `habit_days` row per habit per day, because deciding whether a day is complete needs the schedule, pauses and units.
  - Whenever a day's total or completion changes, it emits `activity.day.updated`.
  - **End-of-day job:** right after each UTC day ends, a job in `activity-service` adds a row with a total of 0 for every habit that:
    - was due that day;
    - wasn't paused or archived;
    - had no log.

    It emits `activity.day.updated` for each row, so analytics can detect missed days and break streaks.
  - A day can't change once it has ended, because only today can be logged. Each day is final after the job runs.
  - `analytics` owns streaks and summaries in DynamoDB.
- **Weekly completion (`times_per_week` habits):**
  - Completion is marked once the ISO week ends, at the end of Sunday (UTC), by the same end-of-day job.
  - `activity-service` records it in `habit_weeks` and emits `activity.week.updated`.
- **Every activity log belongs to a habit** (`habit_id` is required). Analytics and recommendations use all of a user's logs.
- **Habit status:** `active`, `paused` or `archived`.
  - **Pausing:**
    - Users can pause a habit and resume it later.
    - A paused habit **can still be logged**. Those logs feed analytics but don't count toward streaks.
    - A habit paused and resumed on the same day is **not** paused on that day.
  - **Archiving:**
    - Users can archive a habit, including a paused one. Archiving a paused habit **ends the pause**, and the status becomes `archived`.
    - An archived habit can be **restored**.
    - An archived habit **can still be logged**.
  - **Restoring:** resuming a paused habit or restoring an archived one always sets the status to `active`.
- **Schedule changes:**
  - A change applies **immediately**, from today.
  - If the schedule changes several times on the same day, the latest change wins.
- **Category:** chosen from a dropdown of the **interests catalog**. It's stored as an interest ID.
  - `activity-service` checks the interest ID with `user-service` over REST.
  - The catalog is cached in Redis in front of that call.
  - **Names:** habit names are unique per user across **all** statuses, for habits whose `source` isn't `challenge`. A new habit can't reuse the name of an archived habit. Challenge habits are exempt, so two challenges can share a `habit_name`.
- **Undo:**
  - A user can undo their own activity logs for **today** only.
  - An undone log is soft-deleted and the affected `habit_days` row is recalculated.
  - An undone log can't be restored.
- **Dates and times:**
  - All dates are **UTC** calendar dates.
  - Weeks follow **ISO**: Monday to Sunday, so in `days_of_week` 1 = Monday.
  - Timezones and a user-chosen start of week are out of scope.
- **Preferred time:** a habit's `preferred_time` is the habit's start time of day.
- **Out of scope:**
  - "avoid" habits, meaning habits about not doing something (every habit is a "build" habit for now);
  - notes on activity logs;
  - per-unit daily limits (`max_per_day`).
- **Logging window:** a user can log only **today** (UTC).
  - The user has to enter a day's data before that day ends.
  - Backdated logging and editing are out of scope, for both logs and habits.
  - Partner (wearable) events must be for **today** (UTC). Events for an earlier day are ignored.

### Challenge scopes

| `scope` | Created by | Visible to |
|---|---|---|
| `PLATFORM` | HabitLoop admins | Users whose interests overlap the challenge's interest tags (all users if it has no tags) |
| `TENANT` | Tenant owner or admin | All members of the tenant |
| `COMMUNITY` | Community admin (or tenant owner or admin) | Members of the community |
| `INVITE` | Tenant owner or admin, or community admin | Invited users and the creator |

- Every challenge has a `scope` and belongs to a tenant. `PLATFORM` challenges belong to the HabitLoop tenant.
- Users can't create challenges. Only admins do, as in the table above.
- **Interest tags** are allowed on `PLATFORM` and `TENANT` challenges.

### Challenges
- Each challenge has:
  - a **name** and an optional **description**;
  - a **planned start date** and an **end date**. A `times_per_week` challenge must start on a Monday and end on a Sunday, so it covers whole ISO weeks;
  - a **goal**, which is the habit template each participant gets: `habit_name`, frequency (`daily`, `specific_days` or `times_per_week`), `goal_type` (`times` or `amount`), times per day, target and unit, matching `activities.schedules`;
  - an optional **maximum number of participants**. No maximum means no limit.
- **Status:**
  - `scheduled` before the start date. Admins can edit the challenge.
  - `active` from the start date until the end date.
  - `completed` after its end date ends. The end date **is** a challenge day; a one-day challenge (start = end) is allowed.
  - `cancelled`:
    - an admin can cancel a challenge only while it's `scheduled`;
    - archiving its community also cancels it;
    - either way, participants are marked `cancelled` and their challenge habits are archived.
- **Locking:** once a challenge starts, it is **locked** and can no longer be edited (`schedule_locked`).
- Each challenge has a **join policy**. Under `OPEN`, users join directly. Under `APPROVAL`, users send a request to join.
- **Only tenant owners and admins can change the join policy** of their tenant's challenges.
- **Joining, requesting and leaving:**
  - A user can join a challenge or request to join it only before its planned start date, and only while it has fewer participants than its maximum.
  - A user can leave a challenge only before its planned start date.
- **Rejoining:** a user who `left` or `failed` can rejoin before the start date, under the same rules as joining.
- **Join requests:**
  - Tenant owners and admins of the challenge's tenant approve or reject them. Community admins do the same for community challenges.
  - Pending requests **don't count** toward the maximum.
  - No request can be approved once the challenge has started. Requests still pending at the start are marked `cancelled`.
- **Invites:**
  - Invites go **directly to a user**. There are no shareable codes.
  - Only members of the challenge's tenant can be invited.
  - Accepting an invite **joins the user directly**, if the maximum hasn't been reached, and increases the participant count.
  - A pending invite expires when the challenge starts.
- **Participation:** a participant's status is `pending_habit`, `active`, `left`, `failed` or `cancelled`.
  - Joining creates the participant as `pending_habit` and emits `challenge.joined`.
  - `activity-service` creates or restores the habit and emits `activity.habit.created`. `challenge-service` then sets `habit_id` and marks the participant `active`.
  - A participant still in `pending_habit` **after 3 hours** is marked `failed`, and their seat is freed.
  - Leaving marks the participant `left` and emits `challenge.left`. `activity-service` then archives the habit.
  - Cancellation marks participants `cancelled` and emits `challenge.cancelled`. `activity-service` then archives the challenge's habits.
- **Leaderboards and ranks** are in scope.
  - Participants are ranked within a challenge, and a final rank is set when the challenge ends.
  - **Ranking metric:** the number of completed periods. That means completed days for `daily` and `specific_days` challenges, and completed ISO weeks for `times_per_week` challenges. Ranks update live from `activity.day.updated` and `activity.week.updated`.
  - **Ties** share the same rank, with standard competition ranking (1, 1, 3), and tied users are sorted by name, ascending.
  - Analytics owns them (DynamoDB). Display names are fetched from `user-service` over REST, with a Redis cache in between.

### Analytics
- **Storage:** analytics data lives in **DynamoDB** (see §3). There are no replica tables.
  - Habit details (name, `goal_type`, unit, status, `source_challenge_id`) come from `activity-service` over REST, with a Redis cache in between.
  - User details come from `user-service` the same way.
- **Who sees what:**
  - Personal analytics (rollups, streaks, trends, cohort insights) are for the user only, read by `req.ctx.userId`.
  - **Challenge progress** is visible to the challenge's participants and to the tenant owners and admins of the challenge's tenant. It never includes other habits or raw logs.
- **Event handling:**
  - `activity.day.updated` and `activity.week.updated` carry a `version`. Analytics applies an event only when its version is newer than the stored one, using a conditional write, so duplicate and stale events do nothing.
- **Streaks:** analytics keeps both a **current** and a **longest** streak per habit.
  - The unit is **weeks** for `times_per_week` habits and **days** for every other habit.
  - Non-due, paused and archived days are **skipped**: they don't extend the streak and don't break it.
  - When an event arrives out of order, the streak is **recalculated from the stored history**.
- **Archived habits** stay part of analytics: their history, streaks and trends are kept and shown.
- **Challenge data:** challenge dates, tenant, frequency and participant status come from `challenge-service` over REST, with a Redis cache in between.
  - Analytics consumes `challenge.left`, `challenge.cancelled` and `challenge.participant.failed`. Participants who left, were cancelled or failed are **removed** from the leaderboard.
  - `challenge-service`'s daily job emits `challenge.completed` when a challenge completes. Analytics then sets the final ranks.
- **`analytics.updated`** is **batched per user**: at most one event per user per 5-minute window. It carries:
  `{ userId, windowStart, windowEnd, habits: [{ habitId, categoryInterestId, source, currentStreak, longestStreak, streakUnit, weekRate, trend }] }`
  - Only habits that changed in the window are included.
  - `weekRate` is this ISO week's completion rate, and `trend` is `up`, `down` or `flat`.
  - The recommendation service fetches anything else it needs over REST.
- **Leaderboard:** progress items carry a GSI (`GSI1PK = CHALLENGE#<challengeId>`, `GSI1SK = <999999 − completed periods, zero-padded>#<userId>`), so a query returns participants sorted by score, highest first.
  - Ranks are worked out at read time and are not stored.
  - `final_rank` is stored once, on `challenge.completed`.
  - Removed participants (left, cancelled, failed) lose their GSI attributes, so they drop off the leaderboard while their item is kept.
- **`activity.logged` isn't consumed by analytics.** The recommendation service consumes it for timing suggestions.
- **Completion trends:**
  - The weekly completion rate is completed due days divided by due days. For `times_per_week` habits, a week counts as completed when the weekly goal was met.
  - It is shown per habit and overall, for the last 8 ISO weeks, as a line chart in `chart-widget`.
  - A trend arrow compares this week with the average of the previous weeks. Within **±5 percentage points** counts as flat; above is up and below is down.
  - It is built from the weekly items (`WEEK#<monday>#HABIT#<habitId>`).
- **Cohort insights:**
  - A cohort is every user tracking habits in the same **category** (interest), across all of HabitLoop and not per tenant.
  - **Challenge habits and archived habits count.** A user is in a category's cohort for a 4-week window if they had at least one due day in that category during the window.
  - The user sees their own 4-week completion rate for that category next to the cohort's **average**. Other users' data is never shown.
  - An insight is shown only when the cohort has **at least 10 users**.
  - A nightly job (job role) writes the cohort averages.
- **Out of scope:** custom date ranges, "perfect day" and heatmaps.

### Recommendations
- **Timing suggestions** propose a new `preferred_time` for a habit, based on when the user actually logs it.
  - **Window:** only logs from the **last 1 month** are used. Older logs are ignored.
  - **Enough data first:** within that window, a habit needs at least **15 logs**. A habit logged once a day (`times_per_day = 1`) needs logs on at least **7 days**.
  - **Usual time:** the **median** of the log times in the window.
  - **When to suggest:** only when the median differs from `preferred_time` by **more than 20%** (the base of the percentage is still open). Otherwise no suggestion is made.
  - **Rounding:** the suggested time is rounded to the **nearest 15 minutes**.
- **Goal suggestions** propose a **lower daily goal** when the user consistently falls short of it.
  - Example: a habit of running 60 minutes daily, where the user runs about 40 minutes a day, gets the suggestion "set your goal to 45 minutes".
  - **Only lower, never higher.** Raising the goal again is the user's responsibility.
  - **Daily job:** each day, `recommendation-service` looks at the habit's latest **7 days** (or latest **15 logs**). If the goal is being met, there's no suggestion. If it isn't, it suggests again.
  - Challenge habits get no goal suggestion, because they're uneditable by the participant.
  - **Partner (wearable) logs count**, as well as manual ones.
  - **No preferred time, no suggestion:** habits without a `preferred_time` get no timing suggestion.
  - Challenge habits get no timing suggestion, because they're uneditable by the participant.

### Soft deletes (all services)
- Nothing is hard-deleted. Rows move to a final status (`archived`, `cancelled`, `left`, `rejected` and so on) or get `deleted_at`.
- App roles are granted `SELECT`, `INSERT` and `UPDATE`, never `DELETE`.

---

## 2. Authentication & request flow

```
Client ──► API Gateway (HTTP API)
             ├─ public routes: /auth/signup, /auth/login, /auth/refresh,
             │                 /auth/password-reset/*, /.well-known/jwks.json,
             │                 /integrations/webhooks/*
             │                 (services rate-limit these: 50 req/min per IP combined,
             │                  webhooks excluded; see §2 Accounts)
             └─ protected routes ─► Lambda authorizer
                                    verifies RS256 JWT (public key / JWKS)
                                    returns context { userId, name, email, tenantId, tenantRole }
             ──► forwards to the right service with headers:
                 x-user-id, x-user-name, x-user-email, x-tenant-id, x-tenant-role
                 (client-supplied copies stripped)
```

### Accounts
- **Signup** requires `email`, `password` and `name`.
  - Email must be unique, so signing up twice with the same email is rejected.
  - Joi checks that the email is in a valid format.
  - Passwords are stored only as a hash.
- **Password rules** (checked by Joi): at least 8 characters, with at least 1 letter, 1 number and 1 special character.
- **Login** requires `email` and `password`.
- **Rate limit:** all public (unauthenticated) routes share a combined limit of **50 requests per minute per IP**. `/integrations/webhooks/*` is **excluded** from this limit.
  - **Where it runs:** it's enforced in the services, not at the gateway. The middleware is `express-rate-limit` in `packages/common`, with counters stored in **Redis** so every container shares one count.
  - **Combined limit:** all limited routes use one limiter, with a single key per IP, so requests to any of them count toward the same 50.
  - **Client IP:** taken from `X-Forwarded-For`, with Express `trust proxy` set for the gateway → ALB hops.
  - **Over the limit:** the request gets `429` and never reaches the route handler.
  - **Redis:** a container in docker-compose locally, and Amazon ElastiCache for Redis in the data subnets on AWS.
- **Logout** revokes all of the user's refresh tokens, which signs the user out of HabitLoop.
- **Password reset:**
  - The user asks for a reset, and a reset link is emailed to their address with **Amazon SES**. The link expires after **5 minutes**.
  - Asking for a new link doesn't cancel earlier links that haven't expired yet.
  - If the email isn't registered, the response is the message "No user found with provided email".
  - The password reset routes are public.
  - The new password must follow the same password rules.
  - A successful reset revokes all of the user's refresh tokens.
  - Handling a reset link that is used more than once is out of scope for now.
- There is **no email verification** at signup.

### Tokens
- `user-service` issues **tenant-scoped access tokens**, valid for 15 minutes:
  `{ sub, name, email, tenantId, tenantRole, typ: "access", iss, aud, exp }`.
  - Services read the caller's own name and email from the token. Other users' details come from `user-service` over REST, with a Redis cache in between.
- **Login** returns an access token for the HabitLoop tenant plus a refresh token.
- **Refresh tokens:**
  - They are valid for **72 hours from login**. Rotation doesn't extend this.
  - They are stored hashed and are rotated on each use.
  - **Reuse detection:** if a refresh token that was already rotated is used again, all of the user's refresh tokens are revoked.
  - A refresh token is always tied to the HabitLoop tenant.
- **Refreshing the access token:** a refresh needs a valid refresh token.
  - **Proactive refresh:** when the current access token has **1 minute or less** left, the client refreshes. It presents that still-valid access token, and the new access token keeps the **same `tenantId`**.
    - If the user is no longer a member of that tenant, the new access token is for the **HabitLoop tenant** instead.
  - **Expired refresh:** if the access token presented has already expired, the new access token is for the **HabitLoop tenant**.
- **Switching tenant:** `POST /auth/switch-tenant { tenantId }` checks the membership and returns a new access token for that tenant.
- **Community roles are not in the JWT.** `challenge-service` looks them up per request.
- **Keys:** tokens are signed with **RS256**. The private key lives in Secrets Manager (a local env var during development). The public key is published at `/.well-known/jwks.json`.

### Service trust
- Services are reachable only through the gateway. In AWS that means private subnets, an internal ALB and a VPC Link.
- `packages/common` has a context middleware. It validates the `x-*` headers with Joi and sets `req.ctx = { userId, name, email, tenantId, tenantRole }`.
- **Webhooks** skip the JWT check and are verified with a per-partner HMAC signature instead.

---

## 3. Data architecture

### Postgres (RDS), shared and pooled
All services use **one database**. Each service owns its tables inside its own Postgres schema, and no service reads another service's schema directly.

**Migrations (all services):**
- **Tool:** `node-pg-migrate`, with plain `.sql` migration files that use `-- Up Migration` / `-- Down Migration` markers. No ORM: services query through the `pg` driver.
- **Location:** each service keeps its own migrations in `backend/apps/<service>/migrations/`, and its migration history in its own schema:
  - `node-pg-migrate up -m migrations --migrations-schema <schema> --create-schema`
  - Schemas are `users`, `activities`, `challenges` and `integrations`.
- **When they run:**
  - before the service starts;
  - locally, as a one-off docker-compose service;
  - on AWS, as a one-off ECS task.
- **Database roles:**
  - a **migration role** owns each schema and its tables;
  - an **app role** per service can read and write data but not change table structure;
  - a **job role** with `BYPASSRLS` runs background jobs (end-of-day, challenge status, pending-habit timeout).

  Every user and tenant table uses `FORCE ROW LEVEL SECURITY`.
- **Seed data:**
  - Seeds are SQL migrations in the owning service: the HabitLoop tenant, the first platform admin and the interests catalog in `user-service`, and `units` in `activity-service`.
  - Any credentials a seed needs come from the environment or Secrets Manager, never from the migration file.

| Schema | Tables | Isolation key |
|---|---|---|
| `users` | `users`, `refresh_tokens`, `interests`, `user_interests` | user |
| | `tenants (join_policy)` | global (directory-readable) |
| | `tenant_memberships (role)`, `tenant_invites`, `tenant_join_requests` | tenant |
| `challenges` | `communities (visibility, join_policy, status)`, `community_interests`, `community_members`, `community_join_requests`, `community_invites`, `challenges (scope, community_id?, name, description?, habit template, start_date, end_date, status, schedule_locked, max_participants?, participant_count, join_policy)`, `challenge_interests`, `challenge_invites`, `challenge_join_requests`, `challenge_participants (habit_id, status)` | tenant (participants: own rows from any tenant) |
| `activities` | `units` (global reference data), `habits (status)`, `schedules` (history), `habit_pauses`, `activity_logs (deleted_at)`, `habit_days`, `habit_weeks`, `idempotency_keys` | user |
| `integrations` | `connections`, `raw_partner_events` (unique `provider, external_event_id`) | user |

**Row-level security.** Each request runs in a transaction that sets the context from `req.ctx`:

```sql
SET LOCAL app.user_id = '...'; SET LOCAL app.tenant_id = '...'; SET LOCAL app.tenant_role = '...';
```

Policies:
- **User-scoped tables:** `user_id = current_setting('app.user_id')::uuid`
- **Tenant-scoped tables:** `tenant_id = current_setting('app.tenant_id')::uuid`
- **Challenges:** `scope = 'PLATFORM'` (in every tenant's feed), or the tenant policy combined with the scope rule: `TENANT` for any member, `COMMUNITY` for community members and community admins, and `INVITE` for invitees and the creator. Participants always see challenges they joined.
  - Matching `PLATFORM` challenges to the user's interests is an app-level filter, because interests live in `users`.
  - `challenge_participants` and `challenge_join_requests` allow the user's own rows from any tenant context, so a user in Acme can join a platform challenge.
  - `participant_count` changes only through `SECURITY DEFINER` seat functions with a guarded `UPDATE`, so concurrent joins can't exceed the maximum.
  - Full design: [docs/schemas/challenge-service.sql](schemas/challenge-service.sql).
- **Joining from outside a tenant:** users who aren't members of a tenant still need to see it in the directory and send it a join request.
  - `tenants` is not tenant-scoped, so the directory can read it.
  - Users can always create and read their own rows in `tenant_join_requests`, and accept invites addressed to them. The policy for these is `user_id = current_setting('app.user_id')::uuid`.
  - The directory query asks `challenge-service` for the IDs of tenants whose `community_interests` overlap the user's interests. It uses an internal endpoint that returns only tenant IDs.

### DynamoDB (analytics & recommendations)

| Item | PK | SK |
|---|---|---|
| User daily rollup | `USER#<userId>` | `DAY#<yyyy-mm-dd>#HABIT#<habitId>` |
| User habit week (trends) | `USER#<userId>` | `WEEK#<monday>#HABIT#<habitId>` |
| Cohort average | `COHORT#<interestId>` | `WEEK#<monday>` (user count, average completion rate) |
| User streak (current, longest) | `USER#<userId>` | `STREAK#HABIT#<habitId>` |
| Challenge progress (completed periods, final rank) | `TENANT#<tenantId>#CHALLENGE#<challengeId>` | `USER#<userId>` |
| Leaderboard index (GSI1 on progress items) | `GSI1PK = CHALLENGE#<challengeId>` | `GSI1SK = <999999 − completed periods, zero-padded>#<userId>` |
| Recommendation | `USER#<userId>` | `REC#<createdAt>#<id>` |

---

## 4. Services

| Service | Port | Responsibilities | Emits |
|---|---|---|---|
| user | 3001 | signup/login/refresh/switch-tenant, JWKS, profile, interests, tenants (create: platform admin only), join policy, invites, join requests | `user.registered`, `user.interests.updated`, `tenant.member.joined` |
| activity | 3002 | habits, schedules, activity logs (incl. idempotent internal log endpoint), daily and weekly completion (`habit_days`, `habit_weeks`); consumes `challenge.joined` (create or restore habit), `challenge.left`, `challenge.cancelled` and `challenge.participant.failed` (archive habit) | `activity.logged`, `activity.day.updated`, `activity.week.updated`, `activity.habit.created` |
| challenge | 3003 | communities, challenges, visibility rules, join requests, invites, participation, daily status job, 3-hour pending-habit timeout; consumes `activity.habit.created` | `challenge.joined`, `challenge.left`, `challenge.cancelled`, `challenge.participant.failed`, `challenge.completed` |
| integration | 3004 | partner connections, webhook ingestion, raw event store | `partner.event.received` |
| analytics | 3005 | consumes `activity.day.updated`, `activity.week.updated` → rollups, streaks, trends, challenge progress, leaderboards and ranks; `challenge.left`, `challenge.cancelled`, `challenge.participant.failed` (leaderboard removal) and `challenge.completed` (final ranks); nightly cohort job; dashboard queries | `analytics.updated` (batched per user) |
| recommendation | 3006 | timing/frequency suggestions, interest suggestions, apply-suggestion; consumes `activity.logged` (timing) and `analytics.updated` | `recommendation.created` |

Communication between services:
- **REST** for synchronous queries.
- **EventBridge** (custom bus `habitloop`) for side effects.

## 5. Integration event pipeline

```
Wearable ─► integration-service: verify HMAC, store raw event (RECEIVED)
         ─► EventBridge partner.event.received
         ─► Lambda partner-event-normalizer: Joi-validate, enrich (user, habit mapping), normalize
         ─► activity-service POST /internal/logs  (Idempotency-Key = provider:externalEventId)
         ─► EventBridge activity.day.updated ─► analytics (DynamoDB) ─► analytics.updated ─► recommendation
         ─► EventBridge activity.logged ─► recommendation (timing suggestions)
Events not dated today ─► ignored (raw event marked IGNORED), no activity log created
Failures ─► EventBridge retry policy ─► SQS DLQ (alarm on depth); raw event marked FAILED
```

---

## 6. Validation (Joi)

`packages/common/validation` provides:
- a `validate({ body, params, query })` Express middleware;
- Joi schemas for the gateway context headers;
- Joi schemas for **every event payload**, shared with the Lambdas.

Each service defines its own request schemas next to its routes.

---

## 7. Repository layout

```
backend/
  package.json              # npm workspaces: apps/*, packages/*, lambdas/*
  packages/common/          # ctx middleware, Joi validate, rate limiter (Redis), errors, logger, db (RLS tx), events
  apps/{user,activity,challenge,integration,analytics,recommendation}-service/
    <service>/migrations/   # node-pg-migrate .sql files (Postgres-owning services only)
  lambdas/{authorizer,partner-event-normalizer}/
frontend/                   # SvelteKit + runes; Lit components in src/lib/components
infrastructure/             # Terraform (AWS) + LocalStack bootstrap scripts
docs/
```

---

## 8. Frontend (Session 2)

**Routes:**
- `/onboarding` (profile, interests)
- `/dashboard`
- `/challenges` (feed: platform + current tenant)
- `/tenants` (directory, join or request, invites, switcher)
- `/communities/[id]`
- `/integrations`
- `/recommendations`
- `/admin` (tenant admins; platform admins also get tenant creation)

**Lit components:** `activity-summary`, `challenge-card`, `partner-tile`, `chart-widget`, `tenant-switcher`.

**Form actions:** create habit, log activity, accept invite, join tenant or request to join, link integration, apply recommendation.

**State:** rune-based stores (`$state`, `$derived`) per domain. After a log, the dashboard refreshes with `invalidate()`; device events arrive by SSE or polling.

---

## 9. Build phases

1. **Foundation**
   - Workspaces root and `packages/common`.
   - Postgres and Redis in compose.
   - `node-pg-migrate` setup with migration, app and job roles, plus a migrate step that runs before each service starts.
   - First migrations with RLS, plus seed data.
   - `user-service` auth (signup → auto-join HabitLoop, login, refresh, switch-tenant, logout, password reset, JWKS).
   - Lambda authorizer and API Gateway routes in LocalStack.
2. **Tenancy**
   - Tenant creation by platform admins, join policies, invites and join requests, interests and onboarding.
3. **Core domain**
   - `activity-service` (habits, schedules, logs).
   - `challenge-service` (communities, scopes, visibility, participation).
4. **Frontend**
   - The routes, components and rune state above.
5. **Event-driven**
   - `integration-service`, the EventBridge bus and rules, the normalizer Lambda and the DLQ.
   - LocalStack services: `apigatewayv2,lambda,events,sqs,dynamodb,secretsmanager,logs,iam,sts,ses`.
6. **Analytics & recommendations**
   - Rollups, streaks and challenge progress.
   - Timing and interest suggestions with an "Apply" action.
7. **AWS (Session 3)**
   - Network and edge: a VPC with public, app and data subnets; ALB; ACM/TLS; security groups and NACLs; S3 + CloudFront for the frontend.
   - Compute and images: ECS Fargate with auto scaling; ECR.
   - Data: RDS, DynamoDB, ElastiCache for Redis (rate-limit counters).
   - Events: EventBridge, Lambda.
   - Secrets: Secrets Manager.
   - Email: Amazon SES for password reset links. `user-service`'s task role gets SES send permission.
   - Access: one IAM task role per service (least privilege).
   - **CloudWatch** dashboards and alarms for p95 latency, 5xx errors, 401/403 spikes, DLQ depth and ECS task restarts.

---

## 10. Trade-offs addressed

- **Data isolation:**
  - Postgres row-level security on every table.
  - Tenant context comes only from the verified JWT.
  - Habits are user-scoped, so tenants can't see personal data.
- **Idempotency and retries:**
  - A unique constraint on partner event IDs, plus an `Idempotency-Key` header on internal log writes.
  - EventBridge retries and a DLQ.
- **Observability with strict network separation:**
  - Structured JSON logs with `requestId`, `userId` and `tenantId`, carried through gateway → service → event → Lambda.
  - CloudWatch dashboards for each service.
