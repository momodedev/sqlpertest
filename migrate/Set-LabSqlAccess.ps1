param(
    [ValidateSet('GrantSql','RevokeSql')][string]$Phase,
    [ValidateSet('src','dst')][string]$Side,
    [ValidatePattern('^[a-f0-9]{12}$')][string]$Run,
    [string]$WindowsPassword
)
$ErrorActionPreference = 'Stop'
if ($env:COMPUTERNAME -ne "sqlmig-$Side") { throw 'Unexpected Windows computer name.' }
$taskName = "SqlMig-$Run-$Phase"
$grant = @'
IF SUSER_ID(N'NT AUTHORITY\SYSTEM') IS NULL CREATE LOGIN [NT AUTHORITY\SYSTEM] FROM WINDOWS;
IF IS_SRVROLEMEMBER(N'sysadmin',N'NT AUTHORITY\SYSTEM') = 0 ALTER SERVER ROLE sysadmin ADD MEMBER [NT AUTHORITY\SYSTEM];
'@
$revoke = @'
IF IS_SRVROLEMEMBER(N'sysadmin',N'NT AUTHORITY\SYSTEM') = 1 ALTER SERVER ROLE sysadmin DROP MEMBER [NT AUTHORITY\SYSTEM];
'@
$sql = if ($Phase -eq 'GrantSql') { $grant } else { $revoke }
$script = @'
$ErrorActionPreference = 'Stop'
$connection = New-Object System.Data.SqlClient.SqlConnection 'Server=lpc:.;Initial Catalog=master;Integrated Security=true;Connect Timeout=10'
try {
    $connection.Open()
    $cmd = $connection.CreateCommand()
    $cmd.CommandText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__SQL__'))
    [void]$cmd.ExecuteNonQuery()
} finally { $connection.Dispose() }
'@
$script = $script.Replace('__SQL__',[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($sql)))
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -EncodedCommand $encoded"
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddDays(1)
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -RunLevel Highest -User "$env:COMPUTERNAME\sqlmigadmin" -Password $WindowsPassword -Force | Out-Null
try {
    $previous = (Get-ScheduledTaskInfo -TaskName $taskName).LastRunTime
    Start-ScheduledTask -TaskName $taskName
    $done = $false
    for ($i=0; $i -lt 35; $i++) {
        Start-Sleep 2
        $info = Get-ScheduledTaskInfo -TaskName $taskName
        if ($info.LastRunTime -ne $previous -and (Get-ScheduledTask -TaskName $taskName).State -ne 'Running') {
            if ($info.LastTaskResult -ne 0) { throw "$Phase scheduled task exited with $($info.LastTaskResult). Verify that the lab Windows administrator is a SQL sysadmin." }
            $done = $true
            break
        }
    }
    if (!$done) { throw "$Phase scheduled task timed out." }
} finally {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
}
Write-Output "SQLMIG={""AccessPhase"":""$Phase""}"
