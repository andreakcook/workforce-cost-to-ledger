/* dev/plan_history.sql  Volume for the execution-plan comparison (docs/execution-plans.md). Never deployed:
   the deployer reads only the top level of the sql folder. Run against a scratch copy restored from a backup, never the real database.

   Scales the sample to a larger employer's history: 25 copies of every payroll worker and 20 years of biweekly
   pay runs (520 runs), about 760,000 pay lines and the matching ledger lines. Set-based, one statement per table. */
SET NOCOUNT ON;
IF DB_NAME() NOT LIKE '%[_]Plans'
    THROW 50100, 'plan_history.sql runs only in a scratch database whose name ends in _Plans.', 1;

DECLARE @copies INT = 25, @years INT = 20;

WITH n AS (SELECT TOP (@years * 26) k = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_objects)
INSERT core.pay_run (pay_run_id, period_start, period_end, pay_date, status, last_sync_run_id)
SELECT CONCAT('H', FORMAT(n.k, '0000')), DATEADD(DAY, -14 * n.k, '2026-04-26'), DATEADD(DAY, -14 * n.k + 13, '2026-04-26'),
       DATEADD(DAY, -14 * n.k + 19, '2026-04-26'), 'Paid', 0
FROM n;

WITH c AS (SELECT TOP (@copies) c = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_objects)
INSERT core.payroll_worker (worker_id, employee_number, first_name, last_name, pay_type, pay_rate, home_cost_center, hire_date, termination_date, status, last_sync_run_id)
SELECT CONCAT(w.worker_id, '-', c.c), NULL, w.first_name, w.last_name, w.pay_type, w.pay_rate, w.home_cost_center, '2006-01-01', NULL, 'Active', 0
FROM core.payroll_worker AS w CROSS JOIN c;

/* Each history pay run reuses a real pay run's lines (round robin), once per worker copy. */
WITH runs AS (SELECT pay_run_id, rn = ROW_NUMBER() OVER (ORDER BY pay_run_id) FROM core.pay_run WHERE pay_run_id LIKE 'PR-%'),
     hist AS (SELECT pay_run_id, k = CAST(SUBSTRING(pay_run_id, 2, 4) AS INT) FROM core.pay_run WHERE pay_run_id LIKE 'H%'),
     c AS (SELECT TOP (@copies) c = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_objects)
INSERT core.pay_line (pay_line_id, pay_run_id, worker_id, cost_center, earning_code, hours, amount, last_sync_run_id)
SELECT CONCAT(h.pay_run_id, '-', pl.worker_id, '-', c.c, '-', pl.earning_code), h.pay_run_id, CONCAT(pl.worker_id, '-', c.c),
       pl.cost_center, pl.earning_code, pl.hours, pl.amount, 0
FROM hist AS h
JOIN runs AS r ON r.rn = (h.k % 13) + 1
JOIN core.pay_line AS pl ON pl.pay_run_id = r.pay_run_id
CROSS JOIN c;

INSERT core.gl_line (journal_id, line_no, posting_date, account, cost_center, amount, source, source_ref, memo, last_sync_run_id)
SELECT CONCAT('JE-', p.pay_run_id), ROW_NUMBER() OVER (PARTITION BY p.pay_run_id ORDER BY ec.gl_account, p.cost_center),
       r.pay_date, ec.gl_account, p.cost_center, SUM(p.amount), 'PAYROLL', p.pay_run_id, 'History', 0
FROM core.pay_line AS p
JOIN ref.earning_code AS ec ON ec.earning_code = p.earning_code
JOIN core.pay_run AS r ON r.pay_run_id = p.pay_run_id
WHERE p.pay_run_id LIKE 'H%'
GROUP BY p.pay_run_id, r.pay_date, ec.gl_account, p.cost_center;

UPDATE STATISTICS core.pay_line WITH FULLSCAN;
UPDATE STATISTICS core.gl_line WITH FULLSCAN;
SELECT pay_lines = (SELECT COUNT_BIG(*) FROM core.pay_line), gl_lines = (SELECT COUNT_BIG(*) FROM core.gl_line),
       pay_runs = (SELECT COUNT(*) FROM core.pay_run);
