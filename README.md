# Workforce Cost to Ledger

![License: All rights reserved](https://img.shields.io/badge/license-all%20rights%20reserved-lightgrey.svg)

**What does our workforce actually cost by department and location, and does payroll match the ledger?**

<!-- portfolio:glance -->
**At a glance**

**Try it live:** [Workforce view from a real run (static snapshot)](https://andreakcook.github.io/workforce-cost-to-ledger/view/index.html)  
**Stack:** C# · SQL Server · T-SQL · PowerShell  
**Tests:** 65 passing  
**More solutions:** [andreakcook.github.io](https://andreakcook.github.io)
<!-- /portfolio:glance -->

## The problem

**What happens today.** Labor is usually the biggest line in the budget, and the number depends on who you ask. The HRIS counts people and positions, the payroll provider counts dollars paid, and the finance system counts what was booked. When leadership asks what one department at one location really costs to staff, the answer takes days and comes with caveats.

**The question to ask.** "When leadership asks what one department at one location costs to staff, how long does it take to answer, and whose number is it?"

**What this does about it.** A C# service pulls the HRIS and the payroll provider's APIs into an on-premises SQL Server with the ledger, T-SQL places every dollar on a department and location and ties it to the ledger to the cent, and everything that does not line up becomes a short list with an owner.

Each system does its own job well, and the problems start where one hands off to the next. A new hire is active in the HRIS before payroll has set them up. An approved raise reaches the HRIS but not payroll. A new cost center opens in the HRIS before finance adds it to the map. A payroll journal is keyed by hand and comes in short. It's a normal result of three good systems each owning part of the picture.

This repo answers the question for a three-location employer: five departments, hourly and salaried staff, a seasonal peak, and 13 biweekly pay runs from May to October 2026. Modeled on real finance and operations work. Sample data throughout, so client information stays private.

**Where else this fits.** Any employer that runs an HRIS, a payroll provider and a finance system side by side: growing businesses, multi-site service companies, healthcare and clinics, recreation and sports facilities, community organizations and nonprofits. The labels are settings, so the same solution says Location and Department for a company, Branch and Program for a nonprofit, or Clinic and Service line for a clinic group.

## How it works

```mermaid
flowchart LR
  subgraph cloud["Cloud systems (mocked)"]
    HRIS["HRIS API<br/>employees, positions, rates"]
    PAY["Payroll provider API<br/>workers, timecards, pay runs"]
  end
  subgraph onprem["On-premises (SQL Server in a container)"]
    FIN["Finance files<br/>ledger, cost center map, position budget"]
    SYNC["WorkforceSync (C#)<br/>OAuth 2.0, retries, run log"]
    DB[("WorkforceCost database<br/>stg > core > alloc > recon > wf")]
    OPS["PowerShell ops<br/>backup + restore test, index upkeep, health check"]
  end
  HRIS --> SYNC
  PAY --> SYNC
  FIN --> SYNC
  SYNC --> DB
  OPS --> DB
  DB --> VIEW["Workforce view<br/>(HTML from a real run)"]
```

1. **Read.** `WorkforceSync` signs in to the HRIS and the payroll provider separately with OAuth 2.0 client credentials, pages through every collection, refreshes tokens before they expire, and rides out 429s and 503s with exponential backoff. It reads finance's ledger, cost center map and position budget from a file share.
2. **Land.** Everything is bulk-copied into `stg` tables as text, tagged with the sync run. A bad value never stops a run; it gets judged in the next step.
3. **Apply.** One stored procedure opens one transaction: typed, validated upserts for every source (bad rows are kept with a reason), then labor allocation, then reconciliation. Any error rolls back all of it, and the run log still records why. Running the same sync twice changes nothing the second time.
4. **Check.** Payroll is compared with the ledger by pay run, account and cost center. The HRIS and payroll are compared person by person on employee number and pay rate. Overtime spikes, pay after a termination date and unmapped cost centers are raised too. Every item has an owner and a next step.
5. **Run it like a system.** PowerShell takes a nightly backup and proves it by restoring it, keeps indexes and statistics in shape, and writes a morning "All good / Needs attention" report.

More detail: [docs/architecture.md](docs/architecture.md). Choices and trade-offs: [docs/decisions.md](docs/decisions.md).

## What you'll see

Screenshots of the [workforce view](view/index.html), generated from a real run on SQL Server 2022. There is no live database link: the page is a static snapshot of one run. Run it yourself with the steps below.

| | |
| --- | --- |
| ![What is working](docs/images/01-wins.png) | ![Labor cost by department and location](docs/images/02-labor-cost.png) |
| **What is working.** The page leads with what is in good shape: people in step across the HRIS and payroll, pay runs that tie to the ledger, overtime easing once open seats were filled. | **Labor cost by department and location.** Loaded cost, with location administration spread across departments by a written-down rule. |
| ![Overtime and vacancies](docs/images/03-overtime-vacancy.png) | ![The run log](docs/images/05-run-log.png) |
| **Overtime and vacancies, side by side.** Three open seats at one location through the busy season, the overtime that covered them, and how fast it eased. | **How the run went.** Row counts per step, retries and tokens, and the PowerShell jobs, from the run log an IT team reads in the morning. |

![Payroll against the ledger, and the items for a person](docs/images/04-payroll-to-ledger.png)

### What the checks find (all planted in the sample data)

| What happened | What the check reports | Owner |
| --- | --- | --- |
| A payroll journal was keyed $1,240.00 short | Payroll and ledger differ for one pay run, one account, one cost center | Payroll and finance |
| A new cost center opened in the HRIS before finance mapped it | $12,919.50 in pay that cannot be placed on a department yet | Finance |
| Three seats open at one location through the busy season | Four overtime spikes, each over 10% of hourly hours | Department manager and HR |
| A timecard was paid for a week after the person's HRIS termination date | Paid after leaving, with the timecard and pay run | HR |
| A new hire is active in the HRIS but not set up in payroll | In the HRIS, not in payroll yet | HR and payroll |
| A temporary worker was paid with no HRIS record | In payroll, not in the HRIS, with what was paid | HR |
| An approved raise is in the HRIS but not in payroll | Pay rates differ: 15.75 against 15.00 | HR and payroll |
| A timecard arrived with negative hours | Held back with reason `BAD_HOURS`, never loaded | System owner |

Every expected figure comes from [data/expected.json](data/expected.json), which the generator computes independently of the SQL. The tests compare the database with that file.

## The C# sync service

| File | What it shows |
| --- | --- |
| [`Sources/ClientCredentialsTokenProvider.cs`](src/WorkforceSync/Sources/ClientCredentialsTokenProvider.cs) | OAuth 2.0 client credentials (`client_secret_basic`), one shared token refreshed ahead of expiry, a semaphore so concurrent callers share one refresh, and a 401 handler that replaces a rejected token once |
| [`Sources/RetryHandler.cs`](src/WorkforceSync/Sources/RetryHandler.cs) | Exponential backoff with jitter, `Retry-After` honored, a per-attempt timeout, no retries on 4xx or on caller cancellation |
| [`Sources/SourceClients.cs`](src/WorkforceSync/Sources/SourceClients.cs) | Paged readers for each system, typed records that tolerate missing fields, one handler chain per system |
| [`Data/StagingWriter.cs`](src/WorkforceSync/Data/StagingWriter.cs) | `SqlBulkCopy` into staging, required finance columns checked by name before anything loads |
| [`Data/SyncRepository.cs`](src/WorkforceSync/Data/SyncRepository.cs) | Typed parameters only, run log start and finish, every SQL statement in a stored procedure |
| [`SyncRunner.cs`](src/WorkforceSync/SyncRunner.cs) | One run: read, stage, apply, and record the outcome whether it worked or not |
| [`src/MockSystems`](src/MockSystems/Program.cs) | The mock HRIS and payroll provider: separate credentials and tokens per system, paging, and injected 429s and 503s |

## The T-SQL

| File | What it shows |
| --- | --- |
| [`01_schemas_and_reference.sql`](sql/01_schemas_and_reference.sql) | Schemas by layer, the cost center map, earning codes to ledger accounts, settings that survive a redeploy |
| [`02_staging.sql`](sql/02_staging.sql) | One text-only staging table per source |
| [`03_core_and_logs.sql`](sql/03_core_and_logs.sql) | Typed core tables with keys and `CHECK` constraints, persisted computed columns, the run log, an `AFTER UPDATE, DELETE` audit trigger on employees |
| [`04_etl_procedures.sql`](sql/04_etl_procedures.sql) | Upserts with `TRY_CONVERT` validation, duplicate detection with `HASHBYTES`, change detection with `EXCEPT`, `UPDLOCK, HOLDLOCK`, `TRY/CATCH` with `XACT_ABORT` and `THROW`, one orchestrating transaction |
| [`05_allocation.sql`](sql/05_allocation.sql) | Shared costs spread by paid-hours share, rounding remainders placed so every pool ties to the cent, a tie-out that refuses to commit if anything is off |
| [`06_reconciliation.sql`](sql/06_reconciliation.sql) | `FULL OUTER JOIN` payroll-to-ledger comparison, HRIS-to-payroll matching, the exception log with owners |
| [`07_workforce_views.sql`](sql/07_workforce_views.sql) | Labor cost, overtime, vacancy, utilization and a staffing pace check |
| [`08_indexes.sql`](sql/08_indexes.sql) | Covering and filtered indexes, each named for the query it serves |
| [`09_security.sql`](sql/09_security.sql) | Three least-privilege roles: sync, reader, operations |

## PowerShell operations

| Script | What it does |
| --- | --- |
| [`Backup-WorkforceDatabase.ps1`](ops/Backup-WorkforceDatabase.ps1) | Full backup `WITH CHECKSUM`, `RESTORE VERIFYONLY`, then a real restore test: restore as a copy, `DBCC CHECKDB`, compare row counts, drop the copy. Retention with `-WhatIf` |
| [`Invoke-IndexMaintenance.ps1`](ops/Invoke-IndexMaintenance.ps1) | Reorganize or rebuild by fragmentation, `ONLINE = ON` where the edition allows, statistics updated by share of changed rows, `-WhatIf` dry run |
| [`Test-WorkforceHealth.ps1`](ops/Test-WorkforceHealth.ps1) | Server, backup age, restore test, last sync and its retries, fragmentation, statistics, log and disk space. Writes an "All good" or "Needs attention" report with a fix for each item ([sample](reports/sample-health-report.md)) |
| [`WorkforceOps.psm1`](ops/WorkforceOps.psm1) | Shared helpers: settings from the environment, parameterized SQL through `Microsoft.Data.SqlClient`, job history |

Every job writes to `ops.job_history`, which the health check reads.

## Execution plans and indexing

Measured on SQL Server 2022 with the sample scaled to **1,475,474 pay lines** (20 years of pay runs, `sql/dev/plan_history.sql`), from the actual plans saved in [docs/plans](docs/plans):

| Query, one pay run | Plan | Logical reads | Rows read |
| --- | --- | --- | --- |
| Payroll side, with `IX_pay_line_run_cc` | Index Seek | **6** | 101 |
| Payroll side, forced onto the clustered index | Clustered Index Scan | 21,024 | 1,475,474 |
| Payroll side, pay run passed as `nvarchar` | Clustered Index Scan | 21,024 | 1,475,474 |
| Ledger side, with `IX_gl_line_payroll` | Index Seek | **2** | 17 |
| Ledger side, forced onto the clustered index | Clustered Index Scan | 158 | 9,922 |

The third row is the lesson: passing a `varchar` key as `nvarchar` (what `AddWithValue` does with a .NET string) makes SQL Server convert every row, and the index is ignored. The sync service declares every parameter's type. More in [docs/execution-plans.md](docs/execution-plans.md).

## Evaluation and guardrails

- **Every figure is checked against an independent answer.** The generator writes `data/expected.json` with the planted findings and totals; 13 SQL tests assert the database reaches exactly those, no more and no fewer.
- **Money never disappears.** Allocation refuses to commit unless allocated wages equal pay lines for every pay run, to the cent. Rows missing from a later export are never deleted. A rejected row is kept with its raw record and a reason.
- **All or nothing.** One transaction around every upsert, allocation and reconciliation. The test suite forces a failure late in a run and proves nothing changed, then proves the next run applies the change once, with an audit row.
- **Idempotent.** Running the same sync twice inserts and updates nothing the second time (tested, and shown in the run log).
- **Nothing is guessed.** Unmapped cost centers are reported, not placed. Conflicting duplicates are both rejected. The staffing forecast is a trailing average and says so.
- **Secrets stay out of the repo.** Credentials come from environment variables or a local `.env` (gitignored). Error messages name the client id, never the secret (tested).
- **Least privilege.** The sync role can write staging and run three procedures. Readers see views only.
- **Proved backups.** A backup counts only after it has been restored and checked.

## Runbook

For the IT team that runs it. Commands are run from the repo root.

**First-time setup**
1. Install .NET 10, PowerShell 7, and the SqlServer module (`Install-Module SqlServer -Scope CurrentUser`). For the local stand-in server, install Docker Desktop.
2. Copy `.env.example` to `.env` and fill in the passwords and client secrets. On a server, set the same names as environment variables or in a secrets store instead.
3. `docker compose up -d`, then `dotnet run --project src/WorkforceSync -- deploy` to create the database. Deploying again is safe; it is how upgrades ship.

**Nightly schedule** (Windows Task Scheduler or SQL Server Agent, in this order)
1. 1:00 `dotnet WorkforceSync.dll sync`. Exit code 0 = success, 1 = failed (the run log has the reason, and nothing was half-applied).
2. 2:00 `pwsh ops/Backup-WorkforceDatabase.ps1` (after the sync, so the restore test is not racing it).
3. Sunday 3:00 `pwsh ops/Invoke-IndexMaintenance.ps1`.
4. 6:30 `pwsh ops/Test-WorkforceHealth.ps1`. Exit code 1 means a report in `reports/` needs a look; each item says how to fix it.

Example task: `Register-ScheduledTask -TaskName "Workforce health" -Trigger (New-ScheduledTaskTrigger -Daily -At 6:30am) -Action (New-ScheduledTaskAction -Execute "pwsh" -Argument "-File C:\workforce\ops\Test-WorkforceHealth.ps1")`

**When the health check says "Needs attention"**
- *Last sync failed:* read `etl.sync_run.message`, fix the cause (expired client secret, finance file renamed), run the sync again. A failed run rolled back completely, so there is nothing to clean up.
- *HRIS or payroll API retries high:* the provider is throttling or degraded. Check its status page. The sync recovers on its own unless every attempt fails.
- *Backup or restore test failed:* read `ops.job_history.detail`. Do not delete older backups until a new one restores cleanly.
- *Fragmentation or statistics:* run the index maintenance script now.

**Restore the database**
`RESTORE DATABASE WorkforceCost FROM DISK = '<newest .bak>' WITH REPLACE, CHECKSUM;` then run the health check. Every nightly backup has already been restored once by the restore test.

**Rotate a client secret**
Issue the new secret in the HRIS or payroll admin console, update `Hris__ClientSecret` or `Payroll__ClientSecret`, run one sync, then retire the old secret.

**Moving to a client's systems**
Point `Hris:BaseUrl`, `Payroll:BaseUrl` and `Finance:Folder` at theirs, map their field names in `SourceClients.cs` if they differ, set the labels in `appsettings.json`, and load their cost center map. The SQL does not change.

## Try it yourself

```bash
python3 scripts/generate_sample_data.py --check     # the sample data matches its generator
docker compose up -d                                # SQL Server 2022 (needs .env)
dotnet test                                         # 41 tests: unit, API and SQL (SQL ones need WF_TEST_SQL)
pwsh ops/Invoke-OpsTests.ps1                        # 24 Pester tests
dotnet run --project src/WorkforceSync -- deploy
dotnet run --project src/MockSystems &              # the mock HRIS and payroll provider on :5080
dotnet run --project src/WorkforceSync -- sync
pwsh ops/Backup-WorkforceDatabase.ps1; pwsh ops/Test-WorkforceHealth.ps1
dotnet run --project src/WorkforceSync -- export    # writes view/results.js; open view/index.html
```

## Status

**Working demo, tested end to end on sample data.** What that means, plainly:

- Ran on SQL Server 2022 Developer edition in a Linux container on a Mac, standing in for an on-premises Windows server. The SQL, the C# and the PowerShell are the same on Windows; the scheduling examples above are written for Windows but have not been run there.
- The HRIS and the payroll provider are mocks shaped like typical vendor APIs (OAuth 2.0 client credentials, paged JSON). A real provider will have its own field names, and some require a client certificate as well as a secret. Connecting to one means mapping fields in one file and adding the certificate to the handler.
- Loaded cost uses labeled assumptions for taxes and benefits (`ref.setting`), not a payroll tax calculation.
- The staffing forecast is a trailing average, not a prediction model.
- The workforce view is a static page built from one run, not a live dashboard. A Power BI report could read the same `wf` views.

## Taking it to production

Sample data modeled on how an HRIS, a payroll provider and a finance system run side by side. A rollout would add:

- The employer's own HRIS and payroll provider in place of the mocks, with field names mapped in one file and a client certificate where the provider requires one
- The same change history on pay lines, payroll workers and ledger lines that employee records have today
- A Power BI report reading the same views in place of the static page
- Scheduling on the on-premises Windows server, through Task Scheduler or SQL Server Agent
- The maintained Microsoft package for retries in place of the hand-written handler

Choices and trade-offs: [docs/decisions.md](docs/decisions.md).

## What's in this repo

```
data/          sample data from scripts/generate_sample_data.py, and expected.json
src/           MockSystems (mock HRIS + payroll provider), WorkforceSync (the sync service)
sql/           the database, in deploy order; sql/dev holds the plan-test volume script
ops/           PowerShell operations scripts and their Pester tests
tests/         xUnit tests: unit, API and SQL
view/          the workforce view and the results of one run
docs/          architecture, decisions, execution plans, screenshots
reports/       a sample health report
```

Built by Andrea K. Cook. Modeled on real finance and operations work. Sample data throughout, so client information stays private.
