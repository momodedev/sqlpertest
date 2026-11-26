<#
.SYNOPSIS
  Runs one benchmark configuration (Test B = tempdb on the K: managed disk, Test C = tempdb on the local ephemeral disk)
  as described in the test plan: layout check -> configuration snapshot -> sampler -> 1 warm-up + 3 measured runs
  -> per-run deltas (tempdb I/O, waits, spills, CPU/reads) -> summary with medians -> upload to Blob.
  Long running: start it through Start-DetachedJob.ps1 (status name "Run-<Test>").
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('B', 'C')][string]$Test,
    [Parameter(Mandatory)][string]$RunId,
    [int]$WarmupRuns = 1,
    [int]$MeasuredRuns = 3,
    [int]$SampleIntervalSec = 5,
    [switch]$NoUpload
)

. "$PSScriptRoot\Common.ps1"

$statusName = "Run-$Test"
$GiB = 1073741824.0
$benignWaits = '^(SLEEP_|LAZYWRITER_SLEEP|SQLTRACE_|XE_|BROKER_|REQUEST_FOR_DEADLOCK_SEARCH|CLR_|DIRTY_PAGE_POLL|HADR_|FT_|CHECKPOINT_QUEUE|LOGMGR_QUEUE|WAITFOR|ONDEMAND_TASK_QUEUE|DISPATCHER_QUEUE_SEMAPHORE|PWAIT_|QDS_|SP_SERVER_DIAGNOSTICS_SLEEP|PARALLEL_REDO|SOS_WORK_DISPATCHER|PREEMPTIVE_|WAIT_XTP|MEMORY_ALLOCATION_EXT|RESOURCE_QUEUE|SERVER_IDLE_CHECK|TRACEWRITE|WAIT_FOR_RESULTS|CXCONSUMER|DIAGNOSTICS_|SOS_SCHEDULER_YIELD|SNI_|PVS_PREALLOCATE|VDI_CLIENT_OTHER|MSQL_XP|BACKUPTHREAD|DBMIRROR|EXECSYNC)'
$waitGroups = [ordered]@{
    PAGEIOLATCH = '^PAGEIOLATCH_'; PAGELATCH = '^PAGELATCH_'; WRITELOG = '^WRITELOG$'; RESOURCE_SEMAPHORE = '^RESOURCE_SEMAPHORE$'
    LCK_M = '^LCK_M_'; IO_COMPLETION = '^(ASYNC_)?IO_COMPLETION$'; CXPACKET = '^CXPACKET$'
}
$defaultValidation = 'SELECT COUNT_BIG(*) AS ResultRows, CHECKSUM_AGG(CHECKSUM(ResultKey, Cnt, Amt, RankSum, MaxRunning, GapSum)) AS ResultChecksum, SUM(Amt) AS TotalAmount FROM dbo.EprResult'

function ConvertTo-Utc($v) {
    if ($v -is [datetime]) { return $v.ToUniversalTime() }
    return [datetime]::Parse([string]$v, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
}
function Round2($v) { if ($v -eq $null) { return $null }; return [math]::Round([double]$v, 2) }

# ------------------------------------------------------------------ cumulative snapshots

function Get-Snapshot {
    param($Conn, [string]$BenchDb)
    $snap = [ordered]@{}
    $snap.tempdb = Invoke-Sql -Connection $Conn -Query @'
SELECT SUM(CAST(num_of_reads AS bigint)) AS r, SUM(num_of_bytes_read) AS rb, SUM(io_stall_read_ms) AS rs,
       SUM(CAST(num_of_writes AS bigint)) AS w, SUM(num_of_bytes_written) AS wb, SUM(io_stall_write_ms) AS ws
FROM sys.dm_io_virtual_file_stats(2, NULL)
'@
    $snap.bench = @{}
    foreach ($r in Invoke-Sql -Connection $Conn -Query @"
SELECT mf.type_desc AS kind, SUM(CAST(v.num_of_reads AS bigint)) AS r, SUM(v.num_of_bytes_read) AS rb, SUM(v.io_stall_read_ms) AS rs,
       SUM(CAST(v.num_of_writes AS bigint)) AS w, SUM(v.num_of_bytes_written) AS wb, SUM(v.io_stall_write_ms) AS ws
FROM sys.dm_io_virtual_file_stats(DB_ID(N'$BenchDb'), NULL) AS v
JOIN sys.master_files AS mf ON mf.database_id = v.database_id AND mf.file_id = v.file_id
GROUP BY mf.type_desc
"@) { $snap.bench[$r.kind] = $r }
    $snap.size = @{}
    foreach ($r in Invoke-Sql -Connection $Conn -Query 'SELECT type_desc AS kind, SUM(CAST(size AS bigint)) * 8.0 / 1024 AS mb FROM sys.master_files WHERE database_id = 2 GROUP BY type_desc') { $snap.size[$r.kind] = [double]$r.mb }
    $snap.waits = @{}
    foreach ($r in Invoke-Sql -Connection $Conn -Query 'SELECT wait_type, wait_time_ms, waiting_tasks_count FROM sys.dm_os_wait_stats WHERE waiting_tasks_count > 0') {
        $snap.waits[$r.wait_type] = @([double]$r.wait_time_ms, [double]$r.waiting_tasks_count)
    }
    $q = 'SELECT ISNULL(SUM(total_worker_time), 0) / 1000.0 AS cpuMs, ISNULL(SUM(total_logical_reads), 0) AS lr, ISNULL(SUM(total_physical_reads), 0) AS pr, ISNULL(SUM(total_logical_writes), 0) AS lw FROM sys.dm_exec_query_stats'
    $snap.qs = @(Invoke-Sql -Connection $Conn -Query $q)[0]
    return $snap
}

function Get-Delta($a, $b) { [math]::Max(0.0, [double]$b - [double]$a) }

# ------------------------------------------------------------------ sampler-derived statistics

function Get-SampleStats {
    param($Samples, [datetime]$From, [datetime]$To)
    $win = @($Samples | Where-Object { $_.tUtc -ge $From -and $_.tUtc -le $To })
    $res = [ordered]@{ sampleCount = $win.Count }
    $rl = New-Object System.Collections.Generic.List[double]; $wl = New-Object System.Collections.Generic.List[double]
    $bwl = New-Object System.Collections.Generic.List[double]   # bench log write latency
    for ($k = 1; $k -lt $win.Count; $k++) {
        $p = $win[$k - 1]; $c = $win[$k]
        if (-not $p.tempdb -or -not $c.tempdb) { continue }
        $f = @{ r = 0.0; rs = 0.0; w = 0.0; ws = 0.0 }
        foreach ($cf in @($c.tempdb)) {
            $pf = @($p.tempdb) | Where-Object { $_.file_id -eq $cf.file_id } | Select-Object -First 1
            if (-not $pf) { continue }
            $f.r += [math]::Max(0, $cf.r - $pf.r); $f.rs += [math]::Max(0, $cf.rs - $pf.rs)
            $f.w += [math]::Max(0, $cf.w - $pf.w); $f.ws += [math]::Max(0, $cf.ws - $pf.ws)
        }
        if ($f.r -ge 20) { $rl.Add($f.rs / $f.r) }
        if ($f.w -ge 20) { $wl.Add($f.ws / $f.w) }
        if ($p.bench -and $c.bench) {
            # the benchmark log file is the one with the highest file_id (data file is 1)
            $cl = @($c.bench | Sort-Object file_id | Select-Object -Last 1); $pl = @($p.bench | Where-Object { $_.file_id -eq $cl[0].file_id } | Select-Object -First 1)
            if ($pl) { $dw = $cl[0].w - $pl.w; if ($dw -ge 20) { $bwl.Add(($cl[0].ws - $pl.ws) / $dw) } }
        }
    }
    $res.tempdbP95ReadMs = Round2 (Get-Percentile -Values $rl.ToArray() -Percentile 95)
    $res.tempdbP95WriteMs = Round2 (Get-Percentile -Values $wl.ToArray() -Percentile 95)
    $res.tempdbMaxWriteMs = Round2 (($wl | Measure-Object -Maximum).Maximum)
    $res.benchLogP95WriteMs = Round2 (Get-Percentile -Values $bwl.ToArray() -Percentile 95)

    $usedMax = 0.0; $logMax = 0.0; $totMax = 0.0; $intMax = 0.0; $userMax = 0.0
    foreach ($s in $win) {
        if ($s.space) {
            $u = [double]$s.space.userMB + [double]$s.space.internalMB + [double]$s.space.versionMB
            if ($u -gt $usedMax) { $usedMax = $u }
            if ([double]$s.space.internalMB -gt $intMax) { $intMax = [double]$s.space.internalMB }
            if ([double]$s.space.userMB -gt $userMax) { $userMax = [double]$s.space.userMB }
            if ([double]$s.space.totalMB -gt $totMax) { $totMax = [double]$s.space.totalMB }
        }
        if ($s.log -and [double]$s.log.usedMB -gt $logMax) { $logMax = [double]$s.log.usedMB }
    }
    $res.tempdbPeakUsedMB = Round2 $usedMax
    $res.tempdbInternalPeakMB = Round2 $intMax   # sort / hash spill work files and work tables (sys.dm_db_file_space_usage, 5 s samples)
    $res.tempdbUserPeakMB = Round2 $userMax      # #temp tables and table variables
    $res.tempdbLogPeakUsedMB = Round2 $logMax
    $res.tempdbDataSizeMB = Round2 $totMax
    $cpus = @($win | Where-Object { $_.cpuPct -ne $null } | ForEach-Object { [double]$_.cpuPct })
    if ($cpus.Count) { $res.cpuPctAvg = Round2 (($cpus | Measure-Object -Average).Average); $res.cpuPctMax = Round2 (($cpus | Measure-Object -Maximum).Maximum) }

    $os = [ordered]@{}
    $drives = @($win | Where-Object { $_.os } | ForEach-Object { $_.os.PSObject.Properties.Name } | Select-Object -Unique)
    foreach ($d in $drives) {
        $iops = @(); $mbps = @(); $rlat = @(); $wlat = @(); $q = @()
        foreach ($s in $win) {
            $o = $s.os.$d; if (-not $o) { continue }
            $iops += ([double]$o.ReadsPerSec + [double]$o.WritesPerSec)
            $mbps += (([double]$o.ReadBytesPerSec + [double]$o.WriteBytesPerSec) / 1MB)
            if ([double]$o.ReadsPerSec -gt 1) { $rlat += [double]$o.SecPerRead * 1000 }
            if ([double]$o.WritesPerSec -gt 1) { $wlat += [double]$o.SecPerWrite * 1000 }
            $q += [double]$o.QueueLength
        }
        if (-not $iops.Count) { continue }
        $os[$d] = [ordered]@{
            iopsAvg = Round2 (($iops | Measure-Object -Average).Average); iopsMax = Round2 (($iops | Measure-Object -Maximum).Maximum); iopsP95 = Round2 (Get-Percentile -Values $iops -Percentile 95)
            mbpsAvg = Round2 (($mbps | Measure-Object -Average).Average); mbpsMax = Round2 (($mbps | Measure-Object -Maximum).Maximum)
            readLatMsAvg = if ($rlat.Count) { Round2 (($rlat | Measure-Object -Average).Average) } else { $null }
            writeLatMsAvg = if ($wlat.Count) { Round2 (($wlat | Measure-Object -Average).Average) } else { $null }
            writeLatMsP95 = if ($wlat.Count) { Round2 (Get-Percentile -Values $wlat -Percentile 95) } else { $null }
            queueAvg = Round2 (($q | Measure-Object -Average).Average); queueMax = Round2 (($q | Measure-Object -Maximum).Maximum)
        }
    }
    $res.osDisks = $os
    return $res
}

# ------------------------------------------------------------------ workload execution

function Invoke-Workload {
    param($Cfg, [string]$Mode, $Conn, [string]$LogDir)
    switch ($Mode) {
        'Synthetic' {
            Invoke-Sql -Connection $Conn -Query 'EXEC dbo.usp_EPR_Synthetic' -TimeoutSec 0 | Out-Null
            return [pscustomobject]@{ Ok = $true; Message = 'usp_EPR_Synthetic completed' }
        }
        'Command' {
            if (-not $Cfg.EprCommand) { throw 'WorkloadMode=Command requires EprCommand in config.json' }
            $out = & cmd.exe /c $Cfg.EprCommand 2>&1 | Out-String
            Set-Content -LiteralPath (Join-Path $LogDir 'command-output.txt') -Value $out -Encoding UTF8
            return [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Message = "exit code $LASTEXITCODE" }
        }
        'AgentJob' {
            $job = $Cfg.AgentJobName
            if ((Get-Service SQLSERVERAGENT).Status -ne 'Running') { Start-Service SQLSERVERAGENT; Start-Sleep -Seconds 10 }
            $before = [int64](@(Invoke-Sql -Query 'SELECT ISNULL(MAX(instance_id), 0) AS m FROM msdb.dbo.sysjobhistory')[0].m)
            Invoke-Sql -Query 'EXEC msdb.dbo.sp_start_job @job_name = @j' -Parameters @{ j = $job } -NonQuery
            $activeSql = @'
SELECT COUNT(*) AS n FROM msdb.dbo.sysjobactivity AS ja JOIN msdb.dbo.sysjobs AS j ON j.job_id = ja.job_id
WHERE j.name = @j AND ja.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
  AND ja.start_execution_date IS NOT NULL AND ja.stop_execution_date IS NULL
'@
            $histSql = @'
SELECT TOP 1 h.run_status, h.message FROM msdb.dbo.sysjobhistory AS h JOIN msdb.dbo.sysjobs AS j ON j.job_id = h.job_id
WHERE j.name = @j AND h.step_id = 0 AND h.instance_id > @b ORDER BY h.instance_id DESC
'@
            $limit = (Get-Date).AddHours(4)
            $seenRunning = $false
            while ((Get-Date) -lt $limit) {
                Start-Sleep -Seconds 3
                $n = [int](@(Invoke-Sql -Query $activeSql -Parameters @{ j = $job })[0].n)
                if ($n -gt 0) { $seenRunning = $true; continue }
                $h = @(Invoke-Sql -Query $histSql -Parameters @{ j = $job; b = $before })
                if ($h.Count -gt 0) { return [pscustomobject]@{ Ok = ([int]$h[0].run_status -eq 1); Message = ([string]$h[0].message).Trim() } }
                if ($seenRunning) { Start-Sleep -Seconds 3 }
            }
            return [pscustomobject]@{ Ok = $false; Message = 'Agent job did not finish within 4 hours' }
        }
        default { throw "Unknown WorkloadMode '$Mode' (Synthetic | Command | AgentJob)" }
    }
}

function Get-MedianOf($Runs, [scriptblock]$Selector) {
    $vals = @($Runs | ForEach-Object { & $Selector $_ } | Where-Object { $_ -ne $null } | ForEach-Object { [double]$_ })
    if ($vals.Count -eq 0) { return $null }
    return Round2 (Get-Median -Values $vals)
}

# Reads the sampler file without blocking the sampler's appends (Get-Content would deny it write access).
function Read-SampleLines([string]$Path) {
    $fs = $null; $sr = $null
    try {
        $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        $sr = New-Object IO.StreamReader($fs)
        $lines = New-Object System.Collections.Generic.List[string]
        while ($null -ne ($line = $sr.ReadLine())) { if ($line) { $lines.Add($line) } }
        return $lines.ToArray()
    }
    catch { return @() }
    finally { if ($sr) { $sr.Dispose() } elseif ($fs) { $fs.Dispose() } }
}

# ================================================================== main

$sampler = $null
$stopFile = $null
try {
    $cfg = Get-BenchConfig
    $mode = if ($cfg.WorkloadMode) { [string]$cfg.WorkloadMode } else { 'Synthetic' }
    $location = if ($Test -eq 'B') { 'K' } else { 'Local' }
    $outDir = Join-Path $script:ResultsDir ("{0}\Test-{1}" -f $RunId, $Test)
    if (Test-Path -LiteralPath $outDir) { Remove-Item -LiteralPath $outDir -Recurse -Force }
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    $stopFile = Join-Path $outDir 'sampler.stop'
    $samplesFile = Join-Path $outDir 'samples.jsonl'

    Set-BenchStatus -Name $statusName -State Running -Step 'verify' -Message "Verifying tempdb layout for Test $Test"
    Wait-SqlReady -TimeoutSec 300 | Out-Null
    $root = Get-TempdbRoot -Location $location -Config $cfg
    $layout = Test-TempdbLayout -Root $root -Config $cfg
    if (-not $layout.Ok) { throw ("tempdb layout is not valid for Test $Test ($root): " + ($layout.Problems -join '; ')) }
    Write-BenchLog "Test $Test | tempdb root $root | workload $mode"

    Set-BenchStatus -Name $statusName -State Running -Step 'snapshot' -Message 'Collecting configuration snapshot'
    & "$PSScriptRoot\Collect-Config.ps1" -OutFile (Join-Path $outDir 'config-snapshot.json') | Out-Null

    # sampler (separate process so it never competes for the workload connection)
    $drives = (@($cfg.DataDrive, $cfg.LogDrive, $cfg.TempDbDrive, (Get-LocalTempDrive -Config $cfg)) | Where-Object { $_ } | Select-Object -Unique) -join ','
    $argList = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -OutFile "{1}" -StopFile "{2}" -Drives "{3}" -BenchDb "{4}" -IntervalSec {5}' -f `
        (Join-Path $PSScriptRoot 'Sample-Metrics.ps1'), $samplesFile, $stopFile, $drives, $cfg.BenchDb, $SampleIntervalSec
    $sampler = Start-Process -FilePath powershell.exe -ArgumentList $argList -WindowStyle Hidden -PassThru
    Start-Sleep -Seconds ($SampleIntervalSec + 3)

    $validationSql = if ($cfg.ValidationQuery) { [string]$cfg.ValidationQuery } else { $defaultValidation }
    $conn = New-SqlConnection -Database $cfg.BenchDb
    $runs = New-Object System.Collections.Generic.List[object]
    $total = $WarmupRuns + $MeasuredRuns
    $clear = ($cfg.ClearCacheBetweenRuns -ne $false)

    for ($i = 0; $i -lt $total; $i++) {
        if ($sampler.HasExited) {
            Write-BenchLog 'Sampler had exited unexpectedly - restarting it' 'WARN'
            $sampler = Start-Process -FilePath powershell.exe -ArgumentList $argList -WindowStyle Hidden -PassThru
            Start-Sleep -Seconds ($SampleIntervalSec + 3)
        }
        $measured = ($i -ge $WarmupRuns)
        $label = if ($measured) { 'run{0}' -f ($i - $WarmupRuns + 1) } else { 'warmup{0}' -f ($i + 1) }
        Set-BenchStatus -Name $statusName -State Running -Step $label -Message ("Test $Test $label ({0}/{1})" -f ($i + 1), $total) -Extra @{ completedRuns = $i; totalRuns = $total }
        Write-BenchLog "== Test $Test $label starting"

        Invoke-Sql -Connection $conn -Query 'CHECKPOINT' -NonQuery -TimeoutSec 0
        Invoke-Sql -Query 'CHECKPOINT' -Database tempdb -NonQuery -TimeoutSec 0
        if ($clear) { Invoke-Sql -Query 'DBCC DROPCLEANBUFFERS' -NonQuery -TimeoutSec 0 }
        Start-Sleep -Seconds ($SampleIntervalSec + 2)

        $mon = New-SqlConnection
        $s0 = Get-Snapshot -Conn $mon -BenchDb $cfg.BenchDb
        $t0 = (Get-Date).ToUniversalTime()
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $ok = $false; $msg = ''
        try { $w = Invoke-Workload -Cfg $cfg -Mode $mode -Conn $conn -LogDir $outDir; $ok = $w.Ok; $msg = $w.Message }
        catch { $msg = $_.Exception.Message; Write-BenchLog "Workload error: $msg" 'ERROR' }
        $sw.Stop()
        $t1 = (Get-Date).ToUniversalTime()
        $s1 = Get-Snapshot -Conn $mon -BenchDb $cfg.BenchDb
        $mon.Dispose()
        Start-Sleep -Seconds ($SampleIntervalSec + 2)   # let the sampler record the end of the window

        $validation = $null
        if ($ok) { try { $validation = @(Invoke-Sql -Connection $conn -Query $validationSql)[0] } catch { $ok = $false; $msg = "validation query failed: $($_.Exception.Message)" } }

        # ---- deltas
        $t = $s1.tempdb; $a = $s0.tempdb
        $tdb = [ordered]@{
            readGB = Round2 ((Get-Delta $a.rb $t.rb) / $GiB); writeGB = Round2 ((Get-Delta $a.wb $t.wb) / $GiB)
            reads = [int64](Get-Delta $a.r $t.r); writes = [int64](Get-Delta $a.w $t.w)
            avgReadMs = $null; avgWriteMs = $null
        }
        if ($tdb.reads -gt 0) { $tdb.avgReadMs = Round2 ((Get-Delta $a.rs $t.rs) / $tdb.reads) }
        if ($tdb.writes -gt 0) { $tdb.avgWriteMs = Round2 ((Get-Delta $a.ws $t.ws) / $tdb.writes) }

        $benchRes = [ordered]@{}
        foreach ($kind in 'ROWS', 'LOG') {
            if ($s0.bench.ContainsKey($kind) -and $s1.bench.ContainsKey($kind)) {
                $x = $s0.bench[$kind]; $y = $s1.bench[$kind]
                $rd = Get-Delta $x.r $y.r; $wr = Get-Delta $x.w $y.w
                $benchRes[$kind] = [ordered]@{
                    readGB = Round2 ((Get-Delta $x.rb $y.rb) / $GiB); writeGB = Round2 ((Get-Delta $x.wb $y.wb) / $GiB)
                    avgReadMs = if ($rd -gt 0) { Round2 ((Get-Delta $x.rs $y.rs) / $rd) } else { $null }
                    avgWriteMs = if ($wr -gt 0) { Round2 ((Get-Delta $x.ws $y.ws) / $wr) } else { $null }
                }
            }
        }

        $waitSummary = [ordered]@{}
        foreach ($g in $waitGroups.Keys) { $waitSummary[$g] = [ordered]@{ ms = 0.0; tasks = 0.0 } }
        $top = New-Object System.Collections.Generic.List[object]
        foreach ($k in $s1.waits.Keys) {
            $prev = if ($s0.waits.ContainsKey($k)) { $s0.waits[$k] } else { @(0.0, 0.0) }
            $dms = Get-Delta $prev[0] $s1.waits[$k][0]; $dt = Get-Delta $prev[1] $s1.waits[$k][1]
            if ($dms -le 0) { continue }
            foreach ($g in $waitGroups.Keys) { if ($k -match $waitGroups[$g]) { $waitSummary[$g].ms += $dms; $waitSummary[$g].tasks += $dt } }
            if ($k -notmatch $benignWaits) { $top.Add([pscustomobject]@{ wait = $k; ms = [math]::Round($dms, 0); tasks = [int64]$dt }) }
        }
        foreach ($g in $waitGroups.Keys) { $waitSummary[$g].ms = [math]::Round($waitSummary[$g].ms, 0); $waitSummary[$g].tasks = [int64]$waitSummary[$g].tasks }

        $growth = [ordered]@{
            dataMB = Round2 (Get-Delta $s0.size['ROWS'] $s1.size['ROWS']); logMB = Round2 (Get-Delta $s0.size['LOG'] $s1.size['LOG'])
        }
        $growMb = [double]$cfg.TempDbGrowthMB
        $growEvents = if ($growMb -gt 0) { [math]::Round(($growth.dataMB + $growth.logMB) / $growMb, 0) } else { $null }

        $samples = @(Read-SampleLines $samplesFile | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } } | ForEach-Object { $_ | Add-Member -NotePropertyName tUtc -NotePropertyValue (ConvertTo-Utc $_.t) -PassThru })
        $stats = Get-SampleStats -Samples $samples -From $t0 -To $t1.AddSeconds($SampleIntervalSec)
        $tdb.p95ReadMs = $stats.tempdbP95ReadMs; $tdb.p95WriteMs = $stats.tempdbP95WriteMs; $tdb.maxWriteMs = $stats.tempdbMaxWriteMs

        $run = [ordered]@{
            label = $label; measured = $measured; startUtc = $t0.ToString('o'); endUtc = $t1.ToString('o')
            durationSec = Round2 $sw.Elapsed.TotalSeconds; ok = $ok; message = $msg
            cpuMs = [int64](Get-Delta $s0.qs.cpuMs $s1.qs.cpuMs); logicalReads = [int64](Get-Delta $s0.qs.lr $s1.qs.lr)
            physicalReads = [int64](Get-Delta $s0.qs.pr $s1.qs.pr); logicalWrites = [int64](Get-Delta $s0.qs.lw $s1.qs.lw)
            tempdb = $tdb; benchDb = $benchRes
            tempdbPeak = [ordered]@{ usedMB = $stats.tempdbPeakUsedMB; internalMB = $stats.tempdbInternalPeakMB; userMB = $stats.tempdbUserPeakMB; logUsedMB = $stats.tempdbLogPeakUsedMB; dataSizeMB = $stats.tempdbDataSizeMB; sizeGrowthMB = $growth; autogrowEstimate = $growEvents }
            waits = $waitSummary; topWaits = @($top | Sort-Object ms -Descending | Select-Object -First 8)
            cpuPctAvg = $stats.cpuPctAvg; cpuPctMax = $stats.cpuPctMax; benchLogP95WriteMs = $stats.benchLogP95WriteMs
            osDisks = $stats.osDisks; samples = $stats.sampleCount
            validation = $validation
        }
        $runs.Add([pscustomobject]$run)
        ($run | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath (Join-Path $outDir "$label.json") -Encoding UTF8
        Write-BenchLog ("== Test $Test $label done: {0:N1}s ok={1} tempdb write {2} GB, avg write {3} ms" -f $run.durationSec, $ok, $tdb.writeGB, $tdb.avgWriteMs)
        if (-not $ok) { throw "Run $label failed: $msg" }
    }
    $conn.Dispose()

    # ---- stop the sampler, then summarise
    New-Item -ItemType File -Path $stopFile -Force | Out-Null
    if (-not $sampler.WaitForExit(60000)) { Stop-Process -Id $sampler.Id -Force }

    $m = @($runs | Where-Object { $_.measured })
    $keys = @($runs | Where-Object { $_.validation } | ForEach-Object { ($_.validation.PSObject.Properties | ForEach-Object { [string]$_.Value }) -join '|' })
    $volume = Get-Volume -DriveLetter $root.Substring(0, 1) -ErrorAction SilentlyContinue
    $peakUsed = (@($m | ForEach-Object { [double]$_.tempdbPeak.usedMB + [double]$_.tempdbPeak.logUsedMB }) | Measure-Object -Maximum).Maximum
    $summary = [ordered]@{
        test = $Test; runId = $RunId; workloadMode = $mode; tempdbRoot = $root; measuredRuns = $m.Count; warmupRuns = $WarmupRuns
        completedUtc = (Get-Date).ToUniversalTime().ToString('o')
        durationSec = [ordered]@{ values = @($m | ForEach-Object { $_.durationSec }); median = Get-MedianOf $m { param($r) $r.durationSec } }
        median = [ordered]@{
            durationSec = Get-MedianOf $m { param($r) $r.durationSec }
            cpuMs = Get-MedianOf $m { param($r) $r.cpuMs }
            logicalReads = Get-MedianOf $m { param($r) $r.logicalReads }
            physicalReads = Get-MedianOf $m { param($r) $r.physicalReads }
            logicalWrites = Get-MedianOf $m { param($r) $r.logicalWrites }
            tempdbInternalPeakMB = Get-MedianOf $m { param($r) $r.tempdbPeak.internalMB }
            tempdbReadGB = Get-MedianOf $m { param($r) $r.tempdb.readGB }
            tempdbWriteGB = Get-MedianOf $m { param($r) $r.tempdb.writeGB }
            tempdbAvgReadMs = Get-MedianOf $m { param($r) $r.tempdb.avgReadMs }
            tempdbAvgWriteMs = Get-MedianOf $m { param($r) $r.tempdb.avgWriteMs }
            tempdbP95ReadMs = Get-MedianOf $m { param($r) $r.tempdb.p95ReadMs }
            tempdbP95WriteMs = Get-MedianOf $m { param($r) $r.tempdb.p95WriteMs }
            dataDiskAvgReadMs = Get-MedianOf $m { param($r) $r.benchDb.ROWS.avgReadMs }
            dataDiskReadGB = Get-MedianOf $m { param($r) $r.benchDb.ROWS.readGB }
            logAvgWriteMs = Get-MedianOf $m { param($r) $r.benchDb.LOG.avgWriteMs }
            logP95WriteMs = Get-MedianOf $m { param($r) $r.benchLogP95WriteMs }
            waitMs = [ordered]@{}
            tempdbPeakUsedMB = Get-MedianOf $m { param($r) $r.tempdbPeak.usedMB }
            cpuPctAvg = Get-MedianOf $m { param($r) $r.cpuPctAvg }
        }
        peak = [ordered]@{ tempdbUsedPlusLogMB = Round2 $peakUsed; tempdbPeakGB = Round2 ($peakUsed / 1024); autogrowEstimateTotal = (@($m | ForEach-Object { $_.tempdbPeak.autogrowEstimate }) | Measure-Object -Sum).Sum }
        consistency = [ordered]@{ identical = (@($keys | Select-Object -Unique).Count -eq 1); runsCompared = $keys.Count; keys = @($keys | Select-Object -Unique) }
        tempdbVolume = if ($volume) { [ordered]@{ drive = $root.Substring(0, 2); sizeGB = Round2 ($volume.Size / $GiB); freeGB = Round2 ($volume.SizeRemaining / $GiB) } } else { $null }
        osDisksMedian = [ordered]@{}
        runs = @($runs | ForEach-Object { [ordered]@{ label = $_.label; durationSec = $_.durationSec; ok = $_.ok; startUtc = $_.startUtc; endUtc = $_.endUtc } })
    }
    foreach ($g in $waitGroups.Keys) { $summary.median.waitMs[$g] = Get-MedianOf $m { param($r) $r.waits[$g].ms } }
    $driveNames = @($m | ForEach-Object { if ($_.osDisks) { $_.osDisks.Keys } } | Select-Object -Unique)
    foreach ($d in $driveNames) {
        $o = [ordered]@{}
        foreach ($f in 'iopsAvg', 'iopsMax', 'iopsP95', 'mbpsAvg', 'mbpsMax', 'readLatMsAvg', 'writeLatMsAvg', 'writeLatMsP95', 'queueAvg', 'queueMax') {
            $o[$f] = Get-MedianOf $m { param($r) $disk = $r.osDisks[$d]; if ($disk) { $disk[$f] } }
        }
        $summary.osDisksMedian[$d] = $o
    }
    ($summary | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath (Join-Path $outDir 'summary.json') -Encoding UTF8

    $uploaded = $false
    if (-not $NoUpload -and $cfg.UploadToBlob -eq $true) {
        Set-BenchStatus -Name $statusName -State Running -Step 'upload' -Message 'Uploading results to Blob'
        $uploaded = Send-BenchFolder -Path $outDir -Prefix ("{0}/Test-{1}" -f $RunId, $Test)
    }
    Set-BenchStatus -Name $statusName -State Completed -Step 'done' -Message ("Median EPR duration {0}s" -f $summary.median.durationSec) -Extra @{ summaryPath = (Join-Path $outDir 'summary.json'); uploaded = $uploaded; medianDurationSec = $summary.median.durationSec }
    Write-Output ('BENCH_SUMMARY=' + ($summary.median | ConvertTo-Json -Compress -Depth 4))
    Write-Output 'BENCH_RESULT=OK'
}
catch {
    Write-BenchLog "Start-BenchRun failed: $($_.Exception.Message)" 'ERROR'
    Write-BenchLog $_.ScriptStackTrace 'ERROR'
    Set-BenchStatus -Name $statusName -State Failed -Step 'error' -Message $_.Exception.Message
    Write-Output 'BENCH_RESULT=FAIL'
    exit 1
}
finally {
    if ($stopFile -and -not (Test-Path -LiteralPath $stopFile)) { try { New-Item -ItemType File -Path $stopFile -Force | Out-Null } catch { } }
    if ($sampler -and -not $sampler.HasExited) { try { if (-not $sampler.WaitForExit(30000)) { Stop-Process -Id $sampler.Id -Force } } catch { } }
}
