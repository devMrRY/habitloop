# HabitLoop — Architecture & Implementation Plan

Requirements: [assignment.md](../assignment.md). This document records the design decisions and build order.

---

## 1. Domain model

### Tenants
- A **tenant is an organization**.
- **HabitLoop** is the platform tenant. Every user joins it automatically at signup.
- After signup, a user can join **any number of other tenants**, so users and tenants have a many-to-many relationship.
- **Only HabitLoop admins can create tenants.** When creating one, the admin names its first owner.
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
| Community | `ADMIN`, `MEMBER` | Community admins manage members and community challenges |

### Communities
- A tenant can contain many communities.
- Any member of the tenant can join a community. Community admins can also add or remove members.

### Interests
- There is a global catalog of interests, e.g. Running, Mindfulness, Reading, Sleep.
- **Onboarding:** right after the first login, a user with no interests is sent to `/onboarding/interests`.
- **Later changes:** the user can edit interests manually in settings, or accept a suggestion from the Recommendation Service.

### Habits (tenant-agnostic)
- Habits, schedules and activity logs belong to the **user**, not to any tenant.
- **Joining a challenge** links one of the user's habits to it through `challenge_participants.habit_id`. Logs for that habit then count toward the challenge.
- **Privacy:** tenant admins see only **challenge progress**. They never see a user's other habits or raw logs.
- Wearable connections are also per user and tenant-agnostic.

### Challenge scopes

| `scope` | Created by | Visible to |
|---|---|---|
| `PLATFORM` | HabitLoop admins | Users whose interests overlap the challenge's interest tags (all users if it has no tags) |
| `TENANT` | Tenant owner or admin | All members of the tenant |
| `COMMUNITY` | Community admin (or tenant owner or admin) | Members of the community |
| `INVITE` | Tenant owner or admin, or community admin | Invited users and the creator |

---

## 2. Authentication & request flow

```
Client ──► API Gateway (HTTP API)
             ├─ public routes: /auth/signup, /auth/login, /auth/refresh,
             │                 /.well-known/jwks.json, /integrations/webhooks/*
             └─ protected routes ─► Lambda authorizer
                                    verifies RS256 JWT (public key / JWKS)
                                    returns context { userId, tenantId, tenantRole }
             ──► forwards to the right service with headers:
                 x-user-id, x-tenant-id, x-tenant-role   (client-supplied copies stripped)
```

### Tokens
- `user-service` issues **tenant-scoped access tokens**, valid for 15 minutes:
  `{ sub, tenantId, tenantRole, typ: "access", iss, aud, exp }`.
- **Login** returns an access token for the HabitLoop tenant plus a refresh token. Refresh tokens are long-lived, stored hashed and rotated on each use.
- **Switching tenant:** `POST /auth/switch-tenant { tenantId }` checks the membership and returns a new access token for that tenant.
- **Community roles are not in the JWT.** `challenge-service` looks them up per request.
- **Keys:** tokens are signed with **RS256**. The private key lives in Secrets Manager (a local env var during development). The public key is published at `/.well-known/jwks.json`.

### Service trust
- Services are reachable only through the gateway. In AWS that means private subnets, an internal ALB and a VPC Link.
- `packages/common` has a context middleware. It validates the `x-*` headers with Joi and sets `req.ctx = { userId, tenantId, tenantRole }`.
- **Webhooks** skip the JWT check and are verified with a per-partner HMAC signature instead.

---

## 3. Data architecture

### Postgres (RDS), shared and pooled
All services use **one database**. Each service owns its tables inside its own Postgres schema, and no service reads another service's schema directly.

| Schema | Tables | Isolation key |
|---|---|---|
| `users` | `users`, `refresh_tokens`, `interests`, `user_interests` | user |
| | `tenants (join_policy)`, `tenant_memberships (role)`, `tenant_invites`, `tenant_join_requests` | tenant |
| `challenges` | `communities`, `community_members (role)`, `challenges (scope, community_id?)`, `challenge_interests`, `challenge_invites`, `challenge_participants (habit_id)` | tenant |
| `activities` | `habits`, `schedules`, `activity_logs` | user |
| `integrations` | `connections`, `raw_partner_events` (unique `provider, external_event_id`) | user |

**Row-level security.** Each request runs in a transaction that sets the context from `req.ctx`:

```sql
SET LOCAL app.user_id = '...'; SET LOCAL app.tenant_id = '...';
```

Policies:
- **User-scoped tables:** `user_id = current_setting('app.user_id')::uuid`
- **Tenant-scoped tables:** `tenant_id = current_setting('app.tenant_id')::uuid`
- **Challenges:** tenant policy `OR (tenant_id = <HABITLOOP_ID> AND scope = 'PLATFORM')`, so platform challenges appear in every tenant's feed.

### DynamoDB (analytics & recommendations)

| Item | PK | SK |
|---|---|---|
| User daily rollup | `USER#<userId>` | `DAY#<yyyy-mm-dd>#HABIT#<habitId>` |
| User streak | `USER#<userId>` | `STREAK#HABIT#<habitId>` |
| Challenge progress | `TENANT#<tenantId>#CHALLENGE#<challengeId>` | `USER#<userId>` |
| Recommendation | `USER#<userId>` | `REC#<createdAt>#<id>` |

---

## 4. Services

| Service | Port | Responsibilities | Emits |
|---|---|---|---|
| user | 3001 | signup/login/refresh/switch-tenant, JWKS, profile, interests, tenants (create: platform admin only), join policy, invites, join requests | `user.registered`, `user.interests.updated`, `tenant.member.joined` |
| activity | 3002 | habits, schedules, activity logs (incl. idempotent internal log endpoint) | `activity.logged` |
| challenge | 3003 | communities, challenges, visibility rules, invites, participation | `challenge.joined` |
| integration | 3004 | partner connections, webhook ingestion, raw event store | `partner.event.received` |
| analytics | 3005 | consumes `activity.logged` → rollups, streaks, challenge progress; dashboard queries | `analytics.updated` |
| recommendation | 3006 | timing/frequency suggestions, interest suggestions, apply-suggestion | `recommendation.created` |

Communication between services:
- **REST** for synchronous queries.
- **EventBridge** (custom bus `habitloop`) for side effects.

## 5. Integration event pipeline

```
Wearable ─► integration-service: verify HMAC, store raw event (RECEIVED)
         ─► EventBridge partner.event.received
         ─► Lambda partner-event-normalizer: Joi-validate, enrich (user, habit mapping), normalize
         ─► activity-service POST /internal/logs  (Idempotency-Key = provider:externalEventId)
         ─► EventBridge activity.logged ─► analytics (DynamoDB) ─► recommendation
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
  packages/common/          # ctx middleware, Joi validate, errors, logger, db (RLS tx), events
  apps/{user,activity,challenge,integration,analytics,recommendation}-service/
  lambdas/{authorizer,partner-event-normalizer}/
  db/migrations/            # per-schema migrations + seed (HabitLoop tenant, platform admin, interests)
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
   - Postgres in compose, migrations and RLS, plus seed data.
   - `user-service` auth (signup → auto-join HabitLoop, login, refresh, switch-tenant, JWKS).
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
   - LocalStack services: `apigatewayv2,lambda,events,sqs,dynamodb,secretsmanager,logs,iam,sts`.
6. **Analytics & recommendations**
   - Rollups, streaks and challenge progress.
   - Timing and interest suggestions with an "Apply" action.
7. **AWS (Session 3)**
   - Network and edge: a VPC with public, app and data subnets; ALB; ACM/TLS; security groups and NACLs; S3 + CloudFront for the frontend.
   - Compute and images: ECS Fargate with auto scaling; ECR.
   - Data: RDS, DynamoDB.
   - Events: EventBridge, Lambda.
   - Secrets: Secrets Manager.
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
