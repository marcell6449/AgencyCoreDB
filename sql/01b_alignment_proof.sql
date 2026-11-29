-- Measures the padding saved by column ordering on time_entries.
SET search_path = agency, public;
DROP TABLE IF EXISTS public.naive_entries, public.aligned_entries;
-- Naive order: interleaves 1/4/8-byte and varlena columns (typical ORM output)
CREATE TABLE public.naive_entries (
  is_billable boolean, entry_id bigint, status entry_status, task_id bigint,
  hours numeric(5,2), member_id bigint, work_date date, invoice_id bigint,
  notes text, created_at timestamptz);
CREATE TABLE public.aligned_entries (LIKE agency.time_entries);
INSERT INTO public.naive_entries
  SELECT is_billable, entry_id, status, task_id, hours, member_id, work_date,
         1, notes, created_at FROM agency.time_entries;
INSERT INTO public.aligned_entries
  SELECT entry_id, task_id, member_id, 1, created_at, work_date, status,
         is_billable, hours, notes FROM agency.time_entries;
VACUUM ANALYZE public.naive_entries, public.aligned_entries;
SELECT 'naive'   AS layout, round(avg(pg_column_size(n.*)),1) AS avg_row_bytes,
       pg_size_pretty(pg_relation_size('public.naive_entries')) AS heap
FROM public.naive_entries n
UNION ALL
SELECT 'aligned', round(avg(pg_column_size(a.*)),1),
       pg_size_pretty(pg_relation_size('public.aligned_entries'))
FROM public.aligned_entries a;
SELECT pg_relation_size('public.naive_entries') - pg_relation_size('public.aligned_entries') AS bytes_saved,
       round(100.0*(1 - pg_relation_size('public.aligned_entries')::numeric
                     / pg_relation_size('public.naive_entries')),1) AS pct_saved;
DROP TABLE public.naive_entries, public.aligned_entries;
