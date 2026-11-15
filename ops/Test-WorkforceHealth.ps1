#Requires -Version 7.2
<#
.SYNOPSIS
    Morning health check for the Workforce Cost database. Writes an "All good" or "Needs attention" report.

.DESCRIPTION
    Checks the things an IT team is on the hook for: the server answers, last night's backup exists and was
    restored, the sync ran and did not struggle, indexes and statistics are in shape, and the log and disk have
    room. Each item that needs attention says how to fix it.

    Business exceptions (a payroll-to-ledger variance, an unmapped cost center) are listed as Info: they are
    owned by finance and HR in the exception log, not by IT, so they never turn the IT verdict red.

    Writes reports/health-<timestamp>.md and .json. Exit code 0 = all good, 1 = needs attention,
    2 = the server could not be reached.

.EXAMPLE
    pwsh ./ops/Test-WorkforceHealth.ps1
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 168)][int] $BackupMaxAgeHours = 26,
    [ValidateRange(1, 60)][int] $RestoreTestMaxAgeDays = 8,
    [ValidateRange(1, 168)][int] $SyncMaxAgeHours = 26,
    [ValidateRange(0, 1000)][int] $SyncRetryWarning = 50,
    [ValidateRange(1, 1000000)][int] $MinPageCount = 100,
    [ValidateRange(1, 99)][int] $FragmentationWarning = 30,
    [string] $OutPath
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'WorkforceOps.psm1') -Force

$config = Get-WfConfig
if (-not $OutPath) { $OutPath = $config.ReportPath }
$db = $config.Database
$started = Get-Date
$checks = [System.Collections.Generic.List[object]]::new()

function Format-Age([object] $When) {
    if ($null -eq $When) { return 'never' }
    $span = [datetime]::UtcNow - [datetime]$When
    if ($span.TotalHours -lt 1) { return "$([int]$span.TotalMinutes) min ago" }
    if ($span.TotalDays -lt 2) { return "$([math]::Round($span.TotalHours, 1)) h ago" }
    return "$([math]::Round($span.TotalDays, 1)) days ago"
}

# 1. Reachable at all? If not, there is nothing else to check.
try {
    $server = Invoke-WfQuery -Config $config -Parameters @{ db = $db } -Sql @'
SELECT version = CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(40)), edition = CAST(SERVERPROPERTY('Edition') AS NVARCHAR(80)),
       state = (SELECT state_desc FROM sys.databases WHERE name = @db),
       recovery = (SELECT recovery_model_desc FROM sys.databases WHERE name = @db);
'@
}
catch {
    $checks.Add((New-WfHealthCheck 'SQL Server reachable' Attention "Could not connect to $($config.Instance): $($_.Exception.Message)" 'Check the SQL Server service (or the container: docker compose ps) and the WF_SQL_* settings.'))
    $report = Format-WfHealthReport -Checks $checks -Server $config.Instance -Database $db
    New-Item -ItemType Directory -Force -Path $OutPath | Out-Null
    $report | Set-Content -LiteralPath (Join-Path $OutPath "health-$($started.ToString('yyyyMMdd-HHmm')).md")
    Write-Host $report
    exit 2
}
$checks.Add((New-WfHealthCheck 'SQL Server reachable' Good "SQL Server $($server.version), $($server.edition)."))
if ($server.state -ne 'ONLINE') {
    $checks.Add((New-WfHealthCheck 'Database online' Attention "Database $db is $($server.state ?? 'missing')." 'Bring the database online or restore it from the latest backup (README, Runbook).'))
} else {
    $checks.Add((New-WfHealthCheck 'Database online' Good "$db is online, $($server.recovery) recovery."))
}

if ($server.state -eq 'ONLINE') {
    # 2. Backups and the restore test.
    $backup = Invoke-WfQuery -Config $config -Parameters @{ db = $db } -Sql @'
SELECT TOP (1) finished = backup_finish_date, has_backup_checksums FROM msdb.dbo.backupset
WHERE database_name = @db AND type = 'D' ORDER BY backup_finish_date DESC;
'@
    # msdb times are server-local; the container runs in UTC. On a Windows server set the server to UTC or convert here.
    if (-not $backup -or ([datetime]::UtcNow - [datetime]$backup.finished).TotalHours -gt $BackupMaxAgeHours) {
        $checks.Add((New-WfHealthCheck 'Last full backup' Attention "Last full backup: $(Format-Age $backup.finished)." 'Run ops/Backup-WorkforceDatabase.ps1 and check its scheduled task.'))
    } else {
        $withChecksums = if ($backup.has_backup_checksums) { 'with checksums' } else { 'WITHOUT checksums' }
        $checks.Add((New-WfHealthCheck 'Last full backup' Good "Finished $(Format-Age $backup.finished), $withChecksums."))
    }

    $jobs = Invoke-WfQuery -Config $config -Database $db -Sql @'
SELECT job_name, outcome, finished_at, detail
FROM (SELECT *, rn = ROW_NUMBER() OVER (PARTITION BY job_name ORDER BY job_history_id DESC) FROM ops.job_history) AS j
WHERE rn = 1;
'@
    $restore = $jobs | Where-Object job_name -eq 'RestoreTest'
    if (-not $restore -or $restore.outcome -eq 'Failed' -or ([datetime]::UtcNow - [datetime]$restore.finished_at).TotalDays -gt $RestoreTestMaxAgeDays) {
        $what = if ($restore) { "$($restore.outcome), $(Format-Age $restore.finished_at)" } else { 'never run' }
        $checks.Add((New-WfHealthCheck 'Restore test' Attention "Last restore test: $what." 'Run ops/Backup-WorkforceDatabase.ps1 (it restores every backup it takes) and read the failure detail in ops.job_history.'))
    } else {
        $checks.Add((New-WfHealthCheck 'Restore test' ($restore.outcome -eq 'Succeeded' ? 'Good' : 'Attention') "$($restore.outcome) $(Format-Age $restore.finished_at). $($restore.detail)" 'Rerun the backup outside the sync window.'))
    }

    # 3. The nightly sync.
    $sync = Invoke-WfQuery -Config $config -Database $db -Sql @'
SELECT TOP (1) sync_run_id, status, finished_at, http_retries, token_requests, rows_rejected, message
FROM etl.sync_run ORDER BY sync_run_id DESC;
'@
    if (-not $sync) {
        $checks.Add((New-WfHealthCheck 'Last sync' Attention 'No sync has ever run.' 'Run the WorkforceSync sync command (README, Runbook).'))
    } elseif ($sync.status -ne 'Succeeded') {
        $checks.Add((New-WfHealthCheck 'Last sync' Attention "Run $($sync.sync_run_id) is $($sync.status): $($sync.message)" 'Read the message, fix the cause, run the sync again. A failed run rolled back completely.'))
    } elseif (([datetime]::UtcNow - [datetime]$sync.finished_at).TotalHours -gt $SyncMaxAgeHours) {
        $checks.Add((New-WfHealthCheck 'Last sync' Attention "Last successful sync finished $(Format-Age $sync.finished_at)." 'Check the scheduled task for the sync.'))
    } else {
        $checks.Add((New-WfHealthCheck 'Last sync' Good "Run $($sync.sync_run_id) succeeded $(Format-Age $sync.finished_at)."))
    }
    if ($sync -and $sync.http_retries -gt $SyncRetryWarning) {
        $checks.Add((New-WfHealthCheck 'Source API retries' Attention "$($sync.http_retries) retries in the last run." "The HRIS or payroll API is struggling or throttling. Check the provider status pages; consider a smaller page size."))
    } elseif ($sync) {
        $checks.Add((New-WfHealthCheck 'Source API retries' Good "$($sync.http_retries) retries and $($sync.token_requests) token requests in the last run; all recovered."))
    }

    # 4. Indexes and statistics.
    $fragmented = @(Invoke-WfQuery -Config $config -Database $db -Parameters @{ minpages = $MinPageCount; frag = $FragmentationWarning } -Sql @'
SELECT name = OBJECT_SCHEMA_NAME(ps.object_id) + '.' + OBJECT_NAME(ps.object_id) + '.' + i.name,
       fragmentation = CAST(ps.avg_fragmentation_in_percent AS DECIMAL(5, 1))
FROM sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, 'LIMITED') AS ps
JOIN sys.indexes AS i ON i.object_id = ps.object_id AND i.index_id = ps.index_id
WHERE ps.index_id > 0 AND ps.page_count >= @minpages AND ps.avg_fragmentation_in_percent >= @frag;
'@)
    if ($fragmented.Count -gt 0) {
        $checks.Add((New-WfHealthCheck 'Index fragmentation' Attention "$($fragmented.Count) index(es) over $FragmentationWarning%: $(($fragmented | ForEach-Object { "$($_.name) $($_.fragmentation)%" }) -join ', ')." 'Run ops/Invoke-IndexMaintenance.ps1.'))
    } else {
        $checks.Add((New-WfHealthCheck 'Index fragmentation' Good "No index of $MinPageCount+ pages is over $FragmentationWarning% fragmented."))
    }
    $maintenance = $jobs | Where-Object job_name -eq 'IndexMaintenance'
    $checks.Add((New-WfHealthCheck 'Index maintenance' ($maintenance -and $maintenance.outcome -eq 'Succeeded' ? 'Good' : 'Info') "Last run: $(if ($maintenance) { "$($maintenance.outcome) $(Format-Age $maintenance.finished_at)" } else { 'never' })."))

    $stale = @(Invoke-WfQuery -Config $config -Database $db -Sql @'
SELECT name = OBJECT_SCHEMA_NAME(st.object_id) + '.' + OBJECT_NAME(st.object_id) + '.' + st.name
FROM sys.stats AS st
CROSS APPLY sys.dm_db_stats_properties(st.object_id, st.stats_id) AS sp
WHERE OBJECTPROPERTY(st.object_id, 'IsUserTable') = 1 AND OBJECT_SCHEMA_NAME(st.object_id) <> 'stg'
  AND sp.rows >= 1000 AND sp.modification_counter >= sp.rows * 0.20;
'@)
    if ($stale.Count -gt 0) {
        $checks.Add((New-WfHealthCheck 'Statistics' Attention "$($stale.Count) statistic(s) on tables of 1,000+ rows have 20%+ changed rows." 'Run ops/Invoke-IndexMaintenance.ps1.'))
    } else {
        $checks.Add((New-WfHealthCheck 'Statistics' Good 'No large table has statistics more than 20% out of date.'))
    }

    # 5. Room to grow: log and disk.
    $space = Invoke-WfQuery -Config $config -Database $db -Sql @'
SELECT log_used_percent = CAST(l.used_log_space_in_percent AS DECIMAL(5, 1)),
       disk_free_percent = (SELECT CAST(MIN(100.0 * vs.available_bytes / vs.total_bytes) AS DECIMAL(5, 1))
                            FROM sys.database_files AS f
                            CROSS APPLY sys.dm_os_volume_stats(DB_ID(), f.file_id) AS vs)
FROM sys.dm_db_log_space_usage AS l;
'@
    $checks.Add((New-WfHealthCheck 'Transaction log' ($space.log_used_percent -ge 80 ? 'Attention' : 'Good') "$($space.log_used_percent)% of the log is in use." 'Check for a long-running transaction (sys.dm_tran_active_transactions) and log backups under FULL recovery.'))
    $checks.Add((New-WfHealthCheck 'Disk space' ($space.disk_free_percent -lt 15 ? 'Attention' : 'Good') "$($space.disk_free_percent)% free on the data volume." 'Add space or move old backups off the server.'))

    # 6. Business exceptions: listed for awareness, owned outside IT.
    $open = @(Invoke-WfQuery -Config $config -Database $db -Sql @'
SELECT exception_type, owner_role, items = COUNT(*) FROM recon.v_open_exceptions GROUP BY exception_type, owner_role ORDER BY exception_type;
'@)
    $summary = if ($open.Count -eq 0) { 'None open.' } else { ($open | ForEach-Object { "$($_.items) $($_.exception_type) ($($_.owner_role))" }) -join '; ' }
    $checks.Add((New-WfHealthCheck 'Open exceptions (owned by finance and HR)' Info $summary))
}

$verdict = Get-WfHealthVerdict -Checks $checks
$report = Format-WfHealthReport -Checks $checks -Server $config.Instance -Database $db -At $started
New-Item -ItemType Directory -Force -Path $OutPath | Out-Null
$base = Join-Path $OutPath "health-$($started.ToString('yyyyMMdd-HHmm'))"
$report | Set-Content -LiteralPath "$base.md"
[pscustomobject]@{ verdict = $verdict; checkedAt = $started.ToString('o'); checks = $checks } |
    ConvertTo-Json -Depth 4 | Set-Content -LiteralPath "$base.json"
try {
    Write-WfJobHistory -Config $config -JobName HealthCheck -StartedAt $started -Outcome ($verdict -eq 'All good' ? 'Succeeded' : 'Warning') -Detail $verdict
} catch {
    Write-Warning "Could not record the health check: $($_.Exception.Message)"
}
Write-Host $report
Write-Host "Report: $base.md"
exit ($verdict -eq 'All good' ? 0 : 1)
