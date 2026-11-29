-- =====================================================================
-- AgencyCoreDB · 02_seed_1m_rows.sql
-- Pure-SQL stress data (generate_series + CTEs, zero external deps).
--   500 clients · 2,500 projects · 25,000 tasks · 150 members
--   1,500,000 time entries spread over the last 12 months (partitions)
-- Deterministic: setseed() makes every run produce the same dataset,
-- so benchmarks are reproducible.
-- =====================================================================
SET search_path = agency, public;
SELECT setseed(0.42);

TRUNCATE time_entries, invoices, tasks, projects, team_members, clients RESTART IDENTITY CASCADE;

INSERT INTO clients (name, billing_email, is_active, created_at)
SELECT 'Client ' || lpad(g::text, 4, '0'),
       'billing' || g || '@client' || g || '.example.com',
       random() > 0.05,
       now() - (random() * interval '3 years')
FROM generate_series(1, 500) g;

INSERT INTO team_members (full_name, email, role, hourly_rate, hourly_cost)
SELECT 'Member ' || g,
       'member' || g || '@agency.example.com',
       (ARRAY['Developer','Designer','PM','QA','Strategist'])[1 + (g % 5)],
       r.rate,
       round(r.rate * (0.35 + random() * 0.25)::numeric, 2)          -- cost = 35-60% of rate
FROM generate_series(1, 150) g
CROSS JOIN LATERAL (SELECT round((45 + random() * 155)::numeric, 2) AS rate
                    WHERE g > 0) r;                          -- LATERAL -> re-evaluated per row

INSERT INTO projects (client_id, name, start_date, end_date, is_billable, budget)
SELECT 1 + (g % 500),
       'Project ' || g,
       s.start_date,
       CASE WHEN random() < 0.3 THEN s.start_date + (90 + (random() * 300)::int) END,
       s.billable,
       CASE WHEN s.billable THEN round((20000 + random() * 230000)::numeric, 2) ELSE 0 END
FROM generate_series(1, 2500) g
CROSS JOIN LATERAL (SELECT current_date - (30 + (random() * 700)::int) AS start_date,
                           random() < 0.9 AS billable
                    WHERE g > 0) s;

INSERT INTO tasks (project_id, title, is_billable, estimated_hours)
SELECT 1 + (g % 2500),
       'Task ' || g,
       random() < 0.85,
       round((2 + random() * 78)::numeric, 2)
FROM generate_series(1, 25000) g;

-- 1.5M rows. Older entries are mostly approved; the last ~3 weeks hold
-- drafts/submitted (realistic open period). Hours in quarter-hour steps.
-- Rows are inserted in date order, as a live system appends them: this
-- gives work_date a physical correlation ~1.0, which is what BRIN needs.
INSERT INTO time_entries (task_id, member_id, work_date, hours, is_billable, status, notes, created_at)
SELECT d.task_id,
       d.member_id,
       d.work_date,
       (1 + floor(random() * 32)) / 4.0,                     -- 0.25 .. 8.00 h
       t.is_billable AND random() < 0.9,
       CASE WHEN d.work_date < current_date - 21 THEN 'approved'::entry_status
            WHEN random() < 0.5 THEN 'submitted'::entry_status
            ELSE 'draft'::entry_status END,
       CASE WHEN random() < 0.3 THEN 'Worked on deliverable #' || d.g END,
       d.work_date + interval '18 hours'
FROM (
    SELECT g,
           1 + floor(random() * 25000)::bigint AS task_id,
           1 + floor(random() * 150)::bigint   AS member_id,
           current_date - floor(random() * 365)::int AS work_date
    FROM generate_series(1, 1500000) g
) d
JOIN tasks t USING (task_id)
ORDER BY d.work_date, d.g;                               -- chronological, like real appends

VACUUM (ANALYZE);   -- sets hint bits + visibility map (needed for Index Only Scans)

-- =====================================================================
-- DISK FOOTPRINT (catalog queries)
-- =====================================================================
\echo '--- Size per table (heap / indexes / toast+fsm+vm / total) ---'
SELECT c.relname                                              AS table_name,
       c.reltuples::bigint                                    AS est_rows,
       pg_size_pretty(pg_relation_size(c.oid))                AS heap,
       pg_size_pretty(pg_indexes_size(c.oid))                 AS indexes,
       pg_size_pretty(pg_total_relation_size(c.oid)
                      - pg_relation_size(c.oid)
                      - pg_indexes_size(c.oid))               AS toast_fsm_vm,
       pg_size_pretty(pg_total_relation_size(c.oid))          AS total
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'agency' AND c.relkind = 'r'
ORDER BY pg_total_relation_size(c.oid) DESC;

\echo '--- Partitioned table total (sum of all partitions) ---'
SELECT count(*)                                               AS partitions,
       pg_size_pretty(sum(pg_relation_size(i.inhrelid)))      AS heap,
       pg_size_pretty(sum(pg_indexes_size(i.inhrelid)))       AS indexes,
       pg_size_pretty(sum(pg_total_relation_size(i.inhrelid))) AS total
FROM pg_inherits i
WHERE i.inhparent = 'agency.time_entries'::regclass;

\echo '--- Live/dead tuples per partition (pg_stat_user_tables) ---'
SELECT relname, n_live_tup, n_dead_tup, last_analyze, last_autoanalyze
FROM pg_stat_user_tables
WHERE schemaname = 'agency' AND relname LIKE 'time_entries%'
ORDER BY relname;

\echo '--- Average tuple size on disk ---'
SELECT (SELECT round(avg(pg_column_size(t.*)), 1)
        FROM time_entries t)                                   AS avg_tuple_bytes_with_header,
       round((SELECT sum(pg_relation_size(inhrelid)) FROM pg_inherits
              WHERE inhparent = 'agency.time_entries'::regclass)::numeric
             / (SELECT count(*) FROM time_entries), 1)         AS heap_bytes_per_row_incl_page_overhead;
