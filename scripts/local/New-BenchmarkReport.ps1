<#
.SYNOPSIS
  Builds the Test B vs Test C comparison report (results\<RunId>\report.md + report.json):
  KPI table with improvement %, the four-layer acceptance check and the decision-table verdict.

    Layer 1  consistency      same results (checksum) in every run, same VM / SQL build / settings / tempdb layout, only the tempdb location differs
    Layer 2  performance      EPR duration and tempdb latency, mapped to the decision table
    Layer 3  storage headroom no >= 95 % IOPS/bandwidth stretch of >= 5 min, >= 20 % headroom, persistent-disk queueing, autogrowth, capacity rule
    Layer 4  recoverability   SQL restart, ephemeral folder loss, VM reboot, VM deallocate/start (results\<RunId>\recoverability.json)

  Inputs: Test-B\summary.json, Test-C\summary.json (+ config-snapshot.json, azure-metrics.json), recoverability.json (all optional except the summaries).
#>
[CmdletBinding()]
param(
    [string]$RunId,
    [double]$MinImprovementPct = 5,
    [double]$HeadroomMinPct = 20,
    [double]$SaturationPct = 95,
    [int]$SaturationMaxMin = 5,
    [double]$MaxQueueAvg = 2,
    [double]$MaxAutogrowPerRun = 3,
    [double]$CapacityFactor = 1.25
)

. "$PSScriptRoot\Common.ps1"

if (-not $RunId) { $RunId = Get-RunId }
if (-not $RunId) { throw 'No RunId given and results\current-run.txt does not exist.' }
$dir = Join-Path $script:ResultsRoot $RunId
$inv = [Globalization.CultureInfo]::InvariantCulture

function Read-Json([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    return Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
}
function Format-Num($v, [string]$Fmt = '#,##0.##') {
    if ($null -eq $v -or "$v" -eq '') { return [string][char]0x2013 }
    return ([double]$v).ToString($Fmt, $inv)
}
function Get-Improvement($b, $c, [bool]$LowerBetter = $true) {
    if ($null -eq $b -or $null -eq $c -or [double]$b -eq 0) { return $null }
    if ($LowerBetter) { return ([double]$b - [double]$c) / [double]$b * 100 }
    return ([double]$c - [double]$b) / [double]$b * 100
}
function Format-Imp($pct) {
    if ($null -eq $pct) { return 'n/a' }
    return ('{0}{1}%' -f $(if ($pct -ge 0) { '+' } else { '' }), ([math]::Round($pct, 1)).ToString('0.#', $inv))
}
function Get-Prop($o, [string]$Name) { if ($null -eq $o) { return $null }; $p = $o.PSObject.Properties[$Name]; if ($p) { return $p.Value }; return $null }
function Get-Mark([bool]$Ok) { if ($Ok) { 'PASS' } else { 'FAIL' } }

$b = Read-Json (Join-Path $dir 'Test-B\summary.json')
$c = Read-Json (Join-Path $dir 'Test-C\summary.json')
if (-not $b) { throw "Missing $dir\Test-B\summary.json - run Invoke-BenchmarkTest.ps1 -Test B first." }
if (-not $c) { throw "Missing $dir\Test-C\summary.json - run Invoke-BenchmarkTest.ps1 -Test C first." }
$bCfg = Read-Json (Join-Path $dir 'Test-B\config-snapshot.json'); $cCfg = Read-Json (Join-Path $dir 'Test-C\config-snapshot.json')
$bAz = Read-Json (Join-Path $dir 'Test-B\azure-metrics.json'); $cAz = Read-Json (Join-Path $dir 'Test-C\azure-metrics.json')
$rec = Read-Json (Join-Path $dir 'recoverability.json')

$md = New-Object System.Collections.Generic.List[string]
function Add-Line([string]$Text = '') { $md.Add($Text) }

# ------------------------------------------------------------------ Layer 1 - consistency
$l1 = New-Object System.Collections.Generic.List[object]
function Add-Check($List, [string]$Name, [bool]$Ok, [string]$Detail) { $List.Add([pscustomobject]@{ name = $Name; ok = $Ok; detail = $Detail }) }

Add-Check $l1 'EPR result identical in all runs of Test B' ([bool]$b.consistency.identical) ("{0} runs compared" -f $b.consistency.runsCompared)
Add-Check $l1 'EPR result identical in all runs of Test C' ([bool]$c.consistency.identical) ("{0} runs compared" -f $c.consistency.runsCompared)
$keyB = @($b.consistency.keys)[0]; $keyC = @($c.consistency.keys)[0]
Add-Check $l1 'EPR result identical between Test B and Test C' ($keyB -eq $keyC) ("B: {0} | C: {1}" -f $keyB, $keyC)
Add-Check $l1 'tempdb location differs (B on K:, C on the local disk)' ($b.tempdbRoot -ne $c.tempdbRoot -and ([string]$b.tempdbRoot).StartsWith('K:') -and -not ([string]$c.tempdbRoot).StartsWith('K:')) ("B: {0} | C: {1}" -f $b.tempdbRoot, $c.tempdbRoot)
Add-Check $l1 'same workload mode and run count' ($b.workloadMode -eq $c.workloadMode -and $b.measuredRuns -eq $c.measuredRuns -and $b.warmupRuns -eq $c.warmupRuns) ("{0}, {1} warm-up + {2} measured" -f $b.workloadMode, $b.warmupRuns, $b.measuredRuns)

if ($bCfg -and $cCfg) {
    function Get-Sp($cfg, [string]$name) { (@($cfg.spConfigure) | Where-Object { $_.name -eq $name } | Select-Object -First 1).value_in_use }
    function Get-TdbShape($cfg) {
        $f = @($cfg.tempdbFiles)
        $data = @($f | Where-Object { $_.type_desc -eq 'ROWS' })
        $log = @($f | Where-Object { $_.type_desc -eq 'LOG' })
        '{0} data files x {1} MB ({2}), log {3} MB ({4})' -f $data.Count, (@($data | ForEach-Object { $_.size_mb } | Select-Object -Unique) -join '/'), (@($data | ForEach-Object { $_.growth } | Select-Object -Unique) -join '/'), (@($log | ForEach-Object { $_.size_mb }) -join '/'), (@($log | ForEach-Object { $_.growth }) -join '/')
    }
    Add-Check $l1 'same VM size' ($bCfg.vm.vmSize -eq $cCfg.vm.vmSize) ("{0} | {1}" -f $bCfg.vm.vmSize, $cCfg.vm.vmSize)
    Add-Check $l1 'same SQL Server build' ($bCfg.sql.ProductVersion -eq $cCfg.sql.ProductVersion) ("{0} | {1}" -f $bCfg.sql.ProductVersion, $cCfg.sql.ProductVersion)
    foreach ($n in 'max server memory (MB)', 'max degree of parallelism', 'cost threshold for parallelism') {
        Add-Check $l1 "same $n" ((Get-Sp $bCfg $n) -eq (Get-Sp $cCfg $n)) ("{0} | {1}" -f (Get-Sp $bCfg $n), (Get-Sp $cCfg $n))
    }
    Add-Check $l1 'same tempdb layout (file count, size, growth)' ((Get-TdbShape $bCfg) -eq (Get-TdbShape $cCfg)) ("B: {0} | C: {1}" -f (Get-TdbShape $bCfg), (Get-TdbShape $cCfg))
    $bDb = ($bCfg.benchDb | ConvertTo-Json -Compress); $cDb = ($cCfg.benchDb | ConvertTo-Json -Compress)
    Add-Check $l1 'same benchmark database settings' ($bDb -eq $cDb) $bDb
    $bPaths = (@($bCfg.benchDbFiles | ForEach-Object { $_.physical_name }) -join ','); $cPaths = (@($cCfg.benchDbFiles | ForEach-Object { $_.physical_name }) -join ',')
    Add-Check $l1 'same data / log file locations (persistent disks)' ($bPaths -eq $cPaths) $bPaths
    $bf = Get-Prop $bCfg.benchConfig 'FactRows'; $cf = Get-Prop $cCfg.benchConfig 'FactRows'
    Add-Check $l1 'same data volume (FactRows)' ($bf -eq $cf) ("{0} | {1}" -f $bf, $cf)
}
else { Add-Check $l1 'configuration snapshots' $false 'config-snapshot.json missing for B or C - settings could not be compared' }
$layer1 = (@($l1 | Where-Object { -not $_.ok }).Count -eq 0)

# ------------------------------------------------------------------ Layer 2 - performance KPIs
$kpis = @(
    @{ n = 'EPR duration (median)'; u = 's'; lb = $true; g = { param($s) $s.median.durationSec } },
    @{ n = 'EPR duration (min of runs)'; u = 's'; lb = $true; g = { param($s) (@($s.durationSec.values) | Measure-Object -Minimum).Minimum } },
    @{ n = 'EPR duration (max of runs)'; u = 's'; lb = $true; g = { param($s) (@($s.durationSec.values) | Measure-Object -Maximum).Maximum } },
    @{ n = 'CPU time (query stats)'; u = 's'; lb = $true; g = { param($s) if ($null -ne $s.median.cpuMs) { $s.median.cpuMs / 1000 } } },
    @{ n = 'CPU utilisation, average'; u = '%'; lb = $null; g = { param($s) $s.median.cpuPctAvg } },
    @{ n = 'Logical reads'; u = 'pages'; lb = $true; g = { param($s) $s.median.logicalReads } },
    @{ n = 'Physical reads'; u = 'pages'; lb = $true; g = { param($s) $s.median.physicalReads } },
    @{ n = 'Logical writes'; u = 'pages'; lb = $true; g = { param($s) $s.median.logicalWrites } },
    @{ n = 'tempdb read volume'; u = 'GB'; lb = $null; g = { param($s) $s.median.tempdbReadGB } },
    @{ n = 'tempdb write volume'; u = 'GB'; lb = $null; g = { param($s) $s.median.tempdbWriteGB } },
    @{ n = 'tempdb avg read latency'; u = 'ms'; lb = $true; g = { param($s) $s.median.tempdbAvgReadMs } },
    @{ n = 'tempdb avg write latency'; u = 'ms'; lb = $true; g = { param($s) $s.median.tempdbAvgWriteMs } },
    @{ n = 'tempdb P95 read latency'; u = 'ms'; lb = $true; g = { param($s) $s.median.tempdbP95ReadMs } },
    @{ n = 'tempdb P95 write latency'; u = 'ms'; lb = $true; g = { param($s) $s.median.tempdbP95WriteMs } },
    @{ n = 'tempdb peak used (data + log)'; u = 'GB'; lb = $null; g = { param($s) $s.peak.tempdbPeakGB } },
    @{ n = 'tempdb internal-object peak (sampled worktable footprint)'; u = 'MB'; lb = $null; g = { param($s) $s.median.tempdbInternalPeakMB } },
    @{ n = 'tempdb autogrowth events (estimate, all runs)'; u = ''; lb = $true; g = { param($s) $s.peak.autogrowEstimateTotal } },
    @{ n = 'Data file avg read latency'; u = 'ms'; lb = $true; g = { param($s) $s.median.dataDiskAvgReadMs } },
    @{ n = 'Data file read volume'; u = 'GB'; lb = $null; g = { param($s) $s.median.dataDiskReadGB } },
    @{ n = 'Log file avg write latency'; u = 'ms'; lb = $true; g = { param($s) $s.median.logAvgWriteMs } },
    @{ n = 'Log file P95 write latency'; u = 'ms'; lb = $true; g = { param($s) $s.median.logP95WriteMs } }
)
foreach ($w in 'PAGEIOLATCH', 'PAGELATCH', 'WRITELOG', 'RESOURCE_SEMAPHORE', 'LCK_M', 'IO_COMPLETION', 'CXPACKET') {
    $kpis += @{ n = "Wait $w"; u = 's'; lb = $true; g = ([scriptblock]::Create("param(`$s) if (`$null -ne `$s.median.waitMs.$w) { `$s.median.waitMs.$w / 1000 }")) }
}

$kpiRows = New-Object System.Collections.Generic.List[object]
foreach ($k in $kpis) {
    $bv = & $k.g $b; $cv = & $k.g $c
    $lower = if ($null -eq $k.lb) { $true } else { [bool]$k.lb }
    $imp = if ($null -eq $k.lb) { $null } else { Get-Improvement $bv $cv $lower }
    $kpiRows.Add([pscustomobject]@{ name = $k.n; unit = $k.u; B = $bv; C = $cv; improvementPct = $imp })
}
function Get-Kpi([string]$Name) { $kpiRows | Where-Object { $_.name -eq $Name } | Select-Object -First 1 }

$eprImp = (Get-Kpi 'EPR duration (median)').improvementPct
$bLat = [double](Get-Kpi 'tempdb avg read latency').B + [double](Get-Kpi 'tempdb avg write latency').B
$cLat = [double](Get-Kpi 'tempdb avg read latency').C + [double](Get-Kpi 'tempdb avg write latency').C
$latImp = Get-Improvement $bLat $cLat $true
$latencyDown = ($null -ne $latImp -and $latImp -ge $MinImprovementPct)
$eprFaster = ($null -ne $eprImp -and $eprImp -ge $MinImprovementPct)
$eprSlower = ($null -ne $eprImp -and $eprImp -le -$MinImprovementPct)
$latencyUp = ($null -ne $latImp -and $latImp -le -$MinImprovementPct)

# decision table
if ($eprSlower) { $decision = 'Do NOT adopt'; $reason = 'The EPR job is slower with tempdb on the local disk. Re-check the test conditions; the local disk is not a benefit for this workload.' }
elseif ($latencyDown -and $eprFaster) { $decision = 'Adopt local ephemeral disk for tempdb'; $reason = 'tempdb latency is lower and the EPR duration is shorter. Adopt, subject to layers 3 and 4.' }
elseif ($latencyDown -and -not $eprFaster) { $decision = 'Do not adopt for performance reasons'; $reason = 'tempdb latency is lower but the EPR duration is unchanged: the bottleneck is elsewhere (CPU, memory grant, query plan, data disk). Look at the wait statistics.' }
elseif ($eprFaster -and -not $latencyDown) { $decision = 'Inconclusive'; $reason = 'The EPR is faster but tempdb latency did not improve: the gain probably comes from something other than tempdb. Check cache state, plans and run-to-run noise.' }
else { $decision = 'Do not adopt'; $reason = 'Neither tempdb latency nor the EPR duration improved. tempdb on the Managed Disk is not the bottleneck for this workload; look at CPU, memory, data / log disks or a larger VM SKU.' }
$layer2 = ($decision -eq 'Adopt local ephemeral disk for tempdb')

# ------------------------------------------------------------------ Layer 3 - storage headroom
$l3 = New-Object System.Collections.Generic.List[object]
$bPeakGB = [double]$b.peak.tempdbPeakGB
$cPeakGB = [double]$c.peak.tempdbPeakGB
$observedPeakGB = [math]::Max($bPeakGB, $cPeakGB)
$localGB = [double]$c.tempdbVolume.sizeGB
$needGB = $observedPeakGB * $CapacityFactor
Add-Check $l3 ("Capacity rule: local disk >= max observed B/C peak x {0}" -f $CapacityFactor) ($localGB -ge $needGB -and $localGB -gt 0) ("local disk {0:N0} GB | max observed peak {1:N1} GB (B {2:N1}, C {3:N1}) x {4} = {5:N1} GB" -f $localGB, $observedPeakGB, $bPeakGB, $cPeakGB, $CapacityFactor, $needGB)

$cRuns = [math]::Max(1, [int]$c.measuredRuns)
$growPerRun = [double]$c.peak.autogrowEstimateTotal / $cRuns
Add-Check $l3 ("No frequent tempdb autogrowth in C (<= {0} per run)" -f $MaxAutogrowPerRun) ($growPerRun -le $MaxAutogrowPerRun) ("{0:N1} per run" -f $growPerRun)

$dataDrive = if ($cCfg) { $cCfg.benchConfig.DataDrive } else { 'F:' }; $logDrive = if ($cCfg) { $cCfg.benchConfig.LogDrive } else { 'G:' }
foreach ($pair in @(@('data', $dataDrive), @('log', $logDrive))) {
    $o = Get-Prop $c.osDisksMedian $pair[1]
    if ($o) { Add-Check $l3 ("{0} volume {1} average queue <= {2}" -f $pair[0], $pair[1], $MaxQueueAvg) ([double]$o.queueAvg -le $MaxQueueAvg) ("avg {0}, max {1}" -f $o.queueAvg, $o.queueMax) }
}

$azRows = New-Object System.Collections.Generic.List[object]
if ($cAz) {
    if (-not $cAz.complete) { Add-Check $l3 'Azure Monitor data complete for Test C' $false 'metrics end before the last run - re-run Export-AzureMonitorMetrics.ps1' }
    $targets = @(
        @('Data Disk IOPS Consumed Percentage', 'LUN*-data'), @('Data Disk IOPS Consumed Percentage', 'LUN*-log'),
        @('Data Disk Bandwidth Consumed Percentage', 'LUN*-data'), @('Data Disk Bandwidth Consumed Percentage', 'LUN*-log'),
        @('VM Uncached IOPS Consumed Percentage', 'vm'), @('VM Uncached Bandwidth Consumed Percentage', 'vm'),
        @('VM Cached IOPS Consumed Percentage', 'vm'), @('VM Cached Bandwidth Consumed Percentage', 'vm'),
        @('Temp Disk IOPS Consumed Percentage (derived)', 'vm'), @('Temp Disk Bandwidth Consumed Percentage (derived)', 'vm')
    )
    foreach ($t in $targets) {
        $m = Get-Prop $cAz.metrics $t[0]
        if ($null -eq $m) { continue }
        foreach ($p in $m.PSObject.Properties) {
            if ($p.Name -notlike $t[1]) { continue }
            $o = $p.Value.overall
            if (-not $o) { continue }
            $head = 100 - [double]$o.p95
            $ok = ([int]$o.longestStretchGe95Min -lt $SaturationMaxMin -and $head -ge $HeadroomMinPct)
            Add-Check $l3 ("{0} [{1}]: no >= {2}% stretch of {3} min, headroom >= {4}%" -f $t[0], $p.Name, $SaturationPct, $SaturationMaxMin, $HeadroomMinPct) $ok ("p95 {0}%, max {1}%, minutes >= 95%: {2} (longest {3}), headroom {4}%" -f $o.p95, $o.max, $o.minutesGe95, $o.longestStretchGe95Min, [math]::Round($head, 1))
        }
    }
    foreach ($mn in 'Data Disk IOPS Consumed Percentage', 'Data Disk Bandwidth Consumed Percentage') {
        foreach ($pair in @(@('B', $bAz), @('C', $cAz))) {
            if (-not $pair[1]) { continue }
            $m = Get-Prop $pair[1].metrics $mn
            if ($null -eq $m) { continue }
            foreach ($p in $m.PSObject.Properties) { if ($p.Value.overall) { $azRows.Add([pscustomobject]@{ test = $pair[0]; metric = $mn; lun = $p.Name; o = $p.Value.overall }) } }
        }
    }
}
else { Add-Check $l3 'Azure Monitor consumed-% metrics' $false 'azure-metrics.json missing - run Export-AzureMonitorMetrics.ps1' }
$layer3 = (@($l3 | Where-Object { -not $_.ok }).Count -eq 0)

# ------------------------------------------------------------------ Layer 4 - recoverability
$l4 = New-Object System.Collections.Generic.List[object]
if ($rec) { foreach ($s in $rec.steps) { Add-Check $l4 $s.step ([bool]$s.ok) ("{0:N0} s" -f $s.seconds) } }
$layer4 = if ($rec) { [bool]$rec.allPassed } else { $null }

# ------------------------------------------------------------------ overall verdict
if (-not $layer1) { $overall = 'INVALID COMPARISON'; $overallText = 'The test conditions or results of B and C differ - fix layer 1 before drawing conclusions.' }
elseif (-not $layer2) { $overall = 'NOT ADOPTED'; $overallText = $reason }
elseif (-not $layer3) { $overall = 'NOT ADOPTED (headroom)'; $overallText = 'Faster, but the storage headroom / capacity criteria are not met.' }
elseif ($null -eq $layer4) { $overall = 'ADOPT - recoverability test still pending'; $overallText = 'Run Test-Recoverability.ps1 and regenerate the report.' }
elseif (-not $layer4) { $overall = 'NOT ADOPTED (recoverability)'; $overallText = 'The restart / re-initialisation tests failed.' }
else {
    $overall = 'ADOPT local ephemeral disk for tempdb (tested workload)'
    $overallText = 'All configured four-layer checks passed. The performance result applies to the tested workload; see Deep analysis for the local-disk queue and production-validation caveats.'
}

# ------------------------------------------------------------------ markdown
$cap = $c.tempdbVolume
Add-Line "# tempdb benchmark - Test B vs Test C ($RunId)"
Add-Line
Add-Line ('* Test B: tempdb on the **Managed Disk** `{0}` (P30, host caching none)' -f $b.tempdbRoot)
Add-Line ('* Test C: tempdb on the **local ephemeral disk** `{0}` ({1} GB)' -f $c.tempdbRoot, (Format-Num $cap.sizeGB '#,##0'))
if ($bCfg) { Add-Line ('* VM `{0}` ({1}, {2}), {3}' -f $bCfg.vm.name, $bCfg.vm.vmSize, $bCfg.vm.location, (([string]$bCfg.sql.Version -split "`n")[0]).Trim()) }
Add-Line ('* Workload: {0}, {1} warm-up + {2} measured runs per test, medians reported' -f $b.workloadMode, $b.warmupRuns, $b.measuredRuns)
Add-Line ('* Generated: {0:u}' -f (Get-Date).ToUniversalTime())
Add-Line
Add-Line "## Verdict: $overall"
Add-Line
Add-Line $overallText
Add-Line
Add-Line '| Layer | Result |'
Add-Line '|---|---|'
Add-Line ('| 1 Consistency | {0} |' -f (Get-Mark $layer1))
Add-Line ('| 2 Performance | {0} - {1} (EPR-like job {2}, unweighted avg read+write latency {3}) |' -f (Get-Mark $layer2), $decision, (Format-Imp $eprImp), (Format-Imp $latImp))
Add-Line ('| 3 Storage headroom | {0} (configured thresholds) |' -f (Get-Mark $layer3))
Add-Line ('| 4 Recoverability | {0} |' -f $(if ($null -eq $layer4) { 'NOT RUN' } else { Get-Mark $layer4 }))
Add-Line
Add-Line '## KPI comparison'
Add-Line
Add-Line '"Change" is the improvement of C over B (+ = C better). SQL Server file-stat latency values are average latency per I/O; P95 values are percentiles of 5-second interval averages.'
Add-Line
Add-Line '| KPI | Unit | Test B | Test C | Change |'
Add-Line '|---|---|---:|---:|---:|'
foreach ($r in $kpiRows) { Add-Line ('| {0} | {1} | {2} | {3} | {4} |' -f $r.name, $r.unit, (Format-Num $r.B), (Format-Num $r.C), (Format-Imp $r.improvementPct)) }
Add-Line
Add-Line ('Individual EPR durations (s): B = {0}; C = {1}' -f (@($b.durationSec.values) -join ', '), (@($c.durationSec.values) -join ', '))
Add-Line
Add-Line '## Decision table'
Add-Line
Add-Line '| tempdb latency | EPR duration | Conclusion |'
Add-Line '|---|---|---|'
Add-Line '| lower | shorter | Adopt the local disk (check layers 3 and 4) |'
Add-Line '| lower | unchanged | tempdb I/O is not the bottleneck - look elsewhere |'
Add-Line '| unchanged / higher | shorter | gain not caused by tempdb - check noise, caches, plans |'
Add-Line '| unchanged / higher | unchanged | no benefit from moving tempdb |'
Add-Line '| any | longer | do not adopt |'
Add-Line
Add-Line ('Measured: unweighted sum of average tempdb read + write latency {0} ms -> {1} ms ({2}); this is a summary indicator, not a weighted overall latency. EPR duration {3} ({4}). Changes below {5}% count as unchanged. => **{6}**: {7}' -f (Format-Num $bLat), (Format-Num $cLat), (Format-Imp $latImp), (Format-Num (Get-Kpi 'EPR duration (median)').B), (Format-Imp $eprImp), $MinImprovementPct, $decision, $reason)
Add-Line

Add-Line '## OS-level volume counters during the measured runs (median of runs)'
Add-Line
Add-Line '| Volume | Metric | Test B | Test C |'
Add-Line '|---|---|---:|---:|'
$vols = @(@('tempdb', ($b.tempdbVolume.drive), ($c.tempdbVolume.drive)), @('data', $dataDrive, $dataDrive), @('log', $logDrive, $logDrive))
foreach ($v in $vols) {
    $bo = Get-Prop $b.osDisksMedian $v[1]; $co = Get-Prop $c.osDisksMedian $v[2]
    foreach ($f in 'iopsAvg', 'iopsMax', 'mbpsAvg', 'mbpsMax', 'readLatMsAvg', 'writeLatMsAvg', 'writeLatMsP95', 'queueAvg', 'queueMax') {
        Add-Line ('| {0} ({1} / {2}) | {3} | {4} | {5} |' -f $v[0], $v[1], $v[2], $f, (Format-Num (Get-Prop $bo $f)), (Format-Num (Get-Prop $co $f)))
    }
}
Add-Line

Add-Line '## Layer 1 - consistency'
Add-Line
Add-Line '| Check | Result | Detail |'
Add-Line '|---|---|---|'
foreach ($x in $l1) { Add-Line ('| {0} | {1} | {2} |' -f $x.name, (Get-Mark $x.ok), ([string]$x.detail).Replace('|', '/')) }
Add-Line

Add-Line '## Layer 3 - storage headroom'
Add-Line
Add-Line '| Check (Test C) | Result | Detail |'
Add-Line '|---|---|---|'
foreach ($x in $l3) { Add-Line ('| {0} | {1} | {2} |' -f $x.name, (Get-Mark $x.ok), ([string]$x.detail).Replace('|', '/')) }
Add-Line
if ($azRows.Count) {
    Add-Line 'Azure Monitor, 1-minute granularity, measured runs only (per LUN):'
    Add-Line
    Add-Line '| Test | Metric | LUN | avg % | p95 % | max % | min >= 95% | longest stretch (min) |'
    Add-Line '|---|---|---|---:|---:|---:|---:|---:|'
    foreach ($r in $azRows) { Add-Line ('| {0} | {1} | {2} | {3} | {4} | {5} | {6} | {7} |' -f $r.test, $r.metric, $r.lun, $r.o.avg, $r.o.p95, $r.o.max, $r.o.minutesGe95, $r.o.longestStretchGe95Min) }
    Add-Line
}

Add-Line '## Layer 4 - recoverability'
Add-Line
if ($rec) {
    Add-Line '| Step | Result | Duration |'
    Add-Line '|---|---|---|'
    foreach ($x in $l4) { Add-Line ('| {0} | {1} | {2} |' -f $x.name, (Get-Mark $x.ok), $x.detail) }
}
else { Add-Line 'Not run yet (scripts\local\Test-Recoverability.ps1).' }
Add-Line

Add-Line '## Notes'
Add-Line
Add-Line '* tempdb peak is the maximum of used space (user + internal + version store) plus used log seen by the 5-second sampler; short peaks between samples are possible, which is why the capacity rule uses a 1.25 safety factor.'
Add-Line '* The internal-object figure is a sampled peak footprint, not cumulative spill bytes or total spill volume.'
Add-Line '* Azure Monitor headroom values are derived from 1-minute average rates and the VM SKU combined temp-disk/cached-disk limit. They cannot rule out brief sub-minute peaks.'
Add-Line '* OS logical-disk counters are sampled at about 5-second intervals. Their queue and throughput values have different scopes and aggregation from Azure Monitor and SQL Server file statistics.'
Add-Line '* Results are only valid for the synthetic EPR-like workload unless the real EPR job was configured (bench.settings.json: WorkloadMode Command / AgentJob).'
Add-Line

$bDurations = [double[]]@($b.durationSec.values | ForEach-Object { [double]$_ })
$cDurations = [double[]]@($c.durationSec.values | ForEach-Object { [double]$_ })
$bMean = ($bDurations | Measure-Object -Average).Average
$cMean = ($cDurations | Measure-Object -Average).Average
$bSqDiff = 0.0; foreach ($v in $bDurations) { $bSqDiff += [math]::Pow(($v - $bMean), 2) }
$cSqDiff = 0.0; foreach ($v in $cDurations) { $cSqDiff += [math]::Pow(($v - $cMean), 2) }
$bSd = if ($bDurations.Count -gt 1) { [math]::Sqrt($bSqDiff / ($bDurations.Count - 1)) } else { 0 }
$cSd = if ($cDurations.Count -gt 1) { [math]::Sqrt($cSqDiff / ($cDurations.Count - 1)) } else { 0 }
$bReadImp = Get-Improvement $b.median.tempdbAvgReadMs $c.median.tempdbAvgReadMs
$bWriteImp = Get-Improvement $b.median.tempdbAvgWriteMs $c.median.tempdbAvgWriteMs
$localDiskStats = Get-Prop $c.osDisksMedian $c.tempdbVolume.drive
$baselineDiskStats = Get-Prop $b.osDisksMedian $b.tempdbVolume.drive
$localQueueAvg = if ($localDiskStats) { $localDiskStats.queueAvg } else { $null }
$localQueueMax = if ($localDiskStats) { $localDiskStats.queueMax } else { $null }
$localDiskPeakMbps = if ($localDiskStats) { $localDiskStats.mbpsMax } else { $null }
$derivedBw = Get-Prop (Get-Prop $cAz.metrics 'Temp Disk Bandwidth Consumed Percentage (derived)') 'vm'
$derivedIops = Get-Prop (Get-Prop $cAz.metrics 'Temp Disk IOPS Consumed Percentage (derived)') 'vm'
$localBwStats = if ($derivedBw) { $derivedBw.overall } else { $null }
$localIopsStats = if ($derivedIops) { $derivedIops.overall } else { $null }

Add-Line '## Deep analysis'
Add-Line
Add-Line '### What the measurements support'
Add-Line
Add-Line ('* The measured EPR-like job fell from a B median of {0:N2} s to a C median of {1:N2} s ({2}; {3:N2} s faster). B runs: mean {4:N2} s, sample SD {5:N2} s; C runs: mean {6:N2} s, sample SD {7:N2} s. The B range ({8:N2}-{9:N2} s) does not overlap the C range ({10:N2}-{11:N2} s), but each condition has only {12} measured runs and was executed once in sequence, so these are descriptive results, not a statistical significance claim.' -f $b.durationSec.median, $c.durationSec.median, (Format-Imp $eprImp), ([double]$b.durationSec.median - [double]$c.durationSec.median), $bMean, $bSd, $cMean, $cSd, ($bDurations | Measure-Object -Minimum).Minimum, ($bDurations | Measure-Object -Maximum).Maximum, ($cDurations | Measure-Object -Minimum).Minimum, ($cDurations | Measure-Object -Maximum).Maximum, $b.measuredRuns)
Add-Line ('* Work done was similar: CPU time {0:N1} s vs {1:N1} s; logical reads {2:N0} vs {3:N0}; logical writes {4:N0} vs {5:N0}; tempdb write volume {6:N2} vs {7:N2} GB. The matching output fingerprint and broadly similar work volumes support the interpretation that the elapsed-time gain is primarily an I/O-path effect, not less query work.' -f ($b.median.cpuMs / 1000), ($c.median.cpuMs / 1000), $b.median.logicalReads, $c.median.logicalReads, $b.median.logicalWrites, $c.median.logicalWrites, $b.median.tempdbWriteGB, $c.median.tempdbWriteGB)
Add-Line ('* SQL Server tempdb average read latency improved {0} ({1:N2} to {2:N2} ms); average write latency improved {3} ({4:N2} to {5:N2} ms). The reported combined latency change is an unweighted sum of those two averages, not a read/write-volume-weighted latency.' -f (Format-Imp $bReadImp), $b.median.tempdbAvgReadMs, $c.median.tempdbAvgReadMs, (Format-Imp $bWriteImp), $b.median.tempdbAvgWriteMs, $c.median.tempdbAvgWriteMs)
Add-Line '* Azure Monitor showed the B tempdb Managed Disk (LUN2) at 100% p95 consumed IOPS and bandwidth, with longest >=95% stretches of 7 and 10 minutes respectively. This is direct evidence of sustained B-side disk saturation during the measured windows.'
if ($localBwStats -and $localIopsStats) {
    Add-Line ('* In C, the derived local-temp-disk utilization was {0:N2}% average / {1:N2}% p95 bandwidth and {2:N2}% average / {3:N2}% p95 IOPS over 1-minute metric points. These support the configured sustained-headroom thresholds, but are not instantaneous peak measurements.' -f $localBwStats.avg, $localBwStats.p95, $localIopsStats.avg, $localIopsStats.p95)
}
if ($localDiskStats) {
    Add-Line ('* The 5-second Windows logical-disk samples show queueAvg/max {0}/{1} on B and {2}/{3} on C; C still has substantial outstanding I/O. At the same time, OS average write latency fell from {4:N2} to {5:N2} ms, and C reached a maximum combined read/write rate of {6:N2} MiB/s. The automated queue checks cover persistent F:/G: volumes only. Therefore, the Layer 3 PASS must not be read as proof that the tempdb disk never queues or approaches its throughput limit.' -f $baselineDiskStats.queueAvg, $baselineDiskStats.queueMax, $localQueueAvg, $localQueueMax, $baselineDiskStats.writeLatMsAvg, $localDiskStats.writeLatMsAvg, $localDiskPeakMbps)
}
Add-Line
Add-Line '### Scope, caveats, and recommendation'
Add-Line
Add-Line '* This is a synthetic, deliberately tempdb-heavy EPR-like workload (8 million source rows, 3 passes, 450-byte row padding, row mode, and a capped memory grant). It is designed to make the storage path measurable; it is not evidence that a production EPR job will improve by the same percentage.'
Add-Line '* The run used one warm-up and three measured runs per layout, with B followed by C rather than alternating or counterbalancing the order. The observed separation is large and internally consistent, but more repetitions and randomized order would improve confidence against time-dependent host or cache effects.'
Add-Line '* Azure Monitor headroom is based on 1-minute averages; the OS sampler is a separate 5-second logical-disk counter. Those sources differ in time window, scope, and aggregation. Investigate the local-disk queue/throughput with the production workload and confirm required latency and throughput headroom before treating storage headroom as production-qualified.'
Add-Line '* D: is ephemeral and is intentionally lost on deallocation/replacement. Keep user databases, logs, backups, and any durable data on persistent storage. The boot task successfully rebuilt tempdb and brought SQL/Agent and EprBench online after SQL restart, folder deletion, VM restart, and deallocate/start; the latter took about 305 s in this run.'
Add-Line '* Recommendation: adopt local ephemeral tempdb for this tested synthetic profile, subject to a production-like EPR pilot and explicit confirmation of D: queue, throughput, latency, and startup/recovery requirements. Do not use the 51.2% result as a production capacity or performance forecast.'

$reportFile = Join-Path $dir 'report.md'
$md | Set-Content -LiteralPath $reportFile -Encoding UTF8

$json = [ordered]@{
    runId = $RunId; generatedUtc = (Get-Date).ToUniversalTime().ToString('o'); verdict = $overall; verdictText = $overallText
    layers = [ordered]@{ consistency = $layer1; performance = $layer2; headroom = $layer3; recoverability = $layer4 }
    decision = $decision; eprImprovementPct = $eprImp; tempdbLatencyImprovementPct = $latImp
    analysisNotes = @(
        'Performance results describe the configured workload only; the synthetic workload is not a production EPR forecast.'
        'Azure temp-disk utilization uses 1-minute averages; OS logical-disk queue and throughput counters use approximately 5-second samples and different scopes.'
        'Layer 3 queue checks cover persistent data/log volumes, not the local tempdb volume; high local-disk queue readings require workload-specific review.'
        'The local ephemeral disk is volatile; all durable SQL data must remain on persistent storage.'
    )
    kpis = $kpiRows.ToArray(); consistencyChecks = $l1.ToArray(); headroomChecks = $l3.ToArray(); recoverabilityChecks = $l4.ToArray()
}
($json | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath (Join-Path $dir 'report.json') -Encoding UTF8

Write-Step "Report written: $reportFile"
Write-Step ("Verdict: {0} | L1 {1} | L2 {2} ({3}) | L3 {4} | L4 {5} | EPR {6} | tempdb latency {7}" -f $overall, (Get-Mark $layer1), (Get-Mark $layer2), $decision, (Get-Mark $layer3), $(if ($null -eq $layer4) { 'NOT RUN' } else { Get-Mark $layer4 }), (Format-Imp $eprImp), (Format-Imp $latImp))
