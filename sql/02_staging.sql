/* 02  Staging: one table per source (HRIS, payroll provider, finance files), every column text, every row tagged with the sync run that landed it.
   The sync service bulk-copies here as fast as it reads. Nothing is judged at this layer: a bad value
   lands as text and gets a reject reason in the next step, so one bad record never stops a run. */

IF OBJECT_ID('stg.employee') IS NULL
CREATE TABLE stg.employee (
    stg_row_id        BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_employee PRIMARY KEY,
    sync_run_id       INT            NOT NULL,
    employee_id       NVARCHAR(50)   NULL,
    first_name        NVARCHAR(200)  NULL,
    last_name         NVARCHAR(200)  NULL,
    position_id       NVARCHAR(50)   NULL,
    job_title         NVARCHAR(200)  NULL,
    cost_center       NVARCHAR(50)   NULL,
    pay_type          NVARCHAR(50)   NULL,
    pay_rate          NVARCHAR(50)   NULL,
    hire_date         NVARCHAR(50)   NULL,
    termination_date  NVARCHAR(50)   NULL,
    status            NVARCHAR(50)   NULL,
    updated_at        NVARCHAR(50)   NULL
);
GO
/* The payroll provider's own worker records. employee_number links a worker to the HRIS; it can be blank. */
IF OBJECT_ID('stg.payroll_worker') IS NULL
CREATE TABLE stg.payroll_worker (
    stg_row_id        BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_payroll_worker PRIMARY KEY,
    sync_run_id       INT            NOT NULL,
    worker_id         NVARCHAR(50)   NULL,
    employee_number   NVARCHAR(50)   NULL,
    first_name        NVARCHAR(200)  NULL,
    last_name         NVARCHAR(200)  NULL,
    pay_type          NVARCHAR(50)   NULL,
    pay_rate          NVARCHAR(50)   NULL,
    home_cost_center  NVARCHAR(50)   NULL,
    hire_date         NVARCHAR(50)   NULL,
    termination_date  NVARCHAR(50)   NULL,
    status            NVARCHAR(50)   NULL
);
GO
IF OBJECT_ID('stg.timesheet') IS NULL
CREATE TABLE stg.timesheet (
    stg_row_id      BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_timesheet PRIMARY KEY,
    sync_run_id     INT           NOT NULL,
    timesheet_id    NVARCHAR(80)  NULL,
    worker_id       NVARCHAR(50)  NULL,
    week_ending     NVARCHAR(50)  NULL,
    cost_center     NVARCHAR(50)  NULL,
    regular_hours   NVARCHAR(50)  NULL,
    overtime_hours  NVARCHAR(50)  NULL,
    approved        NVARCHAR(10)  NULL
);
GO
IF OBJECT_ID('stg.pay_run') IS NULL
CREATE TABLE stg.pay_run (
    stg_row_id    BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_pay_run PRIMARY KEY,
    sync_run_id   INT           NOT NULL,
    pay_run_id    NVARCHAR(50)  NULL,
    period_start  NVARCHAR(50)  NULL,
    period_end    NVARCHAR(50)  NULL,
    pay_date      NVARCHAR(50)  NULL,
    status        NVARCHAR(50)  NULL
);
GO
IF OBJECT_ID('stg.pay_line') IS NULL
CREATE TABLE stg.pay_line (
    stg_row_id    BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_pay_line PRIMARY KEY,
    sync_run_id   INT           NOT NULL,
    pay_line_id   NVARCHAR(80)  NULL,
    pay_run_id    NVARCHAR(50)  NULL,
    worker_id     NVARCHAR(50)  NULL,
    cost_center   NVARCHAR(50)  NULL,
    earning_code  NVARCHAR(20)  NULL,
    hours         NVARCHAR(50)  NULL,
    amount        NVARCHAR(50)  NULL
);
GO
/* Finance's on-premises files: the ledger export, the cost center map and the position budget. */
IF OBJECT_ID('stg.gl_line') IS NULL
CREATE TABLE stg.gl_line (
    stg_row_id    BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_gl_line PRIMARY KEY,
    sync_run_id   INT            NOT NULL,
    journal_id    NVARCHAR(50)   NULL,
    line_no       NVARCHAR(20)   NULL,
    posting_date  NVARCHAR(50)   NULL,
    account       NVARCHAR(20)   NULL,
    cost_center   NVARCHAR(50)   NULL,
    amount        NVARCHAR(50)   NULL,
    source        NVARCHAR(50)   NULL,
    source_ref    NVARCHAR(50)   NULL,
    memo          NVARCHAR(400)  NULL
);
GO
IF OBJECT_ID('stg.cost_center') IS NULL
CREATE TABLE stg.cost_center (
    stg_row_id       BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_cost_center PRIMARY KEY,
    sync_run_id      INT            NOT NULL,
    cost_center      NVARCHAR(50)   NULL,
    dept_code        NVARCHAR(20)   NULL,
    dept_name        NVARCHAR(200)  NULL,
    site_code        NVARCHAR(20)   NULL,
    site_name        NVARCHAR(200)  NULL,
    allocation_role  NVARCHAR(20)   NULL
);
GO
IF OBJECT_ID('stg.position_budget') IS NULL
CREATE TABLE stg.position_budget (
    stg_row_id      BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_position_budget PRIMARY KEY,
    sync_run_id     INT            NOT NULL,
    position_id     NVARCHAR(50)   NULL,
    cost_center     NVARCHAR(50)   NULL,
    job_title       NVARCHAR(200)  NULL,
    pay_type        NVARCHAR(50)   NULL,
    budgeted_fte    NVARCHAR(50)   NULL,
    budgeted_rate   NVARCHAR(50)   NULL,
    effective_from  NVARCHAR(50)   NULL,
    effective_to    NVARCHAR(50)   NULL
);
GO
