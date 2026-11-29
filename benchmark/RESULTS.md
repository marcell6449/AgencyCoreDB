# AgencyCoreDB benchmark results

All numbers were measured on a throwaway cluster, running scripts `01`..`04` in order.

## Environment

| Item | Value |
|---|---|
| PostgreSQL | `PostgreSQL 19.0 on x86_64-windows, compiled by msvc-19.44.35230, 64-bit` |
| OS | Windows 11 Pro (local, single node, default config, `initdb --no-locale`, trust auth) |
| Method | `EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)`; 1 warm-up run discarded, then 3 runs, **median** reported |

## Dataset (script 02)

| Table | Rows |
|---|---|
| clients | 500 |
| team_members | 150 |
| projects | 2,500 |
| tasks | 25,000 |
| time_entries (22 monthly partitions + default) | 520,000 (~80% billable, Jan-2025 .. Oct-2026) |

`time_entries` INSERT of 520k rows (join + generate_series): **14.9 s** (clients 5 ms, members 3 ms, projects 21 ms, tasks 175 ms). `VACUUM (ANALYZE)`: 2.2 s.

## Before vs after indexes (script 03)

"Before" = after 01+02 (only PK, FK indexes `ix_te_task`, `ix_projects_client`, `ix_tasks_project`). "After" = after script 03. Buffers are `shared hit` for the whole execution (no reads when warm).

| Query | Before (ms) | After (ms) | Speedup | Buffers before -> after | Plan before -> after |
|---|---|---|---|---|---|
| Q1 project profitability (client 42, Q3-2026) | 0.86 | 0.70 | 1.2x | 467 -> 329 | Index Scan on `time_entries_*_task_id_idx` (heap fetches) -> **Index Only Scan** on the partial `ix_te_billable_task` (Heap Fetches: 0) |
| Q2 member utilization (Sep-2026, members 1-30) | 2.41 | 0.83 | 2.9x | 220 -> 25 | Seq Scan on `time_entries_2026_09` -> **Index Only Scan** on covering `ix_te_member_cover` (Heap Fetches: 0) |
| Q3 budget burn (week 2026-08-10) | 8.16 | 5.06 | 1.6x | 451 -> 297 | Seq Scan on `time_entries_2026_08` -> Bitmap Heap Scan via BRIN (lossy) |
| Q3 inner `count(*)` for the same week | 1.53 | 0.70 | 2.2x | 226 -> 66 | Seq Scan -> BRIN Bitmap Heap Scan |

(All queries already benefit from partition pruning: only 1-3 monthly partitions are touched in every plan, before and after. The dataset is small and fully cached, so absolute gains are small; the buffer reduction is the part that scales with data size and with cold caches.) Q3 `Seq Scan on tasks` (25,000 rows) remains in the plan; the remaining time is dominated by the hash join/aggregate, not the time_entries scan.

Raw runs (ms), before: Q1 0.859/0.908/0.787, Q2 2.200/2.864/2.413, Q3 8.903/6.661/8.160, Q3count 1.532/2.224/1.323. After: Q1 0.611/0.696/0.762, Q2 0.833/0.837/0.802, Q3 5.665/5.063/4.969, Q3count 0.780/0.697/0.670.

## Storage (script 02, `pg_total_relation_size`, before script 03)

| Relation | Total | Heap | Indexes |
|---|---|---|---|
| time_entries (all partitions) | 68 MB | 38 MB | 29 MB |
| tasks | 2448 kB | 1592 kB | 816 kB |
| projects | 528 kB | 208 kB | 280 kB |
| clients | 144 kB | 40 kB | 64 kB |
| team_members | 88 kB | 16 kB | 32 kB |
| billing_periods | 24 kB | 8192 bytes | 16 kB |
| invoices | 16 kB | 0 bytes | 16 kB |

Index inventory on `time_entries` after script 03 (summed over partitions): `ix_te_billable_task` 16 MB, `ix_te_member_cover` 16 MB, `pk_time_entries` 16 MB, `ix_te_task` 13 MB, `ix_te_work_date_brin` 600 kB, `ix_te_invoice` 200 kB.

## BRIN vs B-Tree on `work_date` (script 03)

| Index | Size (all partitions) | Note |
|---|---|---|
| B-Tree `(work_date)` | 3984 kB | Index Only Scan, 0.50 ms for the one-week count |
| BRIN `(work_date)`, pages_per_range=16 | 600 kB | 6.6x smaller; Bitmap Heap Scan (lossy), 0.70 ms median for the same count |

BRIN is ~85% smaller for a ~0.2 ms slower plan on this tiny dataset; script 03 keeps BRIN.

## Column alignment (script 02, 520k identical rows)

| Layout | Heap size |
|---|---|
| Misaligned column order | 50 MB |
| Aligned (8 -> 4 -> 2 -> 1 -> varlena) | 42 MB |
| Saved | **16.5%** |

## Billing close (script 04)

| Metric | Result |
|---|---|
| Single-worker `CALL agency.bill_month('2026-09-01')` | **1,650 ms** (500 invoices, 18,731 billable entries stamped) |
| After CALL | period status 2 (closed), `duplicate_invoices = 0`, `unbilled_left = 0`, invoiced total 7,670,685.22 USD (incl. 13% tax) |
| Guard | `NOTICE: OK: closed period rejected the write` |

## Concurrency test (fresh rebuild 01-03, procedure only, then parallel `psql -c "CALL ..."`)

| Run | Workers | Invoices created per worker | Result |
|---|---|---|---|
| A | 3 | 167 / 175 / 158 (total 500) | pass |
| B | 2 | 252 / 248 (total 500) | pass |

Checks (identical for both runs): 500 invoices, `duplicate_invoices = 0` (no client billed twice); `unbilled_left = 0` for Sep-2026 billable entries; period `status = 2` with `closed_at` set; sum of invoice subtotals = **678,821,687 cents** = sum of `round(minutes*bill_rate/60)` over all 18,731 September billable entries; 18,731 entries stamped with an invoice_id; 0 invoices whose subtotal differs from their stamped entries. No errors, no deadlocks (workers exited cleanly; the server log has no deadlock messages), and the work was split between workers by `FOR UPDATE SKIP LOCKED`.
