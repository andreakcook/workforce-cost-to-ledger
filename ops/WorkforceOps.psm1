#Requires -Version 7.2
<#
.SYNOPSIS
    Shared helpers for the Workforce Cost database operations scripts.

.DESCRIPTION
    Settings come from environment variables (or a local .env file, which never overrides a variable that
    is already set). SQL runs through Microsoft.Data.SqlClient with real parameters, never string-built
    values. The SqlServer module supplies that library: Install-Module SqlServer -Scope CurrentUser.
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Import-WfDotEnv {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    foreach ($raw in Get-Content -LiteralPath $Path) {
        $line = $raw.Trim()
        if ($line.Length -eq 0 -or $line.StartsWith('#')) { continue }
        $at = $line.IndexOf('=')
        if ($at -le 0) { continue }
        $key = $line.Substring(0, $at).Trim()
        $value = $line.Substring($at + 1).Trim().Trim('"')
        if ($null -eq [Environment]::GetEnvironmentVariable($key)) {
            [Environment]::SetEnvironmentVariable($key, $value)
        }
    }
}

function Test-WfSafeName {
    <# Database names go into DDL that cannot take parameters, so they must be plain identifiers. #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Name)
    return $Name -match '^[A-Za-z][A-Za-z0-9_]{0,99}$'
}

function Get-WfConfig {
    [CmdletBinding()]
    param([string] $RepoRoot = (Split-Path -Parent $PSScriptRoot))
    Import-WfDotEnv -Path (Join-Path $RepoRoot '.env')
    $config = [pscustomobject]@{
        Instance       = $env:WF_SQL_INSTANCE
        Database       = if ($env:WF_SQL_DATABASE) { $env:WF_SQL_DATABASE } else { 'WorkforceCost' }
        User           = $env:WF_SQL_USER
        Password       = $env:WF_SQL_PASSWORD
        BackupPath     = if ($env:WF_BACKUP_PATH) { $env:WF_BACKUP_PATH } else { '/var/opt/mssql/backup' }
        BackupHostPath = if ($env:WF_BACKUP_HOST_PATH) { [IO.Path]::GetFullPath($env:WF_BACKUP_HOST_PATH, $RepoRoot) } else { $null }
        ReportPath     = Join-Path $RepoRoot 'reports'
    }
    if ([string]::IsNullOrWhiteSpace($config.Instance)) { throw 'WF_SQL_INSTANCE is not set. See .env.example.' }
    if (-not (Test-WfSafeName $config.Database)) { throw "WF_SQL_DATABASE '$($config.Database)' must be letters, digits and underscores." }
    return $config
}

function Import-WfSqlClient {
    if ('Microsoft.Data.SqlClient.SqlConnection' -as [type]) { return }
    if (-not (Get-Module -ListAvailable -Name SqlServer)) {
        throw 'The SqlServer PowerShell module is required: Install-Module SqlServer -Scope CurrentUser'
    }
    Import-Module SqlServer -ErrorAction Stop | Out-Null
}

function New-WfConnectionString {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] $Config, [string] $Database = 'master')
    Import-WfSqlClient
    $builder = [Microsoft.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $builder['Data Source'] = $Config.Instance
    $builder['Initial Catalog'] = $Database
    $builder['Encrypt'] = $true
    # The container uses a self-signed certificate. On a domain server, install a trusted certificate and set this to false.
    $builder['Trust Server Certificate'] = $true
    $builder['Application Name'] = 'WorkforceOps'
    if ([string]::IsNullOrWhiteSpace($Config.User)) {
        $builder['Integrated Security'] = $true
    } else {
        $builder['User ID'] = $Config.User
        $builder['Password'] = $Config.Password
    }
    return $builder.ConnectionString
}

function Invoke-WfQuery {
    <#
    .SYNOPSIS
        Runs one SQL batch with real parameters. Returns rows as objects; -Messages also returns PRINT and DBCC output.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Config,
        [Parameter(Mandatory)][string] $Sql,
        [hashtable] $Parameters = @{},
        [string] $Database = 'master',
        [int] $TimeoutSeconds = 600,
        [switch] $Messages
    )
    Import-WfSqlClient   # load the SqlClient library before the type is first used
    $connection = [Microsoft.Data.SqlClient.SqlConnection]::new((New-WfConnectionString -Config $Config -Database $Database))
    $info = [System.Collections.Generic.List[string]]::new()
    $connection.add_InfoMessage({ param($s, $e) $info.Add($e.Message) })
    try {
        $connection.Open()
        $command = $connection.CreateCommand()
        $command.CommandText = $Sql
        $command.CommandTimeout = $TimeoutSeconds
        foreach ($key in $Parameters.Keys) {
            $value = $Parameters[$key]
            [void] $command.Parameters.AddWithValue("@$key", $(if ($null -eq $value) { [DBNull]::Value } else { $value }))
        }
        $reader = $command.ExecuteReader()
        $rows = [System.Collections.Generic.List[object]]::new()
        do {
            while ($reader.Read()) {
                $row = [ordered]@{}
                for ($i = 0; $i -lt $reader.FieldCount; $i++) {
                    $row[$reader.GetName($i)] = if ($reader.IsDBNull($i)) { $null } else { $reader.GetValue($i) }
                }
                $rows.Add([pscustomobject]$row)
            }
        } while ($reader.NextResult())
        $reader.Dispose()
        if ($Messages) { return [pscustomobject]@{ Rows = $rows.ToArray(); Messages = $info.ToArray() } }
        return $rows.ToArray()
    }
    finally {
        $connection.Dispose()
    }
}

function Join-WfServerPath {
    <# Joins a folder and file name the way the SQL Server host expects: / for Linux, \ for Windows. #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Folder, [Parameter(Mandatory)][string] $File)
    $separator = if ($Folder -match '^[A-Za-z]:\\|^\\\\') { '\' } else { '/' }
    return $Folder.TrimEnd('/', '\') + $separator + $File
}

function Write-WfJobHistory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Config,
        [Parameter(Mandatory)][ValidateSet('Backup', 'RestoreTest', 'IndexMaintenance', 'HealthCheck')][string] $JobName,
        [Parameter(Mandatory)][datetime] $StartedAt,
        [Parameter(Mandatory)][ValidateSet('Succeeded', 'Failed', 'Warning')][string] $Outcome,
        [string] $Detail = ''
    )
    if ($Detail.Length -gt 4000) { $Detail = $Detail.Substring(0, 4000) }
    Invoke-WfQuery -Config $Config -Database $Config.Database -Sql @'
INSERT ops.job_history (job_name, started_at, finished_at, outcome, detail)
VALUES (@job, @started, SYSUTCDATETIME(), @outcome, @detail);
'@ -Parameters @{ job = $JobName; started = $StartedAt.ToUniversalTime(); outcome = $Outcome; detail = $Detail } | Out-Null
}

function New-WfHealthCheck {
    <# One line of the health report. Status: Good, Attention or Info (Info never changes the verdict). #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][ValidateSet('Good', 'Attention', 'Info')][string] $Status,
        [Parameter(Mandatory)][string] $Detail,
        [string] $Fix = ''
    )
    return [pscustomobject]@{ Name = $Name; Status = $Status; Detail = $Detail; Fix = $Fix }
}

function Get-WfHealthVerdict {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Checks)
    $attention = @($Checks | Where-Object Status -eq 'Attention').Count
    if ($attention -eq 0) { return 'All good' }
    return "Needs attention ($attention)"
}

function Format-WfHealthReport {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Checks,
        [Parameter(Mandatory)][string] $Server,
        [Parameter(Mandatory)][string] $Database,
        [datetime] $At = (Get-Date)
    )
    $verdict = Get-WfHealthVerdict -Checks $Checks
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("# Workforce Cost database health: $verdict")
    $lines.Add('')
    $lines.Add("Server ``$Server``, database ``$Database``, checked $($At.ToString('yyyy-MM-dd HH:mm')).")
    $lines.Add('')
    $attention = @($Checks | Where-Object Status -eq 'Attention')
    if ($attention.Count -gt 0) {
        $lines.Add('## Needs attention')
        $lines.Add('')
        foreach ($c in $attention) { $lines.Add("- **$($c.Name):** $($c.Detail) Fix: $($c.Fix)") }
        $lines.Add('')
    }
    $lines.Add('## All checks')
    $lines.Add('')
    $lines.Add('| Check | Status | Detail |')
    $lines.Add('| --- | --- | --- |')
    foreach ($c in $Checks) {
        $mark = switch ($c.Status) { 'Good' { 'Good' } 'Attention' { '**Attention**' } default { 'Info' } }
        $lines.Add("| $($c.Name) | $mark | $($c.Detail -replace '\|', '/') |")
    }
    $lines.Add('')
    return ($lines -join "`n")
}

Export-ModuleMember -Function Import-WfDotEnv, Test-WfSafeName, Get-WfConfig, Import-WfSqlClient, New-WfConnectionString,
    Invoke-WfQuery, Join-WfServerPath, Write-WfJobHistory, New-WfHealthCheck, Get-WfHealthVerdict, Format-WfHealthReport
