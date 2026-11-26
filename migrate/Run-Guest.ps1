param(
    [ValidateSet('Init','Seed','Stage','CopyFull','CopyLog','CopyFinal','Finalize','Recover','Read','Write','CloseShare')][string]$Phase,
    [ValidateSet('src','dst')][string]$Side,
    [ValidatePattern('^[a-f0-9]{12}$')][string]$Run,
    [string]$TransferSecret,
    [string]$SqlSecret
)
$ErrorActionPreference = 'Stop'
if ($env:COMPUTERNAME -ne "sqlmig-$Side") { throw 'Unexpected Windows computer name.' }
$root = 'B:\SqlMig'
$folder = "$root\$Run"
$dbs = @("Orders_$Run", "Billing_$Run")
$login = "MigApp_$Run"
$sid = '0x' + $Run + '1234567890ABCDEF1234'
$job = "MigSmoke_$Run"
$share = "SqlMig$Run"
$cleanupUser = "mig$Run"

function Sql([string]$Text, [string]$Database = 'master') {
    $connection = [System.Data.SqlClient.SqlConnection]::new(
        "Server=lpc:.;Initial Catalog=$Database;Integrated Security=true;Connect Timeout=10;Application Name=SqlMigLab"
    )
    try {
        $connection.Open()
        $command = $connection.CreateCommand()
        $command.CommandTimeout = 240
        $command.CommandText = $Text
        $table = [System.Data.DataTable]::new()
        $reader = $command.ExecuteReader()
        try { $table.Load($reader) } finally { $reader.Dispose() }
        foreach ($row in $table.Rows) { $row }
    } finally { $connection.Dispose() }
}

function Initialize-Volumes {
    $os = (Get-Partition -DriveLetter C).DiskNumber
    for ($lun = 0; $lun -lt 3; $lun++) {
        $letter = @('F','L','B')[$lun]
        $candidates = @(Get-CimInstance Win32_DiskDrive | Where-Object {
            $_.Index -ne $os -and $_.SCSILogicalUnit -eq $lun -and
            [math]::Abs([long]$_.Size - 32GB) -lt 1GB
        })
        if ($candidates.Count -ne 1) { throw "Cannot safely identify the 32 GiB managed disk at LUN $lun." }
        $disk = Get-Disk -Number $candidates[0].Index
        if ($disk.IsBoot -or $disk.IsSystem) { throw "Refusing to format disk $($disk.Number)." }
        if ($disk.IsOffline) { Set-Disk -Number $disk.Number -IsOffline $false }
        if ($disk.IsReadOnly) { Set-Disk -Number $disk.Number -IsReadOnly $false }
        if ($disk.PartitionStyle -eq 'RAW') {
            if (Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue) { throw "Drive $letter is already in use." }
            Initialize-Disk -Number $disk.Number -PartitionStyle GPT
            New-Partition -DiskNumber $disk.Number -UseMaximumSize -DriveLetter $letter |
                Format-Volume -FileSystem NTFS -AllocationUnitSize 65536 -NewFileSystemLabel "SQLMIG-$letter" -Force -Confirm:$false
        }
        if ((Get-Partition -DriveLetter $letter).DiskNumber -ne $disk.Number -or
            (Get-Volume -DriveLetter $letter).FileSystemLabel -ne "SQLMIG-$letter") {
            throw "Drive $letter does not match the expected managed disk."
        }
    }
    foreach ($path in @('F:\SqlMig','L:\SqlMig',$root,$folder)) {
        New-Item -ItemType Directory -Force -Path $path | Out-Null
        & icacls.exe $path /grant 'NT SERVICE\MSSQLSERVER:(OI)(CI)M' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Could not grant SQL Server access to $path." }
    }
}

function Invoke-Backup([string]$Db, [string]$Kind) {
    $ext = if ($Kind -eq 'full') { 'bak' } else { 'trn' }
    $path = "$folder\${Db}_${Kind}.$ext"
    $type = if ($Kind -eq 'full') { 'DATABASE' } else { 'LOG' }
    $name = "${Db}_${Kind}"
    if (@(Sql "SELECT 1 FROM msdb.dbo.backupset WHERE database_name=N'$Db' AND name=N'$name'").Count) {
        if (!(Test-Path -LiteralPath $path)) { throw "Backup history exists but the file is absent: $name." }
        return
    }
    if (Test-Path -LiteralPath $path) { throw "Untracked backup file exists: $name." }
    Sql "BACKUP $type [$Db] TO DISK=N'$path' WITH CHECKSUM, COMPRESSION, NAME=N'$name';" | Out-Null
}

function Add-Marker([string]$Db, [int]$Id, [string]$Value) {
    Sql "IF NOT EXISTS (SELECT 1 FROM dbo.Probe WHERE Id=$Id) INSERT dbo.Probe VALUES ($Id,N'$Value');" $Db | Out-Null
}

$result = switch ($Phase) {
    Init {
        $engine = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\MSSQL15.MSSQLSERVER\MSSQLServer'
        if ((Get-ItemPropertyValue $engine LoginMode) -ne 2) {
            Set-ItemProperty $engine LoginMode 2
            Restart-Service MSSQLSERVER -Force
        }
        Start-Service SQLSERVERAGENT
        $server = Sql "SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(32)) AS Build, CAST(SERVERPROPERTY('Edition') AS nvarchar(100)) AS Edition, CAST(SERVERPROPERTY('Collation') AS nvarchar(128)) AS Collation, IS_SRVROLEMEMBER('sysadmin') AS Administrator"
        if ($server.Administrator -ne 1 -or $server.Edition -notmatch 'Developer') { throw 'Expected SQL Developer and a Windows SQL administrator.' }
        Initialize-Volumes | Out-Null
        $quoted = $SqlSecret.Replace("'", "''")
        Sql "IF SUSER_ID(N'$login') IS NULL CREATE LOGIN [$login] WITH PASSWORD=N'$quoted', SID=$sid, CHECK_POLICY=ON;
IF SUSER_SID(N'$login') <> $sid THROW 51000, 'Application login SID does not match.', 1;
IF NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name=N'$job')
BEGIN
EXEC msdb.dbo.sp_add_job @job_name=N'$job', @enabled=0;
EXEC msdb.dbo.sp_add_jobstep @job_name=N'$job', @step_name=N'Check migrated database', @database_name=N'$($dbs[0])', @command=N'IF NOT EXISTS (SELECT 1 FROM dbo.Probe) THROW 51000, ''No probe rows'', 1;';
EXEC msdb.dbo.sp_add_jobserver @job_name=N'$job';
END;" | Out-Null
        if ($Side -eq 'src') {
            $secret = ConvertTo-SecureString $TransferSecret -AsPlainText -Force
            if (Get-LocalUser -Name $cleanupUser -ErrorAction SilentlyContinue) {
                Set-LocalUser -Name $cleanupUser -Password $secret
            } else {
                New-LocalUser -Name $cleanupUser -Password $secret | Out-Null
            }
            $principal = "$env:COMPUTERNAME\$cleanupUser"
            & icacls.exe $folder /grant "${principal}:(OI)(CI)RX" | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Unable to set transfer-directory read access.' }
            if (!(Get-SmbShare -Name $share -ErrorAction SilentlyContinue)) {
                New-SmbShare -Name $share -Path $folder -ReadAccess $principal -EncryptData $true | Out-Null
            }
            $rule = "SqlMig-$Run"
            if (!(Get-NetFirewallRule -Name $rule -ErrorAction SilentlyContinue)) {
                New-NetFirewallRule -Name $rule -DisplayName $rule -Direction Inbound -Action Allow -Protocol TCP -LocalPort 445 -RemoteAddress 10.243.53.5 | Out-Null
            }
        }
        [ordered]@{ Build = $server.Build; Edition = $server.Edition; Collation = $server.Collation }
    }
    { $_ -in 'Seed','Stage','Finalize' } {
        if ($Side -ne 'src') { throw 'Source phase on wrong VM.' }
        foreach ($db in $dbs) {
            if ($Phase -eq 'Seed') {
                if (!(Sql "SELECT 1 FROM sys.databases WHERE name=N'$db';")) {
                    Sql "CREATE DATABASE [$db] ON PRIMARY (NAME=N'${db}_data',FILENAME=N'F:\SqlMig\$db.mdf') LOG ON (NAME=N'${db}_log',FILENAME=N'L:\SqlMig\$db.ldf');" | Out-Null
                }
                Sql "ALTER DATABASE [$db] SET RECOVERY FULL;" | Out-Null
                Sql "IF OBJECT_ID(N'dbo.Probe') IS NULL CREATE TABLE dbo.Probe(Id int PRIMARY KEY, Payload nvarchar(100) NOT NULL);
IF USER_ID(N'$login') IS NULL CREATE USER [$login] FOR LOGIN [$login];
GRANT SELECT, INSERT ON dbo.Probe TO [$login];
IF NOT EXISTS (SELECT 1 FROM dbo.Probe WHERE Id=1)
BEGIN
;WITH digits AS (SELECT i FROM (VALUES(0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) d(i)),
n AS (SELECT 1+a.i+10*b.i+100*c.i+1000*d.i AS i FROM digits a CROSS JOIN digits b CROSS JOIN digits c CROSS JOIN digits d)
INSERT dbo.Probe SELECT i, CONVERT(nvarchar(100), HASHBYTES('SHA2_256',CONCAT(DB_NAME(),':',i)),2) FROM n;
END;" $db | Out-Null
                Invoke-Backup $db 'full'
            } elseif ($Phase -eq 'Stage') {
                Add-Marker $db 10001 'log-sync'
                Invoke-Backup $db 'log'
            } else {
                Add-Marker $db 10002 'final-log'
                Invoke-Backup $db 'final'
            }
        }
        @{ Databases = $dbs }
    }
    { $_ -in 'CopyFull','CopyLog','CopyFinal' } {
        if ($Side -ne 'dst') { throw 'Restore phase on wrong VM.' }
        $remote = "\\10.243.53.4\$share"
        $kind = @{ CopyFull='full'; CopyLog='log'; CopyFinal='final' }[$Phase]
        $ext = if ($kind -eq 'full') { 'bak' } else { 'trn' }
        New-SmbMapping -RemotePath $remote -UserName "sqlmig-src\$cleanupUser" -Password $TransferSecret -Persistent $false | Out-Null
        try {
            foreach ($db in $dbs) {
                $name = "${db}_${kind}"
                $file = "$name.$ext"
                $local = "$folder\$file"
                if (@(Sql "SELECT 1 FROM msdb.dbo.restorehistory r JOIN msdb.dbo.backupset b ON r.backup_set_id=b.backup_set_id WHERE r.destination_database_name=N'$db' AND b.name=N'$name'").Count) { continue }
                Copy-Item -LiteralPath "$remote\$file" -Destination $local -Force
                if ((Get-FileHash "$remote\$file").Hash -ne (Get-FileHash $local).Hash) { throw "Transfer integrity check failed for $file." }
                Sql "RESTORE VERIFYONLY FROM DISK=N'$local' WITH CHECKSUM;" | Out-Null
                if ($kind -eq 'full') {
                    if (@(Sql "SELECT 1 FROM sys.databases WHERE name=N'$db'").Count) { throw "Target database already exists: $db." }
                    $files = @(Sql "RESTORE FILELISTONLY FROM DISK=N'$local';")
                    if ($files.Count -ne 2 -or "$($db)_data" -notin $files.LogicalName -or "$($db)_log" -notin $files.LogicalName) {
                        throw "Unexpected backup file layout for $db."
                    }
                    Sql "RESTORE DATABASE [$db] FROM DISK=N'$local' WITH CHECKSUM, NORECOVERY,
MOVE N'${db}_data' TO N'F:\SqlMig\$db.mdf', MOVE N'${db}_log' TO N'L:\SqlMig\$db.ldf';" | Out-Null
                } else {
                    Sql "RESTORE LOG [$db] FROM DISK=N'$local' WITH CHECKSUM, NORECOVERY;" | Out-Null
                }
            }
            $restoring = @(Sql "SELECT name FROM sys.databases WHERE name IN (N'$($dbs[0])',N'$($dbs[1])') AND state_desc=N'RESTORING'").Count
            if ($restoring -ne $dbs.Count) { throw 'Expected both target databases to remain RESTORING.' }
            @{ Restoring = $restoring; BackupKind = $kind }
        } finally { Remove-SmbMapping -RemotePath $remote -Force }
    }
    Recover {
        if ($Side -ne 'dst') { throw 'Recovery phase on wrong VM.' }
        foreach ($db in $dbs) {
            Sql "IF NOT EXISTS (SELECT 1 FROM msdb.dbo.restorehistory r JOIN msdb.dbo.backupset b ON r.backup_set_id=b.backup_set_id WHERE r.destination_database_name=N'$db' AND b.name=N'${db}_final') THROW 51000, 'Final log missing', 1;" | Out-Null
        }
        foreach ($db in $dbs) {
            Sql "IF EXISTS (SELECT 1 FROM sys.databases WHERE name=N'$db' AND state_desc=N'RESTORING') RESTORE DATABASE [$db] WITH RECOVERY;
IF NOT EXISTS (SELECT 1 FROM sys.databases WHERE name=N'$db' AND state_desc=N'ONLINE') THROW 51000, 'Expected ONLINE', 1;
DBCC CHECKDB ([$db]) WITH NO_INFOMSGS, ALL_ERRORMSGS;" | Out-Null
            $paths = @(Sql "SELECT physical_name, type FROM sys.master_files WHERE database_id=DB_ID(N'$db')")
            if ($paths.Count -ne 2 -or @($paths | Where-Object {$_.type -eq 0 -and $_.physical_name -like 'F:\SqlMig\*'}).Count -ne 1 -or
                @($paths | Where-Object {$_.type -eq 1 -and $_.physical_name -like 'L:\SqlMig\*'}).Count -ne 1) { throw "Wrong file placement for $db." }
        }
        $last = Sql "SELECT ISNULL(MAX(h.instance_id), 0) AS Id FROM msdb.dbo.sysjobhistory h JOIN msdb.dbo.sysjobs j ON h.job_id=j.job_id WHERE j.name=N'$job';"
        Sql "EXEC msdb.dbo.sp_start_job @job_name=N'$job';" | Out-Null
        $result = $null
        for ($i=0; $i -lt 30 -and !$result; $i++) {
            Start-Sleep 2
            $result = Sql "SELECT h.run_status FROM msdb.dbo.sysjobhistory h JOIN msdb.dbo.sysjobs j ON h.job_id=j.job_id WHERE j.name=N'$job' AND h.step_id=0 AND h.instance_id>$($last.Id);"
        }
        if (!$result -or $result.run_status -ne 1) { throw 'SQL Agent smoke job did not succeed.' }
        @{ Online = 2; CheckDb = 'Passed'; AgentJob = 'Passed'; ManagedFilePlacement = 'Passed' }
    }
    { $_ -in 'Read','Write' } {
        if ($Phase -eq 'Write' -and $Side -ne 'dst') { throw 'Writes after cutover must go to the target.' }
        $proof = foreach ($db in $dbs) {
            $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
            $builder.DataSource = 'lpc:.'
            $builder.InitialCatalog = $db
            $builder.UserID = $login
            $builder.Password = $SqlSecret
            $connection = [System.Data.SqlClient.SqlConnection]::new($builder.ConnectionString)
            try {
                $connection.Open()
                $cmd = $connection.CreateCommand()
                if ($Phase -eq 'Write') {
                    $cmd.CommandText = "IF NOT EXISTS (SELECT 1 FROM dbo.Probe WHERE Id=10003) INSERT dbo.Probe VALUES (10003,N'target-write');"
                    [void]$cmd.ExecuteNonQuery()
                }
                $cmd.CommandText = "SELECT CONCAT(COUNT_BIG(*),':',CONVERT(varchar(64), HASHBYTES('SHA2_256',
STRING_AGG(CONVERT(nvarchar(max),CONCAT(Id,'=',Payload)),';') WITHIN GROUP (ORDER BY Id)),2),
':',SUM(CASE WHEN Id=10001 AND Payload=N'log-sync' THEN 1 ELSE 0 END),
':',SUM(CASE WHEN Id=10002 AND Payload=N'final-log' THEN 1 ELSE 0 END),
':',SUM(CASE WHEN Id=10003 AND Payload=N'target-write' THEN 1 ELSE 0 END)) FROM dbo.Probe;"
                [ordered]@{ Database = $db; Signature = $cmd.ExecuteScalar() }
            } finally { $connection.Dispose() }
        }
        @{ Databases = @($proof) }
    }
    CloseShare {
        if ($Side -ne 'src') { throw 'Share cleanup phase on wrong VM.' }
        if (Get-SmbShare -Name $share -ErrorAction SilentlyContinue) { Remove-SmbShare -Name $share -Force }
        if (Get-LocalUser -Name $cleanupUser -ErrorAction SilentlyContinue) { Remove-LocalUser -Name $cleanupUser }
        if (Get-NetFirewallRule -Name "SqlMig-$Run" -ErrorAction SilentlyContinue) { Remove-NetFirewallRule -Name "SqlMig-$Run" }
        @{ Closed = $true }
    }
}
Write-Output ('SQLMIG=' + (ConvertTo-Json -InputObject $result -Compress -Depth 6))
