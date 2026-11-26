data "azurerm_client_config" "current" {}

locals {
  resource_group_name = coalesce(var.resource_group_name, "rg-${var.name_prefix}-${var.location}")
  rg_name             = var.create_resource_group ? azurerm_resource_group.rg[0].name : data.azurerm_resource_group.existing[0].name
  vm_name             = "${var.name_prefix}-vm"
  computer_name       = substr(replace("${var.name_prefix}vm", "-", ""), 0, 15)
  admin_password      = var.admin_password != null ? var.admin_password : random_password.admin.result
  storage_account     = "${replace(var.name_prefix, "-", "")}${random_string.suffix.result}"
  tags                = merge(var.tags, var.required_tags, { deployedBy = "terraform" })
}

resource "random_string" "suffix" {
  length  = 6
  upper   = false
  special = false
}

resource "random_password" "admin" {
  length           = 24
  special          = true
  override_special = "!#%*()-_=+"
  min_upper        = 2
  min_lower        = 2
  min_numeric      = 2
  min_special      = 2
}

# Either create a dedicated resource group or deploy into one that already exists
# (the existing group is never modified or destroyed by this configuration).
resource "azurerm_resource_group" "rg" {
  count    = var.create_resource_group ? 1 : 0
  name     = local.resource_group_name
  location = var.location
  tags     = local.tags
}

data "azurerm_resource_group" "existing" {
  count = var.create_resource_group ? 0 : 1
  name  = local.resource_group_name
}

# ---------------------------------------------------------------- network

resource "azurerm_virtual_network" "vnet" {
  name                = "vnet-${var.name_prefix}"
  location            = var.location
  resource_group_name = local.rg_name
  address_space       = ["10.60.0.0/16"]
  tags                = local.tags
}

resource "azurerm_subnet" "sql" {
  name                 = "snet-sql"
  resource_group_name  = local.rg_name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.60.1.0/24"]
}

resource "azurerm_network_security_group" "nsg" {
  name                = "nsg-${var.name_prefix}"
  location            = var.location
  resource_group_name = local.rg_name
  tags                = local.tags
}

# Inbound is closed by default; RDP is opened only for the CIDRs the caller lists.
resource "azurerm_network_security_rule" "rdp" {
  count                       = length(var.allowed_rdp_cidrs) > 0 ? 1 : 0
  name                        = "allow-rdp"
  priority                    = 200
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "3389"
  source_address_prefixes     = var.allowed_rdp_cidrs
  destination_address_prefix  = "*"
  resource_group_name         = local.rg_name
  network_security_group_name = azurerm_network_security_group.nsg.name
}

resource "azurerm_subnet_network_security_group_association" "sql" {
  subnet_id                 = azurerm_subnet.sql.id
  network_security_group_id = azurerm_network_security_group.nsg.id
}

# Public IP is only used for outbound access (Azure Monitor / Blob upload through the VM identity).
resource "azurerm_public_ip" "vm" {
  name                = "pip-${local.vm_name}"
  location            = var.location
  resource_group_name = local.rg_name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.tags

  # Azure stamps ip_tags (FirstPartyUsage) on the address after creation; removing it would force a replacement.
  lifecycle {
    ignore_changes = [ip_tags, zones]
  }
}

resource "azurerm_network_interface" "vm" {
  name                           = "nic-${local.vm_name}"
  location                       = var.location
  resource_group_name            = local.rg_name
  accelerated_networking_enabled = true
  tags                           = local.tags

  ip_configuration {
    name                          = "ipconfig1"
    subnet_id                     = azurerm_subnet.sql.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.vm.id
  }
}

# ------------------------------------------------------------------- VM

resource "azurerm_windows_virtual_machine" "sql" {
  name                  = local.vm_name
  computer_name         = local.computer_name
  location              = var.location
  resource_group_name   = local.rg_name
  size                  = var.vm_size
  admin_username        = var.admin_username
  admin_password        = local.admin_password
  network_interface_ids = [azurerm_network_interface.vm.id]
  tags                  = local.tags

  # Patching must not reboot the VM in the middle of a measured run.
  patch_mode                = "Manual"
  automatic_updates_enabled = false
  timezone                  = "UTC"

  os_disk {
    name                 = "osdisk-${local.vm_name}"
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
    disk_size_gb         = var.os_disk_size_gb
  }

  source_image_reference {
    publisher = "MicrosoftSQLServer"
    offer     = var.sql_image_offer
    sku       = var.sql_image_sku
    version   = "latest"
  }

  identity {
    type = "SystemAssigned"
  }

  boot_diagnostics {}
}

resource "azurerm_managed_disk" "data" {
  for_each             = var.data_disks
  name                 = "disk-${local.vm_name}-${each.key}"
  location             = var.location
  resource_group_name  = local.rg_name
  storage_account_type = each.value.sku
  create_option        = "Empty"
  disk_size_gb         = each.value.size_gb
  tags                 = merge(local.tags, { diskRole = each.key })
}

resource "azurerm_virtual_machine_data_disk_attachment" "data" {
  for_each           = var.data_disks
  managed_disk_id    = azurerm_managed_disk.data[each.key].id
  virtual_machine_id = azurerm_windows_virtual_machine.sql.id
  lun                = each.value.lun
  caching            = each.value.caching
}

# Registers the VM with the SQL IaaS Agent extension and creates a SQL login (sysadmin) used for bootstrap only.
resource "azurerm_mssql_virtual_machine" "sql" {
  virtual_machine_id               = azurerm_windows_virtual_machine.sql.id
  sql_license_type                 = var.sql_license_type
  sql_connectivity_type            = "PRIVATE"
  sql_connectivity_port            = 1433
  sql_connectivity_update_username = var.admin_username
  sql_connectivity_update_password = local.admin_password
  tags                             = local.tags

  depends_on = [azurerm_virtual_machine_data_disk_attachment.data]
}

resource "azurerm_dev_test_global_vm_shutdown_schedule" "vm" {
  count                 = var.enable_auto_shutdown ? 1 : 0
  virtual_machine_id    = azurerm_windows_virtual_machine.sql.id
  location              = var.location
  enabled               = true
  daily_recurrence_time = var.auto_shutdown_time
  timezone              = "UTC"

  notification_settings {
    enabled = false
  }
}

# ------------------------------------------- optional result archive (Blob, AAD auth)

# Off by default: organisation policy sets publicNetworkAccess=Disabled on new storage accounts, so neither the VM nor the
# operator can reach it without a private endpoint. Results are normally pulled through `az vm run-command`
# (scripts\local\Common.ps1 -> Receive-VmResults). Shared-key access is denied by policy, so only Azure AD is used.
resource "azurerm_storage_account" "results" {
  count                           = var.create_results_storage ? 1 : 0
  name                            = local.storage_account
  location                        = var.location
  resource_group_name             = local.rg_name
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  tags                            = local.tags
}

resource "azurerm_storage_container" "results" {
  count                 = var.create_results_storage ? 1 : 0
  name                  = "results"
  storage_account_id    = azurerm_storage_account.results[0].id
  container_access_type = "private"
}

resource "azurerm_role_assignment" "vm_blob" {
  count                = var.create_results_storage ? 1 : 0
  scope                = azurerm_storage_account.results[0].id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_windows_virtual_machine.sql.identity[0].principal_id
}

resource "azurerm_role_assignment" "operator_blob" {
  count                = var.create_results_storage ? 1 : 0
  scope                = azurerm_storage_account.results[0].id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
}
