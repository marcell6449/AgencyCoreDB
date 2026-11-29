#!/usr/bin/env bash
# Reproduces every benchmark in benchmarks/. Usage: PGPASSWORD=... ./run_benchmarks.sh
set -euo pipefail
PSQL="${PSQL:-psql}"; DB="${DB:-agencycore}"
export PGOPTIONS='-c lc_messages=C' LC_ALL=C LANG=C
run() { "$PSQL" -U "${PGUSER:-postgres}" -h "${PGHOST:-localhost}" -d "$DB" -v ON_ERROR_STOP=1 "$@"; }
mkdir -p benchmarks
run -q -c "DROP INDEX IF EXISTS agency.te_billable_date_cov_idx, agency.te_task_date_cov_idx, agency.te_member_idx, agency.te_work_date_btree, agency.te_work_date_brin"
run -f sql/03_tuning_queries.sql > /dev/null                      # warm-up (cache)
run -f sql/03_tuning_queries.sql > benchmarks/03_before.txt
run -f sql/03b_tuning_indexes.sql > benchmarks/03_index_sizes.txt
run -f sql/03_tuning_queries.sql > /dev/null
run -f sql/03_tuning_queries.sql > benchmarks/03_after.txt
# Q4 isolated: BRIN only (B-Tree hidden inside a rolled-back transaction)
run > benchmarks/03_q4_brin_only.txt <<'SQL'
SET search_path = agency, public; SET max_parallel_workers_per_gather = 0;
BEGIN; DROP INDEX te_work_date_btree;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) SELECT count(*), sum(hours) FROM time_entries
  WHERE work_date BETWEEN current_date - 60 AND current_date - 54;
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF) SELECT count(*), sum(hours) FROM time_entries
  WHERE work_date BETWEEN current_date - 60 AND current_date - 54;
ROLLBACK;
SQL
run -f sql/03c_tuning_rollup.sql > benchmarks/03_rollup_size.txt
run -f sql/03d_rollup_queries.sql > /dev/null
run -f sql/03d_rollup_queries.sql > benchmarks/03_after_rollup.txt
echo "done"
