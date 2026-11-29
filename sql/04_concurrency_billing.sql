-- =============================================================================
-- AgencyCoreDB :: 04_concurrency_billing.sql
-- Month-end close & invoicing that is safe to run from N workers at once.
--
--   CALL agency.bill_month('2026-09-01');            -- one worker
--   (run the same CALL from several sessions to parallelize; no double billing)
--
-- ---------------------------------------------------------------------------
-- MVCC primer (why this works)
-- ---------------------------------------------------------------------------
-- Every heap tuple carries two transaction ids in its header:
--   xmin : the transaction that INSERTed this row version.
--   xmax : the transaction that DELETEd/UPDATEd it, OR that merely LOCKED it
--          (SELECT ... FOR UPDATE writes the locker's xid into xmax with
--          "lock-only" infomask bits; it creates no new version).
-- An UPDATE never overwrites in place: it stamps xmax on the old version and
-- writes a new version whose xmin is the updater. Readers decide visibility by
-- comparing xmin/xmax with their snapshot, so readers never block writers and
-- writers never block readers.
--
-- Row locks are therefore visible to other writers through xmax:
--   FOR UPDATE               -> wait until the xmax transaction ends.
--   FOR UPDATE NOWAIT        -> error immediately.
--   FOR UPDATE SKIP LOCKED   -> silently skip that row and take the next one.
-- SKIP LOCKED turns the clients table into a work queue: each worker grabs a
-- different client, bills it, COMMITs (releasing the lock) and loops.
--
-- READ COMMITTED subtlety: a worker's queue SELECT uses a snapshot taken when
-- the statement starts. Worker B may see client 7 as "not yet invoiced", find
-- its row unlocked because worker A *just* committed, and lock it. So after
-- acquiring the lock we RE-CHECK with a fresh statement (new snapshot), and the
-- UNIQUE (client_id, period_start) constraint is the final backstop.
--
-- Closing protocol:
--   1. period 0=open -> 1=closing  (time-entry trigger now rejects writes; it
--      takes FOR SHARE on the period row, so in-flight inserts finish first).
--   2. workers drain the client queue with SKIP LOCKED, one COMMIT per client.
--   3. each worker, after its own last COMMIT, tries 1 -> 2=closed only if no
--      unbilled billable entry remains. The last worker to finish closes it.
-- =============================================================================

SET search_path = agency, public;
SET client_min_messages = notice;

CREATE OR REPLACE PROCEDURE bill_month(
    p_period    date,
    p_tax_rate  numeric DEFAULT 0.13,
    INOUT p_invoices_created integer DEFAULT 0
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_end        date := (p_period + interval '1 month')::date;
    v_status     smallint;
    v_client_id  integer;
    v_invoice_id bigint;
    v_subtotal   bigint;
    v_tax        bigint;
BEGIN
    IF p_period IS DISTINCT FROM date_trunc('month', p_period)::date THEN
        RAISE EXCEPTION 'p_period must be the first day of a month, got %', p_period;
    END IF;
    IF p_tax_rate < 0 OR p_tax_rate > 1 THEN
        RAISE EXCEPTION 'invalid tax rate %', p_tax_rate;
    END IF;

    -- Step 1: freeze the period (idempotent; concurrent callers just see status 1).
    UPDATE agency.billing_periods SET status = 1
     WHERE period_start = p_period AND status = 0;

    SELECT status INTO v_status FROM agency.billing_periods WHERE period_start = p_period;
    IF v_status IS NULL THEN
        RAISE EXCEPTION 'unknown billing period %', p_period;
    ELSIF v_status = 2 THEN
        RAISE NOTICE 'period % already closed', p_period;
        RETURN;
    END IF;
    COMMIT;

    -- Step 2: drain the per-client queue.
    LOOP
        SELECT c.client_id INTO v_client_id
          FROM agency.clients c
         WHERE NOT EXISTS (SELECT 1 FROM agency.invoices i
                            WHERE i.client_id = c.client_id AND i.period_start = p_period)
           AND EXISTS (SELECT 1
                         FROM agency.projects p
                         JOIN agency.tasks t         ON t.project_id = p.project_id
                         JOIN agency.time_entries te ON te.task_id = t.task_id
                        WHERE p.client_id = c.client_id
                          AND te.is_billable AND te.invoice_id IS NULL
                          AND te.work_date >= p_period AND te.work_date < v_end)
         ORDER BY c.client_id
         LIMIT 1
           FOR UPDATE OF c SKIP LOCKED;          -- other workers' clients are skipped, not waited on

        EXIT WHEN NOT FOUND;

        -- Re-check under the lock with a fresh snapshot (see header).
        IF EXISTS (SELECT 1 FROM agency.invoices
                    WHERE client_id = v_client_id AND period_start = p_period) THEN
            COMMIT;
            CONTINUE;
        END IF;

        INSERT INTO agency.invoices (client_id, period_start)
        VALUES (v_client_id, p_period)
        RETURNING invoice_id INTO v_invoice_id;

        -- Stamp the entries and total exactly what was stamped (no gap between
        -- "what we summed" and "what we marked as billed").
        WITH stamped AS (
            UPDATE agency.time_entries te
               SET invoice_id = v_invoice_id
              FROM agency.tasks t
              JOIN agency.projects p ON p.project_id = t.project_id
             WHERE te.task_id = t.task_id
               AND p.client_id = v_client_id
               AND te.is_billable AND te.invoice_id IS NULL
               AND te.work_date >= p_period AND te.work_date < v_end
            RETURNING te.minutes, te.bill_rate_cents
        )
        SELECT coalesce(sum(round(minutes::numeric * bill_rate_cents / 60)), 0)::bigint
          INTO v_subtotal
          FROM stamped;

        v_tax := round(v_subtotal * p_tax_rate)::bigint;

        UPDATE agency.invoices
           SET subtotal_cents = v_subtotal,
               tax_cents      = v_tax,
               total_cents    = v_subtotal + v_tax
         WHERE invoice_id = v_invoice_id;

        COMMIT;                                   -- releases the client row lock
        p_invoices_created := p_invoices_created + 1;
    END LOOP;

    -- Step 3: close if nothing billable is left (the last worker wins).
    UPDATE agency.billing_periods
       SET status = 2, closed_at = now()
     WHERE period_start = p_period AND status = 1
       AND NOT EXISTS (SELECT 1 FROM agency.time_entries te
                        WHERE te.is_billable AND te.invoice_id IS NULL
                          AND te.work_date >= p_period AND te.work_date < v_end);
    COMMIT;
END;
$$;

-- -----------------------------------------------------------------------------
-- Demo / verification (single worker). For a concurrency test, run this CALL
-- from 2+ psql sessions simultaneously, then run the checks below.
-- -----------------------------------------------------------------------------
CALL bill_month('2026-09-01');

-- 1) Period is closed.
SELECT period_start, status, closed_at IS NOT NULL AS closed FROM billing_periods
WHERE period_start = '2026-09-01';

-- 2) No client billed twice, no billable entry left behind, totals reconcile.
SELECT (SELECT count(*) FROM invoices WHERE period_start = '2026-09-01')             AS invoices,
       (SELECT count(*) - count(DISTINCT client_id) FROM invoices
         WHERE period_start = '2026-09-01')                                          AS duplicate_invoices,
       (SELECT count(*) FROM time_entries
         WHERE is_billable AND invoice_id IS NULL
           AND work_date >= '2026-09-01' AND work_date < '2026-10-01')               AS unbilled_left,
       (SELECT sum(total_cents) FROM invoices WHERE period_start = '2026-09-01') / 100.0 AS invoiced_usd;

-- 3) Writes into the closed month are rejected by the guard trigger.
DO $$
BEGIN
    INSERT INTO agency.time_entries (task_id, member_id, work_date, minutes, bill_rate_cents, cost_rate_cents)
    VALUES (1, 1, '2026-09-15', 60, 10000, 5000);
    RAISE EXCEPTION 'guard failed: insert into closed period succeeded';
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE 'OK: closed period rejected the write (%)', SQLERRM;
END $$;

-- 4) MVCC in the open: the stamped rows are new versions whose xmin is the
--    billing transaction; invoices were inserted then updated (new xmin too).
SELECT invoice_id, xmin, xmax, ctid, total_cents FROM invoices
WHERE period_start = '2026-09-01' ORDER BY invoice_id LIMIT 5;
