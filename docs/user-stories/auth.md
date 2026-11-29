# User stories: Signup, login and request authentication

Source: docs/PLAN.md

Stories are ordered by dependency and belong to build phase 1 (Foundation), except US-AUTH-10 and US-AUTH-11, which belong to phase 2 (Tenancy: platform admins, interests and onboarding).

## US-AUTH-01: Publish token signing keys

**Description**
As the user service, I want to sign access tokens with an RS256 private key and publish the matching public key, so that the gateway and services can verify tokens without holding the private key.

**Acceptance criteria**
1. `user-service` signs access tokens with **RS256**.
2. The private key comes from Secrets Manager in AWS and from an environment variable during local development. It is never in the code or the container image.
3. The public key is published at `/.well-known/jwks.json`.
4. `/.well-known/jwks.json` is a public route on the API Gateway, so no token is needed.

**Plan reference:** §2 Tokens (Keys), §2 Authentication & request flow

## US-AUTH-02: Sign up

**Description**
As a user, I want to sign up with my email, password and name, so that I can start using HabitLoop.

**Acceptance criteria**
1. `/auth/signup` is a public route on the API Gateway, so no token is needed.
2. Signup requires `email`, `password` and `name`. A request missing any of them is rejected.
3. The Joi schema checks that `email` is in a valid format.
4. The Joi schema checks the password rules: at least 8 characters, with at least 1 letter, 1 number and 1 special character. A password that breaks any rule is rejected.
5. Email must be unique. A signup with an email that's already registered is rejected, and no second user is created.
6. The password is stored only as a hash in `users.users`. The plaintext password is never stored.
7. Every new user becomes a member of the HabitLoop tenant automatically with the `MEMBER` role, recorded in `users.tenant_memberships`. No join request or invite is involved.
8. `user-service` emits `user.registered` for the new user.
9. The Joi schema for the signup request lives next to the route in `user-service`.
10. Signup involves no email verification step.
11. `/auth/signup` counts toward the combined limit of 50 requests per minute per IP for public routes (US-AUTH-12).

**Plan reference:** §1 Tenants, §1 Roles (Default role), §2 Accounts, §3 Postgres (RDS), §4 Services, §6 Validation (Joi)

## US-AUTH-03: Log in

**Description**
As a user, I want to log in with my email and password, so that I receive the tokens I need to use HabitLoop.

**Acceptance criteria**
1. `/auth/login` is a public route on the API Gateway, so no token is needed.
2. Login requires `email` and `password`. A wrong email or password doesn't return any tokens.
3. A successful login returns an access token for the **HabitLoop tenant** and a refresh token.
4. The access token contains `{ sub, name, email, tenantId, tenantRole, typ: "access", iss, aud, exp }`, where `tenantId` is the HabitLoop tenant and `tenantRole` is the user's role there. It is valid for 15 minutes.
5. The refresh token is valid for 72 hours from login and is stored hashed in `users.refresh_tokens`.
6. Community roles are not included in the token.
7. `/auth/login` counts toward the combined limit of 50 requests per minute per IP for public routes (US-AUTH-12).
8. The login request body is validated with a Joi schema.

**Plan reference:** §2 Accounts, §2 Tokens, §3 Postgres (RDS), §6 Validation (Joi)

## US-AUTH-04: Refresh the access token

**Description**
As a user, I want to exchange my refresh token for a new access token without losing my active tenant, so that I stay signed in and in the same tenant after my 15-minute access token expires.

**Acceptance criteria**
1. `/auth/refresh` is a public route on the API Gateway, so no access token is needed.
2. A refresh needs a valid refresh token. It returns a new access token and a new refresh token, because refresh tokens are rotated on every use.
3. A refresh token can't be used more than 72 hours after the login that issued it. Rotating it doesn't extend this.
4. A revoked refresh token can't be used.
5. If a refresh token that was already rotated is used again, all of the user's refresh tokens are revoked.
6. Refresh tokens are always tied to the HabitLoop tenant.
7. The client refreshes when its access token has 1 minute or less left. When the access token it presents is still valid, the new access token has the **same `tenantId`**, and its `tenantRole` is the user's role in that tenant.
8. If, at a proactive refresh, the user is no longer a member of that tenant, the new access token is for the **HabitLoop tenant**.
9. When the access token presented has already expired, the new access token is for the **HabitLoop tenant**.
10. Refresh tokens are stored hashed.
11. `/auth/refresh` counts toward the combined limit of 50 requests per minute per IP for public routes (US-AUTH-12).

**Plan reference:** §2 Tokens

## US-AUTH-05: Switch the active tenant

**Description**
As a user, I want to switch my active tenant to another tenant I belong to, so that my requests run in that tenant's context.

**Acceptance criteria**
1. `POST /auth/switch-tenant { tenantId }` is a protected route, so it needs a valid access token.
2. `user-service` checks that the caller is a member of `tenantId` in `users.tenant_memberships`.
3. For a member, it returns a new access token whose `tenantId` is the requested tenant and whose `tenantRole` is the caller's role there.
4. A caller who isn't a member of the requested tenant doesn't receive a token for it.
5. Later requests take `tenantId` and `tenantRole` only from the new token, never from a request body.

**Plan reference:** §2 Tokens, §10 Trade-offs addressed (Data isolation)

## US-AUTH-06: Log out

**Description**
As a user, I want to log out, so that my session ends and my refresh tokens can't be used any more.

**Acceptance criteria**
1. Logging out revokes **all** of the user's refresh tokens, not only the current one.
2. After logout, none of the user's revoked refresh tokens can get new access tokens, so the user is signed out of HabitLoop.

**Plan reference:** §2 Accounts, §2 Tokens

## US-AUTH-07: Reset a forgotten password

**Description**
As a user, I want to reset my password, so that I can get back into my account if I forget it.

**Acceptance criteria**
1. The password reset routes (`/auth/password-reset/*`) are public on the API Gateway, so no token is needed.
2. When a registered user asks for a reset, a link to reset the password is emailed to their address with Amazon SES.
3. When the email isn't registered, the response is the message "No user found with provided email", and no email is sent.
4. The reset link expires 5 minutes after it is issued. An expired link can't be used to set a password.
5. Asking for a new reset link doesn't cancel earlier links that haven't expired yet.
6. The new password follows the same Joi password rules as signup: at least 8 characters, with at least 1 letter, 1 number and 1 special character.
7. The new password is stored only as a hash.
8. After a reset, the user can log in with the new password and no longer with the old one.
9. A successful reset revokes all of the user's refresh tokens.
10. The password reset routes count toward the combined limit of 50 requests per minute per IP for public routes (US-AUTH-12).
11. `user-service` has an IAM permission to send email with SES.

**Plan reference:** §2 Accounts, §2 Authentication & request flow, §4 Services, §6 Validation (Joi)

## US-AUTH-08: Verify tokens at the API Gateway

**Description**
As the system, I want the API Gateway to verify every request to a protected route before forwarding it, so that only authenticated requests reach the services.

**Acceptance criteria**
1. Protected routes use a Lambda authorizer that verifies the RS256 JWT with the public key from `/.well-known/jwks.json`.
2. The public routes are `/auth/signup`, `/auth/login`, `/auth/refresh`, `/auth/password-reset/*`, `/.well-known/jwks.json` and `/integrations/webhooks/*`. Every other route is protected.
3. When verification succeeds, the authorizer returns the context `{ userId, name, email, tenantId, tenantRole }`.
4. The gateway forwards the request to the right service with the headers `x-user-id`, `x-user-name`, `x-user-email`, `x-tenant-id` and `x-tenant-role` from the authorizer context.
5. Any `x-user-id`, `x-user-name`, `x-user-email`, `x-tenant-id` or `x-tenant-role` header sent by the client is stripped before forwarding.
6. A request with a missing or invalid token doesn't reach any service.
7. During local development, the same authorizer and routes run on LocalStack (API Gateway).

**Plan reference:** §2 Authentication & request flow, §2 Service trust, §9 Build phases (1. Foundation)

## US-AUTH-09: Read the request context in every service

**Description**
As a backend service, I want a shared middleware that reads and validates the gateway's context headers, so that every service identifies the caller's user, tenant and role the same way.

**Acceptance criteria**
1. `packages/common` provides a context middleware that validates the `x-user-id`, `x-user-name`, `x-user-email`, `x-tenant-id` and `x-tenant-role` headers with Joi.
2. When the headers are valid, the middleware sets `req.ctx = { userId, name, email, tenantId, tenantRole }`.
3. A request whose context headers fail validation doesn't reach the route handler.
4. Each request's database work runs in a transaction that sets `app.user_id`, `app.tenant_id` and `app.tenant_role` from `req.ctx` (`SET LOCAL`), so row-level security policies apply.
5. Services can be reached only through the gateway. In AWS that means private subnets, an internal ALB and a VPC Link.

**Plan reference:** §2 Service trust, §3 Postgres (RDS) Row-level security, §6 Validation (Joi), §7 Repository layout

## US-AUTH-10: Seed the first HabitLoop admin and appoint more

**Description**
As a HabitLoop admin, I want the first platform admin to exist from the seed and to be able to appoint other HabitLoop admins, so that the platform can be administered from day one.

**Acceptance criteria**
1. The database seed creates the HabitLoop tenant and the first HabitLoop admin.
2. A HabitLoop admin can make another user a HabitLoop admin.
3. Only HabitLoop admins can appoint HabitLoop admins. Requests from anyone else are rejected.
4. No admin can remove another admin's role.

**Plan reference:** §1 Roles (Platform admins), §7 Repository layout (seed)

## US-AUTH-11: Choose interests after the first login

**Description**
As a user, I want to choose my interests right after my first login, so that HabitLoop can show me platform challenges and tenants that match them.

**Acceptance criteria**
1. Right after the first login, a user with no interests is sent to `/onboarding/interests`.
2. The user picks interests from the global interests catalog, which includes an **"Other"** option. Users can't create their own interests.
3. The user must choose at least one interest. Saving with none selected is rejected.
4. The chosen interests are stored in `users.user_interests`, and `user-service` emits `user.interests.updated`.
5. A user who already has interests isn't sent to `/onboarding/interests`.

**Plan reference:** §1 Interests, §1 Tenants (Tenant directory), §1 Challenge scopes, §3 Postgres (RDS), §4 Services, §8 Frontend

## US-AUTH-12: Rate-limit public routes per IP

**Description**
As the system, I want to limit how many requests each IP address can make to the public routes, so that unauthenticated endpoints are protected from abuse.

**Acceptance criteria**
1. `packages/common` provides a rate-limit middleware built on `express-rate-limit`, with its counters stored in Redis.
2. All public routes except `/integrations/webhooks/*` share one combined limit of 50 requests per minute per IP. The public routes are `/auth/signup`, `/auth/login`, `/auth/refresh`, `/auth/password-reset/*` and `/.well-known/jwks.json`.
3. Requests to any of these routes from the same IP count toward the same limit.
4. `/integrations/webhooks/*` isn't rate-limited by this middleware.
5. The client IP comes from `X-Forwarded-For`, with Express `trust proxy` configured for the gateway → ALB hops.
6. A request over the limit receives `429` and doesn't reach the route handler.
7. Because the counters live in Redis, the limit holds across all running containers of a service.
8. Redis runs as a docker-compose container during local development and as Amazon ElastiCache for Redis in the data subnets on AWS.

**Plan reference:** §2 Accounts (Rate limit), §2 Authentication & request flow, §7 Repository layout, §9 Build phases (1. Foundation, 7. AWS)

## Out of scope

- Handling a password reset link that is used more than once (§2 Accounts).
- Users creating their own interests (§1 Interests).
