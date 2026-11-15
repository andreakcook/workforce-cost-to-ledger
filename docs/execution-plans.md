# Execution plans

## How this was measured

`scripts/Measure-ExecutionPlans.ps1` restores the newest backup as a scratch database, scales it with `sql/dev/plan_history.sql` (25 copies of every payroll worker, 20 years of biweekly pay runs), clears the buffer cache before each query, and saves the actual plan (`SET STATISTICS XML ON`). Logical reads and rows read come from the plan's runtime counters. The scratch database is dropped at the end; the real one is never touched.

Volume: **1,475,474 pay lines, 9,922 ledger lines, 533 pay runs.** SQL Server 2022 Developer edition.

## Results, one pay run

| Query | Plan | Logical reads | Rows read | Plan file |
| --- | --- | --- | --- | --- |
| Payroll side, with `IX_pay_line_run_cc` | Index Seek | **6** | 101 | [payroll-side-with-index.sqlplan](plans/payroll-side-with-index.sqlplan) |
| Payroll side, forced onto `PK_pay_line` | Clustered Index Scan | 21,024 | 1,475,474 | [payroll-side-forced-scan.sqlplan](plans/payroll-side-forced-scan.sqlplan) |
| Payroll side, pay run passed as `nvarchar` | Clustered Index Scan | 21,024 | 1,475,474 | [payroll-side-nvarchar-parameter.sqlplan](plans/payroll-side-nvarchar-parameter.sqlplan) |
| Ledger side, with `IX_gl_line_payroll` | Index Seek | **2** | 17 | [ledger-side-with-index.sqlplan](plans/ledger-side-with-index.sqlplan) |
| Ledger side, forced onto `PK_gl_line` | Clustered Index Scan | 158 | 9,922 | [ledger-side-forced-scan.sqlplan](plans/ledger-side-forced-scan.sqlplan) |

Open the `.sqlplan` files in SQL Server Management Studio or Azure Data Studio to see the graphical plans.

## What the numbers say

- **The covering index does its job.** `IX_pay_line_run_cc` is keyed on `(pay_run_id, cost_center, earning_code)` and includes `hours`, `amount` and `worker_id`, so one pay run is a seek that reads only that run's lines: 6 pages instead of 21,024, about 3,500 times less I/O. The reconciliation, the overtime check and allocation all filter by pay run, so they all benefit.
- **Data types decide whether an index is usable.** The third row is the same query and the same index, but the pay run id arrives as `nvarchar` while the column is `varchar`. SQL Server converts every row's value to compare it (`CONVERT_IMPLICIT` in the plan), and the seek becomes a full scan. This happens easily from .NET: `SqlParameterCollection.AddWithValue` with a C# string sends `nvarchar`. The sync service declares every parameter's type (`SqlDbType.VarChar`, length included), so it never hits this.
- **The ledger side is small but follows the same rule.** `IX_gl_line_payroll` leads with `source` then `source_ref`, so "payroll journals for this pay run" is two pages.

## Other indexes and why they exist

| Index | Serves |
| --- | --- |
| `IX_timesheet_worker_week` | The paid-after-termination check and one person's timecard history |
| `IX_employee_position` | Vacancy: "who holds this position on this date" |
| `IX_payroll_worker_employee_number` (filtered: not null) | HRIS-to-payroll matching by employee number |
| `IX_exception_log_open` (filtered: unresolved) | The work list only ever reads open items |
| `CIX_labor_cost_run` | Allocation output read and rewritten by pay run |

## Upkeep

`ops/Invoke-IndexMaintenance.ps1` reorganizes between 5% and 30% fragmentation, rebuilds above 30% (online on Enterprise and Developer), skips indexes under 100 pages (fragmentation there costs nothing), skips staging (emptied after every run), and updates statistics once 10% of a table's rows have changed.
