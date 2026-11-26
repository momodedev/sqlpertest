<#
.SYNOPSIS
  Prints the status of a detached job as one JSON line (BENCH_STATUS=...), including the task state.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Name)

. "$PSScriptRoot\Common.ps1"

$statusFile = Join-Path $script:StatusDir "$Name.json"
$st = if (Test-Path -LiteralPath $statusFile) { Get-Content -LiteralPath $statusFile -Raw | ConvertFrom-Json } else { [pscustomobject]@{ name = $Name; state = 'Unknown'; step = ''; message = 'no status file' } }
$task = Get-ScheduledTask -TaskName "Bench-$Name" -ErrorAction SilentlyContinue
$o = [ordered]@{ state = $st.state; step = $st.step; message = $st.message; updatedUtc = $st.updatedUtc; taskState = $(if ($task) { [string]$task.State } else { 'None' }) }
foreach ($p in $st.PSObject.Properties) { if ($p.Name -notin 'name', 'state', 'step', 'message', 'updatedUtc') { $o[$p.Name] = $p.Value } }
if ($task -and $task.State -ne 'Running' -and $st.state -eq 'Running') {
    # Task ended without reporting completion -> crashed (ignore the first seconds, the task may not be 'Running' yet)
    $age = ((Get-Date).ToUniversalTime() - [datetime]::Parse([string]$st.updatedUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)).TotalSeconds
    if ($age -gt 30) {
        $o.state = 'Failed'; $o.message = 'Task ended unexpectedly (LastTaskResult=' + (Get-ScheduledTaskInfo -TaskName "Bench-$Name").LastTaskResult + ')'
    }
}
Write-Output ('BENCH_STATUS=' + ($o | ConvertTo-Json -Compress -Depth 5))
