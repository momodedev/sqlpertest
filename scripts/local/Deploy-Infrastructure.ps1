<#
.SYNOPSIS
  Deploys the Azure infrastructure with Terraform: VNet / NSG / public IP / NIC, the SQL Server VM
  (SQL Server 2019 Developer on Windows Server 2022) and the four Premium SSD data disks (data, log, tempdb, backup).
  Terraform state stays local in infra\terraform.

.PARAMETER AutoApprove  Apply without the interactive confirmation.
.PARAMETER PlanOnly     Only show the plan.
.PARAMETER VmSize       Override the VM size from terraform.tfvars (the ephemeral disk size depends on it).
#>
[CmdletBinding()]
param([switch]$AutoApprove, [switch]$PlanOnly, [string]$VmSize)

. "$PSScriptRoot\Common.ps1"

foreach ($tool in 'az', 'terraform') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "'$tool' was not found in PATH." }
}
$acct = & az account show -o json 2>$null | ConvertFrom-Json
if (-not $acct) { throw "Not logged in. Run 'az login' first." }
Write-Step "Azure account: $($acct.user.name) | subscription: $($acct.name) ($($acct.id))"

$tfvars = Join-Path $script:TfDir 'terraform.tfvars'
if (-not (Test-Path -LiteralPath $tfvars)) {
    Copy-Item -LiteralPath (Join-Path $script:TfDir 'terraform.tfvars.example') -Destination $tfvars
    throw "Created $tfvars from the example. Review it (subscription_id, required_tags, resource group) and run this script again."
}

$extra = @()
if ($VmSize) { $extra += "-var=vm_size=$VmSize" }

Push-Location $script:TfDir
try {
    Write-Step 'terraform init'
    & terraform init -input=false -upgrade=false
    if ($LASTEXITCODE -ne 0) { throw 'terraform init failed.' }
    & terraform validate
    if ($LASTEXITCODE -ne 0) { throw 'terraform validate failed.' }

    Write-Step 'terraform plan'
    & terraform plan -input=false -out=tfplan @extra
    if ($LASTEXITCODE -ne 0) { throw 'terraform plan failed.' }
    if ($PlanOnly) { return }

    if (-not $AutoApprove) {
        $a = Read-Host 'Apply this plan? (yes/no)'
        if ($a -ne 'yes') { Write-Step 'Cancelled.'; return }
    }
    Write-Step 'terraform apply (the VM and the SQL IaaS extension take about 10-15 minutes)'
    & terraform apply -input=false tfplan
    if ($LASTEXITCODE -ne 0) { throw 'terraform apply failed.' }
    Remove-Item -LiteralPath 'tfplan' -ErrorAction SilentlyContinue
}
finally { Pop-Location }

$d = Get-Deployment -Refresh
Write-Step ("Deployed: VM {0} ({1}) in {2}, {3}" -f $d.VmName, $d.VmSize, $d.ResourceGroup, $d.Location)
Write-Step 'Next: scripts\local\Initialize-Environment.ps1'
