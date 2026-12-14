terraform {
  # Exact pin (spec section 4). The main stack's S3 native locking needs >= 1.10.
  required_version = "1.17.3"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.75.0"
    }
  }

  # Local state on purpose: this stack only creates the bucket that holds the
  # main stack's state. The state file is gitignored; losing it is harmless
  # (the bucket is protected by prevent_destroy and can be imported).
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = var.name
      ManagedBy = "terraform"
      Stack     = "bootstrap"
    }
  }
}
