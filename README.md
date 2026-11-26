# SQL Server on Azure VM - tempdb benchmark (Test B vs Test C)

Deploys a SQL Server VM with Terraform and benchmarks one change: **where tempdb lives**.

| Test | tempdb location | Everything else |
|---|---|---|
| **B** | not separated - 8 tempdb data files + log on the **K: Premium SSD (P30) Managed Disk** | identical |
| **C** | **local ephemeral SSD** (`D:\SQLTempDB`), recreated automatically at every boot | identical |

User data (F:), user log (G:) and backups (H:) always stay on persistent Managed Disks. Same VM, SQL build, max memory, MAXDOP, cost threshold,
database, procedure/parameters, and tempdb file count / size / growth in both tests (Layer 1 of the report verifies this).
Method: 1 warm-up + 3 measured runs per test, medians reported. Source: *3M SQL Server on Azure VM tempdb 分离性能测试与 Benchmark 方案*.

## What gets deployed (`infra\terraform`)

* VNet, subnet, NSG (RDP only from `allowed_rdp_cidrs`), public IP, NIC
* `Standard_E8ds_v5` Windows Server 2022 + SQL Server 2019 Developer (marketplace image, SQL IaaS extension)
* Premium_LRS data disks: F: data 1 TB (ReadOnly cache), G: log 512 GB, K: tempdb 1 TB (no cache), H: backup 512 GB; D: = local ephemeral SSD
* optional results storage account (`create_results_storage`, off by default)

## Prerequisites

Windows PowerShell 5.1, Azure CLI (logged in: `az login`), Terraform >= 1.5, Contributor on the subscription. Python is only needed by the Azure CLI.

## Quick start

```powershell
cd infra\terraform
copy terraform.tfvars.example terraform.tfvars      # set subscription_id (+ required_tags / existing resource group if your policy needs them)

cd ..\..\scripts\local
.\Run-All.ps1 -AutoApprove                          # deploy, prepare, Test B, Test C, metrics, recoverability, report
.\Run-All.ps1 -AutoApprove -DestroyWhenDone         # ... and terraform destroy at the end
```

`Run-All.ps1` is a thin driver; every step can be run on its own (all take `-RunId`, default `results\current-run.txt`):

| Step | Script |
|---|---|
| 1 deploy (init, validate, plan, apply) | `Deploy-Infrastructure.ps1 [-PlanOnly] [-AutoApprove]` |
| 2 initialise disks, SQL settings, `EprBench` database and data (idempotent) | `Initialize-Environment.ps1` |
| 3 Test B | `Invoke-BenchmarkTest.ps1 -Test B -RunId r1` |
| 4 Test C | `Invoke-BenchmarkTest.ps1 -Test C -RunId r1` |
| 5 Azure Monitor disk / VM metrics | `Export-AzureMonitorMetrics.ps1 -RunId r1 -Test B,C` |
| 6 recoverability (SQL restart, folder loss, VM restart, deallocate/start) | `Test-Recoverability.ps1 -RunId r1 [-SkipDeallocate]` |
| 7 report | `New-BenchmarkReport.ps1 -RunId r1` |
| 8 destroy | `Remove-Infrastructure.ps1 [-AutoApprove]` |

Measured runtime with the defaults (E8ds_v5, 8 M fact rows, 1 warm-up + 3 measured runs): environment preparation about 6 min (data load about 90 s),
Test B about 45 min (about 11 min per run, creating the 8 x 8 GB tempdb files on the Managed Disk about 7 min), Test C about 22 min (about 5.3 min per run, file creation about 3 min),
metrics export a few minutes (Azure Monitor ingestion lag), recoverability about 15 min (deallocate/start about 5 min). A complete `Run-All.ps1` takes about 1.5 - 2 h.

### Reference result (southeastasia, Standard_E8ds_v5, SQL Server 2019 Developer, tempdb 8 x 8 GB)

| | Test B (K: Premium SSD P30, no cache) | Test C (local D:) |
|---|---|---|
| Synthetic EPR-like job median | 619.5 s | 302.6 s (**+51.2 %**) |
| tempdb average read latency | 22.31 ms | 8.43 ms (**+62.2 %**) |
| tempdb average write latency | 90.51 ms | 27.30 ms (**+69.8 %**) |
| Disk utilization | K: Azure Monitor bandwidth avg 93.9 %, IOPS avg 81.6 % (p95 100 % for both) | derived temp-disk bandwidth avg 63.2 % (p95 72.4 %), IOPS avg 17.4 % (p95 34.3 %) |
| Local D: OS counters | — | 5-second samples: queue avg 64.52 / max 223; peak combined throughput 481.17 MiB/s. This is a brief near-limit sample, not the 1-minute Azure Monitor average. |
| Result checksum | 13601 / -2009074824 / 6805259093.3244 | identical |

Conclusion: the local disk is substantially faster for this synthetic profile. The configured four-layer checks passed, but the high local-disk queue and short near-limit throughput sample mean this is not proof of no transient contention. Validate with the real EPR workload before production adoption. Recovery passed (SQL restart 3 s, folder loss 164 s, VM reboot 117 s, deallocate/start 305 s until tempdb was healthy again).
Absolute numbers depend on the VM size, region and workload parameters; do not treat the synthetic result as a production forecast.

## Output (`results\<RunId>\`)

* `Test-B\`, `Test-C\` - `summary.json` (medians, peaks, consistency, OS volume counters), `run*.json`, `config-snapshot.json` (VM, SQL build, settings, tempdb layout), `azure-metrics.json`
* `recoverability.json`
* **`report.md` / `report.json`** - KPI table with improvement %, decision table, four-layer acceptance and the verdict:
  1. **Consistency** - identical result fingerprint in every run, identical configuration, only the tempdb location differs
  2. **Performance** - tempdb latency and EPR duration mapped to the decision table (changes < 5 % count as "unchanged")
  3. **Storage headroom** - 1-minute Azure Monitor IOPS/bandwidth thresholds, average queue threshold for persistent data/log disks, no frequent autogrowth, capacity rule (local disk >= max observed B/C tempdb peak x 1.25); review local temp-disk queue and 5-second bursts separately
  4. **Recoverability** - tempdb comes back on the local disk after SQL restart, deleted `D:\SQLTempDB`, VM restart and deallocate/start

KPIs: EPR duration, CPU time, logical/physical reads and writes, tempdb read/write latency (avg, P95) and volume, tempdb peak and internal-object (spill) peak, autogrowth,
data and log file latency, waits (PAGEIOLATCH, PAGELATCH, WRITELOG, RESOURCE_SEMAPHORE, LCK_M, IO_COMPLETION, CXPACKET).

## Test C boot automation

`Install-TempdbStartupTask.ps1` registers the scheduled task `SqlTempdbLocalInit` (at startup, SYSTEM) and sets the SQL Server / Agent services to *Manual*.
The task waits for the temp disk, creates `D:\SQLTempDB`, restores the ACL for the SQL service account, verifies it is writable, starts SQL Server and
Agent, verifies all 8 tempdb files and writes the event log (and posts `AlertWebhookUrl` if set). Status: `scripts\vm\Test-TempdbHealth.ps1`.

## Workload

Default: a deterministic synthetic, tempdb-heavy EPR-like procedure (`scripts\sql\04_create_epr_procedure.sql`: wide `#temp` staging, in-place update, windowed sort, hash join and hash aggregate
that spill to tempdb under a capped memory grant) over a fact table of `FactRows` rows, repeated `EprPasses` times with each staged row padded to `EprRowPadBytes` bytes
(so the tempdb footprint exceeds what the buffer pool can absorb). All operators run in row mode (`DISALLOW_BATCH_MODE`): the batch-mode sort spills thousands of tiny runs, idles in
`BPSORT` / `SLEEP_TASK` waits and gives erratic, non-I/O-bound run times. Results are only valid for this workload unless you plug in the real EPR job.

Override any default in `bench.settings.json` in the repo root, for example:

```json
{ "WorkloadMode": "Command", "EprCommand": "sqlcmd -E -d MyDb -Q \"EXEC dbo.MyEprProc\"", "ValidationQuery": "SELECT COUNT(*) AS Rows, CHECKSUM_AGG(CHECKSUM(*)) AS Chk FROM dbo.MyEprResult" }
```

`WorkloadMode`: `Synthetic` | `Command` (any command line, run on the VM) | `AgentJob` (a SQL Agent job, `AgentJobName`). Other settings: `FactRows`, `EprPasses`, `EprRowPadBytes`, `SpillGrantPercent`, `MaxServerMemoryMB`,
`MaxDop`, `CostThreshold`, `TempDbFileCount`, `TempDbFileSizeMB`, `TempDbGrowthMB`, `ClearCacheBetweenRuns`. To benchmark your own EPR database, restore it on the VM (data on F:, log on G:),
set `BenchDb` / `WorkloadMode` / `ValidationQuery` accordingly and run `Initialize-Environment.ps1 -SkipLoad` (instance configuration only, no synthetic data).

## Design notes and gotchas

* **Remote execution**: everything on the VM runs through `az vm run-command`. Long work runs as detached scheduled tasks (`Bench-<Name>`, status in `C:\bench\status`) and is polled.
  **Never start two run-commands at the same time** - their output mixes. Run-command output is limited to about 4 KB, so scripts print `KEY=json` and `BENCH_RESULT=OK|FAIL` markers and large files are pulled in chunks.
* **Azure Policy**: some tenants require tags on resource groups, forbid shared-key storage, disable public access on storage accounts and deny networking writes in new resource groups.
  Use `create_resource_group = false` with an existing group, put the required tags in `required_tags`, and keep `create_results_storage = false` (results are pulled via run-command).
* **Why a wait-bound workload**: the benchmark is intended to be I/O-bound on tempdb. During the shakedown Test B saturated the K: P30 bandwidth (about 200 MB/s), which is exactly what the local disk is meant to relieve.
* **Ephemeral disk**: contents are lost on deallocate / host move. Never place anything you cannot recreate on D:. On `ds_v5` sizes temp-disk I/O counts against the VM *cached* limits (reported in Layer 3).
* Latency P95 values are percentiles of 5-second interval averages; the tempdb peak comes from a 5-second sampler.
* Measuring spills: `sys.dm_exec_query_stats.total_spills` does not include batch-mode spills, so the report uses the tempdb internal-object peak.

## Cost and cleanup

An E8ds_v5 plus about 3 TB of Premium SSD costs a few USD per hour. Use `-DestroyWhenDone`, `Remove-Infrastructure.ps1`, or `enable_auto_shutdown = true`.
The admin password is generated by Terraform and stored only in the local state: `terraform output -raw admin_password` (from `infra\terraform`). Do not commit `terraform.tfstate`.
