################################################################################
# Flatten the per-cluster agent node config into one map so we can drive a
# single for_each across every agent VM (2 per cluster, since node 1 is the
# server managed separately).
################################################################################
locals {
  agent_nodes = merge([
    for cluster_name, cluster_cfg in var.clusters : {
      for node_key, ci in local.agent_cloud_init[cluster_name] : node_key => {
        cluster_name = cluster_name
        vm_size      = cluster_cfg.vm_size
        location     = local.locations[cluster_name]
        subnet_id    = local.subnet_ids[cluster_name]
        cloud_init   = ci
      }
    }
  ]...)
}

################################################################################
# Per-cluster NSG. Opens SSH, allows all traffic within VNet + peered VNets,
# and permits inbound 80/443/8080 for the gateway frontend LoadBalancer.
# Also opens 6443 (kube-apiserver) + 9345 (RKE2 supervisor).
################################################################################
resource "azurerm_network_security_group" "workload" {
  for_each = var.clusters

  name                = "nsg-${each.key}-cluster"
  location            = local.locations[each.key]
  resource_group_name = local.rg_name

  security_rule {
    name                       = "allow-ssh"
    priority                   = 1000
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "allow-vnet-inbound"
    priority                   = 1100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "VirtualNetwork"
    destination_address_prefix = "VirtualNetwork"
  }

  security_rule {
    name                       = "allow-http-https"
    priority                   = 1200
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_ranges    = ["80", "443", "8080"]
    source_address_prefix      = "Internet"
    destination_address_prefix = "*"
  }

  # Kubernetes default NodePort range — needed when a Service of type
  # LoadBalancer is degraded to NodePort (or when running without a proper
  # cloud LB) and you attach a public IP directly to a node.
  security_rule {
    name                       = "allow-nodeport-range"
    priority                   = 1300
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "30000-32767"
    source_address_prefix      = "Internet"
    destination_address_prefix = "*"
  }
}

################################################################################
# SERVER NODES (one per cluster, node-01). Bootstrap RKE2 + import to Rancher.
################################################################################
# Optional public IP for the gateway-cluster server so the RAG frontend
# NodePort is reachable from the internet.
resource "azurerm_public_ip" "gateway_server" {
  count = var.gateway_public_ip_enabled ? 1 : 0

  name                = "pip-gateway-01"
  location            = local.locations["gateway"]
  resource_group_name = local.rg_name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_network_interface" "server" {
  for_each = var.clusters

  name                = "nic-${each.key}-01"
  location            = local.locations[each.key]
  resource_group_name = local.rg_name

  ip_configuration {
    name                          = "primary"
    subnet_id                     = local.subnet_ids[each.key]
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id = (
      each.key == "gateway" && var.gateway_public_ip_enabled
      ? azurerm_public_ip.gateway_server[0].id
      : null
    )
  }
}

resource "azurerm_network_interface_security_group_association" "server" {
  for_each = var.clusters

  network_interface_id      = azurerm_network_interface.server[each.key].id
  network_security_group_id = azurerm_network_security_group.workload[each.key].id
}

resource "azurerm_linux_virtual_machine" "server" {
  for_each = var.clusters

  # Azure VM name MUST match the K8s node name (which is the OS hostname set
  # by cloud-init to computer_name). cloud-provider-azure + Azure Disk CSI
  # both look up VMs by K8s node name -> if the two differ, LBs never get a
  # backend pool and PVC attach fails with "instance not found".
  name                            = "${each.key}-01"
  computer_name                   = "${each.key}-01"
  location                        = local.locations[each.key]
  resource_group_name             = local.rg_name
  size                            = each.value.vm_size
  admin_username                  = var.admin_username
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.server[each.key].id]

  admin_ssh_key {
    username   = var.admin_username
    public_key = local.ssh_public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
    disk_size_gb         = 128
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  custom_data = base64encode(local.server_cloud_init[each.key])

  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_role_assignment" "server_rg_contributor" {
  for_each = var.clusters

  scope                = "/subscriptions/${data.azurerm_client_config.current.subscription_id}/resourceGroups/${local.rg_name}"
  role_definition_name = "Contributor"
  principal_id         = azurerm_linux_virtual_machine.server[each.key].identity[0].principal_id
}

################################################################################
# AGENT NODES (nodes 02, 03 per cluster). Join the server via RKE2 join token.
################################################################################
resource "azurerm_network_interface" "agent" {
  for_each = local.agent_nodes

  name                = "nic-${each.key}"
  location            = each.value.location
  resource_group_name = local.rg_name

  ip_configuration {
    name                          = "primary"
    subnet_id                     = each.value.subnet_id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_network_interface_security_group_association" "agent" {
  for_each = local.agent_nodes

  network_interface_id      = azurerm_network_interface.agent[each.key].id
  network_security_group_id = azurerm_network_security_group.workload[each.value.cluster_name].id
}

resource "azurerm_linux_virtual_machine" "agent" {
  for_each = local.agent_nodes

  # See note on server VM naming — Azure name must equal K8s node name.
  name                            = each.key
  computer_name                   = each.key
  location                        = each.value.location
  resource_group_name             = local.rg_name
  size                            = each.value.vm_size
  admin_username                  = var.admin_username
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.agent[each.key].id]

  admin_ssh_key {
    username   = var.admin_username
    public_key = local.ssh_public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
    disk_size_gb         = 128
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  custom_data = base64encode(each.value.cloud_init)

  identity {
    type = "SystemAssigned"
  }

  # Wait for the server to be up before agents try to join.
  depends_on = [azurerm_linux_virtual_machine.server]
}

resource "azurerm_role_assignment" "agent_rg_contributor" {
  for_each = local.agent_nodes

  scope                = "/subscriptions/${data.azurerm_client_config.current.subscription_id}/resourceGroups/${local.rg_name}"
  role_definition_name = "Contributor"
  principal_id         = azurerm_linux_virtual_machine.agent[each.key].identity[0].principal_id
}

################################################################################
# GPU WORKER (inference cluster only, joins as agent with labels + taints).
################################################################################
resource "azurerm_network_interface" "gpu" {
  count = var.gpu_node_pool_enabled ? var.gpu_node_count : 0

  name                = "nic-inference-gpu-${format("%02d", count.index + 1)}"
  location            = local.locations["inference"]
  resource_group_name = local.rg_name

  ip_configuration {
    name                          = "primary"
    subnet_id                     = local.subnet_ids["inference"]
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_network_interface_security_group_association" "gpu" {
  count = var.gpu_node_pool_enabled ? var.gpu_node_count : 0

  network_interface_id      = azurerm_network_interface.gpu[count.index].id
  network_security_group_id = azurerm_network_security_group.workload["inference"].id
}

resource "azurerm_linux_virtual_machine" "gpu" {
  count = var.gpu_node_pool_enabled ? var.gpu_node_count : 0

  # See note on server VM naming — Azure name must equal K8s node name.
  name                            = "inference-gpu-${format("%02d", count.index + 1)}"
  computer_name                   = "inference-gpu-${format("%02d", count.index + 1)}"
  location                        = local.locations["inference"]
  resource_group_name             = local.rg_name
  size                            = var.gpu_vm_size
  admin_username                  = var.admin_username
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.gpu[count.index].id]

  admin_ssh_key {
    username   = var.admin_username
    public_key = local.ssh_public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
    disk_size_gb         = 256
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  custom_data = base64encode(local.gpu_cloud_init)

  identity {
    type = "SystemAssigned"
  }

  depends_on = [azurerm_linux_virtual_machine.server]
}

resource "azurerm_role_assignment" "gpu_rg_contributor" {
  count = var.gpu_node_pool_enabled ? var.gpu_node_count : 0

  scope                = "/subscriptions/${data.azurerm_client_config.current.subscription_id}/resourceGroups/${local.rg_name}"
  role_definition_name = "Contributor"
  principal_id         = azurerm_linux_virtual_machine.gpu[count.index].identity[0].principal_id
}
