<#
.SYNOPSIS
  Runs ONE of the two tests from the plan on the deployed VM and downloads the results.
    Test B : tempdb stays on the K: Managed Disk (8 files, fixed-MB growth)
    Test C : same VM, same 8-file layout, tempdb moved to the local ephemeral disk (D:\SQLTempDB)
  Everything except the tempdb location is identical (same VM, SQL build, memory, MAXDOP, database, workload, data/log disks).

.PARAMETER Test            B or C.
.PARAMETER RunId           Result set identifier (default: results\current-run.txt, or a new timestamp). Use the same RunId for B and C.
.PARAMETER WarmupRuns      Discarded warm-up executions (plan: 1).
.PARAMETER MeasuredRuns    Measured executions, the median is reported (plan: 3).
.PARAMETER PeakTempdbGB    Test C only: measured tempdb peak of Test B. Defaults to the value in results\<RunId>\Test-B\summary.json.
                           The move to the local disk is refused when the disk is smaller than peak x 1.25.
.PARAMETER SkipPush        Do not re-upload scripts\vm and scripts\sql before the run.
.PARAMETER IncludeSamples  Also download the raw 5-second sampler file (samples.jsonl, ~1 MB; adds ~10 minutes of run-command transfers).
.PARAMETER AttachOnly      Do not place tempdb or start anything: wait for the already running Run-<Test> job on the VM and collect its results
                           (use it when this session was interrupted while the VM kept running).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('B', 'C')][string]$Test,
    [string]$RunId,
    [int]$WarmupRuns = 1,
    [int]$MeasuredRuns = 3,
    [double]$PeakTempdbGB = 0,
    [switch]$SkipPush,
    [switch]$IncludeSamples,
    [switch]$AttachOnly
)

. "$PSScriptRoot\Common.ps1"

if (-not $RunId) { $RunId = Get-RunId }
if (-not $RunId) { $RunId = Get-Date -Format 'yyyyMMdd-HHmmss' }
Set-RunId -RunId $RunId
$location = if ($Test -eq 'B') { 'K' } else { 'Local' }
Write-Step "=== Test $Test | RunId $RunId | tempdb on $(if ($Test -eq 'B') { 'K: Managed Disk' } else { 'local ephemeral disk' }) ==="

if (-not $SkipPush -and -not $AttachOnly) { Push-Scripts }

function Get-BPeakGB {
    $bSummary = Join-Path $script:ResultsRoot "$RunId\Test-B\summary.json"
    if (-not (Test-Path -LiteralPath $bSummary)) { return 0 }
    return [double]((Get-Content -LiteralPath $bSummary -Raw | ConvertFrom-Json).peak.tempdbPeakGB)
}

if ($AttachOnly) {
    Write-Step "Attaching to the running Run-$Test job"
    Wait-VmJob -Name "Run-$Test" -TimeoutMin 480 -PollSec 30 | Out-Null
}
else {
    if ($Test -eq 'C' -and $PeakTempdbGB -le 0) {
        $PeakTempdbGB = Get-BPeakGB
        if ($PeakTempdbGB -gt 0) { Write-Step ('Test B tempdb peak: {0:N1} GB (capacity rule: the local disk must hold peak x 1.25)' -f $PeakTempdbGB) }
        else { Write-Warning 'No Test B summary found - the local capacity rule is only checked against the layout size. Run Test B first.' }
    }

    # ---- 1. place tempdb (restarts SQL Server, so every test starts from a freshly created tempdb)
    Write-Step "Placing tempdb: $location"
    Start-VmJob -Name "Layout-$Test" -ScriptFile 'Set-TempdbLayout.ps1' -ScriptArguments ("-Location {0} -PeakTempdbGB {1} -StatusName Layout-{2}" -f $location, $PeakTempdbGB.ToString([Globalization.CultureInfo]::InvariantCulture), $Test)
    Wait-VmJob -Name "Layout-$Test" -TimeoutMin 60 -PollSec 20 | Out-Null

    # ---- 2. benchmark
    Write-Step "Starting benchmark runs ($WarmupRuns warm-up + $MeasuredRuns measured)"
    Start-VmJob -Name "Run-$Test" -ScriptFile 'Start-BenchRun.ps1' -ScriptArguments ("-Test {0} -RunId {1} -WarmupRuns {2} -MeasuredRuns {3}" -f $Test, $RunId, $WarmupRuns, $MeasuredRuns)
    Wait-VmJob -Name "Run-$Test" -TimeoutMin 480 -PollSec 30 | Out-Null
}

# ---- 3. results (pulled through run-command; works under any storage network policy)
Write-Step 'Downloading results from the VM...'
$dest = Receive-VmResults -RunId $RunId -Sub "Test-$Test" -IncludeSamples:$IncludeSamples
$summaryFile = Join-Path $dest 'summary.json'
if (-not (Test-Path -LiteralPath $summaryFile)) { throw "summary.json is missing in $dest" }
$sum = Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
Write-Step ("Test {0} finished: median EPR {1:N1}s | runs {2} | tempdb write avg {3} ms | tempdb peak {4:N1} GB | results identical: {5}" -f `
        $Test, $sum.median.durationSec, ($sum.durationSec.values -join ' / '), $sum.median.tempdbAvgWriteMs, $sum.peak.tempdbPeakGB, $sum.consistency.identical)
Write-Step "Results saved to $dest"
