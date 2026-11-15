/* 06  Payroll to ledger: does what we paid match what we booked?

   The definition leaders agree to: the payroll register is what people were paid; the general ledger is the
   book of record. Every payroll journal must match the register by pay run, account and cost center.
   ref.earning_code says which account each kind of pay posts to.

   recon.v_payroll_vs_ledger         the comparison, every pay run, for browsing
   recon.usp_run_reconciliation      writes one run and its exceptions, each with an owner and a next step
   recon.v_open_exceptions           the work list: the latest run, unresolved items only
   recon.v_agreed_totals             one agreed number per pay run, with how far the ledger is from it */

IF OBJECT_ID('recon.exception_type') IS NULL
CREATE TABLE recon.exception_type (
    exception_type  VARCHAR(30)   NOT NULL CONSTRAINT PK_exception_type PRIMARY KEY,
    owner_role      NVARCHAR(60)  NOT NULL,
    next_step       NVARCHAR(300) NOT NULL,
    sort_order      TINYINT       NOT NULL
);
GO
MERGE recon.exception_type AS t
USING (VALUES
    ('PAYROLL_LEDGER_VARIANCE', N'Payroll and finance',     N'Find the journal line that differs from the payroll register and post a correcting entry. Do not adjust the report.', 1),
    ('PAYROLL_ONLY',            N'Finance',                 N'Payroll paid it and no journal line exists. Post the missing payroll journal line.', 2),
    ('LEDGER_ONLY',             N'Finance',                 N'A payroll journal line has no matching pay lines. Confirm where it came from, or reverse it.', 3),
    ('UNMAPPED_COST_CENTER',    N'Finance',                 N'Add the cost center to the finance map with its department and site. It allocates on the next run.', 4),
    ('PAID_AFTER_TERMINATION',  N'HR (HRIS owner)',         N'Confirm the termination date and the timecard with the manager, then correct whichever one is wrong in the HRIS or payroll.', 5),
    ('OVERTIME_SPIKE',          N'Department manager and HR', N'Check open positions and the schedule for this cost center. The vacancy view shows whether seats are open.', 6),
    ('IN_HRIS_NOT_PAYROLL',     N'HR and payroll',          N'Set the person up in payroll with their HRIS employee number before the next pay date.', 7),
    ('IN_PAYROLL_NOT_HRIS',     N'HR',                      N'Add the person to the HRIS, or enter their HRIS employee number in payroll, so their pay traces to a position.', 8),
    ('RATE_MISMATCH',           N'HR and payroll',          N'Confirm the approved rate in the HRIS, then update payroll (or correct the HRIS) so both pay the same rate.', 9),
    ('REJECTED_ROW',            N'System owner',            N'Fix the record in the source system. It loads on the next run.', 10))
    AS s (exception_type, owner_role, next_step, sort_order)
ON t.exception_type = s.exception_type
WHEN MATCHED THEN UPDATE SET owner_role = s.owner_role, next_step = s.next_step, sort_order = s.sort_order
WHEN NOT MATCHED THEN INSERT (exception_type, owner_role, next_step, sort_order)
                      VALUES (s.exception_type, s.owner_role, s.next_step, s.sort_order);
GO

IF OBJECT_ID('recon.recon_run') IS NULL
CREATE TABLE recon.recon_run (
    recon_run_id     INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_recon_run PRIMARY KEY,
    sync_run_id      INT           NULL CONSTRAINT FK_recon_run_sync_run REFERENCES etl.sync_run (sync_run_id),
    run_at           DATETIME2(3)  NOT NULL CONSTRAINT DF_recon_run_at DEFAULT SYSUTCDATETIME(),
    run_by           NVARCHAR(128) NOT NULL CONSTRAINT DF_recon_run_by DEFAULT SUSER_SNAME(),
    segments         INT           NULL,
    segments_matched INT           NULL,
    exceptions       INT           NULL
);
GO
IF OBJECT_ID('recon.exception_log') IS NULL
CREATE TABLE recon.exception_log (
    exception_id     BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_exception_log PRIMARY KEY,
    recon_run_id     INT            NOT NULL CONSTRAINT FK_exception_log_run REFERENCES recon.recon_run (recon_run_id),
    exception_type   VARCHAR(30)    NOT NULL CONSTRAINT FK_exception_log_type REFERENCES recon.exception_type (exception_type),
    pay_run_id       VARCHAR(20)    NULL,
    cost_center      VARCHAR(12)    NULL,
    record_key       NVARCHAR(100)  NULL,
    payroll_amount   DECIMAL(14, 2) NULL,
    ledger_amount    DECIMAL(14, 2) NULL,
    variance         DECIMAL(14, 2) NULL,
    hours            DECIMAL(12, 2) NULL,
    detail           NVARCHAR(400)  NOT NULL,
    resolved_at      DATETIME2(0)   NULL,
    resolved_by      NVARCHAR(128)  NULL,
    resolution_note  NVARCHAR(400)  NULL
);
GO

CREATE OR ALTER VIEW recon.v_payroll_vs_ledger
AS
WITH payroll AS (
    SELECT pl.pay_run_id, ec.gl_account AS account, pl.cost_center,
           amount = SUM(pl.amount), line_count = COUNT_BIG(*)
    FROM core.pay_line AS pl
    JOIN ref.earning_code AS ec ON ec.earning_code = pl.earning_code
    GROUP BY pl.pay_run_id, ec.gl_account, pl.cost_center),
ledger AS (
    SELECT pay_run_id = g.source_ref, g.account, g.cost_center,
           amount = SUM(g.amount), line_count = COUNT_BIG(*)
    FROM core.gl_line AS g
    WHERE g.source = 'PAYROLL'
      AND g.account IN (SELECT gl_account FROM ref.earning_code)
    GROUP BY g.source_ref, g.account, g.cost_center)
SELECT pay_run_id     = COALESCE(p.pay_run_id, l.pay_run_id),
       account        = COALESCE(p.account, l.account),
       cost_center    = COALESCE(p.cost_center, l.cost_center),
       payroll_amount = p.amount,
       ledger_amount  = l.amount,
       variance       = ISNULL(p.amount, 0) - ISNULL(l.amount, 0),
       status         = CASE WHEN p.amount IS NULL THEN 'LEDGER_ONLY'
                             WHEN l.amount IS NULL THEN 'PAYROLL_ONLY'
                             WHEN ABS(p.amount - l.amount) <= ref.fn_setting('variance_tolerance') THEN 'MATCHED'
                             ELSE 'VARIANCE' END
FROM payroll AS p
FULL OUTER JOIN ledger AS l
     ON l.pay_run_id = p.pay_run_id AND l.account = p.account AND l.cost_center = p.cost_center;
GO

CREATE OR ALTER PROCEDURE recon.usp_run_reconciliation
    @sync_run_id INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @recon_run_id INT,
            @ot_share DECIMAL(12, 4) = ref.fn_setting('ot_share_threshold'),
            @ot_min   DECIMAL(12, 4) = ref.fn_setting('ot_min_hours');

    BEGIN TRY
        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT recon.recon_run (sync_run_id) VALUES (@sync_run_id);
        SET @recon_run_id = CAST(SCOPE_IDENTITY() AS INT);

        /* 1. Payroll against the ledger. */
        INSERT recon.exception_log (recon_run_id, exception_type, pay_run_id, cost_center, record_key,
                                    payroll_amount, ledger_amount, variance, detail)
        SELECT @recon_run_id,
               CASE v.status WHEN 'VARIANCE' THEN 'PAYROLL_LEDGER_VARIANCE' ELSE v.status END,
               v.pay_run_id, v.cost_center, CONCAT(v.pay_run_id, N' / ', v.account, N' / ', v.cost_center),
               v.payroll_amount, v.ledger_amount, v.variance,
               CASE v.status
                   WHEN 'VARIANCE'     THEN CONCAT(N'Payroll paid ', FORMAT(v.payroll_amount, 'N2'), N'; the ledger shows ',
                                                   FORMAT(v.ledger_amount, 'N2'), N' in account ', v.account, N'.')
                   WHEN 'PAYROLL_ONLY' THEN CONCAT(N'Payroll paid ', FORMAT(v.payroll_amount, 'N2'), N'; no journal line in account ', v.account, N'.')
                   ELSE CONCAT(N'The ledger shows ', FORMAT(v.ledger_amount, 'N2'), N' in account ', v.account, N' with no matching pay lines.') END
        FROM recon.v_payroll_vs_ledger AS v
        WHERE v.status <> 'MATCHED';

        /* 2. Cost centers finance has not mapped yet: one item per cost center, with everything waiting on it. */
        INSERT recon.exception_log (recon_run_id, exception_type, cost_center, record_key, payroll_amount, hours, detail)
        SELECT @recon_run_id, 'UNMAPPED_COST_CENTER', a.source_cost_center, a.source_cost_center,
               SUM(a.wages + a.overtime_wages), SUM(a.hours),
               CONCAT(FORMAT(SUM(a.wages + a.overtime_wages), 'N2'), N' in pay across ', COUNT(DISTINCT a.pay_run_id),
                      N' pay runs, first paid ', FORMAT(MIN(r.pay_date), 'yyyy-MM-dd'),
                      N'. It is in the ledger, and is reported as not mapped until finance adds it to the map.')
        FROM alloc.labor_cost AS a
        JOIN core.pay_run AS r ON r.pay_run_id = a.pay_run_id
        WHERE a.basis = 'UNMAPPED'
        GROUP BY a.source_cost_center;

        /* 3. HRIS accuracy: payroll paid time for a week that starts after the HRIS termination date. */
        INSERT recon.exception_log (recon_run_id, exception_type, pay_run_id, cost_center, record_key, payroll_amount, hours, detail)
        SELECT @recon_run_id, 'PAID_AFTER_TERMINATION', r.pay_run_id, t.cost_center, t.timesheet_id,
               CAST((t.regular_hours + t.overtime_hours * 1.5) * w.pay_rate AS DECIMAL(14, 2)),
               t.regular_hours + t.overtime_hours,
               CONCAT(e.employee_id, N' (', e.job_title, N') left on ', FORMAT(e.termination_date, 'yyyy-MM-dd'),
                      N' in the HRIS; a timecard for the week ending ', FORMAT(t.week_ending, 'yyyy-MM-dd'), N' was paid in ', r.pay_run_id, N'.')
        FROM core.timesheet AS t
        JOIN core.payroll_worker AS w ON w.worker_id = t.worker_id
        JOIN core.employee AS e ON e.employee_id = w.employee_number
        LEFT JOIN core.pay_run AS r ON t.week_ending BETWEEN r.period_start AND r.period_end
        WHERE e.termination_date IS NOT NULL
          AND t.week_start > e.termination_date;

        /* 4. Overtime spikes: overtime above the set share of a cost center's hourly hours in one pay run. */
        INSERT recon.exception_log (recon_run_id, exception_type, pay_run_id, cost_center, record_key, payroll_amount, hours, detail)
        SELECT @recon_run_id, 'OVERTIME_SPIKE', x.pay_run_id, x.cost_center, CONCAT(x.pay_run_id, N' / ', x.cost_center),
               x.ot_wages, x.ot_hours,
               CONCAT(FORMAT(x.ot_hours, 'N2'), N' overtime hours, ', FORMAT(x.ot_hours / x.hours, 'P0'),
                      N' of hourly hours (threshold ', FORMAT(@ot_share, 'P0'), N').')
        FROM (SELECT pl.pay_run_id, pl.cost_center,
                     hours    = SUM(pl.hours),
                     ot_hours = SUM(CASE WHEN ec.is_overtime = 1 THEN pl.hours ELSE 0 END),
                     ot_wages = SUM(CASE WHEN ec.is_overtime = 1 THEN pl.amount ELSE 0 END)
              FROM core.pay_line AS pl
              JOIN ref.earning_code AS ec ON ec.earning_code = pl.earning_code
              WHERE pl.earning_code <> 'SAL'
              GROUP BY pl.pay_run_id, pl.cost_center) AS x
        WHERE x.ot_hours >= @ot_min
          AND x.ot_hours / NULLIF(x.hours, 0) > @ot_share;

        /* 5. HRIS and payroll in step: the same people, the same rates. The HRIS is the record of who works
              here and at what approved rate; payroll is the record of who was paid. */
        INSERT recon.exception_log (recon_run_id, exception_type, cost_center, record_key, detail)
        SELECT @recon_run_id, 'IN_HRIS_NOT_PAYROLL', e.cost_center, e.employee_id,
               CONCAT(e.employee_id, N' (', e.job_title, N', ', e.cost_center, N') is active in the HRIS since ',
                      FORMAT(e.hire_date, 'yyyy-MM-dd'), N' with no payroll worker record.')
        FROM core.employee AS e
        WHERE e.termination_date IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.payroll_worker AS w WHERE w.employee_number = e.employee_id);

        INSERT recon.exception_log (recon_run_id, exception_type, cost_center, record_key, payroll_amount, detail)
        SELECT @recon_run_id, 'IN_PAYROLL_NOT_HRIS', w.home_cost_center, w.worker_id,
               (SELECT SUM(pl.amount) FROM core.pay_line AS pl WHERE pl.worker_id = w.worker_id),
               CONCAT(N'Payroll worker ', w.worker_id, N' (', w.home_cost_center, N') ',
                      CASE WHEN w.employee_number IS NULL THEN N'has no HRIS employee number'
                           ELSE CONCAT(N'carries employee number ', w.employee_number, N', which the HRIS does not have') END,
                      N'. Paid ', FORMAT(ISNULL((SELECT SUM(pl.amount) FROM core.pay_line AS pl WHERE pl.worker_id = w.worker_id), 0), 'N2'), N' so far.')
        FROM core.payroll_worker AS w
        WHERE w.employee_number IS NULL
           OR NOT EXISTS (SELECT 1 FROM core.employee AS e WHERE e.employee_id = w.employee_number);

        INSERT recon.exception_log (recon_run_id, exception_type, cost_center, record_key, variance, detail)
        SELECT @recon_run_id, 'RATE_MISMATCH', e.cost_center, CONCAT(e.employee_id, N' / ', w.worker_id),
               e.pay_rate - w.pay_rate,
               CONCAT(N'The HRIS shows ', FORMAT(e.pay_rate, 'N2'), N'; payroll pays ', FORMAT(w.pay_rate, 'N2'), N' (',
                      e.job_title, N', ', e.cost_center, N').')
        FROM core.employee AS e
        JOIN core.payroll_worker AS w ON w.employee_number = e.employee_id
        WHERE e.termination_date IS NULL AND w.termination_date IS NULL
          AND e.pay_rate <> w.pay_rate;

        /* 6. Rows this sync could not load. */
        INSERT recon.exception_log (recon_run_id, exception_type, record_key, detail)
        SELECT @recon_run_id, 'REJECTED_ROW', rr.source_key,
               CONCAT(N'Rejected from ', rr.source_table, N': ', rr.reason, N'.')
        FROM etl.rejected_row AS rr
        WHERE rr.sync_run_id = @sync_run_id;

        UPDATE rr
        SET segments = s.segments, segments_matched = s.matched,
            exceptions = (SELECT COUNT(*) FROM recon.exception_log WHERE recon_run_id = @recon_run_id)
        FROM recon.recon_run AS rr
        CROSS JOIN (SELECT segments = COUNT(*), matched = COUNT(CASE WHEN status = 'MATCHED' THEN 1 END)
                    FROM recon.v_payroll_vs_ledger) AS s
        WHERE rr.recon_run_id = @recon_run_id;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

CREATE OR ALTER VIEW recon.v_open_exceptions
AS
SELECT x.exception_id, x.recon_run_id, x.exception_type, t.owner_role, t.next_step, t.sort_order,
       x.pay_run_id, x.cost_center, x.record_key, x.payroll_amount, x.ledger_amount, x.variance, x.hours, x.detail
FROM recon.exception_log AS x
JOIN recon.exception_type AS t ON t.exception_type = x.exception_type
WHERE x.resolved_at IS NULL
  AND x.recon_run_id = (SELECT MAX(recon_run_id) FROM recon.recon_run);
GO

CREATE OR ALTER VIEW recon.v_agreed_totals
AS
SELECT r.pay_run_id, r.pay_date,
       payroll_total = SUM(ISNULL(v.payroll_amount, 0)),
       ledger_total  = SUM(ISNULL(v.ledger_amount, 0)),
       variance      = SUM(v.variance),
       segments      = COUNT(*),
       segments_matched = COUNT(CASE WHEN v.status = 'MATCHED' THEN 1 END)
FROM core.pay_run AS r
LEFT JOIN recon.v_payroll_vs_ledger AS v ON v.pay_run_id = r.pay_run_id
GROUP BY r.pay_run_id, r.pay_date;
GO
