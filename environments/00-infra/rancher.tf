################################################################################
# Rancher management VNet + Subnet + NSG
################################################################################
resource "azurerm_virtual_network" "rancher" {
  name                = "vnet-rancher"
  address_space       = var.rancher_vnet_address_space
  location            = var.rancher_vnet_location
  resource_group_name = azurerm_resource_group.calico.name
}

################################################################################
# Peer the mgmt VNet with each workload VNet so the Rancher VM can act as an
# SSH-tunnel jump host into every downstream cluster's private API. Downstream
# nodes still reach Rancher over its public sslip.io URL, so these peerings
# aren't strictly required for provisioning — they exist for kubectl access
# from a developer laptop via `ssh -L ... azureuser@<rancher-pip>`.
################################################################################
resource "azurerm_virtual_network_peering" "rancher_to_vnet_1" {
  name                         = "rancher-to-vnet-cluster-1"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.rancher.name
  remote_virtual_network_id    = azurerm_virtual_network.vnet_1.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

resource "azurerm_virtual_network_peering" "vnet_1_to_rancher" {
  name                         = "vnet-cluster-1-to-rancher"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.vnet_1.name
  remote_virtual_network_id    = azurerm_virtual_network.rancher.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

resource "azurerm_virtual_network_peering" "rancher_to_vnet_2" {
  name                         = "rancher-to-vnet-cluster-2"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.rancher.name
  remote_virtual_network_id    = azurerm_virtual_network.vnet_2.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

resource "azurerm_virtual_network_peering" "vnet_2_to_rancher" {
  name                         = "vnet-cluster-2-to-rancher"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.vnet_2.name
  remote_virtual_network_id    = azurerm_virtual_network.rancher.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

resource "azurerm_virtual_network_peering" "rancher_to_vnet_3" {
  name                         = "rancher-to-vnet-cluster-3"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.rancher.name
  remote_virtual_network_id    = azurerm_virtual_network.vnet_3.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

resource "azurerm_virtual_network_peering" "vnet_3_to_rancher" {
  name                         = "vnet-cluster-3-to-rancher"
  resource_group_name          = azurerm_resource_group.calico.name
  virtual_network_name         = azurerm_virtual_network.vnet_3.name
  remote_virtual_network_id    = azurerm_virtual_network.rancher.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

resource "azurerm_subnet" "rancher" {
  name                 = "subnet-rancher"
  virtual_network_name = azurerm_virtual_network.rancher.name
  resource_group_name  = azurerm_resource_group.calico.name
  address_prefixes     = var.rancher_subnet_cidr
}

resource "azurerm_network_security_group" "rancher" {
  name                = "nsg-rancher"
  location            = var.rancher_vnet_location
  resource_group_name = azurerm_resource_group.calico.name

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
    name                       = "allow-http"
    priority                   = 1010
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "allow-https"
    priority                   = 1020
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "443"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "rancher" {
  subnet_id                 = azurerm_subnet.rancher.id
  network_security_group_id = azurerm_network_security_group.rancher.id
}

################################################################################
# Static public IP for Rancher (used to derive the sslip.io FQDN)
################################################################################
resource "azurerm_public_ip" "rancher" {
  name                = "pip-rancher"
  location            = var.rancher_vnet_location
  resource_group_name = azurerm_resource_group.calico.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

locals {
  rancher_hostname = "rancher.${azurerm_public_ip.rancher.ip_address}.sslip.io"
  rancher_url      = "https://${local.rancher_hostname}"
}

resource "azurerm_network_interface" "rancher" {
  name                = "nic-rancher"
  location            = var.rancher_vnet_location
  resource_group_name = azurerm_resource_group.calico.name

  ip_configuration {
    name                          = "primary"
    subnet_id                     = azurerm_subnet.rancher.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.rancher.id
  }
}

################################################################################
# Cloud-init: installs RKE2 single-node, helm, cert-manager, Rancher
################################################################################
locals {
  rancher_cloud_init = templatefile("${path.module}/cloud-init/rancher-server.sh.tftpl", {
    rancher_hostname     = local.rancher_hostname
    bootstrap_password   = var.rancher_bootstrap_password
    letsencrypt_email    = var.letsencrypt_email
    rke2_version         = var.rke2_version
    rancher_version      = var.rancher_version
    cert_manager_version = var.cert_manager_version
  })
}

resource "azurerm_linux_virtual_machine" "rancher" {
  name                            = "vm-rancher"
  location                        = var.rancher_vnet_location
  resource_group_name             = azurerm_resource_group.calico.name
  size                            = var.rancher_vm_size
  admin_username                  = var.rancher_admin_username
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.rancher.id]

  admin_ssh_key {
    username   = var.rancher_admin_username
    public_key = tls_private_key.shared.public_key_openssh
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
    disk_size_gb         = 64
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts-gen2"
    version   = "latest"
  }

  custom_data = base64encode(local.rancher_cloud_init)

  identity {
    type = "SystemAssigned"
  }
}
