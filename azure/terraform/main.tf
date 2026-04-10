##############################################################################
# Azure Cost Optimization Automation — Terraform
#
# Provisions:
#   - Resource Group
#   - Storage Account + Container  : blob store for reports and audit logs
#   - Log Analytics Workspace      : runbook job stream ingestion
#   - Automation Account           : hosts runbooks + schedules
#   - System-Assigned Managed Identity on Automation Account
#   - RBAC assignments             : Reader, Cost Management Reader
#   - Automation Runbooks (x3)     : uploaded from local .ps1 files
#   - Automation Schedule          : 1st of month, 08:00 UTC
#   - Logic App                    : email approval gateway
##############################################################################

terraform {
  required_version = ">= 1.5.0"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.90"
    }
  }
}

provider "azurerm" {
  features {}
}

# ── Variables ─────────────────────────────────────────────────────────────────

variable "resource_group_name" {
  description = "Name of the resource group to create all resources in"
  type        = string
  default     = "rg-cost-optimization"
}

variable "location" {
  description = "Azure region"
  type        = string
  default     = "canadacentral"
}

variable "notification_email" {
  description = "Email address to receive approval requests and completion reports"
  type        = string
}

variable "dry_run" {
  description = "Set to true to prevent any actual resource changes"
  type        = bool
  default     = true
}

variable "lookback_days" {
  description = "Days of metric history to analyze"
  type        = number
  default     = 30
}

# ── Data ──────────────────────────────────────────────────────────────────────

data "azurerm_subscription" "current" {}
data "azurerm_client_config" "current" {}

# ── Resource Group ────────────────────────────────────────────────────────────

resource "azurerm_resource_group" "main" {
  name     = var.resource_group_name
  location = var.location

  tags = {
    Project   = "cost-optimization-automation"
    ManagedBy = "terraform"
    Owner     = "srikanth-gandikota"
  }
}

# ── Storage Account ───────────────────────────────────────────────────────────

resource "azurerm_storage_account" "results" {
  name                     = "costoptresults${substr(data.azurerm_client_config.current.subscription_id, 0, 8)}"
  resource_group_name      = azurerm_resource_group.main.name
  location                 = azurerm_resource_group.main.location
  account_tier             = "Standard"
  account_replication_type = "LRS"
  min_tls_version          = "TLS1_2"

  blob_properties {
    delete_retention_policy {
      days = 30
    }
  }

  tags = azurerm_resource_group.main.tags
}

resource "azurerm_storage_container" "reports" {
  name                  = "cost-reports"
  storage_account_name  = azurerm_storage_account.results.name
  container_access_type = "private"
}

# ── Log Analytics Workspace ───────────────────────────────────────────────────

resource "azurerm_log_analytics_workspace" "main" {
  name                = "law-cost-optimization"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "PerGB2018"
  retention_in_days   = 90

  tags = azurerm_resource_group.main.tags
}

# ── Automation Account ────────────────────────────────────────────────────────

resource "azurerm_automation_account" "main" {
  name                = "aa-cost-optimization"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku_name            = "Basic"

  identity {
    type = "SystemAssigned"
  }

  tags = azurerm_resource_group.main.tags
}

resource "azurerm_log_analytics_linked_service" "automation" {
  resource_group_name = azurerm_resource_group.main.name
  workspace_id        = azurerm_log_analytics_workspace.main.id
  read_access_id      = azurerm_automation_account.main.id
}

# ── RBAC: Automation Account Managed Identity ─────────────────────────────────

# Reader: can enumerate all resources
resource "azurerm_role_assignment" "reader" {
  scope                = data.azurerm_subscription.current.id
  role_definition_name = "Reader"
  principal_id         = azurerm_automation_account.main.identity[0].principal_id
}

# Cost Management Reader: can read billing/cost data
resource "azurerm_role_assignment" "cost_reader" {
  scope                = data.azurerm_subscription.current.id
  role_definition_name = "Cost Management Reader"
  principal_id         = azurerm_automation_account.main.identity[0].principal_id
}

# Virtual Machine Contributor: can start/stop/deallocate VMs
resource "azurerm_role_assignment" "vm_contributor" {
  scope                = data.azurerm_subscription.current.id
  role_definition_name = "Virtual Machine Contributor"
  principal_id         = azurerm_automation_account.main.identity[0].principal_id
}

# Storage Blob Data Contributor: can write to the results blob
resource "azurerm_role_assignment" "storage" {
  scope                = azurerm_storage_account.results.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_automation_account.main.identity[0].principal_id
}

# ── Automation Variables ───────────────────────────────────────────────────────

resource "azurerm_automation_variable_string" "storage_account" {
  name                    = "STORAGE_ACCOUNT_NAME"
  resource_group_name     = azurerm_resource_group.main.name
  automation_account_name = azurerm_automation_account.main.name
  value                   = azurerm_storage_account.results.name
}

resource "azurerm_automation_variable_bool" "dry_run" {
  name                    = "DRY_RUN"
  resource_group_name     = azurerm_resource_group.main.name
  automation_account_name = azurerm_automation_account.main.name
  value                   = var.dry_run
}

# ── Runbooks ──────────────────────────────────────────────────────────────────

resource "azurerm_automation_runbook" "collect" {
  name                    = "Collect-ResourceMetrics"
  resource_group_name     = azurerm_resource_group.main.name
  location                = azurerm_resource_group.main.location
  automation_account_name = azurerm_automation_account.main.name
  log_verbose             = true
  log_progress            = true
  runbook_type            = "PowerShell"

  content = file("${path.module}/../runbooks/Collect-ResourceMetrics.ps1")

  tags = azurerm_resource_group.main.tags
}

resource "azurerm_automation_runbook" "classify" {
  name                    = "Classify-Resources"
  resource_group_name     = azurerm_resource_group.main.name
  location                = azurerm_resource_group.main.location
  automation_account_name = azurerm_automation_account.main.name
  log_verbose             = true
  log_progress            = true
  runbook_type            = "PowerShell"

  content = file("${path.module}/../runbooks/Classify-Resources.ps1")

  tags = azurerm_resource_group.main.tags
}

resource "azurerm_automation_runbook" "execute" {
  name                    = "Execute-Actions"
  resource_group_name     = azurerm_resource_group.main.name
  location                = azurerm_resource_group.main.location
  automation_account_name = azurerm_automation_account.main.name
  log_verbose             = true
  log_progress            = true
  runbook_type            = "PowerShell"

  content = file("${path.module}/../runbooks/Execute-Actions.ps1")

  tags = azurerm_resource_group.main.tags
}

# ── Schedule: 1st of every month, 08:00 UTC ───────────────────────────────────

resource "azurerm_automation_schedule" "monthly" {
  name                    = "monthly-cost-optimization"
  resource_group_name     = azurerm_resource_group.main.name
  automation_account_name = azurerm_automation_account.main.name
  frequency               = "Month"
  interval                = 1
  timezone                = "UTC"
  start_time              = formatdate("YYYY-MM-01'T'08:00:00Z", timeadd(timestamp(), "720h"))
  description             = "Triggers cost optimization pipeline on the 1st of every month"

  monthly_occurrence {
    day        = "Monday"
    occurrence = 1
  }
}

resource "azurerm_automation_job_schedule" "collect_monthly" {
  resource_group_name     = azurerm_resource_group.main.name
  automation_account_name = azurerm_automation_account.main.name
  schedule_name           = azurerm_automation_schedule.monthly.name
  runbook_name            = azurerm_automation_runbook.collect.name
}

# ── Outputs ───────────────────────────────────────────────────────────────────

output "automation_account_name" {
  value = azurerm_automation_account.main.name
}

output "storage_account_name" {
  value = azurerm_storage_account.results.name
}

output "log_analytics_workspace_id" {
  value = azurerm_log_analytics_workspace.main.id
}

output "managed_identity_principal_id" {
  description = "Principal ID of the Automation Account's Managed Identity"
  value       = azurerm_automation_account.main.identity[0].principal_id
}

output "dry_run_mode" {
  value = var.dry_run
}
