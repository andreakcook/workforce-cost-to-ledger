/* 05  Labor cost by department and site.

   The rule leaders agree to, written down once:
     - Pay lines in a DIRECT cost center belong to that department at that site.
     - Pay lines in a SHARED cost center (site administration) are spread across the departments at the same
       site, in proportion to each department's paid hours in that pay run. Paid hours are the driver because
       they are in every pay run, and a department with more staff on the floor uses more of the front desk,
       the building and the director's time. Changing the driver means changing one CTE below.
     - Pay lines in a cost center finance has not mapped land in an UNMAPPED row. They are never guessed
       into a department. The reconciliation raises them as an exception for finance.
     - Loaded cost adds employer taxes and benefits from ref.setting. These are labeled assumptions.

   alloc.usp_allocate_labor rebuilds the allocation for one pay run, or for all of them, inside a transaction,
   and refuses to commit unless the allocated wages tie to the pay lines to the cent. */

IF OBJECT_ID('alloc.labor_cost') IS NULL
CREATE TABLE alloc.labor_cost (
    labor_cost_id      BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_labor_cost PRIMARY KEY NONCLUSTERED,
    pay_run_id         VARCHAR(20)    NOT NULL CONSTRAINT FK_labor_cost_run REFERENCES core.pay_run (pay_run_id),
    site_code          VARCHAR(12)    NOT NULL,
    dept_code       VARCHAR(12)    NOT NULL,
    source_cost_center VARCHAR(12)    NOT NULL,
    basis              VARCHAR(10)    NOT NULL CONSTRAINT CK_labor_cost_basis CHECK (basis IN ('DIRECT', 'ALLOCATED', 'UNMAPPED')),
    hours              DECIMAL(12, 2) NOT NULL,
    overtime_hours     DECIMAL(12, 2) NOT NULL,
    wages              DECIMAL(14, 2) NOT NULL,
    overtime_wages     DECIMAL(14, 2) NOT NULL,
    loaded_cost        DECIMAL(14, 2) NOT NULL,
    allocated_at       DATETIME2(0)   NOT NULL CONSTRAINT DF_labor_cost_at DEFAULT SYSUTCDATETIME()
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'CIX_labor_cost_run' AND object_id = OBJECT_ID('alloc.labor_cost'))
    CREATE CLUSTERED INDEX CIX_labor_cost_run ON alloc.labor_cost (pay_run_id, site_code, dept_code);
GO

CREATE OR ALTER PROCEDURE alloc.usp_allocate_labor
    @pay_run_id VARCHAR(20) = NULL      -- NULL = every pay run
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @tax DECIMAL(12, 4) = ref.fn_setting('employer_tax_rate'),
            @benefit_salary DECIMAL(12, 4) = ref.fn_setting('benefit_rate_salary'),
            @benefit_hourly DECIMAL(12, 4) = ref.fn_setting('benefit_rate_hourly');

    BEGIN TRY
        IF @tax IS NULL OR @benefit_salary IS NULL OR @benefit_hourly IS NULL
            THROW 50010, 'alloc.usp_allocate_labor: a cost assumption is missing from ref.setting.', 1;
        IF @pay_run_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM core.pay_run WHERE pay_run_id = @pay_run_id)
            THROW 50011, 'alloc.usp_allocate_labor: unknown pay run.', 1;

        /* Every pay line in scope with its department, site and loaded cost. */
        SELECT pl.pay_run_id,
               pl.cost_center,
               cc.dept_code, cc.site_code, cc.allocation_role,
               hours          = pl.hours,
               overtime_hours = CASE WHEN ec.is_overtime = 1 THEN pl.hours ELSE 0 END,
               wages          = CASE WHEN ec.is_overtime = 0 THEN pl.amount ELSE 0 END,
               overtime_wages = CASE WHEN ec.is_overtime = 1 THEN pl.amount ELSE 0 END,
               loaded_cost    = pl.amount * (1 + @tax + CASE e.pay_type WHEN 'Salary' THEN @benefit_salary ELSE @benefit_hourly END)
        INTO #lines
        FROM core.pay_line AS pl
        JOIN ref.earning_code AS ec ON ec.earning_code = pl.earning_code
        JOIN core.payroll_worker AS e ON e.worker_id = pl.worker_id
        LEFT JOIN ref.cost_center AS cc ON cc.cost_center = pl.cost_center
        WHERE @pay_run_id IS NULL OR pl.pay_run_id = @pay_run_id;

        /* Direct and unmapped rows, one per pay run and source cost center. */
        SELECT pay_run_id,
               site_code    = CAST(COALESCE(site_code, 'UNMAPPED') AS VARCHAR(12)),
               dept_code = CAST(COALESCE(dept_code, 'UNMAPPED') AS VARCHAR(12)),
               source_cost_center = cost_center,
               basis        = CAST(CASE WHEN dept_code IS NULL THEN 'UNMAPPED' ELSE 'DIRECT' END AS VARCHAR(10)),
               hours = SUM(hours), overtime_hours = SUM(overtime_hours),
               wages = SUM(wages), overtime_wages = SUM(overtime_wages),
               loaded_cost = ROUND(SUM(loaded_cost), 2)
        INTO #result
        FROM #lines
        WHERE allocation_role IS NULL OR allocation_role = 'DIRECT'
        GROUP BY pay_run_id, site_code, dept_code, cost_center;

        /* Shared pools: one per pay run, site and shared cost center. */
        SELECT pay_run_id, site_code, source_cost_center = cost_center,
               hours = SUM(hours), overtime_hours = SUM(overtime_hours),
               wages = SUM(wages), overtime_wages = SUM(overtime_wages),
               loaded_cost = ROUND(SUM(loaded_cost), 2)
        INTO #pool
        FROM #lines
        WHERE allocation_role = 'SHARED'
        GROUP BY pay_run_id, site_code, cost_center;

        /* Driver: each department's share of direct paid hours at the site in that pay run. */
        WITH driver AS (
            SELECT r.pay_run_id, r.site_code, r.dept_code,
                   share = SUM(r.hours) / NULLIF(SUM(SUM(r.hours)) OVER (PARTITION BY r.pay_run_id, r.site_code), 0)
            FROM #result AS r
            WHERE r.basis = 'DIRECT'
            GROUP BY r.pay_run_id, r.site_code, r.dept_code),
        spread AS (
            SELECT p.pay_run_id, p.site_code, d.dept_code, p.source_cost_center, d.share,
                   hours = ROUND(p.hours * d.share, 2), overtime_hours = ROUND(p.overtime_hours * d.share, 2),
                   wages = ROUND(p.wages * d.share, 2), overtime_wages = ROUND(p.overtime_wages * d.share, 2),
                   loaded_cost = ROUND(p.loaded_cost * d.share, 2),
                   p_hours = p.hours, p_ot_hours = p.overtime_hours, p_wages = p.wages,
                   p_ot_wages = p.overtime_wages, p_loaded = p.loaded_cost,
                   rn = ROW_NUMBER() OVER (PARTITION BY p.pay_run_id, p.site_code, p.source_cost_center ORDER BY d.share DESC, d.dept_code)
            FROM #pool AS p
            JOIN driver AS d ON d.pay_run_id = p.pay_run_id AND d.site_code = p.site_code)
        /* Rounding to the cent can leave a cent or two over or under. The largest department absorbs it,
           so every pool is spread exactly, never approximately. */
        INSERT #result (pay_run_id, site_code, dept_code, source_cost_center, basis, hours, overtime_hours, wages, overtime_wages, loaded_cost)
        SELECT s.pay_run_id, s.site_code, s.dept_code, s.source_cost_center, 'ALLOCATED',
               s.hours          + CASE WHEN s.rn = 1 THEN s.p_hours    - SUM(s.hours)          OVER (PARTITION BY s.pay_run_id, s.site_code, s.source_cost_center) ELSE 0 END,
               s.overtime_hours + CASE WHEN s.rn = 1 THEN s.p_ot_hours - SUM(s.overtime_hours) OVER (PARTITION BY s.pay_run_id, s.site_code, s.source_cost_center) ELSE 0 END,
               s.wages          + CASE WHEN s.rn = 1 THEN s.p_wages    - SUM(s.wages)          OVER (PARTITION BY s.pay_run_id, s.site_code, s.source_cost_center) ELSE 0 END,
               s.overtime_wages + CASE WHEN s.rn = 1 THEN s.p_ot_wages - SUM(s.overtime_wages) OVER (PARTITION BY s.pay_run_id, s.site_code, s.source_cost_center) ELSE 0 END,
               s.loaded_cost    + CASE WHEN s.rn = 1 THEN s.p_loaded   - SUM(s.loaded_cost)    OVER (PARTITION BY s.pay_run_id, s.site_code, s.source_cost_center) ELSE 0 END
        FROM spread AS s;

        /* A shared pool at a site with no direct hours has nowhere to go. Keep it visible, never drop it. */
        INSERT #result (pay_run_id, site_code, dept_code, source_cost_center, basis, hours, overtime_hours, wages, overtime_wages, loaded_cost)
        SELECT p.pay_run_id, p.site_code, 'ADM', p.source_cost_center, 'DIRECT',
               p.hours, p.overtime_hours, p.wages, p.overtime_wages, p.loaded_cost
        FROM #pool AS p
        WHERE NOT EXISTS (SELECT 1 FROM #result AS r WHERE r.pay_run_id = p.pay_run_id AND r.site_code = p.site_code AND r.basis = 'DIRECT');

        /* Tie-out before anything is written: allocated wages equal pay lines, per pay run, to the cent. */
        IF EXISTS (
            SELECT 1
            FROM (SELECT pay_run_id, paid = SUM(wages + overtime_wages) FROM #lines GROUP BY pay_run_id) AS l
            FULL JOIN (SELECT pay_run_id, allocated = SUM(wages + overtime_wages) FROM #result GROUP BY pay_run_id) AS r
                   ON r.pay_run_id = l.pay_run_id
            WHERE ISNULL(l.paid, 0) <> ISNULL(r.allocated, 0))
            THROW 50012, 'alloc.usp_allocate_labor: allocated wages do not tie to pay lines. Nothing was written.', 1;

        IF @own_tran = 1 BEGIN TRANSACTION;
            DELETE alloc.labor_cost WHERE @pay_run_id IS NULL OR pay_run_id = @pay_run_id;
            INSERT alloc.labor_cost (pay_run_id, site_code, dept_code, source_cost_center, basis,
                                     hours, overtime_hours, wages, overtime_wages, loaded_cost)
            SELECT pay_run_id, site_code, dept_code, source_cost_center, basis,
                   hours, overtime_hours, wages, overtime_wages, loaded_cost
            FROM #result;
        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO
