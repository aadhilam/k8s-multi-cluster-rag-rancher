output "resource_group_name" {
  value       = azurerm_resource_group.calico.name
  description = "Resource group containing all demo resources."
}

output "rancher_url" {
  value       = local.rancher_url
  description = "Public URL for the Rancher UI + API."
}

output "rancher_hostname" {
  value       = local.rancher_hostname
  description = "sslip.io hostname pointing at the Rancher server."
}

output "rancher_public_ip" {
  value       = azurerm_public_ip.rancher.ip_address
  description = "Public IP of the Rancher server."
}

output "rancher_bootstrap_password" {
  value       = var.rancher_bootstrap_password
  description = "Bootstrap password for first admin login (env-provided)."
  sensitive   = true
}

output "ssh_public_key" {
  value       = tls_private_key.shared.public_key_openssh
  description = "OpenSSH public key installed on every VM (mgmt + downstream)."
}

output "ssh_private_key_path" {
  value       = local_sensitive_file.ssh_private_key.filename
  description = "Local path to the matching private key (gitignored)."
}

output "subnet_ids" {
  value = {
    gateway   = azurerm_subnet.subnet_1.id
    inference = azurerm_subnet.subnet_2.id
    embedding = azurerm_subnet.subnet_3.id
  }
  description = "Per-cluster workload subnet IDs, consumed by the 10-clusters stack."
}

output "cluster_locations" {
  value = {
    gateway   = var.vnet_1_location
    inference = var.vnet_2_location
    embedding = var.vnet_3_location
  }
  description = "Azure region for each workload cluster (used by 10-clusters for VM placement)."
}
