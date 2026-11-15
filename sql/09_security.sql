/* 09  Least privilege: three roles, one per job. Logins and passwords are never in this repo;
   the deploy step maps a login to a role only when its name is supplied (see docs/runbook in README).

   wf_sync     the sync service: write to staging, run the ETL procedures, read nothing else
   wf_reader   leaders' reports: read the workforce and reconciliation views only, no pay lines by name
   wf_ops      the PowerShell operations scripts: record job history and read server state */

IF DATABASE_PRINCIPAL_ID('wf_sync') IS NULL   CREATE ROLE wf_sync;
IF DATABASE_PRINCIPAL_ID('wf_reader') IS NULL CREATE ROLE wf_reader;
IF DATABASE_PRINCIPAL_ID('wf_ops') IS NULL    CREATE ROLE wf_ops;
GO
GRANT INSERT ON SCHEMA::stg TO wf_sync;
GRANT EXECUTE ON OBJECT::etl.usp_start_sync_run TO wf_sync;
GRANT EXECUTE ON OBJECT::etl.usp_apply_sync_run TO wf_sync;
GRANT EXECUTE ON OBJECT::etl.usp_finish_sync_run TO wf_sync;
GRANT SELECT ON OBJECT::etl.sync_run TO wf_sync;

GRANT SELECT ON SCHEMA::wf TO wf_reader;
GRANT SELECT ON OBJECT::recon.v_open_exceptions TO wf_reader;
GRANT SELECT ON OBJECT::recon.v_agreed_totals TO wf_reader;
GRANT SELECT ON OBJECT::ref.cost_center TO wf_reader;

GRANT INSERT, SELECT ON OBJECT::ops.job_history TO wf_ops;
GRANT SELECT ON OBJECT::etl.sync_run TO wf_ops;
GRANT SELECT ON OBJECT::recon.v_open_exceptions TO wf_ops;
GRANT VIEW DATABASE STATE TO wf_ops;
GO
