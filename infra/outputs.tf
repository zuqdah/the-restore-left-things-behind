output "subnet_id" {
  description = "The delegated subnet the managed instance is built into."
  value       = azurerm_subnet.mi.id
}

output "comparison_server_fqdn" {
  description = "The Azure SQL Database server the refusals are measured on."
  value       = azurerm_mssql_server.comparison.fully_qualified_domain_name
}

output "comparison_database" {
  description = "Name of the comparison database, or empty when it does not exist."
  value       = var.comparison_database ? azurerm_mssql_database.comparison[0].name : ""
}

output "location" {
  description = "Region of every lab resource; the managed instance is created here too."
  value       = var.location
}
