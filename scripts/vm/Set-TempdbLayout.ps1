<#
.SYNOPSIS
  Places tempdb either on the K: Managed Disk (Test B) or on the local ephemeral SSD/NVMe (Test C).
  Only the LOCATION changes: file count, file size and fixed-MB autogrowth stay identical between both tests.

.PARAMETER Location
  K     = Test B  -> <TempDbDrive>\<TempDbFolderName>   (Managed Disk, automation removed, SQL services Automatic)
  Local = Test C  -> <ephemeral drive>\<TempDbFolderName> (startup automation installed, SQL services Manual)

.PARAMETER PeakTempdbGB
  Measured tempdb peak (GB) of the Test B EPR run. For Location=Local the local disk must hold
  PeakTempdbGB x CapacityFactor, otherwise the move is refused (document: "do not force the move").
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('K', 'Local')][string]$Location,
    [double]$PeakTempdbGB = 0,
    [double]$CapacityFactor = 1.25,
    [string]$StatusName = ''
)

. "$PSScriptRoot\Common.ps1"

function Set-Progress {
    param([string]$State, [string]$Step, [string]$Message)
    if ($StatusName) { Set-BenchStatus -Name $StatusName -State $State -Step $Step -Message $Message }
}

try {
    Set-Progress Running 'layout' "Moving tempdb to $Location"
    $cfg = Get-BenchConfig
    $root = Get-TempdbRoot -Location $Location -Config $cfg
    $drive = Split-Path -Path $root -Qualifier
    $fileCount = [int]$cfg.TempDbFileCount
    $fileMB = [int]$cfg.TempDbFileSizeMB
    $logMB = [int]$cfg.TempDbLogSizeMB
    $growMB = [int]$cfg.TempDbGrowthMB
    Write-BenchLog "Target tempdb location: $Location -> $root ($fileCount x ${fileMB}MB data + ${logMB}MB log, growth ${growMB}MB)"

    if (-not (Test-Path -LiteralPath "$drive\")) { throw "Drive $drive does not exist." }

    # ---- capacity rule
    $vol = Get-Volume -DriveLetter $drive.TrimEnd(':')
    $currentFiles = @(Get-TempdbFiles)
    $rootNorm = ($root.TrimEnd('\') + '\').ToLowerInvariant()
    $alreadyHereGB = (($currentFiles | Where-Object { $_.physical_name.ToLowerInvariant().StartsWith($rootNorm) } | Measure-Object -Property SizeMB -Sum).Sum) / 1024
    $requiredGB = ($fileCount * $fileMB + $logMB) / 1024
    $freeGB = $vol.SizeRemaining / 1GB + $alreadyHereGB
    $sizeGB = $vol.Size / 1GB
    $needGB = [math]::Max($requiredGB, $PeakTempdbGB * $CapacityFactor)
    Write-BenchLog ('Capacity: disk {0:N0} GB total, {1:N0} GB usable for tempdb, layout needs {2:N0} GB, peak x {3} = {4:N0} GB' -f $sizeGB, $freeGB, $requiredGB, $CapacityFactor, ($PeakTempdbGB * $CapacityFactor))
    if ($freeGB -lt $requiredGB) { throw ('CAPACITY: {0} offers {1:N0} GB, the tempdb layout needs {2:N0} GB.' -f $drive, $freeGB, $requiredGB) }
    if ($Location -eq 'Local' -and $PeakTempdbGB -gt 0 -and $sizeGB -lt $needGB) {
        throw ('CAPACITY: local disk {0} is {1:N0} GB but measured tempdb peak {2:N1} GB x {3} = {4:N0} GB. Do not move tempdb here; consider Premium SSD v2 / Ultra Disk or another VM SKU.' -f $drive, $sizeGB, $PeakTempdbGB, $CapacityFactor, $needGB)
    }

    # ---- automation: Test C needs it, Test B must be free of it
    if ($Location -eq 'Local') { & "$PSScriptRoot\Install-TempdbStartupTask.ps1" } else { & "$PSScriptRoot\Install-TempdbStartupTask.ps1" -Remove }

    # ---- directory + ACL + write test
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    Grant-SqlServiceAcl -Path $root
    $probe = Join-Path $root '.write-test'
    Set-Content -LiteralPath $probe -Value 'ok'; Remove-Item -LiteralPath $probe -Force

    # ---- build ALTER DATABASE statements
    $data = @($currentFiles | Where-Object { $_.type_desc -eq 'ROWS' } | Sort-Object file_id)
    $log = @($currentFiles | Where-Object { $_.type_desc -eq 'LOG' })[0]
    if ($data.Count -gt $fileCount) { throw "tempdb has $($data.Count) data files but the benchmark layout is $fileCount. Remove the extra files first." }

    $stmts = New-Object System.Collections.Generic.List[string]
    function Add-Modify {
        param($File, [int]$DesiredMB)
        $leaf = Split-Path -Leaf $File.physical_name
        $s = "ALTER DATABASE tempdb MODIFY FILE (NAME = N'{0}', FILENAME = N'{1}\{2}'" -f $File.name, $root, $leaf
        if ($DesiredMB -gt [math]::Round($File.InitialSizeMB, 0)) { $s += ", SIZE = ${DesiredMB}MB" }
        $s += ", FILEGROWTH = ${growMB}MB)"
        $stmts.Add($s)
    }
    foreach ($f in $data) { Add-Modify -File $f -DesiredMB $fileMB }
    for ($i = $data.Count + 1; $i -le $fileCount; $i++) {
        $stmts.Add(("ALTER DATABASE tempdb ADD FILE (NAME = N'temp{0}', FILENAME = N'{1}\temp{0}.ndf', SIZE = {2}MB, FILEGROWTH = {3}MB)" -f $i, $root, $fileMB, $growMB))
    }
    Add-Modify -File $log -DesiredMB $logMB

    $oldPaths = @($currentFiles | ForEach-Object { $_.physical_name })
    foreach ($s in $stmts) { Write-BenchLog "SQL> $s"; Invoke-Sql -Query $s -NonQuery -TimeoutSec 0 }

    # ---- restart so tempdb is recreated at the new location
    Set-Progress Running 'restart' 'Restarting SQL Server so tempdb is recreated at the new location'
    Restart-SqlServerStack

    $check = Test-TempdbLayout -Root $root -Config $cfg
    if (-not $check.Ok) { throw ('tempdb layout verification failed: ' + ($check.Problems -join '; ')) }

    # ---- remove the files left behind at the old location
    foreach ($p in $oldPaths) {
        if (-not $p.ToLowerInvariant().StartsWith($rootNorm) -and (Test-Path -LiteralPath $p)) {
            Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
            Write-BenchLog "Removed old tempdb file $p"
        }
    }

    $summary = [ordered]@{ location = $Location; root = $root; dataFiles = $check.DataFiles; logFiles = $check.LogFiles; fileSizeMB = $fileMB; logSizeMB = $logMB; growthMB = $growMB; capacityGB = [math]::Round($sizeGB, 1) }
    Write-Output ('TEMPDB_LAYOUT=' + ($summary | ConvertTo-Json -Compress))
    Write-Output 'BENCH_RESULT=OK'
    Set-Progress Completed 'done' "tempdb is on $root"
}
catch {
    Write-BenchLog "Set-TempdbLayout failed: $($_.Exception.Message)" 'ERROR'
    Set-Progress Failed 'error' $_.Exception.Message
    Write-Output 'BENCH_RESULT=FAIL'
    Write-Output ('BENCH_ERROR=' + $_.Exception.Message)
    exit 1
}
