$ErrorActionPreference = 'Stop'

function New-LabSecret {
    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    'aZ7!' + [Convert]::ToBase64String($bytes)
}

function Get-ArmHeaders([string]$Subscription) {
    $token = az account get-access-token --subscription $Subscription --resource https://management.azure.com/ --query accessToken -o tsv
    if ($LASTEXITCODE -ne 0 -or -not $token) { throw 'Azure token request failed.' }
    @{ Authorization = "Bearer $token" }
}

function Invoke-Arm($Method, $Path, $Body) {
    $args = @{
        Method = $Method; Uri = "https://management.azure.com$Path"; Headers = $headers
        TimeoutSec = 180; ErrorAction = 'Stop'
    }
    if ($null -ne $Body) {
        $args.ContentType = 'application/json'
        $args.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 100 -Compress))
    }
    try { Invoke-RestMethod @args } catch {
        throw "ARM $Method $Path failed: $($_.ErrorDetails.Message) $($_.Exception.Message)"
    }
}
