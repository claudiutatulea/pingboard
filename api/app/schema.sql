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

-- Every query on checks is "for one monitor, newest first": this index serves exactly that.
-- UNIQUE also makes the worker idempotent: SQS may deliver the same result twice,
-- and the second INSERT is ignored (ON CONFLICT DO NOTHING).
-- (Step 6 replaced the older non-unique index: our first schema *change*. From
-- here on, changes like this are a job for a migration tool such as Alembic.)
DROP INDEX IF EXISTS checks_monitor_time_idx;
CREATE UNIQUE INDEX IF NOT EXISTS checks_monitor_time_uq ON checks (monitor_id, checked_at DESC);
