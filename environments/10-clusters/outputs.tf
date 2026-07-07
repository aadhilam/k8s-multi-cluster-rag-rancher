output "server_node_names" {
  value       = [for s in azurerm_linux_virtual_machine.server : s.name]
  description = "Names of the RKE2 server VMs (one per cluster)."
}

output "server_private_ips" {
  value = {
    for name, nic in azurerm_network_interface.server : name => nic.private_ip_address
  }
  description = "Private IPs of the RKE2 server VMs (jump via Rancher VM to reach)."
}

output "agent_node_names" {
  value       = [for n in azurerm_linux_virtual_machine.agent : n.name]
  description = "Names of the RKE2 agent VMs."
}

output "gpu_node_names" {
  value       = [for n in azurerm_linux_virtual_machine.gpu : n.name]
  description = "Names of GPU worker VMs (empty if gpu_node_pool_enabled=false)."
}

output "gateway_public_ip" {
  value       = try(azurerm_public_ip.gateway_server[0].ip_address, null)
  description = "Public IP attached to gateway-01 (null if gateway_public_ip_enabled=false)."
}
