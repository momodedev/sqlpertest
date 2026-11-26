variable "subscription_id" {
  description = "Azure subscription ID that hosts the benchmark environment."
  type        = string
}

variable "location" {
  description = "Azure region."
  type        = string
  default     = "southeastasia"
}

variable "name_prefix" {
  description = "Prefix used for every resource name (lower case letters/digits/dash, 3-12 chars)."
  type        = string
  default     = "sqlperf"

  validation {
    condition     = can(regex("^[a-z0-9-]{3,12}$", var.name_prefix))
    error_message = "name_prefix must be 3-12 characters of lower case letters, digits or dash."
  }
}

variable "resource_group_name" {
  description = "Resource group name. Defaults to rg-<name_prefix>-<location>."
  type        = string
  default     = null
}

variable "create_resource_group" {
  description = "true: create the resource group. false: deploy into the existing group named by resource_group_name (needs Owner/Contributor there)."
  type        = bool
  default     = true
}

variable "create_results_storage" {
  description = "Create an optional Blob archive for the results (needs a network path to the account; many policies disable public access). Results are normally pulled through az vm run-command."
  type        = bool
  default     = false
}

variable "vm_size" {
  description = "VM size. MUST expose a local ephemeral disk/NVMe (e.g. *ds_v5 / *ds_v4 / Lsv3) because Test C places tempdb on it."
  type        = string
  default     = "Standard_E8ds_v5"
}

variable "sql_image_offer" {
  description = "MicrosoftSQLServer marketplace offer (SQL version + Windows version)."
  type        = string
  default     = "sql2019-ws2022"
}

variable "sql_image_sku" {
  description = "MicrosoftSQLServer marketplace SKU: sqldev-gen2 (Developer, no SQL license cost, non-production only), standard-gen2 or enterprise-gen2."
  type        = string
  default     = "sqldev-gen2"
}

variable "sql_license_type" {
  description = "SQL license type for the SQL IaaS extension registration (PAYG, AHUB or DR)."
  type        = string
  default     = "PAYG"
}

variable "admin_username" {
  description = "Local administrator / SQL sysadmin login name."
  type        = string
  default     = "sqlbenchadmin"
}

variable "admin_password" {
  description = "Administrator password. When null a random 24 character password is generated (see the sensitive output)."
  type        = string
  default     = null
  sensitive   = true
}

variable "allowed_rdp_cidrs" {
  description = "Source CIDRs allowed to RDP to the VM. Empty list = no inbound access (all automation uses az vm run-command)."
  type        = list(string)
  default     = []
}

variable "os_disk_size_gb" {
  description = "OS disk size (Premium SSD)."
  type        = number
  default     = 256
}

# Managed data disks. The LUN numbers are consumed by scripts/vm/Initialize-Disks.ps1.
# 'tempdb' is the K: Managed Disk that Test B keeps tempdb on and that Test C stops using.
variable "data_disks" {
  description = "Managed data disks attached to the VM, keyed by role (data, log, tempdb, backup)."
  type = map(object({
    lun     = number
    size_gb = number
    sku     = string
    caching = string
  }))
  default = {
    data   = { lun = 0, size_gb = 1024, sku = "Premium_LRS", caching = "ReadOnly" } # P30  5000 IOPS / 200 MB/s
    log    = { lun = 1, size_gb = 512, sku = "Premium_LRS", caching = "None" }      # P20  2300 IOPS / 150 MB/s
    tempdb = { lun = 2, size_gb = 1024, sku = "Premium_LRS", caching = "None" }     # P30  5000 IOPS / 200 MB/s
    backup = { lun = 3, size_gb = 512, sku = "Premium_LRS", caching = "None" }      # P20  backup / staging
  }

  validation {
    condition     = alltrue([for k in ["data", "log", "tempdb", "backup"] : contains(keys(var.data_disks), k)])
    error_message = "data_disks must define the roles data, log, tempdb and backup."
  }
}

variable "enable_auto_shutdown" {
  description = "Create a daily auto-shutdown schedule on the VM as a cost safety net."
  type        = bool
  default     = false
}

variable "auto_shutdown_time" {
  description = "Auto-shutdown time (HHmm) in UTC."
  type        = string
  default     = "1600"
}

variable "required_tags" {
  description = "Organisation-mandated tags (e.g. an Azure Policy that denies resource groups without 'Created By', 'Created On', 'Customer', 'Purpose', 'Region', 'tower', 'email-id' and 'Offering'). Merged into every resource's tags."
  type        = map(string)
  default     = {}
}

variable "tags" {
  description = "Tags applied to all resources."
  type        = map(string)
  default = {
    workload = "sqlserver-tempdb-benchmark"
  }
}
