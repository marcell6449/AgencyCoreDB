-- =====================================================================
-- AgencyCoreDB · 04_concurrency_billing.sql
-- "Close & bill a client's month" without race conditions.
--
-- THREE LAYERS OF DEFENCE against double billing:
--   1. Pessimistic lock: SELECT ... FOR UPDATE on the client row serialises
--      every billing attempt for that client. Admin B waits for admin A's
--      COMMIT, then re-checks and finds the invoice already exists.
--   2. Row locks on the time entries (FOR UPDATE) so no one can edit or
--      re-approve an entry while it is being invoiced.
--   3. UNIQUE (client_id, period_start) on invoices: even buggy code that
--      skips the function cannot create a second invoice for the period.
--
-- For month-end batch runs, bill_month_worker() uses FOR UPDATE SKIP LOCKED
-- so N parallel workers split the clients between them with zero blocking.
-- =====================================================================
SET search_path = agency, public;

CREATE OR REPLACE FUNCTION bill_client_month(p_client_id bigint, p_month date)
RETURNS bigint
LANGUAGE plpgsql
SET search_path = agency, pg_temp   -- pinned: immune to caller's search_path
AS $$
DECLARE
    v_start      date := date_trunc('month', p_month)::date;
    v_end        date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
    v_invoice_id bigint;
    v_hours      numeric(12,2);
    v_amount     numeric(14,2);
    v_rows       bigint;
BEGIN
    -- Layer 1: serialise per client. Blocks a concurrent caller right here.
    PERFORM 1 FROM clients WHERE client_id = p_client_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'client % does not exist', p_client_id;
    END IF;

    -- Re-check AFTER acquiring the lock (READ COMMITTED takes a fresh
    -- snapshot per statement, so the winner's committed invoice is visible).
    IF EXISTS (SELECT 1 FROM invoices
               WHERE client_id = p_client_id AND period_start = v_start) THEN
        RAISE EXCEPTION 'client % already billed for %', p_client_id, to_char(v_start, 'YYYY-MM')
              USING ERRCODE = 'unique_violation';
    END IF;

    -- Layer 2: lock the exact rows to invoice. Partition pruning on
    -- work_date touches a single monthly partition.
    CREATE TEMP TABLE IF NOT EXISTS _to_bill (entry_id bigint, work_date date, amount numeric) ON COMMIT DROP;
    TRUNCATE _to_bill;
    INSERT INTO _to_bill
    SELECT te.entry_id, te.work_date, te.hours * m.hourly_rate
    FROM time_entries te
    JOIN tasks        t ON t.task_id    = te.task_id
    JOIN projects     p ON p.project_id = t.project_id
    JOIN team_members m ON m.member_id  = te.member_id
    WHERE p.client_id   = p_client_id
      AND p.is_billable
      AND te.is_billable
      AND te.status     = 'approved'
      AND te.invoice_id IS NULL
      AND te.work_date BETWEEN v_start AND v_end
    FOR UPDATE OF te;

    SELECT count(*), coalesce(sum(te.hours), 0), coalesce(sum(b.amount), 0)
      INTO v_rows, v_hours, v_amount
    FROM _to_bill b
    JOIN time_entries te ON te.entry_id = b.entry_id AND te.work_date = b.work_date;

    IF v_rows = 0 THEN
        RAISE EXCEPTION 'client % has no approved billable hours in %', p_client_id, to_char(v_start, 'YYYY-MM');
    END IF;

    -- Layer 3 lives in the UNIQUE constraint hit by this INSERT.
    INSERT INTO invoices (client_id, period_start, period_end, total_hours, total_amount)
    VALUES (p_client_id, v_start, v_end, v_hours, v_amount)
    RETURNING invoice_id INTO v_invoice_id;

    -- MVCC: each UPDATE writes a NEW tuple version (xmin = this xid) and
    -- stamps the old one with xmax = this xid -> old version = dead tuple
    -- once we commit, reclaimed later by (auto)VACUUM.
    UPDATE time_entries te
       SET status = 'billed', invoice_id = v_invoice_id
      FROM _to_bill b
     WHERE te.entry_id = b.entry_id AND te.work_date = b.work_date
       AND te.work_date BETWEEN v_start AND v_end;

    RETURN v_invoice_id;
END;
$$;

-- Month-end batch: run this from N connections at once. Each worker grabs
-- the next un-billed client that nobody else holds (SKIP LOCKED), bills
-- it, and moves on. No worker ever waits on another.
CREATE OR REPLACE PROCEDURE bill_month_worker(p_month date, INOUT p_billed int DEFAULT 0)
LANGUAGE plpgsql
AS $$   -- no SET clause here: it would forbid transaction control (COMMIT)
DECLARE
    v_client bigint;
BEGIN
    LOOP
        SELECT c.client_id INTO v_client
        FROM agency.clients c
        WHERE c.is_active
          AND NOT EXISTS (SELECT 1 FROM agency.invoices i
                          WHERE i.client_id = c.client_id
                            AND i.period_start = date_trunc('month', p_month)::date)
        ORDER BY c.client_id
        LIMIT 1
        FOR UPDATE SKIP LOCKED;
        EXIT WHEN NOT FOUND;

        BEGIN
            PERFORM agency.bill_client_month(v_client, p_month);
            p_billed := p_billed + 1;
        EXCEPTION WHEN raise_exception THEN
            -- nothing billable: mark nothing, but don't retry this client forever
            INSERT INTO agency.invoices (client_id, period_start, period_end, status, total_hours, total_amount)
            VALUES (v_client, date_trunc('month', p_month)::date,
                    (date_trunc('month', p_month) + interval '1 month - 1 day')::date, 'void', 0, 0);
        WHEN unique_violation THEN
            NULL;  -- another worker committed this client between our snapshot and our lock
        END;
        COMMIT;   -- release the client lock, keep transactions short
    END LOOP;
END;
$$;
