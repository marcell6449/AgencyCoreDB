-- =============================================================================
-- AgencyCoreDB :: 02_seed_volume.sql
-- Stress-volume seed using only native set-based SQL (generate_series).
--   500 clients | 150 team members | 2,500 projects | 25,000 tasks
--   520,000 time entries spread over Jan-2025 .. Oct-2026 (22 monthly partitions)
-- Deterministic: setseed() makes every run produce the same dataset.
-- =============================================================================

SET search_path = agency, public;
SET client_min_messages = warning;
SELECT setseed(0.42);

\timing on

-- 500 clients ------------------------------------------------------------------
INSERT INTO clients (legal_name, country_code, currency_code, payment_terms_days)
SELECT format('Client %s LLC', lpad(g::text, 4, '0')),
       (ARRAY['US','CA','GB','DE','ES','MX','CR','AU'])[1 + g % 8],
       (ARRAY['USD','USD','GBP','EUR','EUR','USD','USD','AUD'])[1 + g % 8],
       (ARRAY[0,15,30,30,45,60])[1 + g % 6]
FROM generate_series(1, 500) AS g;

-- 150 team members (bill rate always >= cost rate) -----------------------------
INSERT INTO team_members (full_name, email, job_role, cost_rate_cents, bill_rate_cents, weekly_capacity_hours)
SELECT format('Member %s', lpad(g::text, 3, '0')),
       format('member%s@agencycore.test', g),
       (ARRAY['Developer','Designer','PM','QA','Data Engineer'])[1 + g % 5],
       2000 + (g * 37) % 4000,                       -- $20.00 .. $59.99 / h cost
       (2000 + (g * 37) % 4000) * 2 + (g % 7) * 500, -- ~2x markup
       (ARRAY[40,40,40,32,20])[1 + g % 5]
FROM generate_series(1, 150) AS g;

-- 2,500 projects (5 per client) ------------------------------------------------
INSERT INTO projects (client_id, project_name, budget_cents, start_date, end_date, status, is_fixed_fee)
SELECT 1 + (g - 1) % 500,
       format('Project %s', lpad(g::text, 5, '0')),
       500000 + (random() * 4500000)::bigint,        -- $5k .. $50k
       date '2025-01-01' + (g * 7) % 300,
       date '2025-01-01' + (g * 7) % 300 + 120 + g % 240,
       g % 4,
       g % 5 = 0
FROM generate_series(1, 2500) AS g;

-- 25,000 tasks (10 per project) ------------------------------------------------
INSERT INTO tasks (project_id, task_name, estimated_minutes, status)
SELECT 1 + (g - 1) / 10,
       format('Task %s', g),
       120 + (random() * 2400)::int,
       g % 3
FROM generate_series(1, 25000) AS g;

-- 520,000 time entries ---------------------------------------------------------
-- work_date grows monotonically with g, so rows land physically ordered by date
-- inside each partition (perfect correlation -> ideal for BRIN, see 03).
-- Rates are snapshotted from team_members at insert time.
INSERT INTO time_entries (task_id, member_id, work_date, minutes, is_billable,
                          bill_rate_cents, cost_rate_cents, created_at)
SELECT 1 + (random() * 24999)::int,
       m.member_id,
       d.work_date,
       (15 * (1 + (random() * 31)::int))::smallint,  -- 15 min .. 8 h
       random() < 0.80,                              -- ~80% billable
       m.bill_rate_cents,
       m.cost_rate_cents,
       d.work_date + interval '18 hours'
FROM generate_series(1, 520000) AS g
CROSS JOIN LATERAL (SELECT date '2025-01-01' + ((g - 1) * 669 / 520000) AS work_date) AS d
JOIN team_members AS m ON m.member_id = 1 + g % 150;

VACUUM (ANALYZE) clients, team_members, projects, tasks, time_entries;

\timing off

-- Row counts ---------------------------------------------------------------------
SELECT 'clients' AS tbl, count(*) FROM clients
UNION ALL SELECT 'team_members', count(*) FROM team_members
UNION ALL SELECT 'projects',     count(*) FROM projects
UNION ALL SELECT 'tasks',        count(*) FROM tasks
UNION ALL SELECT 'time_entries', count(*) FROM time_entries;

-- Disk footprint (heap + indexes + TOAST). Partitioned parents hold no data,
-- so time_entries is summed over its partition tree. --------------------------
SELECT c.relname                                         AS relation,
       pg_size_pretty(pg_total_relation_size(c.oid))     AS total_size,
       pg_size_pretty(pg_relation_size(c.oid))           AS heap_size,
       pg_size_pretty(pg_indexes_size(c.oid))            AS index_size
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'agency' AND c.relkind = 'r' AND c.relname NOT LIKE 'time_entries_%'
UNION ALL
SELECT 'time_entries (all partitions)',
       pg_size_pretty(sum(pg_total_relation_size(relid))),
       pg_size_pretty(sum(pg_relation_size(relid))),
       pg_size_pretty(sum(pg_indexes_size(relid)))
FROM pg_partition_tree('agency.time_entries')
WHERE isleaf
ORDER BY 1;

-- Column-alignment proof: identical data, padding-heavy order vs aligned order.
CREATE UNLOGGED TABLE align_bad (
    is_billable bool, entry_id bigint, minutes smallint, created_at timestamptz,
    task_id int, invoice_id bigint, member_id int, work_date date,
    bill_rate_cents int, cost_rate_cents int, notes text);
CREATE UNLOGGED TABLE align_good (
    entry_id bigint, created_at timestamptz, invoice_id bigint, task_id int,
    member_id int, work_date date, bill_rate_cents int, cost_rate_cents int,
    minutes smallint, is_billable bool, notes text);

INSERT INTO align_bad  SELECT is_billable, entry_id, minutes, created_at, task_id, 0, member_id,
                              work_date, bill_rate_cents, cost_rate_cents, NULL FROM time_entries;
INSERT INTO align_good SELECT entry_id, created_at, 0, task_id, member_id, work_date,
                              bill_rate_cents, cost_rate_cents, minutes, is_billable, NULL FROM time_entries;

SELECT pg_size_pretty(pg_relation_size('align_bad'))  AS misaligned_heap,
       pg_size_pretty(pg_relation_size('align_good')) AS aligned_heap,
       round(100.0 * (1 - pg_relation_size('align_good')::numeric
                        / pg_relation_size('align_bad')), 1) AS pct_saved;

DROP TABLE align_bad, align_good;
