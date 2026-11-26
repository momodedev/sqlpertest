<#
.SYNOPSIS
  Formats the Azure data disks (NTFS, 64 KB allocation unit) and assigns the drive letters from config.json:
  data -> DataDrive, log -> LogDrive, tempdb -> TempDbDrive (the "K:" disk used by Test B), backup -> BackupDrive.
  The Azure LUN of every disk is resolved from Win32_DiskDrive; the OS disk and the ephemeral disk are excluded.
  Idempotent. Prints DISK_MAP=<json> and BENCH_RESULT=OK|FAIL.
#>
[CmdletBinding()]
param()

. "$PSScriptRoot\Common.ps1"

try {
    $cfg = Get-BenchConfig
    $roles = @(
        @{ Role = 'data'; Drive = $cfg.DataDrive; Label = 'SQLData' }
        @{ Role = 'log'; Drive = $cfg.LogDrive; Label = 'SQLLog' }
        @{ Role = 'tempdb'; Drive = $cfg.TempDbDrive; Label = 'SQLTempDB' }
        @{ Role = 'backup'; Drive = $cfg.BackupDrive; Label = 'SQLBackup' }
    )

    $osDiskNumber = (Get-Partition -DriveLetter C).DiskNumber
    $tempVol = Get-Volume | Where-Object { $_.FileSystemLabel -eq 'Temporary Storage' -and $_.DriveLetter } | Select-Object -First 1
    $tempDiskNumber = $null
    if ($tempVol) { $tempDiskNumber = (Get-Partition -DriveLetter $tempVol.DriveLetter -ErrorAction SilentlyContinue).DiskNumber }

    $lunMap = Get-DiskLunMap
    $candidates = @($lunMap.Values | Where-Object { $_.DiskNumber -ne $osDiskNumber -and $_.DiskNumber -ne $tempDiskNumber })
    Write-BenchLog ('OS disk #{0}, ephemeral disk #{1}, data-disk candidates: {2}' -f $osDiskNumber, $tempDiskNumber, (($candidates | ForEach-Object { "#$($_.DiskNumber)=LUN$($_.Lun)" }) -join ', '))

    $result = @()
    foreach ($r in $roles) {
        $lun = [int]$cfg.Luns.($r.Role)
        $match = @($candidates | Where-Object { $_.Lun -eq $lun })
        if ($match.Count -ne 1) { throw "Cannot resolve Azure LUN $lun for role '$($r.Role)' (matches: $($match.Count)). Candidates: $(($candidates | ConvertTo-Json -Compress -Depth 3))" }
        $disk = Get-Disk -Number $match[0].DiskNumber
        if ($disk.IsOffline) { Set-Disk -Number $disk.Number -IsOffline $false }
        if ($disk.IsReadOnly) { Set-Disk -Number $disk.Number -IsReadOnly $false }
        $letter = $r.Drive.TrimEnd(':')
        $existing = Get-Partition -DiskNumber $disk.Number -ErrorAction SilentlyContinue | Where-Object { $_.Type -ne 'Reserved' -and $_.DriveLetter }
        if ($existing -and $existing.DriveLetter -eq $letter[0]) {
            Write-BenchLog "Disk #$($disk.Number) (LUN $lun, $($r.Role)) already mounted as $($r.Drive)"
        }
        else {
            if ($disk.PartitionStyle -eq 'RAW') { Initialize-Disk -Number $disk.Number -PartitionStyle GPT | Out-Null }
            $part = New-Partition -DiskNumber $disk.Number -UseMaximumSize -DriveLetter $letter
            Format-Volume -Partition $part -FileSystem NTFS -AllocationUnitSize 65536 -NewFileSystemLabel $r.Label -Confirm:$false | Out-Null
            Write-BenchLog "Disk #$($disk.Number) (LUN $lun, $($r.Role)) formatted as $($r.Drive) (NTFS, 64 KB)"
        }
        $vol = Get-Volume -DriveLetter $letter
        $result += [ordered]@{ role = $r.Role; lun = $lun; diskNumber = $disk.Number; drive = $r.Drive; sizeGB = [math]::Round($vol.Size / 1GB, 1); label = $vol.FileSystemLabel }
    }

    $local = Get-LocalTempDrive -Config $cfg
    $lv = Get-Volume -DriveLetter $local.TrimEnd(':') -ErrorAction SilentlyContinue
    $result += [ordered]@{ role = 'ephemeral'; lun = $null; diskNumber = $tempDiskNumber; drive = $local; sizeGB = if ($lv) { [math]::Round($lv.Size / 1GB, 1) } else { $null }; label = if ($lv) { $lv.FileSystemLabel } else { $null } }

    Write-Output ('DISK_MAP=' + ($result | ConvertTo-Json -Compress -Depth 4))
    Write-Output 'BENCH_RESULT=OK'
}
catch {
    Write-BenchLog "Initialize-Disks failed: $($_.Exception.Message)" 'ERROR'
    Write-Output 'BENCH_RESULT=FAIL'
    exit 1
}
