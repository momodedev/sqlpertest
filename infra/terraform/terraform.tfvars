subscription_id = "95642268-5116-484d-9b88-7dfce8c20ce4"
location        = "southeastasia"
name_prefix     = "sqlperf"

# Existing POC resource group where the deployer is Owner (networking writes are denied in new RGs).
create_resource_group = false
resource_group_name   = "rg-infra-winmig-apac-v-chengzhiz-poc"

vm_size         = "Standard_E8ds_v5"
sql_image_offer = "sql2019-ws2022"
sql_image_sku   = "sqldev-gen2"

required_tags = {
  "Created By" = "v-chengzhiz@microsoft.com"
  "Created On" = "2026-11-24"
  "Customer"   = "Internal"
  "Purpose"    = "SQL Server tempdb benchmark (Test B/C)"
  "Region"     = "southeastasia"
  "tower"      = "Data Platform"
  "email-id"   = "v-chengzhiz@microsoft.com"
  "Offering"   = "SQL Server on Azure VM"
}
