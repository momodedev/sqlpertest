terraform {
  required_version = ">= 1.5.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.5"
    }
  }
}

provider "azurerm" {
  features {
    storage {
      # The storage account has shared-key access disabled by policy; skip data-plane reads that need a key.
      data_plane_available = false
    }
  }

  subscription_id     = var.subscription_id
  storage_use_azuread = true
}
