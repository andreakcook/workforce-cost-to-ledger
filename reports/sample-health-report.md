# Workforce Cost database health: All good

Server `127.0.0.1,14333`, database `WorkforceCost`, checked 2026-11-14 18:30.

## All checks

| Check | Status | Detail |
| --- | --- | --- |
| SQL Server reachable | Good | SQL Server 16.0.4325.4, Developer Edition (64-bit). |
| Database online | Good | WorkforceCost is online, FULL recovery. |
| Last full backup | Good | Finished 0 min ago, with checksums. |
| Restore test | Good | Succeeded 0 min ago. Restored /var/opt/mssql/backup/WorkforceCost_FULL_20261114_233012.bak as WorkforceCost_RestoreTest, DBCC CHECKDB clean, 17 tables and 4706 rows match. Copy dropped. |
| Last sync | Good | Run 2 succeeded 0 min ago. |
| Source API retries | Good | 8 retries and 2 token requests in the last run; all recovered. |
| Index fragmentation | Good | No index of 100+ pages is over 30% fragmented. |
| Index maintenance | Good | Last run: Succeeded 0 min ago. |
| Statistics | Good | No large table has statistics more than 20% out of date. |
| Transaction log | Good | 10.3% of the log is in use. |
| Disk space | Good | 94.2% free on the data volume. |
| Open exceptions (owned by finance and HR) | Info | 1 IN_HRIS_NOT_PAYROLL (HR and payroll); 1 IN_PAYROLL_NOT_HRIS (HR); 4 OVERTIME_SPIKE (Department manager and HR); 1 PAID_AFTER_TERMINATION (HR (HRIS owner)); 1 PAYROLL_LEDGER_VARIANCE (Payroll and finance); 1 RATE_MISMATCH (HR and payroll); 1 REJECTED_ROW (System owner); 1 UNMAPPED_COST_CENTER (Finance) |

