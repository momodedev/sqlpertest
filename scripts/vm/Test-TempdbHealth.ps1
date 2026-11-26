<#
.SYNOPSIS
  Reports the health of the tempdb layout as one JSON line (TEMPDB_HEALTH=...). Used by the
  recoverability tests (service restart, temp-disk re-initialisation, VM restart / deallocate).
.PARAMETER Expect
  K / Local = the layout tempdb must be in; Any = only report.
#>
[CmdletBinding()]
param([ValidateSet('K', 'Local', 'Any')][string]$Expect = 'Any')

. "$PSScriptRoot\Common.ps1"

$h = [ordered]@{ checkedUtc = (Get-Date).ToUniversalTime().ToString('o'); expect = $Expect; ok = $false }
try {
    $cfg = Get-BenchConfig
    $os = Get-CimInstance Win32_OperatingSystem
    $h.osBootUtc = $os.LastBootUpTime.ToUniversalTime().ToString('o')
    $svc = Get-SqlServiceInfo
    $h.sqlState = $svc.State; $h.agentState = $svc.AgentState; $h.sqlStartMode = $svc.StartMode
    $task = Get-ScheduledTask -TaskName 'SqlTempdbLocalInit' -ErrorAction SilentlyContinue
    $h.initTaskInstalled = [bool]$task
    if ($task) {
        $ti = Get-ScheduledTaskInfo -TaskName 'SqlTempdbLocalInit'
        $h.initTaskLastResult = $ti.LastTaskResult
        $h.initTaskLastRunUtc = $ti.LastRunTime.ToUniversalTime().ToString('o')
    }
    $local = Get-LocalTempDrive -Config $cfg
    $h.localTempDrive = $local
    $h.localTempDirExists = [bool](Test-Path -LiteralPath ('{0}\{1}' -f $local, $cfg.TempDbFolderName))

    if ($svc.State -eq 'Running') {
        $h.sqlStartUtc = (Invoke-Sql -Query 'SELECT sqlserver_start_time AS t FROM sys.dm_os_sys_info').t.ToUniversalTime().ToString('o')
        $files = @(Get-TempdbFiles)
        $h.dataFiles = @($files | Where-Object { $_.type_desc -eq 'ROWS' }).Count
        $h.logFiles = @($files | Where-Object { $_.type_desc -eq 'LOG' }).Count
        $h.tempdbPaths = @($files | ForEach-Object { $_.physical_name })
        $h.benchDbState = [string](@(Invoke-Sql -Query ("SELECT state_desc AS s FROM sys.databases WHERE name = N'{0}'" -f ([string]$cfg.BenchDb).Replace("'", "''")))[0].s)
        if ($Expect -ne 'Any') {
            $root = Get-TempdbRoot -Location $Expect -Config $cfg
            $chk = Test-TempdbLayout -Root $root -Config $cfg
            $h.expectedRoot = $root
            $h.problems = @($chk.Problems)
            if ($h.benchDbState -ne 'ONLINE') { $h.problems += "benchmark database is $($h.benchDbState)" }
            $h.ok = ($chk.Ok -and $h.benchDbState -eq 'ONLINE')
        }
        else { $h.ok = $true }
    }
    else { $h.problems = @('SQL Server is not running') }
}
catch { $h.problems = @($_.Exception.Message) }

Write-Output ('TEMPDB_HEALTH=' + ($h | ConvertTo-Json -Compress -Depth 5))
Write-Output ('BENCH_RESULT=' + $(if ($h.ok) { 'OK' } else { 'FAIL' }))
