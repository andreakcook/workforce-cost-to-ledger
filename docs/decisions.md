# Decisions

Each one: what was chosen, what else was on the table, and why.

## Three systems, linked by employee number

**Chosen:** the HRIS and the payroll provider are separate sources with separate ids, linked only by the employee number payroll stores.
**Alternatives:** one combined HRIS-and-payroll feed.
**Why:** most employers run them separately, and the gaps between them (a new hire not in payroll yet, a raise not applied) are real, common and worth catching. A combined feed would hide exactly the thing leaders need to see.

## Sample data shaped like real data

**Chosen:** a generator writes the same shapes the real systems export, with planted findings and an `expected.json` computed independently of the SQL.
**Why:** moving to a client is then a configuration change (base URLs, file folder, labels, field mapping), not a rebuild. The tests check the database against an answer the SQL did not produce.

## Labels are settings; the database stays neutral

**Chosen:** the database says `site` and `dept`. What people see (Location, Branch, Clinic; Department, Program, Service line) comes from `Labels` in `appsettings.json`.
**Why:** the same solution serves a company, a clinic group or a nonprofit without touching the SQL.

## A console app on a schedule, not a hosted service

**Chosen:** `WorkforceSync` is a console app run by Task Scheduler or SQL Server Agent.
**Alternatives:** a Windows service, Azure Functions, SSIS.
**Why:** a nightly batch does not need to stay running. Exit codes are what schedulers understand. It runs on-premises next to the database, which is the point. SSIS would work but is harder to test and to read in a code review.

## Retry policy written out, not imported

**Chosen:** a small hand-written `RetryHandler` (backoff with jitter, `Retry-After`, per-attempt timeout).
**Alternative:** `Microsoft.Extensions.Http.Resilience` (Polly).
**Why:** in a demo, every rule is visible and unit-tested in one file. In a client rollout I would use the Microsoft package: same behavior, maintained by someone else, with circuit breaking included.

## Stage as text, judge in SQL

**Chosen:** every staged column is text; typing and validation happen in the procedures with `TRY_CONVERT`.
**Why:** a bad value becomes a reason on one row instead of a failed run, and the raw record is kept for the owner. The client stays simple and the rules live in one place.

## UPDATE + INSERT instead of MERGE for core tables

**Chosen:** `UPDATE` where values changed (compared with `EXCEPT`, which treats NULLs as equal), then `INSERT` new keys, under `UPDLOCK, HOLDLOCK`. `MERGE` is used only for small reference lists.
**Why:** clearer counts, no MERGE edge cases on large tables, and the second run of the same data changes nothing.

## One transaction around the whole apply

**Chosen:** `etl.usp_apply_sync_run` owns one transaction; inner procedures join it.
**Why:** HRIS, payroll and finance land together or not at all, so no report ever shows payroll from tonight against a ledger from last night. Tested by forcing a failure late in a run.

## Allocation driver: paid hours

**Chosen:** shared location costs are spread by each department's share of paid hours in the same pay run.
**Alternatives:** headcount, square footage, revenue.
**Why:** paid hours are in every pay run and need no extra data. The driver is one CTE, so a client can change it.

## Backups count only after a restore

**Chosen:** the backup script restores every backup as a copy and runs `DBCC CHECKDB` on it.
**Why:** a backup nobody has restored is a hope. Checking integrity on the copy also keeps that load off the live database.

## What the audit trail covers, and what it does not yet

**Chosen:** every change to an HRIS employee record is kept (old and new values, which sync, who), and every sync run is logged with who ran it. Pay lines, payroll workers and ledger lines are updated in place and carry the sync run that last changed them.
**Why, and the gap:** employee changes are where HRIS accuracy questions start, so they get full history first. A restated ledger or payroll amount, though, replaces the old value, so the evidence of an earlier variance is gone once it is corrected. A client rollout should add the same audit trigger to `core.pay_line`, `core.payroll_worker` and `core.gl_line`, or use system-versioned temporal tables, before anyone relies on it for an audit.

## Housekeeping deletes

Three things are deleted on purpose, none of them a record of what happened: staging rows after a run has been applied (a failed run's rows are kept for diagnosis), the allocation output, which is rebuilt from pay lines on every run, and backup files past retention, only after tonight's backup has passed a restore test. No HRIS, payroll or ledger row is ever deleted.

## The staffing forecast is a pace check

**Chosen:** a trailing average of recent paid hours turned into FTEs, compared with the budget, labeled as such.
**Why:** it is honest about what it is, easy to explain, and a useful prompt for a staffing conversation. A seasonal model would need more history than the sample has.

## A static view, not a live dashboard

**Chosen:** the exporter writes the `wf` and `recon` views to `view/results.js`, and a static page renders them.
**Why:** no database exposed to the internet and no hosting cost for a portfolio piece. A Power BI report can read the same views in a client rollout.
