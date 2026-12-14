data "aws_caller_identity" "current" {}

locals {
  # Region in the name: S3 names are global, and a deleted name can take a while to become usable in another region.
  data_bucket_name = "${var.name}-data-${data.aws_caller_identity.current.account_id}-${var.region}"
}

################################################################################
# EFS: RWX jobs storage for NeMo Helix (storage class efs-sc)
################################################################################

resource "aws_efs_file_system" "jobs" {
  creation_token   = "${var.name}-jobs"
  encrypted        = true
  performance_mode = "generalPurpose"
  throughput_mode  = "elastic"

  tags = {
    Name = "${var.name}-jobs"
  }
}

resource "aws_security_group" "efs" {
  name_prefix = "${var.name}-efs-"
  description = "NFS from the EKS nodes to EFS"
  vpc_id      = module.vpc.vpc_id

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "efs_nfs_from_nodes" {
  security_group_id            = aws_security_group.efs.id
  description                  = "NFS from EKS nodes"
  ip_protocol                  = "tcp"
  from_port                    = 2049
  to_port                      = 2049
  referenced_security_group_id = module.eks.node_security_group_id
}

resource "aws_efs_mount_target" "jobs" {
  file_system_id  = aws_efs_file_system.jobs.id
  subnet_id       = module.vpc.private_subnets[local.node_subnet_index]
  security_groups = [aws_security_group.efs.id]
}

################################################################################
# Application bucket: Helix files (helix/) and MLflow artifacts (mlflow/).
# prevent_destroy: teardown.sh removes it from state before `terraform destroy`.
################################################################################

resource "aws_s3_bucket" "data" {
  bucket = local.data_bucket_name

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "data" {
  bucket = aws_s3_bucket.data.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "data" {
  bucket = aws_s3_bucket.data.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "data" {
  bucket = aws_s3_bucket.data.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "data" {
  bucket = aws_s3_bucket.data.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

data "aws_iam_policy_document" "data_deny_insecure_transport" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.data.arn,
      "${aws_s3_bucket.data.arn}/*",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "data" {
  bucket = aws_s3_bucket.data.id
  policy = data.aws_iam_policy_document.data_deny_insecure_transport.json

  depends_on = [aws_s3_bucket_public_access_block.data]
}
