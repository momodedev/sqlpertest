<#
.SYNOPSIS
  Layer 4 of the acceptance criteria - recoverability of tempdb on the local ephemeral disk (Test C layout).
  Prerequisite: Invoke-BenchmarkTest.ps1 -Test C was run (tempdb is on D:\SQLTempDB, boot task installed, SQL services on Manual start).

    1. SQL service restart            tempdb is recreated with 8 data files + log at the same location
    2. Ephemeral folder lost          D:\SQLTempDB deleted -> boot task recreates directory + ACL, starts SQL, verifies files
    3. VM restart (reboot)            boot task prepares the disk and starts SQL without manual action
    4. VM deallocate + start          the ephemeral disk is brand new (empty): the same boot automation must rebuild everything
                                      (this step takes ~10 minutes, skip it with -SkipDeallocate)

  Each step must end with: SQL Server running, tempdb files = configured layout under <local>\SQLTempDB, benchmark database ONLINE.
  Result: results\<RunId>\recoverability.json
#>
[CmdletBinding()]
param(
    [string]$RunId,
    [switch]$SkipDeallocate,
    [switch]$SkipVmRestart,
    [int]$BootTimeoutMin = 30
)

. "$PSScriptRoot\Common.ps1"

if (-not $RunId) { $RunId = Get-RunId }
if (-not $RunId) { throw 'No RunId given and results\current-run.txt does not exist.' }
$d = Get-Deployment
$steps = New-Object System.Collections.Generic.List[object]

function Add-Step {
    param([string]$Name, [bool]$Ok, [double]$Seconds, $Detail)
    $steps.Add([ordered]@{ step = $Name; ok = $Ok; seconds = [math]::Round($Seconds, 1); detail = $Detail })
    Write-Step ("{0}: {1} ({2:N0}s)" -f $Name, $(if ($Ok) { 'PASS' } else { 'FAIL' }), $Seconds)
}

function Get-TempdbHealth {
    $r = Invoke-VmFile -Name 'Test-TempdbHealth.ps1' -Arguments '-Expect Local'
    $j = Get-Marker $r.StdOut 'TEMPDB_HEALTH'
    if (-not $j) { throw "No health report: $($r.StdOut) $($r.StdErr)" }
    return $j | ConvertFrom-Json
}

function Wait-TempdbHealthy {
    # after a reboot the VM agent, the boot task and SQL start one after another - poll until the layout is healthy
    param([int]$TimeoutMin)
    $deadline = (Get-Date).AddMinutes($TimeoutMin)
    $last = $null
    while ((Get-Date) -lt $deadline) {
        try {
            $h = Get-TempdbHealth
            $last = $h
            if ($h.ok) { return $h }
            Write-Verbose ("not healthy yet: sql={0} problems={1}" -f $h.sqlState, ($h.problems -join '; '))
        }
        catch { Write-Verbose "health poll failed: $($_.Exception.Message)" }
        Start-Sleep -Seconds 30
    }
    return $last
}

function Invoke-RecoveryJob {
    param([string]$Scenario)
    $name = "Recover-$Scenario"
    Start-VmJob -Name $name -ScriptFile 'Test-Recoverability.ps1' -ScriptArguments "-Scenario $Scenario -Expect Local -StatusName $name"
    try { Wait-VmJob -Name $name -TimeoutMin 60 -PollSec 15 | Out-Null } catch { Write-Warning $_.Exception.Message }
    return (Get-VmJobStatus -Name $name)
}

Push-Scripts

Write-Step 'Baseline: tempdb must currently be on the local disk'
$h0 = Get-TempdbHealth
if (-not $h0.ok) { throw ("tempdb is not in the Test C layout (run Invoke-BenchmarkTest.ps1 -Test C first): " + ($h0.problems -join '; ')) }
Add-Step 'baseline' $true 0 ([ordered]@{ root = $h0.expectedRoot; initTaskInstalled = $h0.initTaskInstalled; sqlStartMode = $h0.sqlStartMode; dataFiles = $h0.dataFiles })
if (-not $h0.initTaskInstalled -or $h0.sqlStartMode -ne 'Manual') { Write-Warning 'The boot task is missing or SQL Server is not set to Manual start - the later steps will fail.' }

# ---- 1. SQL service restart
$st = Invoke-RecoveryJob 'SqlRestart'
Add-Step 'sql-service-restart' ($st.state -eq 'Completed') ([double]$st.result.seconds) $st.result

# ---- 2. ephemeral folder lost
$st = Invoke-RecoveryJob 'TempDirLoss'
Add-Step 'ephemeral-folder-lost' ($st.state -eq 'Completed') ([double]$st.result.seconds) $st.result

# ---- 3. VM reboot
if (-not $SkipVmRestart) {
    Write-Step 'Restarting the VM (az vm restart)...'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-AzCommand -Arguments @('vm', 'restart', '-g', $d.ResourceGroup, '-n', $d.VmName)
    $h = Wait-TempdbHealthy -TimeoutMin $BootTimeoutMin
    $sw.Stop()
    Add-Step 'vm-restart' ([bool]($h -and $h.ok)) $sw.Elapsed.TotalSeconds $h
}

# ---- 4. VM deallocate + start (new, empty ephemeral disk)
if (-not $SkipDeallocate) {
    Write-Step 'Deallocating the VM (the ephemeral disk is discarded)...'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-AzCommand -Arguments @('vm', 'deallocate', '-g', $d.ResourceGroup, '-n', $d.VmName)
    Invoke-AzCommand -Arguments @('vm', 'start', '-g', $d.ResourceGroup, '-n', $d.VmName)
    $h = Wait-TempdbHealthy -TimeoutMin $BootTimeoutMin
    $sw.Stop()
    Add-Step 'vm-deallocate-start' ([bool]($h -and $h.ok)) $sw.Elapsed.TotalSeconds $h
}

$out = [ordered]@{
    runId = $RunId; vm = $d.VmName; vmSize = $d.VmSize; completedUtc = (Get-Date).ToUniversalTime().ToString('o')
    allPassed = (@($steps | Where-Object { -not $_.ok }).Count -eq 0)
    steps = $steps.ToArray()
}
$dir = Join-Path $script:ResultsRoot $RunId
if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
$file = Join-Path $dir 'recoverability.json'
($out | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $file -Encoding UTF8
Write-Step ("Recoverability: {0} -> {1}" -f $(if ($out.allPassed) { 'ALL PASSED' } else { 'FAILURES' }), $file)
if (-not $out.allPassed) { exit 1 }
