# Re-adopt what teardown.sh keeps (the app bucket and, with keep_efs = true, EFS) on the next apply.
# `make tf-import-kept` writes kept.auto.tfvars with whatever of them exists in AWS. Import blocks are part of the
# plan, unlike `terraform import`, which fails on this config while the cluster does not exist yet ("Invalid count
# argument" in the EKS node group module). An import block for a resource that is already in state does nothing.
# teardown.sh passes empty values to `terraform destroy`, so a destroy never imports the kept resources.

variable "kept_data_bucket" {
  description = "Name of the existing app bucket to import; empty for none. Written by `make tf-import-kept`."
  type        = string
  default     = ""
}

variable "kept_efs_id" {
  description = "ID of the existing EFS file system to import; empty for none. Written by `make tf-import-kept`."
  type        = string
  default     = ""
}

locals {
  kept_bucket = var.kept_data_bucket == "" ? toset([]) : toset([var.kept_data_bucket])
  kept_efs    = var.kept_efs_id == "" ? toset([]) : toset([var.kept_efs_id])
}

import {
  for_each = local.kept_bucket
  to       = aws_s3_bucket.data
  id       = each.value
}

import {
  for_each = local.kept_bucket
  to       = aws_s3_bucket_versioning.data
  id       = each.value
}

import {
  for_each = local.kept_bucket
  to       = aws_s3_bucket_server_side_encryption_configuration.data
  id       = each.value
}

import {
  for_each = local.kept_bucket
  to       = aws_s3_bucket_public_access_block.data
  id       = each.value
}

import {
  for_each = local.kept_bucket
  to       = aws_s3_bucket_ownership_controls.data
  id       = each.value
}

import {
  for_each = local.kept_bucket
  to       = aws_s3_bucket_policy.data
  id       = each.value
}

import {
  for_each = local.kept_efs
  to       = aws_efs_file_system.jobs
  id       = each.value
}
