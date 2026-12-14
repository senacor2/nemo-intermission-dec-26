# IRSA roles. Module path in terraform-aws-modules/iam v6 is modules/iam-role-for-service-accounts
# (v5 called it iam-role-for-service-accounts-eks).
# https://registry.terraform.io/modules/terraform-aws-modules/iam/aws/6.12.0/submodules/iam-role-for-service-accounts

locals {
  # Helix service accounts get fixed names in values/nemo-helix.yaml.gotmpl so the trust policy can name them
  # The Files service runs in the API pod; the controller and job pods are included
  # because jobs read and write filesets.
  helix_service_accounts = [
    "nemo-helix:nemo-helix-api",
    "nemo-helix:nemo-helix-core-controller",
    "nemo-helix:nemo-helix-jobs",
  ]
}

data "aws_iam_policy_document" "bucket_prefix" {
  for_each = toset(["helix", "mlflow"])

  statement {
    sid = "ObjectsUnderPrefix"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:AbortMultipartUpload",
      "s3:ListMultipartUploadParts",
    ]
    resources = ["${aws_s3_bucket.data.arn}/${each.key}/*"]
  }

  statement {
    sid       = "ListPrefix"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.data.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${each.key}/*", each.key, "${each.key}/"]
    }
  }

  # HeadBucket (the Helix files service calls it at startup to validate storage) needs s3:ListBucket but sends
  # no s3:prefix, so ListPrefix never matches it. This also allows listing the whole bucket without a prefix:
  # key names become visible, object contents stay limited to the prefix above.
  statement {
    sid       = "HeadBucket"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.data.arn]

    condition {
      test     = "Null"
      variable = "s3:prefix"
      values   = ["true"]
    }
  }

  statement {
    sid       = "BucketLocation"
    actions   = ["s3:GetBucketLocation", "s3:ListBucketMultipartUploads"]
    resources = [aws_s3_bucket.data.arn]
  }
}

resource "aws_iam_policy" "bucket_prefix" {
  for_each = data.aws_iam_policy_document.bucket_prefix

  name        = "${var.name}-${each.key}-s3"
  description = "Read/write ${each.key}/ in ${aws_s3_bucket.data.bucket}"
  policy      = each.value.json
}

module "helix_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts"
  version = "6.12.0"

  name            = "${var.name}-files"
  use_name_prefix = false

  policies = {
    s3 = aws_iam_policy.bucket_prefix["helix"].arn
  }

  oidc_providers = {
    eks = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = local.helix_service_accounts
    }
  }
}

module "mlflow_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts"
  version = "6.12.0"

  name            = "${var.name}-mlflow"
  use_name_prefix = false

  policies = {
    s3 = aws_iam_policy.bucket_prefix["mlflow"].arn
  }

  oidc_providers = {
    eks = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["mlflow:mlflow"]
    }
  }
}

module "ebs_csi_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts"
  version = "6.12.0"

  name            = "${var.name}-ebs-csi"
  use_name_prefix = false

  attach_ebs_csi_policy = true

  oidc_providers = {
    eks = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["kube-system:ebs-csi-controller-sa"]
    }
  }
}

module "efs_csi_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts"
  version = "6.12.0"

  name            = "${var.name}-efs-csi"
  use_name_prefix = false

  attach_efs_csi_policy = true

  oidc_providers = {
    eks = {
      provider_arn = module.eks.oidc_provider_arn
      namespace_service_accounts = [
        "kube-system:efs-csi-controller-sa",
        "kube-system:efs-csi-node-sa",
      ]
    }
  }
}
