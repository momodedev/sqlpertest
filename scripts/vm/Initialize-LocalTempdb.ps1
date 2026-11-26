<#
.SYNOPSIS
  Idempotent boot-time automation for tempdb on the local ephemeral SSD/NVMe (Test C).
  1 wait for the temp disk -> 2 create <drive>\SQLTempDB -> 3 restore the SQL service-account ACL ->
  4 verify the folder is writable and big enough -> 5 start SQL Server (+ Agent) -> 6 verify the tempdb
  files -> 7 raise an alert (Application event log, log file, optional webhook) on failure.
  Exit code 0 = healthy, 1 = failed.
#>
[CmdletBinding()]
param([int]$DiskWaitSec = 600)

. "$PSScriptRoot\Common.ps1"

$source = 'SqlTempdbInit'
if (-not [System.Diagnostics.EventLog]::SourceExists($source)) { New-EventLog -LogName Application -Source $source }

function Send-TempdbAlert {
    param([string]$Message, [switch]$IsError)
    $type = if ($IsError) { 'Error' } else { 'Information' }
    $id = if ($IsError) { 1001 } else { 1000 }
    try { Write-EventLog -LogName Application -Source $source -EventId $id -EntryType $type -Message $Message } catch { }
    if ($IsError) {
        $cfg = Get-BenchConfig
        if ($cfg.PSObject.Properties.Name -contains 'AlertWebhookUrl' -and $cfg.AlertWebhookUrl) {
            try {
                $body = @{ text = "SQL tempdb init FAILED on $env:COMPUTERNAME : $Message" } | ConvertTo-Json
                Invoke-RestMethod -Method Post -Uri $cfg.AlertWebhookUrl -Body $body -ContentType 'application/json' -TimeoutSec 20 | Out-Null
            }
            catch { Write-BenchLog "Webhook alert failed: $($_.Exception.Message)" 'WARN' }
        }
    }
}

try {
    $cfg = Get-BenchConfig
    $requiredGB = ([int]$cfg.TempDbFileCount * [int]$cfg.TempDbFileSizeMB + [int]$cfg.TempDbLogSizeMB) / 1024
    Write-BenchLog "tempdb init started on $env:COMPUTERNAME"

    # 1. temp disk present
    $deadline = (Get-Date).AddSeconds($DiskWaitSec)
    $drive = $null
    while ((Get-Date) -lt $deadline) {
        $d = Get-LocalTempDrive -Config $cfg
        if ($d -and (Test-Path -LiteralPath "$d\")) { $drive = $d; break }
        Start-Sleep -Seconds 5
    }
    if (-not $drive) { throw "Ephemeral temp disk was not available within $DiskWaitSec seconds." }
    $root = '{0}\{1}' -f $drive, $cfg.TempDbFolderName

    # 2. directory
    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null; Write-BenchLog "Created $root" }

    # 3. ACL for the SQL Server service account
    Grant-SqlServiceAcl -Path $root

    # 4. writable + capacity
    $probe = Join-Path $root '.write-test'
    Set-Content -LiteralPath $probe -Value 'ok'; Remove-Item -LiteralPath $probe -Force
    $vol = Get-Volume -DriveLetter $drive.TrimEnd(':')
    $existingGB = ((Get-ChildItem -LiteralPath $root -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum) / 1GB
    if (($vol.SizeRemaining / 1GB + $existingGB) -lt $requiredGB) {
        throw ('Not enough space on {0}: {1:N0} GB available, {2:N0} GB required.' -f $drive, ($vol.SizeRemaining / 1GB + $existingGB), $requiredGB)
    }

    # 5. start SQL Server (+ Agent)
    $started = $false
    for ($i = 1; $i -le 3 -and -not $started; $i++) {
        try {
            if ((Get-Service MSSQLSERVER).Status -ne 'Running') { Start-Service MSSQLSERVER }
            $started = $true
        }
        catch { Write-BenchLog "Start attempt $i failed: $($_.Exception.Message)" 'WARN'; Start-Sleep -Seconds 10 }
    }
    if (-not $started) { throw 'SQL Server service could not be started.' }
    Wait-SqlReady -TimeoutSec 600 | Out-Null
    if ((Get-Service SQLSERVERAGENT).Status -ne 'Running') { Start-Service SQLSERVERAGENT -ErrorAction SilentlyContinue }

    # 6. verify tempdb files
    $check = Test-TempdbLayout -Root $root -Config $cfg
    if (-not $check.Ok) { throw ('tempdb verification failed: ' + ($check.Problems -join '; ')) }

    $msg = "tempdb is healthy on ${root}: $($check.DataFiles) data files + $($check.LogFiles) log file."
    Write-BenchLog $msg
    Send-TempdbAlert -Message $msg
    exit 0
}
catch {
    $m = "tempdb init FAILED: $($_.Exception.Message)"
    Write-BenchLog $m 'ERROR'
    Send-TempdbAlert -Message $m -IsError   # 7. alert
    exit 1
}
