variable "aws_region" {
  description = "AWS region for all resources"
  type        = string
  default     = "us-east-1"
}

variable "project" {
  description = "Short project name used to prefix resource names"
  type        = string
  default     = "devsecops-final"
}

variable "node_instance_type" {
  description = "EC2 instance type for the EKS node group"
  type        = string
  default     = "t3.large" # ADR-0001, ADR-0015: room for Argo CD, the app and the monitoring stack
}

variable "cd_role_arn" {
  description = "ARN of the CD IAM role (output from infra/bootstrap) — granted EKS access-entry"
  type        = string
}

variable "ci_role_arn" {
  description = "ARN of the read-only CI plan role (output from infra/bootstrap) — granted view-only EKS access. Null skips the access entry."
  type        = string
  default     = null
}

variable "monitoring_revision" {
  description = "Git revision the monitoring Applications read. Set to a branch to test before merge."
  type        = string
  default     = "HEAD"
}
