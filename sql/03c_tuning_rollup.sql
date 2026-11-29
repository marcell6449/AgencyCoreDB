-- =====================================================================
-- AgencyCoreDB · 03c_tuning_rollup.sql
-- Layer 2 of tuning. The AFTER plans of Q1/Q3 proved the bottleneck is
-- NOT I/O any more: it is the HashAggregate doing NUMERIC math over
-- ~1.1M rows (and spilling: "Batches: 5 Disk Usage: 3488kB").
-- Indexes cannot fix CPU-bound aggregation. Two fixes:
--   a) work_mem sized per ROLE for reporting (not globally: work_mem is
--      per sort/hash node *per connection*, a global bump risks OOM).
--   b) A monthly rollup: closed months are immutable after billing, so
--      pre-aggregate once and read 30k rows instead of 1.1M.
-- =====================================================================
SET search_path = agency, public;

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'reporting') THEN
    CREATE ROLE reporting NOLOGIN;
  END IF;
END $$;
ALTER ROLE reporting SET work_mem = '32MB';
GRANT USAGE ON SCHEMA agency TO reporting;
GRANT SELECT ON ALL TABLES IN SCHEMA agency TO reporting;

DROP MATERIALIZED VIEW IF EXISTS mv_project_monthly_burn;
CREATE MATERIALIZED VIEW mv_project_monthly_burn AS
SELECT t.project_id,
       date_trunc('month', te.work_date)::date        AS month,
       sum(te.hours)                                  AS billable_hours,
       sum(te.hours * m.hourly_rate)                  AS revenue,
       sum(te.hours * m.hourly_cost)                  AS labor_cost,
       max(te.work_date)                              AS last_activity
FROM time_entries te
JOIN tasks        t ON t.task_id   = te.task_id
JOIN team_members m ON m.member_id = te.member_id
WHERE te.is_billable
GROUP BY 1, 2;

-- UNIQUE index -> enables REFRESH MATERIALIZED VIEW CONCURRENTLY
-- (readers are never blocked during the nightly refresh).
CREATE UNIQUE INDEX mv_pmb_pk ON mv_project_monthly_burn (project_id, month);
CREATE INDEX mv_pmb_month ON mv_project_monthly_burn (month) INCLUDE (project_id, billable_hours, revenue, labor_cost);
GRANT SELECT ON mv_project_monthly_burn TO reporting;
VACUUM (ANALYZE) mv_project_monthly_burn;

SELECT count(*) AS rollup_rows,
       pg_size_pretty(pg_total_relation_size('mv_project_monthly_burn')) AS rollup_size
FROM mv_project_monthly_burn;
