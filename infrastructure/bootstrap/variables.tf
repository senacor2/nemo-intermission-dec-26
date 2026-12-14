variable "region" {
  description = "AWS region for the state bucket."
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Name prefix. The bucket is named <name>-tfstate-<account_id>."
  type        = string
  default     = "nemo-helix"
}
