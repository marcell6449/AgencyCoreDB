# AgencyCoreDB

**A production-minded PostgreSQL core for agencies and B2B SaaS: accurate billing, fast reports, and month-end invoicing that is safe to run from many workers at once. Pure SQL, no extensions.**

![PostgreSQL](https://img.shields.io/badge/PostgreSQL-17%2B%20(tested%20on%2019)-336791?logo=postgresql&logoColor=white)
![Pure SQL](https://img.shields.io/badge/pure-SQL%20%2F%20PLpgSQL-lightgrey)

## What this demonstrates

**Business outcomes**

- **No double billing.** Run month-end invoicing from several workers in parallel. Each client is invoiced exactly once.
- **Frozen books.** Once a billing period is closing or closed, the database itself rejects new or changed time entries. No application bug can rewrite history.
- **Money you can trust.** All amounts are integer cents with CHECK constraints. No float rounding drift, and no billing below cost.
- **Reports that stay fast as data grows.** Time tracking is partitioned by month, and each heavy report has an index designed for it.
- **Lower storage and cache cost.** Column order is tuned to avoid padding waste on the largest table.

**Technique**

- Declarative RANGE partitioning (monthly) with a DEFAULT partition
- Column alignment ("column tetris") with a measured side-by-side demo
- Partial, covering (`INCLUDE`) and BRIN indexes compared with B-Tree
- Guard trigger plus `FOR SHARE` / `FOR NO KEY UPDATE` lock interplay
- `FOR UPDATE SKIP LOCKED` work queue, MVCC (`xmin` / `xmax`), re-check under lock, UNIQUE backstop
- Deterministic, set-based seed data via `generate_series`

## Architecture

Schema `agency`, third normal form. `time_entries` is the large, partitioned fact table.

```mermaid
erDiagram
    clients ||--o{ projects : owns
    clients ||--o{ invoices : "billed via"
    projects ||--o{ tasks : contains
    tasks ||--o{ time_entries : "logged on"
    team_members ||--o{ time_entries : logs
    invoices ||--o{ time_entries : "stamps invoice_id"
    billing_periods ||--o{ invoices : "period_start"

    clients {
        int client_id PK
        text legal_name UK
    }
    team_members {
        int member_id PK
        int bill_rate_cents
        int cost_rate_cents
    }
    projects {
        int project_id PK
        bigint budget_cents
    }
    tasks {
        int task_id PK
        int estimated_minutes
    }
    billing_periods {
        date period_start PK
        smallint status
    }
    invoices {
        bigint invoice_id PK
        bigint total_cents
        date period_start
    }
    time_entries {
        bigint entry_id PK
        date work_date PK
        smallint minutes
        bigint invoice_id
    }
```

Notes: `billing_periods.status` is 0 open, 1 closing, 2 closed. `time_entries` is guarded by period through a trigger (by month of `work_date`), not a foreign key. `invoices` is unique per `(client_id, period_start)`.

Seed volume: **500 clients, 150 team members, 2,500 projects, 25,000 tasks, 520,000 time entries**, all generated with `generate_series` and a fixed `setseed`, so every run is identical.

## Storage advantages

- **Column alignment.** Columns are declared widest to narrowest (`bigint`/`timestamptz`, then `integer`/`date`, `smallint`, `boolean`, `text` last). PostgreSQL pads each column to its type alignment, so a careless order wastes bytes on every row. `02_seed_volume.sql` builds a misaligned and an aligned copy of the same data and prints the heap size difference.
- **Integer cents.** `bigint` / `integer` are fixed-width, exact and fast. `numeric` is variable-length and slower. CHECK constraints bound every amount, and `total = subtotal + tax` is enforced.
- **Monthly partitioning.** Reports prune to the months they touch. Retention is a cheap `DETACH` / `DROP` of one month. Indexes and VACUUM work are per partition.
- **BRIN vs B-Tree.** `work_date` correlates with physical row order in append-only time tracking, which is the ideal BRIN case. `03_tuning_indexes.sql` builds both, compares sizes and plans, then keeps BRIN.
- **Targeted indexes.** A partial index (`WHERE is_billable`) for profitability reports, and a covering index (`INCLUDE (minutes, is_billable)`) for utilization reports that can use an index-only scan.

## Concurrency-safe billing

`CALL agency.bill_month('2026-09-01')` can be started from any number of sessions at once.

1. **Freeze.** The period moves from open to closing. The guard trigger takes `FOR SHARE` on the period row, so in-flight inserts finish first and later writes are rejected.
2. **Drain a queue.** Each worker picks the next un-invoiced client with `FOR UPDATE ... SKIP LOCKED`. A row lock is recorded in the tuple's `xmax`, so other workers skip that client instead of waiting. Each client is one transaction, committed before the next.
3. **Re-check under lock.** After acquiring the lock, the worker checks again with a fresh snapshot (READ COMMITTED subtlety). `UNIQUE (client_id, period_start)` is the final backstop.
4. **Exact totals.** Entries are stamped and summed in one `UPDATE ... RETURNING`, so the invoice total matches exactly what was marked as billed.
5. **Close.** The last worker to finish marks the period closed, only if nothing billable is left.

The script ends with checks: no duplicate invoices, no unbilled entries left, a rejected write into the closed month, and an `xmin` / `xmax` view of the touched rows.

## Quick start

**Requirements:** PostgreSQL 17 or newer (tested on 19), `psql`, and a scratch database. The scripts run `DROP SCHEMA agency CASCADE`, so never point them at a database with data you care about.

```bash
createdb agencycore_demo

for f in 01_schema_partitioned 02_seed_volume 03_tuning_indexes 04_concurrency_billing; do
  psql -d agencycore_demo -X -v ON_ERROR_STOP=1 -f sql/$f.sql || break
done
```

To test concurrency, run the `CALL agency.bill_month(...)` line from two or more `psql` sessions at the same time, then run the verification queries at the end of `04_concurrency_billing.sql`.

## Repository layout

| Path | Purpose |
|---|---|
| `sql/01_schema_partitioned.sql` | Schema, constraints, monthly partitions, period guard trigger |
| `sql/02_seed_volume.sql` | Deterministic volume seed and column-alignment proof |
| `sql/03_tuning_indexes.sql` | Partial, covering and BRIN indexes with `EXPLAIN (ANALYZE, BUFFERS)` |
| `sql/04_concurrency_billing.sql` | `bill_month` procedure and verification queries |
| `benchmark/RESULTS.md` | Measured results on PostgreSQL 19 (full tables) |

## Benchmark results

Measured on PostgreSQL 19.0 / Windows 11, 520,000 time entries, warm cache, median of 3 runs. Full detail: [`benchmark/RESULTS.md`](benchmark/RESULTS.md).

| Query | Before indexes | After indexes | Speedup | Plan change |
|---|---|---|---|---|
| Q1 Project profitability | 0.86 ms | 0.70 ms | 1.2x | Index Scan → Index Only Scan (partial index) |
| Q2 Member utilization | 2.41 ms | 0.83 ms | 2.9x | Seq Scan → Index Only Scan, 0 heap fetches (covering index) |
| Q3 Budget burn deviation | 8.16 ms | 5.06 ms | 1.6x | Seq Scan → BRIN Bitmap Heap Scan |

| Storage / correctness | Result |
|---|---|
| Column alignment (same 520k rows) | 50 MB → 42 MB heap, **16.5% smaller** |
| BRIN vs B-Tree on `work_date` | 600 kB vs 3,984 kB (**6.6x smaller**) |
| `time_entries` total (all partitions) | 68 MB (38 MB heap + 29 MB indexes) |
| Seed of 520k time entries | 14.9 s |
| Month close `bill_month` (18,731 entries, 500 invoices) | 1.65 s, single worker |
| Concurrent close with 2 and 3 workers | 0 duplicate invoices, 0 unbilled entries, totals reconcile to the cent |

The baseline already benefits from partition pruning and foreign-key indexes, so gains on this small, fully cached dataset are modest; they grow with volume and cold cache.

## Work with me

I design and tune PostgreSQL schemas for agencies and SaaS products: data modeling, slow-query tuning, partitioning, and safe billing or job-queue logic. If your reports are slow or your invoicing must stay correct under load, send me a message on the platform where you found this project.
