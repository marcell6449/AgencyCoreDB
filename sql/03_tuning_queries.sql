-- =====================================================================
-- AgencyCoreDB · 03_tuning_queries.sql
-- The 3 heavy analytical/financial queries, wrapped in
-- EXPLAIN (ANALYZE, BUFFERS). Run once BEFORE and once AFTER
-- 03b_tuning_indexes.sql (see run_benchmarks.sh).
-- What to look at in each plan:
--   * Seq Scan vs Index / Index Only / Bitmap Heap Scan
--   * Buffers: shared hit (RAM) vs shared read (disk/OS cache)
--   * Sort Method: external merge  Disk: NNNkB  -> work_mem spill
--   * "Subplans Removed" / partitions listed -> partition pruning
-- =====================================================================
SET search_path = agency, public;
SET max_parallel_workers_per_gather = 0;  -- single-core numbers: honest, comparable
SET work_mem = '4MB';                     -- PostgreSQL default, typical of an untuned startup
SET jit = off;

\echo '=== Q1: real profitability per project, last closed quarter ==='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING ON)
SELECT p.project_id,
       p.name,
       p.budget,
       sum(te.hours)                                     AS billable_hours,
       sum(te.hours * m.hourly_rate)                     AS revenue,
       sum(te.hours * m.hourly_cost)                     AS labor_cost,
       sum(te.hours * (m.hourly_rate - m.hourly_cost))   AS gross_margin,
       round(100 * sum(te.hours * m.hourly_rate) / p.budget, 1) AS pct_budget_used
FROM time_entries te
JOIN tasks        t ON t.task_id   = te.task_id
JOIN projects     p ON p.project_id = t.project_id
JOIN team_members m ON m.member_id  = te.member_id
WHERE te.is_billable
  AND p.is_billable
  AND te.work_date >= date_trunc('quarter', current_date)::date - interval '3 months'
  AND te.work_date <  date_trunc('quarter', current_date)::date
GROUP BY p.project_id, p.name, p.budget
ORDER BY gross_margin DESC;

\echo '=== Q2: utilization ranking per member (billable vs non-billable) for one client, last 6 months ==='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING ON)
SELECT m.member_id,
       m.full_name,
       sum(te.hours) FILTER (WHERE te.is_billable)       AS billable_hours,
       sum(te.hours) FILTER (WHERE NOT te.is_billable)   AS non_billable_hours,
       round(100 * sum(te.hours) FILTER (WHERE te.is_billable) / sum(te.hours), 1) AS utilization_pct,
       rank() OVER (ORDER BY sum(te.hours) FILTER (WHERE te.is_billable) DESC NULLS LAST) AS rnk
FROM time_entries te
JOIN tasks        t ON t.task_id    = te.task_id
JOIN projects     p ON p.project_id = t.project_id
JOIN team_members m ON m.member_id  = te.member_id
WHERE p.client_id = 42
  AND te.work_date >= current_date - 180
GROUP BY m.member_id, m.full_name
ORDER BY rnk;

\echo '=== Q3: real-time budget deviation (active billable projects, all-time burn) ==='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING ON)
WITH burn AS (
    SELECT t.project_id,
           sum(te.hours * m.hourly_rate) AS billed_value,
           max(te.work_date)             AS last_activity
    FROM time_entries te
    JOIN tasks        t ON t.task_id   = te.task_id
    JOIN team_members m ON m.member_id = te.member_id
    WHERE te.is_billable
    GROUP BY t.project_id
)
SELECT p.project_id, p.name, p.budget, b.billed_value,
       b.billed_value - p.budget                        AS overrun,
       round(100 * b.billed_value / p.budget, 1)        AS burn_pct,
       b.last_activity
FROM burn b
JOIN projects p ON p.project_id = b.project_id
WHERE p.is_billable
  AND p.end_date IS NULL
  AND b.billed_value > p.budget * 0.8
ORDER BY burn_pct DESC;

\echo '=== Q4: date-range lookup (one week) - B-Tree vs BRIN on work_date ==='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING ON)
SELECT count(*), sum(hours)
FROM time_entries
WHERE work_date BETWEEN current_date - 60 AND current_date - 54;
