-- =====================================================================
-- activity-service: Postgres schema (design proposal, revision 3)
-- Owns: units, habits, schedules, habit_pauses, activity_logs,
--       habit_days, habit_weeks, idempotency_keys
-- Conventions: UTC dates, ISO weeks (1 = Monday), RLS on every user table.
-- The database/session TimeZone must be 'UTC' so current_date is a UTC date.
-- Requires Postgres 15+ (security_invoker views).
-- No hard deletes (all services): the app role gets SELECT, INSERT, UPDATE only.
-- To become node-pg-migrate migrations in backend/apps/activity-service/migrations/:
-- node-pg-migrate wraps each migration in a transaction, so drop the explicit
-- BEGIN/COMMIT around the units seed and put the seed in its own migration.
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS activities;
SET search_path = activities;

CREATE EXTENSION IF NOT EXISTS btree_gist;   -- for the pause-overlap exclusion constraint

-- Current user for RLS; NULL (no rows) when the request context is not set.
CREATE FUNCTION activities.current_user_id() RETURNS uuid
  LANGUAGE sql STABLE AS
$$ SELECT nullif(current_setting('app.user_id', true), '')::uuid $$;

-- True when an array has no repeated elements.
CREATE FUNCTION activities.has_unique_elements(a smallint[]) RETURNS boolean
  LANGUAGE sql IMMUTABLE AS
$$ SELECT cardinality(a) = (SELECT count(DISTINCT x) FROM unnest(a) AS x) $$;


-- ---------------------------------------------------------------------
-- units: global reference data (no RLS, read-only for the app role)
-- Every unit converts to a canonical unit. Each count-type unit is its own
-- canonical (steps, reps, pages, times), so a log is accepted only when its
-- unit has the same canonical_code as the habit's unit. That stops a
-- "steps" habit from accepting "pages".
-- ---------------------------------------------------------------------
CREATE TABLE units (
  code            VARCHAR(20)   PRIMARY KEY,
  unit_group      VARCHAR(10)   NOT NULL CHECK (unit_group IN ('duration','volume','distance','count')),
  canonical_code  VARCHAR(20)   NOT NULL REFERENCES units(code) DEFERRABLE INITIALLY DEFERRED,
  to_canonical    NUMERIC(12,4) NOT NULL CHECK (to_canonical > 0),

  CONSTRAINT chk_canonical_self CHECK (code <> canonical_code OR to_canonical = 1)
);

BEGIN;
INSERT INTO units (code, unit_group, canonical_code, to_canonical) VALUES
  ('ml',    'volume',   'ml',    1),
  ('L',     'volume',   'ml',    1000),
  ('glass', 'volume',   'ml',    250),
  ('min',   'duration', 'min',   1),
  ('hr',    'duration', 'min',   60),
  ('m',     'distance', 'm',     1),
  ('km',    'distance', 'm',     1000),
  ('mi',    'distance', 'm',     1609.344),
  ('steps', 'count',    'steps', 1),
  ('reps',  'count',    'reps',  1),
  ('pages', 'count',    'pages', 1),
  ('times', 'count',    'times', 1);
COMMIT;


-- ---------------------------------------------------------------------
-- habits
-- The schedule is NOT copied here; the current schedule comes from the
-- current_schedules view, so the two can't drift apart.
-- ---------------------------------------------------------------------
-- Status transitions (enforced in the app, in one transaction each):
--   pause:   active   -> paused    (open a habit_pauses row)
--   resume:  paused   -> active    (close the open pause: resumed_on = today)
--   archive: active|paused -> archived (close any open pause: resumed_on = today)
--   restore: archived -> active
-- Logging (today only) is allowed in every status, including paused and archived.
-- Challenge habits (source = 'challenge') are driven by events only:
--   challenge.joined    -> create, or restore the existing habit to active
--                          -> emit activity.habit.created (also on restore)
--   challenge.left      -> archive
--   challenge.cancelled -> archive every habit with that source_challenge_id
--   challenge.participant.failed -> archive, if the habit was created late
CREATE TABLE habits (
  id                   UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id              UUID         NOT NULL,                  -- from req.ctx, never the body
  name                 VARCHAR(80)  NOT NULL CHECK (btrim(name) <> ''),
  category_interest_id UUID,                                   -- interests catalog (users schema); validated
                                                               -- via user-service, no cross-schema FK
  preferred_time       TIME,                                   -- habit start time of day (UTC)
  start_date           DATE         NOT NULL,                  -- UTC date
  status               VARCHAR(10)  NOT NULL DEFAULT 'active' CHECK (status IN ('active','paused','archived')),
  archived_at          TIMESTAMPTZ,

  source               VARCHAR(15)  NOT NULL DEFAULT 'user' CHECK (source IN ('user','challenge')),
  source_challenge_id  UUID,                                   -- set when created by joining a challenge
  schedule_locked      BOOLEAN      NOT NULL DEFAULT false,

  version              INT          NOT NULL DEFAULT 1,
  created_at           TIMESTAMPTZ  NOT NULL DEFAULT now(),
  updated_at           TIMESTAMPTZ  NOT NULL DEFAULT now(),

  CONSTRAINT uq_habit_owner UNIQUE (id, user_id),              -- target for composite FKs below
  CONSTRAINT chk_archived   CHECK ((status = 'archived') = (archived_at IS NOT NULL)),
  CONSTRAINT chk_challenge  CHECK ((source = 'challenge') = (source_challenge_id IS NOT NULL)),
  -- Challenge habits are uneditable by the participant: no edits, no schedule
  -- changes, no pause/resume, no archive/restore. Only challenge events
  -- change their status. They can still be logged.
  CONSTRAINT chk_challenge_locked CHECK (source <> 'challenge' OR schedule_locked)
);

-- One habit per user per challenge. Rejoining restores the existing
-- (archived) habit to active instead of creating a duplicate.
CREATE UNIQUE INDEX uq_habit_challenge ON habits (user_id, source_challenge_id) WHERE source = 'challenge';

-- Names are unique per user across ALL statuses (archived names stay taken),
-- except challenge habits ('<habit_name>_challenge'), which may repeat.
CREATE UNIQUE INDEX uq_habit_name        ON habits (user_id, lower(name)) WHERE source <> 'challenge';
CREATE INDEX        idx_habits_user_status ON habits (user_id, status);


-- ---------------------------------------------------------------------
-- schedules: history, so past days use the rules that applied then.
-- A change applies immediately: it is stored with effective_from = today,
-- and a later change on the same day overwrites that row (upsert on the
-- primary key), so the latest change wins.
-- ---------------------------------------------------------------------
CREATE TABLE schedules (
  habit_id          UUID          NOT NULL,
  user_id           UUID          NOT NULL,
  effective_from    DATE          NOT NULL,
  frequency_type    VARCHAR(20)   NOT NULL CHECK (frequency_type IN ('daily','specific_days','times_per_week')),
  days_of_week      SMALLINT[],                                -- ISO: 1 = Monday .. 7 = Sunday
  times_per_week    SMALLINT      CHECK (times_per_week BETWEEN 1 AND 6),   -- 7 = use 'daily'
  goal_type         VARCHAR(10)   NOT NULL DEFAULT 'times' CHECK (goal_type IN ('times','amount')),
  times_per_day     SMALLINT      NOT NULL DEFAULT 1 CHECK (times_per_day BETWEEN 1 AND 20),
  target_value      NUMERIC(10,2),
  unit              VARCHAR(20)   REFERENCES units(code),
  target_canonical  NUMERIC(12,2),                             -- written by the app: target_value * to_canonical
  created_at        TIMESTAMPTZ   NOT NULL DEFAULT now(),

  PRIMARY KEY (habit_id, effective_from),
  FOREIGN KEY (habit_id, user_id) REFERENCES habits (id, user_id) ON DELETE CASCADE,

  CONSTRAINT chk_frequency CHECK (
       (frequency_type = 'daily'          AND days_of_week IS NULL     AND times_per_week IS NULL)
    OR (frequency_type = 'specific_days'  AND days_of_week IS NOT NULL AND times_per_week IS NULL)
    OR (frequency_type = 'times_per_week' AND times_per_week IS NOT NULL AND days_of_week IS NULL)),
  CONSTRAINT chk_days_of_week CHECK (
       days_of_week IS NULL
    OR (cardinality(days_of_week) BETWEEN 1 AND 7
        AND days_of_week <@ ARRAY[1,2,3,4,5,6,7]::smallint[]
        AND activities.has_unique_elements(days_of_week))),
  CONSTRAINT chk_goal CHECK (
       (goal_type = 'times'  AND target_value IS NULL AND unit IS NULL     AND target_canonical IS NULL)
    OR (goal_type = 'amount' AND target_value > 0     AND unit IS NOT NULL AND target_canonical > 0
        AND times_per_day = 1))
);

-- Current schedule per habit (security_invoker keeps RLS of the caller).
CREATE VIEW current_schedules WITH (security_invoker = true) AS
SELECT DISTINCT ON (habit_id) *
FROM   schedules
WHERE  effective_from <= current_date
ORDER  BY habit_id, effective_from DESC;


-- ---------------------------------------------------------------------
-- habit_pauses
-- A day d is paused when paused_on <= d < resumed_on (half-open range).
-- Pause and resume on the same day => empty range => that day is NOT paused.
-- ---------------------------------------------------------------------
CREATE TABLE habit_pauses (
  id          UUID  PRIMARY KEY DEFAULT gen_random_uuid(),
  habit_id    UUID  NOT NULL,
  user_id     UUID  NOT NULL,
  paused_on   DATE  NOT NULL,
  resumed_on  DATE,                                            -- NULL = still paused

  FOREIGN KEY (habit_id, user_id) REFERENCES habits (id, user_id) ON DELETE CASCADE,
  CONSTRAINT chk_resume_after_pause CHECK (resumed_on IS NULL OR resumed_on >= paused_on),
  CONSTRAINT ex_no_overlapping_pauses
    EXCLUDE USING gist (habit_id WITH =, daterange(paused_on, resumed_on, '[)') WITH &&)
);

-- At most one open pause per habit.
CREATE UNIQUE INDEX uq_open_pause ON habit_pauses (habit_id) WHERE resumed_on IS NULL;


-- ---------------------------------------------------------------------
-- activity_logs: every log belongs to a habit.
-- Unpartitioned; idempotency is a plain unique constraint.
-- Rules enforced in the app (they depend on current_date):
--   * log_date is today (UTC); no backdated logging or editing
--   * undo (deleted_at) only for logs dated today; no restore
-- ---------------------------------------------------------------------
CREATE TABLE activity_logs (
  id                 UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id            UUID          NOT NULL,
  habit_id           UUID          NOT NULL,
  log_date           DATE          NOT NULL,                   -- UTC date
  amount_canonical   NUMERIC(12,2) NOT NULL CHECK (amount_canonical > 0),   -- 1 for 'times' habits
  amount_display     NUMERIC(10,2) CHECK (amount_display > 0),
  unit_display       VARCHAR(20)   REFERENCES units(code),
  source             VARCHAR(10)   NOT NULL DEFAULT 'manual' CHECK (source IN ('manual','partner')),
  provider           VARCHAR(40),
  external_event_id  VARCHAR(128),
  idempotency_key    VARCHAR(128)  NOT NULL,                   -- partner: 'provider:externalEventId'
  logged_at          TIMESTAMPTZ   NOT NULL DEFAULT now(),
  deleted_at         TIMESTAMPTZ,                              -- undo = soft delete

  FOREIGN KEY (habit_id, user_id) REFERENCES habits (id, user_id),
  CONSTRAINT uq_log_idempotency UNIQUE (user_id, idempotency_key),
  CONSTRAINT chk_partner_fields CHECK (
    (source = 'partner') = (provider IS NOT NULL AND external_event_id IS NOT NULL)),
  CONSTRAINT chk_display_pair CHECK ((amount_display IS NULL) = (unit_display IS NULL))
);

CREATE UNIQUE INDEX uq_partner_event    ON activity_logs (provider, external_event_id) WHERE source = 'partner';
CREATE INDEX        idx_logs_habit_date ON activity_logs (habit_id, log_date) WHERE deleted_at IS NULL;
CREATE INDEX        idx_logs_user_date  ON activity_logs (user_id, log_date)  WHERE deleted_at IS NULL;


-- ---------------------------------------------------------------------
-- habit_days: one row per habit per due or logged day; source of
-- activity.day.updated. Rows appear when a log arrives, or from the
-- end-of-day job: right after each UTC day ends it inserts total = 0 for
-- every habit that was due, not paused/archived, and had no log that day
-- (ON CONFLICT DO NOTHING), then emits activity.day.updated for each.
-- Days are final once the job has run (only today can be logged).
-- `completed` is generated from total/target so it can't drift.
-- Analytics counts a day toward streaks only when is_due AND NOT is_paused.
-- For times_per_week habits is_due is false: completion is weekly (habit_weeks).
--
-- Concurrency: a log updates its day with one atomic upsert, so two logs
-- arriving together can't lose an update:
--   INSERT ... ON CONFLICT (habit_id, day) DO UPDATE
--     SET total = habit_days.total + EXCLUDED.total, version = habit_days.version + 1
--   RETURNING ...;
-- ---------------------------------------------------------------------
CREATE TABLE habit_days (
  habit_id      UUID          NOT NULL,
  user_id       UUID          NOT NULL,
  day           DATE          NOT NULL,                        -- UTC date
  total         NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (total >= 0),   -- count or canonical amount
  target        NUMERIC(12,2) NOT NULL CHECK (target > 0),     -- from the schedule in effect that day
  is_due        BOOLEAN       NOT NULL,                        -- scheduled that day
  is_paused     BOOLEAN       NOT NULL DEFAULT false,          -- logs count for analytics, not streaks
  completed     BOOLEAN       GENERATED ALWAYS AS (total >= target) STORED,
  completed_at  TIMESTAMPTZ,
  version       INT           NOT NULL DEFAULT 1,              -- sent in activity.day.updated

  PRIMARY KEY (habit_id, day),
  FOREIGN KEY (habit_id, user_id) REFERENCES habits (id, user_id) ON DELETE CASCADE
);

CREATE INDEX idx_days_user_day ON habit_days (user_id, day);


-- ---------------------------------------------------------------------
-- habit_weeks: weekly completion for times_per_week habits; source of
-- activity.week.updated. Written by the end-of-day job right after the ISO week ends
-- (end of Sunday, UTC); no later logs can change it, since only today is loggable. completed_days counts that week's completed,
-- non-paused habit_days rows.
-- ---------------------------------------------------------------------
CREATE TABLE habit_weeks (
  habit_id        UUID      NOT NULL,
  user_id         UUID      NOT NULL,
  week_start      DATE      NOT NULL,                          -- ISO Monday (UTC)
  completed_days  SMALLINT  NOT NULL CHECK (completed_days BETWEEN 0 AND 7),
  target_days     SMALLINT  NOT NULL CHECK (target_days BETWEEN 1 AND 6),   -- times_per_week in effect
  completed       BOOLEAN   GENERATED ALWAYS AS (completed_days >= target_days) STORED,
  evaluated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  version         INT       NOT NULL DEFAULT 1,                -- sent in activity.week.updated

  PRIMARY KEY (habit_id, week_start),
  FOREIGN KEY (habit_id, user_id) REFERENCES habits (id, user_id) ON DELETE CASCADE,
  CONSTRAINT chk_week_start_monday CHECK (extract(isodow FROM week_start) = 1)
);

CREATE INDEX idx_weeks_user_week ON habit_weeks (user_id, week_start);


-- ---------------------------------------------------------------------
-- idempotency_keys: replay responses for retried writes (any endpoint).
-- A reused key with a different request_hash is rejected, not replayed.
-- Purge rows older than 24 hours (pg_cron on RDS, or a scheduled job).
-- ---------------------------------------------------------------------
CREATE TABLE idempotency_keys (
  user_id        UUID         NOT NULL,
  key            VARCHAR(128) NOT NULL,
  request_hash   CHAR(64)     NOT NULL,                        -- SHA-256 hex of method + path + body
  response_code  SMALLINT     NOT NULL,
  response_body  JSONB        NOT NULL,
  created_at     TIMESTAMPTZ  NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, key)
);

CREATE INDEX idx_idempotency_created ON idempotency_keys (created_at);


-- ---------------------------------------------------------------------
-- Row-level security: every user table is scoped to app.user_id.
-- FORCE applies RLS to the table owner too. Background jobs (end-of-day
-- missed days and weekly evaluation, idempotency purge) need a separate role with BYPASSRLS.
-- ---------------------------------------------------------------------
ALTER TABLE habits           ENABLE ROW LEVEL SECURITY;
ALTER TABLE habits           FORCE  ROW LEVEL SECURITY;
CREATE POLICY user_isolation ON habits
  USING (user_id = activities.current_user_id()) WITH CHECK (user_id = activities.current_user_id());

ALTER TABLE schedules        ENABLE ROW LEVEL SECURITY;
ALTER TABLE schedules        FORCE  ROW LEVEL SECURITY;
CREATE POLICY user_isolation ON schedules
  USING (user_id = activities.current_user_id()) WITH CHECK (user_id = activities.current_user_id());

ALTER TABLE habit_pauses     ENABLE ROW LEVEL SECURITY;
ALTER TABLE habit_pauses     FORCE  ROW LEVEL SECURITY;
CREATE POLICY user_isolation ON habit_pauses
  USING (user_id = activities.current_user_id()) WITH CHECK (user_id = activities.current_user_id());

ALTER TABLE activity_logs    ENABLE ROW LEVEL SECURITY;
ALTER TABLE activity_logs    FORCE  ROW LEVEL SECURITY;
CREATE POLICY user_isolation ON activity_logs
  USING (user_id = activities.current_user_id()) WITH CHECK (user_id = activities.current_user_id());

ALTER TABLE habit_days       ENABLE ROW LEVEL SECURITY;
ALTER TABLE habit_days       FORCE  ROW LEVEL SECURITY;
CREATE POLICY user_isolation ON habit_days
  USING (user_id = activities.current_user_id()) WITH CHECK (user_id = activities.current_user_id());

ALTER TABLE habit_weeks      ENABLE ROW LEVEL SECURITY;
ALTER TABLE habit_weeks      FORCE  ROW LEVEL SECURITY;
CREATE POLICY user_isolation ON habit_weeks
  USING (user_id = activities.current_user_id()) WITH CHECK (user_id = activities.current_user_id());

ALTER TABLE idempotency_keys ENABLE ROW LEVEL SECURITY;
ALTER TABLE idempotency_keys FORCE  ROW LEVEL SECURITY;
CREATE POLICY user_isolation ON idempotency_keys
  USING (user_id = activities.current_user_id()) WITH CHECK (user_id = activities.current_user_id());
