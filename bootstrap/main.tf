data "azurerm_subscription" "current" {}
data "azurerm_client_config" "current" {}

resource "random_string" "suffix" {
  length  = 6
  lower   = true
  upper   = false
  numeric = true
  special = false
}

locals {
  tags = { workload = "the-restore-left-things-behind" }
}

resource "azurerm_resource_group" "tfstate" {
  name     = "rg-sqlmi-tfstate"
  location = var.location
  tags     = merge(local.tags, { purpose = "terraform-state" })
}

# The lab group outlives every run: the managed instance is kept, stopped,
# between drills, because the free offer bills nothing for it and a fresh
# build can take hours.
resource "azurerm_resource_group" "lab" {
  name     = "rg-sqlmi-lab"
  location = var.location
  tags     = merge(local.tags, { purpose = "lab" })
}

# ---------------------------------------------------------------------------
# Storage: Terraform state, and the backups a drill moves between servers
# ---------------------------------------------------------------------------

resource "azurerm_storage_account" "tfstate" {
  #checkov:skip=CKV_AZURE_59:The container is private and public blob access is disabled below.
  #checkov:skip=CKV_AZURE_206:State describes a lab rebuilt from source; LRS matches its actual value.
  #checkov:skip=CKV_AZURE_33:No queue service is used by this account.
  #checkov:skip=CKV2_AZURE_21:Blob read logging would exceed the value of the state it records.
  #checkov:skip=CKV2_AZURE_33:A private endpoint needs a runner inside the VNet; the hosted runner is not.
  #checkov:skip=CKV2_AZURE_1:Microsoft-managed keys; a customer key would need a Key Vault the lab does not otherwise use.
  name                            = "stsqlmist${random_string.suffix.result}"
  resource_group_name             = azurerm_resource_group.tfstate.name
  location                        = azurerm_resource_group.tfstate.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = false
  public_network_access           = "Enabled"

  blob_properties {
    versioning_enabled = true
    delete_retention_policy { days = 7 }
  }

  tags = local.tags
}

resource "azurerm_storage_container" "tfstate" {
  #checkov:skip=CKV2_AZURE_21:Blob read logging would exceed the value of the state it records.
  name                  = "tfstate"
  storage_account_id    = azurerm_storage_account.tfstate.id
  container_access_type = "private"
}

# Backups exist for minutes: the source writes them, the managed instance
# restores them, and the drill deletes them. The lifecycle rule is the
# backstop for a run that died between the two.
resource "azurerm_storage_account" "backups" {
  #checkov:skip=CKV_AZURE_59:The container is private and public blob access is disabled below.
  #checkov:skip=CKV_AZURE_206:Backups live for minutes and are recreated by every drill; LRS is the honest trade.
  #checkov:skip=CKV_AZURE_33:No queue service is used by this account.
  #checkov:skip=CKV2_AZURE_21:Blob read logging would exceed the value of backups that live for minutes.
  #checkov:skip=CKV2_AZURE_33:The source SQL Server runs on a hosted runner outside any VNet.
  #checkov:skip=CKV2_AZURE_1:Microsoft-managed keys; a customer key would need a Key Vault the lab does not otherwise use.
  #checkov:skip=CKV2_AZURE_38:Soft delete would keep backups the drill deliberately removes.
  #checkov:skip=CKV2_AZURE_40:Shared keys are disabled below, which is the stronger form of this control.
  #checkov:skip=CKV2_AZURE_41:The only SAS possible is a user delegation SAS minted per run that expires in two hours.
  name                            = "stsqlmibk${random_string.suffix.result}"
  resource_group_name             = azurerm_resource_group.lab.name
  location                        = azurerm_resource_group.lab.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  allow_nested_items_to_be_public = false
  # SQL Server's BACKUP TO URL and RESTORE FROM URL take a SAS. With shared
  # keys off, the only SAS that can exist is a user delegation SAS -- signed by
  # an Entra identity, scoped to one container, and short-lived.
  shared_access_key_enabled = false
  public_network_access     = "Enabled"

  tags = local.tags
}

resource "azurerm_storage_container" "backups" {
  #checkov:skip=CKV2_AZURE_21:Blob read logging would exceed the value of backups that live for minutes.
  name                  = "backups"
  storage_account_id    = azurerm_storage_account.backups.id
  container_access_type = "private"
}

resource "azurerm_storage_management_policy" "backups" {
  storage_account_id = azurerm_storage_account.backups.id

  rule {
    name    = "delete-stale-backups"
    enabled = true
    filters {
      blob_types   = ["blockBlob"]
      prefix_match = ["backups/"]
    }
    actions {
      base_blob {
        delete_after_days_since_modification_greater_than = 1
      }
    }
  }
}

locals {
  # A container resource exposes a data-plane URL, which is not a valid RBAC
  # scope. Role assignments need the ARM path.
  tfstate_container_scope = "${azurerm_storage_account.tfstate.id}/blobServices/default/containers/${azurerm_storage_container.tfstate.name}"
}

# ---------------------------------------------------------------------------
# Deploy identity: federated to GitHub, no secret anywhere
# ---------------------------------------------------------------------------

resource "azuread_application" "deployer" {
  display_name     = "gh-the-restore-left-things-behind"
  sign_in_audience = "AzureADMyOrg"
}

resource "azuread_service_principal" "deployer" {
  client_id = azuread_application.deployer.client_id
}

locals {
  # GitHub stamps immutable numeric IDs into the token, not the names. A
  # subject built from owner/repo text is accepted at creation and then fails
  # at run time with AADSTS700213.
  subject_environment = "repo:${split("/", var.github_repository)[0]}@${var.github_repository_owner_id}/${split("/", var.github_repository)[1]}@${var.github_repository_id}:environment:${var.github_environment}"
}

resource "azuread_application_federated_identity_credential" "environment" {
  #checkov:skip=CKV_AZURE_249:The subject is deliberately the immutable ID form; the checked pattern expects the name form.
  application_id = azuread_application.deployer.id
  display_name   = "github-environment-${var.github_environment}"
  audiences      = ["api://AzureADTokenExchange"]
  issuer         = "https://token.actions.githubusercontent.com"
  subject        = local.subject_environment
}

# ---------------------------------------------------------------------------
# Least privilege: one resource group, its state, and its backup account
# ---------------------------------------------------------------------------

resource "azurerm_role_assignment" "deployer_lab" {
  scope                = azurerm_resource_group.lab.id
  role_definition_name = "Contributor"
  principal_id         = azuread_service_principal.deployer.object_id
}

resource "azurerm_role_assignment" "deployer_state" {
  scope                = local.tfstate_container_scope
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azuread_service_principal.deployer.object_id
}

resource "azurerm_role_assignment" "operator_state" {
  scope                = local.tfstate_container_scope
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
}

# Minting a user delegation key is an account-level action, so the role sits
# on the backup account -- which holds nothing but this lab's backups.
resource "azurerm_role_assignment" "deployer_backups" {
  scope                = azurerm_storage_account.backups.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azuread_service_principal.deployer.object_id
}
