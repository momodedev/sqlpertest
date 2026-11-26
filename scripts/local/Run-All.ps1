<#
.SYNOPSIS
  End-to-end driver for Test B (tempdb on the K: Managed Disk) and Test C (tempdb on the local ephemeral disk):
  deploy -> prepare VM / load data -> Test B -> Test C -> Azure Monitor metrics -> recoverability -> report -> (optional) destroy.

.EXAMPLE
  .\Run-All.ps1 -AutoApprove                       # everything, keep the resources
  .\Run-All.ps1 -AutoApprove -DestroyWhenDone      # everything, then terraform destroy
  .\Run-All.ps1 -SkipDeploy -SkipInit -SkipTestB   # only Test C + metrics + recoverability + report on an existing run
#>
[CmdletBinding()]
param(
    [string]$RunId,
    [int]$WarmupRuns = 1,
    [int]$MeasuredRuns = 3,
    [string]$VmSize,
    [switch]$AutoApprove,
    [switch]$SkipDeploy,
    [switch]$SkipInit,
    [switch]$SkipTestB,
    [switch]$SkipTestC,
    [switch]$SkipMetrics,
    [switch]$SkipRecoverability,
    [switch]$SkipDeallocate,
    [switch]$DestroyWhenDone
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Common.ps1"

if (-not $RunId) { $RunId = 'run-' + (Get-Date -Format 'yyyyMMdd-HHmm') }
Set-RunId $RunId
$started = Get-Date
Write-Step "=== tempdb benchmark (Test B vs Test C) | RunId $RunId ==="

if (-not $SkipDeploy) {
    $dep = @{}
    if ($AutoApprove) { $dep.AutoApprove = $true }
    if ($VmSize) { $dep.VmSize = $VmSize }
    & "$PSScriptRoot\Deploy-Infrastructure.ps1" @dep
}

if (-not $SkipInit) { & "$PSScriptRoot\Initialize-Environment.ps1" }

if (-not $SkipTestB) {
    & "$PSScriptRoot\Invoke-BenchmarkTest.ps1" -Test B -RunId $RunId -WarmupRuns $WarmupRuns -MeasuredRuns $MeasuredRuns
    if (-not $SkipMetrics) { & "$PSScriptRoot\Export-AzureMonitorMetrics.ps1" -RunId $RunId -Test B }
}

if (-not $SkipTestC) {
    # Invoke-BenchmarkTest reads the tempdb peak from Test B's summary.json for the capacity rule
    & "$PSScriptRoot\Invoke-BenchmarkTest.ps1" -Test C -RunId $RunId -WarmupRuns $WarmupRuns -MeasuredRuns $MeasuredRuns
    if (-not $SkipMetrics) { & "$PSScriptRoot\Export-AzureMonitorMetrics.ps1" -RunId $RunId -Test C }
}

if (-not $SkipRecoverability) {
    $rec = @{ RunId = $RunId }
    if ($SkipDeallocate) { $rec.SkipDeallocate = $true }
    & "$PSScriptRoot\Test-Recoverability.ps1" @rec
}

& "$PSScriptRoot\New-BenchmarkReport.ps1" -RunId $RunId

Write-Step ("Finished in {0:N0} min. Report: results\{1}\report.md" -f ((Get-Date) - $started).TotalMinutes, $RunId)

if ($DestroyWhenDone) {
    $rm = @{}
    if ($AutoApprove) { $rm.AutoApprove = $true }
    & "$PSScriptRoot\Remove-Infrastructure.ps1" @rm
}
