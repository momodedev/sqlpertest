<#
.SYNOPSIS
  Shared helpers for the scripts that run on the operator's machine (Windows PowerShell 5.1 / PowerShell 7).
  Dot-source it:  . "$PSScriptRoot\Common.ps1"
  Everything that touches the VM goes through `az vm run-command invoke`; long jobs run as detached scheduled tasks
  on the VM (scripts\vm\Start-DetachedJob.ps1) and are polled with Wait-VmJob.
#>

$ErrorActionPreference = 'Stop'
$env:PYTHONWARNINGS = 'ignore'   # az extensions print SyntaxWarnings to stderr

$script:RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$script:TfDir = Join-Path $script:RepoRoot 'infra\terraform'
$script:VmScripts = Join-Path $script:RepoRoot 'scripts\vm'
$script:SqlScripts = Join-Path $script:RepoRoot 'scripts\sql'
$script:ResultsRoot = Join-Path $script:RepoRoot 'results'
$script:SettingsFile = Join-Path $script:RepoRoot 'bench.settings.json'
$script:VmBenchDir = 'C:\bench'
$script:Deployment = $null

function Write-Step {
    param([Parameter(Mandatory)][string]$Message)
    Write-Host ('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Message) -ForegroundColor Cyan
}

function Invoke-Az {
    <# Runs az and returns parsed JSON (or $null when there is no output). Throws with az's stderr on failure. #>
    param([Parameter(Mandatory)][string[]]$Arguments)
    # Windows PowerShell 5.1 raises a terminating error for any native stderr line (az warnings) when the preference is 'Stop'
    $ErrorActionPreference = 'Continue'
    $errFile = [IO.Path]::GetTempFileName()
    try {
        $out = & az @Arguments -o json 2>$errFile
        if ($LASTEXITCODE -ne 0) { throw ("az {0} failed: {1}" -f ($Arguments[0..2] -join ' '), (Get-Content -LiteralPath $errFile -Raw)) }
        $text = ($out | Out-String).Trim()
        if (-not $text) { return $null }
        return $text | ConvertFrom-Json
    }
    finally { Remove-Item -LiteralPath $errFile -ErrorAction SilentlyContinue }
}

function Invoke-AzCommand {
    <# Runs an az command whose output is not needed (restart, deallocate, start...). Throws when az fails. #>
    param([Parameter(Mandatory)][string[]]$Arguments)
    $ErrorActionPreference = 'Continue'
    $out = & az @Arguments 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw ("az {0} failed: {1}" -f ($Arguments[0..2] -join ' '), $out) }
}

# ------------------------------------------------------------------ deployment (Terraform outputs)

function Get-Deployment {
    param([switch]$Refresh)
    if ($script:Deployment -and -not $Refresh) { return $script:Deployment }
    Push-Location $script:TfDir
    try {
        $json = terraform output -json 2>$null | Out-String
        if ($LASTEXITCODE -ne 0 -or -not $json.Trim()) { throw 'terraform output failed. Deploy first (scripts\local\Deploy-Infrastructure.ps1).' }
        $o = $json | ConvertFrom-Json
        if (-not $o.vm_name) { throw 'No Terraform outputs found. Deploy first (scripts\local\Deploy-Infrastructure.ps1).' }
        $pw = terraform output -raw admin_password 2>$null
        $script:Deployment = [pscustomobject]@{
            ResourceGroup = $o.resource_group_name.value; Location = $o.location.value; VmName = $o.vm_name.value; VmId = $o.vm_id.value
            VmSize = $o.vm_size.value; PublicIp = $o.public_ip.value; StorageAccount = $o.storage_account_name.value; Container = $o.results_container.value
            AdminUser = $o.admin_username.value; AdminPassword = $pw; DataDisks = $o.data_disks.value
        }
        return $script:Deployment
    }
    finally { Pop-Location }
}

# ------------------------------------------------------------------ run-command

function Invoke-VmScript {
    <#
      Executes PowerShell text on the VM (SYSTEM, Windows PowerShell 5.1) through run-command.
      Returns an object with StdOut / StdErr. Retries while another run-command is still busy.
      Output is limited to ~4 KB by Azure, so scripts print compact marker lines (KEY=json / BENCH_RESULT=OK|FAIL).
    #>
    param([Parameter(Mandatory)][string]$Script, [int]$Retries = 6)
    $ErrorActionPreference = 'Continue'
    $d = Get-Deployment
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('vmcmd-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
    Set-Content -LiteralPath $tmp -Value $Script -Encoding UTF8
    try {
        for ($attempt = 1; ; $attempt++) {
            $errFile = [IO.Path]::GetTempFileName()
            try {
                $out = & az vm run-command invoke -g $d.ResourceGroup -n $d.VmName --command-id RunPowerShellScript --scripts "@$tmp" -o json 2>$errFile
                $err = Get-Content -LiteralPath $errFile -Raw
                if ($LASTEXITCODE -eq 0) {
                    $r = ($out | Out-String) | ConvertFrom-Json
                    $stdout = ($r.value | Where-Object { $_.code -like '*StdOut*' } | ForEach-Object { $_.message }) -join "`n"
                    $stderr = ($r.value | Where-Object { $_.code -like '*StdErr*' } | ForEach-Object { $_.message }) -join "`n"
                    return [pscustomobject]@{ StdOut = $stdout; StdErr = $stderr }
                }
                $transient = $err -match 'Conflict|in progress|RetryableError|ServerBusy|Too ?Many ?Requests|timed? ?out|Connection (aborted|reset)|temporarily'
                if (-not $transient -or $attempt -ge $Retries) { throw "run-command failed: $err" }
                Write-Verbose "run-command transient error (attempt $attempt): $err"
                Start-Sleep -Seconds (15 * $attempt)
            }
            finally { Remove-Item -LiteralPath $errFile -ErrorAction SilentlyContinue }
        }
    }
    finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
}

function Get-Marker {
    <# Returns the text after "NAME=" on the last line that starts with it, or $null. #>
    param([string]$Text, [Parameter(Mandatory)][string]$Name)
    $m = [regex]::Matches($Text, '(?m)^' + [regex]::Escape($Name) + '=(.*)$')
    if ($m.Count -eq 0) { return $null }
    return $m[$m.Count - 1].Groups[1].Value.Trim()
}

function Assert-VmOk {
    param($Result, [string]$What)
    if ((Get-Marker $Result.StdOut 'BENCH_RESULT') -ne 'OK') {
        throw ("{0} failed.`nSTDOUT:`n{1}`nSTDERR:`n{2}" -f $What, $Result.StdOut, $Result.StdErr)
    }
}

function Invoke-VmFile {
    <# Runs one of the pushed scripts (C:\bench\scripts\vm\<Name>) synchronously and returns the result. #>
    param([Parameter(Mandatory)][string]$Name, [string]$Arguments = '')
    $s = "`$ErrorActionPreference = 'Continue'`n& '{0}\scripts\vm\{1}' {2}`nexit 0" -f $script:VmBenchDir, $Name, $Arguments
    Invoke-VmScript -Script $s
}

# ------------------------------------------------------------------ script bundle + config

function Push-Scripts {
    <# Zips scripts\vm and scripts\sql, uploads them inline and extracts them to C:\bench\scripts on the VM. #>
    $stage = Join-Path ([IO.Path]::GetTempPath()) ('benchbundle-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path "$stage\src" -Force | Out-Null
    try {
        Copy-Item -LiteralPath $script:VmScripts -Destination "$stage\src\vm" -Recurse
        Copy-Item -LiteralPath $script:SqlScripts -Destination "$stage\src\sql" -Recurse
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::CreateFromDirectory("$stage\src", "$stage\b.zip")
        $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes("$stage\b.zip"))
    }
    finally { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }

    $s = @"
`$ErrorActionPreference = 'Stop'
New-Item -ItemType Directory -Path 'C:\bench' -Force | Out-Null
`$zip = 'C:\bench\scripts.zip'
[IO.File]::WriteAllBytes(`$zip, [Convert]::FromBase64String('$b64'))
if (Test-Path 'C:\bench\scripts') { Remove-Item 'C:\bench\scripts' -Recurse -Force }
Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::ExtractToDirectory(`$zip, 'C:\bench\scripts')
Get-ChildItem 'C:\bench\scripts' -Recurse -File | ForEach-Object { Unblock-File `$_.FullName }
Write-Output ('FILES=' + (Get-ChildItem 'C:\bench\scripts' -Recurse -File).Count)
Write-Output 'BENCH_RESULT=OK'
"@
    $r = Invoke-VmScript -Script $s
    Assert-VmOk $r 'Pushing scripts'
    Write-Step ("Scripts pushed to the VM ({0} files)" -f (Get-Marker $r.StdOut 'FILES'))
}

function Get-DefaultBenchConfig {
    <# Settings that are IDENTICAL for Test B and Test C. Override any of them in <repo>\bench.settings.json. #>
    $d = Get-Deployment
    $luns = [ordered]@{}
    foreach ($p in $d.DataDisks.PSObject.Properties) { $luns[$p.Name] = [int]$p.Value.lun }
    $cfg = [ordered]@{
        DataDrive = 'F:'; LogDrive = 'G:'; BackupDrive = 'H:'; TempDbDrive = 'K:'; LocalTempDrive = 'D:'
        Luns = $luns
        TempDbFolderName = 'SQLTempDB'; TempDbFileCount = 8; TempDbFileSizeMB = 8192; TempDbLogSizeMB = 8192; TempDbGrowthMB = 1024
        MaxServerMemoryMB = 16384; MaxDop = 8; CostThreshold = 50
        BenchDb = 'EprBench'; BenchLogSizeMB = 8192; FactRows = 8000000; SpillGrantPercent = 1
        EprPasses = 3; EprRowPadBytes = 450   # synthetic job: passes per run / padding bytes per staged row (tempdb footprint)
        AgentJobName = 'EPR_Synthetic_Job'
        WorkloadMode = 'Synthetic'        # Synthetic | Command | AgentJob
        EprCommand = ''                   # Command mode: e.g.  sqlcmd -E -d MyDb -Q "EXEC dbo.MyEprProc"
        ValidationQuery = ''              # query returning the EPR result fingerprint (default: row count + checksum of dbo.EprResult)
        ClearCacheBetweenRuns = $true
        UploadToBlob = $false             # optional Blob archive; needs a reachable storage account (create_results_storage in Terraform)
        StorageAccount = $d.StorageAccount; ResultsContainer = $d.Container
        AlertWebhookUrl = ''
    }
    if (Test-Path -LiteralPath $script:SettingsFile) {
        $over = Get-Content -LiteralPath $script:SettingsFile -Raw | ConvertFrom-Json
        foreach ($p in $over.PSObject.Properties) { $cfg[$p.Name] = $p.Value }
    }
    return $cfg
}

function Set-VmConfig {
    param([Parameter(Mandatory)]$Config)
    $json = ($Config | ConvertTo-Json -Depth 6)
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    $s = "`$ErrorActionPreference='Stop'; New-Item -ItemType Directory -Path 'C:\bench' -Force | Out-Null; [IO.File]::WriteAllText('C:\bench\config.json', [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$b64'))); Write-Output 'BENCH_RESULT=OK'"
    Assert-VmOk (Invoke-VmScript -Script $s) 'Writing config.json'
}

function Get-VmConfig {
    $r = Invoke-VmScript -Script "Get-Content 'C:\bench\config.json' -Raw"
    return $r.StdOut | ConvertFrom-Json
}

# ------------------------------------------------------------------ detached jobs

function Start-VmJob {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$ScriptFile, [string]$ScriptArguments = '')
    $esc = $ScriptArguments.Replace("'", "''")
    $s = "`$ErrorActionPreference='Stop'; & '{0}\scripts\vm\Start-DetachedJob.ps1' -Name '{1}' -ScriptPath '{0}\scripts\vm\{2}' -ScriptArguments '{3}'; Write-Output 'BENCH_RESULT=OK'" -f $script:VmBenchDir, $Name, $ScriptFile, $esc
    Assert-VmOk (Invoke-VmScript -Script $s) "Starting job $Name"
}

function Get-VmJobStatus {
    param([Parameter(Mandatory)][string]$Name, [int]$Attempts = 5)
    # run-command can answer with another caller's output when two invocations overlap, so retry until the marker shows up
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            $r = Invoke-VmFile -Name 'Get-BenchStatus.ps1' -Arguments "-Name '$Name'"
            $j = Get-Marker $r.StdOut 'BENCH_STATUS'
            if ($j) { return $j | ConvertFrom-Json }
            Write-Verbose "No BENCH_STATUS for $Name (attempt $i): $($r.StdOut) $($r.StdErr)"
        }
        catch { Write-Verbose "Status poll failed (attempt $i): $($_.Exception.Message)" }
        Start-Sleep -Seconds (10 * $i)
    }
    throw "Could not read the status of job $Name after $Attempts attempts."
}

function Wait-VmJob {
    param([Parameter(Mandatory)][string]$Name, [int]$TimeoutMin = 240, [int]$PollSec = 30)
    $deadline = (Get-Date).AddMinutes($TimeoutMin)
    $last = ''
    while ((Get-Date) -lt $deadline) {
        $st = Get-VmJobStatus -Name $Name
        $line = '{0} / {1}: {2}' -f $st.state, $st.step, $st.message
        if ($line -ne $last) { Write-Step "[$Name] $line"; $last = $line }
        if ($st.state -eq 'Completed') { return $st }
        if ($st.state -eq 'Failed') { throw "VM job '$Name' failed at step '$($st.step)': $($st.message)" }
        Start-Sleep -Seconds $PollSec
    }
    throw "VM job '$Name' did not finish within $TimeoutMin minutes."
}

function Get-RunId {
    param([string]$Path = (Join-Path $script:ResultsRoot 'current-run.txt'))
    if (Test-Path -LiteralPath $Path) { return (Get-Content -LiteralPath $Path -Raw).Trim() }
    return $null
}

function Set-RunId {
    param([Parameter(Mandatory)][string]$RunId)
    if (-not (Test-Path -LiteralPath $script:ResultsRoot)) { New-Item -ItemType Directory -Path $script:ResultsRoot -Force | Out-Null }
    Set-Content -LiteralPath (Join-Path $script:ResultsRoot 'current-run.txt') -Value $RunId -Encoding ASCII
}

function Receive-VmResults {
    <#
      Pulls C:\bench\results\<RunId>\<Sub> from the VM through run-command (zip -> base64 -> ~3.4 KB chunks, SHA-256 verified)
      into results\<RunId>\<Sub>. samples.jsonl (raw 5-second samples, ~1 MB) is skipped unless -IncludeSamples is given.
    #>
    param([Parameter(Mandatory)][string]$RunId, [Parameter(Mandatory)][string]$Sub, [switch]$IncludeSamples)
    $inc = if ($IncludeSamples) { ' -IncludeSamples' } else { '' }
    $r = Invoke-VmFile -Name 'Export-ResultChunk.ps1' -Arguments ("-Mode Prepare -RunId '{0}' -Sub '{1}'{2}" -f $RunId, $Sub, $inc)
    Assert-VmOk $r "Preparing results $RunId/$Sub"
    $meta = (Get-Marker $r.StdOut 'XFER_META') | ConvertFrom-Json

    $chunk = 3400
    $sb = New-Object Text.StringBuilder
    for ($off = 0; $off -lt $meta.length; $off += $chunk) {
        $want = [math]::Min($chunk, $meta.length - $off)
        $piece = $null
        for ($try = 1; $try -le 4 -and $null -eq $piece; $try++) {
            $c = Get-Marker (Invoke-VmFile -Name 'Export-ResultChunk.ps1' -Arguments ("-Mode Read -RunId '{0}' -Sub '{1}' -Offset {2} -Length {3}" -f $RunId, $Sub, $off, $chunk)).StdOut 'CHUNK'
            if ($c -and $c.Length -eq $want) { $piece = $c } else { Start-Sleep -Seconds (5 * $try) }
        }
        if ($null -eq $piece) { throw "Could not read chunk at offset $off of the results transfer." }
        [void]$sb.Append($piece)
    }
    $b64 = $sb.ToString()
    $sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($b64))).Replace('-', '')
    if ($sha -ne $meta.sha256) { throw 'Results transfer is corrupted (SHA-256 mismatch).' }

    $dest = Join-Path $script:ResultsRoot ("{0}\{1}" -f $RunId, $Sub)
    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    $zip = Join-Path ([IO.Path]::GetTempPath()) ('results-' + [guid]::NewGuid().ToString('N') + '.zip')
    try {
        [IO.File]::WriteAllBytes($zip, [Convert]::FromBase64String($b64))
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $dest)
    }
    finally { Remove-Item -LiteralPath $zip -ErrorAction SilentlyContinue }
    return $dest
}
