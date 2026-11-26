# SQL Server VM migration rehearsal

This is a non-production, side-by-side rehearsal from `Standard_E32bs_v5` to `Standard_E32bds_v5`. It creates two SQL Server 2019 Developer VMs and two synthetic user databases. It does not resize or modify an existing VM, change production DNS, or decommission the source.

## Run

Use Windows PowerShell, Azure CLI with Bicep, and an account allowed to deploy into an approved existing resource group. Verify SKU restrictions and quota for at least 64 additional regional vCPUs and 32 per family. Azure can still reject the deployment for physical capacity.

From this directory:

```powershell
az login
$scope = @{
    Subscription = '<subscription GUID>'
    ResourceGroup = '<existing approved resource group>'
}
$password = Read-Host 'New lab-only Windows administrator password' -AsSecureString
.\Deploy-Lab.ps1 @scope -Location southeastasia -AdminPassword $password   # ARM validation only
.\Deploy-Lab.ps1 @scope -Location southeastasia -AdminPassword $password -Apply
.\Invoke-Rehearsal.ps1 @scope -AdminPassword $password
```

Keep the lab credential in your approved secret store if you need to repeat the run. No password is written to the evidence file or command line. The deployment refuses to overwrite an existing `sqlmig-*` resource. Each rehearsal creates a new run ID, fresh database names, and a separate `result-<id>.json`; rerunning after failure starts a new rehearsal rather than replacing an old database. Review retained databases, backups, and Run Command resources before repeatedly testing.

## Acceptance criteria

1. Both VMs have the intended SKUs and identical SQL builds, editions, and collations. The OS disk and the three database data, database log, and backup disks are managed disks. The local temporary disk is not used for durable SQL files.
2. Both databases use FULL recovery. A full backup plus a synchronization log and a final log are copied over encrypted private SMB, verified with SHA-256 and SQL backup checksums, and restored in order using `NORECOVERY`. The target stays `RESTORING` through the final log; the script never uses `WITH REPLACE`.
3. Both databases come `ONLINE`, pass `DBCC CHECKDB`, and use the expected managed paths. A SQL login with a matching SID authenticates and reads both databases; the scripted SQL Agent smoke job succeeds.
4. The source and recovered target have identical row counts and ordered SHA-256 payload signatures before target writes. A source-read probe verifies pre-write rollback. The subsequent target-only write is absent from the source, demonstrating why rolling back after writes requires reconciliation.

`CutoverElapsedSeconds` is lab orchestration time from the final source phase through the target read probe. It includes Azure Run Command overhead and is **not** a production downtime estimate. The probes run locally on each SQL host and switch their selected host, not DNS or an application connection string.

## Before using this approach in production

This lab covers two databases, a SID-preserved synthetic login, and a disabled scheduled job definition that is tested on demand. A full instance migration also requires inventory, secure transfer or recreation, and validation of your actual logins and roles, Agent jobs and schedules, credentials/proxies, linked servers, Database Mail, operators/alerts, certificates/TDE keys, instance settings and service accounts, and application connectivity. Native user database backups do not transfer these instance dependencies. Do not treat Developer Edition as a production license.

Use your approved backup chain, coordinating all intervening log backups with existing jobs so none are skipped. Drain all writers before the final logs, validate across databases before switching, verify a new target backup, and retain the source. Never switch back after target writes without an approved reconciliation or reverse migration plan. See [Microsoft's log restore guidance](https://learn.microsoft.com/en-us/sql/relational-databases/backup-restore/restore-a-transaction-log-backup-sql-server).

The two lab VMs and their disks are deliberately retained for review and may incur charges. Clean up the `sqlmig-*` lab resources only after approval; do not delete the shared resource group.
