<#
.SYNOPSIS
  Background sampler used during a benchmark run. Every -IntervalSec it appends one compact JSON line to -OutFile:
    * cumulative sys.dm_io_virtual_file_stats for tempdb and the benchmark database (per file),
    * tempdb space / log usage,
    * Windows LogicalDisk counters (IOPS, throughput, latency, queue length) for the given drives, CPU and free memory.
  Stops when -StopFile exists (or after -MaxMinutes). Deltas / percentiles are computed afterwards by Start-BenchRun.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$OutFile,
    [Parameter(Mandatory)][string]$StopFile,
    [string]$Drives = '',
    [string]$BenchDb = 'EprBench',
    [int]$IntervalSec = 5,
    [int]$MaxMinutes = 240
)

. "$PSScriptRoot\Common.ps1"

$driveCounters = [ordered]@{
    ReadsPerSec = 'Disk Reads/sec'; WritesPerSec = 'Disk Writes/sec'
    ReadBytesPerSec = 'Disk Read Bytes/sec'; WriteBytesPerSec = 'Disk Write Bytes/sec'
    SecPerRead = 'Avg. Disk sec/Read'; SecPerWrite = 'Avg. Disk sec/Write'
    QueueLength = 'Current Disk Queue Length'
}

$counters = @{}
foreach ($d in ($Drives.Split(',') | Where-Object { $_ } | Select-Object -Unique)) {
    $inst = $d.TrimEnd('\')
    foreach ($k in $driveCounters.Keys) {
        try {
            $pc = New-Object System.Diagnostics.PerformanceCounter('LogicalDisk', $driveCounters[$k], $inst, $true)
            [void]$pc.NextValue()
            $counters["$inst|$k"] = $pc
        }
        catch { }
    }
}
$cpu = $null; $mem = $null
try { $cpu = New-Object System.Diagnostics.PerformanceCounter('Processor', '% Processor Time', '_Total', $true); [void]$cpu.NextValue() } catch { }
try { $mem = New-Object System.Diagnostics.PerformanceCounter('Memory', 'Available MBytes', $null, $true) } catch { }

$fileStatsSql = @'
SELECT file_id, num_of_reads AS r, num_of_bytes_read AS rb, io_stall_read_ms AS rs,
       num_of_writes AS w, num_of_bytes_written AS wb, io_stall_write_ms AS ws
FROM sys.dm_io_virtual_file_stats({0}, NULL)
'@
$spaceSql = @'
SELECT SUM(user_object_reserved_page_count) * 8.0 / 1024 AS userMB,
       SUM(internal_object_reserved_page_count) * 8.0 / 1024 AS internalMB,
       SUM(version_store_reserved_page_count) * 8.0 / 1024 AS versionMB,
       SUM(unallocated_extent_page_count) * 8.0 / 1024 AS freeMB,
       SUM(total_page_count) * 8.0 / 1024 AS totalMB
FROM tempdb.sys.dm_db_file_space_usage
'@
$logSql = 'SELECT used_log_space_in_bytes / 1048576.0 AS usedMB, total_log_size_in_bytes / 1048576.0 AS totalMB FROM tempdb.sys.dm_db_log_space_usage'

function ConvertTo-Plain($rows) { @($rows | ForEach-Object { $o = [ordered]@{}; $_.PSObject.Properties | ForEach-Object { $o[$_.Name] = $_.Value }; $o }) }

# Append with FileShare.ReadWrite and retry: Start-BenchRun reads this file while the sampler is still writing, and a plain Add-Content would throw and end the sampler.
function Write-SampleLine([string]$Path, [string]$Line) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($Line + "`r`n")
    for ($try = 0; $try -lt 10; $try++) {
        $fs = $null
        try {
            $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
            $fs.Write($bytes, 0, $bytes.Length)
            return
        }
        catch { Start-Sleep -Milliseconds 200 }
        finally { if ($fs) { $fs.Dispose() } }
    }
}

$conn = $null
$deadline = (Get-Date).AddMinutes($MaxMinutes)
$rounds = 0
while (-not (Test-Path -LiteralPath $StopFile) -and (Get-Date) -lt $deadline) {
    $tickStart = Get-Date
    $row = [ordered]@{ t = $tickStart.ToUniversalTime().ToString('o') }
    try {
        if (-not $conn -or $conn.State -ne 'Open') { $conn = New-SqlConnection }
        $row.tempdb = ConvertTo-Plain (Invoke-Sql -Connection $conn -Query ($fileStatsSql -f 2))
        $row.bench = ConvertTo-Plain (Invoke-Sql -Connection $conn -Query ($fileStatsSql -f "DB_ID(N'$BenchDb')"))
        $row.space = @(ConvertTo-Plain (Invoke-Sql -Connection $conn -Query $spaceSql))[0]
        $row.log = @(ConvertTo-Plain (Invoke-Sql -Connection $conn -Query $logSql))[0]
    }
    catch {
        $row.sqlError = $_.Exception.Message
        try { if ($conn) { $conn.Dispose() } } catch { }
        $conn = $null
    }
    $os = [ordered]@{}
    foreach ($key in $counters.Keys) {
        $drive, $name = $key.Split('|')
        if (-not $os.Contains($drive)) { $os[$drive] = [ordered]@{} }
        try { $os[$drive][$name] = [math]::Round($counters[$key].NextValue(), 6) } catch { }
    }
    $row.os = $os
    try { if ($cpu) { $row.cpuPct = [math]::Round($cpu.NextValue(), 2) } } catch { }
    try { if ($mem) { $row.availMemMB = [math]::Round($mem.NextValue(), 0) } } catch { }

    Write-SampleLine -Path $OutFile -Line ($row | ConvertTo-Json -Compress -Depth 6)
    $rounds++

    $sleepMs = [int]($IntervalSec * 1000 - ((Get-Date) - $tickStart).TotalMilliseconds)
    if ($sleepMs -gt 0) { Start-Sleep -Milliseconds $sleepMs }
}
if ($conn) { $conn.Dispose() }
Write-BenchLog "Sampler stopped after $rounds samples."
