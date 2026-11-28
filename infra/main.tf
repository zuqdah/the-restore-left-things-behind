data "azurerm_client_config" "current" {}

data "azurerm_resource_group" "lab" {
  name = var.resource_group_name
}

locals {
  # Resources take their region from var.location, not from the resource
  # group: on this subscription Azure SQL refuses new servers in East US 2,
  # where the group lives, and accepts them in Central US.
  location = var.location
  tags     = { workload = "the-restore-left-things-behind" }
}

# ---------------------------------------------------------------------------
# The managed instance's network
#
# A managed instance lives in a subnet delegated to it, with a network security
# group and a route table attached. The instance writes the rules and routes it
# needs into both through a network intent policy; Terraform must not remove
# them, so neither resource declares rules inline and both ignore the lists.
# None of this is billed.
# ---------------------------------------------------------------------------

resource "azurerm_virtual_network" "lab" {
  name                = "vnet-${var.prefix}"
  resource_group_name = data.azurerm_resource_group.lab.name
  location            = local.location
  address_space       = ["10.19.0.0/24"]
  tags                = local.tags
}

resource "azurerm_subnet" "mi" {
  name                 = "snet-${var.prefix}"
  resource_group_name  = data.azurerm_resource_group.lab.name
  virtual_network_name = azurerm_virtual_network.lab.name
  address_prefixes     = ["10.19.0.0/26"]

  delegation {
    name = "managedinstance"
    service_delegation {
      name = "Microsoft.Sql/managedInstances"
      actions = [
        "Microsoft.Network/virtualNetworks/subnets/join/action",
        "Microsoft.Network/virtualNetworks/subnets/prepareNetworkPolicies/action",
        "Microsoft.Network/virtualNetworks/subnets/unprepareNetworkPolicies/action",
      ]
    }
  }
}

resource "azurerm_network_security_group" "mi" {
  name                = "nsg-${var.prefix}"
  resource_group_name = data.azurerm_resource_group.lab.name
  location            = local.location
  tags                = local.tags

  lifecycle {
    ignore_changes = [security_rule]
  }
}

resource "azurerm_subnet_network_security_group_association" "mi" {
  subnet_id                 = azurerm_subnet.mi.id
  network_security_group_id = azurerm_network_security_group.mi.id
}

resource "azurerm_route_table" "mi" {
  name                = "rt-${var.prefix}"
  resource_group_name = data.azurerm_resource_group.lab.name
  location            = local.location
  tags                = local.tags

  lifecycle {
    ignore_changes = [route]
  }
}

resource "azurerm_subnet_route_table_association" "mi" {
  subnet_id      = azurerm_subnet.mi.id
  route_table_id = azurerm_route_table.mi.id
}

# The public data endpoint (port 3342) is how a hosted runner reaches the
# instance. Between drills no rule admits anything to it; during a drill one
# rule admits the runner's address and nothing else.
resource "azurerm_network_security_rule" "runner" {
  #checkov:skip=CKV_AZURE_160:Port 3342 is the managed instance public endpoint, opened to one /32 for one drill.
  count = var.runner_ip == "" ? 0 : 1

  name                        = "allow-runner-public-endpoint"
  resource_group_name         = data.azurerm_resource_group.lab.name
  network_security_group_name = azurerm_network_security_group.mi.name
  priority                    = 300
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "3342"
  source_address_prefix       = "${var.runner_ip}/32"
  destination_address_prefix  = azurerm_subnet.mi.address_prefixes[0]
}

# ---------------------------------------------------------------------------
# The comparison: Azure SQL Database
#
# The server is free and kept. The database bills by the hour (Basic, about
# $0.007), so it exists only while a drill runs.
# ---------------------------------------------------------------------------

resource "random_string" "server" {
  # A failed create reserves the server name in that region; a new region
  # needs a new name, so the suffix is keyed on the location.
  keepers = { location = var.location }

  length  = 6
  lower   = true
  upper   = false
  numeric = true
  special = false
}

resource "azurerm_mssql_server" "comparison" {
  #checkov:skip=CKV_AZURE_23:Auditing would need a log destination billed by the GB for a server that holds no data between drills.
  #checkov:skip=CKV_AZURE_24:As above: no audit destination is kept for a comparison server.
  #checkov:skip=CKV_AZURE_113:The hosted runner reaches the server over the public endpoint, admitted by a /32 rule during a drill only.
  #checkov:skip=CKV2_AZURE_2:Vulnerability assessment needs a storage account and Defender; the server holds nothing between drills.
  #checkov:skip=CKV2_AZURE_45:A private endpoint needs a runner inside the VNet; the hosted runner is not.
  #checkov:skip=CKV_AZURE_190:Not a storage account; the check fires on the server's outbound settings.
  name                          = "sql-${var.prefix}-cmp-${random_string.server.result}"
  resource_group_name           = data.azurerm_resource_group.lab.name
  location                      = local.location
  version                       = "12.0"
  minimum_tls_version           = "1.2"
  public_network_access_enabled = true

  # No SQL logins at all: Entra is the only way in.
  azuread_administrator {
    login_username              = var.deployer_name
    object_id                   = data.azurerm_client_config.current.client_id
    tenant_id                   = data.azurerm_client_config.current.tenant_id
    azuread_authentication_only = true
  }

  tags = local.tags
}

resource "azurerm_mssql_database" "comparison" {
  #checkov:skip=CKV_AZURE_224:Ledger is irreversible and irrelevant to a database that exists for minutes.
  #checkov:skip=CKV_AZURE_229:Zone redundancy is not offered on Basic and would not change any result here.
  count = var.comparison_database ? 1 : 0

  name                 = "RefusalDb"
  server_id            = azurerm_mssql_server.comparison.id
  sku_name             = "Basic"
  max_size_gb          = 2
  storage_account_type = "Local"
  tags                 = local.tags
}

resource "azurerm_mssql_firewall_rule" "runner" {
  count = var.runner_ip == "" ? 0 : 1

  name             = "runner"
  server_id        = azurerm_mssql_server.comparison.id
  start_ip_address = var.runner_ip
  end_ip_address   = var.runner_ip
}
