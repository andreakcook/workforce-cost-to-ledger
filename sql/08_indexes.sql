/* 08  Indexes, each one named for the query it serves. Measured plans: docs/execution-plans.md.

   Clustered keys are the business keys (narrow, unique, mostly ever-increasing for pay data).
   Nonclustered indexes below cover the reconciliation, allocation and workforce views so those read
   only the columns they need instead of the whole table. */

/* Reconciliation, payroll side: group pay lines by pay run, cost center and earning code. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_pay_line_run_cc' AND object_id = OBJECT_ID('core.pay_line'))
    CREATE NONCLUSTERED INDEX IX_pay_line_run_cc
    ON core.pay_line (pay_run_id, cost_center, earning_code)
    INCLUDE (hours, amount, worker_id);
GO
/* Reconciliation, ledger side: only payroll journals, found by the pay run they reference. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_gl_line_payroll' AND object_id = OBJECT_ID('core.gl_line'))
    CREATE NONCLUSTERED INDEX IX_gl_line_payroll
    ON core.gl_line (source, source_ref, account, cost_center)
    INCLUDE (amount);
GO
/* Paid-after-termination check and the timecard history for one person. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_timesheet_worker_week' AND object_id = OBJECT_ID('core.timesheet'))
    CREATE NONCLUSTERED INDEX IX_timesheet_worker_week
    ON core.timesheet (worker_id, week_ending)
    INCLUDE (cost_center, regular_hours, overtime_hours);
GO
/* Vacancy: "who holds this position on this date". */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_employee_position' AND object_id = OBJECT_ID('core.employee'))
    CREATE NONCLUSTERED INDEX IX_employee_position
    ON core.employee (position_id, hire_date)
    INCLUDE (termination_date);
GO
/* The work list only ever reads unresolved items, so the index holds only those. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_exception_log_open' AND object_id = OBJECT_ID('recon.exception_log'))
    CREATE NONCLUSTERED INDEX IX_exception_log_open
    ON recon.exception_log (recon_run_id, exception_type)
    INCLUDE (pay_run_id, cost_center, record_key, variance)
    WHERE resolved_at IS NULL;
GO
/* HRIS-to-payroll matching: find a worker by the HRIS employee number. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_payroll_worker_employee_number' AND object_id = OBJECT_ID('core.payroll_worker'))
    CREATE NONCLUSTERED INDEX IX_payroll_worker_employee_number
    ON core.payroll_worker (employee_number)
    INCLUDE (pay_rate, status)
    WHERE employee_number IS NOT NULL;
GO
/* Staging is filtered and deleted by sync run. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_stg_pay_line_run' AND object_id = OBJECT_ID('stg.pay_line'))
    CREATE NONCLUSTERED INDEX IX_stg_pay_line_run ON stg.pay_line (sync_run_id);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_stg_timesheet_run' AND object_id = OBJECT_ID('stg.timesheet'))
    CREATE NONCLUSTERED INDEX IX_stg_timesheet_run ON stg.timesheet (sync_run_id);
GO
