<#
.SYNOPSIS
  Starts a script as a detached one-shot scheduled task (SYSTEM) so long benchmark runs survive the end of
  the az vm run-command call that launched them. Progress is read from C:\bench\status\<Name>.json.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][string]$ScriptPath,
    [string]$ScriptArguments = ''
)

. "$PSScriptRoot\Common.ps1"

$taskName = "Bench-$Name"
if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    $running = (Get-ScheduledTask -TaskName $taskName).State -eq 'Running'
    if ($running) { throw "Task $taskName is already running." }
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
}

$statusFile = Join-Path $script:StatusDir "$Name.json"
if (Test-Path -LiteralPath $statusFile) { Remove-Item -LiteralPath $statusFile -Force }
Set-BenchStatus -Name $Name -State Running -Step 'queued' -Message 'Task registered'

$arg = '-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $ScriptPath, $ScriptArguments
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 72)
Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
Start-ScheduledTask -TaskName $taskName
Write-Output "STARTED $taskName : powershell.exe $arg"
