-- =============================================================================
-- AgencyCoreDB :: 01_schema_partitioned.sql
-- 3NF relational core for agencies / B2B SaaS: clients, projects, tasks,
-- team members, billable time and invoices. Target: PostgreSQL 17+ (tested 19).
--
-- Design rules applied to every table:
--   * COLUMN ALIGNMENT ("column tetris"): columns are declared from the widest
--     fixed-width alignment to the narrowest, variable-length (varlena) last:
--         8 bytes  bigint, timestamptz
--         4 bytes  integer, date
--         2 bytes  smallint
--         1 byte   boolean
--         varlena  text   (no alignment padding, can be TOASTed/compressed)
--     PostgreSQL pads each column to its type alignment, so a bad order such as
--     (bool, bigint, smallint, timestamptz) wastes up to 7 bytes per gap, per
--     row. On 500k+ time entries that is measurable disk, cache and I/O
--     (see the side-by-side demo in 02_seed_volume.sql).
--   * MONEY AS INTEGER CENTS (bigint/integer): exact arithmetic, fixed width
--     (numeric is varlena and slower), strict CHECKs.
--   * time_entries is declaratively partitioned by month (RANGE on work_date):
--     partition pruning for reports, cheap retention (DETACH/DROP a month),
--     smaller per-partition indexes and VACUUM work.
-- =============================================================================

SET client_min_messages = warning;

DROP SCHEMA IF EXISTS agency CASCADE;
CREATE SCHEMA agency;
SET search_path = agency, public;

-- -----------------------------------------------------------------------------
-- clients
-- -----------------------------------------------------------------------------
CREATE TABLE clients (
    created_at          timestamptz NOT NULL DEFAULT now(),          -- 8
    client_id           integer     GENERATED ALWAYS AS IDENTITY,    -- 4
    payment_terms_days  smallint    NOT NULL DEFAULT 30,             -- 2
    is_active           boolean     NOT NULL DEFAULT true,           -- 1
    currency_code       text        NOT NULL DEFAULT 'USD',          -- varlena
    country_code        text        NOT NULL,
    legal_name          text        NOT NULL,
    CONSTRAINT pk_clients PRIMARY KEY (client_id),
    CONSTRAINT uq_clients_legal_name UNIQUE (legal_name),
    CONSTRAINT ck_clients_terms    CHECK (payment_terms_days IN (0, 15, 30, 45, 60, 90)),
    CONSTRAINT ck_clients_currency CHECK (currency_code ~ '^[A-Z]{3}$'),
    CONSTRAINT ck_clients_country  CHECK (country_code  ~ '^[A-Z]{2}$')
);

-- -----------------------------------------------------------------------------
-- team_members  (rates are hourly, in cents)
-- -----------------------------------------------------------------------------
CREATE TABLE team_members (
    created_at             timestamptz NOT NULL DEFAULT now(),       -- 8
    member_id              integer     GENERATED ALWAYS AS IDENTITY, -- 4
    cost_rate_cents        integer     NOT NULL,                     -- 4
    bill_rate_cents        integer     NOT NULL,                     -- 4
    weekly_capacity_hours  smallint    NOT NULL DEFAULT 40,          -- 2
    is_active              boolean     NOT NULL DEFAULT true,        -- 1
    email                  text        NOT NULL,                     -- varlena
    full_name              text        NOT NULL,
    job_role               text        NOT NULL,
    CONSTRAINT pk_team_members PRIMARY KEY (member_id),
    CONSTRAINT uq_team_members_email UNIQUE (email),
    CONSTRAINT ck_tm_cost_rate   CHECK (cost_rate_cents > 0 AND cost_rate_cents <= 100000),
    CONSTRAINT ck_tm_bill_rate   CHECK (bill_rate_cents > 0 AND bill_rate_cents <= 200000),
    CONSTRAINT ck_tm_margin      CHECK (bill_rate_cents >= cost_rate_cents),  -- never bill below cost
    CONSTRAINT ck_tm_capacity    CHECK (weekly_capacity_hours BETWEEN 1 AND 60),
    CONSTRAINT ck_tm_email       CHECK (email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$')
);

-- -----------------------------------------------------------------------------
-- projects   status: 0=planned 1=active 2=on_hold 3=completed
-- -----------------------------------------------------------------------------
CREATE TABLE projects (
    budget_cents  bigint      NOT NULL,                              -- 8
    created_at    timestamptz NOT NULL DEFAULT now(),                -- 8
    project_id    integer     GENERATED ALWAYS AS IDENTITY,          -- 4
    client_id     integer     NOT NULL,                              -- 4
    start_date    date        NOT NULL,                              -- 4
    end_date      date        NOT NULL,                              -- 4
    status        smallint    NOT NULL DEFAULT 0,                    -- 2
    is_fixed_fee  boolean     NOT NULL DEFAULT false,                -- 1
    project_name  text        NOT NULL,                              -- varlena
    CONSTRAINT pk_projects PRIMARY KEY (project_id),
    CONSTRAINT fk_projects_client FOREIGN KEY (client_id) REFERENCES clients (client_id),
    CONSTRAINT uq_projects_client_name UNIQUE (client_id, project_name),
    CONSTRAINT ck_projects_budget CHECK (budget_cents > 0 AND budget_cents <= 100000000000),
    CONSTRAINT ck_projects_dates  CHECK (end_date >= start_date),
    CONSTRAINT ck_projects_status CHECK (status BETWEEN 0 AND 3)
);
CREATE INDEX ix_projects_client ON projects (client_id);

-- -----------------------------------------------------------------------------
-- tasks   status: 0=todo 1=in_progress 2=done
-- -----------------------------------------------------------------------------
CREATE TABLE tasks (
    created_at         timestamptz NOT NULL DEFAULT now(),           -- 8
    task_id            integer     GENERATED ALWAYS AS IDENTITY,     -- 4
    project_id         integer     NOT NULL,                         -- 4
    estimated_minutes  integer     NOT NULL,                         -- 4
    status             smallint    NOT NULL DEFAULT 0,               -- 2
    task_name          text        NOT NULL,                         -- varlena
    CONSTRAINT pk_tasks PRIMARY KEY (task_id),
    CONSTRAINT fk_tasks_project FOREIGN KEY (project_id) REFERENCES projects (project_id),
    CONSTRAINT ck_tasks_estimate CHECK (estimated_minutes > 0 AND estimated_minutes <= 100000),
    CONSTRAINT ck_tasks_status   CHECK (status BETWEEN 0 AND 2)
);
CREATE INDEX ix_tasks_project ON tasks (project_id);

-- -----------------------------------------------------------------------------
-- billing_periods   status: 0=open 1=closing 2=closed
-- One row per month; guards time-entry writes and the month-end close.
-- -----------------------------------------------------------------------------
CREATE TABLE billing_periods (
    closed_at     timestamptz,                                       -- 8
    period_start  date        NOT NULL,                              -- 4
    status        smallint    NOT NULL DEFAULT 0,                    -- 2
    CONSTRAINT pk_billing_periods PRIMARY KEY (period_start),
    CONSTRAINT ck_bp_month  CHECK (period_start = date_trunc('month', period_start)::date),
    CONSTRAINT ck_bp_status CHECK (status BETWEEN 0 AND 2),
    CONSTRAINT ck_bp_closed CHECK ((status = 2) = (closed_at IS NOT NULL))
);

-- -----------------------------------------------------------------------------
-- invoices   status: 0=draft 1=issued 2=paid 3=void
-- -----------------------------------------------------------------------------
CREATE TABLE invoices (
    invoice_id      bigint      GENERATED ALWAYS AS IDENTITY,        -- 8
    subtotal_cents  bigint      NOT NULL DEFAULT 0,                  -- 8
    tax_cents       bigint      NOT NULL DEFAULT 0,                  -- 8
    total_cents     bigint      NOT NULL DEFAULT 0,                  -- 8
    issued_at       timestamptz NOT NULL DEFAULT now(),              -- 8
    client_id       integer     NOT NULL,                            -- 4
    period_start    date        NOT NULL,                            -- 4
    status          smallint    NOT NULL DEFAULT 1,                  -- 2
    CONSTRAINT pk_invoices PRIMARY KEY (invoice_id),
    CONSTRAINT fk_invoices_client FOREIGN KEY (client_id)    REFERENCES clients (client_id),
    CONSTRAINT fk_invoices_period FOREIGN KEY (period_start) REFERENCES billing_periods (period_start),
    CONSTRAINT uq_invoices_client_period UNIQUE (client_id, period_start),   -- last line of defence vs double billing
    CONSTRAINT ck_inv_non_negative CHECK (subtotal_cents >= 0 AND tax_cents >= 0),
    CONSTRAINT ck_inv_total        CHECK (total_cents = subtotal_cents + tax_cents),
    CONSTRAINT ck_inv_status       CHECK (status BETWEEN 0 AND 3)
);

-- -----------------------------------------------------------------------------
-- time_entries  (partitioned by month on work_date)
-- bill/cost rates are snapshotted per entry: a historical fact (the rate that
-- applied that day), not a transitive dependency, so 3NF holds.
-- -----------------------------------------------------------------------------
CREATE TABLE time_entries (
    entry_id         bigint      GENERATED ALWAYS AS IDENTITY,       -- 8
    created_at       timestamptz NOT NULL DEFAULT now(),             -- 8
    invoice_id       bigint,                                         -- 8 (NULL = unbilled: 0 bytes, 1 bitmap bit)
    task_id          integer     NOT NULL,                           -- 4
    member_id        integer     NOT NULL,                           -- 4
    work_date        date        NOT NULL,                           -- 4
    bill_rate_cents  integer     NOT NULL,                           -- 4
    cost_rate_cents  integer     NOT NULL,                           -- 4
    minutes          smallint    NOT NULL,                           -- 2
    is_billable      boolean     NOT NULL DEFAULT true,              -- 1
    notes            text,                                           -- varlena
    CONSTRAINT pk_time_entries PRIMARY KEY (entry_id, work_date),    -- partition key must be in PK
    CONSTRAINT fk_te_task    FOREIGN KEY (task_id)    REFERENCES tasks (task_id),
    CONSTRAINT fk_te_member  FOREIGN KEY (member_id)  REFERENCES team_members (member_id),
    CONSTRAINT fk_te_invoice FOREIGN KEY (invoice_id) REFERENCES invoices (invoice_id),
    CONSTRAINT ck_te_minutes CHECK (minutes > 0 AND minutes <= 960),        -- max 16h per entry
    CONSTRAINT ck_te_rates   CHECK (bill_rate_cents >= 0 AND cost_rate_cents >= 0),
    CONSTRAINT ck_te_invoiced_billable CHECK (is_billable OR invoice_id IS NULL)  -- non-billable time is never invoiced
) PARTITION BY RANGE (work_date);

-- Monthly partitions Jan-2025 .. Dec-2026 (+ matching billing periods) and a DEFAULT catch-all.
DO $$
DECLARE
    m date;
BEGIN
    FOR m IN SELECT generate_series(date '2025-01-01', date '2026-12-01', interval '1 month')::date LOOP
        EXECUTE format(
            'CREATE TABLE agency.%I PARTITION OF agency.time_entries FOR VALUES FROM (%L) TO (%L)',
            'time_entries_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month')::date);
        INSERT INTO agency.billing_periods (period_start) VALUES (m);
    END LOOP;
END $$;
CREATE TABLE time_entries_default PARTITION OF time_entries DEFAULT;

-- FK-supporting indexes (propagated to every partition automatically).
CREATE INDEX ix_te_task    ON time_entries (task_id);
CREATE INDEX ix_te_invoice ON time_entries (invoice_id) WHERE invoice_id IS NOT NULL;

-- -----------------------------------------------------------------------------
-- Guard: no financial writes into a period that is closing/closed.
-- FOR SHARE on the period row conflicts with the closer's UPDATE
-- (FOR NO KEY UPDATE), so an insert and a month close serialize cleanly.
-- Fires only when financially relevant columns change (not on invoice_id),
-- so the billing procedure can stamp invoice_id while the period is closing.
-- -----------------------------------------------------------------------------
CREATE FUNCTION guard_open_period() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_status smallint;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        SELECT status INTO v_status FROM agency.billing_periods
         WHERE period_start = date_trunc('month', OLD.work_date)::date FOR SHARE;
        IF v_status > 0 THEN
            RAISE EXCEPTION 'billing period % is locked (status %)',
                date_trunc('month', OLD.work_date)::date, v_status USING ERRCODE = 'check_violation';
        END IF;
    END IF;
    SELECT status INTO v_status FROM agency.billing_periods
     WHERE period_start = date_trunc('month', NEW.work_date)::date FOR SHARE;
    IF v_status > 0 THEN
        RAISE EXCEPTION 'billing period % is locked (status %)',
            date_trunc('month', NEW.work_date)::date, v_status USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER trg_te_guard_open_period
BEFORE INSERT OR UPDATE OF work_date, minutes, bill_rate_cents, cost_rate_cents, is_billable, task_id, member_id
ON time_entries
FOR EACH ROW EXECUTE FUNCTION guard_open_period();
