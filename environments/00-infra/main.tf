################################################################################
# Resource Group
################################################################################
resource "azurerm_resource_group" "calico" {
  name     = var.resource_group_name
  location = var.rg_location
}

################################################################################
# Workload VNet + Subnet 1 (gateway)
################################################################################
resource "azurerm_virtual_network" "vnet_1" {
  name                = "vnet-cluster-1"
  address_space       = var.vnet_1_address_space
  location            = var.vnet_1_location
  resource_group_name = azurerm_resource_group.calico.name
}

resource "azurerm_subnet" "subnet_1" {
  name                 = "subnet-cluster-1"
  virtual_network_name = azurerm_virtual_network.vnet_1.name
  resource_group_name  = azurerm_resource_group.calico.name
  address_prefixes     = var.vnet_1_subnet_cidr
}

################################################################################
# Workload VNet + Subnet 2 (inference)
################################################################################
resource "azurerm_virtual_network" "vnet_2" {
  name                = "vnet-cluster-2"
  address_space       = var.vnet_2_address_space
  location            = var.vnet_2_location
  resource_group_name = azurerm_resource_group.calico.name
}

resource "azurerm_subnet" "subnet_2" {
  name                 = "subnet-cluster-2"
  virtual_network_name = azurerm_virtual_network.vnet_2.name
  resource_group_name  = azurerm_resource_group.calico.name
  address_prefixes     = var.vnet_2_subnet_cidr
}

################################################################################
# Workload VNet + Subnet 3 (embedding)
################################################################################
resource "azurerm_virtual_network" "vnet_3" {
  name                = "vnet-cluster-3"
  address_space       = var.vnet_3_address_space
  location            = var.vnet_3_location
  resource_group_name = azurerm_resource_group.calico.name
}

resource "azurerm_subnet" "subnet_3" {
  name                 = "subnet-cluster-3"
  virtual_network_name = azurerm_virtual_network.vnet_3.name
  resource_group_name  = azurerm_resource_group.calico.name
  address_prefixes     = var.vnet_3_subnet_cidr
}

################################################################################
# Full-mesh VNet peering between the 3 workload VNets
################################################################################
# ---- Cluster 1 <-> Cluster 2 ----
resource "azurerm_virtual_network_peering" "vnet_peering_1_to_2" {
  name                         = "vnet-1-to-vnet-2"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.vnet_1.name
  remote_virtual_network_id    = azurerm_virtual_network.vnet_2.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

resource "azurerm_virtual_network_peering" "vnet_peering_2_to_1" {
  name                         = "vnet-2-to-vnet-1"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.vnet_2.name
  remote_virtual_network_id    = azurerm_virtual_network.vnet_1.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

# ---- Cluster 1 <-> Cluster 3 ----
resource "azurerm_virtual_network_peering" "vnet_peering_1_to_3" {
  name                         = "vnet-1-to-vnet-3"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.vnet_1.name
  remote_virtual_network_id    = azurerm_virtual_network.vnet_3.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

resource "azurerm_virtual_network_peering" "vnet_peering_3_to_1" {
  name                         = "vnet-3-to-vnet-1"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.vnet_3.name
  remote_virtual_network_id    = azurerm_virtual_network.vnet_1.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

# ---- Cluster 2 <-> Cluster 3 ----
resource "azurerm_virtual_network_peering" "vnet_peering_2_to_3" {
  name                         = "vnet-2-to-vnet-3"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.vnet_2.name
  remote_virtual_network_id    = azurerm_virtual_network.vnet_3.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

resource "azurerm_virtual_network_peering" "vnet_peering_3_to_2" {
  name                         = "vnet-3-to-vnet-2"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.vnet_3.name
  remote_virtual_network_id    = azurerm_virtual_network.vnet_2.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

################################################################################
# Shared SSH keypair for all VMs (mgmt + downstream).
# Azure only supports RSA >= 2048 for admin_ssh_key, not ED25519.
################################################################################
resource "tls_private_key" "shared" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "local_sensitive_file" "ssh_private_key" {
  content         = tls_private_key.shared.private_key_openssh
  filename        = "${path.module}/ssh_keys/id_rsa"
  file_permission = "0600"
}

resource "local_file" "ssh_public_key" {
  content         = tls_private_key.shared.public_key_openssh
  filename        = "${path.module}/ssh_keys/id_rsa.pub"
  file_permission = "0644"
}
