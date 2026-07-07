terraform {
  backend "azurerm" {
    resource_group_name  = "tfstate-rg"
    storage_account_name = "cmtfstatestorage"
    container_name       = "tfstate"
    key                  = "10-clusters.tfstate"
  }
}

# 00-infra state is consumed for RG, subnet IDs, SSH key, Rancher URL.
data "terraform_remote_state" "infra" {
  backend = "azurerm"
  config = {
    resource_group_name  = "tfstate-rg"
    storage_account_name = "cmtfstatestorage"
    container_name       = "tfstate"
    key                  = "00-infra.tfstate"
  }
}
