<#
.SYNOPSIS
  Exports the Azure Monitor platform metrics of the VM for the measured runs of Test B / Test C (1-minute granularity),
  split by LUN, plus the VM SKU limits. Writes results\<RunId>\Test-<B|C>\azure-metrics.json.
  Runs entirely against the Azure control plane (does not use run-command), so it can run while a test is running.

  Metrics: Data Disk IOPS / Bandwidth Consumed %, read / write ops and bytes, queue depth, latency (per LUN);
           VM Cached / Uncached IOPS and Bandwidth Consumed %, CPU, available memory, Temp Disk ops / bytes / latency / queue.
  Per metric and window: avg, p95, max, minutes >= 95 % and the longest consecutive stretch >= 95 % (consumed-% metrics only).

.PARAMETER RunId        Result set (default: results\current-run.txt).
.PARAMETER Test         B, C or both (default both; a test without summary.json is skipped).
.PARAMETER MaxWaitMin   Platform metrics arrive 1-3 minutes late. Wait up to this long for the last minute of the run to appear.
#>
[CmdletBinding()]
param(
    [string]$RunId,
    [ValidateSet('B', 'C')][string[]]$Test = @('B', 'C'),
    [int]$MaxWaitMin = 6
)

. "$PSScriptRoot\Common.ps1"

if (-not $RunId) { $RunId = Get-RunId }
if (-not $RunId) { throw 'No RunId given and results\current-run.txt does not exist.' }
$d = Get-Deployment

$perLunMetrics = @(
    'Data Disk IOPS Consumed Percentage', 'Data Disk Bandwidth Consumed Percentage',
    'Data Disk Read Operations/Sec', 'Data Disk Write Operations/Sec',
    'Data Disk Read Bytes/sec', 'Data Disk Write Bytes/sec', 'Data Disk Queue Depth', 'Data Disk Latency'
)
$perVmMetrics = @(
    'VM Cached IOPS Consumed Percentage', 'VM Uncached IOPS Consumed Percentage',
    'VM Cached Bandwidth Consumed Percentage', 'VM Uncached Bandwidth Consumed Percentage',
    'Percentage CPU', 'Available Memory Bytes',
    'Temp Disk Read Operations/Sec', 'Temp Disk Write Operations/Sec', 'Temp Disk Read Bytes/sec', 'Temp Disk Write Bytes/sec',
    'Temp Disk Latency', 'Temp Disk Queue Depth'
)

# LUN number -> role (data / log / tempdb / backup) from the Terraform outputs
$lunRole = @{}
foreach ($p in $d.DataDisks.PSObject.Properties) { $lunRole[[string][int]$p.Value.lun] = $p.Name }

function ConvertTo-UtcTime($v) {
    if ($v -is [datetime]) { return $v.ToUniversalTime() }
    return [datetime]::Parse([string]$v, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
}

function Get-MetricResponse {
    param([string[]]$Names, [datetime]$Start, [datetime]$End, [string]$Filter)
    $a = @('monitor', 'metrics', 'list', '--resource', $d.VmId, '--metrics') + $Names + @(
        '--interval', 'PT1M', '--aggregation', 'Average', 'Maximum',
        '--start-time', $Start.ToString('yyyy-MM-ddTHH:mm:ssZ'), '--end-time', $End.ToString('yyyy-MM-ddTHH:mm:ssZ'))
    if ($Filter) { $a += @('--filter', $Filter) }
    return Invoke-Az -Arguments $a
}

function ConvertTo-SeriesList($Response) {
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($m in @($Response.value)) {
        foreach ($ts in @($m.timeseries)) {
            $lun = $null
            foreach ($mv in @($ts.metadatavalues)) { if ($mv.name.value -ieq 'lun') { $lun = [string]$mv.value } }
            $pts = New-Object System.Collections.Generic.List[object]
            foreach ($p in @($ts.data)) {
                if ($null -eq $p.average -and $null -eq $p.maximum) { continue }
                $pts.Add([pscustomobject]@{ t = ConvertTo-UtcTime $p.timeStamp; avg = $p.average; max = $p.maximum })
            }
            $list.Add([pscustomobject]@{ metric = [string]$m.name.value; lun = $lun; points = @($pts | Sort-Object t) })
        }
    }
    return $list
}

function Get-Pct95([double[]]$Values) {
    if (-not $Values.Count) { return $null }
    $s = @($Values | Sort-Object); $i = [math]::Ceiling(0.95 * $s.Count) - 1
    return $s[[math]::Max(0, $i)]
}

function Get-WindowStats {
    param($Points, [datetime]$From, [datetime]$To, [bool]$IsPercent)
    # a point stamped t covers [t, t + 1 min)
    $w = @($Points | Where-Object { $_.t.AddMinutes(1) -gt $From -and $_.t -le $To -and $null -ne $_.avg })
    if (-not $w.Count) { return $null }
    $avgs = [double[]]@($w | ForEach-Object { [double]$_.avg })
    $maxs = [double[]]@($w | ForEach-Object { if ($null -ne $_.max) { [double]$_.max } else { [double]$_.avg } })
    $s = [ordered]@{
        minutes = $w.Count
        avg = [math]::Round(($avgs | Measure-Object -Average).Average, 2)
        p95 = [math]::Round((Get-Pct95 $avgs), 2)
        max = [math]::Round(($maxs | Measure-Object -Maximum).Maximum, 2)
    }
    if ($IsPercent) {
        $run = 0; $best = 0; $ge95 = 0; $ge80 = 0
        foreach ($v in $avgs) {
            if ($v -ge 95) { $ge95++; $run++; if ($run -gt $best) { $best = $run } } else { $run = 0 }
            if ($v -ge 80) { $ge80++ }
        }
        $s.minutesGe95 = $ge95; $s.longestStretchGe95Min = $best; $s.minutesGe80 = $ge80
    }
    return $s
}

# ---- SKU limits (what the VM itself is allowed to do)
$sku = $null
try {
    $skus = @(Invoke-Az -Arguments @('vm', 'list-skus', '--location', $d.Location, '--size', $d.VmSize, '--resource-type', 'virtualMachines'))
    $row = $skus | Where-Object { $_.name -eq $d.VmSize } | Select-Object -First 1
    if ($row) {
        $sku = [ordered]@{ name = $d.VmSize }
        foreach ($c in $row.capabilities) {
            if ($c.name -match 'IOPS|BytesPerSecond|CachedDiskBytes|MaxResourceVolumeMB|vCPUs$|MemoryGB|MaxDataDiskCount') { $sku[$c.name] = $c.value }
        }
    }
}
catch { Write-Warning "Could not read the SKU limits: $($_.Exception.Message)" }

foreach ($t in $Test) {
    $dir = Join-Path $script:ResultsRoot "$RunId\Test-$t"
    $summaryFile = Join-Path $dir 'summary.json'
    if (-not (Test-Path -LiteralPath $summaryFile)) { Write-Warning "Test ${t}: $summaryFile not found - skipped."; continue }
    $sum = Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
    $runs = @($sum.runs | Where-Object { $_.label -like 'run*' } | ForEach-Object { [pscustomobject]@{ label = $_.label; from = ConvertTo-UtcTime $_.startUtc; to = ConvertTo-UtcTime $_.endUtc } })
    if (-not $runs.Count) { Write-Warning "Test ${t}: no measured runs - skipped."; continue }
    $first = ($runs | Sort-Object from | Select-Object -First 1).from
    $last = ($runs | Sort-Object to | Select-Object -Last 1).to
    $qStart = [datetime]::new($first.Year, $first.Month, $first.Day, $first.Hour, $first.Minute, 0, [DateTimeKind]::Utc).AddMinutes(-1)
    $qEnd = $last.AddMinutes(2)
    Write-Step ("Test {0}: Azure Monitor window {1:u} -> {2:u} ({3} measured runs)" -f $t, $qStart, $qEnd, $runs.Count)

    # wait until the platform metrics cover the end of the last run
    $deadline = (Get-Date).AddMinutes($MaxWaitMin)
    do {
        $vmSeries = ConvertTo-SeriesList (Get-MetricResponse -Names $perVmMetrics -Start $qStart -End $qEnd)
        $cpu = $vmSeries | Where-Object { $_.metric -eq 'Percentage CPU' } | Select-Object -First 1
        $lastPoint = if ($cpu -and $cpu.points.Count) { ($cpu.points | Select-Object -Last 1).t } else { $null }
        $caughtUp = ($lastPoint -and $lastPoint -ge $last.AddMinutes(-1))
        if (-not $caughtUp -and (Get-Date) -lt $deadline) { Write-Step 'Azure Monitor has not published the last minute yet - waiting 60 s...'; Start-Sleep -Seconds 60 }
    } while (-not $caughtUp -and (Get-Date) -lt $deadline)
    if (-not $caughtUp) { Write-Warning "Test ${t}: the metrics end before the end of the last run (ingestion delay) - re-run this script later for complete data." }
    $lunSeries = ConvertTo-SeriesList (Get-MetricResponse -Names $perLunMetrics -Start $qStart -End $qEnd -Filter "LUN eq '*'")

    $metrics = [ordered]@{}
    # Azure Monitor does not count the local temp disk in "VM Cached ... Consumed Percentage", so derive the
    # temp-disk load against the SKU's combined temp + cached limits (read + write together) per minute.
    $derived = @()
    foreach ($def in @(
            @{ name = 'Temp Disk Bandwidth Consumed Percentage (derived)'; r = 'Temp Disk Read Bytes/sec'; w = 'Temp Disk Write Bytes/sec'; limit = 'CombinedTempDiskAndCachedReadBytesPerSecond' },
            @{ name = 'Temp Disk IOPS Consumed Percentage (derived)'; r = 'Temp Disk Read Operations/Sec'; w = 'Temp Disk Write Operations/Sec'; limit = 'CombinedTempDiskAndCachedIOPS' })) {
        $limit = if ($sku -and $sku.Contains($def.limit)) { [double]$sku[$def.limit] } else { 0 }
        $rs = @($vmSeries | Where-Object { $_.metric -eq $def.r }) | Select-Object -First 1
        $ws = @($vmSeries | Where-Object { $_.metric -eq $def.w }) | Select-Object -First 1
        if ($limit -le 0 -or -not $rs -or -not $ws) { continue }
        $wByTime = @{}
        foreach ($p in $ws.points) { $wByTime[$p.t.Ticks] = $p }
        $pts = @()
        foreach ($p in $rs.points) {
            $q = $wByTime[$p.t.Ticks]
            if ($q) { $pts += [pscustomobject]@{ t = $p.t; avg = [math]::Round(([double]$p.avg + [double]$q.avg) / $limit * 100, 2); max = $null } }
        }
        $derived += [pscustomobject]@{ metric = $def.name; lun = $null; points = $pts }
    }
    $all = @($vmSeries) + @($lunSeries) + $derived
    foreach ($s in $all) {
        $key = if ($null -ne $s.lun) { if ($lunRole.ContainsKey($s.lun)) { "LUN$($s.lun)-$($lunRole[$s.lun])" } else { "LUN$($s.lun)" } } else { 'vm' }
        $isPct = $s.metric -match 'Consumed Percentage( \(derived\))?$'
        if (-not $metrics.Contains($s.metric)) { $metrics[$s.metric] = [ordered]@{} }
        $byRun = [ordered]@{}
        foreach ($r in $runs) { $byRun[$r.label] = Get-WindowStats -Points $s.points -From $r.from -To $r.to -IsPercent $isPct }
        $metrics[$s.metric][$key] = [ordered]@{
            overall = Get-WindowStats -Points $s.points -From $first -To $last -IsPercent $isPct
            runs = $byRun
            series = @($s.points | Where-Object { $_.t -ge $qStart } | ForEach-Object { , @($_.t.ToString('o'), $_.avg, $_.max) })
        }
    }

    $out = [ordered]@{
        test = $t; runId = $RunId; vm = $d.VmName; vmSize = $d.VmSize; exportedUtc = (Get-Date).ToUniversalTime().ToString('o')
        windowUtc = [ordered]@{ from = $first.ToString('o'); to = $last.ToString('o') }
        complete = [bool]$caughtUp
        runs = @($runs | ForEach-Object { [ordered]@{ label = $_.label; from = $_.from.ToString('o'); to = $_.to.ToString('o') } })
        lunRoles = $lunRole
        skuLimits = $sku
        metrics = $metrics
    }
    $file = Join-Path $dir 'azure-metrics.json'
    ($out | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $file -Encoding UTF8
    Write-Step "Test ${t}: wrote $file"

    # console digest: consumed-% headroom per LUN and VM level
    foreach ($mn in 'Data Disk IOPS Consumed Percentage', 'Data Disk Bandwidth Consumed Percentage', 'VM Uncached IOPS Consumed Percentage', 'VM Uncached Bandwidth Consumed Percentage', 'VM Cached IOPS Consumed Percentage', 'Temp Disk Bandwidth Consumed Percentage (derived)', 'Temp Disk IOPS Consumed Percentage (derived)') {
        if (-not $metrics.Contains($mn)) { continue }
        foreach ($k in $metrics[$mn].Keys) {
            $o = $metrics[$mn][$k].overall
            if ($o) { Write-Host ("    {0,-44} {1,-14} avg {2,6}%  p95 {3,6}%  max {4,6}%  >=95%: {5} min (longest {6})" -f $mn, $k, $o.avg, $o.p95, $o.max, $o.minutesGe95, $o.longestStretchGe95Min) }
        }
    }
}
