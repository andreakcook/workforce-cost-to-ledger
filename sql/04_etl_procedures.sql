/* 04  ETL procedures: staging to core.

   Every upsert procedure has the same shape:
     1. Type and validate the run's staged rows into a temp table, with a reject reason per row.
        TRY_CONVERT turns a bad value into a reason, never a crash.
     2. A key that arrives twice with different values is a CONFLICTING_DUPLICATE: both rows are rejected,
        because nobody should guess which one is right. Exact repeats keep one row.
     3. Log rejected rows with the raw record, UPDATE only rows whose values changed (EXCEPT compares
        NULLs as equal), INSERT new keys, log the step. UPDLOCK + HOLDLOCK on the existence checks stop two
        runs from inserting the same key at once.
     4. CATCH: roll back only a transaction this procedure started, then THROW so the caller sees the original error.

   Running the same sync twice changes nothing the second time: zero inserts, zero updates. That is the
   idempotency test in tests/WorkforceSync.Tests/SqlPipelineTests.cs.

   etl.usp_apply_sync_run owns one transaction around every step, allocation and reconciliation, so the
   HRIS, payroll and finance data land together or not at all. Rows missing from a later export are never deleted:
   pay is not removed because a page came back short. */

CREATE OR ALTER PROCEDURE etl.usp_start_sync_run
    @source_label NVARCHAR(200),
    @sync_run_id  INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    IF NULLIF(LTRIM(RTRIM(@source_label)), N'') IS NULL
        THROW 50000, 'etl.usp_start_sync_run: @source_label is required.', 1;
    INSERT etl.sync_run (source_label) VALUES (@source_label);
    SET @sync_run_id = CAST(SCOPE_IDENTITY() AS INT);
END;
GO

CREATE OR ALTER PROCEDURE etl.usp_finish_sync_run
    @sync_run_id     INT,
    @status          VARCHAR(12),
    @pages_fetched   INT = NULL,
    @http_retries    INT = NULL,
    @token_requests INT = NULL,
    @message         NVARCHAR(2000) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE r
    SET finished_at = SYSUTCDATETIME(), status = @status, pages_fetched = @pages_fetched,
        http_retries = @http_retries, token_requests = @token_requests, message = @message,
        rows_staged = s.staged, rows_inserted = s.inserted, rows_updated = s.updated, rows_rejected = s.rejected
    FROM etl.sync_run AS r
    OUTER APPLY (SELECT staged = SUM(rows_staged), inserted = SUM(rows_inserted),
                        updated = SUM(rows_updated), rejected = SUM(rows_rejected)
                 FROM etl.sync_step WHERE sync_run_id = r.sync_run_id) AS s
    WHERE r.sync_run_id = @sync_run_id;
    IF @@ROWCOUNT = 0
        THROW 50001, 'etl.usp_finish_sync_run: no such sync run.', 1;
END;
GO

CREATE OR ALTER PROCEDURE etl.usp_log_step
    @sync_run_id INT, @step_name VARCHAR(40),
    @rows_staged INT, @rows_inserted INT, @rows_updated INT, @rows_rejected INT
AS
BEGIN
    SET NOCOUNT ON;
    INSERT etl.sync_step (sync_run_id, step_name, rows_staged, rows_inserted, rows_updated, rows_rejected)
    VALUES (@sync_run_id, @step_name, @rows_staged, @rows_inserted, @rows_updated, @rows_rejected);
END;
GO

/* ---------------------------------------------------------------- reference: cost center map and position budget
   Small, finance-owned lists. MERGE is fine here: the whole list arrives every time and it is the source of truth. */
CREATE OR ALTER PROCEDURE etl.usp_upsert_reference
    @sync_run_id INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @changes TABLE (step VARCHAR(40) NOT NULL, action NVARCHAR(10) NOT NULL);
    DECLARE @cc_staged INT, @cc_rejected INT, @pb_staged INT, @pb_rejected INT;

    BEGIN TRY
        SELECT s.stg_row_id,
               cost_center     = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.cost_center)), N'')) AS VARCHAR(12)),
               dept_code    = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.dept_code)), N'')) AS VARCHAR(6)),
               dept_name    = CAST(NULLIF(LTRIM(RTRIM(s.dept_name)), N'') AS NVARCHAR(60)),
               site_code       = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.site_code)), N'')) AS VARCHAR(6)),
               site_name       = CAST(NULLIF(LTRIM(RTRIM(s.site_name)), N'') AS NVARCHAR(60)),
               allocation_role = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.allocation_role)), N'')) AS VARCHAR(6)),
               reject_reason   = CAST(NULL AS VARCHAR(40))
        INTO #cc
        FROM stg.cost_center AS s
        WHERE s.sync_run_id = @sync_run_id;
        SET @cc_staged = @@ROWCOUNT;
        UPDATE #cc SET reject_reason = CASE
            WHEN cost_center IS NULL OR dept_code IS NULL OR site_code IS NULL THEN 'MISSING_KEY'
            WHEN allocation_role NOT IN ('DIRECT', 'SHARED') OR allocation_role IS NULL THEN 'BAD_ALLOCATION_ROLE'
            WHEN dept_name IS NULL OR site_name IS NULL THEN 'MISSING_NAME' END;
        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY cost_center ORDER BY stg_row_id DESC)
                        FROM #cc WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'DUPLICATE_KEY' WHERE rn > 1;

        SELECT s.stg_row_id,
               position_id    = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.position_id)), N'')) AS VARCHAR(20)),
               cost_center    = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.cost_center)), N'')) AS VARCHAR(12)),
               job_title      = CAST(NULLIF(LTRIM(RTRIM(s.job_title)), N'') AS NVARCHAR(80)),
               pay_type       = CAST(NULLIF(LTRIM(RTRIM(s.pay_type)), N'') AS VARCHAR(6)),
               budgeted_fte   = TRY_CONVERT(DECIMAL(4, 2), NULLIF(LTRIM(RTRIM(s.budgeted_fte)), N'')),
               budgeted_rate  = TRY_CONVERT(DECIMAL(12, 2), NULLIF(LTRIM(RTRIM(s.budgeted_rate)), N'')),
               effective_from = TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.effective_from)), N''), 23),
               effective_to   = TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.effective_to)), N''), 23),
               has_to         = CASE WHEN NULLIF(LTRIM(RTRIM(s.effective_to)), N'') IS NULL THEN 0 ELSE 1 END,
               reject_reason  = CAST(NULL AS VARCHAR(40))
        INTO #pb
        FROM stg.position_budget AS s
        WHERE s.sync_run_id = @sync_run_id;
        SET @pb_staged = @@ROWCOUNT;
        UPDATE #pb SET reject_reason = CASE
            WHEN position_id IS NULL OR cost_center IS NULL THEN 'MISSING_KEY'
            WHEN pay_type IS NULL OR pay_type NOT IN ('Hourly', 'Salary') THEN 'BAD_PAY_TYPE'
            WHEN budgeted_fte IS NULL OR budgeted_fte <= 0 OR budgeted_fte > 1 THEN 'BAD_FTE'
            WHEN budgeted_rate IS NULL OR budgeted_rate <= 0 THEN 'BAD_RATE'
            WHEN effective_from IS NULL OR (has_to = 1 AND effective_to IS NULL) THEN 'BAD_DATE'
            WHEN effective_to < effective_from THEN 'BAD_DATE'
            WHEN job_title IS NULL THEN 'MISSING_NAME' END;
        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY position_id ORDER BY stg_row_id DESC)
                        FROM #pb WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'DUPLICATE_KEY' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (sync_run_id, source_table, source_key, reason, raw_row)
        SELECT @sync_run_id, 'stg.cost_center', c.cost_center, c.reject_reason,
               (SELECT x.* FROM stg.cost_center AS x WHERE x.stg_row_id = c.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #cc AS c WHERE c.reject_reason IS NOT NULL;
        SET @cc_rejected = @@ROWCOUNT;
        INSERT etl.rejected_row (sync_run_id, source_table, source_key, reason, raw_row)
        SELECT @sync_run_id, 'stg.position_budget', p.position_id, p.reject_reason,
               (SELECT x.* FROM stg.position_budget AS x WHERE x.stg_row_id = p.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #pb AS p WHERE p.reject_reason IS NOT NULL;
        SET @pb_rejected = @@ROWCOUNT;

        /* An empty or fully rejected file must not look like "finance removed every cost center". */
        IF @cc_staged > 0
        MERGE ref.cost_center WITH (HOLDLOCK) AS t
        USING (SELECT * FROM #cc WHERE reject_reason IS NULL) AS s
        ON t.cost_center = s.cost_center
        WHEN MATCHED AND EXISTS (SELECT s.dept_code, s.dept_name, s.site_code, s.site_name, s.allocation_role
                                 EXCEPT SELECT t.dept_code, t.dept_name, t.site_code, t.site_name, t.allocation_role)
            THEN UPDATE SET dept_code = s.dept_code, dept_name = s.dept_name, site_code = s.site_code,
                            site_name = s.site_name, allocation_role = s.allocation_role,
                            last_sync_run_id = @sync_run_id, updated_at = SYSUTCDATETIME()
        WHEN NOT MATCHED BY TARGET
            THEN INSERT (cost_center, dept_code, dept_name, site_code, site_name, allocation_role, last_sync_run_id)
                 VALUES (s.cost_center, s.dept_code, s.dept_name, s.site_code, s.site_name, s.allocation_role, @sync_run_id)
        OUTPUT 'cost_centers', $action INTO @changes (step, action);

        IF @pb_staged > 0
        MERGE ref.position_budget WITH (HOLDLOCK) AS t
        USING (SELECT * FROM #pb WHERE reject_reason IS NULL) AS s
        ON t.position_id = s.position_id
        WHEN MATCHED AND EXISTS (SELECT s.cost_center, s.job_title, s.pay_type, s.budgeted_fte, s.budgeted_rate, s.effective_from, s.effective_to
                                 EXCEPT SELECT t.cost_center, t.job_title, t.pay_type, t.budgeted_fte, t.budgeted_rate, t.effective_from, t.effective_to)
            THEN UPDATE SET cost_center = s.cost_center, job_title = s.job_title, pay_type = s.pay_type,
                            budgeted_fte = s.budgeted_fte, budgeted_rate = s.budgeted_rate,
                            effective_from = s.effective_from, effective_to = s.effective_to,
                            last_sync_run_id = @sync_run_id, updated_at = SYSUTCDATETIME()
        WHEN NOT MATCHED BY TARGET
            THEN INSERT (position_id, cost_center, job_title, pay_type, budgeted_fte, budgeted_rate, effective_from, effective_to, last_sync_run_id)
                 VALUES (s.position_id, s.cost_center, s.job_title, s.pay_type, s.budgeted_fte, s.budgeted_rate, s.effective_from, s.effective_to, @sync_run_id)
        OUTPUT 'position_budget', $action INTO @changes (step, action);

        DECLARE @cc_ins INT = (SELECT COUNT(*) FROM @changes WHERE step = 'cost_centers' AND action = N'INSERT'),
                @cc_upd INT = (SELECT COUNT(*) FROM @changes WHERE step = 'cost_centers' AND action = N'UPDATE'),
                @pb_ins INT = (SELECT COUNT(*) FROM @changes WHERE step = 'position_budget' AND action = N'INSERT'),
                @pb_upd INT = (SELECT COUNT(*) FROM @changes WHERE step = 'position_budget' AND action = N'UPDATE');
        EXEC etl.usp_log_step @sync_run_id, 'cost_centers', @cc_staged, @cc_ins, @cc_upd, @cc_rejected;
        EXEC etl.usp_log_step @sync_run_id, 'position_budget', @pb_staged, @pb_ins, @pb_upd, @pb_rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- employees */
CREATE OR ALTER PROCEDURE etl.usp_upsert_employees
    @sync_run_id INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @staged INT, @inserted INT, @updated INT, @rejected INT;
    DECLARE @changes TABLE (action NVARCHAR(10) NOT NULL);

    BEGIN TRY
        SELECT v.*,
               reject_reason = CAST(CASE
                    WHEN v.employee_id IS NULL OR v.position_id IS NULL OR v.cost_center IS NULL THEN 'MISSING_KEY'
                    WHEN v.first_name IS NULL OR v.last_name IS NULL THEN 'MISSING_NAME'
                    WHEN v.pay_type IS NULL OR v.pay_type NOT IN ('Hourly', 'Salary') THEN 'BAD_PAY_TYPE'
                    WHEN v.pay_rate IS NULL OR v.pay_rate <= 0 THEN 'BAD_RATE'
                    WHEN v.hire_date IS NULL OR (v.has_term = 1 AND v.termination_date IS NULL) THEN 'BAD_DATE'
                    WHEN v.termination_date < v.hire_date THEN 'BAD_DATE'
               END AS VARCHAR(40))
        INTO #typed
        FROM stg.employee AS s
        CROSS APPLY (SELECT stg_row_id       = s.stg_row_id,
                            employee_id      = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.employee_id)), N'')) AS VARCHAR(20)),
                            first_name       = CAST(NULLIF(LTRIM(RTRIM(s.first_name)), N'') AS NVARCHAR(100)),
                            last_name        = CAST(NULLIF(LTRIM(RTRIM(s.last_name)), N'') AS NVARCHAR(100)),
                            position_id      = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.position_id)), N'')) AS VARCHAR(20)),
                            job_title        = CAST(ISNULL(NULLIF(LTRIM(RTRIM(s.job_title)), N''), N'Unknown') AS NVARCHAR(80)),
                            cost_center      = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.cost_center)), N'')) AS VARCHAR(12)),
                            pay_type         = CAST(NULLIF(LTRIM(RTRIM(s.pay_type)), N'') AS VARCHAR(6)),
                            pay_rate         = TRY_CONVERT(DECIMAL(12, 2), NULLIF(LTRIM(RTRIM(s.pay_rate)), N'')),
                            hire_date        = TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.hire_date)), N''), 23),
                            termination_date = TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.termination_date)), N''), 23),
                            has_term         = CASE WHEN NULLIF(LTRIM(RTRIM(s.termination_date)), N'') IS NULL THEN 0 ELSE 1 END,
                            status           = CAST(ISNULL(NULLIF(LTRIM(RTRIM(s.status)), N''), N'Unknown') AS VARCHAR(12)),
                            source_updated_at = CAST(TRY_CONVERT(DATETIMEOFFSET(0), NULLIF(LTRIM(RTRIM(s.updated_at)), N'')) AS DATETIME2(0))) AS v
        WHERE s.sync_run_id = @sync_run_id;
        SET @staged = @@ROWCOUNT;

        WITH versions AS (
            SELECT employee_id,
                   distinct_versions = COUNT(DISTINCT HASHBYTES('SHA2_256', CONCAT_WS(N'|', first_name, last_name, position_id, job_title,
                                                    cost_center, pay_type, pay_rate, hire_date, termination_date, status)))
            FROM #typed WHERE reject_reason IS NULL GROUP BY employee_id)
        UPDATE t SET reject_reason = 'CONFLICTING_DUPLICATE'
        FROM #typed AS t JOIN versions AS d ON d.employee_id = t.employee_id
        WHERE d.distinct_versions > 1 AND t.reject_reason IS NULL;

        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY employee_id ORDER BY stg_row_id)
                        FROM #typed WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'EXACT_DUPLICATE' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (sync_run_id, source_table, source_key, reason, raw_row)
        SELECT @sync_run_id, 'stg.employee', t.employee_id, t.reject_reason,
               (SELECT x.* FROM stg.employee AS x WHERE x.stg_row_id = t.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #typed AS t WHERE t.reject_reason IS NOT NULL AND t.reject_reason <> 'EXACT_DUPLICATE';
        SET @rejected = @@ROWCOUNT;

        UPDATE c
        SET first_name = t.first_name, last_name = t.last_name, position_id = t.position_id, job_title = t.job_title,
            cost_center = t.cost_center, pay_type = t.pay_type, pay_rate = t.pay_rate, hire_date = t.hire_date,
            termination_date = t.termination_date, status = t.status, source_updated_at = t.source_updated_at,
            last_sync_run_id = @sync_run_id, updated_at = SYSUTCDATETIME()
        OUTPUT N'UPDATE' INTO @changes (action)
        FROM core.employee AS c WITH (UPDLOCK, HOLDLOCK)
        JOIN #typed AS t ON t.employee_id = c.employee_id AND t.reject_reason IS NULL
        WHERE EXISTS (SELECT t.first_name, t.last_name, t.position_id, t.job_title, t.cost_center, t.pay_type, t.pay_rate,
                             t.hire_date, t.termination_date, t.status, t.source_updated_at
                      EXCEPT
                      SELECT c.first_name, c.last_name, c.position_id, c.job_title, c.cost_center, c.pay_type, c.pay_rate,
                             c.hire_date, c.termination_date, c.status, c.source_updated_at);

        INSERT core.employee (employee_id, first_name, last_name, position_id, job_title, cost_center, pay_type, pay_rate,
                              hire_date, termination_date, status, source_updated_at, last_sync_run_id)
        OUTPUT N'INSERT' INTO @changes (action)
        SELECT t.employee_id, t.first_name, t.last_name, t.position_id, t.job_title, t.cost_center, t.pay_type, t.pay_rate,
               t.hire_date, t.termination_date, t.status, t.source_updated_at, @sync_run_id
        FROM #typed AS t
        WHERE t.reject_reason IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.employee AS c WITH (UPDLOCK, HOLDLOCK) WHERE c.employee_id = t.employee_id);

        SELECT @inserted = COUNT(CASE WHEN action = N'INSERT' THEN 1 END),
               @updated  = COUNT(CASE WHEN action = N'UPDATE' THEN 1 END)
        FROM @changes;
        EXEC etl.usp_log_step @sync_run_id, 'employees', @staged, @inserted, @updated, @rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- payroll workers
   The payroll provider's people. A blank employee number is allowed here (the worker was paid, so the row loads);
   recon reports it as IN_PAYROLL_NOT_HRIS. */
CREATE OR ALTER PROCEDURE etl.usp_upsert_payroll_workers
    @sync_run_id INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @staged INT, @inserted INT, @updated INT, @rejected INT;
    DECLARE @changes TABLE (action NVARCHAR(10) NOT NULL);

    BEGIN TRY
        SELECT v.*,
               reject_reason = CAST(CASE
                    WHEN v.worker_id IS NULL OR v.home_cost_center IS NULL THEN 'MISSING_KEY'
                    WHEN v.first_name IS NULL OR v.last_name IS NULL THEN 'MISSING_NAME'
                    WHEN v.pay_type IS NULL OR v.pay_type NOT IN ('Hourly', 'Salary') THEN 'BAD_PAY_TYPE'
                    WHEN v.pay_rate IS NULL OR v.pay_rate <= 0 THEN 'BAD_RATE'
                    WHEN v.hire_date IS NULL OR (v.has_term = 1 AND v.termination_date IS NULL) THEN 'BAD_DATE'
                    WHEN v.termination_date < v.hire_date THEN 'BAD_DATE'
               END AS VARCHAR(40))
        INTO #typed
        FROM stg.payroll_worker AS s
        CROSS APPLY (SELECT stg_row_id       = s.stg_row_id,
                            worker_id        = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.worker_id)), N'')) AS VARCHAR(20)),
                            employee_number  = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.employee_number)), N'')) AS VARCHAR(20)),
                            first_name       = CAST(NULLIF(LTRIM(RTRIM(s.first_name)), N'') AS NVARCHAR(100)),
                            last_name        = CAST(NULLIF(LTRIM(RTRIM(s.last_name)), N'') AS NVARCHAR(100)),
                            pay_type         = CAST(NULLIF(LTRIM(RTRIM(s.pay_type)), N'') AS VARCHAR(6)),
                            pay_rate         = TRY_CONVERT(DECIMAL(12, 2), NULLIF(LTRIM(RTRIM(s.pay_rate)), N'')),
                            home_cost_center = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.home_cost_center)), N'')) AS VARCHAR(12)),
                            hire_date        = TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.hire_date)), N''), 23),
                            termination_date = TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.termination_date)), N''), 23),
                            has_term         = CASE WHEN NULLIF(LTRIM(RTRIM(s.termination_date)), N'') IS NULL THEN 0 ELSE 1 END,
                            status           = CAST(ISNULL(NULLIF(LTRIM(RTRIM(s.status)), N''), N'Unknown') AS VARCHAR(12))) AS v
        WHERE s.sync_run_id = @sync_run_id;
        SET @staged = @@ROWCOUNT;

        WITH versions AS (
            SELECT worker_id,
                   distinct_versions = COUNT(DISTINCT HASHBYTES('SHA2_256', CONCAT_WS(N'|', employee_number, first_name, last_name, pay_type,
                                                    pay_rate, home_cost_center, hire_date, termination_date, status)))
            FROM #typed WHERE reject_reason IS NULL GROUP BY worker_id)
        UPDATE t SET reject_reason = 'CONFLICTING_DUPLICATE'
        FROM #typed AS t JOIN versions AS d ON d.worker_id = t.worker_id
        WHERE d.distinct_versions > 1 AND t.reject_reason IS NULL;

        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY worker_id ORDER BY stg_row_id)
                        FROM #typed WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'EXACT_DUPLICATE' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (sync_run_id, source_table, source_key, reason, raw_row)
        SELECT @sync_run_id, 'stg.payroll_worker', t.worker_id, t.reject_reason,
               (SELECT x.* FROM stg.payroll_worker AS x WHERE x.stg_row_id = t.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #typed AS t WHERE t.reject_reason IS NOT NULL AND t.reject_reason <> 'EXACT_DUPLICATE';
        SET @rejected = @@ROWCOUNT;

        UPDATE c
        SET employee_number = t.employee_number, first_name = t.first_name, last_name = t.last_name, pay_type = t.pay_type,
            pay_rate = t.pay_rate, home_cost_center = t.home_cost_center, hire_date = t.hire_date,
            termination_date = t.termination_date, status = t.status,
            last_sync_run_id = @sync_run_id, updated_at = SYSUTCDATETIME()
        OUTPUT N'UPDATE' INTO @changes (action)
        FROM core.payroll_worker AS c WITH (UPDLOCK, HOLDLOCK)
        JOIN #typed AS t ON t.worker_id = c.worker_id AND t.reject_reason IS NULL
        WHERE EXISTS (SELECT t.employee_number, t.first_name, t.last_name, t.pay_type, t.pay_rate, t.home_cost_center,
                             t.hire_date, t.termination_date, t.status
                      EXCEPT
                      SELECT c.employee_number, c.first_name, c.last_name, c.pay_type, c.pay_rate, c.home_cost_center,
                             c.hire_date, c.termination_date, c.status);

        INSERT core.payroll_worker (worker_id, employee_number, first_name, last_name, pay_type, pay_rate, home_cost_center,
                                    hire_date, termination_date, status, last_sync_run_id)
        OUTPUT N'INSERT' INTO @changes (action)
        SELECT t.worker_id, t.employee_number, t.first_name, t.last_name, t.pay_type, t.pay_rate, t.home_cost_center,
               t.hire_date, t.termination_date, t.status, @sync_run_id
        FROM #typed AS t
        WHERE t.reject_reason IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.payroll_worker AS c WITH (UPDLOCK, HOLDLOCK) WHERE c.worker_id = t.worker_id);

        SELECT @inserted = COUNT(CASE WHEN action = N'INSERT' THEN 1 END),
               @updated  = COUNT(CASE WHEN action = N'UPDATE' THEN 1 END)
        FROM @changes;
        EXEC etl.usp_log_step @sync_run_id, 'payroll_workers', @staged, @inserted, @updated, @rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- timesheets */
CREATE OR ALTER PROCEDURE etl.usp_upsert_timesheets
    @sync_run_id INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @staged INT, @inserted INT, @updated INT, @rejected INT;
    DECLARE @changes TABLE (action NVARCHAR(10) NOT NULL);

    BEGIN TRY
        SELECT v.*,
               reject_reason = CAST(CASE
                    WHEN v.timesheet_id IS NULL OR v.worker_id IS NULL OR v.cost_center IS NULL THEN 'MISSING_KEY'
                    WHEN v.week_ending IS NULL THEN 'BAD_DATE'
                    WHEN v.regular_hours IS NULL OR v.overtime_hours IS NULL
                         OR v.regular_hours NOT BETWEEN 0 AND 80 OR v.overtime_hours NOT BETWEEN 0 AND 60 THEN 'BAD_HOURS'
                    WHEN v.approved IS NULL THEN 'BAD_FLAG'
                    WHEN NOT EXISTS (SELECT 1 FROM core.payroll_worker AS w WHERE w.worker_id = v.worker_id) THEN 'UNKNOWN_WORKER'
               END AS VARCHAR(40))
        INTO #typed
        FROM stg.timesheet AS s
        CROSS APPLY (SELECT stg_row_id     = s.stg_row_id,
                            timesheet_id   = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.timesheet_id)), N'')) AS VARCHAR(40)),
                            worker_id      = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.worker_id)), N'')) AS VARCHAR(20)),
                            week_ending    = TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.week_ending)), N''), 23),
                            cost_center    = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.cost_center)), N'')) AS VARCHAR(12)),
                            regular_hours  = TRY_CONVERT(DECIMAL(6, 2), NULLIF(LTRIM(RTRIM(s.regular_hours)), N'')),
                            overtime_hours = TRY_CONVERT(DECIMAL(6, 2), ISNULL(NULLIF(LTRIM(RTRIM(s.overtime_hours)), N''), N'0')),
                            approved       = CAST(CASE LOWER(LTRIM(RTRIM(s.approved))) WHEN N'true' THEN 1 WHEN N'1' THEN 1
                                                   WHEN N'false' THEN 0 WHEN N'0' THEN 0 END AS BIT)) AS v
        WHERE s.sync_run_id = @sync_run_id;
        SET @staged = @@ROWCOUNT;

        WITH versions AS (
            SELECT timesheet_id,
                   distinct_versions = COUNT(DISTINCT HASHBYTES('SHA2_256', CONCAT_WS(N'|', worker_id, week_ending, cost_center,
                                                    regular_hours, overtime_hours, approved)))
            FROM #typed WHERE reject_reason IS NULL GROUP BY timesheet_id)
        UPDATE t SET reject_reason = 'CONFLICTING_DUPLICATE'
        FROM #typed AS t JOIN versions AS d ON d.timesheet_id = t.timesheet_id
        WHERE d.distinct_versions > 1 AND t.reject_reason IS NULL;

        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY timesheet_id ORDER BY stg_row_id)
                        FROM #typed WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'EXACT_DUPLICATE' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (sync_run_id, source_table, source_key, reason, raw_row)
        SELECT @sync_run_id, 'stg.timesheet', t.timesheet_id, t.reject_reason,
               (SELECT x.* FROM stg.timesheet AS x WHERE x.stg_row_id = t.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #typed AS t WHERE t.reject_reason IS NOT NULL AND t.reject_reason <> 'EXACT_DUPLICATE';
        SET @rejected = @@ROWCOUNT;

        UPDATE c
        SET worker_id = t.worker_id, week_ending = t.week_ending, cost_center = t.cost_center,
            regular_hours = t.regular_hours, overtime_hours = t.overtime_hours, approved = t.approved,
            last_sync_run_id = @sync_run_id, updated_at = SYSUTCDATETIME()
        OUTPUT N'UPDATE' INTO @changes (action)
        FROM core.timesheet AS c WITH (UPDLOCK, HOLDLOCK)
        JOIN #typed AS t ON t.timesheet_id = c.timesheet_id AND t.reject_reason IS NULL
        WHERE EXISTS (SELECT t.worker_id, t.week_ending, t.cost_center, t.regular_hours, t.overtime_hours, t.approved
                      EXCEPT
                      SELECT c.worker_id, c.week_ending, c.cost_center, c.regular_hours, c.overtime_hours, c.approved);

        INSERT core.timesheet (timesheet_id, worker_id, week_ending, cost_center, regular_hours, overtime_hours, approved, last_sync_run_id)
        OUTPUT N'INSERT' INTO @changes (action)
        SELECT t.timesheet_id, t.worker_id, t.week_ending, t.cost_center, t.regular_hours, t.overtime_hours, t.approved, @sync_run_id
        FROM #typed AS t
        WHERE t.reject_reason IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.timesheet AS c WITH (UPDLOCK, HOLDLOCK) WHERE c.timesheet_id = t.timesheet_id);

        SELECT @inserted = COUNT(CASE WHEN action = N'INSERT' THEN 1 END),
               @updated  = COUNT(CASE WHEN action = N'UPDATE' THEN 1 END)
        FROM @changes;
        EXEC etl.usp_log_step @sync_run_id, 'timesheets', @staged, @inserted, @updated, @rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- pay runs */
CREATE OR ALTER PROCEDURE etl.usp_upsert_pay_runs
    @sync_run_id INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @staged INT, @inserted INT, @updated INT, @rejected INT;
    DECLARE @changes TABLE (action NVARCHAR(10) NOT NULL);

    BEGIN TRY
        SELECT v.*,
               reject_reason = CAST(CASE
                    WHEN v.pay_run_id IS NULL THEN 'MISSING_KEY'
                    WHEN v.period_start IS NULL OR v.period_end IS NULL OR v.pay_date IS NULL
                         OR v.period_end < v.period_start OR v.pay_date < v.period_end THEN 'BAD_DATE'
               END AS VARCHAR(40))
        INTO #typed
        FROM stg.pay_run AS s
        CROSS APPLY (SELECT stg_row_id   = s.stg_row_id,
                            pay_run_id   = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.pay_run_id)), N'')) AS VARCHAR(20)),
                            period_start = TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.period_start)), N''), 23),
                            period_end   = TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.period_end)), N''), 23),
                            pay_date     = TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.pay_date)), N''), 23),
                            status       = CAST(ISNULL(NULLIF(LTRIM(RTRIM(s.status)), N''), N'Unknown') AS VARCHAR(12))) AS v
        WHERE s.sync_run_id = @sync_run_id;
        SET @staged = @@ROWCOUNT;

        WITH versions AS (
            SELECT pay_run_id,
                   distinct_versions = COUNT(DISTINCT HASHBYTES('SHA2_256', CONCAT_WS(N'|', period_start, period_end, pay_date, status)))
            FROM #typed WHERE reject_reason IS NULL GROUP BY pay_run_id)
        UPDATE t SET reject_reason = 'CONFLICTING_DUPLICATE'
        FROM #typed AS t JOIN versions AS d ON d.pay_run_id = t.pay_run_id
        WHERE d.distinct_versions > 1 AND t.reject_reason IS NULL;

        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY pay_run_id ORDER BY stg_row_id)
                        FROM #typed WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'EXACT_DUPLICATE' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (sync_run_id, source_table, source_key, reason, raw_row)
        SELECT @sync_run_id, 'stg.pay_run', t.pay_run_id, t.reject_reason,
               (SELECT x.* FROM stg.pay_run AS x WHERE x.stg_row_id = t.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #typed AS t WHERE t.reject_reason IS NOT NULL AND t.reject_reason <> 'EXACT_DUPLICATE';
        SET @rejected = @@ROWCOUNT;

        UPDATE c
        SET period_start = t.period_start, period_end = t.period_end, pay_date = t.pay_date, status = t.status,
            last_sync_run_id = @sync_run_id, updated_at = SYSUTCDATETIME()
        OUTPUT N'UPDATE' INTO @changes (action)
        FROM core.pay_run AS c WITH (UPDLOCK, HOLDLOCK)
        JOIN #typed AS t ON t.pay_run_id = c.pay_run_id AND t.reject_reason IS NULL
        WHERE EXISTS (SELECT t.period_start, t.period_end, t.pay_date, t.status
                      EXCEPT SELECT c.period_start, c.period_end, c.pay_date, c.status);

        INSERT core.pay_run (pay_run_id, period_start, period_end, pay_date, status, last_sync_run_id)
        OUTPUT N'INSERT' INTO @changes (action)
        SELECT t.pay_run_id, t.period_start, t.period_end, t.pay_date, t.status, @sync_run_id
        FROM #typed AS t
        WHERE t.reject_reason IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.pay_run AS c WITH (UPDLOCK, HOLDLOCK) WHERE c.pay_run_id = t.pay_run_id);

        SELECT @inserted = COUNT(CASE WHEN action = N'INSERT' THEN 1 END),
               @updated  = COUNT(CASE WHEN action = N'UPDATE' THEN 1 END)
        FROM @changes;
        EXEC etl.usp_log_step @sync_run_id, 'pay_runs', @staged, @inserted, @updated, @rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- pay lines */
CREATE OR ALTER PROCEDURE etl.usp_upsert_pay_lines
    @sync_run_id INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @staged INT, @inserted INT, @updated INT, @rejected INT;
    DECLARE @changes TABLE (action NVARCHAR(10) NOT NULL);

    BEGIN TRY
        SELECT v.*,
               reject_reason = CAST(CASE
                    WHEN v.pay_line_id IS NULL OR v.pay_run_id IS NULL OR v.worker_id IS NULL OR v.cost_center IS NULL THEN 'MISSING_KEY'
                    WHEN v.amount IS NULL THEN 'BAD_AMOUNT'
                    WHEN v.hours IS NULL OR v.hours < 0 THEN 'BAD_HOURS'
                    WHEN NOT EXISTS (SELECT 1 FROM ref.earning_code AS ec WHERE ec.earning_code = v.earning_code) THEN 'UNKNOWN_EARNING_CODE'
                    WHEN NOT EXISTS (SELECT 1 FROM core.pay_run AS r WHERE r.pay_run_id = v.pay_run_id) THEN 'UNKNOWN_PAY_RUN'
                    WHEN NOT EXISTS (SELECT 1 FROM core.payroll_worker AS w WHERE w.worker_id = v.worker_id) THEN 'UNKNOWN_WORKER'
               END AS VARCHAR(40))
        INTO #typed
        FROM stg.pay_line AS s
        CROSS APPLY (SELECT stg_row_id   = s.stg_row_id,
                            pay_line_id  = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.pay_line_id)), N'')) AS VARCHAR(50)),
                            pay_run_id   = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.pay_run_id)), N'')) AS VARCHAR(20)),
                            worker_id    = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.worker_id)), N'')) AS VARCHAR(20)),
                            cost_center  = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.cost_center)), N'')) AS VARCHAR(12)),
                            earning_code = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.earning_code)), N'')) AS VARCHAR(6)),
                            hours        = TRY_CONVERT(DECIMAL(7, 2), NULLIF(LTRIM(RTRIM(s.hours)), N'')),
                            amount       = TRY_CONVERT(DECIMAL(12, 2), NULLIF(LTRIM(RTRIM(s.amount)), N''))) AS v
        WHERE s.sync_run_id = @sync_run_id;
        SET @staged = @@ROWCOUNT;

        WITH versions AS (
            SELECT pay_line_id,
                   distinct_versions = COUNT(DISTINCT HASHBYTES('SHA2_256', CONCAT_WS(N'|', pay_run_id, worker_id, cost_center, earning_code, hours, amount)))
            FROM #typed WHERE reject_reason IS NULL GROUP BY pay_line_id)
        UPDATE t SET reject_reason = 'CONFLICTING_DUPLICATE'
        FROM #typed AS t JOIN versions AS d ON d.pay_line_id = t.pay_line_id
        WHERE d.distinct_versions > 1 AND t.reject_reason IS NULL;

        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY pay_line_id ORDER BY stg_row_id)
                        FROM #typed WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'EXACT_DUPLICATE' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (sync_run_id, source_table, source_key, reason, raw_row)
        SELECT @sync_run_id, 'stg.pay_line', t.pay_line_id, t.reject_reason,
               (SELECT x.* FROM stg.pay_line AS x WHERE x.stg_row_id = t.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #typed AS t WHERE t.reject_reason IS NOT NULL AND t.reject_reason <> 'EXACT_DUPLICATE';
        SET @rejected = @@ROWCOUNT;

        UPDATE c
        SET pay_run_id = t.pay_run_id, worker_id = t.worker_id, cost_center = t.cost_center,
            earning_code = t.earning_code, hours = t.hours, amount = t.amount,
            last_sync_run_id = @sync_run_id, updated_at = SYSUTCDATETIME()
        OUTPUT N'UPDATE' INTO @changes (action)
        FROM core.pay_line AS c WITH (UPDLOCK, HOLDLOCK)
        JOIN #typed AS t ON t.pay_line_id = c.pay_line_id AND t.reject_reason IS NULL
        WHERE EXISTS (SELECT t.pay_run_id, t.worker_id, t.cost_center, t.earning_code, t.hours, t.amount
                      EXCEPT SELECT c.pay_run_id, c.worker_id, c.cost_center, c.earning_code, c.hours, c.amount);

        INSERT core.pay_line (pay_line_id, pay_run_id, worker_id, cost_center, earning_code, hours, amount, last_sync_run_id)
        OUTPUT N'INSERT' INTO @changes (action)
        SELECT t.pay_line_id, t.pay_run_id, t.worker_id, t.cost_center, t.earning_code, t.hours, t.amount, @sync_run_id
        FROM #typed AS t
        WHERE t.reject_reason IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.pay_line AS c WITH (UPDLOCK, HOLDLOCK) WHERE c.pay_line_id = t.pay_line_id);

        SELECT @inserted = COUNT(CASE WHEN action = N'INSERT' THEN 1 END),
               @updated  = COUNT(CASE WHEN action = N'UPDATE' THEN 1 END)
        FROM @changes;
        EXEC etl.usp_log_step @sync_run_id, 'pay_lines', @staged, @inserted, @updated, @rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- general ledger lines */
CREATE OR ALTER PROCEDURE etl.usp_upsert_gl_lines
    @sync_run_id INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @staged INT, @inserted INT, @updated INT, @rejected INT;
    DECLARE @changes TABLE (action NVARCHAR(10) NOT NULL);

    BEGIN TRY
        SELECT v.*,
               reject_reason = CAST(CASE
                    WHEN v.journal_id IS NULL OR v.line_no IS NULL OR v.account IS NULL OR v.cost_center IS NULL THEN 'MISSING_KEY'
                    WHEN v.amount IS NULL THEN 'BAD_AMOUNT'
                    WHEN v.posting_date IS NULL THEN 'BAD_DATE'
               END AS VARCHAR(40))
        INTO #typed
        FROM stg.gl_line AS s
        CROSS APPLY (SELECT stg_row_id   = s.stg_row_id,
                            journal_id   = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.journal_id)), N'')) AS VARCHAR(30)),
                            line_no      = TRY_CONVERT(INT, NULLIF(LTRIM(RTRIM(s.line_no)), N'')),
                            posting_date = TRY_CONVERT(DATE, NULLIF(LTRIM(RTRIM(s.posting_date)), N''), 23),
                            account      = CAST(NULLIF(LTRIM(RTRIM(s.account)), N'') AS VARCHAR(10)),
                            cost_center  = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.cost_center)), N'')) AS VARCHAR(12)),
                            amount       = TRY_CONVERT(DECIMAL(12, 2), NULLIF(LTRIM(RTRIM(s.amount)), N'')),
                            source       = CAST(UPPER(ISNULL(NULLIF(LTRIM(RTRIM(s.source)), N''), N'MANUAL')) AS VARCHAR(20)),
                            source_ref   = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.source_ref)), N'')) AS VARCHAR(30)),
                            memo         = CAST(NULLIF(LTRIM(RTRIM(s.memo)), N'') AS NVARCHAR(200))) AS v
        WHERE s.sync_run_id = @sync_run_id;
        SET @staged = @@ROWCOUNT;

        WITH versions AS (
            SELECT journal_id, line_no,
                   distinct_versions = COUNT(DISTINCT HASHBYTES('SHA2_256', CONCAT_WS(N'|', posting_date, account, cost_center, amount, source, source_ref, memo)))
            FROM #typed WHERE reject_reason IS NULL GROUP BY journal_id, line_no)
        UPDATE t SET reject_reason = 'CONFLICTING_DUPLICATE'
        FROM #typed AS t JOIN versions AS d ON d.journal_id = t.journal_id AND d.line_no = t.line_no
        WHERE d.distinct_versions > 1 AND t.reject_reason IS NULL;

        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY journal_id, line_no ORDER BY stg_row_id)
                        FROM #typed WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'EXACT_DUPLICATE' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (sync_run_id, source_table, source_key, reason, raw_row)
        SELECT @sync_run_id, 'stg.gl_line', CONCAT(t.journal_id, N'#', t.line_no), t.reject_reason,
               (SELECT x.* FROM stg.gl_line AS x WHERE x.stg_row_id = t.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #typed AS t WHERE t.reject_reason IS NOT NULL AND t.reject_reason <> 'EXACT_DUPLICATE';
        SET @rejected = @@ROWCOUNT;

        UPDATE c
        SET posting_date = t.posting_date, account = t.account, cost_center = t.cost_center, amount = t.amount,
            source = t.source, source_ref = t.source_ref, memo = t.memo,
            last_sync_run_id = @sync_run_id, updated_at = SYSUTCDATETIME()
        OUTPUT N'UPDATE' INTO @changes (action)
        FROM core.gl_line AS c WITH (UPDLOCK, HOLDLOCK)
        JOIN #typed AS t ON t.journal_id = c.journal_id AND t.line_no = c.line_no AND t.reject_reason IS NULL
        WHERE EXISTS (SELECT t.posting_date, t.account, t.cost_center, t.amount, t.source, t.source_ref, t.memo
                      EXCEPT SELECT c.posting_date, c.account, c.cost_center, c.amount, c.source, c.source_ref, c.memo);

        INSERT core.gl_line (journal_id, line_no, posting_date, account, cost_center, amount, source, source_ref, memo, last_sync_run_id)
        OUTPUT N'INSERT' INTO @changes (action)
        SELECT t.journal_id, t.line_no, t.posting_date, t.account, t.cost_center, t.amount, t.source, t.source_ref, t.memo, @sync_run_id
        FROM #typed AS t
        WHERE t.reject_reason IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.gl_line AS c WITH (UPDLOCK, HOLDLOCK)
                          WHERE c.journal_id = t.journal_id AND c.line_no = t.line_no);

        SELECT @inserted = COUNT(CASE WHEN action = N'INSERT' THEN 1 END),
               @updated  = COUNT(CASE WHEN action = N'UPDATE' THEN 1 END)
        FROM @changes;
        EXEC etl.usp_log_step @sync_run_id, 'gl_lines', @staged, @inserted, @updated, @rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- orchestrator
   One transaction around everything. Order matters: reference, employees and payroll workers first, because
   timecards and pay lines are checked against them inside the same transaction. Staging rows for the run are cleared
   on success so staging never grows without bound; on failure they stay for diagnosis. */
CREATE OR ALTER PROCEDURE etl.usp_apply_sync_run
    @sync_run_id INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF NOT EXISTS (SELECT 1 FROM etl.sync_run WHERE sync_run_id = @sync_run_id AND status = 'Running')
        THROW 50002, 'etl.usp_apply_sync_run: the sync run does not exist or is not running.', 1;

    BEGIN TRY
        BEGIN TRANSACTION;
            EXEC etl.usp_upsert_reference   @sync_run_id;
            EXEC etl.usp_upsert_employees   @sync_run_id;
            EXEC etl.usp_upsert_payroll_workers @sync_run_id;
            EXEC etl.usp_upsert_timesheets  @sync_run_id;
            EXEC etl.usp_upsert_pay_runs    @sync_run_id;
            EXEC etl.usp_upsert_pay_lines   @sync_run_id;
            EXEC etl.usp_upsert_gl_lines    @sync_run_id;
            EXEC alloc.usp_allocate_labor   @pay_run_id = NULL;
            EXEC recon.usp_run_reconciliation @sync_run_id;

            DELETE stg.employee        WHERE sync_run_id = @sync_run_id;
            DELETE stg.payroll_worker  WHERE sync_run_id = @sync_run_id;
            DELETE stg.timesheet       WHERE sync_run_id = @sync_run_id;
            DELETE stg.pay_run         WHERE sync_run_id = @sync_run_id;
            DELETE stg.pay_line        WHERE sync_run_id = @sync_run_id;
            DELETE stg.gl_line         WHERE sync_run_id = @sync_run_id;
            DELETE stg.cost_center     WHERE sync_run_id = @sync_run_id;
            DELETE stg.position_budget WHERE sync_run_id = @sync_run_id;
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO
