terraform {
  # Exact pins (spec section 4). S3 native locking (use_lockfile) needs >= 1.10.
  required_version = "1.17.3"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.75.0"
    }
    # Required by the EKS module (OIDC thumbprint, waits). Pinned here so the lock file is reproducible.
    tls = {
      source  = "hashicorp/tls"
      version = "4.4.2"
    }
    time = {
      source  = "hashicorp/time"
      version = "0.14.2"
    }
    null = {
      source  = "hashicorp/null"
      version = "3.3.2"
    }
    cloudinit = {
      source  = "hashicorp/cloudinit"
      version = "2.4.1"
    }
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = var.name
      ManagedBy = "terraform"
      Stack     = "main"
    }
  }
}
