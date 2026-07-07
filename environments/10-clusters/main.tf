################################################################################
# Locals + data sourced from the 00-infra remote state.
################################################################################
locals {
  rg_name        = data.terraform_remote_state.infra.outputs.resource_group_name
  subnet_ids     = data.terraform_remote_state.infra.outputs.subnet_ids
  locations      = data.terraform_remote_state.infra.outputs.cluster_locations
  ssh_public_key = data.terraform_remote_state.infra.outputs.ssh_public_key
}

data "azurerm_client_config" "current" {}

################################################################################
# Per-cluster RKE2 join token. Same token is used by the server node (to
# initialize the cluster) and by agent nodes (to join it).
################################################################################
resource "random_password" "rke2_token" {
  for_each = var.clusters
  length   = 48
  special  = false
}

################################################################################
# Server-node cloud-init: installs RKE2 in server mode with `cni: none` +
# cloud-provider=external, then creates a Rancher imported-cluster stub via
# curl and applies the returned manifest so the cluster shows up in the UI.
################################################################################
locals {
  server_cloud_init = {
    for name, cfg in var.clusters : name => templatefile(
      "${path.module}/cloud-init/rke2-server.sh.tftpl",
      {
        rke2_version    = var.rke2_version
        rke2_token      = random_password.rke2_token[name].result
        cluster_cidr    = cfg.cluster_cidr
        service_cidr    = cfg.service_cidr
        cluster_dns     = cfg.cluster_dns
        cluster_name    = "${name}-cluster"
        rancher_url     = var.rancher_url
        rancher_token   = var.rancher_token
        node_hostname   = "${name}-01"
        # Azure metadata for /etc/kubernetes/azure.json (consumed by the CCM
        # deployment which mounts /etc/kubernetes as a hostPath).
        subscription_id = data.azurerm_client_config.current.subscription_id
        tenant_id       = data.azurerm_client_config.current.tenant_id
        resource_group  = local.rg_name
        azure_location  = local.locations[name]
        cluster_nsg     = "nsg-${name}-cluster"
      }
    )
  }

  agent_cloud_init = {
    for name, cfg in var.clusters : name => {
      for i in range(1, cfg.node_count) : "${name}-${format("%02d", i + 1)}" => templatefile(
        "${path.module}/cloud-init/rke2-agent.sh.tftpl",
        {
          rke2_version       = var.rke2_version
          rke2_token         = random_password.rke2_token[name].result
          server_ip          = azurerm_network_interface.server[name].private_ip_address
          node_hostname      = "${name}-${format("%02d", i + 1)}"
          extra_kubelet_args = ""
          node_labels        = ""
          node_taints        = ""
          is_gpu             = false
        }
      )
    }
  }

  gpu_cloud_init = var.gpu_node_pool_enabled ? templatefile(
    "${path.module}/cloud-init/rke2-agent.sh.tftpl",
    {
      rke2_version       = var.rke2_version
      rke2_token         = random_password.rke2_token["inference"].result
      server_ip          = azurerm_network_interface.server["inference"].private_ip_address
      node_hostname      = "inference-gpu-01"
      extra_kubelet_args = ""
      # Keep the label so the ollama Deployment's nodeSelector still targets
      # this node. The taint stays off so GPU Operator daemonsets can schedule
      # here without needing bespoke tolerations.
      node_labels        = "workload=llm"
      node_taints        = ""
      is_gpu             = true
    }
  ) : ""
}
