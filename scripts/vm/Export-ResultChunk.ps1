<#
.SYNOPSIS
  Hands a result folder to the operator through az vm run-command, independent of any storage-account network policy.
  run-command output is capped at ~4 KB, so the folder is zipped, base64-encoded once (Prepare) and then read in chunks (Read).
  Local counterpart: Receive-VmResults in scripts\local\Common.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Prepare', 'Read')][string]$Mode,
    [Parameter(Mandatory)][string]$RunId,
    [Parameter(Mandatory)][string]$Sub,
    [switch]$IncludeSamples,
    [int]$Offset = 0,
    [int]$Length = 3400
)

. "$PSScriptRoot\Common.ps1"

try {
    $src = Join-Path $script:ResultsDir ("{0}\{1}" -f $RunId, $Sub)
    $xferDir = Join-Path $script:BenchRoot 'transfer'
    New-Item -ItemType Directory -Path $xferDir -Force | Out-Null
    $b64File = Join-Path $xferDir ("{0}-{1}.b64" -f $RunId, $Sub)

    if ($Mode -eq 'Prepare') {
        if (-not (Test-Path -LiteralPath $src)) { throw "No results at $src" }
        $stage = Join-Path $xferDir ('stage-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $stage -Force | Out-Null
        try {
            foreach ($f in Get-ChildItem -LiteralPath $src -File) {
                if ($f.Name -eq 'sampler.stop') { continue }
                if ($f.Name -eq 'samples.jsonl' -and -not $IncludeSamples) { continue }
                Copy-Item -LiteralPath $f.FullName -Destination $stage
            }
            $zip = Join-Path $xferDir ([guid]::NewGuid().ToString('N') + '.zip')
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            [IO.Compression.ZipFile]::CreateFromDirectory($stage, $zip, [IO.Compression.CompressionLevel]::Optimal, $false)
            $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($zip))
            Remove-Item -LiteralPath $zip -Force
        }
        finally { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
        [IO.File]::WriteAllText($b64File, $b64, [Text.Encoding]::ASCII)
        $sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes($b64))).Replace('-', '')
        Write-Output ('XFER_META=' + (@{ length = $b64.Length; sha256 = $sha } | ConvertTo-Json -Compress))
        Write-Output 'BENCH_RESULT=OK'
    }
    else {
        if (-not (Test-Path -LiteralPath $b64File)) { throw "Nothing prepared for $RunId/$Sub (run Prepare first)." }
        $text = [IO.File]::ReadAllText($b64File)
        $n = [math]::Max(0, [math]::Min($Length, $text.Length - $Offset))
        Write-Output ('CHUNK=' + $text.Substring($Offset, $n))
        Write-Output 'BENCH_RESULT=OK'
    }
}
catch {
    Write-Output 'BENCH_RESULT=FAIL'
    Write-Output ('BENCH_ERROR=' + $_.Exception.Message)
    exit 1
}
