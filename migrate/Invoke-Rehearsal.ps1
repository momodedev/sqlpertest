[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$Subscription,
    [Parameter(Mandatory)][ValidatePattern('^[\w.-]+$')][string]$ResourceGroup,
    [Parameter(Mandatory)][securestring]$AdminPassword
)
. "$PSScriptRoot\Azure.ps1"
$headers = Get-ArmHeaders $Subscription
$base = "/subscriptions/$Subscription/resourceGroups/$ResourceGroup/providers/Microsoft.Compute/virtualMachines"
$run = [guid]::NewGuid().ToString('N').Substring(0,12)
$transfer = New-LabSecret
$app = New-LabSecret
$buffer = [IO.MemoryStream]::new()
$zip = [IO.Compression.GZipStream]::new($buffer, [IO.Compression.CompressionMode]::Compress, $true)
try {
    $bytes = [IO.File]::ReadAllBytes("$PSScriptRoot\Run-Guest.ps1")
    $zip.Write($bytes, 0, $bytes.Length)
} finally { $zip.Dispose() }
$payload = [Convert]::ToBase64String($buffer.ToArray())
$buffer.Dispose()
$guest = @'
param($Phase,$Side,$Run,$TransferSecret,$SqlSecret)
$ErrorActionPreference = 'Stop'
$gz = [IO.Compression.GZipStream]::new([IO.MemoryStream]::new([Convert]::FromBase64String('__PAYLOAD__')), [IO.Compression.CompressionMode]::Decompress)
$reader = [IO.StreamReader]::new($gz)
try { $script = [scriptblock]::Create($reader.ReadToEnd()) } finally { $reader.Dispose() }
& $script -Phase $Phase -Side $Side -Run $Run -TransferSecret $TransferSecret -SqlSecret $SqlSecret
'@.Replace('__PAYLOAD__', $payload)
$report = [ordered]@{ Run = $run; Status = 'Running'; Steps = @(); StartedUtc = [datetime]::UtcNow.ToString('o') }
$reportPath = Join-Path $PSScriptRoot "result-$run.json"
$shareAttempted = $false

function Invoke-Phase([string]$Side, [string]$Phase) {
    $vm = $vms[$Side]
    $path = "$base/sqlmig-$Side/runCommands/$run-$Phase"
    $api = 'api-version=2025-04-01'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $protected = @()
    if ($Phase -in 'Init','CopyFull','CopyLog','CopyFinal') {
        $protected += @{ name = 'TransferSecret'; value = $transfer }
    }
    if ($Phase -in 'Init','Read','Write') { $protected += @{ name = 'SqlSecret'; value = $app } }
    $scriptText = $guest
    if ($Phase -in 'GrantSql','RevokeSql') {
        $protected += @{ name = 'WindowsPassword'; value = [pscredential]::new('sqlmigadmin',$AdminPassword).GetNetworkCredential().Password }
        $scriptText = Get-Content -LiteralPath "$PSScriptRoot\Set-LabSqlAccess.ps1" -Raw
    }
    $request = @{ location = $vm.location; properties = @{
        source = @{ script = $scriptText }
        timeoutInSeconds = 600
        asyncExecution = $true
        parameters = @(
            @{ name = 'Side'; value = $Side }
            @{ name = 'Phase'; value = $Phase }
            @{ name = 'Run'; value = $run }
        )
        protectedParameters = $protected
    } }
    Write-Host "$Side / $Phase"
    try { [void](Invoke-Arm Put "$path`?$api" $request) } finally { $request.properties.protectedParameters = @() }
    while ($clock.Elapsed.TotalSeconds -lt 720) {
        $current = Invoke-Arm Get "$path`?$api&`$expand=instanceView"
        $view = $current.properties.instanceView
        if ($view.executionState -eq 'Succeeded' -and $view.exitCode -eq 0) {
            $marker = [regex]::Match($view.output, '(?m)^SQLMIG=(.+)\s*$')
            if (!$marker.Success) { throw "$Side/$Phase exited without a result marker." }
            $proof = $marker.Groups[1].Value | ConvertFrom-Json
            $report.Steps += [ordered]@{ Side = $Side; Phase = $Phase; Seconds = [math]::Round($clock.Elapsed.TotalSeconds,1); Evidence = $proof }
            $report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $reportPath -Encoding UTF8
            return $proof
        }
        if ($view.executionState -in 'Failed','Canceled','TimedOut','Succeeded' -or $current.properties.provisioningState -in 'Failed','Canceled') {
            throw "$Side/$Phase failed (exit $($view.exitCode)): $($view.error) $($view.executionMessage)"
        }
        Start-Sleep 5
    }
    throw "$Side/$Phase timed out; inspect the managed Run Command before retrying."
}

function Assert-Probe($Evidence, [int]$ExpectedRowCount, [bool]$TargetWrite) {
    if ($Evidence.Databases.Count -ne 2) { throw 'Expected two database probes.' }
    foreach ($db in $Evidence.Databases) {
        if ($db.Signature -notmatch "^${ExpectedRowCount}:[A-Fa-f0-9]{64}:1:1:$([int]$TargetWrite)$") {
            throw "Data validation failed for $($db.Database): $($db.Signature)"
        }
    }
}

$vms = @{}
$accessAttempted = @()
$failure = $null
try {
    foreach ($side in 'src','dst') {
        $vm = Invoke-Arm Get "$base/sqlmig-${side}?api-version=2025-04-01"
        $expected = @{ src = 'Standard_E32bs_v5'; dst = 'Standard_E32bds_v5' }[$side]
        if ($vm.tags.Purpose -ne 'SQL Server migration rehearsal' -or $vm.tags.Environment -ne 'Lab' -or
            $vm.properties.hardwareProfile.vmSize -ne $expected -or $vm.properties.provisioningState -ne 'Succeeded') {
            throw "VM sqlmig-$side is not the expected provisioned lab VM ($expected)."
        }
        $vms[$side] = $vm
    }
    foreach ($side in 'src','dst') {
        $accessAttempted += $side
        [void](Invoke-Phase $side GrantSql)
    }
    $shareAttempted = $true
    $src = Invoke-Phase src Init
    $dst = Invoke-Phase dst Init
    if ($src.Build -ne $dst.Build -or $src.Collation -ne $dst.Collation -or $src.Edition -ne $dst.Edition) { throw 'SQL build, edition or collation mismatch.' }
    [void](Invoke-Phase src Seed)
    [void](Invoke-Phase dst CopyFull)
    [void](Invoke-Phase src Stage)
    [void](Invoke-Phase dst CopyLog)
    # This harness is the only writer; after the final marker, it sends no writes to the source.
    $cutover = [Diagnostics.Stopwatch]::StartNew()
    [void](Invoke-Phase src Finalize)
    [void](Invoke-Phase dst CopyFinal)
    [void](Invoke-Phase dst Recover)
    $target = Invoke-Phase dst Read
    $cutover.Stop()
    $report.CutoverElapsedSeconds = [math]::Round($cutover.Elapsed.TotalSeconds,1)
    Assert-Probe $target 10002 $false
    $rollback = Invoke-Phase src Read
    Assert-Probe $rollback 10002 $false
    if (Compare-Object @($target.Databases | ForEach-Object { "$($_.Database)=$($_.Signature)" }) @($rollback.Databases | ForEach-Object { "$($_.Database)=$($_.Signature)" })) {
        throw 'Pre-write rollback probe and recovered target differ.'
    }
    $report.PreWriteRollback = 'Passed (source chosen by probe; no DNS change)'
    $post = Invoke-Phase dst Write
    Assert-Probe $post 10003 $true
    $sourceAfterWrite = Invoke-Phase src Read
    Assert-Probe $sourceAfterWrite 10002 $false
    $report.PostWriteRollback = 'Requires reconciliation (target-only commit verified)'
    $report.Status = 'Passed'
} catch {
    $failure = $_
    $report.Status = 'Failed'
    $report.Error = $_.Exception.Message
} finally {
    if ($shareAttempted) {
        try { [void](Invoke-Phase src CloseShare) } catch {
            $report.Status = 'Failed'
            $report.ShareCleanupError = $_.Exception.Message
            if (!$failure) { $failure = $_ }
        }
    }
    foreach ($side in $accessAttempted) {
        try { [void](Invoke-Phase $side RevokeSql) } catch {
            $report.Status = 'Failed'
            $report["SqlAccessCleanupError_$side"] = $_.Exception.Message
            if (!$failure) { $failure = $_ }
        }
    }
    $report.EndedUtc = [datetime]::UtcNow.ToString('o')
    $report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $reportPath -Encoding UTF8
    Write-Host "Evidence: $reportPath"
}
if ($failure) { throw $failure }
