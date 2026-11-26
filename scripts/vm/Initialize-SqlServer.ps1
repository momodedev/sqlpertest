<#
.SYNOPSIS
  One-time SQL Server preparation (identical for Test B and Test C):
  sysadmin access for the harness, sp_configure (max memory / MAXDOP / cost threshold), default paths,
  benchmark database + deterministic data + EPR procedure + SQL Agent job.
  Long running -> start it through Start-DetachedJob.ps1 (status name "Init").
#>
[CmdletBinding()]
param(
    [switch]$SkipLoad,
    [string]$BootstrapUser,
    [string]$BootstrapPassword
)

. "$PSScriptRoot\Common.ps1"

$status = 'Init'
$sqlDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'sql'

try {
    $cfg = Get-BenchConfig
    Set-BenchStatus -Name $status -State Running -Step 'sysadmin' -Message 'Checking SQL access'

    # ---- 1. make sure the harness identity (NT AUTHORITY\SYSTEM) is sysadmin
    $isSa = $false
    try { $isSa = [bool](Invoke-Sql -Query "SELECT IS_SRVROLEMEMBER('sysadmin') AS s").s } catch { Write-BenchLog "Integrated login failed: $($_.Exception.Message)" 'WARN' }
    if (-not $isSa) {
        if (-not $BootstrapUser) { throw 'NT AUTHORITY\SYSTEM is not sysadmin and no -BootstrapUser/-BootstrapPassword was supplied.' }
        Write-BenchLog 'Granting sysadmin to NT AUTHORITY\SYSTEM through the bootstrap SQL login.'
        $grant = "IF SUSER_ID(N'NT AUTHORITY\SYSTEM') IS NULL CREATE LOGIN [NT AUTHORITY\SYSTEM] FROM WINDOWS; ALTER SERVER ROLE sysadmin ADD MEMBER [NT AUTHORITY\SYSTEM];"
        Invoke-Sql -Query $grant -NonQuery -User $BootstrapUser -Password $BootstrapPassword
        if (-not [bool](Invoke-Sql -Query "SELECT IS_SRVROLEMEMBER('sysadmin') AS s").s) { throw 'Still not sysadmin after bootstrap.' }
    }

    # ---- 2. instance configuration (the same in Test B and Test C)
    Set-BenchStatus -Name $status -State Running -Step 'configure' -Message 'sp_configure + default paths'
    $dataPath = '{0}\SQLData' -f $cfg.DataDrive
    $logPath = '{0}\SQLLog' -f $cfg.LogDrive
    $bakPath = '{0}\SQLBackup' -f $cfg.BackupDrive
    foreach ($p in $dataPath, $logPath, $bakPath) {
        if (-not (Test-Path -LiteralPath $p)) { New-Item -ItemType Directory -Path $p -Force | Out-Null }
        Grant-SqlServiceAcl -Path $p
    }
    $conf = @"
EXEC sp_configure 'show advanced options', 1; RECONFIGURE;
EXEC sp_configure 'max server memory (MB)', $([int]$cfg.MaxServerMemoryMB); RECONFIGURE;
EXEC sp_configure 'max degree of parallelism', $([int]$cfg.MaxDop); RECONFIGURE;
EXEC sp_configure 'cost threshold for parallelism', $([int]$cfg.CostThreshold); RECONFIGURE;
EXEC xp_instance_regwrite N'HKEY_LOCAL_MACHINE', N'Software\Microsoft\MSSQLServer\MSSQLServer', N'DefaultData', REG_SZ, N'$dataPath';
EXEC xp_instance_regwrite N'HKEY_LOCAL_MACHINE', N'Software\Microsoft\MSSQLServer\MSSQLServer', N'DefaultLog', REG_SZ, N'$logPath';
EXEC xp_instance_regwrite N'HKEY_LOCAL_MACHINE', N'Software\Microsoft\MSSQLServer\MSSQLServer', N'BackupDirectory', REG_SZ, N'$bakPath';
"@
    Invoke-Sql -Query $conf -NonQuery

    if ($SkipLoad) { Set-BenchStatus -Name $status -State Completed -Step 'done' -Message 'Instance configured (data load skipped)'; Write-Output 'BENCH_RESULT=OK'; return }

    # ---- 3. database, schema, procedure
    $fact = [int64]$cfg.FactRows
    $customers = [int64][math]::Max(1000, [math]::Floor($fact / 15))
    $dataMB = [int]([math]::Ceiling([math]::Max(2048, $fact * 150 / 1MB * 1.3) / 1024) * 1024)
    $tokens = @{
        DbName = $cfg.BenchDb; DataPath = $dataPath; LogPath = $logPath
        DataSizeMB = $dataMB; LogSizeMB = [int]$cfg.BenchLogSizeMB; GrowthMB = 1024
        CustomerRows = $customers; ProductRows = 200000; FactRows = $fact; BatchRows = 4000000
        GrantPercent = [int]$cfg.SpillGrantPercent; JobName = $cfg.AgentJobName
        Passes = [int][math]::Max(1, $(if ($cfg.EprPasses) { [int]$cfg.EprPasses } else { 3 }))
        RowPadBytes = [int][math]::Min(4000, [math]::Max(1, $(if ($cfg.EprRowPadBytes) { [int]$cfg.EprRowPadBytes } else { 450 })))
    }
    Set-BenchStatus -Name $status -State Running -Step 'database' -Message "Creating $($cfg.BenchDb) (data ${dataMB}MB)"
    Invoke-SqlScriptFile -Path (Join-Path $sqlDir '01_create_database.sql') -Tokens $tokens
    Invoke-SqlScriptFile -Path (Join-Path $sqlDir '02_create_schema.sql') -Database $cfg.BenchDb -Tokens $tokens
    Invoke-SqlScriptFile -Path (Join-Path $sqlDir '04_create_epr_procedure.sql') -Database $cfg.BenchDb -Tokens $tokens

    # ---- 4. data
    Set-BenchStatus -Name $status -State Running -Step 'load' -Message "Loading $fact rows"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-SqlScriptFile -Path (Join-Path $sqlDir '03_load_data.sql') -Database $cfg.BenchDb -Tokens $tokens -TimeoutSec 0
    Write-BenchLog ('Data load finished in {0:N0}s' -f $sw.Elapsed.TotalSeconds)

    # ---- 5. SQL Agent job (exercises the AgentJob workload mode)
    Set-BenchStatus -Name $status -State Running -Step 'agent-job' -Message 'Creating SQL Agent job'
    Invoke-SqlScriptFile -Path (Join-Path $sqlDir '05_create_agent_job.sql') -Tokens $tokens

    $rows = Invoke-Sql -Database $cfg.BenchDb -Query 'SELECT (SELECT COUNT_BIG(*) FROM dbo.Txn) AS Txn, (SELECT COUNT_BIG(*) FROM dbo.Customer) AS Cust, (SELECT COUNT_BIG(*) FROM dbo.Product) AS Prod'
    Write-BenchLog ('Row counts: Txn={0} Customer={1} Product={2}' -f $rows.Txn, $rows.Cust, $rows.Prod)
    Set-BenchStatus -Name $status -State Completed -Step 'done' -Message ('Loaded {0} Txn rows' -f $rows.Txn) -Extra @{ txnRows = $rows.Txn }
    Write-Output 'BENCH_RESULT=OK'
}
catch {
    Write-BenchLog "Initialize-SqlServer failed: $($_.Exception.Message)" 'ERROR'
    Set-BenchStatus -Name $status -State Failed -Step 'error' -Message $_.Exception.Message
    Write-Output 'BENCH_RESULT=FAIL'
    exit 1
}
