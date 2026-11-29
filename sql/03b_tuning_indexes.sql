-- =====================================================================
-- AgencyCoreDB · 03b_tuning_indexes.sql
-- Index strategy derived from the BEFORE plans. Indexes created on the
-- partitioned parent cascade to every partition (and future ones).
-- =====================================================================
SET search_path = agency, public;

-- 1) PARTIAL + COVERING for Q1 / Q3.
--    Only billable rows (~77%) are indexed -> smaller than a full index.
--    INCLUDE carries task_id, member_id, hours in the leaf pages, so the
--    executor never visits the heap: Index Only Scan (visibility map
--    permitting -> keep autovacuum healthy).
CREATE INDEX te_billable_date_cov_idx
    ON time_entries (work_date)
    INCLUDE (task_id, member_id, hours)
    WHERE is_billable;

-- 2) COMPOSITE + COVERING for Q2 (drill-down by client -> tasks).
--    Nested Loop: for each of the client's ~50 tasks, probe by task_id and
--    range on work_date; INCLUDE avoids heap fetches.
--    Also serves as the FK index for time_entries.task_id (deletes on tasks).
CREATE INDEX te_task_date_cov_idx
    ON time_entries (task_id, work_date)
    INCLUDE (member_id, hours, is_billable);

-- 3) FK index for member_id (cheap, prevents seq scans on member deletes).
CREATE INDEX te_member_idx ON time_entries (member_id);

-- 4) B-Tree vs BRIN on work_date (Q4). Both are built so their size can be
--    compared; the benchmark runs Q4 with each one in isolation.
CREATE INDEX te_work_date_btree ON time_entries USING btree (work_date);
CREATE INDEX te_work_date_brin  ON time_entries USING brin  (work_date)
    WITH (pages_per_range = 32);

VACUUM (ANALYZE) time_entries;

\echo '--- Index sizes (summed across partitions) ---'
SELECT pi.relname                                         AS parent_index,
       pg_size_pretty(sum(pg_relation_size(ci.oid)))      AS size,
       sum(pg_relation_size(ci.oid))                      AS bytes
FROM pg_class pi
JOIN pg_inherits inh ON inh.inhparent = pi.oid
JOIN pg_class ci     ON ci.oid = inh.inhrelid
WHERE pi.relkind = 'I'
  AND pi.relnamespace = 'agency'::regnamespace
  AND pi.relname LIKE 'te_%'
GROUP BY pi.relname
ORDER BY bytes DESC;
