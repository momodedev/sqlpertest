<#
.SYNOPSIS
  Prepares the deployed VM for the benchmark (identical for Test B and Test C):
    1. pushes scripts\vm + scripts\sql to C:\bench\scripts and writes C:\bench\config.json,
    2. formats the data disks (F: data, G: log, H: backup, K: tempdb),
    3. makes NT AUTHORITY\SYSTEM a sysadmin (one-time, through the SQL login created by the SQL IaaS extension),
    4. configures SQL Server and loads the benchmark database (detached job "Init").
.PARAMETER SkipLoad
  Configure the instance only; do not create / load the benchmark database.
#>
[CmdletBinding()]
param([switch]$SkipLoad, [int]$LoadTimeoutMin = 180)

. "$PSScriptRoot\Common.ps1"

$d = Get-Deployment
Write-Step "Target: $($d.VmName) in $($d.ResourceGroup) ($($d.VmSize), $($d.Location))"

Write-Step 'Waiting until the VM agent answers run-command...'
$ready = $false
for ($i = 0; $i -lt 20 -and -not $ready; $i++) {
    try { $r = Invoke-VmScript -Script "Write-Output 'PING=ok'" -Retries 2; $ready = ((Get-Marker $r.StdOut 'PING') -eq 'ok') } catch { Start-Sleep -Seconds 30 }
}
if (-not $ready) { throw 'VM did not respond to run-command.' }

Push-Scripts
$cfg = Get-DefaultBenchConfig
Set-VmConfig -Config $cfg
Write-Step ('config.json written (workload {0}, {1:N0} fact rows, tempdb {2} x {3} MB)' -f $cfg.WorkloadMode, $cfg.FactRows, $cfg.TempDbFileCount, $cfg.TempDbFileSizeMB)

Write-Step 'Formatting data disks...'
$r = Invoke-VmFile -Name 'Initialize-Disks.ps1'
Assert-VmOk $r 'Initialize-Disks'
Write-Step ('Disk map: ' + (Get-Marker $r.StdOut 'DISK_MAP'))

# ---- sysadmin for the harness identity
Write-Step 'Checking SQL Server access for the harness identity (NT AUTHORITY\SYSTEM)...'
$check = @'
$ErrorActionPreference = 'Stop'
$cn = New-Object System.Data.SqlClient.SqlConnection 'Server=.;Integrated Security=SSPI;Encrypt=False;TrustServerCertificate=True'
$cn.Open(); $c = $cn.CreateCommand(); $c.CommandText = "SELECT IS_SRVROLEMEMBER('sysadmin')"
Write-Output ('SYSADMIN=' + $c.ExecuteScalar()); $cn.Close()
'@
if ((Get-Marker (Invoke-VmScript -Script $check).StdOut 'SYSADMIN') -ne '1') {
    Write-Step 'Granting sysadmin to SYSTEM through the bootstrap SQL login (one-time)...'
    $user = $d.AdminUser.Replace("'", "''"); $pw = $d.AdminPassword.Replace("'", "''")
    $grant = @"
`$ErrorActionPreference = 'Stop'
`$cn = New-Object System.Data.SqlClient.SqlConnection 'Server=.;User ID=$user;Password=$pw;Encrypt=False;TrustServerCertificate=True'
`$cn.Open(); `$c = `$cn.CreateCommand()
`$c.CommandText = "IF SUSER_ID(N'NT AUTHORITY\SYSTEM') IS NULL CREATE LOGIN [NT AUTHORITY\SYSTEM] FROM WINDOWS; ALTER SERVER ROLE sysadmin ADD MEMBER [NT AUTHORITY\SYSTEM];"
[void]`$c.ExecuteNonQuery(); `$cn.Close()
# run-command keeps a copy of this script on the VM -> remove it so the password does not stay on disk
Get-ChildItem 'C:\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows' -Recurse -Filter 'script*.ps1' -ErrorAction SilentlyContinue |
    Where-Object { (Select-String -LiteralPath `$_.FullName -Pattern 'ALTER SERVER ROLE sysadmin' -Quiet -ErrorAction SilentlyContinue) } |
    ForEach-Object { try { Remove-Item -LiteralPath `$_.FullName -Force } catch { } }
Write-Output 'BENCH_RESULT=OK'
"@
    Assert-VmOk (Invoke-VmScript -Script $grant) 'Granting sysadmin to SYSTEM'
    if ((Get-Marker (Invoke-VmScript -Script $check).StdOut 'SYSADMIN') -ne '1') { throw 'SYSTEM is still not sysadmin.' }
}
Write-Step 'SYSTEM is sysadmin.'

# ---- SQL configuration + data load
$arg = if ($SkipLoad) { '-SkipLoad' } else { '' }
Write-Step ('Starting SQL initialisation job ({0})...' -f $(if ($SkipLoad) { 'instance configuration only' } else { 'configure + create/load database' }))
Start-VmJob -Name 'Init' -ScriptFile 'Initialize-SqlServer.ps1' -ScriptArguments $arg
$st = Wait-VmJob -Name 'Init' -TimeoutMin $LoadTimeoutMin -PollSec 30
Write-Step "SQL initialisation finished: $($st.message)"
