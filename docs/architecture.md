# Architecture

## The shape

Three systems each own part of the workforce picture. The solution brings them together on a server the client controls, and keeps every system as the source of truth for what it owns.

| System | Owns | How it is read |
| --- | --- | --- |
| HRIS (cloud) | Who works here: employee number, position, department and location, approved pay rate, hire and termination dates | REST API, OAuth 2.0 client credentials, paged |
| Payroll provider (cloud) | Who was paid: its own worker ids, timecards, pay runs, earnings lines | REST API, its own OAuth 2.0 client, paged |
| Finance system (on-premises) | What was booked: the general ledger, the cost center map, the position budget | Exports on a file share |

```mermaid
flowchart TB
  subgraph cloud["Cloud"]
    HRIS["HRIS API<br/>/hris/v1/employees"]
    PAY["Payroll provider API<br/>/payroll/v1/workers, timecards,<br/>pay-runs, pay-runs/{id}/lines"]
  end

  subgraph onprem["On-premises network"]
    SHARE["File share<br/>gl_labor.csv, cost_centers.csv,<br/>position_budget.csv"]
    subgraph sync["WorkforceSync (.NET 10 console, scheduled)"]
      TOK["Token provider per system<br/>(client credentials, refresh ahead)"]
      RETRY["Retry handler<br/>(backoff, Retry-After, timeouts)"]
      STAGE["StagingWriter<br/>(SqlBulkCopy)"]
    end
    subgraph sql["SQL Server 2022"]
      STG["stg: text, tagged by run"]
      CORE["core: typed, keyed, audited"]
      ALLOC["alloc: cost by department and location"]
      RECON["recon: payroll vs ledger,<br/>HRIS vs payroll, exception log"]
      WF["wf: labor cost, overtime, vacancy,<br/>utilization, pace check"]
      OPSDB["etl.sync_run, ops.job_history"]
    end
    PS["PowerShell ops<br/>backup + restore test, index upkeep, health"]
  end

  VIEW["Workforce view (static HTML)<br/>or a Power BI report on wf views"]

  HRIS -- "HTTPS + bearer token" --> RETRY
  PAY -- "HTTPS + bearer token" --> RETRY
  TOK -.-> RETRY
  SHARE --> STAGE
  RETRY --> STAGE
  STAGE --> STG
  STG -- "etl.usp_apply_sync_run<br/>(one transaction)" --> CORE
  CORE --> ALLOC --> RECON
  CORE --> WF
  ALLOC --> WF
  PS --> sql
  WF --> VIEW
  RECON --> VIEW
```

## Cloud to on-premises

The sync service runs inside the client's network, next to SQL Server, and only makes outbound HTTPS calls to the two cloud APIs. Nothing in the cloud connects in. That keeps the firewall conversation short: one outbound rule per provider, no inbound ports, no VPN. Finance's exports never leave the building.

## One run, step by step

1. `etl.usp_start_sync_run` opens a run log row.
2. The service reads the HRIS, then the payroll provider, then the finance files. Each API has its own credentials and token; a token from one is refused by the other.
3. `StagingWriter` bulk-copies everything into `stg` as text, tagged with the run id.
4. `etl.usp_apply_sync_run` opens one transaction and calls, in order: reference data (cost center map, position budget), HRIS employees, payroll workers, timecards, pay runs, pay lines, ledger lines; then `alloc.usp_allocate_labor`; then `recon.usp_run_reconciliation`. Staging rows for the run are deleted on success and kept on failure.
5. `etl.usp_finish_sync_run` records the outcome with pages read, HTTP retries and token requests, whether the run worked or not.

## Linking people across systems

The HRIS and the payroll provider each have their own id for a person. The only link is the employee number the payroll provider stores on its worker record. It is deliberately not a foreign key: a worker paid before (or without) an HRIS record must still load, because they were paid. The reconciliation reports both directions of mismatch, and rate differences for people who match.

## Allocation

Direct cost centers belong to their department at their location. Location administration (a shared cost center) is spread across that location's departments by their share of paid hours in the same pay run. Rounding remainders go to the largest share, so each pool is spread exactly. Unmapped cost centers are kept in an `UNMAPPED` row and raised for finance; nothing is guessed.

## Security

- Secrets: environment variables or a secrets store; `.env` only on a developer machine, gitignored.
- SQL roles: `wf_sync` (insert staging, execute three procedures), `wf_reader` (views only), `wf_ops` (job history and server state).
- Every query from C# and PowerShell is parameterized with declared types. The few DDL statements that cannot take parameters (database names, index names) validate the name and wrap it in `QUOTENAME`.
- Read Committed Snapshot is on, so reports and the health check never block the sync and the sync never blocks them.

## What would change in production

- Run the sync as a Windows service account (gMSA) with Windows authentication to SQL Server, instead of a SQL login.
- Keep client secrets in a secrets store (Windows Credential Manager, Azure Key Vault) rather than environment variables.
- Use `Microsoft.Extensions.Http.Resilience` for the retry policy (see decisions).
- Add log backups under FULL recovery for point-in-time restore.
