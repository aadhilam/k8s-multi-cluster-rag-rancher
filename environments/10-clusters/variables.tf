################################################################################
# Rancher URL + admin token (env-driven, populated by `make rancher-ready`).
# Used by node 1's cloud-init to auto-import the fresh RKE2 cluster.
################################################################################
variable "rancher_url" {
  type        = string
  description = "Rancher server URL, e.g. https://rancher.<ip>.sslip.io"
}

variable "rancher_token" {
  type        = string
  description = "Rancher API bearer token (format: token-xxxxx:secret)."
  sensitive   = true
}

################################################################################
# RKE2 version (public, non-Prime)
################################################################################
variable "rke2_version" {
  type        = string
  description = "RKE2 version for downstream clusters. Must be a public (non-Prime) release; -r2 releases are Prime-only."
  default     = "v1.32.13+rke2r1"
}

################################################################################
# Per-cluster network + node config (must match scripts/manifests/*-values.yaml)
################################################################################
variable "clusters" {
  type = map(object({
    cluster_cidr = string
    service_cidr = string
    cluster_dns  = string
    vm_size      = string
    node_count   = number
  }))
  description = "Per-cluster config. Keys must be: gateway, inference, embedding."
  default = {
    gateway = {
      cluster_cidr = "10.200.0.0/16"
      service_cidr = "10.100.0.0/16"
      cluster_dns  = "10.100.0.10"
      vm_size      = "Standard_DS2_v2"
      node_count   = 3
    }
    inference = {
      cluster_cidr = "10.201.0.0/16"
      service_cidr = "10.101.0.0/16"
      cluster_dns  = "10.101.0.10"
      vm_size      = "Standard_DS2_v2"
      node_count   = 3
    }
    embedding = {
      cluster_cidr = "10.202.0.0/16"
      service_cidr = "10.102.0.0/16"
      cluster_dns  = "10.102.0.10"
      vm_size      = "Standard_DS2_v2"
      node_count   = 3
    }
  }
}

variable "admin_username" {
  type        = string
  description = "Admin (SSH) username on downstream VMs."
  default     = "azureuser"
}

variable "gateway_public_ip_enabled" {
  type        = bool
  description = "Attach a public IP to gateway-01 so the RAG frontend NodePort (and Service of type LoadBalancer once cloud-provider-azure is happy) can be reached from the internet."
  default     = true
}

################################################################################
# GPU worker (inference cluster)
################################################################################
variable "gpu_node_pool_enabled" {
  type        = bool
  description = "Provision a GPU worker for the inference cluster + NVIDIA plugin."
  default     = true
}

variable "gpu_vm_size" {
  type        = string
  description = "VM size for the GPU worker."
  default     = "Standard_NC4as_T4_v3"
}

variable "gpu_node_count" {
  type        = number
  description = "Number of GPU worker VMs in the inference cluster."
  default     = 1
}
