#Requires -Version 7.2
<#
.SYNOPSIS
    Measures the reconciliation queries with and without their indexes, at a larger employer's volume.

.DESCRIPTION
    Restores the newest backup as a scratch database (WorkforceCost_Plans), scales it with sql/dev/plan_history.sql,
    runs each query twice (with its index, then forced onto the clustered index), and saves the actual plans to
    docs/plans/*.sqlplan (open them in SSMS or Azure Data Studio). Prints logical reads and the main operator for
    docs/execution-plans.md, then drops the scratch database. Never touches the real database.
#>
[CmdletBinding()]
param([string] $PayRun = 'PR-2026-19')
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..' 'ops' 'WorkforceOps.psm1') -Force

$config = Get-WfConfig -RepoRoot (Split-Path -Parent $PSScriptRoot)
$plans = "$($config.Database)_Plans"
$outDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'docs' 'plans'
New-Item -ItemType Directory -Force $outDir | Out-Null

$file = (Invoke-WfQuery -Config $config -Parameters @{ db = $config.Database } -Sql @'
SELECT TOP (1) f = m.physical_device_name FROM msdb.dbo.backupset AS b
JOIN msdb.dbo.backupmediafamily AS m ON m.media_set_id = b.media_set_id
WHERE b.database_name = @db AND b.type = 'D' ORDER BY b.backup_finish_date DESC;
'@).f
if (-not $file) { throw 'No backup found. Run ops/Backup-WorkforceDatabase.ps1 first.' }

$files = Invoke-WfQuery -Config $config -Parameters @{ file = $file } -Sql 'RESTORE FILELISTONLY FROM DISK = @file;'
$dataPath = (Invoke-WfQuery -Config $config -Sql "SELECT p = CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS NVARCHAR(400));").p
$parameters = @{ file = $file; db = $plans }; $moves = @(); $i = 0
foreach ($f in $files) {
    $i++
    $parameters["l$i"] = $f.LogicalName
    $parameters["p$i"] = Join-WfServerPath -Folder $dataPath -File "${plans}_$i.$(if ($f.Type -eq 'L') { 'ldf' } else { 'mdf' })"
    $moves += "MOVE @l$i TO @p$i"
}
$drop = @'
IF DB_ID(@db) IS NOT NULL
BEGIN
    DECLARE @sql NVARCHAR(400) = N'ALTER DATABASE ' + QUOTENAME(@db) + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE ' + QUOTENAME(@db);
    EXEC (@sql);
END
'@
Invoke-WfQuery -Config $config -TimeoutSeconds 3600 -Parameters $parameters -Sql "$drop`nRESTORE DATABASE @db FROM DISK = @file WITH $($moves -join ', '), RECOVERY;" | Out-Null

try {
    $volume = Invoke-WfQuery -Config $config -Database $plans -TimeoutSeconds 3600 `
        -Sql (Get-Content -Raw (Join-Path (Split-Path -Parent $PSScriptRoot) 'sql' 'dev' 'plan_history.sql'))
    Write-Host "Volume: $($volume.pay_lines) pay lines, $($volume.gl_lines) ledger lines, $($volume.pay_runs) pay runs."

    # @r is VARCHAR(20) to match the column. The last case passes the same value as NVARCHAR, the way a careless
    # client (or AddWithValue) does, to show the implicit conversion that turns a seek into a scan.
    $payroll = 'SELECT pl.cost_center, ec.gl_account, amount = SUM(pl.amount) FROM core.pay_line AS pl {0} JOIN ref.earning_code AS ec ON ec.earning_code = pl.earning_code WHERE pl.pay_run_id = {1} GROUP BY pl.cost_center, ec.gl_account;'
    $ledger = "SELECT g.account, g.cost_center, amount = SUM(g.amount) FROM core.gl_line AS g {0} WHERE g.source = 'PAYROLL' AND g.source_ref = {1} GROUP BY g.account, g.cost_center;"
    $queries = [ordered]@{
        'payroll-side-with-index'        = $payroll -f '', '@r'
        'payroll-side-forced-scan'       = $payroll -f 'WITH (INDEX(PK_pay_line))', '@r'
        'payroll-side-nvarchar-parameter' = $payroll -f '', '@run'
        'ledger-side-with-index'         = $ledger -f '', '@r'
        'ledger-side-forced-scan'        = $ledger -f 'WITH (INDEX(PK_gl_line))', '@r'
    }
    $ns = @{ s = 'http://schemas.microsoft.com/sqlserver/2004/07/showplan' }
    foreach ($name in $queries.Keys) {
        Invoke-WfQuery -Config $config -Database $plans -Sql 'CHECKPOINT; DBCC DROPCLEANBUFFERS;' | Out-Null
        $result = Invoke-WfQuery -Config $config -Database $plans -Parameters @{ run = $PayRun } `
            -Sql "DECLARE @r VARCHAR(20) = @run; SET STATISTICS XML ON; $($queries[$name]) SET STATISTICS XML OFF;"
        $planRow = $result | Where-Object { $_.PSObject.Properties.Name -like '*Showplan*' } | Select-Object -First 1
        $xml = [string]($planRow.PSObject.Properties.Value | Select-Object -First 1)
        Set-Content -LiteralPath (Join-Path $outDir "$name.sqlplan") -Value $xml
        $doc = [xml]$xml
        $summary = foreach ($rel in (Select-Xml -Xml $doc -XPath '//s:RelOp[s:IndexScan]' -Namespace $ns).Node) {
            $object = $rel.IndexScan.Object
            if ($object.Table -notin '[pay_line]', '[gl_line]') { continue }
            $counters = @($rel.RunTimeInformation.RunTimeCountersPerThread)
            $reads = ($counters | ForEach-Object { [long]$_.GetAttribute('ActualLogicalReads') } | Measure-Object -Sum).Sum
            $rowsRead = ($counters | ForEach-Object { $v = $_.GetAttribute('ActualRowsRead'); if ($v) { [long]$v } else { [long]$_.GetAttribute('ActualRows') } } | Measure-Object -Sum).Sum
            "$($rel.PhysicalOp) $($object.Table).$($object.Index): $reads logical reads, $rowsRead rows read"
        }
        $time = (Select-Xml -Xml $doc -XPath '//s:QueryTimeStats' -Namespace $ns).Node
        Write-Host ("{0,-32} {1} | {2} ms elapsed, {3} ms CPU" -f $name, ($summary -join '; '), $time.ElapsedTime, $time.CpuTime)
    }
}
finally {
    Invoke-WfQuery -Config $config -Parameters @{ db = $plans } -Sql $drop | Out-Null
}
