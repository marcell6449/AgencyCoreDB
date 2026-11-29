#!/usr/bin/env bash
# Two admins press "Bill" on the same client/month at (almost) the same instant.
set -uo pipefail
PSQL="${PSQL:-psql}"; DB="${DB:-agencycore}"; export PGOPTIONS='-c lc_messages=C' LC_ALL=C LANG=C
q() { "$PSQL" -U "${PGUSER:-postgres}" -h "${PGHOST:-localhost}" -d "$DB" -X "$@"; }
C=42; M="date_trunc('month', current_date - interval '1 month')::date"
q -q -c "UPDATE agency.time_entries SET status='approved', invoice_id=NULL WHERE status='billed';" -c "DELETE FROM agency.invoices;" >/dev/null
q -q -c "VACUUM agency.time_entries;" >/dev/null
P="time_entries_$(q -Atc "SELECT to_char(current_date - interval '1 month','YYYY_MM')")"

echo "=== MVCC BEFORE billing: tuple versions of 3 entries for client $C ==="
q -c "SET search_path=agency; SELECT te.ctid, te.xmin, te.xmax, te.entry_id, te.status, te.invoice_id
      FROM time_entries te JOIN tasks t USING (task_id) JOIN projects p USING (project_id)
      WHERE p.client_id=$C AND te.work_date >= $M AND te.work_date < $M + interval '1 month'
        AND te.is_billable AND p.is_billable ORDER BY te.entry_id LIMIT 3;"
q -Atc "SELECT 'dead tuples in $P before: ' || n_dead_tup FROM pg_stat_user_tables WHERE relname='$P'"

echo; echo "=== RACE: admin A and admin B call bill_client_month($C) concurrently ==="
q -c "\timing on" -c "SET search_path=agency; BEGIN; SELECT clock_timestamp()::time AS a_start, bill_client_month($C, $M) AS a_invoice; SELECT pg_sleep(2); COMMIT; SELECT clock_timestamp()::time AS a_commit;" > ${TMPDIR:-/tmp}/adminA.txt 2>&1 &
sleep 0.5
q -c "\timing on" -c "SET search_path=agency; SELECT clock_timestamp()::time AS b_start; SELECT bill_client_month($C, $M) AS b_invoice; SELECT clock_timestamp()::time AS b_end;" > ${TMPDIR:-/tmp}/adminB.txt 2>&1
wait
echo "--- admin A ---"; cat ${TMPDIR:-/tmp}/adminA.txt; echo "--- admin B ---"; cat ${TMPDIR:-/tmp}/adminB.txt

echo; echo "=== Result: exactly one invoice ==="
q -c "SET search_path=agency; SELECT invoice_id, client_id, period_start, total_hours, total_amount FROM invoices WHERE client_id=$C;"
q -c "SET search_path=agency; SELECT count(*) AS billed_entries, count(DISTINCT invoice_id) AS invoices FROM time_entries WHERE status='billed';"

echo; echo "=== MVCC AFTER: same entries have a NEW ctid and xmin (new tuple version) ==="
q -c "SET search_path=agency; SELECT te.ctid, te.xmin, te.xmax, te.entry_id, te.status, te.invoice_id
      FROM time_entries te JOIN tasks t USING (task_id) JOIN projects p USING (project_id)
      WHERE p.client_id=$C AND te.work_date >= $M AND te.work_date < $M + interval '1 month'
        AND te.is_billable AND p.is_billable ORDER BY te.entry_id LIMIT 3;"
q -Atc "SELECT pg_sleep(1); SELECT pg_stat_force_next_flush();" >/dev/null 2>&1
q -Atc "SELECT 'dead tuples in $P after billing: ' || n_dead_tup FROM pg_stat_user_tables WHERE relname='$P'"
q -q -c "VACUUM (VERBOSE) agency.$P;" 2>&1 | grep -iE "removed|dead" | head -3
q -Atc "SELECT 'dead tuples in $P after VACUUM: ' || n_dead_tup FROM pg_stat_user_tables WHERE relname='$P'"

echo; echo "=== OPTIMISTIC alternative: REPEATABLE READ, no explicit locks ==="
q -c "SET search_path=agency; BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM time_entries WHERE entry_id=1; SELECT pg_sleep(2); UPDATE time_entries SET hours = hours WHERE entry_id=1; COMMIT;" > ${TMPDIR:-/tmp}/rrA.txt 2>&1 &
sleep 0.5
q -c "SET search_path=agency; BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM time_entries WHERE entry_id=1; UPDATE time_entries SET hours = hours WHERE entry_id=1; SELECT pg_sleep(3); COMMIT;" > ${TMPDIR:-/tmp}/rrB.txt 2>&1 &
wait
echo "--- tx A (updates 2nd) ---"; grep -E "ERROR|COMMIT|ROLLBACK|UPDATE" ${TMPDIR:-/tmp}/rrA.txt; echo "--- tx B (updates 1st) ---"; grep -E "ERROR|COMMIT|ROLLBACK|UPDATE" ${TMPDIR:-/tmp}/rrB.txt

echo; echo "=== SKIP LOCKED batch: 4 parallel workers bill every client for the month ==="
q -q -c "UPDATE agency.time_entries SET status='approved', invoice_id=NULL WHERE status='billed';" -c "DELETE FROM agency.invoices;" -c "VACUUM agency.time_entries;" >/dev/null
START=$(date +%s%N)
for w in 1 2 3 4; do q -Atc "CALL agency.bill_month_worker($M)" > ${TMPDIR:-/tmp}/worker$w.txt 2>&1 & done
wait
END=$(date +%s%N)
for w in 1 2 3 4; do echo "worker $w billed: $(cat ${TMPDIR:-/tmp}/worker$w.txt)"; done
echo "wall time: $(( (END - START) / 1000000 )) ms"
q -c "SELECT status, count(*) AS invoices, sum(total_amount) AS total FROM agency.invoices GROUP BY status;"
q -c "SELECT count(*) AS clients_with_2_invoices FROM (SELECT client_id FROM agency.invoices GROUP BY client_id, period_start HAVING count(*) > 1) x;"
