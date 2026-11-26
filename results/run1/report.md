# tempdb benchmark - Test B vs Test C (run1)

* Test B: tempdb on the **Managed Disk** `K:\SQLTempDB` (P30, host caching none)
* Test C: tempdb on the **local ephemeral disk** `D:\SQLTempDB` (300 GB)
* VM `sqlperf-vm` (Standard_E8ds_v5, southeastasia), Microsoft SQL Server 2019 (RTM-CU32-GDR) (KB5090407) - 15.0.4470.1 (X64)
* Workload: Synthetic, 1 warm-up + 3 measured runs per test, medians reported
* Generated: 2026-11-24 13:18:47Z

## Verdict: ADOPT local ephemeral disk for tempdb (tested workload)

All configured four-layer checks passed. The performance result applies to the tested workload; see Deep analysis for the local-disk queue and production-validation caveats.

| Layer | Result |
|---|---|
| 1 Consistency | PASS |
| 2 Performance | PASS - Adopt local ephemeral disk for tempdb (EPR-like job +51.2%, unweighted avg read+write latency +68.3%) |
| 3 Storage headroom | PASS (configured thresholds) |
| 4 Recoverability | PASS |

## KPI comparison

"Change" is the improvement of C over B (+ = C better). SQL Server file-stat latency values are average latency per I/O; P95 values are percentiles of 5-second interval averages.

| KPI | Unit | Test B | Test C | Change |
|---|---|---:|---:|---:|
| EPR duration (median) | s | 619.53 | 302.6 | +51.2% |
| EPR duration (min of runs) | s | 592.83 | 301.42 | +49.2% |
| EPR duration (max of runs) | s | 635.01 | 304.18 | +52.1% |
| CPU time (query stats) | s | 403.98 | 399.81 | +1% |
| CPU utilisation, average | % | 9.73 | 17.73 | n/a |
| Logical reads | pages | 15,495,797 | 15,484,904 | +0.1% |
| Physical reads | pages | 5,548,144 | 5,178,470 | +6.7% |
| Logical writes | pages | 3,649,575 | 3,621,341 | +0.8% |
| tempdb read volume | GB | 40.75 | 38.03 | n/a |
| tempdb write volume | GB | 52.8 | 52.32 | n/a |
| tempdb avg read latency | ms | 22.31 | 8.43 | +62.2% |
| tempdb avg write latency | ms | 90.51 | 27.3 | +69.8% |
| tempdb P95 read latency | ms | 57.69 | 51.8 | +10.2% |
| tempdb P95 write latency | ms | 4,238.77 | 269.38 | +93.6% |
| tempdb peak used (data + log) | GB | 12.65 | 13.93 | n/a |
| tempdb internal-object peak (sampled worktable footprint) | MB | 4,511.69 | 4,511.31 | n/a |
| tempdb autogrowth events (estimate, all runs) |  | 0 | 0 | n/a |
| Data file avg read latency | ms | 70.42 | 85.64 | -21.6% |
| Data file read volume | GB | 1.59 | 1.54 | n/a |
| Log file avg write latency | ms | 1.5 | 1.5 | +0% |
| Log file P95 write latency | ms | – | – | n/a |
| Wait PAGEIOLATCH | s | 601.63 | 240.04 | +60.1% |
| Wait PAGELATCH | s | 0.1 | 0.12 | -21.1% |
| Wait WRITELOG | s | 0.29 | 0.08 | +73.8% |
| Wait RESOURCE_SEMAPHORE | s | 0 | 0 | n/a |
| Wait LCK_M | s | 0.03 | 0.01 | +54.8% |
| Wait IO_COMPLETION | s | 1,938.18 | 749.65 | +61.3% |
| Wait CXPACKET | s | 1,870.72 | 866.66 | +53.7% |

Individual EPR durations (s): B = 635.01, 592.83, 619.53; C = 302.6, 304.18, 301.42

## Decision table

| tempdb latency | EPR duration | Conclusion |
|---|---|---|
| lower | shorter | Adopt the local disk (check layers 3 and 4) |
| lower | unchanged | tempdb I/O is not the bottleneck - look elsewhere |
| unchanged / higher | shorter | gain not caused by tempdb - check noise, caches, plans |
| unchanged / higher | unchanged | no benefit from moving tempdb |
| any | longer | do not adopt |

Measured: unweighted sum of average tempdb read + write latency 112.82 ms -> 35.73 ms (+68.3%); this is a summary indicator, not a weighted overall latency. EPR duration 619.53 (+51.2%). Changes below 5% count as unchanged. => **Adopt local ephemeral disk for tempdb**: tempdb latency is lower and the EPR duration is shorter. Adopt, subject to layers 3 and 4.

## OS-level volume counters during the measured runs (median of runs)

| Volume | Metric | Test B | Test C |
|---|---|---:|---:|
| tempdb (K: / D:) | iopsAvg | 3,400.6 | 6,729.7 |
| tempdb (K: / D:) | iopsMax | 5,492.46 | 21,371.65 |
| tempdb (K: / D:) | mbpsAvg | 153.08 | 299.25 |
| tempdb (K: / D:) | mbpsMax | 213.72 | 481.17 |
| tempdb (K: / D:) | readLatMsAvg | 30.33 | 14.63 |
| tempdb (K: / D:) | writeLatMsAvg | 520.24 | 128.91 |
| tempdb (K: / D:) | writeLatMsP95 | 4,346.28 | 277.27 |
| tempdb (K: / D:) | queueAvg | 73.1 | 64.52 |
| tempdb (K: / D:) | queueMax | 253 | 223 |
| data (F: / F:) | iopsAvg | 4 | 8.66 |
| data (F: / F:) | iopsMax | 191.22 | 232.67 |
| data (F: / F:) | mbpsAvg | 2.67 | 5.08 |
| data (F: / F:) | mbpsMax | 117.89 | 119.77 |
| data (F: / F:) | readLatMsAvg | 34.42 | 77.39 |
| data (F: / F:) | writeLatMsAvg | – | – |
| data (F: / F:) | writeLatMsP95 | – | – |
| data (F: / F:) | queueAvg | 0.14 | 0.67 |
| data (F: / F:) | queueMax | 16 | 41 |
| log (G: / G:) | iopsAvg | 0.01 | 0.01 |
| log (G: / G:) | iopsMax | 0.8 | 0.8 |
| log (G: / G:) | mbpsAvg | 0 | 0 |
| log (G: / G:) | mbpsMax | 0.03 | 0.03 |
| log (G: / G:) | readLatMsAvg | – | – |
| log (G: / G:) | writeLatMsAvg | – | – |
| log (G: / G:) | writeLatMsP95 | – | – |
| log (G: / G:) | queueAvg | 0 | 0 |
| log (G: / G:) | queueMax | 0 | 0 |

## Layer 1 - consistency

| Check | Result | Detail |
|---|---|---|
| EPR result identical in all runs of Test B | PASS | 4 runs compared |
| EPR result identical in all runs of Test C | PASS | 4 runs compared |
| EPR result identical between Test B and Test C | PASS | B: 13601/-2009074824/6805259093.3244 / C: 13601/-2009074824/6805259093.3244 |
| tempdb location differs (B on K:, C on the local disk) | PASS | B: K:\SQLTempDB / C: D:\SQLTempDB |
| same workload mode and run count | PASS | Synthetic, 1 warm-up + 3 measured |
| same VM size | PASS | Standard_E8ds_v5 / Standard_E8ds_v5 |
| same SQL Server build | PASS | 15.0.4470.1 / 15.0.4470.1 |
| same max server memory (MB) | PASS | 16384 / 16384 |
| same max degree of parallelism | PASS | 8 / 8 |
| same cost threshold for parallelism | PASS | 50 / 50 |
| same tempdb layout (file count, size, growth) | PASS | B: 8 data files x 8192 MB (1024 MB), log 8192 MB (1024 MB) / C: 8 data files x 8192 MB (1024 MB), log 8192 MB (1024 MB) |
| same benchmark database settings | PASS | {"name":"EprBench","compatibility_level":150,"recovery_model_desc":"SIMPLE","is_read_committed_snapshot_on":false,"is_auto_create_stats_on":true} |
| same data / log file locations (persistent disks) | PASS | F:\SQLData\EprBench_data.mdf,G:\SQLLog\EprBench_log.ldf |
| same data volume (FactRows) | PASS | 8000000 / 8000000 |

## Layer 3 - storage headroom

| Check (Test C) | Result | Detail |
|---|---|---|
| Capacity rule: local disk >= max observed B/C peak x 1.25 | PASS | local disk 300 GB / max observed peak 13.9 GB (B 12.7, C 13.9) x 1.25 = 17.4 GB |
| No frequent tempdb autogrowth in C (<= 3 per run) | PASS | 0.0 per run |
| data volume F: average queue <= 2 | PASS | avg 0.67, max 41 |
| log volume G: average queue <= 2 | PASS | avg 0, max 0 |
| Data Disk IOPS Consumed Percentage [LUN0-data]: no >= 95% stretch of 5 min, headroom >= 20% | PASS | p95 0%, max 0%, minutes >= 95%: 0 (longest 0), headroom 100% |
| Data Disk IOPS Consumed Percentage [LUN1-log]: no >= 95% stretch of 5 min, headroom >= 20% | PASS | p95 0%, max 0%, minutes >= 95%: 0 (longest 0), headroom 100% |
| Data Disk Bandwidth Consumed Percentage [LUN0-data]: no >= 95% stretch of 5 min, headroom >= 20% | PASS | p95 0%, max 0%, minutes >= 95%: 0 (longest 0), headroom 100% |
| Data Disk Bandwidth Consumed Percentage [LUN1-log]: no >= 95% stretch of 5 min, headroom >= 20% | PASS | p95 0%, max 0%, minutes >= 95%: 0 (longest 0), headroom 100% |
| VM Uncached IOPS Consumed Percentage [vm]: no >= 95% stretch of 5 min, headroom >= 20% | PASS | p95 0%, max 0%, minutes >= 95%: 0 (longest 0), headroom 100% |
| VM Uncached Bandwidth Consumed Percentage [vm]: no >= 95% stretch of 5 min, headroom >= 20% | PASS | p95 0%, max 0%, minutes >= 95%: 0 (longest 0), headroom 100% |
| VM Cached IOPS Consumed Percentage [vm]: no >= 95% stretch of 5 min, headroom >= 20% | PASS | p95 0%, max 0%, minutes >= 95%: 0 (longest 0), headroom 100% |
| VM Cached Bandwidth Consumed Percentage [vm]: no >= 95% stretch of 5 min, headroom >= 20% | PASS | p95 2%, max 2%, minutes >= 95%: 0 (longest 0), headroom 98% |
| Temp Disk IOPS Consumed Percentage (derived) [vm]: no >= 95% stretch of 5 min, headroom >= 20% | PASS | p95 34.32%, max 34.32%, minutes >= 95%: 0 (longest 0), headroom 65.7% |
| Temp Disk Bandwidth Consumed Percentage (derived) [vm]: no >= 95% stretch of 5 min, headroom >= 20% | PASS | p95 72.42%, max 72.42%, minutes >= 95%: 0 (longest 0), headroom 27.6% |

Azure Monitor, 1-minute granularity, measured runs only (per LUN):

| Test | Metric | LUN | avg % | p95 % | max % | min >= 95% | longest stretch (min) |
|---|---|---|---:|---:|---:|---:|---:|
| B | Data Disk IOPS Consumed Percentage | LUN2-tempdb | 81.62 | 100 | 100 | 19 | 7 |
| B | Data Disk IOPS Consumed Percentage | LUN1-log | 0 | 0 | 0 | 0 | 0 |
| B | Data Disk IOPS Consumed Percentage | LUN3-backup | 0 | 0 | 0 | 0 | 0 |
| B | Data Disk IOPS Consumed Percentage | LUN0-data | 0 | 0 | 0 | 0 | 0 |
| C | Data Disk IOPS Consumed Percentage | LUN0-data | 0 | 0 | 0 | 0 | 0 |
| C | Data Disk IOPS Consumed Percentage | LUN2-tempdb | 0 | 0 | 0 | 0 | 0 |
| C | Data Disk IOPS Consumed Percentage | LUN1-log | 0 | 0 | 0 | 0 | 0 |
| C | Data Disk IOPS Consumed Percentage | LUN3-backup | 0 | 0 | 0 | 0 | 0 |
| B | Data Disk Bandwidth Consumed Percentage | LUN2-tempdb | 93.91 | 100 | 100 | 30 | 10 |
| B | Data Disk Bandwidth Consumed Percentage | LUN0-data | 0 | 0 | 0 | 0 | 0 |
| B | Data Disk Bandwidth Consumed Percentage | LUN1-log | 0 | 0 | 0 | 0 | 0 |
| B | Data Disk Bandwidth Consumed Percentage | LUN3-backup | 0 | 0 | 0 | 0 | 0 |
| C | Data Disk Bandwidth Consumed Percentage | LUN3-backup | 0 | 0 | 0 | 0 | 0 |
| C | Data Disk Bandwidth Consumed Percentage | LUN0-data | 0 | 0 | 0 | 0 | 0 |
| C | Data Disk Bandwidth Consumed Percentage | LUN2-tempdb | 0 | 0 | 0 | 0 | 0 |
| C | Data Disk Bandwidth Consumed Percentage | LUN1-log | 0 | 0 | 0 | 0 | 0 |

## Layer 4 - recoverability

| Step | Result | Duration |
|---|---|---|
| baseline | PASS | 0 s |
| sql-service-restart | PASS | 3 s |
| ephemeral-folder-lost | PASS | 164 s |
| vm-restart | PASS | 117 s |
| vm-deallocate-start | PASS | 305 s |

## Notes

* tempdb peak is the maximum of used space (user + internal + version store) plus used log seen by the 5-second sampler; short peaks between samples are possible, which is why the capacity rule uses a 1.25 safety factor.
* The internal-object figure is a sampled peak footprint, not cumulative spill bytes or total spill volume.
* Azure Monitor headroom values are derived from 1-minute average rates and the VM SKU combined temp-disk/cached-disk limit. They cannot rule out brief sub-minute peaks.
* OS logical-disk counters are sampled at about 5-second intervals. Their queue and throughput values have different scopes and aggregation from Azure Monitor and SQL Server file statistics.
* Results are only valid for the synthetic EPR-like workload unless the real EPR job was configured (bench.settings.json: WorkloadMode Command / AgentJob).

## Deep analysis

### What the measurements support

* The measured EPR-like job fell from a B median of 619.53 s to a C median of 302.60 s (+51.2%; 316.93 s faster). B runs: mean 615.79 s, sample SD 21.34 s; C runs: mean 302.73 s, sample SD 1.38 s. The B range (592.83-635.01 s) does not overlap the C range (301.42-304.18 s), but each condition has only 3 measured runs and was executed once in sequence, so these are descriptive results, not a statistical significance claim.
* Work done was similar: CPU time 404.0 s vs 399.8 s; logical reads 15,495,797 vs 15,484,904; logical writes 3,649,575 vs 3,621,341; tempdb write volume 52.80 vs 52.32 GB. The matching output fingerprint and broadly similar work volumes support the interpretation that the elapsed-time gain is primarily an I/O-path effect, not less query work.
* SQL Server tempdb average read latency improved +62.2% (22.31 to 8.43 ms); average write latency improved +69.8% (90.51 to 27.30 ms). The reported combined latency change is an unweighted sum of those two averages, not a read/write-volume-weighted latency.
* Azure Monitor showed the B tempdb Managed Disk (LUN2) at 100% p95 consumed IOPS and bandwidth, with longest >=95% stretches of 7 and 10 minutes respectively. This is direct evidence of sustained B-side disk saturation during the measured windows.
* In C, the derived local-temp-disk utilization was 63.15% average / 72.42% p95 bandwidth and 17.41% average / 34.32% p95 IOPS over 1-minute metric points. These support the configured sustained-headroom thresholds, but are not instantaneous peak measurements.
* The 5-second Windows logical-disk samples show queueAvg/max 73.1/253 on B and 64.52/223 on C; C still has substantial outstanding I/O. At the same time, OS average write latency fell from 520.24 to 128.91 ms, and C reached a maximum combined read/write rate of 481.17 MiB/s. The automated queue checks cover persistent F:/G: volumes only. Therefore, the Layer 3 PASS must not be read as proof that the tempdb disk never queues or approaches its throughput limit.

### Scope, caveats, and recommendation

* This is a synthetic, deliberately tempdb-heavy EPR-like workload (8 million source rows, 3 passes, 450-byte row padding, row mode, and a capped memory grant). It is designed to make the storage path measurable; it is not evidence that a production EPR job will improve by the same percentage.
* The run used one warm-up and three measured runs per layout, with B followed by C rather than alternating or counterbalancing the order. The observed separation is large and internally consistent, but more repetitions and randomized order would improve confidence against time-dependent host or cache effects.
* Azure Monitor headroom is based on 1-minute averages; the OS sampler is a separate 5-second logical-disk counter. Those sources differ in time window, scope, and aggregation. Investigate the local-disk queue/throughput with the production workload and confirm required latency and throughput headroom before treating storage headroom as production-qualified.
* D: is ephemeral and is intentionally lost on deallocation/replacement. Keep user databases, logs, backups, and any durable data on persistent storage. The boot task successfully rebuilt tempdb and brought SQL/Agent and EprBench online after SQL restart, folder deletion, VM restart, and deallocate/start; the latter took about 305 s in this run.
* Recommendation: adopt local ephemeral tempdb for this tested synthetic profile, subject to a production-like EPR pilot and explicit confirmation of D: queue, throughput, latency, and startup/recovery requirements. Do not use the 51.2% result as a production capacity or performance forecast.
