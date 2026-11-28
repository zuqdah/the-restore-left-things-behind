variable "resource_group_name" {
  description = "The lab resource group, created by bootstrap and kept between runs."
  type        = string
  default     = "rg-sqlmi-lab"
}

variable "location" {
  description = "Region for every resource. Azure SQL refuses new servers in some regions per subscription; check the capabilities API before changing it."
  type        = string
  default     = "centralus"
}

variable "prefix" {
  description = "Short name used in every resource name."
  type        = string
  default     = "sqlmi"
}

variable "deployer_name" {
  description = "Display name of the deploy identity; it becomes the Entra administrator's login name on the SQL Database server."
  type        = string
}

variable "runner_ip" {
  description = "Public address of the runner during a drill. Empty means no inbound rule exists -- the state between drills."
  type        = string
  default     = ""

  validation {
    condition     = var.runner_ip == "" || can(cidrhost("${var.runner_ip}/32", 0))
    error_message = "runner_ip must be empty or a single IPv4 address."
  }
}

variable "comparison_database" {
  description = "Whether the Azure SQL Database used for the comparison exists. It bills by the hour, so it exists only during a drill."
  type        = bool
  default     = false
}
