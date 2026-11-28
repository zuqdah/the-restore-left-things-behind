output "azure_client_id" {
  description = "Set as the AZURE_CLIENT_ID secret on the lab environment."
  value       = azuread_application.deployer.client_id
}

output "azure_tenant_id" {
  description = "Set as AZURE_TENANT_ID."
  value       = data.azurerm_client_config.current.tenant_id
}

output "azure_subscription_id" {
  description = "Set as AZURE_SUBSCRIPTION_ID."
  value       = data.azurerm_subscription.current.subscription_id
}

output "deployer_display_name" {
  description = "Set as the DEPLOYER_NAME variable; it becomes the Entra administrator's login name."
  value       = azuread_application.deployer.display_name
}

output "tfstate_storage_account" {
  description = "Set as the TFSTATE_ACCOUNT variable."
  value       = azurerm_storage_account.tfstate.name
}

output "backup_storage_account" {
  description = "Set as the BACKUP_ACCOUNT variable."
  value       = azurerm_storage_account.backups.name
}

output "lab_resource_group" {
  value = azurerm_resource_group.lab.name
}
