<#
.SYNOPSIS
  Records the configuration that must be identical between Test B and Test C (document sections 5 and 8):
  VM size, SQL build, sp_configure values, tempdb file layout, data-disk SKU / caching / provisioned limits,
  volumes and the K: -> LUN mapping. Writes JSON to -OutFile and prints BENCH_RESULT=OK|FAIL.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutFile)

. "$PSScriptRoot\Common.ps1"

try {
    $cfg = Get-BenchConfig

    $sql = Invoke-Sql -Query @'
SELECT @@VERSION AS Version,
       CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(50)) AS ProductVersion,
       CAST(SERVERPROPERTY('ProductLevel') AS nvarchar(50)) AS ProductLevel,
       CAST(SERVERPROPERTY('ProductUpdateLevel') AS nvarchar(50)) AS ProductUpdateLevel,
       CAST(SERVERPROPERTY('Edition') AS nvarchar(100)) AS Edition,
       (SELECT sqlserver_start_time FROM sys.dm_os_sys_info) AS SqlServerStartTime,
       (SELECT cpu_count FROM sys.dm_os_sys_info) AS CpuCount,
       (SELECT physical_memory_kb / 1024 FROM sys.dm_os_sys_info) AS PhysicalMemoryMB
'@
    $conf = @(Invoke-Sql -Query @'
SELECT name, CAST(value_in_use AS int) AS value_in_use FROM sys.configurations
WHERE name IN (N'max server memory (MB)', N'min server memory (MB)', N'max degree of parallelism', N'cost threshold for parallelism', N'optimize for ad hoc workloads')
ORDER BY name
'@)
    $tempdb = @(Invoke-Sql -Query @'
SELECT name, physical_name, type_desc, size * 8 / 1024 AS size_mb,
       CASE WHEN is_percent_growth = 1 THEN CAST(growth AS varchar(10)) + ' %' ELSE CAST(growth * 8 / 1024 AS varchar(10)) + ' MB' END AS growth,
       max_size
FROM sys.master_files WHERE database_id = 2 ORDER BY type, file_id
'@)
    $benchFiles = @(Invoke-Sql -Query "SELECT name, physical_name, type_desc, size * 8 / 1024 AS size_mb FROM sys.master_files WHERE database_id = DB_ID(N'$($cfg.BenchDb)') ORDER BY type, file_id")
    $benchDb = @(Invoke-Sql -Query "SELECT name, compatibility_level, recovery_model_desc, is_read_committed_snapshot_on, is_auto_create_stats_on FROM sys.databases WHERE name = N'$($cfg.BenchDb)'")

    # ---- Azure VM / disks from IMDS
    $vm = $null
    try {
        $c = (Get-ImdsInstance).compute
        $vm = [ordered]@{
            name = $c.name; vmSize = $c.vmSize; location = $c.location; zone = $c.zone; osType = $c.osType
            resourceDiskMB = $c.storageProfile.resourceDisk.size
            osDisk = [ordered]@{ sizeGB = $c.storageProfile.osDisk.diskSizeGB; caching = $c.storageProfile.osDisk.caching; sku = $c.storageProfile.osDisk.managedDisk.storageAccountType }
            dataDisks = @($c.storageProfile.dataDisks | ForEach-Object {
                    $limits = Get-PremiumSsdLimits -SizeGB ([double]$_.diskSizeGB)
                    [ordered]@{ lun = [int]$_.lun; name = $_.name; sizeGB = [int]$_.diskSizeGB; caching = $_.caching; sku = $_.managedDisk.storageAccountType
                        tier = $limits.Tier; provisionedIops = $limits.ProvisionedIops; provisionedMBps = $limits.ProvisionedMBps }
                })
        }
    }
    catch { Write-BenchLog "IMDS query failed: $($_.Exception.Message)" 'WARN' }

    # ---- volumes + drive-letter -> LUN
    $lunMap = Get-DiskLunMap
    $volumes = @(Get-Volume | Where-Object { $_.DriveLetter } | Sort-Object DriveLetter | ForEach-Object {
            $v = $_
            $part = Get-Partition -DriveLetter $v.DriveLetter -ErrorAction SilentlyContinue
            $diskNo = if ($part) { [int]$part.DiskNumber } else { $null }
            $alloc = (Get-CimInstance Win32_Volume -Filter ("DriveLetter='{0}:'" -f $v.DriveLetter) -ErrorAction SilentlyContinue).BlockSize
            [ordered]@{
                drive = ('{0}:' -f $v.DriveLetter); label = $v.FileSystemLabel; fs = $v.FileSystem
                sizeGB = [math]::Round($v.Size / 1GB, 1); freeGB = [math]::Round($v.SizeRemaining / 1GB, 1)
                allocationUnitKB = if ($alloc) { [int]($alloc / 1024) } else { $null }
                diskNumber = $diskNo; lun = if ($diskNo -ne $null -and $lunMap.ContainsKey($diskNo)) { $lunMap[$diskNo].Lun } else { $null }
            }
        })

    $power = (& powercfg.exe /getactivescheme 2>&1 | Out-String).Trim()
    $os = Get-CimInstance Win32_OperatingSystem

    $snapshot = [ordered]@{
        capturedUtc = (Get-Date).ToUniversalTime().ToString('o')
        computerName = $env:COMPUTERNAME
        windows = [ordered]@{ caption = $os.Caption; version = $os.Version; build = $os.BuildNumber; powerPlan = $power }
        sql = $sql
        spConfigure = $conf
        tempdbFiles = $tempdb
        benchDbFiles = $benchFiles
        benchDb = $benchDb
        vm = $vm
        volumes = $volumes
        benchConfig = $cfg
    }
    $dir = Split-Path -Parent $OutFile
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    ($snapshot | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $OutFile -Encoding UTF8
    Write-BenchLog "Configuration snapshot written to $OutFile"
    Write-Output 'BENCH_RESULT=OK'
}
catch {
    Write-BenchLog "Collect-Config failed: $($_.Exception.Message)" 'ERROR'
    Write-Output 'BENCH_RESULT=FAIL'
    exit 1
}
