#Requires -Version 7.2
<#
.SYNOPSIS
    Runs the Pester tests for the operations scripts. Needs Pester 5 or later (Install-Module Pester -Scope CurrentUser).
#>
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module Pester -MinimumVersion 5.5
$config = New-PesterConfiguration
$config.Run.Path = Join-Path $PSScriptRoot 'tests'
$config.Run.Exit = $true
$config.Output.Verbosity = 'Detailed'
# The tests make their own scratch folder under the system temp path, so they also run where /tmp is locked down.
$config.TestDrive.Enabled = $false
$config.TestRegistry.Enabled = $false
Invoke-Pester -Configuration $config
