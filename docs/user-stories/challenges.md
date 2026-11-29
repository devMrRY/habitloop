# User stories: Communities and challenges (challenge-service)

Source: docs/PLAN.md

These stories cover `challenge-service`, which owns communities, challenges, visibility rules, join requests, invites and participation. They belong to build phase 3 (Core domain). The directory endpoint (US-COMMUNITY-08) supports phase 2 (Tenancy). Leaderboards are served by analytics (phase 6), and are listed here because participation feeds them.

Community roles are `ADMIN` and `MEMBER`. Tenant owners and admins are community admins by default in every community of their tenant. Nothing is hard-deleted. The schema design is in [docs/schemas/challenge-service.sql](../schemas/challenge-service.sql).

## US-COMMUNITY-01: Create a community

**Description**
As a tenant owner or admin, I want to create a community in my tenant, so that members can gather around a topic.

**Acceptance criteria**
1. Only the tenant's owners and admins can create a community. Requests from anyone else are rejected.
2. The community belongs to the caller's active tenant (`req.ctx.tenantId`), never to a tenant ID sent in the request body.
3. A community has:
   - a `name` and an optional `description`;
   - a `visibility` of `PUBLIC` or `PRIVATE`;
   - a `join_policy` of `OPEN`, `APPROVAL` or `INVITE`.

   A new community has the status `active`.
4. The community is tagged with interests from the global catalog, stored in `challenges.community_interests`.
5. A `PRIVATE` community is hidden from non-members.
6. Row-level security limits community tables to the active tenant (`tenant_id = current_setting('app.tenant_id')::uuid`).
7. The request body is validated with a Joi schema in `challenge-service`.

**Plan reference:** §1 Communities, §1 Roles, §3 Postgres (RDS), §6 Validation (Joi)

## US-COMMUNITY-02: Join an open community

**Description**
As a tenant member, I want to join a community with the `OPEN` join policy, so that I can take part in it right away.

**Acceptance criteria**
1. Only members of the tenant can join its communities.
2. Under `OPEN`, the user becomes a member immediately, with the `MEMBER` role, stored in `challenges.community_members`.

**Plan reference:** §1 Communities, §1 Roles

## US-COMMUNITY-03: Request to join an approval community

**Description**
As a tenant member, I want to request to join a community with the `APPROVAL` join policy, so that I can join once a community admin approves.

**Acceptance criteria**
1. Under `APPROVAL`, the user sends a join request, stored in `challenges.community_join_requests`.
2. Community admins approve or reject the request. Approval makes the user a `MEMBER`.
3. Requests are never deleted. They end as `approved`, `rejected` or `cancelled`.

**Plan reference:** §1 Communities, §1 Soft deletes

## US-COMMUNITY-04: Invite a member to an invite-only community

**Description**
As a community admin, I want to invite a tenant member directly to a community with the `INVITE` join policy, so that only the people I choose can join.

**Acceptance criteria**
1. Community admins invite users directly. Invites are stored in `challenges.community_invites`.
2. An invite expires 7 days after it is sent. An expired invite can't be accepted.
3. Accepting a valid invite makes the user a `MEMBER`.

**Plan reference:** §1 Communities

## US-COMMUNITY-05: Leave a community

**Description**
As a community member, I want to leave a community on my own, so that I'm no longer part of it.

**Acceptance criteria**
1. A member can leave a community without an admin.
2. The membership row is kept and marked as left, not deleted.

**Plan reference:** §1 Communities, §1 Soft deletes

## US-COMMUNITY-06: Manage community members and admins

**Description**
As a community admin, I want to add and remove members of my community, so that I can manage who belongs to it.

**Acceptance criteria**
1. Community admins, including tenant owners and admins by default, can add tenant members to the community and remove members from it.
2. Other users can't add or remove members.
3. A removed member's row is kept and marked as removed, not deleted.
4. Community roles are `ADMIN` and `MEMBER`. `challenge-service` looks up the caller's community role in `community_members` for each request, because community roles aren't in the JWT.
5. Tenant owners, tenant admins and community admins can appoint a member as community `ADMIN`.
6. Only tenant owners and admins can remove a community admin. Community admins can't remove each other.

**Plan reference:** §1 Communities, §1 Roles, §2 Tokens, §1 Soft deletes

## US-COMMUNITY-07: Archive a community

**Description**
As a community admin, I want to archive a community, so that it is retired permanently.

**Acceptance criteria**
1. Archiving sets the status to `archived`. An archived community can't be restored.
2. Archiving marks the community's `scheduled` and `active` challenges `cancelled`. `completed` challenges stay `completed`.
3. Participants of the cancelled challenges are marked `cancelled`. `challenge-service` emits `challenge.cancelled`, and `activity-service` archives their challenge habits.
4. Pending join requests and invites are marked `cancelled`, and the community's members are marked `cancelled`.
5. Nothing is deleted.

**Plan reference:** §1 Communities, §1 Challenges (Status, Participation), §1 Soft deletes

## US-COMMUNITY-08: Find tenants by community interests

**Description**
As the user service, I want to get the IDs of tenants whose communities match a user's interests, so that the tenant directory can show those tenants.

**Acceptance criteria**
1. `challenge-service` exposes an internal endpoint that takes interest IDs and returns the IDs of tenants with an active `PUBLIC` community whose `community_interests` overlap them.
2. `PRIVATE` communities never count toward the match.
3. The endpoint returns only tenant IDs.
4. `user-service` calls it over REST when building the tenant directory.

**Plan reference:** §1 Tenants (Tenant directory), §3 Postgres (RDS) Joining from outside a tenant

## US-CHALLENGE-01: Create a challenge

**Description**
As an admin allowed by the challenge's scope, I want to create a challenge with a goal, so that users can take part in it.

**Acceptance criteria**
1. Who can create each `scope`:
   - `PLATFORM`: HabitLoop admins;
   - `TENANT`: tenant owners and admins;
   - `COMMUNITY`: community admins (including tenant owners and admins);
   - `INVITE`: tenant owners and admins, or community admins.

   Requests from anyone else are rejected. Users can't create challenges.
2. A challenge belongs to the caller's active tenant. `PLATFORM` challenges belong to the HabitLoop tenant. A `COMMUNITY` challenge has a `community_id` in the same tenant.
3. A challenge has:
   - a `name` and an optional `description`;
   - a planned `start_date` and an `end_date` (a `times_per_week` challenge starts on a Monday and ends on a Sunday);
   - a `join_policy` of `OPEN` or `APPROVAL`;
   - an optional `max_participants`;
   - a goal, which is the habit template: `habit_name`, frequency, `goal_type`, times per day, target and unit, matching `activities.schedules`.
4. `PLATFORM` and `TENANT` challenges can have interest tags, stored in `challenges.challenge_interests`.
5. A new challenge has the status `scheduled`.
6. The request body is validated with a Joi schema in `challenge-service`.

**Plan reference:** §1 Challenge scopes, §1 Challenges, §1 Roles, §6 Validation (Joi)

## US-CHALLENGE-02: Invite users to an invite-only challenge

**Description**
As the creator of an `INVITE` challenge, I want to invite users directly, so that only they can see and join it.

**Acceptance criteria**
1. Invites go directly to a user and are stored in `challenges.challenge_invites`. There are no shareable codes.
2. Only members of the challenge's tenant can be invited.
3. An `INVITE` challenge is visible only to invited users and its creator.
4. Accepting an invite joins the user directly, if `max_participants` hasn't been reached, and increases the participant count. Joining then continues as in US-CHALLENGE-08 and 09.
5. A pending invite expires when the challenge starts.

**Plan reference:** §1 Challenge scopes, §1 Challenges (Invites)

## US-CHALLENGE-03: Browse the challenge feed

**Description**
As a user, I want to see the challenges available to me, so that I can choose ones to join.

**Acceptance criteria**
1. The feed at `/challenges` shows platform challenges plus challenges of the user's current tenant.
2. Visibility follows the scope:
   - `PLATFORM`: users whose interests overlap its tags, or all users if it has no tags;
   - `TENANT`: all members of the tenant;
   - `COMMUNITY`: members of the community and community admins;
   - `INVITE`: invited users and the creator.
3. Participants always see challenges they joined.
4. Row-level security enforces the scope rules. Interest matching for `PLATFORM` challenges is an app-level filter, because interests live in `users`.
5. Each challenge is shown with the `challenge-card` Lit component.

**Plan reference:** §1 Challenge scopes, §3 Postgres (RDS) Row-level security, §8 Frontend

## US-CHALLENGE-04: Edit a scheduled challenge

**Description**
As an admin of a challenge, I want to edit it before it starts, so that I can fix its details while nobody has started yet.

**Acceptance criteria**
1. A challenge can be edited only while its status is `scheduled`.
2. Once the challenge starts, `schedule_locked` is true and the challenge can't be edited.
3. The request body is validated with a Joi schema in `challenge-service`.

**Plan reference:** §1 Challenges (Status, Locking)

## US-CHALLENGE-05: Change a challenge's join policy

**Description**
As a tenant owner or admin, I want to change the join policy of my tenant's challenges, so that I control whether users join directly or ask first.

**Acceptance criteria**
1. Only owners and admins of the challenge's tenant can change its `join_policy`. For `PLATFORM` challenges that means HabitLoop admins. Community admins who aren't tenant owners or admins can't.
2. The `join_policy` is `OPEN` or `APPROVAL`.

**Plan reference:** §1 Challenges, §1 Roles

## US-CHALLENGE-06: Cancel a challenge

**Description**
As an admin of a challenge, I want to cancel it before it starts, so that it doesn't run.

**Acceptance criteria**
1. A challenge can be cancelled only while its status is `scheduled`.
2. Cancelling sets the status to `cancelled`. The challenge isn't deleted.
3. Its participants are marked `cancelled`.
4. `challenge-service` emits `challenge.cancelled`, and `activity-service` archives the participants' challenge habits.

**Plan reference:** §1 Challenges (Status, Participation), §1 Soft deletes

## US-CHALLENGE-07: Move challenges through their status

**Description**
As the challenge service, I want each challenge's status to follow its dates, so that joining, leaving and editing follow the right rules.

**Acceptance criteria**
1. A challenge is `scheduled` before its planned start date and `active` from the start date through the end date. The end date is a challenge day, and the challenge becomes `completed` after it ends.
2. `schedule_locked` is true whenever the status isn't `scheduled`.
3. When a challenge starts, its remaining pending join requests are marked `cancelled`.

**Plan reference:** §1 Challenges (Status, Locking, Join requests)

## US-CHALLENGE-08: Join or rejoin an open challenge

**Description**
As a user, I want to join a challenge with the `OPEN` join policy, so that I can take part right away.

**Acceptance criteria**
1. A user can join only a challenge they can see (US-CHALLENGE-03).
2. Joining is allowed only before the planned start date, and only while the challenge has fewer participants than `max_participants` (when it has one).
3. Concurrent joins can't take a challenge over `max_participants`.
4. The participant is stored in `challenges.challenge_participants` with the status `pending_habit`, and `challenge-service` emits `challenge.joined`.
5. A user in another tenant can join a `PLATFORM` challenge. The participant row belongs to the challenge's tenant.
6. A user who `left` or `failed` can rejoin before the start date, under the same rules.

**Plan reference:** §1 Challenges (Joining, Rejoining, Participation), §3 Postgres (RDS) Row-level security

## US-CHALLENGE-09: Create or restore the challenge habit

**Description**
As the activity service, I want to give a participant a habit built from the challenge's goal when they join, so that their logs count toward the challenge.

**Acceptance criteria**
1. `activity-service` consumes `challenge.joined`.
2. If the user has no habit for that challenge yet, it creates one from the challenge's habit template, named `<habit_name>_challenge`, with `source = 'challenge'` and `source_challenge_id` set to the challenge.
3. If the user already has a habit for that challenge, it is restored to `active`. No duplicate is created.
4. Challenge habits are exempt from the unique habit name rule.
5. A challenge habit is uneditable by the participant. They can't edit it, change its schedule, pause or resume it, or archive or restore it. They can still log it.
6. `activity-service` emits `activity.habit.created`. `challenge-service` consumes it, sets `challenge_participants.habit_id`, and marks the participant `active`.
7. Logs for that habit count toward the challenge.

**Plan reference:** §1 Habits (Joining a challenge, Names), §1 Challenges (Participation), §4 Services

## US-CHALLENGE-10: Fail participants whose habit wasn't created

**Description**
As the challenge service, I want to fail participants whose habit isn't created in time, so that their seats aren't held forever.

**Acceptance criteria**
1. A participant still in `pending_habit` 3 hours after joining is marked `failed`.
2. Their seat is freed, so it no longer counts toward `max_participants`.
3. If the habit is created after the participant has failed, it is archived.
4. A failed participant can join again before the start date.

**Plan reference:** §1 Challenges (Participation)

## US-CHALLENGE-11: Request to join an approval challenge

**Description**
As a user, I want to request to join a challenge with the `APPROVAL` join policy, so that I can take part once an admin approves.

**Acceptance criteria**
1. Under `APPROVAL`, the user sends a request, stored in `challenges.challenge_join_requests`.
2. A request can be sent only before the planned start date, and only while the challenge isn't full.
3. Tenant owners and admins of the challenge's tenant approve or reject requests. Community admins also do this for community challenges.
4. Pending requests don't count toward `max_participants`.
5. No request can be approved once the challenge has started.
6. Approving makes the user a participant, as in US-CHALLENGE-08 and 09.
7. Requests are never deleted. They end as `approved`, `rejected` or `cancelled`.

**Plan reference:** §1 Challenges (Joining, Join requests), §1 Soft deletes

## US-CHALLENGE-12: Leave a challenge

**Description**
As a participant, I want to leave a challenge before it starts, so that I'm not committed to a challenge I no longer want.

**Acceptance criteria**
1. A participant can leave only before the planned start date.
2. Leaving marks the participant `left`. The row isn't deleted, and the seat is freed.
3. `challenge-service` emits `challenge.left`. `activity-service` consumes it and archives the challenge habit.

**Plan reference:** §1 Challenges (Joining, Participation), §1 Habits (Joining a challenge)

## US-CHALLENGE-13: See a challenge leaderboard

**Description**
As a participant, I want to see a ranked leaderboard for a challenge, so that I can compare my progress with other participants.

**Acceptance criteria**
1. Analytics owns leaderboards and ranks in DynamoDB.
2. Participants are ranked by the number of completed periods: completed days for `daily` and `specific_days` challenges, and completed ISO weeks for `times_per_week` challenges.
3. Ranks update as `activity.day.updated` and `activity.week.updated` arrive. A final rank is set when the challenge is completed.
4. Tied participants get the same rank, using standard competition ranking (1, 1, 3), and are listed by name, ascending.
5. Display names come from `user-service` over REST, with a Redis cache in between.
6. The leaderboard shows challenge progress only, never a participant's other habits or raw logs.

**Plan reference:** §1 Challenges (Leaderboards and ranks), §1 Habits (Privacy), §3 DynamoDB, §4 Services
