-- =====================================================================
-- challenge-service: Postgres schema (design proposal, revision 2)
-- Owns: communities, community_interests, community_members,
--       community_join_requests, community_invites,
--       challenges, challenge_interests, challenge_participants,
--       challenge_join_requests, challenge_invites
-- Conventions:
--   * UTC dates; the database/session TimeZone must be 'UTC'.
--   * Policy-like enums are UPPERCASE (scope, join_policy, visibility, role);
--     statuses are lowercase (as in PLAN.md and activity-service).
--   * No hard deletes (all services): rows move to a final status or get
--     deleted_at. The app role is granted SELECT, INSERT, UPDATE only.
--   * tenant_id is never NULL. HabitLoop is a real tenant (habitloop_tenant_id()).
--   * Leaderboards, ranks and challenge progress live in analytics (DynamoDB).
--     Rank = completed periods (days, or ISO weeks for times_per_week),
--     competition ranking (1, 1, 3), ties sorted by name ascending.
--     User names come from user-service over REST (Redis cache).
--   * RLS isolates tenants and enforces visibility and admin rights. Finer
--     rules (only tenant admins change join_policy, dates) are app checks.
-- Request transactions must SET LOCAL app.user_id, app.tenant_id, app.tenant_role.
-- Requires Postgres 15+. Becomes node-pg-migrate migrations in
-- backend/apps/challenge-service/migrations/ (no explicit BEGIN/COMMIT).
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS challenges;
SET search_path = challenges;

-- ---------------------------------------------------------------------
-- Request-context helpers (NULL / false when the context isn't set)
-- ---------------------------------------------------------------------
CREATE FUNCTION challenges.current_user_id() RETURNS uuid
  LANGUAGE sql STABLE AS
$$ SELECT nullif(current_setting('app.user_id', true), '')::uuid $$;

CREATE FUNCTION challenges.current_tenant_id() RETURNS uuid
  LANGUAGE sql STABLE AS
$$ SELECT nullif(current_setting('app.tenant_id', true), '')::uuid $$;

-- Tenant OWNER or ADMIN of the active tenant.
CREATE FUNCTION challenges.is_tenant_admin() RETURNS boolean
  LANGUAGE sql STABLE AS
$$ SELECT coalesce(current_setting('app.tenant_role', true) IN ('OWNER','ADMIN'), false) $$;

-- Fixed ID of the HabitLoop tenant. Must match the user-service seed.
CREATE FUNCTION challenges.habitloop_tenant_id() RETURNS uuid
  LANGUAGE sql IMMUTABLE AS
$$ SELECT '00000000-0000-0000-0000-000000000001'::uuid $$;

CREATE FUNCTION challenges.has_unique_elements(a smallint[]) RETURNS boolean
  LANGUAGE sql IMMUTABLE AS
$$ SELECT cardinality(a) = (SELECT count(DISTINCT x) FROM unnest(a) AS x) $$;


-- =====================================================================
-- Communities
-- =====================================================================
-- Archiving is permanent: it can't be restored (trigger below). Archiving
-- cancels the community's scheduled and active challenges in the same
-- transaction (see "Cascades" at the end).
CREATE TABLE communities (
  id           UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id    UUID         NOT NULL,
  name         VARCHAR(80)  NOT NULL CHECK (btrim(name) <> ''),
  description  VARCHAR(500),
  visibility   VARCHAR(10)  NOT NULL CHECK (visibility IN ('PUBLIC','PRIVATE')),  -- PRIVATE: hidden from non-members
  join_policy  VARCHAR(10)  NOT NULL DEFAULT 'OPEN' CHECK (join_policy IN ('OPEN','APPROVAL','INVITE')),
  status       VARCHAR(10)  NOT NULL DEFAULT 'active' CHECK (status IN ('active','archived')),
  archived_at  TIMESTAMPTZ,
  created_by   UUID         NOT NULL,
  version      INT          NOT NULL DEFAULT 1,
  created_at   TIMESTAMPTZ  NOT NULL DEFAULT now(),
  updated_at   TIMESTAMPTZ  NOT NULL DEFAULT now(),

  CONSTRAINT uq_community_tenant UNIQUE (id, tenant_id),     -- target of composite FKs
  CONSTRAINT chk_archived CHECK ((status = 'archived') = (archived_at IS NOT NULL))
);
CREATE UNIQUE INDEX uq_community_name ON communities (tenant_id, lower(name));

CREATE FUNCTION challenges.forbid_community_restore() RETURNS trigger
  LANGUAGE plpgsql AS
$$ BEGIN
  IF OLD.status = 'archived' AND NEW.status <> 'archived' THEN
    RAISE EXCEPTION 'archived community % cannot be restored', OLD.id;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_community_no_restore BEFORE UPDATE OF status ON communities
  FOR EACH ROW EXECUTE FUNCTION challenges.forbid_community_restore();

-- Interest IDs are checked against user-service over REST (no cross-schema FK).
CREATE TABLE community_interests (
  community_id  UUID         NOT NULL,
  tenant_id     UUID         NOT NULL,
  interest_id   UUID         NOT NULL,
  created_at    TIMESTAMPTZ  NOT NULL DEFAULT now(),
  deleted_at    TIMESTAMPTZ,                       -- re-adding a tag clears it
  PRIMARY KEY (community_id, interest_id),
  FOREIGN KEY (community_id, tenant_id) REFERENCES communities (id, tenant_id)
);
CREATE INDEX idx_ci_interest ON community_interests (interest_id) WHERE deleted_at IS NULL;

-- Community roles: ADMIN or MEMBER. Tenant OWNER/ADMIN are community admins
-- by default (from x-tenant-role), so they need no row to act as admins.
-- Members can leave on their own; community admins can remove MEMBERs.
-- Appointing a community ADMIN: tenant OWNER/ADMIN or a community admin.
-- Demoting or removing a community ADMIN: tenant OWNER/ADMIN only (no
-- same-level removal between community admins).
-- Archiving the community marks active members 'cancelled'.
CREATE TABLE community_members (
  community_id  UUID         NOT NULL,
  tenant_id     UUID         NOT NULL,
  user_id       UUID         NOT NULL,
  role          VARCHAR(10)  NOT NULL DEFAULT 'MEMBER' CHECK (role IN ('ADMIN','MEMBER')),
  status        VARCHAR(10)  NOT NULL DEFAULT 'active' CHECK (status IN ('active','left','removed','cancelled')),
  joined_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
  ended_at      TIMESTAMPTZ,                       -- when they left, were removed or the community was archived
  PRIMARY KEY (community_id, user_id),             -- rejoining reactivates the row
  FOREIGN KEY (community_id, tenant_id) REFERENCES communities (id, tenant_id),
  CONSTRAINT chk_ended CHECK ((status = 'active') = (ended_at IS NULL))
);
CREATE INDEX idx_cm_user ON community_members (user_id) WHERE status = 'active';

-- Community admin: tenant OWNER/ADMIN, or an active ADMIN row in community_members.
-- Runs under the caller's RLS; community_members' read policy doesn't depend
-- on this function, so there's no recursion.
CREATE FUNCTION challenges.is_community_admin(p_community_id uuid) RETURNS boolean
  LANGUAGE sql STABLE AS
$$ SELECT challenges.is_tenant_admin()
       OR EXISTS (SELECT 1 FROM challenges.community_members m
                  WHERE m.community_id = p_community_id
                    AND m.user_id = challenges.current_user_id()
                    AND m.role = 'ADMIN' AND m.status = 'active') $$;

-- Admin of at least one community in the active tenant (may create INVITE challenges).
CREATE FUNCTION challenges.is_any_community_admin() RETURNS boolean
  LANGUAGE sql STABLE AS
$$ SELECT challenges.is_tenant_admin()
       OR EXISTS (SELECT 1 FROM challenges.community_members m
                  WHERE m.tenant_id = challenges.current_tenant_id()
                    AND m.user_id = challenges.current_user_id()
                    AND m.role = 'ADMIN' AND m.status = 'active') $$;

CREATE TABLE community_join_requests (
  id            UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  community_id  UUID         NOT NULL,
  tenant_id     UUID         NOT NULL,
  user_id       UUID         NOT NULL,
  status        VARCHAR(10)  NOT NULL DEFAULT 'pending'
                CHECK (status IN ('pending','approved','rejected','cancelled')),   -- cancelled: community archived
  decided_by    UUID,
  decided_at    TIMESTAMPTZ,
  created_at    TIMESTAMPTZ  NOT NULL DEFAULT now(),
  FOREIGN KEY (community_id, tenant_id) REFERENCES communities (id, tenant_id),
  CONSTRAINT chk_decided CHECK ((status = 'pending') = (decided_at IS NULL))
);
CREATE UNIQUE INDEX uq_cjr_pending ON community_join_requests (community_id, user_id) WHERE status = 'pending';

-- Direct invites to members of the same tenant (checked via user-service).
-- Expire 7 days after they're sent: usable only while now() < expires_at.
-- Archiving the community marks pending invites 'cancelled'.
CREATE TABLE community_invites (
  id               UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  community_id     UUID         NOT NULL,
  tenant_id        UUID         NOT NULL,
  invited_user_id  UUID         NOT NULL,
  invited_by       UUID         NOT NULL,
  status           VARCHAR(10)  NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','accepted','cancelled')),
  accepted_at      TIMESTAMPTZ,
  created_at       TIMESTAMPTZ  NOT NULL DEFAULT now(),
  expires_at       TIMESTAMPTZ  NOT NULL DEFAULT now() + interval '7 days',
  FOREIGN KEY (community_id, tenant_id) REFERENCES communities (id, tenant_id),
  CONSTRAINT chk_expiry   CHECK (expires_at = created_at + interval '7 days'),
  CONSTRAINT chk_accepted CHECK ((status = 'accepted') = (accepted_at IS NOT NULL)
                                 AND (accepted_at IS NULL OR accepted_at < expires_at))
);
CREATE UNIQUE INDEX uq_cinv_pending ON community_invites (community_id, invited_user_id) WHERE status = 'pending';


-- =====================================================================
-- Challenges
-- =====================================================================
-- The habit template (habit_name .. unit) is the challenge's goal. It mirrors
-- activities.schedules; activity-service creates each participant's habit
-- from it, named habit_name || '_challenge'. Challenge habits are uneditable.
-- Days of a challenge: start_date <= day <= end_date (the end date is a
-- challenge day). The daily job (job role) runs at each UTC midnight:
--   scheduled -> active    when start_date <= current_date
--   active    -> completed when end_date   <  current_date  (after the end date ends)
--                -> emit challenge.completed (analytics sets final ranks)
--   pending challenge_join_requests of started challenges -> cancelled
-- cancelled: by a community/tenant admin while scheduled, or by archiving
-- the community (scheduled or active only; completed ones stay completed).
CREATE TABLE challenges (
  id                 UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id          UUID          NOT NULL,
  scope              VARCHAR(10)   NOT NULL CHECK (scope IN ('PLATFORM','TENANT','COMMUNITY','INVITE')),
  community_id       UUID,
  name               VARCHAR(100)  NOT NULL CHECK (btrim(name) <> ''),
  description        VARCHAR(500),
  join_policy        VARCHAR(10)   NOT NULL DEFAULT 'OPEN' CHECK (join_policy IN ('OPEN','APPROVAL')),

  -- goal: the habit each participant gets ('_challenge' suffix keeps it <= 80)
  habit_name         VARCHAR(70)   NOT NULL CHECK (btrim(habit_name) <> ''),
  frequency_type     VARCHAR(20)   NOT NULL CHECK (frequency_type IN ('daily','specific_days','times_per_week')),
  days_of_week       SMALLINT[],                                  -- ISO: 1 = Monday .. 7 = Sunday
  times_per_week     SMALLINT      CHECK (times_per_week BETWEEN 1 AND 6),
  goal_type          VARCHAR(10)   NOT NULL DEFAULT 'times' CHECK (goal_type IN ('times','amount')),
  times_per_day      SMALLINT      NOT NULL DEFAULT 1 CHECK (times_per_day BETWEEN 1 AND 20),
  target_value       NUMERIC(10,2),
  unit               VARCHAR(20),                                 -- activities.units code, checked via activity-service

  start_date         DATE          NOT NULL,                      -- joining closes when this UTC day begins
  end_date           DATE          NOT NULL,                      -- last challenge day; completed after it ends
  max_participants   INT           CHECK (max_participants > 0),  -- NULL = no limit
  participant_count  INT           NOT NULL DEFAULT 0 CHECK (participant_count >= 0),
  status             VARCHAR(10)   NOT NULL DEFAULT 'scheduled'
                     CHECK (status IN ('scheduled','active','completed','cancelled')),
  schedule_locked    BOOLEAN       GENERATED ALWAYS AS (status <> 'scheduled') STORED,
  cancelled_at       TIMESTAMPTZ,
  created_by         UUID          NOT NULL,
  version            INT           NOT NULL DEFAULT 1,            -- optimistic locking on edits
  created_at         TIMESTAMPTZ   NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ   NOT NULL DEFAULT now(),

  CONSTRAINT uq_challenge_tenant       UNIQUE (id, tenant_id),
  CONSTRAINT uq_challenge_tenant_scope UNIQUE (id, tenant_id, scope),   -- for challenge_interests
  FOREIGN KEY (community_id, tenant_id) REFERENCES communities (id, tenant_id),   -- skipped when community_id IS NULL
  CONSTRAINT chk_dates     CHECK (end_date >= start_date),         -- a one-day challenge is allowed
  -- times_per_week challenges cover whole ISO weeks (Monday .. Sunday), so no partial weeks.
  CONSTRAINT chk_whole_weeks CHECK (
       frequency_type <> 'times_per_week'
    OR (extract(isodow FROM start_date) = 1 AND extract(isodow FROM end_date) = 7)),
  CONSTRAINT chk_capacity  CHECK (max_participants IS NULL OR participant_count <= max_participants),
  CONSTRAINT chk_community CHECK ((scope = 'COMMUNITY') = (community_id IS NOT NULL)),
  CONSTRAINT chk_platform  CHECK (scope <> 'PLATFORM' OR tenant_id = challenges.habitloop_tenant_id()),
  CONSTRAINT chk_cancelled CHECK ((status = 'cancelled') = (cancelled_at IS NOT NULL)),
  CONSTRAINT chk_frequency CHECK (
       (frequency_type = 'daily'          AND days_of_week IS NULL     AND times_per_week IS NULL)
    OR (frequency_type = 'specific_days'  AND days_of_week IS NOT NULL AND times_per_week IS NULL)
    OR (frequency_type = 'times_per_week' AND times_per_week IS NOT NULL AND days_of_week IS NULL)),
  CONSTRAINT chk_days_of_week CHECK (
       days_of_week IS NULL
    OR (cardinality(days_of_week) BETWEEN 1 AND 7
        AND days_of_week <@ ARRAY[1,2,3,4,5,6,7]::smallint[]
        AND challenges.has_unique_elements(days_of_week))),
  CONSTRAINT chk_goal CHECK (
       (goal_type = 'times'  AND target_value IS NULL AND unit IS NULL)
    OR (goal_type = 'amount' AND target_value > 0     AND unit IS NOT NULL AND times_per_day = 1))
);
CREATE INDEX idx_ch_tenant_status ON challenges (tenant_id, status, start_date);
CREATE INDEX idx_ch_community     ON challenges (community_id) WHERE community_id IS NOT NULL;
CREATE INDEX idx_ch_platform      ON challenges (status, start_date) WHERE scope = 'PLATFORM';

-- Allowed status moves; anything else (e.g. completed -> active) is rejected.
CREATE FUNCTION challenges.check_challenge_status() RETURNS trigger
  LANGUAGE plpgsql AS
$$ BEGIN
  IF NEW.status <> OLD.status AND NOT (
       (OLD.status = 'scheduled' AND NEW.status IN ('active','cancelled'))
    OR (OLD.status = 'active'    AND NEW.status IN ('completed','cancelled'))) THEN
    RAISE EXCEPTION 'challenge % cannot move from % to %', OLD.id, OLD.status, NEW.status;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER trg_challenge_status BEFORE UPDATE OF status ON challenges
  FOR EACH ROW EXECUTE FUNCTION challenges.check_challenge_status();

-- Interest tags: PLATFORM and TENANT challenges only (the scope column plus
-- the composite FK enforce it).
CREATE TABLE challenge_interests (
  challenge_id  UUID         NOT NULL,
  tenant_id     UUID         NOT NULL,
  scope         VARCHAR(10)  NOT NULL CHECK (scope IN ('PLATFORM','TENANT')),
  interest_id   UUID         NOT NULL,
  created_at    TIMESTAMPTZ  NOT NULL DEFAULT now(),
  deleted_at    TIMESTAMPTZ,
  PRIMARY KEY (challenge_id, interest_id),
  FOREIGN KEY (challenge_id, tenant_id, scope) REFERENCES challenges (id, tenant_id, scope)
);
CREATE INDEX idx_chi_interest ON challenge_interests (interest_id) WHERE deleted_at IS NULL;

-- tenant_id is the CHALLENGE's tenant (HabitLoop for PLATFORM challenges),
-- not the participant's active tenant. One row per user per challenge.
--   join / rejoin   -> 'pending_habit' (reserve_seat) -> emit challenge.joined
--   activity.habit.created -> set habit_id, 'active'
--   pending_habit for 3 hours -> 'failed' (release_seat), emit
--                    challenge.participant.failed (habit archived if it exists)
--   leave (before start) -> 'left' (release_seat) -> emit challenge.left
--   challenge cancelled  -> 'cancelled' -> emit challenge.cancelled
-- Rejoin is allowed from 'left' (and 'failed') before the start date; it
-- reactivates this row, and activity-service restores the existing habit.
-- participant_count counts 'pending_habit' and 'active' rows.
CREATE TABLE challenge_participants (
  challenge_id       UUID         NOT NULL,
  tenant_id          UUID         NOT NULL,
  user_id            UUID         NOT NULL,
  habit_id           UUID,                         -- activities.habits.id, set by the event consumer
  status             VARCHAR(15)  NOT NULL DEFAULT 'pending_habit'
                     CHECK (status IN ('pending_habit','active','left','failed','cancelled')),
  joined_at          TIMESTAMPTZ  NOT NULL DEFAULT now(),        -- latest (re)join
  status_changed_at  TIMESTAMPTZ  NOT NULL DEFAULT now(),        -- drives the 3-hour pending_habit timeout
  PRIMARY KEY (challenge_id, user_id),
  FOREIGN KEY (challenge_id, tenant_id) REFERENCES challenges (id, tenant_id),
  CONSTRAINT chk_habit CHECK (status <> 'active' OR habit_id IS NOT NULL)
);
CREATE UNIQUE INDEX uq_cp_habit ON challenge_participants (habit_id) WHERE habit_id IS NOT NULL;
CREATE INDEX idx_cp_user    ON challenge_participants (user_id, status);
CREATE INDEX idx_cp_pending ON challenge_participants (status_changed_at) WHERE status = 'pending_habit';

-- Approved or rejected by community admins / tenant OWNER/ADMIN, only while
-- the challenge is scheduled. Pending requests don't count toward
-- max_participants; those left pending at the start are cancelled.
CREATE TABLE challenge_join_requests (
  id            UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  challenge_id  UUID         NOT NULL,
  tenant_id     UUID         NOT NULL,
  user_id       UUID         NOT NULL,
  status        VARCHAR(10)  NOT NULL DEFAULT 'pending'
                CHECK (status IN ('pending','approved','rejected','cancelled')),
  decided_by    UUID,                              -- NULL when cancelled by the job
  decided_at    TIMESTAMPTZ,
  created_at    TIMESTAMPTZ  NOT NULL DEFAULT now(),
  FOREIGN KEY (challenge_id, tenant_id) REFERENCES challenges (id, tenant_id),
  CONSTRAINT chk_decided CHECK ((status = 'pending') = (decided_at IS NULL))
);
CREATE UNIQUE INDEX uq_chjr_pending ON challenge_join_requests (challenge_id, user_id) WHERE status = 'pending';

-- Direct invites only, to members of the challenge's tenant (checked via
-- user-service). Accepting joins directly through reserve_seat(), so it
-- fails when the challenge is full; a pending invite expires when the
-- challenge starts (usable only while challenges.status = 'scheduled').
CREATE TABLE challenge_invites (
  id               UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  challenge_id     UUID         NOT NULL,
  tenant_id        UUID         NOT NULL,
  invited_user_id  UUID         NOT NULL,
  invited_by       UUID         NOT NULL,
  status           VARCHAR(10)  NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','accepted')),
  accepted_at      TIMESTAMPTZ,
  created_at       TIMESTAMPTZ  NOT NULL DEFAULT now(),
  FOREIGN KEY (challenge_id, tenant_id) REFERENCES challenges (id, tenant_id),
  CONSTRAINT uq_invite UNIQUE (challenge_id, invited_user_id),
  CONSTRAINT chk_accepted CHECK ((status = 'accepted') = (accepted_at IS NOT NULL))
);
CREATE INDEX idx_chinv_user ON challenge_invites (invited_user_id);


-- =====================================================================
-- Seats: capacity and date check in one statement, so concurrent joins
-- can't exceed max_participants. Members have no UPDATE policy on
-- challenges (a user in Acme joining a PLATFORM challenge can't edit it),
-- so these run as SECURITY DEFINER.
-- The caller first reads the challenge under RLS in the same transaction
-- (proves it's visible), then calls reserve_seat(), then inserts or
-- reactivates its challenge_participants row. Joining, rejoining,
-- approving a join request and accepting an invite all use reserve_seat().
-- Owner must be a role with BYPASSRLS and UPDATE on challenges only;
-- EXECUTE is granted to the challenge app and job roles only.
-- =====================================================================
CREATE FUNCTION challenges.reserve_seat(p_challenge_id uuid) RETURNS boolean
  LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = challenges AS
$$
  WITH r AS (
    UPDATE challenges
    SET    participant_count = participant_count + 1, updated_at = now()
    WHERE  id = p_challenge_id
      AND  status = 'scheduled' AND start_date > current_date
      AND  (max_participants IS NULL OR participant_count < max_participants)
    RETURNING 1)
  SELECT EXISTS (SELECT 1 FROM r)       -- false: not scheduled, started or full
$$;

-- Leaving (app checks it's before the start) and the 3-hour failure job.
CREATE FUNCTION challenges.release_seat(p_challenge_id uuid) RETURNS boolean
  LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = challenges AS
$$
  WITH r AS (
    UPDATE challenges
    SET    participant_count = participant_count - 1, updated_at = now()
    WHERE  id = p_challenge_id AND participant_count > 0
    RETURNING 1)
  SELECT EXISTS (SELECT 1 FROM r)
$$;
REVOKE ALL ON FUNCTION challenges.reserve_seat(uuid), challenges.release_seat(uuid) FROM PUBLIC;


-- =====================================================================
-- Jobs (job role, BYPASSRLS)
--   Daily at 00:00 UTC: status moves (see challenges), and cancel pending
--   challenge_join_requests of challenges that are no longer 'scheduled'.
--   Every few minutes: participants in 'pending_habit' with
--   status_changed_at < now() - interval '3 hours' -> 'failed' + release_seat().
--   If activity.habit.created arrives for a 'failed' participant, the
--   consumer emits challenge.participant.failed again so the habit is archived.
--
-- Cascades (one transaction, app or job role)
--   Cancel challenge (admin, only while 'scheduled'), or archive community
--   (its 'scheduled' and 'active' challenges):
--     challenges -> 'cancelled'; participants in pending_habit/active ->
--     'cancelled'; pending join requests -> 'cancelled';
--     emit challenge.cancelled -> activity-service archives the habits.
--   Archive community also cancels its pending community_join_requests and
--   community_invites, and marks its active community_members 'cancelled'.
--   Its completed challenges are left unchanged.
-- =====================================================================


-- =====================================================================
-- Tenant directory (internal endpoint): tenant IDs whose active communities
-- carry any of the given interests. Crosses tenants, so it runs as
-- SECURITY DEFINER and returns only tenant IDs.
-- Owner must be a role with BYPASSRLS and SELECT on these two tables only.
-- =====================================================================
CREATE FUNCTION challenges.tenant_ids_for_interests(interest_ids uuid[])
  RETURNS SETOF uuid
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = challenges AS
$$
  SELECT DISTINCT c.tenant_id
  FROM   communities c
  JOIN   community_interests ci ON ci.community_id = c.id AND ci.deleted_at IS NULL
  WHERE  c.status = 'active'
    AND  c.visibility = 'PUBLIC'            -- private communities never surface in the directory
    AND  ci.interest_id = ANY (interest_ids)
$$;
REVOKE ALL ON FUNCTION challenges.tenant_ids_for_interests(uuid[]) FROM PUBLIC;


-- =====================================================================
-- Row-level security
-- Policies are permissive (OR'ed). No DELETE policies anywhere: nothing is
-- hard-deleted. Policy subqueries run under the caller's RLS; none refers
-- back to the table it guards.
-- PLATFORM interest matching needs users.user_interests, so it's an
-- app-level filter (interests fetched from user-service, Redis-cached).
-- =====================================================================

-- communities: tenant isolation; PRIVATE ones hidden from non-members.
ALTER TABLE communities ENABLE ROW LEVEL SECURITY;
ALTER TABLE communities FORCE  ROW LEVEL SECURITY;
CREATE POLICY community_read ON communities FOR SELECT USING (
  tenant_id = challenges.current_tenant_id()
  AND (visibility = 'PUBLIC'
       OR challenges.is_tenant_admin()
       OR EXISTS (SELECT 1 FROM community_members m
                  WHERE m.community_id = communities.id
                    AND m.user_id = challenges.current_user_id()
                    AND m.status = 'active')
       OR EXISTS (SELECT 1 FROM community_invites i
                  WHERE i.community_id = communities.id
                    AND i.invited_user_id = challenges.current_user_id()
                    AND i.status = 'pending' AND i.expires_at > now())));
-- Create: tenant OWNER/ADMIN. Edit/archive: community admins.
CREATE POLICY community_insert ON communities FOR INSERT
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND challenges.is_tenant_admin());
CREATE POLICY community_update ON communities FOR UPDATE
  USING      (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(id))
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(id));

ALTER TABLE community_interests ENABLE ROW LEVEL SECURITY;
ALTER TABLE community_interests FORCE  ROW LEVEL SECURITY;
CREATE POLICY tenant_read ON community_interests FOR SELECT
  USING (tenant_id = challenges.current_tenant_id());
CREATE POLICY admin_insert ON community_interests FOR INSERT
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(community_id));
CREATE POLICY admin_update ON community_interests FOR UPDATE
  USING      (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(community_id))
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(community_id));

-- community_members: readable within the tenant; users join/leave their own
-- row (app checks join_policy and that role stays MEMBER); community admins
-- manage everyone.
ALTER TABLE community_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE community_members FORCE  ROW LEVEL SECURITY;
CREATE POLICY tenant_read ON community_members FOR SELECT
  USING (tenant_id = challenges.current_tenant_id());
CREATE POLICY own_insert ON community_members FOR INSERT
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND user_id = challenges.current_user_id()
              AND role = 'MEMBER');
-- A user can't promote themselves: an active own row must stay MEMBER
-- (rejoining resets role to MEMBER; an ADMIN may still leave).
CREATE POLICY own_update ON community_members FOR UPDATE
  USING      (tenant_id = challenges.current_tenant_id() AND user_id = challenges.current_user_id())
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND user_id = challenges.current_user_id()
              AND (role = 'MEMBER' OR status <> 'active'));
CREATE POLICY admin_insert ON community_members FOR INSERT
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(community_id));
-- Tenant OWNER/ADMIN can change any row. A community admin can change only
-- MEMBER rows (remove them, or promote them to ADMIN), never an ADMIN row.
CREATE POLICY admin_update ON community_members FOR UPDATE
  USING      (tenant_id = challenges.current_tenant_id()
              AND (challenges.is_tenant_admin()
                   OR (role = 'MEMBER' AND challenges.is_community_admin(community_id))))
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(community_id));

-- Community join requests and invites: the user's own rows, plus community admins.
ALTER TABLE community_join_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE community_join_requests FORCE  ROW LEVEL SECURITY;
CREATE POLICY own_read ON community_join_requests FOR SELECT
  USING (tenant_id = challenges.current_tenant_id() AND user_id = challenges.current_user_id());
CREATE POLICY own_insert ON community_join_requests FOR INSERT
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND user_id = challenges.current_user_id()
              AND status = 'pending');
CREATE POLICY admin_read ON community_join_requests FOR SELECT
  USING (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(community_id));
CREATE POLICY admin_update ON community_join_requests FOR UPDATE
  USING      (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(community_id))
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(community_id));

ALTER TABLE community_invites ENABLE ROW LEVEL SECURITY;
ALTER TABLE community_invites FORCE  ROW LEVEL SECURITY;
CREATE POLICY invitee_read ON community_invites FOR SELECT
  USING (tenant_id = challenges.current_tenant_id() AND invited_user_id = challenges.current_user_id());
CREATE POLICY invitee_accept ON community_invites FOR UPDATE
  USING      (tenant_id = challenges.current_tenant_id() AND invited_user_id = challenges.current_user_id()
              AND status = 'pending' AND expires_at > now())
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND invited_user_id = challenges.current_user_id());
CREATE POLICY admin_all ON community_invites FOR SELECT
  USING (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(community_id));
CREATE POLICY admin_insert ON community_invites FOR INSERT
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND challenges.is_community_admin(community_id)
              AND invited_by = challenges.current_user_id());

-- challenges: scope rules from PLAN.md §1 Challenge scopes, plus
-- participants always see challenges they joined.
ALTER TABLE challenges ENABLE ROW LEVEL SECURITY;
ALTER TABLE challenges FORCE  ROW LEVEL SECURITY;
CREATE POLICY challenge_read ON challenges FOR SELECT USING (
     scope = 'PLATFORM'                                  -- in every tenant's feed
  OR (tenant_id = challenges.current_tenant_id() AND (
          scope = 'TENANT'
       OR (scope = 'COMMUNITY' AND (
              challenges.is_community_admin(community_id)
           OR EXISTS (SELECT 1 FROM community_members m
                      WHERE m.community_id = challenges.community_id
                        AND m.user_id = challenges.current_user_id()
                        AND m.status = 'active')))
       OR (scope = 'INVITE' AND (
              created_by = challenges.current_user_id()
           OR EXISTS (SELECT 1 FROM challenge_invites i
                      WHERE i.challenge_id = challenges.id
                        AND i.invited_user_id = challenges.current_user_id())))))
  OR EXISTS (SELECT 1 FROM challenge_participants p
             WHERE p.challenge_id = challenges.id
               AND p.user_id = challenges.current_user_id()));
-- Create by scope (PLAN.md §1 Challenge scopes):
--   PLATFORM, TENANT -> tenant OWNER/ADMIN (PLATFORM: HabitLoop admins)
--   COMMUNITY        -> admin of that community (incl. tenant OWNER/ADMIN)
--   INVITE           -> tenant OWNER/ADMIN or any community admin
CREATE POLICY challenge_insert ON challenges FOR INSERT WITH CHECK (
  tenant_id = challenges.current_tenant_id()
  AND created_by = challenges.current_user_id()
  AND CASE scope
        WHEN 'COMMUNITY' THEN challenges.is_community_admin(community_id)
        WHEN 'INVITE'    THEN challenges.is_any_community_admin()
        ELSE                  challenges.is_tenant_admin()
      END);
-- Edit / cancel: the same admins (INVITE: its creator or a tenant admin).
-- Changing join_policy is limited to tenant OWNER/ADMIN in the app.
-- No UPDATE for other users: participant_count changes only via the seat functions.
CREATE POLICY challenge_update ON challenges FOR UPDATE
  USING (
    tenant_id = challenges.current_tenant_id()
    AND CASE scope
          WHEN 'COMMUNITY' THEN challenges.is_community_admin(community_id)
          WHEN 'INVITE'    THEN challenges.is_tenant_admin() OR created_by = challenges.current_user_id()
          ELSE                  challenges.is_tenant_admin()
        END)
  WITH CHECK (tenant_id = challenges.current_tenant_id());

ALTER TABLE challenge_interests ENABLE ROW LEVEL SECURITY;
ALTER TABLE challenge_interests FORCE  ROW LEVEL SECURITY;
CREATE POLICY challenge_visible ON challenge_interests FOR SELECT
  USING (EXISTS (SELECT 1 FROM challenges c WHERE c.id = challenge_interests.challenge_id));
CREATE POLICY tenant_admin_insert ON challenge_interests FOR INSERT
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND challenges.is_tenant_admin());
CREATE POLICY tenant_admin_update ON challenge_interests FOR UPDATE
  USING      (tenant_id = challenges.current_tenant_id() AND challenges.is_tenant_admin())
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND challenges.is_tenant_admin());

-- challenge_participants: own rows from any tenant context (PLATFORM joins);
-- the app moves status only through the join/leave/rejoin flows. Admins of
-- the challenge's tenant can read. Leaderboards are served by analytics.
ALTER TABLE challenge_participants ENABLE ROW LEVEL SECURITY;
ALTER TABLE challenge_participants FORCE  ROW LEVEL SECURITY;
CREATE POLICY own_read ON challenge_participants FOR SELECT
  USING (user_id = challenges.current_user_id());
CREATE POLICY own_insert ON challenge_participants FOR INSERT
  WITH CHECK (user_id = challenges.current_user_id() AND status = 'pending_habit' AND habit_id IS NULL);
CREATE POLICY own_update ON challenge_participants FOR UPDATE
  USING      (user_id = challenges.current_user_id())
  WITH CHECK (user_id = challenges.current_user_id() AND status IN ('pending_habit','left'));
CREATE POLICY tenant_admin_read ON challenge_participants FOR SELECT
  USING (tenant_id = challenges.current_tenant_id() AND challenges.is_tenant_admin());

-- challenge_join_requests: own rows from any tenant context; admins of the
-- challenge (community admins for COMMUNITY, tenant OWNER/ADMIN otherwise) decide.
ALTER TABLE challenge_join_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE challenge_join_requests FORCE  ROW LEVEL SECURITY;
CREATE POLICY own_read ON challenge_join_requests FOR SELECT
  USING (user_id = challenges.current_user_id());
CREATE POLICY own_insert ON challenge_join_requests FOR INSERT
  WITH CHECK (user_id = challenges.current_user_id() AND status = 'pending');
CREATE POLICY admin_read ON challenge_join_requests FOR SELECT
  USING (tenant_id = challenges.current_tenant_id()
         AND (challenges.is_tenant_admin()
              OR EXISTS (SELECT 1 FROM challenges c
                         WHERE c.id = challenge_join_requests.challenge_id
                           AND c.scope = 'COMMUNITY'
                           AND challenges.is_community_admin(c.community_id))));
CREATE POLICY admin_decide ON challenge_join_requests FOR UPDATE
  USING (tenant_id = challenges.current_tenant_id()
         AND (challenges.is_tenant_admin()
              OR EXISTS (SELECT 1 FROM challenges c
                         WHERE c.id = challenge_join_requests.challenge_id
                           AND c.scope = 'COMMUNITY'
                           AND challenges.is_community_admin(c.community_id))))
  WITH CHECK (tenant_id = challenges.current_tenant_id());

-- challenge_invites: the invitee reads and accepts; the inviter and tenant
-- admins read and create.
ALTER TABLE challenge_invites ENABLE ROW LEVEL SECURITY;
ALTER TABLE challenge_invites FORCE  ROW LEVEL SECURITY;
CREATE POLICY invitee_read ON challenge_invites FOR SELECT
  USING (tenant_id = challenges.current_tenant_id() AND invited_user_id = challenges.current_user_id());
CREATE POLICY invitee_accept ON challenge_invites FOR UPDATE
  USING      (tenant_id = challenges.current_tenant_id() AND invited_user_id = challenges.current_user_id()
              AND status = 'pending')
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND invited_user_id = challenges.current_user_id());
CREATE POLICY inviter_read ON challenge_invites FOR SELECT
  USING (tenant_id = challenges.current_tenant_id()
         AND (invited_by = challenges.current_user_id() OR challenges.is_tenant_admin()));
CREATE POLICY inviter_insert ON challenge_invites FOR INSERT
  WITH CHECK (tenant_id = challenges.current_tenant_id() AND invited_by = challenges.current_user_id()
              AND EXISTS (SELECT 1 FROM challenges c
                          WHERE c.id = challenge_invites.challenge_id
                            AND c.scope = 'INVITE' AND c.status = 'scheduled'
                            AND (c.created_by = challenges.current_user_id() OR challenges.is_tenant_admin())));
