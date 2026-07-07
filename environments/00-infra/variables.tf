################################################################################
# Resource group
################################################################################
variable "resource_group_name" {
  type        = string
  description = "Name of the Azure Resource Group that holds all demo resources."
  default     = "calico-clusters"
}

variable "rg_location" {
  type        = string
  description = "Location/region for the Resource Group."
  default     = "eastus"
}

################################################################################
# Workload VNets (match the AKS repo layout)
################################################################################
variable "vnet_1_location" {
  type        = string
  description = "Location for VNET 1 and the gateway RKE2 cluster."
  default     = "eastus"
}

variable "vnet_2_location" {
  type        = string
  description = "Location for VNET 2 and the inference RKE2 cluster."
  default     = "westus"
}

variable "vnet_3_location" {
  type        = string
  description = "Location for VNET 3 and the embedding RKE2 cluster."
  default     = "centralus"
}

variable "vnet_1_address_space" {
  type        = list(string)
  description = "Address space for VNET 1."
  default     = ["10.10.0.0/16"]
}

variable "vnet_2_address_space" {
  type        = list(string)
  description = "Address space for VNET 2."
  default     = ["10.20.0.0/16"]
}

variable "vnet_3_address_space" {
  type        = list(string)
  description = "Address space for VNET 3."
  default     = ["10.30.0.0/16"]
}

variable "vnet_1_subnet_cidr" {
  type        = list(string)
  description = "Subnet CIDR(s) for VNET 1."
  default     = ["10.10.1.0/24"]
}

variable "vnet_2_subnet_cidr" {
  type        = list(string)
  description = "Subnet CIDR(s) for VNET 2."
  default     = ["10.20.1.0/24"]
}

variable "vnet_3_subnet_cidr" {
  type        = list(string)
  description = "Subnet CIDR(s) for VNET 3."
  default     = ["10.30.1.0/24"]
}

################################################################################
# Rancher management VNet + VM
################################################################################
variable "rancher_vnet_location" {
  type        = string
  description = "Location for the Rancher management VNet and VM."
  default     = "eastus"
}

variable "rancher_vnet_address_space" {
  type        = list(string)
  description = "Address space for the Rancher management VNet."
  default     = ["10.0.0.0/16"]
}

variable "rancher_subnet_cidr" {
  type        = list(string)
  description = "Subnet CIDR for the Rancher management VM."
  default     = ["10.0.1.0/24"]
}

variable "rancher_vm_size" {
  type        = string
  description = "VM size for the single-node Rancher management server."
  default     = "Standard_DS3_v2"
}

variable "rancher_admin_username" {
  type        = string
  description = "Admin (SSH) username on the Rancher VM."
  default     = "azureuser"
}

variable "rancher_bootstrap_password" {
  type        = string
  description = "Rancher bootstrap password (set as env var RANCHER_BOOTSTRAP_PASSWORD via .env)."
  sensitive   = true
}

variable "letsencrypt_email" {
  type        = string
  description = "Email used to register the Let's Encrypt account for the Rancher UI cert."
}

variable "rke2_version" {
  type        = string
  description = "RKE2 version to install on the Rancher server VM (also used by downstream nodes). Must be a public (non-Prime) release; -r2 releases are Prime-only."
  default     = "v1.32.13+rke2r1"
}

variable "rancher_version" {
  type        = string
  description = "Rancher Helm chart / server version."
  default     = "2.14.3"
}

variable "cert_manager_version" {
  type        = string
  description = "cert-manager Helm chart version."
  default     = "v1.16.2"
}
