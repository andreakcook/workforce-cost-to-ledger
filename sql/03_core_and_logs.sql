/* 03  Run log, typed core tables, ops history and the audit trigger.

   etl.sync_run is the run log the sync service writes: one row per run, with HTTP retries and token
   refreshes alongside the row counts, so "did last night's sync work, and how hard did it have to try"
   is one query. */

IF OBJECT_ID('etl.sync_run') IS NULL
CREATE TABLE etl.sync_run (
    sync_run_id      INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_sync_run PRIMARY KEY,
    source_label     NVARCHAR(200) NOT NULL,
    started_at       DATETIME2(3)  NOT NULL CONSTRAINT DF_sync_run_started DEFAULT SYSUTCDATETIME(),
    finished_at      DATETIME2(3)  NULL,
    status           VARCHAR(12)   NOT NULL CONSTRAINT DF_sync_run_status DEFAULT 'Running'
                     CONSTRAINT CK_sync_run_status CHECK (status IN ('Running', 'Succeeded', 'Failed')),
    pages_fetched    INT           NULL,
    http_retries     INT           NULL,
    token_requests  INT           NULL,
    rows_staged      INT           NULL,
    rows_inserted    INT           NULL,
    rows_updated     INT           NULL,
    rows_rejected    INT           NULL,
    run_by           NVARCHAR(128) NOT NULL CONSTRAINT DF_sync_run_by DEFAULT SUSER_SNAME(),
    message          NVARCHAR(2000) NULL
);
GO
IF OBJECT_ID('etl.sync_step') IS NULL
CREATE TABLE etl.sync_step (
    sync_step_id   INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_sync_step PRIMARY KEY,
    sync_run_id    INT          NOT NULL CONSTRAINT FK_sync_step_run REFERENCES etl.sync_run (sync_run_id),
    step_name      VARCHAR(40)  NOT NULL,
    rows_staged    INT          NOT NULL,
    rows_inserted  INT          NOT NULL,
    rows_updated   INT          NOT NULL,
    rows_rejected  INT          NOT NULL,
    logged_at      DATETIME2(3) NOT NULL CONSTRAINT DF_sync_step_logged DEFAULT SYSUTCDATETIME()
);
GO
IF OBJECT_ID('etl.rejected_row') IS NULL
CREATE TABLE etl.rejected_row (
    rejected_row_id  BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_rejected_row PRIMARY KEY,
    sync_run_id      INT            NOT NULL CONSTRAINT FK_rejected_row_run REFERENCES etl.sync_run (sync_run_id),
    source_table     VARCHAR(40)    NOT NULL,
    source_key       NVARCHAR(100)  NULL,
    reason           VARCHAR(40)    NOT NULL,
    raw_row          NVARCHAR(MAX)  NULL,
    rejected_at      DATETIME2(3)   NOT NULL CONSTRAINT DF_rejected_row_at DEFAULT SYSUTCDATETIME()
);
GO

IF OBJECT_ID('core.employee') IS NULL
CREATE TABLE core.employee (
    employee_id       VARCHAR(20)    NOT NULL CONSTRAINT PK_employee PRIMARY KEY,
    first_name        NVARCHAR(100)  NOT NULL,
    last_name         NVARCHAR(100)  NOT NULL,
    position_id       VARCHAR(20)    NOT NULL,
    job_title         NVARCHAR(80)   NOT NULL,
    cost_center       VARCHAR(12)    NOT NULL,
    pay_type          VARCHAR(6)     NOT NULL CONSTRAINT CK_employee_pay_type CHECK (pay_type IN ('Hourly', 'Salary')),
    pay_rate          DECIMAL(12, 2) NOT NULL CONSTRAINT CK_employee_pay_rate CHECK (pay_rate > 0),
    hire_date         DATE           NOT NULL,
    termination_date  DATE           NULL,
    status            VARCHAR(12)    NOT NULL,
    source_updated_at DATETIME2(0)   NULL,
    last_sync_run_id  INT            NOT NULL,
    updated_at        DATETIME2(0)   NOT NULL CONSTRAINT DF_employee_updated DEFAULT SYSUTCDATETIME(),
    CONSTRAINT CK_employee_dates CHECK (termination_date IS NULL OR termination_date >= hire_date)
);
GO
/* The payroll provider's view of the same people. Payroll has its own ids; employee_number is the only link
   to the HRIS, and it is deliberately not a foreign key: a worker set up in payroll before (or without) an HRIS
   record must still load, because they were paid. The matching checks in 06 report every gap. */
IF OBJECT_ID('core.payroll_worker') IS NULL
CREATE TABLE core.payroll_worker (
    worker_id         VARCHAR(20)    NOT NULL CONSTRAINT PK_payroll_worker PRIMARY KEY,
    employee_number   VARCHAR(20)    NULL,
    first_name        NVARCHAR(100)  NOT NULL,
    last_name         NVARCHAR(100)  NOT NULL,
    pay_type          VARCHAR(6)     NOT NULL CONSTRAINT CK_payroll_worker_pay_type CHECK (pay_type IN ('Hourly', 'Salary')),
    pay_rate          DECIMAL(12, 2) NOT NULL CONSTRAINT CK_payroll_worker_pay_rate CHECK (pay_rate > 0),
    home_cost_center  VARCHAR(12)    NOT NULL,
    hire_date         DATE           NOT NULL,
    termination_date  DATE           NULL,
    status            VARCHAR(12)    NOT NULL,
    last_sync_run_id  INT            NOT NULL,
    updated_at        DATETIME2(0)   NOT NULL CONSTRAINT DF_payroll_worker_updated DEFAULT SYSUTCDATETIME()
);
GO
/* cost_center has no foreign key to ref.cost_center on purpose: a cost center the HRIS uses before
   finance maps it must still load, so allocation can report it as unmapped instead of losing the hours. */
IF OBJECT_ID('core.timesheet') IS NULL
CREATE TABLE core.timesheet (
    timesheet_id      VARCHAR(40)    NOT NULL CONSTRAINT PK_timesheet PRIMARY KEY,
    worker_id         VARCHAR(20)    NOT NULL CONSTRAINT FK_timesheet_worker REFERENCES core.payroll_worker (worker_id),
    week_ending       DATE           NOT NULL,
    week_start        AS DATEADD(DAY, -6, week_ending) PERSISTED,
    cost_center       VARCHAR(12)    NOT NULL,
    regular_hours     DECIMAL(6, 2)  NOT NULL CONSTRAINT CK_timesheet_regular CHECK (regular_hours BETWEEN 0 AND 80),
    overtime_hours    DECIMAL(6, 2)  NOT NULL CONSTRAINT CK_timesheet_overtime CHECK (overtime_hours BETWEEN 0 AND 60),
    approved          BIT            NOT NULL,
    last_sync_run_id  INT            NOT NULL,
    updated_at        DATETIME2(0)   NOT NULL CONSTRAINT DF_timesheet_updated DEFAULT SYSUTCDATETIME()
);
GO
IF OBJECT_ID('core.pay_run') IS NULL
CREATE TABLE core.pay_run (
    pay_run_id        VARCHAR(20)   NOT NULL CONSTRAINT PK_pay_run PRIMARY KEY,
    period_start      DATE          NOT NULL,
    period_end        DATE          NOT NULL,
    pay_date          DATE          NOT NULL,
    pay_month         AS DATEFROMPARTS(YEAR(pay_date), MONTH(pay_date), 1) PERSISTED,
    status            VARCHAR(12)   NOT NULL,
    last_sync_run_id  INT           NOT NULL,
    updated_at        DATETIME2(0)  NOT NULL CONSTRAINT DF_pay_run_updated DEFAULT SYSUTCDATETIME(),
    CONSTRAINT CK_pay_run_dates CHECK (period_end >= period_start AND pay_date >= period_end)
);
GO
IF OBJECT_ID('core.pay_line') IS NULL
CREATE TABLE core.pay_line (
    pay_line_id       VARCHAR(50)    NOT NULL CONSTRAINT PK_pay_line PRIMARY KEY,
    pay_run_id        VARCHAR(20)    NOT NULL CONSTRAINT FK_pay_line_run REFERENCES core.pay_run (pay_run_id),
    worker_id         VARCHAR(20)    NOT NULL CONSTRAINT FK_pay_line_worker REFERENCES core.payroll_worker (worker_id),
    cost_center       VARCHAR(12)    NOT NULL,
    earning_code      VARCHAR(6)     NOT NULL CONSTRAINT FK_pay_line_earning_code REFERENCES ref.earning_code (earning_code),
    hours             DECIMAL(7, 2)  NOT NULL CONSTRAINT CK_pay_line_hours CHECK (hours >= 0),
    amount            DECIMAL(12, 2) NOT NULL,
    last_sync_run_id  INT            NOT NULL,
    updated_at        DATETIME2(0)   NOT NULL CONSTRAINT DF_pay_line_updated DEFAULT SYSUTCDATETIME()
);
GO
IF OBJECT_ID('core.gl_line') IS NULL
CREATE TABLE core.gl_line (
    journal_id        VARCHAR(30)    NOT NULL,
    line_no           INT            NOT NULL,
    posting_date      DATE           NOT NULL,
    account           VARCHAR(10)    NOT NULL,
    cost_center       VARCHAR(12)    NOT NULL,
    amount            DECIMAL(12, 2) NOT NULL,
    source            VARCHAR(20)    NOT NULL,
    source_ref        VARCHAR(30)    NULL,
    memo              NVARCHAR(200)  NULL,
    last_sync_run_id  INT            NOT NULL,
    updated_at        DATETIME2(0)   NOT NULL CONSTRAINT DF_gl_line_updated DEFAULT SYSUTCDATETIME(),
    CONSTRAINT PK_gl_line PRIMARY KEY (journal_id, line_no)
);
GO

/* Written by the PowerShell operations scripts (ops/). One row per job run; the health check reads it. */
IF OBJECT_ID('ops.job_history') IS NULL
CREATE TABLE ops.job_history (
    job_history_id  INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_job_history PRIMARY KEY,
    job_name        VARCHAR(40)    NOT NULL CONSTRAINT CK_job_history_name
                    CHECK (job_name IN ('Backup', 'RestoreTest', 'IndexMaintenance', 'HealthCheck')),
    started_at      DATETIME2(0)   NOT NULL,
    finished_at     DATETIME2(0)   NOT NULL,
    outcome         VARCHAR(12)    NOT NULL CONSTRAINT CK_job_history_outcome CHECK (outcome IN ('Succeeded', 'Failed', 'Warning')),
    detail          NVARCHAR(4000) NULL,
    host_name       NVARCHAR(128)  NOT NULL CONSTRAINT DF_job_history_host DEFAULT HOST_NAME()
);
GO

/* HRIS accuracy: every change to an employee record is kept, so "when did this termination date change,
   and which sync brought it" has an answer. */
IF OBJECT_ID('audit.employee_change') IS NULL
CREATE TABLE audit.employee_change (
    audit_id          BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_employee_change PRIMARY KEY,
    employee_id       VARCHAR(20)   NOT NULL,
    action            CHAR(6)       NOT NULL,
    old_values        NVARCHAR(MAX) NULL,
    new_values        NVARCHAR(MAX) NULL,
    sync_run_id       INT           NULL,
    changed_at        DATETIME2(3)  NOT NULL CONSTRAINT DF_employee_change_at DEFAULT SYSUTCDATETIME(),
    changed_by        NVARCHAR(128) NOT NULL CONSTRAINT DF_employee_change_by DEFAULT SUSER_SNAME()
);
GO
CREATE OR ALTER TRIGGER core.tr_employee_audit
ON core.employee
AFTER UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    INSERT audit.employee_change (employee_id, action, old_values, new_values, sync_run_id)
    SELECT d.employee_id,
           CASE WHEN i.employee_id IS NULL THEN 'DELETE' ELSE 'UPDATE' END,
           (SELECT d.position_id, d.cost_center, d.pay_type, d.pay_rate, d.termination_date, d.status
            FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES),
           CASE WHEN i.employee_id IS NOT NULL THEN
               (SELECT i.position_id, i.cost_center, i.pay_type, i.pay_rate, i.termination_date, i.status
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES) END,
           i.last_sync_run_id
    FROM deleted AS d
    LEFT JOIN inserted AS i ON i.employee_id = d.employee_id;
END;
GO
