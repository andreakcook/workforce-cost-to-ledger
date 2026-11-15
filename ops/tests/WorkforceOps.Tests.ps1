#Requires -Modules Pester
# Unit tests for the operations helpers. No SQL Server needed; the scripts' SQL is exercised by running them
# against the container (README, Runbook) and checked through ops.job_history.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'WorkforceOps.psm1') -Force
    # Our own scratch folder under the system temp path (Pester's TestDrive is turned off in ops/Invoke-OpsTests.ps1).
    $script:Scratch = Join-Path ([IO.Path]::GetTempPath()) "wf-ops-tests-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Force $script:Scratch | Out-Null
}

AfterAll {
    Remove-Item -LiteralPath $script:Scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Every operations script parses cleanly' {
    It '<_> has no syntax errors' -ForEach (Get-ChildItem (Join-Path $PSScriptRoot '..') -Filter *.ps*1 | ForEach-Object Name) {
        $tokens = $null; $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..' $_), [ref]$tokens, [ref]$errors) | Out-Null
        $errors | Should -BeNullOrEmpty
    }

    It 'every script that changes something supports -WhatIf' {
        foreach ($script in 'Backup-WorkforceDatabase.ps1', 'Invoke-IndexMaintenance.ps1') {
            (Get-Command (Join-Path $PSScriptRoot '..' $script)).Parameters.Keys | Should -Contain 'WhatIf'
        }
    }
}

Describe 'Test-WfSafeName' {
    It 'accepts <_>' -ForEach 'WorkforceCost', 'WorkforceCost_RestoreTest', 'A1' {
        Test-WfSafeName $_ | Should -BeTrue
    }
    It 'refuses <_>' -ForEach 'Workforce Cost', 'x]; DROP DATABASE master;--', '1Workforce', '', 'a-b' {
        Test-WfSafeName $_ | Should -BeFalse
    }
}

Describe 'Join-WfServerPath' {
    It 'uses / for a Linux server folder' {
        Join-WfServerPath -Folder '/var/opt/mssql/backup/' -File 'x.bak' | Should -Be '/var/opt/mssql/backup/x.bak'
    }
    It 'uses \ for a Windows drive or share' {
        Join-WfServerPath -Folder 'D:\SQLBackups' -File 'x.bak' | Should -Be 'D:\SQLBackups\x.bak'
        Join-WfServerPath -Folder '\\backup01\sql\' -File 'x.bak' | Should -Be '\\backup01\sql\x.bak'
    }
}

Describe 'Import-WfDotEnv' {
    BeforeEach {
        $path = Join-Path $script:Scratch '.env'
        Set-Content -LiteralPath $path -Value @('# comment', 'WF_TEST_A=from-file', 'WF_TEST_B="quoted value"', 'not a setting')
        Remove-Item Env:WF_TEST_A -ErrorAction SilentlyContinue
        $env:WF_TEST_B = 'already-set'
    }
    AfterEach {
        Remove-Item Env:WF_TEST_A, Env:WF_TEST_B -ErrorAction SilentlyContinue
    }
    It 'loads values that are not set yet' {
        Import-WfDotEnv -Path $path
        $env:WF_TEST_A | Should -Be 'from-file'
    }
    It 'never overrides a variable that is already set' {
        Import-WfDotEnv -Path $path
        $env:WF_TEST_B | Should -Be 'already-set'
    }
}

Describe 'Get-WfConfig' {
    BeforeEach {
        $saved = @{ i = $env:WF_SQL_INSTANCE; d = $env:WF_SQL_DATABASE }
        $root = Join-Path $script:Scratch 'repo'
        New-Item -ItemType Directory -Force $root | Out-Null
    }
    AfterEach {
        $env:WF_SQL_INSTANCE = $saved.i
        $env:WF_SQL_DATABASE = $saved.d
    }
    It 'refuses to run without a server name' {
        $env:WF_SQL_INSTANCE = $null
        { Get-WfConfig -RepoRoot $root } | Should -Throw '*WF_SQL_INSTANCE*'
    }
    It 'refuses an unsafe database name' {
        $env:WF_SQL_INSTANCE = 'localhost'
        $env:WF_SQL_DATABASE = 'x]; DROP DATABASE master;--'
        { Get-WfConfig -RepoRoot $root } | Should -Throw '*letters, digits*'
    }
}

Describe 'Health verdict and report' {
    It 'is All good when nothing needs attention, even with Info lines' {
        $checks = @(
            (New-WfHealthCheck 'Last full backup' Good 'Finished 2 h ago.'),
            (New-WfHealthCheck 'Open exceptions (owned by finance and HR)' Info '1 PAYROLL_LEDGER_VARIANCE (Payroll and finance)'))
        Get-WfHealthVerdict -Checks $checks | Should -Be 'All good'
    }
    It 'counts every item that needs attention' {
        $checks = @(
            (New-WfHealthCheck 'Last full backup' Attention 'Last full backup: never.' 'Run the backup.'),
            (New-WfHealthCheck 'Last sync' Attention 'Run 4 is Failed.' 'Rerun.'),
            (New-WfHealthCheck 'Disk space' Good '40% free.'))
        Get-WfHealthVerdict -Checks $checks | Should -Be 'Needs attention (2)'
    }
    It 'puts the attention items, with their fixes, above the full table' {
        $checks = @(
            (New-WfHealthCheck 'Disk space' Good '40% free.'),
            (New-WfHealthCheck 'Last full backup' Attention 'Last full backup: never.' 'Run ops/Backup-WorkforceDatabase.ps1.'))
        $report = Format-WfHealthReport -Checks $checks -Server 'sql01' -Database 'WorkforceCost' -At ([datetime]'2026-11-14T07:00:00')
        $report | Should -Match '^# Workforce Cost database health: Needs attention \(1\)'
        $report.IndexOf('## Needs attention') | Should -BeLessThan $report.IndexOf('## All checks')
        $report | Should -Match 'Fix: Run ops/Backup-WorkforceDatabase.ps1.'
    }
    It 'keeps a pipe in a detail from breaking the table' {
        $report = Format-WfHealthReport -Checks @(New-WfHealthCheck 'X' Good 'a|b') -Server 's' -Database 'd'
        $report | Should -Match '\| X \| Good \| a/b \|'
    }
}
