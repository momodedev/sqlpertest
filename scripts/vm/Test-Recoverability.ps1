<#
.SYNOPSIS
  Recoverability scenarios for the tempdb layout (run as a detached job, result in the job status).
    SqlRestart  : restart the SQL Server service; tempdb must be recreated with the same 8 files + log at the expected location.
    TempDirLoss : simulates a wiped ephemeral disk (Test C only): stop SQL Server, delete <local>\SQLTempDB completely, run the
                  boot task SqlTempdbLocalInit (create directory -> restore ACL -> verify writable -> start SQL -> verify files).
.PARAMETER Expect  Location tempdb must be in afterwards (K or Local).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('SqlRestart', 'TempDirLoss')][string]$Scenario,
    [ValidateSet('K', 'Local')][string]$Expect = 'Local',
    [string]$StatusName = ''
)

. "$PSScriptRoot\Common.ps1"
if (-not $StatusName) { $StatusName = "Recover-$Scenario" }

try {
    Set-BenchStatus -Name $StatusName -State Running -Step $Scenario -Message 'started'
    $cfg = Get-BenchConfig
    $root = Get-TempdbRoot -Location $Expect -Config $cfg
    $taskName = 'SqlTempdbLocalInit'
    $sw = [Diagnostics.Stopwatch]::StartNew()

    switch ($Scenario) {
        'SqlRestart' { Restart-SqlServerStack }
        'TempDirLoss' {
            if ($Expect -ne 'Local') { throw 'TempDirLoss only applies to tempdb on the local disk.' }
            if (-not (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) { throw "Scheduled task $taskName is not installed." }
            Write-BenchLog 'Stopping SQL Server and deleting the tempdb folder on the local disk'
            Stop-Service -Name SQLSERVERAGENT -Force -ErrorAction SilentlyContinue
            Stop-Service -Name MSSQLSERVER -Force
            if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
            if (Test-Path -LiteralPath $root) { throw "Could not delete $root" }
            Start-ScheduledTask -TaskName $taskName
            # LastRunTime is not reliable for tasks started on demand, so wait on the task state instead.
            $started = Get-Date
            $deadline = $started.AddMinutes(30)
            $seenRunning = $false
            while ((Get-Date) -lt $deadline) {
                Start-Sleep -Seconds 3
                $running = (Get-ScheduledTask -TaskName $taskName).State -eq 'Running'
                if ($running) { $seenRunning = $true }
                elseif ($seenRunning -or ((Get-Date) - $started).TotalSeconds -gt 30) { break }
            }
            if ((Get-ScheduledTask -TaskName $taskName).State -eq 'Running') { throw "Task $taskName did not finish within 30 minutes" }
            Write-BenchLog ("Task {0} finished, last result {1}" -f $taskName, (Get-ScheduledTaskInfo -TaskName $taskName).LastTaskResult)
        }
    }
    $sw.Stop()

    $check = Test-TempdbLayout -Root $root -Config $cfg
    $svc = Get-SqlServiceInfo
    $res = [ordered]@{
        scenario = $Scenario; ok = $check.Ok; seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1); root = $root
        dataFiles = $check.DataFiles; logFiles = $check.LogFiles; problems = @($check.Problems)
        sqlState = $svc.State; agentState = $svc.AgentState; startMode = $svc.StartMode
    }
    $state = if ($check.Ok) { 'Completed' } else { 'Failed' }
    Set-BenchStatus -Name $StatusName -State $state -Step 'done' -Message ("{0}: ok={1} in {2}s" -f $Scenario, $check.Ok, $res.seconds) -Extra @{ result = $res }
    Write-Output ('RECOVERY=' + ($res | ConvertTo-Json -Compress -Depth 4))
    Write-Output ('BENCH_RESULT=' + $(if ($check.Ok) { 'OK' } else { 'FAIL' }))
}
catch {
    Write-BenchLog "Recoverability $Scenario failed: $($_.Exception.Message)" 'ERROR'
    Set-BenchStatus -Name $StatusName -State Failed -Step 'error' -Message $_.Exception.Message
    Write-Output 'BENCH_RESULT=FAIL'
    exit 1
}
