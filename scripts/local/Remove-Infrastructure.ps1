<#
.SYNOPSIS
  Deletes everything Terraform created (VM, disks, network). The resource group itself is only deleted when
  Terraform created it (create_resource_group = true); an existing resource group is left untouched.
  Local results (results\) are kept.
#>
[CmdletBinding()]
param([switch]$AutoApprove)

. "$PSScriptRoot\Common.ps1"

Push-Location $script:TfDir
try {
    Write-Step 'terraform destroy'
    if ($AutoApprove) { & terraform destroy -input=false -auto-approve } else { & terraform destroy -input=false }
    if ($LASTEXITCODE -ne 0) { throw 'terraform destroy failed.' }
}
finally { Pop-Location }
Write-Step 'All Terraform-managed resources were deleted.'
