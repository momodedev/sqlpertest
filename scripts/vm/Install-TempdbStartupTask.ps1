<#
.SYNOPSIS
  Test C startup automation. Installs (or removes) the boot-time task that prepares the ephemeral disk
  for tempdb BEFORE SQL Server starts. SQL Server / Agent are switched to Manual start so the task can
  guarantee the order: temp disk ready -> D:\SQLTempDB created -> ACL restored -> SQL started -> verified.
#>
[CmdletBinding()]
param([switch]$Remove)

. "$PSScriptRoot\Common.ps1"

$taskName = 'SqlTempdbLocalInit'

if ($Remove) {
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-BenchLog "Removed scheduled task $taskName"
    }
    foreach ($s in 'MSSQLSERVER', 'SQLSERVERAGENT') { Set-Service -Name $s -StartupType Automatic }
    Write-BenchLog 'SQL Server services set to Automatic start.'
    return
}

$script = Join-Path $PSScriptRoot 'Initialize-LocalTempdb.ps1'
if (-not (Test-Path -LiteralPath $script)) { throw "Missing $script" }

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $script)
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description 'Prepares the ephemeral disk for tempdb, then starts SQL Server (Test C).' -Force | Out-Null

foreach ($s in 'MSSQLSERVER', 'SQLSERVERAGENT') { Set-Service -Name $s -StartupType Manual }
Write-BenchLog "Installed scheduled task $taskName; SQL Server services set to Manual start."
