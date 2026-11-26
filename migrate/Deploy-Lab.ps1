[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$Subscription,
    [Parameter(Mandatory)][ValidatePattern('^[\w.-]+$')][string]$ResourceGroup,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9]+$')][string]$Location,
    [Parameter(Mandatory)][securestring]$AdminPassword,
    [switch]$Apply
)
. "$PSScriptRoot\Azure.ps1"
$headers = Get-ArmHeaders $Subscription
$version = az vm image show --subscription $Subscription --location $Location --urn MicrosoftSQLServer:sql2019-ws2022:sqldev-gen2:latest --query name -o tsv
if ($LASTEXITCODE -ne 0 -or $version -notmatch '^\d+\.\d+\.\d+$') { throw 'Could not resolve a pinned SQL VM image version.' }
$template = az bicep build --file "$PSScriptRoot\infra\lab.bicep" --stdout
if ($LASTEXITCODE -ne 0) { throw 'Bicep build failed.' }
$base = "/subscriptions/$Subscription/resourceGroups/$ResourceGroup/providers/Microsoft.Resources/deployments/sqlmig-lab"
$api = 'api-version=2025-04-01'
$body = @{ properties = @{
    mode = 'Incremental'
    template = ($template | ConvertFrom-Json)
    parameters = @{
        location = @{ value = $Location }
        imageVersion = @{ value = $version }
        adminPassword = @{ value = [pscredential]::new('sqlmigadmin', $AdminPassword).GetNetworkCredential().Password }
    }
} }
try {
    $inventory = az resource list -g $ResourceGroup --subscription $Subscription --only-show-errors -o json
    if ($LASTEXITCODE -ne 0) { throw 'Could not verify the deployment names are unused.' }
    if (@($inventory | ConvertFrom-Json | Where-Object { $_.name -like 'sqlmig-*' }).Count) {
        throw 'A sqlmig-* resource already exists. Refusing to overwrite or redeploy an existing lab; inspect the original deployment first.'
    }
    $check = Invoke-Arm Post "$base/validate?$api" $body
    if ($check.error) { throw ($check.error | ConvertTo-Json -Depth 10) }
    Write-Host "ARM validation passed; image $version."
    if (-not $Apply) { return }
    [void](Invoke-Arm Put "$base`?$api" $body)
} finally {
    $body.properties.parameters.adminPassword.value = $null
}
for ($i = 0; $i -lt 100; $i++) {
    $state = Invoke-Arm Get "$base`?$api"
    if ($state.properties.provisioningState -eq 'Succeeded') { return $state.properties.outputs.vmIds.value }
    if ($state.properties.provisioningState -in 'Failed','Canceled') { throw ($state.properties.error | ConvertTo-Json -Depth 15) }
    Start-Sleep -Seconds 15
}
throw 'Timed out waiting for ARM deployment; inspect sqlmig-lab in Azure before retrying.'
