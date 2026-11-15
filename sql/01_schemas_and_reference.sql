/* 01  Schemas and reference data.
   Re-runnable: objects are created only if missing; reference rows are upserted with MERGE.

   Schemas
     ref    the definitions people agree to: cost center map, budgeted positions, earning codes, settings
     stg    raw landing tables, one per source, every column text, every row tagged with its sync run
     core   typed, validated, deduplicated records with keys and constraints
     etl    sync runs, steps, rejected rows, and the procedures that move stg to core
     alloc  labor cost by department and site, including shared site costs spread by a written-down rule
     recon  payroll-to-ledger reconciliation and the exception log
     wf     the workforce views leaders read: cost, overtime, vacancy, utilization, forecast
     ops    backup, restore-test and maintenance history written by the PowerShell scripts
     audit  change history written by triggers
*/
IF SCHEMA_ID('ref')   IS NULL EXEC ('CREATE SCHEMA ref');
IF SCHEMA_ID('stg')   IS NULL EXEC ('CREATE SCHEMA stg');
IF SCHEMA_ID('core')  IS NULL EXEC ('CREATE SCHEMA core');
IF SCHEMA_ID('etl')   IS NULL EXEC ('CREATE SCHEMA etl');
IF SCHEMA_ID('alloc') IS NULL EXEC ('CREATE SCHEMA alloc');
IF SCHEMA_ID('recon') IS NULL EXEC ('CREATE SCHEMA recon');
IF SCHEMA_ID('wf')    IS NULL EXEC ('CREATE SCHEMA wf');
IF SCHEMA_ID('ops')   IS NULL EXEC ('CREATE SCHEMA ops');
IF SCHEMA_ID('audit') IS NULL EXEC ('CREATE SCHEMA audit');
GO

/* The finance map from cost center to department and site. Loaded from finance's file on every sync.
   "Department" and "site" are the neutral names inside the database. What people see (Department, Program,
   Service line; Site, Location, Branch, Clinic) is set in Labels in src/WorkforceSync/appsettings.json.
   SHARED cost centers (site administration) are spread across the site's departments by alloc.usp_allocate_labor. */
IF OBJECT_ID('ref.cost_center') IS NULL
CREATE TABLE ref.cost_center (
    cost_center      VARCHAR(12)  NOT NULL CONSTRAINT PK_cost_center PRIMARY KEY,
    dept_code        VARCHAR(6)   NOT NULL,
    dept_name        NVARCHAR(60) NOT NULL,
    site_code        VARCHAR(6)   NOT NULL,
    site_name        NVARCHAR(60) NOT NULL,
    allocation_role  VARCHAR(6)   NOT NULL CONSTRAINT CK_cost_center_role CHECK (allocation_role IN ('DIRECT', 'SHARED')),
    last_sync_run_id INT          NULL,
    updated_at       DATETIME2(0) NOT NULL CONSTRAINT DF_cost_center_updated DEFAULT SYSUTCDATETIME()
);
GO
/* Budgeted positions from finance. A position effective on a date with no active holder is a vacancy. */
IF OBJECT_ID('ref.position_budget') IS NULL
CREATE TABLE ref.position_budget (
    position_id      VARCHAR(20)   NOT NULL CONSTRAINT PK_position_budget PRIMARY KEY,
    cost_center      VARCHAR(12)   NOT NULL,
    job_title        NVARCHAR(80)  NOT NULL,
    pay_type         VARCHAR(6)    NOT NULL CONSTRAINT CK_position_budget_pay_type CHECK (pay_type IN ('Hourly', 'Salary')),
    budgeted_fte     DECIMAL(4, 2) NOT NULL CONSTRAINT CK_position_budget_fte CHECK (budgeted_fte > 0 AND budgeted_fte <= 1),
    budgeted_rate    DECIMAL(12, 2) NOT NULL,
    effective_from   DATE          NOT NULL,
    effective_to     DATE          NULL,
    last_sync_run_id INT           NULL,
    updated_at       DATETIME2(0)  NOT NULL CONSTRAINT DF_position_budget_updated DEFAULT SYSUTCDATETIME(),
    CONSTRAINT CK_position_budget_dates CHECK (effective_to IS NULL OR effective_to >= effective_from)
);
GO
/* Which ledger account each earning code posts to. Written down once, used by allocation and reconciliation. */
IF OBJECT_ID('ref.earning_code') IS NULL
CREATE TABLE ref.earning_code (
    earning_code   VARCHAR(6)   NOT NULL CONSTRAINT PK_earning_code PRIMARY KEY,
    description    NVARCHAR(60) NOT NULL,
    gl_account     VARCHAR(10)  NOT NULL,
    is_overtime    BIT          NOT NULL
);
GO
/* Tunable thresholds and the cost assumptions behind "loaded" labor cost. Changing a value is an UPDATE, not a deploy. */
IF OBJECT_ID('ref.setting') IS NULL
CREATE TABLE ref.setting (
    setting_name   VARCHAR(40)    NOT NULL CONSTRAINT PK_setting PRIMARY KEY,
    setting_value  DECIMAL(12, 4) NOT NULL,
    description    NVARCHAR(300)  NOT NULL
);
GO

MERGE ref.earning_code AS t
USING (VALUES ('REG', N'Regular hourly pay', '6010', 0),
              ('SAL', N'Salary',             '6010', 0),
              ('OT',  N'Overtime at 1.5x',   '6020', 1))
      AS s (earning_code, description, gl_account, is_overtime)
ON t.earning_code = s.earning_code
WHEN MATCHED AND (t.description <> s.description OR t.gl_account <> s.gl_account OR t.is_overtime <> s.is_overtime)
    THEN UPDATE SET description = s.description, gl_account = s.gl_account, is_overtime = s.is_overtime
WHEN NOT MATCHED THEN INSERT (earning_code, description, gl_account, is_overtime)
                      VALUES (s.earning_code, s.description, s.gl_account, s.is_overtime);

/* Settings are inserted when missing and never overwritten, so a value tuned in production survives a redeploy. */
MERGE ref.setting AS t
USING (VALUES ('employer_tax_rate',       0.0765, N'Employer payroll taxes as a share of wages. An assumption for loaded cost, not a payroll calculation.'),
              ('benefit_rate_salary',     0.2200, N'Benefits as a share of salary for salaried staff. Assumption; replace with the actual benefit rate.'),
              ('benefit_rate_hourly',     0.0000, N'Benefits as a share of wages for hourly staff. Part-time hourly staff carry no benefits in the sample.'),
              ('ot_share_threshold',      0.1000, N'Overtime spike: overtime hours above this share of a cost center''s hourly hours in one pay run.'),
              ('ot_min_hours',           20.0000, N'Overtime spike: and at least this many overtime hours, so one long week at a small site is not flagged.'),
              ('variance_tolerance',      0.0000, N'Payroll-to-ledger differences at or below this amount are treated as matched.'),
              ('hours_per_fte_pay_run',  80.0000, N'Hours in one full-time-equivalent for a biweekly pay run.'),
              ('forecast_trailing_runs',  4.0000, N'Staffing forecast: number of recent pay runs averaged.'))
      AS s (setting_name, setting_value, description)
ON t.setting_name = s.setting_name
WHEN MATCHED AND t.description <> s.description THEN UPDATE SET description = s.description
WHEN NOT MATCHED THEN INSERT (setting_name, setting_value, description) VALUES (s.setting_name, s.setting_value, s.description);
GO

CREATE OR ALTER FUNCTION ref.fn_setting (@setting_name VARCHAR(40))
RETURNS DECIMAL(12, 4)
WITH SCHEMABINDING
AS
BEGIN
    RETURN (SELECT setting_value FROM ref.setting WHERE setting_name = @setting_name);
END;
GO
