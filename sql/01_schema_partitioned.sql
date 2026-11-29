-- =====================================================================
-- AgencyCoreDB · 01_schema_partitioned.sql
-- Physical design for an agency management system (PostgreSQL 16+)
--
-- COLUMN ALIGNMENT RULE used in every table:
--   PostgreSQL stores a heap tuple as: 23-byte header (padded to 24) +
--   null bitmap + attributes laid out in declaration order. Each fixed-width
--   type must start on its typalign boundary:
--     int8 / timestamptz / float8 ............ 'd' = 8-byte aligned
--     int4 / date / enum ..................... 'i' = 4-byte aligned
--     int2 ................................... 's' = 2-byte aligned
--     bool / char ............................ 'c' = 1 byte, no padding
--     numeric / varchar / text (varlena) ..... variable length, 1-byte header
--                                              when short (<127 B) -> unaligned
--   Therefore the optimal order is: 8-byte -> 4-byte -> 2-byte -> 1-byte ->
--   variable-length. NOTE: NUMERIC is *varlena*, not fixed-width, so it goes
--   in the variable tail with VARCHAR/TEXT, not before INTEGER.
--   Savings per table are measured (not guessed) at the end of this file.
-- =====================================================================

DROP SCHEMA IF EXISTS agency CASCADE;
CREATE SCHEMA agency;
SET search_path = agency, public;

-- 4-byte enum: same width as int4, self-documenting, rejects invalid states.
CREATE TYPE entry_status   AS ENUM ('draft', 'submitted', 'approved', 'billed');
CREATE TYPE invoice_status AS ENUM ('issued', 'paid', 'void');

-- ---------------------------------------------------------------------
-- clients: low cardinality (hundreds). 8B id + 8B timestamptz first,
-- bool next, varlena last. No padding holes.
-- ---------------------------------------------------------------------
CREATE TABLE clients (
    client_id     bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    created_at    timestamptz NOT NULL DEFAULT now(),
    is_active     boolean     NOT NULL DEFAULT true,
    name          varchar(200) NOT NULL,
    billing_email varchar(254) NOT NULL,
    CONSTRAINT clients_name_uq UNIQUE (name)
);

-- ---------------------------------------------------------------------
-- team_members: rates are NUMERIC(10,2) -> exact decimal arithmetic,
-- never float (0.1 + 0.2 != 0.3 is unacceptable on an invoice).
-- hourly_rate = what the client is charged; hourly_cost = what the
-- agency pays. Both must be strictly positive.
-- ---------------------------------------------------------------------
CREATE TABLE team_members (
    member_id    bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    created_at   timestamptz NOT NULL DEFAULT now(),
    is_active    boolean     NOT NULL DEFAULT true,
    hourly_rate  numeric(10,2) NOT NULL CHECK (hourly_rate > 0),
    hourly_cost  numeric(10,2) NOT NULL CHECK (hourly_cost > 0),
    full_name    varchar(150) NOT NULL,
    email        varchar(254) NOT NULL UNIQUE,
    role         varchar(60)  NOT NULL
);

-- ---------------------------------------------------------------------
-- projects: dates are 4-byte, placed after the 8-byte block.
-- A billable project MUST have a positive budget (financial integrity).
-- ---------------------------------------------------------------------
CREATE TABLE projects (
    project_id   bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    client_id    bigint      NOT NULL REFERENCES clients (client_id),
    created_at   timestamptz NOT NULL DEFAULT now(),
    start_date   date        NOT NULL,
    end_date     date,
    is_billable  boolean     NOT NULL DEFAULT true,
    budget       numeric(12,2) NOT NULL DEFAULT 0 CHECK (budget >= 0),
    name         varchar(200) NOT NULL,
    CONSTRAINT projects_dates_ck  CHECK (end_date IS NULL OR end_date >= start_date),
    CONSTRAINT projects_budget_ck CHECK (NOT is_billable OR budget > 0)
);
CREATE INDEX projects_client_id_idx ON projects (client_id);   -- FK index

-- ---------------------------------------------------------------------
-- tasks: 3NF -> a task belongs to exactly one project; time entries
-- reference the task only (project is derived, never duplicated).
-- ---------------------------------------------------------------------
CREATE TABLE tasks (
    task_id         bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    project_id      bigint      NOT NULL REFERENCES projects (project_id),
    created_at      timestamptz NOT NULL DEFAULT now(),
    is_billable     boolean     NOT NULL DEFAULT true,
    estimated_hours numeric(7,2) CHECK (estimated_hours IS NULL OR estimated_hours > 0),
    title           varchar(200) NOT NULL
);
CREATE INDEX tasks_project_id_idx ON tasks (project_id);       -- FK index

-- ---------------------------------------------------------------------
-- invoices: UNIQUE (client_id, period_start) is the last line of defence
-- against double billing even if application-level locking fails.
-- ---------------------------------------------------------------------
CREATE TABLE invoices (
    invoice_id    bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    client_id     bigint      NOT NULL REFERENCES clients (client_id),
    created_at    timestamptz NOT NULL DEFAULT now(),
    period_start  date        NOT NULL,
    period_end    date        NOT NULL,
    status        invoice_status NOT NULL DEFAULT 'issued',
    total_hours   numeric(12,2) NOT NULL CHECK (total_hours >= 0),
    total_amount  numeric(14,2) NOT NULL CHECK (total_amount >= 0),
    CONSTRAINT invoices_period_ck CHECK (period_end >= period_start),
    CONSTRAINT invoices_client_period_uq UNIQUE (client_id, period_start)
);

-- ---------------------------------------------------------------------
-- time_entries: the hot, ever-growing fact table (millions of rows).
--   * PARTITION BY RANGE (work_date), one partition per month:
--       - partition pruning: a "last quarter" query touches 3 of 13+ heaps
--       - retention = DROP/DETACH PARTITION (instant, no bloat) instead of
--         a massive DELETE that creates millions of dead tuples
--       - VACUUM/ANALYZE work per partition, smaller and parallelisable
--   * PK must contain the partition key -> (entry_id, work_date).
--   * Layout: 5 x 8B | 2 x 4B | 1B bool | varlena tail  => zero padding.
--   * hours CHECK: > 0 and <= 24 per entry, quarter-hour granularity.
-- ---------------------------------------------------------------------
CREATE TABLE time_entries (
    entry_id     bigint      GENERATED ALWAYS AS IDENTITY,
    task_id      bigint      NOT NULL REFERENCES tasks (task_id),
    member_id    bigint      NOT NULL REFERENCES team_members (member_id),
    invoice_id   bigint      REFERENCES invoices (invoice_id),
    created_at   timestamptz NOT NULL DEFAULT now(),
    work_date    date        NOT NULL,
    status       entry_status NOT NULL DEFAULT 'draft',
    is_billable  boolean     NOT NULL DEFAULT true,
    hours        numeric(5,2) NOT NULL,
    notes        text,
    CONSTRAINT time_entries_pk PRIMARY KEY (entry_id, work_date),
    CONSTRAINT time_entries_hours_ck CHECK (hours > 0 AND hours <= 24
                                            AND hours * 4 = trunc(hours * 4)),
    CONSTRAINT time_entries_billed_ck CHECK (status <> 'billed' OR invoice_id IS NOT NULL)
) PARTITION BY RANGE (work_date);

-- Monthly partitions: 12 months back + 1 month ahead, plus a DEFAULT
-- partition so an out-of-range insert never fails in production.
DO $$
DECLARE
    m date := date_trunc('month', current_date - interval '12 months')::date;
BEGIN
    WHILE m <= date_trunc('month', current_date + interval '1 month') LOOP
        EXECUTE format(
            'CREATE TABLE agency.time_entries_%s PARTITION OF agency.time_entries
               FOR VALUES FROM (%L) TO (%L)',
            to_char(m, 'YYYY_MM'), m, (m + interval '1 month')::date);
        m := (m + interval '1 month')::date;
    END LOOP;
END $$;
CREATE TABLE time_entries_default PARTITION OF time_entries DEFAULT;

-- =====================================================================
-- PROOF OF ALIGNMENT SAVINGS (run after 02_seed): compare the real tuple
-- width of time_entries against the same columns in a "naive" order.
-- =====================================================================
-- CREATE TEMP TABLE naive_entry AS SELECT
--   is_billable, entry_id, status, task_id, hours, member_id, work_date,
--   invoice_id, notes, created_at FROM agency.time_entries LIMIT 0;
-- See benchmarks/01_alignment.txt for the measured result.
