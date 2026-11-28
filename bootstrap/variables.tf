variable "location" {
  description = "Region for the lab."
  type        = string
  default     = "eastus2"
}

variable "github_repository" {
  description = "owner/repo that federates into this subscription."
  type        = string
  default     = "zuqdah/the-restore-left-things-behind"
}

variable "github_repository_owner_id" {
  description = "Numeric owner ID. GitHub's token carries immutable IDs, not names."
  type        = number
}

variable "github_repository_id" {
  description = "Numeric repository ID."
  type        = number
}

variable "github_environment" {
  description = "GitHub environment the Azure jobs run in."
  type        = string
  default     = "lab"
}
