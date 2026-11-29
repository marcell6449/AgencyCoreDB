-- =============================================================================
-- AgencyCoreDB :: 03_tuning_indexes.sql
-- Three heavy analytical / financial queries and the strategic index behind each:
--   Q1 Project profitability     -> PARTIAL index   (WHERE is_billable)
--   Q2 Member utilization        -> COVERING index  (INCLUDE -> Index Only Scan)
--   Q3 Budget burn deviation     -> BRIN vs B-Tree  (size / plan comparison)
-- Every query is run with EXPLAIN (ANALYZE, BUFFERS) so the plan is visible.
-- =============================================================================

SET search_path = agency, public;
SET client_min_messages = warning;

-- =============================================================================
-- Q1. Billable profitability per project for one client account, Q3-2026.
-- 80% of rows are billable, but finance only ever reads billable time.
-- A PARTIAL index stores only those rows: smaller, hotter in cache, and it
-- also carries the money columns so the heap is not touched.
-- =============================================================================
CREATE INDEX ix_te_billable_task
    ON time_entries (task_id, work_date)
    INCLUDE (minutes, bill_rate_cents, cost_rate_cents)
    WHERE is_billable;

VACUUM (ANALYZE) time_entries;   -- refresh visibility map for index-only scans

EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT p.project_id,
       p.project_name,
       round(sum(te.minutes * te.bill_rate_cents) / 6000.0, 2)                         AS revenue_usd,
       round(sum(te.minutes * te.cost_rate_cents) / 6000.0, 2)                         AS labor_cost_usd,
       round(100.0 * (1 - sum(te.minutes * te.cost_rate_cents)::numeric
                        / nullif(sum(te.minutes * te.bill_rate_cents), 0)), 1)          AS margin_pct
FROM projects p
JOIN tasks t         ON t.project_id = p.project_id
JOIN time_entries te ON te.task_id = t.task_id
WHERE p.client_id = 42
  AND te.is_billable
  AND te.work_date >= date '2026-07-01' AND te.work_date < date '2026-10-01'
GROUP BY p.project_id, p.project_name
ORDER BY margin_pct DESC;

-- =============================================================================
-- Q2. Monthly utilization per team member (billable hours / capacity hours).
-- The COVERING index answers the whole aggregate from the index alone
-- (Index Only Scan, "Heap Fetches: 0" once the visibility map is set).
-- =============================================================================
CREATE INDEX ix_te_member_cover
    ON time_entries (member_id, work_date)
    INCLUDE (minutes, is_billable);

VACUUM (ANALYZE) time_entries;

EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
WITH hours AS (
    SELECT member_id,
           sum(minutes) FILTER (WHERE is_billable) / 60.0 AS billable_h,
           sum(minutes) / 60.0                            AS logged_h
    FROM time_entries
    WHERE member_id BETWEEN 1 AND 30
      AND work_date >= date '2026-09-01' AND work_date < date '2026-10-01'
    GROUP BY member_id
)
SELECT m.member_id,
       m.full_name,
       m.job_role,
       round(h.logged_h, 1)                                                   AS logged_h,
       round(h.billable_h, 1)                                                 AS billable_h,
       round(100 * h.billable_h / (m.weekly_capacity_hours * 30 / 7.0), 1)     AS utilization_pct
FROM hours h
JOIN team_members m USING (member_id)
ORDER BY utilization_pct DESC;

-- =============================================================================
-- Q3. Budget burn deviation for a reporting week: actual billable spend vs the
-- pro-rated weekly budget of every project active that week.
-- work_date is perfectly correlated with physical row order (append-only
-- time tracking), which is the ideal case for BRIN: a few KB instead of MB.
-- We build both index types, compare size, and keep BRIN.
-- =============================================================================

-- B-Tree variant
CREATE INDEX ix_te_work_date_btree ON time_entries (work_date);
ANALYZE time_entries;

EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT count(*) FROM time_entries
WHERE work_date >= date '2026-08-10' AND work_date < date '2026-08-17';

-- BRIN variant (pages_per_range tuned down: partitions are small)
CREATE INDEX ix_te_work_date_brin ON time_entries USING brin (work_date) WITH (pages_per_range = 16);

SELECT 'btree' AS index_type,
       pg_size_pretty(sum(pg_relation_size(t.relid))) AS total_size
FROM pg_partition_tree('agency.ix_te_work_date_btree') t WHERE t.isleaf
UNION ALL
SELECT 'brin',
       pg_size_pretty(sum(pg_relation_size(t.relid)))
FROM pg_partition_tree('agency.ix_te_work_date_brin') t WHERE t.isleaf;

DROP INDEX ix_te_work_date_btree;
ANALYZE time_entries;

EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
WITH week_spend AS (
    SELECT t.project_id,
           sum(te.minutes * te.bill_rate_cents) / 60 AS spent_cents
    FROM time_entries te
    JOIN tasks t ON t.task_id = te.task_id
    WHERE te.is_billable
      AND te.work_date >= date '2026-08-10' AND te.work_date < date '2026-08-17'
    GROUP BY t.project_id
)
SELECT p.project_id,
       p.project_name,
       round(ws.spent_cents / 100.0, 2)                                            AS spent_usd,
       round(p.budget_cents * 7.0 / (p.end_date - p.start_date + 1) / 100, 2)       AS planned_usd,
       round(100.0 * (ws.spent_cents / (p.budget_cents * 7.0 / (p.end_date - p.start_date + 1)) - 1), 1)
                                                                                    AS deviation_pct
FROM week_spend ws
JOIN projects p ON p.project_id = ws.project_id
WHERE date '2026-08-10' BETWEEN p.start_date AND p.end_date
ORDER BY deviation_pct DESC
LIMIT 20;

-- Final index inventory on time_entries (summed over partitions) ------------------
SELECT i.relname AS parent_index,
       pg_size_pretty(sum(pg_relation_size(t.relid))) AS size
FROM pg_class i
JOIN pg_index x ON x.indexrelid = i.oid
CROSS JOIN LATERAL pg_partition_tree(i.oid) t
WHERE x.indrelid = 'agency.time_entries'::regclass AND t.isleaf
GROUP BY i.relname
ORDER BY sum(pg_relation_size(t.relid)) DESC;
