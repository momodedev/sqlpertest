output "resource_group_name" {
  value = local.rg_name
}

output "location" {
  value = var.location
}

output "vm_name" {
  value = azurerm_windows_virtual_machine.sql.name
}

output "vm_id" {
  value = azurerm_windows_virtual_machine.sql.id
}

output "vm_size" {
  value = azurerm_windows_virtual_machine.sql.size
}

output "public_ip" {
  value = azurerm_public_ip.vm.ip_address
}

output "storage_account_name" {
  value = try(azurerm_storage_account.results[0].name, null)
}

output "results_container" {
  value = try(azurerm_storage_container.results[0].name, null)
}

output "admin_username" {
  value = var.admin_username
}

output "admin_password" {
  value     = local.admin_password
  sensitive = true
}

# role -> LUN / SKU / caching. Consumed by scripts/local/Initialize-Environment.ps1.
output "data_disks" {
  value = {
    for k, v in var.data_disks : k => {
      lun     = v.lun
      size_gb = v.size_gb
      sku     = v.sku
      caching = v.caching
      name    = azurerm_managed_disk.data[k].name
    }
  }
}
