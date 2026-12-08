# Values with no default are account- or owner-specific and must be passed in
# (tfvars file kept out of Git, or -var / TF_VAR_* in CI).

variable "region" {
  description = "AWS region, e.g. eu-west-1"
  type        = string
}

variable "github_repo" {
  description = "GitHub repository allowed to assume the CI roles, as owner/name"
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repo))
    error_message = "github_repo must look like owner/name."
  }
}

variable "api_allowed_cidrs" {
  description = "CIDRs allowed to reach the public EKS API endpoint (e.g. VPN egress IP/32)"
  type        = list(string)

  # An open API endpoint is the most common EKS misconfiguration: refuse it outright.
  validation {
    condition     = length(var.api_allowed_cidrs) > 0 && !contains(var.api_allowed_cidrs, "0.0.0.0/0")
    error_message = "Give at least one CIDR, and not 0.0.0.0/0."
  }
}

variable "state_bucket_name" {
  description = "State bucket made by infra/bootstrap; the plan role may read only this stack's state in it"
  type        = string
}

variable "codeconnection_arn" {
  description = "AWS CodeConnections connection to GitHub, created and authorized once in the console (used by the CI runner)"
  type        = string
}

variable "runner_actor_ids" {
  description = "Numeric GitHub account IDs whose jobs may start the CI runner (gh api user -q .id)"
  type        = list(string)

  validation {
    condition = length(var.runner_actor_ids) > 0 && alltrue([
      for id in var.runner_actor_ids : can(regex("^[0-9]+$", id))
    ])
    error_message = "runner_actor_ids needs at least one numeric GitHub account ID."
  }
}

variable "project" {
  description = "Name prefix and Project tag for all resources"
  type        = string
  default     = "takehome"
}

variable "cluster_name" {
  description = "EKS cluster name"
  type        = string
  default     = "takehome-eks"
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version"
  type        = string
  default     = "1.34"
}

variable "vpc_cidr" {
  description = "VPC address range; split into /20 subnets"
  type        = string
  default     = "10.0.0.0/16"
}

variable "node_instance_type" {
  description = "Instance type of the managed node group"
  type        = string
  default     = "t3.medium" # 2 vCPU / 4 GiB: smallest size that fits system pods + app comfortably
}

variable "ecr_repository_name" {
  description = "ECR repository for the app image"
  type        = string
  default     = "takehome-api"
}

variable "app_namespace" {
  description = "Kubernetes namespace of the app (CI deploy access and Pod Identity are scoped to it)"
  type        = string
  default     = "app"
}

variable "app_service_account" {
  description = "Kubernetes service account of the app, bound to the Pod Identity role"
  type        = string
  default     = "app"
}

variable "cluster_admin_principal_arns" {
  description = "IAM role/user ARNs given cluster-admin through EKS access entries"
  type        = list(string)
  default     = []
}

variable "budget_email" {
  description = "Email for budget alerts; empty string skips the budget"
  type        = string
  default     = ""
  sensitive   = true # hidden in plan output
}

variable "budget_limit_usd" {
  description = "Monthly budget limit in USD"
  type        = number
  default     = 150
}
