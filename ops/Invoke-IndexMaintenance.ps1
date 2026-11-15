#Requires -Version 7.2
<#
.SYNOPSIS
    Weekly index and statistics upkeep for the Workforce Cost database.

.DESCRIPTION
    Indexes: fragmentation between -ReorganizeAt and -RebuildAt percent is reorganized (always online, can be
    stopped safely); above -RebuildAt is rebuilt (ONLINE = ON where the edition allows it). Indexes smaller than
    -MinPageCount pages are skipped: fragmentation in a tiny index costs nothing and the number is noise.

    Statistics: any statistic whose rows changed by more than -StatsChangeShare since its last update is updated
    WITH FULLSCAN at this size. Rebuilt indexes already have fresh statistics and are not updated twice.

    -WhatIf lists the work without doing it. Every action and the outcome go to ops.job_history.

.EXAMPLE
    pwsh ./ops/Invoke-IndexMaintenance.ps1 -WhatIf
.EXAMPLE
    pwsh ./ops/Invoke-IndexMaintenance.ps1 -MinPageCount 1          # small demo database: include tiny indexes
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(1, 99)][int] $ReorganizeAt = 5,
    [ValidateRange(1, 99)][int] $RebuildAt = 30,
    [ValidateRange(1, 1000000)][int] $MinPageCount = 100,
    [ValidateRange(0.0, 1.0)][double] $StatsChangeShare = 0.10
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'WorkforceOps.psm1') -Force
if ($ReorganizeAt -ge $RebuildAt) { throw '-ReorganizeAt must be lower than -RebuildAt.' }

$config = Get-WfConfig
$started = Get-Date
$actions = [System.Collections.Generic.List[string]]::new()
$planned = 0   # counted even under -WhatIf, so a dry run reports what it would have done

try {
    $online = (Invoke-WfQuery -Config $config -Sql "SELECT e = CAST(SERVERPROPERTY('EngineEdition') AS INT);").e -eq 3   # 3 = Enterprise or Developer

    $indexes = Invoke-WfQuery -Config $config -Database $config.Database -Parameters @{ minpages = $MinPageCount } -Sql @'
SELECT schema_name = s.name, table_name = o.name, index_name = i.name,
       fragmentation = CAST(ps.avg_fragmentation_in_percent AS DECIMAL(5, 1)), ps.page_count
FROM sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, 'LIMITED') AS ps
JOIN sys.indexes AS i ON i.object_id = ps.object_id AND i.index_id = ps.index_id
JOIN sys.objects AS o ON o.object_id = ps.object_id
JOIN sys.schemas AS s ON s.schema_id = o.schema_id
WHERE ps.index_id > 0 AND ps.alloc_unit_type_desc = 'IN_ROW_DATA' AND o.is_ms_shipped = 0
  AND s.name <> 'stg'   -- staging is emptied after every run; maintaining it is wasted work
  AND ps.page_count >= @minpages
ORDER BY ps.avg_fragmentation_in_percent DESC;
'@
    $rebuilt = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($ix in $indexes) {
        $name = "$($ix.schema_name).$($ix.table_name).$($ix.index_name)"
        $operation = if ($ix.fragmentation -ge $RebuildAt) { 'REBUILD' } elseif ($ix.fragmentation -ge $ReorganizeAt) { 'REORGANIZE' } else { $null }
        if (-not $operation) { continue }
        $planned++
        $with = if ($operation -eq 'REBUILD' -and $online) { ' WITH (ONLINE = ON)' } else { '' }
        if ($PSCmdlet.ShouldProcess($name, "$operation ($($ix.fragmentation)% fragmented, $($ix.page_count) pages)")) {
            # Names come from the catalog and are QUOTENAME'd inside SQL; nothing user-typed reaches the DDL.
            Invoke-WfQuery -Config $config -Database $config.Database -TimeoutSeconds 7200 `
                -Parameters @{ s = $ix.schema_name; t = $ix.table_name; i = $ix.index_name } -Sql @"
DECLARE @sql NVARCHAR(800) = N'ALTER INDEX ' + QUOTENAME(@i) + N' ON ' + QUOTENAME(@s) + N'.' + QUOTENAME(@t) + N' $operation$with;';
EXEC (@sql);
"@ | Out-Null
            if ($operation -eq 'REBUILD') { [void] $rebuilt.Add($name) }
            $actions.Add("$operation $name ($($ix.fragmentation)%)")
        }
    }

    $stats = Invoke-WfQuery -Config $config -Database $config.Database -Parameters @{ share = $StatsChangeShare } -Sql @'
SELECT schema_name = s.name, table_name = o.name, stats_name = st.name,
       sp.rows, sp.modification_counter, sp.last_updated
FROM sys.stats AS st
JOIN sys.objects AS o ON o.object_id = st.object_id
JOIN sys.schemas AS s ON s.schema_id = o.schema_id
CROSS APPLY sys.dm_db_stats_properties(st.object_id, st.stats_id) AS sp
WHERE o.is_ms_shipped = 0 AND o.type = 'U' AND s.name <> 'stg'
  AND sp.modification_counter > 0
  AND sp.modification_counter >= sp.rows * @share;
'@
    foreach ($st in $stats) {
        $name = "$($st.schema_name).$($st.table_name).$($st.stats_name)"
        if ($rebuilt.Contains($name)) { continue }
        $planned++
        if ($PSCmdlet.ShouldProcess($name, "UPDATE STATISTICS ($($st.modification_counter) of $($st.rows) rows changed)")) {
            Invoke-WfQuery -Config $config -Database $config.Database -TimeoutSeconds 7200 `
                -Parameters @{ s = $st.schema_name; t = $st.table_name; n = $st.stats_name } -Sql @'
DECLARE @sql NVARCHAR(800) = N'UPDATE STATISTICS ' + QUOTENAME(@s) + N'.' + QUOTENAME(@t) + N' ' + QUOTENAME(@n) + N' WITH FULLSCAN;';
EXEC (@sql);
'@ | Out-Null
            $actions.Add("UPDATE STATISTICS $name")
        }
    }

    $checked = @($indexes).Count
    $detail = if ($WhatIfPreference) {
        "Dry run (-WhatIf): checked $checked index(es); $planned change(s) listed above, nothing was changed."
    } elseif ($actions.Count -eq 0) {
        "Checked $checked index(es) of $MinPageCount+ pages and all statistics; nothing needed work."
    } else {
        "Checked $checked index(es). " + ($actions -join '; ')
    }
    if (-not $WhatIfPreference) {
        Write-WfJobHistory -Config $config -JobName IndexMaintenance -StartedAt $started -Outcome Succeeded -Detail $detail
    }
    Write-Host "Index maintenance: $detail"
    exit 0
}
catch {
    $message = "Index maintenance failed: $($_.Exception.Message)"
    Write-Error $message -ErrorAction Continue
    try { Write-WfJobHistory -Config $config -JobName IndexMaintenance -StartedAt $started -Outcome Failed -Detail $message } catch { Write-Warning "Could not record the failure: $($_.Exception.Message)" }
    exit 1
}
