# AgencyCoreDB — High-Performance PostgreSQL Backend for Agencies

**Billable-hours tracking, project profitability and race-condition-free invoicing, tuned to the storage layer.**

1.5 million time entries · monthly declarative partitioning · covering/partial/BRIN indexes · MVCC-aware billing · every number below was **measured** with `EXPLAIN (ANALYZE, BUFFERS)` and can be reproduced with one script.

| Result | Before | After | Gain |
|---|---:|---:|---:|
| Profitability dashboard (Q1) | 633 ms | **8.4 ms** | **75× faster** |
| Client utilization report (Q2) | 154 ms | **3.3 ms** | **47× faster** |
| Budget-overrun alerts (Q3) | 882 ms | **12.3 ms** | **72× faster** |
| Heap size from column ordering alone | 167 MB | **143 MB** | **−14.1 %** |
| Date index size (B-Tree vs BRIN) | 10.3 MB | **0.36 MB** | **29× smaller** |
| Duplicate invoices under concurrent billing | possible | **0** | guaranteed by 3 layers |

---

## Who this is for

Agencies, consultancies and SaaS teams whose PostgreSQL database was fast with 10k rows and now drags at millions: slow dashboards, a database server that keeps getting bigger, invoices billed twice. This repository is a complete, working case study of how I diagnose and fix that.

## Architecture

```mermaid
erDiagram
    clients ||--o{ projects : owns
    clients ||--o{ invoices : receives
    projects ||--o{ tasks : contains
    tasks ||--o{ time_entries : logs
    team_members ||--o{ time_entries : works
    invoices |o--o{ time_entries : bills

    clients { bigint client_id PK
              timestamptz created_at
              boolean is_active
              varchar name
              varchar billing_email }
    team_members { bigint member_id PK
              numeric hourly_rate "charged to client"
              numeric hourly_cost "paid by agency" }
    projects { bigint project_id PK
              bigint client_id FK
              date start_date
              boolean is_billable
              numeric budget "CHECK > 0 if billable" }
    tasks { bigint task_id PK
              bigint project_id FK
              boolean is_billable }
    invoices { bigint invoice_id PK
              bigint client_id FK
              date period_start "UNIQUE with client_id"
              numeric total_amount }
    time_entries { bigint entry_id PK
              date work_date PK "partition key"
              bigint task_id FK
              bigint member_id FK
              bigint invoice_id FK
              entry_status status
              boolean is_billable
              numeric hours "0 < h <= 24, 0.25 steps" }
```

* **3NF**: a time entry references its task only; the project and client are derived, never duplicated.
* **Money is `NUMERIC`**, never `float`. `CHECK` constraints reject negative hours, zero-budget billable projects and "billed" entries without an invoice.
* **`time_entries` is partitioned by month** (`PARTITION BY RANGE (work_date)`): 12 past months, 1 ahead, plus a `DEFAULT` partition. Quarter reports read 3 partitions, not 15 (`Subplans Removed: 9` in the plans), and data retention becomes an instant `DETACH PARTITION` instead of a multi-million-row `DELETE` that bloats the table.

## 1 · Physical design: column alignment

PostgreSQL pads every fixed-width column to its alignment boundary (8 bytes for `bigint`/`timestamptz`, 4 for `date`/`enum`). Interleaving 1-, 4- and 8-byte columns, as most ORMs do, wastes bytes in every single row. Columns are ordered `8B → 4B → 1B → variable-length` (`NUMERIC` is variable-length, so it goes at the end with `text`).

Same 1.5M rows, same columns, only the order changed ([`sql/01b_alignment_proof.sql`](sql/01b_alignment_proof.sql)):

| Layout | Avg row | Heap size |
|---|---:|---:|
| Naive (ORM-style order) | 111.2 B | 167 MB |
| **Aligned** | **94.0 B** | **143 MB** |
| Saved | **17.2 B/row** | **24.6 MB (14.1 %)** |

That is 14 % less RAM for the same rows in cache, 14 % less I/O and 14 % smaller backups, at no cost.

## 2 · Stress data

[`sql/02_seed_1m_rows.sql`](sql/02_seed_1m_rows.sql) uses pure SQL (`generate_series` + `LATERAL`, no external tools), is deterministic (`setseed`), and loads in ~30 s:

| Entity | Rows |
|---|---:|
| clients | 500 |
| team_members | 150 |
| projects | 2,500 |
| tasks | 25,000 |
| **time_entries** | **1,500,000** across 13 monthly partitions |

Footprint: 135 MB of heap plus 45 MB of PK indexes, 181 MB in total. The average tuple is 88.4 bytes including the 24-byte header (see [`benchmarks/02_disk_footprint.txt`](benchmarks/02_disk_footprint.txt)).

## 3 · Query tuning: before vs after

Conditions: PostgreSQL 19, **single core** (`max_parallel_workers_per_gather = 0`), default `work_mem = 4MB`, warm cache, JIT off. Raw plans are in [`benchmarks/`](benchmarks).

| Query | Baseline (PK only) | + Indexes | + Rollup / work_mem | Buffers before → after |
|---|---:|---:|---:|---:|
| **Q1** Project profitability, last closed quarter | 633.1 ms | 362.9 ms | **8.4 ms** | 4,627 → **92** |
| **Q2** Member utilization for one client, 6 months | 154.1 ms | **3.3 ms** | — | 8,695 → **988** |
| **Q3** Real-time budget-overrun detection | 881.7 ms *(spills 3.5 MB to disk)* | 909.0 ms | **12.3 ms** | 17,553 → **299** |
| **Q4** One-week date range | 23.1 ms | 6.4 ms (B-Tree) / 7.5 ms (BRIN) | — | 2,890 → 362 |

### What the plans showed, and what fixed each query

**Q2: composite + covering index → Index Only Scan.**
The baseline ran a `Seq Scan` over 6 partitions (≈745k rows) to keep about 1,500. The fix is `(task_id, work_date) INCLUDE (member_id, hours, is_billable)`: a nested loop probes about 50 tasks and gets everything from the index leaf pages, with `Heap Fetches: 0`. The result is 47× faster.

**Q1 / Q3: the indexes were not the answer, and the plan proved it.**
After indexing, Q1 got an `Index Only Scan` on the partial covering index `(work_date) INCLUDE (task_id, member_id, hours) WHERE is_billable`, but only dropped from 633 to 363 ms. Q3 did not improve at all. `EXPLAIN ANALYZE` showed why: reading the rows took only about 73 ms of Q1's 363 ms. The rest went to hash joins and the `HashAggregate` doing `NUMERIC` math over 285k–1.1M rows. That is CPU-bound, not I/O-bound.

* Raising `work_mem` to 32 MB **for a `reporting` role only** removed the disk spill (`Batches: 5, Disk Usage: 3488kB` → `Batches: 1`) but changed nothing in latency. The spill was a symptom, not the cause. `work_mem` is never raised globally, because it applies per sort/hash node per connection, so a global increase risks running out of memory.
* **The real fix is a monthly rollup** (`mv_project_monthly_burn`, 31,749 rows, 5 MB) that turns 1.1M rows into about 30k. Closed months are immutable after billing, so the rollup is refreshed with `REFRESH MATERIALIZED VIEW CONCURRENTLY` (enabled by its unique index), which never blocks readers. Q1 goes from 633 to **8.4 ms** and Q3 from 882 to **12.3 ms**.

**Q4: BRIN vs B-Tree.** Rows arrive in date order, so `work_date` has a physical correlation of 1.0:

| Index on `work_date` | Size (13 partitions) | Q4 latency |
|---|---:|---:|
| B-Tree | 10.3 MB | 6.4 ms |
| **BRIN** (`pages_per_range = 32`) | **0.36 MB** | 7.5 ms |

BRIN gives near-identical latency at **1/29th of the size**. For an append-only fact table it is the right default for date filters, and it frees RAM for the indexes that actually need it.

Full index inventory ([`benchmarks/03_index_sizes.txt`](benchmarks/03_index_sizes.txt)): task covering index 71 MB, billable partial covering index 54 MB, member FK index 11 MB.

## 4 · Concurrency: no invoice is ever billed twice

[`sql/04_concurrency_billing.sql`](sql/04_concurrency_billing.sql) provides `bill_client_month(client_id, month)`, which marks a client's approved hours as `billed` and creates the invoice atomically. It has three layers of defence:

1. **Pessimistic lock**: `SELECT … FOR UPDATE` on the client row serializes billing per client. Other clients are unaffected.
2. **Row locks** on the exact time entries being invoiced, so nobody can edit them mid-invoice.
3. **`UNIQUE (client_id, period_start)`** on invoices, so even code that bypasses the function cannot double-bill.

### Measured race ([`benchmarks/04_concurrency_demo.txt`](benchmarks/04_concurrency_demo.txt))

Two admins click **Bill** on the same client 0.5 s apart:

```
admin A  11:22:27.429  bill_client_month(42) → invoice 2   (holds lock, commits 11:22:29.604)
admin B  11:22:27.943  bill_client_month(42) … waits 1.66 s on the row lock …
         ERROR: client 42 already billed for 2026-10
Result:  1 invoice · 179 entries billed · 0 duplicates
```

### MVCC under the hood

`UPDATE` never overwrites a row in place. It writes a **new tuple version** (new `ctid`, `xmin` = the billing transaction) and stamps the old version's `xmax`:

```
before:  ctid (17,44)    xmin 770   status approved
after:   ctid (1470,52)  xmin 903   status billed   invoice 1
dead tuples in partition 2026_10: 0 → 176 → VACUUM → 0
```

Only the October partition accumulates dead tuples, and `VACUUM` cleans 1 partition instead of a 1.5M-row table. That is another benefit of partitioning.

### Optimistic alternative: REPEATABLE READ

Without explicit locks, two `REPEATABLE READ` transactions that update the same entry leave the second one with
`ERROR: could not serialize access due to concurrent update`, and the application retries it. This is a good fit for low-contention edits. Billing uses pessimistic locks because a retry storm at month-end is worse than a short wait.

### Month-end batch at scale: `FOR UPDATE SKIP LOCKED`

`CALL bill_month_worker(month)` started from 4 connections at once: each worker takes the next client nobody else holds, without ever waiting.

```
worker 1: 121 clients · worker 2: 118 · worker 3: 121 · worker 4: 119
479 invoices issued · clients with 2 invoices: 0
```

## How this design cuts server costs

Derived from the measurements above, not marketing estimates:

* **Throughput per core**: the profitability dashboard went from about 1.6 to about 120 executions per second per core (75×). The same dashboard traffic needs about 1/75th of the CPU time.
* **Smaller RAM bill**: 14 % less heap from alignment, plus a 0.36 MB BRIN instead of a 10 MB B-Tree, keeps the hot working set in `shared_buffers` on a smaller instance.
* **Fewer page reads**: Q2 touches 988 buffers instead of 8,695, and Q1 touches 92 instead of 4,627. On cloud storage billed per IOPS (Aurora, Azure, provisioned EBS) that is a direct cost reduction.
* **Zero-cost retention**: dropping a year of history means `DETACH PARTITION` (milliseconds, no bloat, no `VACUUM FULL` downtime).
* **No revenue leakage**: double billing and lost billable hours are prevented by the database itself, not by hoping the frontend disables a button.

## Run it yourself

```bash
createdb agencycore
psql -d agencycore -f sql/01_schema_partitioned.sql
psql -d agencycore -f sql/02_seed_1m_rows.sql         # ~30 s, prints disk metrics
psql -d agencycore -f sql/01b_alignment_proof.sql     # padding savings
psql -d agencycore -f sql/04_concurrency_billing.sql
./run_benchmarks.sh          # before/after plans -> benchmarks/
./run_concurrency_demo.sh    # race, MVCC, SKIP LOCKED demo
```

| File | Purpose |
|---|---|
| `sql/01_schema_partitioned.sql` | Aligned 3NF schema, constraints, monthly partitions |
| `sql/01b_alignment_proof.sql` | Measures padding savings |
| `sql/02_seed_1m_rows.sql` | 1.5M-row deterministic stress data plus catalog size queries |
| `sql/03_tuning_queries.sql` | Q1–Q4 under `EXPLAIN (ANALYZE, BUFFERS)` |
| `sql/03b_tuning_indexes.sql` | Partial, covering, composite, B-Tree and BRIN indexes |
| `sql/03c_tuning_rollup.sql` / `03d_rollup_queries.sql` | Reporting role, `work_mem`, materialized rollup |
| `sql/04_concurrency_billing.sql` | Race-free billing function and SKIP LOCKED batch worker |

## Work with me

I take on PostgreSQL performance audits, schema design, query tuning and concurrency fixes. You get the same deliverable as this repo: measured before/after plans, the SQL changes, and a written explanation of what changed and why.
