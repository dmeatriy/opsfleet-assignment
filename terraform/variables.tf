variable "region" {
  description = "AWS region for the proof of concept."
  type        = string
  default     = "eu-central-1"
}

variable "cluster_name" {
  description = "EKS cluster name and discovery tag for this environment."
  type        = string
  default     = "opsfleet-poc"
}

variable "kubernetes_version" {
  description = "Kubernetes minor version for the EKS control plane."
  type        = string
  default     = "1.37"
}

variable "api_cidrs" {
  description = "IPv4 CIDRs allowed to reach the public EKS API endpoint."
  type        = list(string)

  validation {
    condition     = length(var.api_cidrs) > 0 && alltrue([for cidr in var.api_cidrs : try(cidrnetmask(cidr) != "0.0.0.0", false)])
    error_message = "Specify at least one restricted IPv4 CIDR for the EKS API."
  }
}

variable "karpenter_version" {
  description = "Version of the Karpenter OCI Helm chart."
  type        = string
  default     = "1.15.4"
}

variable "ami_alias" {
  description = "Amazon Linux 2023 alias for Karpenter nodes. Pin a release to hold AMI selection fixed."
  type        = string
  default     = "al2023@v20261204"
}
