-- Q1 / Q3 rewritten on the rollup, executed as the reporting role.
SET search_path = agency, public;
SET ROLE reporting;
-- ALTER ROLE ... SET applies at LOGIN, not on SET ROLE; emulate the login here:
SET work_mem = '32MB';
SET max_parallel_workers_per_gather = 0; SET jit = off;
\echo '=== Q1-rollup: profitability per project, last closed quarter ==='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT p.project_id, p.name, p.budget,
       sum(r.billable_hours) AS billable_hours, sum(r.revenue) AS revenue,
       sum(r.labor_cost) AS labor_cost, sum(r.revenue - r.labor_cost) AS gross_margin,
       round(100 * sum(r.revenue) / p.budget, 1) AS pct_budget_used
FROM mv_project_monthly_burn r
JOIN projects p ON p.project_id = r.project_id
WHERE p.is_billable
  AND r.month >= date_trunc('quarter', current_date)::date - interval '3 months'
  AND r.month <  date_trunc('quarter', current_date)::date
GROUP BY p.project_id, p.name, p.budget
ORDER BY gross_margin DESC;
\echo '=== Q3-rollup: budget deviation ==='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
WITH burn AS (
  SELECT project_id, sum(revenue) AS billed_value, max(last_activity) AS last_activity
  FROM mv_project_monthly_burn GROUP BY project_id)
SELECT p.project_id, p.name, p.budget, b.billed_value,
       b.billed_value - p.budget AS overrun,
       round(100 * b.billed_value / p.budget, 1) AS burn_pct, b.last_activity
FROM burn b JOIN projects p ON p.project_id = b.project_id
WHERE p.is_billable AND p.end_date IS NULL AND b.billed_value > p.budget * 0.8
ORDER BY burn_pct DESC;
\echo '=== Q3-raw with reporting work_mem (32MB): spill gone? ==='
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
WITH burn AS (
  SELECT t.project_id, sum(te.hours * m.hourly_rate) AS billed_value, max(te.work_date) AS last_activity
  FROM time_entries te JOIN tasks t ON t.task_id = te.task_id
  JOIN team_members m ON m.member_id = te.member_id
  WHERE te.is_billable GROUP BY t.project_id)
SELECT p.project_id, b.billed_value FROM burn b JOIN projects p ON p.project_id = b.project_id
WHERE p.is_billable AND p.end_date IS NULL AND b.billed_value > p.budget * 0.8;
RESET ROLE;
