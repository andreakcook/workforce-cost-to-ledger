#Requires -Version 7.2
<#
.SYNOPSIS
    Nightly full backup of the Workforce Cost database, proved by restoring it.

.DESCRIPTION
    1. Counts rows in the key tables, then takes a full backup WITH CHECKSUM.
    2. RESTORE VERIFYONLY reads the whole file back and checks every page checksum.
    3. Restore test: restores the file as a separate database, runs DBCC CHECKDB on the copy, compares row
       counts with step 1, then drops the copy. A backup nobody has restored is a hope, not a backup.
       Running CHECKDB on the restored copy also checks integrity without loading the live database.
    4. Only after a clean restore test: removes backup files older than -RetentionDays from WF_BACKUP_HOST_PATH,
       always keeping the newest. An unproven backup never causes an older, proven one to be deleted.
    5. Writes both jobs to ops.job_history, which the health check reads.

    Exit code 0 = backup and restore test passed; 1 = something failed (the scheduler should alert).

.EXAMPLE
    pwsh ./ops/Backup-WorkforceDatabase.ps1
.EXAMPLE
    pwsh ./ops/Backup-WorkforceDatabase.ps1 -RetentionDays 30 -WhatIf     # show what retention would delete
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(1, 365)][int] $RetentionDays = 14,
    [switch] $SkipRestoreTest,
    # SQL Server Express cannot compress backups; use this switch there.
    [switch] $NoCompression
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'WorkforceOps.psm1') -Force

$config = Get-WfConfig
$db = $config.Database
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd_HHmmss')
$file = Join-WfServerPath -Folder $config.BackupPath -File "${db}_FULL_$stamp.bak"
$testDb = "${db}_RestoreTest"
$exitCode = 0
$restoreProven = $false

$countSql = @'
SELECT table_name = s.name + '.' + t.name, row_count = SUM(p.rows)
FROM sys.tables AS t
JOIN sys.schemas AS s ON s.schema_id = t.schema_id
JOIN sys.partitions AS p ON p.object_id = t.object_id AND p.index_id IN (0, 1)
WHERE s.name IN ('core', 'ref', 'alloc', 'recon', 'etl')
GROUP BY s.name, t.name
ORDER BY 1;
'@

# ------------------------------------------------------------------ 1-2. backup and verify
$backupStarted = Get-Date
try {
    $before = Invoke-WfQuery -Config $config -Database $db -Sql $countSql
    $options = if ($NoCompression) { 'CHECKSUM, INIT' } else { 'CHECKSUM, INIT, COMPRESSION' }
    # BACKUP and RESTORE accept variables for the database name and file, so nothing is string-built from input.
    Invoke-WfQuery -Config $config -TimeoutSeconds 3600 -Parameters @{ db = $db; file = $file } -Sql @"
BACKUP DATABASE @db TO DISK = @file WITH $options, NAME = N'Workforce Cost nightly full';
RESTORE VERIFYONLY FROM DISK = @file WITH CHECKSUM;
"@ | Out-Null
    $size = Invoke-WfQuery -Config $config -Parameters @{ db = $db } -Sql @'
SELECT TOP (1) mb = CAST(compressed_backup_size / 1048576.0 AS DECIMAL(10, 2))
FROM msdb.dbo.backupset WHERE database_name = @db AND type = 'D' ORDER BY backup_finish_date DESC;
'@
    $detail = "Full backup $file ($($size.mb) MB), checksum verified."
    Write-WfJobHistory -Config $config -JobName Backup -StartedAt $backupStarted -Outcome Succeeded -Detail $detail
    Write-Host "Backup: $detail"
}
catch {
    $message = "Backup failed: $($_.Exception.Message)"
    Write-Error $message -ErrorAction Continue
    try { Write-WfJobHistory -Config $config -JobName Backup -StartedAt $backupStarted -Outcome Failed -Detail $message } catch { Write-Warning "Could not record the failure: $($_.Exception.Message)" }
    exit 1
}

# ------------------------------------------------------------------ 3. restore test
if (-not $SkipRestoreTest) {
    $restoreStarted = Get-Date
    try {
        $files = Invoke-WfQuery -Config $config -Parameters @{ file = $file } -Sql 'RESTORE FILELISTONLY FROM DISK = @file;'
        $dataPath = (Invoke-WfQuery -Config $config -Sql "SELECT p = CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS NVARCHAR(400));").p
        $moves = @(); $parameters = @{ file = $file; testdb = $testDb }; $i = 0
        foreach ($f in $files) {
            $i++
            $extension = if ($f.Type -eq 'L') { 'ldf' } else { 'mdf' }
            $parameters["logical$i"] = $f.LogicalName
            $parameters["physical$i"] = Join-WfServerPath -Folder $dataPath -File "${testDb}_$i.$extension"
            $moves += "MOVE @logical$i TO @physical$i"
        }
        Invoke-WfQuery -Config $config -TimeoutSeconds 3600 -Parameters $parameters -Sql @"
IF DB_ID(@testdb) IS NOT NULL
BEGIN
    DECLARE @drop NVARCHAR(400) = N'ALTER DATABASE ' + QUOTENAME(@testdb) + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE ' + QUOTENAME(@testdb);
    EXEC (@drop);
END
RESTORE DATABASE @testdb FROM DISK = @file WITH $($moves -join ', '), CHECKSUM, RECOVERY;
"@ | Out-Null

        $check = Invoke-WfQuery -Config $config -Messages -TimeoutSeconds 3600 -Parameters @{ testdb = $testDb } -Sql @'
DECLARE @sql NVARCHAR(400) = N'DBCC CHECKDB (' + QUOTENAME(@testdb) + N') WITH NO_INFOMSGS, ALL_ERRORMSGS;';
EXEC (@sql);
'@
        if ($check.Messages.Count -gt 0) { throw "DBCC CHECKDB reported: $($check.Messages -join ' ')" }

        $after = Invoke-WfQuery -Config $config -Database $testDb -Sql $countSql
        $differences = Compare-Object -ReferenceObject $before -DifferenceObject $after -Property table_name, row_count
        Invoke-WfQuery -Config $config -Parameters @{ testdb = $testDb } -Sql @'
DECLARE @drop NVARCHAR(400) = N'ALTER DATABASE ' + QUOTENAME(@testdb) + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE ' + QUOTENAME(@testdb);
EXEC (@drop);
'@ | Out-Null

        $tables = @($before).Count
        $rows = ($before | Measure-Object -Property row_count -Sum).Sum
        if ($differences) {
            # The live database changed between the count and the backup (a sync was running). Worth a look, not a failure.
            $detail = "Restored and CHECKDB clean, but $(@($differences).Count / 2) table(s) changed during the backup window. Run again outside the sync window."
            Write-WfJobHistory -Config $config -JobName RestoreTest -StartedAt $restoreStarted -Outcome Warning -Detail $detail
            Write-Warning "Restore test: $detail"
        } else {
            $detail = "Restored $file as $testDb, DBCC CHECKDB clean, $tables tables and $rows rows match. Copy dropped."
            Write-WfJobHistory -Config $config -JobName RestoreTest -StartedAt $restoreStarted -Outcome Succeeded -Detail $detail
            Write-Host "Restore test: $detail"
            $restoreProven = $true
        }
    }
    catch {
        $message = "Restore test failed: $($_.Exception.Message)"
        Write-Error $message -ErrorAction Continue
        try { Write-WfJobHistory -Config $config -JobName RestoreTest -StartedAt $restoreStarted -Outcome Failed -Detail $message } catch { Write-Warning "Could not record the failure: $($_.Exception.Message)" }
        $exitCode = 1
    }
}

# ------------------------------------------------------------------ 4. retention
if (-not $restoreProven) {
    Write-Warning 'Retention skipped: tonight''s backup has not passed a restore test, so every older backup is kept.'
} elseif ($config.BackupHostPath -and (Test-Path -LiteralPath $config.BackupHostPath)) {
    $all = @(Get-ChildItem -LiteralPath $config.BackupHostPath -Filter "${db}_FULL_*.bak" | Sort-Object LastWriteTime -Descending)
    $cutoff = (Get-Date).AddDays(-$RetentionDays)
    foreach ($old in ($all | Select-Object -Skip 1 | Where-Object LastWriteTime -lt $cutoff)) {
        if ($PSCmdlet.ShouldProcess($old.FullName, "Remove backup older than $RetentionDays days")) {
            Remove-Item -LiteralPath $old.FullName
            Write-Host "Retention: removed $($old.Name)"
        }
    }
} elseif ($config.BackupHostPath) {
    Write-Warning "WF_BACKUP_HOST_PATH '$($config.BackupHostPath)' does not exist; retention cleanup skipped."
}

exit $exitCode
