/* 07  The workforce views leaders read. Every number here traces to pay lines that tie to the ledger.

   wf.v_labor_cost            labor cost by month, department and site (direct, allocated and unmapped)
   wf.v_overtime_trend        overtime hours and share by pay run, department and site
   wf.v_vacancy               budgeted positions with no active holder, at the end of each pay period
   wf.v_utilization           paid hours against budgeted hours, by pay run, department and site
   wf.v_staffing_forecast     a simple pace check: recent paid hours turned into FTEs, against the budget.
                              A trailing average, labeled as one. Not a prediction model. */

CREATE OR ALTER VIEW wf.v_labor_cost
AS
SELECT r.pay_month,
       a.site_code,
       site_name    = COALESCE(s.site_name, N'Not mapped yet'),
       a.dept_code,
       dept_name = COALESCE(p.dept_name, N'Not mapped yet'),
       a.basis,
       hours          = SUM(a.hours),
       overtime_hours = SUM(a.overtime_hours),
       wages          = SUM(a.wages),
       overtime_wages = SUM(a.overtime_wages),
       loaded_cost    = SUM(a.loaded_cost)
FROM alloc.labor_cost AS a
JOIN core.pay_run AS r ON r.pay_run_id = a.pay_run_id
OUTER APPLY (SELECT TOP (1) site_name FROM ref.cost_center WHERE site_code = a.site_code) AS s
OUTER APPLY (SELECT TOP (1) dept_name FROM ref.cost_center WHERE dept_code = a.dept_code) AS p
GROUP BY r.pay_month, a.site_code, s.site_name, a.dept_code, p.dept_name, a.basis;
GO

CREATE OR ALTER VIEW wf.v_overtime_trend
AS
SELECT r.pay_run_id, r.pay_date, r.pay_month,
       pl.cost_center,
       dept_code = COALESCE(cc.dept_code, 'UNMAPPED'),
       site_code    = COALESCE(cc.site_code, 'UNMAPPED'),
       hourly_hours   = SUM(CASE WHEN pl.earning_code <> 'SAL' THEN pl.hours ELSE 0 END),
       overtime_hours = SUM(CASE WHEN ec.is_overtime = 1 THEN pl.hours ELSE 0 END),
       overtime_wages = SUM(CASE WHEN ec.is_overtime = 1 THEN pl.amount ELSE 0 END),
       overtime_share = SUM(CASE WHEN ec.is_overtime = 1 THEN pl.hours ELSE 0 END)
                        / NULLIF(SUM(CASE WHEN pl.earning_code <> 'SAL' THEN pl.hours ELSE 0 END), 0)
FROM core.pay_line AS pl
JOIN core.pay_run AS r ON r.pay_run_id = pl.pay_run_id
JOIN ref.earning_code AS ec ON ec.earning_code = pl.earning_code
LEFT JOIN ref.cost_center AS cc ON cc.cost_center = pl.cost_center
GROUP BY r.pay_run_id, r.pay_date, r.pay_month, pl.cost_center, cc.dept_code, cc.site_code;
GO

CREATE OR ALTER VIEW wf.v_vacancy
AS
SELECT as_of = r.period_end, r.pay_run_id,
       pb.cost_center, cc.dept_code, cc.site_code,
       budgeted_positions = COUNT(*),
       filled_positions   = COUNT(h.employee_id),
       vacant_positions   = COUNT(*) - COUNT(h.employee_id),
       budgeted_fte       = SUM(pb.budgeted_fte),
       vacant_fte         = SUM(CASE WHEN h.employee_id IS NULL THEN pb.budgeted_fte ELSE 0 END)
FROM core.pay_run AS r
JOIN ref.position_budget AS pb
     ON pb.effective_from <= r.period_end AND (pb.effective_to IS NULL OR pb.effective_to >= r.period_end)
LEFT JOIN ref.cost_center AS cc ON cc.cost_center = pb.cost_center
OUTER APPLY (SELECT TOP (1) e.employee_id
             FROM core.employee AS e
             WHERE e.position_id = pb.position_id
               AND e.hire_date <= r.period_end
               AND (e.termination_date IS NULL OR e.termination_date >= r.period_end)) AS h
GROUP BY r.period_end, r.pay_run_id, pb.cost_center, cc.dept_code, cc.site_code;
GO

CREATE OR ALTER VIEW wf.v_utilization
AS
WITH paid AS (
    SELECT pay_run_id, cost_center, paid_hours = SUM(hours)
    FROM core.pay_line
    GROUP BY pay_run_id, cost_center),
budget AS (
    SELECT r.pay_run_id, pb.cost_center,
           budgeted_hours = SUM(pb.budgeted_fte) * ref.fn_setting('hours_per_fte_pay_run')
    FROM core.pay_run AS r
    JOIN ref.position_budget AS pb
         ON pb.effective_from <= r.period_end AND (pb.effective_to IS NULL OR pb.effective_to >= r.period_end)
    GROUP BY r.pay_run_id, pb.cost_center)
SELECT b.pay_run_id, r.pay_date, b.cost_center, cc.dept_code, cc.site_code,
       paid_hours     = ISNULL(p.paid_hours, 0),
       budgeted_hours = b.budgeted_hours,
       utilization    = ISNULL(p.paid_hours, 0) / NULLIF(b.budgeted_hours, 0)
FROM budget AS b
JOIN core.pay_run AS r ON r.pay_run_id = b.pay_run_id
JOIN ref.cost_center AS cc ON cc.cost_center = b.cost_center
LEFT JOIN paid AS p ON p.pay_run_id = b.pay_run_id AND p.cost_center = b.cost_center;
GO

CREATE OR ALTER VIEW wf.v_staffing_forecast
AS
WITH recent AS (
    SELECT TOP (CAST(ref.fn_setting('forecast_trailing_runs') AS INT)) pay_run_id, period_end
    FROM core.pay_run
    ORDER BY pay_date DESC),
pace AS (
    SELECT pl.cost_center, avg_paid_hours = SUM(pl.hours) / (SELECT COUNT(*) FROM recent)
    FROM core.pay_line AS pl
    WHERE pl.pay_run_id IN (SELECT pay_run_id FROM recent)
    GROUP BY pl.cost_center),
latest AS (SELECT as_of = MAX(period_end) FROM recent),
budget AS (
    SELECT pb.cost_center, budgeted_fte = SUM(pb.budgeted_fte)
    FROM ref.position_budget AS pb
    CROSS JOIN latest AS l
    WHERE pb.effective_from <= l.as_of AND (pb.effective_to IS NULL OR pb.effective_to >= l.as_of)
    GROUP BY pb.cost_center)
SELECT cc.cost_center, cc.dept_code, cc.dept_name, cc.site_code, cc.site_name,
       method          = N'Trailing average of the last ' + CAST(CAST(ref.fn_setting('forecast_trailing_runs') AS INT) AS NVARCHAR(4))
                         + N' pay runs. Not a prediction model.',
       avg_paid_hours  = CAST(ISNULL(p.avg_paid_hours, 0) AS DECIMAL(10, 2)),
       fte_at_pace     = CAST(ISNULL(p.avg_paid_hours, 0) / ref.fn_setting('hours_per_fte_pay_run') AS DECIMAL(6, 2)),
       budgeted_fte    = ISNULL(b.budgeted_fte, 0),
       fte_gap         = CAST(ISNULL(p.avg_paid_hours, 0) / ref.fn_setting('hours_per_fte_pay_run') - ISNULL(b.budgeted_fte, 0) AS DECIMAL(6, 2))
FROM ref.cost_center AS cc
LEFT JOIN pace AS p ON p.cost_center = cc.cost_center
LEFT JOIN budget AS b ON b.cost_center = cc.cost_center
WHERE p.cost_center IS NOT NULL OR b.cost_center IS NOT NULL;
GO
