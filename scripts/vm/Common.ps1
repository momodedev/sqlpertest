<#
.SYNOPSIS
  Shared helpers for every script that runs ON the SQL Server VM (Windows PowerShell 5.1).
  Dot-source it:  . "$PSScriptRoot\Common.ps1"
#>

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$script:BenchRoot   = 'C:\bench'
$script:ConfigPath  = Join-Path $script:BenchRoot 'config.json'
$script:LogDir      = Join-Path $script:BenchRoot 'logs'
$script:StatusDir   = Join-Path $script:BenchRoot 'status'
$script:ResultsDir  = Join-Path $script:BenchRoot 'results'

foreach ($d in $script:BenchRoot, $script:LogDir, $script:StatusDir, $script:ResultsDir) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# ------------------------------------------------------------------ logging / config / status

function Write-BenchLog {
    param([Parameter(Mandatory)][string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    $line = '{0:yyyy-MM-dd HH:mm:ss}Z [{1}] {2}' -f (Get-Date).ToUniversalTime(), $Level, $Message
    Write-Output $line
    try { Add-Content -LiteralPath (Join-Path $script:LogDir 'bench.log') -Value $line -Encoding UTF8 } catch { }
}

function Get-BenchConfig {
    if (-not (Test-Path -LiteralPath $script:ConfigPath)) { throw "Config file not found: $($script:ConfigPath). Run Initialize-Environment.ps1 first." }
    Get-Content -LiteralPath $script:ConfigPath -Raw | ConvertFrom-Json
}

function Set-BenchStatus {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('Running', 'Completed', 'Failed')][string]$State,
        [string]$Step = '',
        [string]$Message = '',
        [hashtable]$Extra = @{}
    )
    $o = [ordered]@{ name = $Name; state = $State; step = $Step; message = $Message; updatedUtc = (Get-Date).ToUniversalTime().ToString('o') }
    foreach ($k in $Extra.Keys) { $o[$k] = $Extra[$k] }
    $path = Join-Path $script:StatusDir "$Name.json"
    ($o | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $path -Encoding UTF8
}

function Get-Median {
    param([double[]]$Values)
    $v = @($Values | Where-Object { $_ -ne $null } | Sort-Object)
    if ($v.Count -eq 0) { return $null }
    $m = [math]::Floor($v.Count / 2)
    if ($v.Count % 2 -eq 1) { return $v[$m] }
    return ($v[$m - 1] + $v[$m]) / 2
}

function Get-Percentile {
    param([double[]]$Values, [double]$Percentile)
    $v = @($Values | Where-Object { $_ -ne $null } | Sort-Object)
    if ($v.Count -eq 0) { return $null }
    $rank = [math]::Ceiling($Percentile / 100.0 * $v.Count)
    if ($rank -lt 1) { $rank = 1 }
    return $v[[int]$rank - 1]
}

# ------------------------------------------------------------------ SQL access (Integrated auth, System.Data.SqlClient)

function New-SqlConnection {
    param([string]$Database = 'master', [string]$Server = '.', [string]$User, [string]$Password)
    $cs = "Server=$Server;Database=$Database;Application Name=SqlTempdbBench;Connect Timeout=30;Encrypt=False;TrustServerCertificate=True;"
    if ($User) { $cs += "User ID=$User;Password=$Password;" } else { $cs += 'Integrated Security=SSPI;' }
    $c = New-Object System.Data.SqlClient.SqlConnection $cs
    $c.Open()
    return $c
}

function ConvertTo-RowObjects {
    param([System.Data.DataTable]$Table)
    foreach ($r in $Table.Rows) {
        $o = [ordered]@{}
        foreach ($col in $Table.Columns) {
            $v = $r[$col.ColumnName]
            if ($v -is [System.DBNull]) { $v = $null }
            $o[$col.ColumnName] = $v
        }
        [pscustomobject]$o
    }
}

function Invoke-Sql {
    <# Runs one batch. Returns row objects (or nothing with -NonQuery). #>
    param(
        [Parameter(Mandatory)][string]$Query,
        [string]$Database = 'master',
        [int]$TimeoutSec = 0,
        [switch]$NonQuery,
        [hashtable]$Parameters = @{},
        [System.Data.SqlClient.SqlConnection]$Connection,
        [string]$User, [string]$Password
    )
    $own = $false
    if (-not $Connection) { $Connection = New-SqlConnection -Database $Database -User $User -Password $Password; $own = $true }
    try {
        $cmd = $Connection.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = $TimeoutSec
        foreach ($k in $Parameters.Keys) { [void]$cmd.Parameters.AddWithValue("@$k", $Parameters[$k]) }
        if ($NonQuery) { [void]$cmd.ExecuteNonQuery(); return }
        $da = New-Object System.Data.SqlClient.SqlDataAdapter $cmd
        $dt = New-Object System.Data.DataTable
        [void]$da.Fill($dt)
        ConvertTo-RowObjects -Table $dt
    }
    finally { if ($own) { $Connection.Dispose() } }
}

function Expand-SqlTemplate {
    param([Parameter(Mandatory)][string]$Text, [hashtable]$Tokens = @{})
    foreach ($k in $Tokens.Keys) { $Text = $Text.Replace('{{' + $k + '}}', [string]$Tokens[$k]) }
    if ($Text -match '\{\{[A-Za-z0-9_]+\}\}') { throw "Unresolved token in SQL template: $($Matches[0])" }
    return $Text
}

function Invoke-SqlScriptFile {
    <# Executes a .sql file that uses GO separators. {{Token}} placeholders are substituted first. #>
    param([Parameter(Mandatory)][string]$Path, [string]$Database = 'master', [hashtable]$Tokens = @{}, [int]$TimeoutSec = 0, [string]$User, [string]$Password)
    $text = Expand-SqlTemplate -Text (Get-Content -LiteralPath $Path -Raw) -Tokens $Tokens
    $batches = [regex]::Split($text, '(?im)^\s*GO\s*(?:--.*)?$') | Where-Object { $_.Trim().Length -gt 0 }
    $conn = New-SqlConnection -Database $Database -User $User -Password $Password
    try {
        foreach ($b in $batches) { Invoke-Sql -Query $b -NonQuery -Connection $conn -TimeoutSec $TimeoutSec }
    }
    finally { $conn.Dispose() }
}

# ------------------------------------------------------------------ SQL Server service helpers

function Get-SqlServiceInfo {
    $svc = Get-CimInstance Win32_Service -Filter "Name='MSSQLSERVER'"
    if (-not $svc) { throw 'Default SQL Server instance (MSSQLSERVER) not found.' }
    $agent = Get-CimInstance Win32_Service -Filter "Name='SQLSERVERAGENT'"
    [pscustomobject]@{ Account = $svc.StartName; StartMode = $svc.StartMode; State = $svc.State; AgentStartMode = $agent.StartMode; AgentState = $agent.State }
}

function Wait-SqlReady {
    param([int]$TimeoutSec = 600)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $c = New-SqlConnection
            try { [void](Invoke-Sql -Query 'SELECT 1' -Connection $c); return $true } finally { $c.Dispose() }
        }
        catch { Start-Sleep -Seconds 5 }
    }
    throw "SQL Server did not accept connections within $TimeoutSec seconds."
}

function Restart-SqlServerStack {
    Write-BenchLog 'Stopping SQL Server Agent and SQL Server...'
    Stop-Service -Name SQLSERVERAGENT -Force -ErrorAction SilentlyContinue
    Stop-Service -Name MSSQLSERVER -Force
    Write-BenchLog 'Starting SQL Server...'
    Start-Service -Name MSSQLSERVER
    Wait-SqlReady | Out-Null
    Start-Service -Name SQLSERVERAGENT -ErrorAction SilentlyContinue
    Write-BenchLog 'SQL Server is accepting connections.'
}

function Grant-SqlServiceAcl {
    param([Parameter(Mandatory)][string]$Path)
    $acct = (Get-SqlServiceInfo).Account
    $out = & icacls.exe $Path /grant "${acct}:(OI)(CI)F" /C 2>&1
    if ($LASTEXITCODE -ne 0) { throw "icacls failed for $Path ($acct): $out" }
}

# ------------------------------------------------------------------ tempdb helpers

function Get-TempdbFiles {
    $q = @'
SELECT f.file_id, f.name, f.physical_name, f.type_desc,
       f.size * 8.0 / 1024 AS SizeMB,
       CASE WHEN f.is_percent_growth = 1 THEN f.growth ELSE f.growth * 8.0 / 1024 END AS GrowthValue,
       f.is_percent_growth AS IsPercentGrowth,
       m.size * 8.0 / 1024 AS InitialSizeMB
FROM tempdb.sys.database_files AS f
JOIN sys.master_files AS m ON m.database_id = 2 AND m.file_id = f.file_id
ORDER BY f.file_id
'@
    Invoke-Sql -Query $q
}

function Test-TempdbLayout {
    <# Verifies tempdb files are all under $Root with the configured count, equal sizes and fixed-MB growth. #>
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)]$Config)
    $files = @(Get-TempdbFiles)
    $data = @($files | Where-Object { $_.type_desc -eq 'ROWS' })
    $log = @($files | Where-Object { $_.type_desc -eq 'LOG' })
    $rootNorm = $Root.TrimEnd('\').ToLowerInvariant() + '\'
    $outside = @($files | Where-Object { -not $_.physical_name.ToLowerInvariant().StartsWith($rootNorm) })
    $sizes = @($data | ForEach-Object { [math]::Round($_.SizeMB, 0) } | Select-Object -Unique)
    $problems = @()
    if ($data.Count -ne [int]$Config.TempDbFileCount) { $problems += "data file count is $($data.Count), expected $($Config.TempDbFileCount)" }
    if ($log.Count -ne 1) { $problems += "log file count is $($log.Count), expected 1" }
    if ($outside.Count -gt 0) { $problems += ('files outside {0}: {1}' -f $Root, (($outside | ForEach-Object { $_.physical_name }) -join ', ')) }
    if ($sizes.Count -gt 1) { $problems += "data files are not equal size ($($sizes -join ','))" }
    if (@($files | Where-Object { $_.IsPercentGrowth -eq 1 }).Count -gt 0) { $problems += 'a tempdb file uses percent growth' }
    [pscustomobject]@{ Ok = ($problems.Count -eq 0); Problems = $problems; DataFiles = $data.Count; LogFiles = $log.Count; Files = $files }
}

function Get-TempdbRoot {
    param([Parameter(Mandatory)][ValidateSet('K', 'Local')][string]$Location, [Parameter(Mandatory)]$Config)
    if ($Location -eq 'K') { return ('{0}\{1}' -f $Config.TempDbDrive, $Config.TempDbFolderName) }
    return ('{0}\{1}' -f (Get-LocalTempDrive -Config $Config), $Config.TempDbFolderName)
}

function Get-LocalTempDrive {
    param([Parameter(Mandatory)]$Config)
    # The ephemeral disk is labelled "Temporary Storage" on Azure Windows VMs; fall back to the configured letter.
    $v = Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.FileSystemLabel -eq 'Temporary Storage' -and $_.DriveLetter } | Select-Object -First 1
    if ($v) { return ('{0}:' -f $v.DriveLetter) }
    return $Config.LocalTempDrive
}

# ------------------------------------------------------------------ Azure helpers (IMDS / Blob through the VM managed identity)

function Get-ImdsInstance {
    Invoke-RestMethod -UseBasicParsing -Headers @{ Metadata = 'true' } -Uri 'http://169.254.169.254/metadata/instance?api-version=2021-02-01' -TimeoutSec 15
}

function Send-BenchBlob {
    param([Parameter(Mandatory)][string]$LocalPath, [Parameter(Mandatory)][string]$BlobName, [int]$MaxWaitMin = 12)
    $cfg = Get-BenchConfig
    if (-not $cfg.StorageAccount) { Write-BenchLog 'No StorageAccount configured; upload skipped.' 'WARN'; return $false }
    $deadline = (Get-Date).AddMinutes($MaxWaitMin)
    while ($true) {
        try {
            $tok = (Invoke-RestMethod -UseBasicParsing -Headers @{ Metadata = 'true' } -TimeoutSec 15 `
                    -Uri 'http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fstorage.azure.com%2F').access_token
            $uri = 'https://{0}.blob.core.windows.net/{1}/{2}' -f $cfg.StorageAccount, $cfg.ResultsContainer, $BlobName
            Invoke-RestMethod -UseBasicParsing -Method Put -Uri $uri -InFile $LocalPath -ContentType 'application/octet-stream' -Headers @{
                Authorization = "Bearer $tok"; 'x-ms-version' = '2021-08-06'; 'x-ms-blob-type' = 'BlockBlob' } | Out-Null
            return $true
        }
        catch {
            if ((Get-Date) -gt $deadline) { Write-BenchLog "Blob upload failed for ${BlobName}: $($_.Exception.Message)" 'ERROR'; return $false }
            Start-Sleep -Seconds 20   # RBAC assignments can take several minutes to propagate
        }
    }
}

function Send-BenchFolder {
    <# Optional Blob archive. Stops at the first failure so an unreachable account does not stall the run for minutes per file. #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Prefix)
    foreach ($f in Get-ChildItem -LiteralPath $Path -File -Recurse) {
        $rel = $f.FullName.Substring($Path.TrimEnd('\').Length).TrimStart('\').Replace('\', '/')
        if (-not (Send-BenchBlob -LocalPath $f.FullName -BlobName ("{0}/{1}" -f $Prefix.TrimEnd('/'), $rel) -MaxWaitMin 2)) { return $false }
    }
    return $true
}

# ------------------------------------------------------------------ storage metadata

function Get-PremiumSsdLimits {
    <# Provisioned limits of a Premium SSD (v1) by size. Used for the pre-benchmark configuration record. #>
    param([double]$SizeGB)
    $t = @(
        @{ Max = 4;     Tier = 'P1';  Iops = 120;   MBps = 25 }
        @{ Max = 8;     Tier = 'P2';  Iops = 120;   MBps = 25 }
        @{ Max = 16;    Tier = 'P3';  Iops = 120;   MBps = 25 }
        @{ Max = 32;    Tier = 'P4';  Iops = 120;   MBps = 25 }
        @{ Max = 64;    Tier = 'P6';  Iops = 240;   MBps = 50 }
        @{ Max = 128;   Tier = 'P10'; Iops = 500;   MBps = 100 }
        @{ Max = 256;   Tier = 'P15'; Iops = 1100;  MBps = 125 }
        @{ Max = 512;   Tier = 'P20'; Iops = 2300;  MBps = 150 }
        @{ Max = 1024;  Tier = 'P30'; Iops = 5000;  MBps = 200 }
        @{ Max = 2048;  Tier = 'P40'; Iops = 7500;  MBps = 250 }
        @{ Max = 4096;  Tier = 'P50'; Iops = 7500;  MBps = 250 }
        @{ Max = 8192;  Tier = 'P60'; Iops = 16000; MBps = 500 }
        @{ Max = 16384; Tier = 'P70'; Iops = 18000; MBps = 750 }
        @{ Max = 32767; Tier = 'P80'; Iops = 20000; MBps = 900 }
    )
    foreach ($e in $t) { if ($SizeGB -le $e.Max) { return [pscustomobject]@{ Tier = $e.Tier; ProvisionedIops = $e.Iops; ProvisionedMBps = $e.MBps } } }
    return $null
}

function Get-DiskLunMap {
    <# Maps Windows disk numbers to Azure data-disk LUNs using Win32_DiskDrive (works for SCSI-attached disks). #>
    $map = @{}
    foreach ($d in Get-CimInstance Win32_DiskDrive) {
        if ($d.DeviceID -match 'PHYSICALDRIVE(\d+)$') {
            $map[[int]$Matches[1]] = [pscustomobject]@{ DiskNumber = [int]$Matches[1]; ScsiPort = $d.SCSIPort; ScsiBus = $d.SCSIBus; ScsiTarget = $d.SCSITargetId; Lun = $d.SCSILogicalUnit; SizeBytes = [int64]$d.Size; Model = $d.Model }
        }
    }
    return $map
}
