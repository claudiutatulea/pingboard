-- Applied by the API at startup. IF NOT EXISTS makes it safe to run every time.

CREATE TABLE IF NOT EXISTS monitors (
    id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        TEXT        NOT NULL,
    url         TEXT        NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS checks (
    id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    -- ON DELETE CASCADE: deleting a monitor deletes its checks too.
    monitor_id   BIGINT      NOT NULL REFERENCES monitors(id) ON DELETE CASCADE,
    checked_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    status_code  INTEGER,            -- NULL when the request failed (timeout, DNS...)
    response_ms  INTEGER,
    is_up        BOOLEAN     NOT NULL
);

-- Phase 5: where the check ran from. An AWS region for the Lambda checkers
-- ("eu-west-1", ...); "local" for the checker in Compose/kind. ADD COLUMN IF NOT
-- EXISTS + a DEFAULT: safe on a database that already has checks (they become
-- "local"). (Still hand-made, idempotent changes; a migration tool such as
-- Alembic would version them once there are more.)
ALTER TABLE checks ADD COLUMN IF NOT EXISTS region TEXT NOT NULL DEFAULT 'local';

-- Uniqueness = one result per monitor, region and time. It makes the worker
-- idempotent: SQS may deliver the same result twice, and the second INSERT is
-- ignored (ON CONFLICT DO NOTHING). Two regions checking at the same instant
-- are two different results. The column order also serves the worker's
-- "previous result from this region" lookup.
-- (Replaces the Phase 1 unique index on (monitor_id, checked_at).)
DROP INDEX IF EXISTS checks_monitor_time_uq;
CREATE UNIQUE INDEX IF NOT EXISTS checks_monitor_region_time_uq
    ON checks (monitor_id, region, checked_at DESC);

-- The API's queries are "for one monitor, newest first", across regions.
CREATE INDEX IF NOT EXISTS checks_monitor_time_idx ON checks (monitor_id, checked_at DESC);
