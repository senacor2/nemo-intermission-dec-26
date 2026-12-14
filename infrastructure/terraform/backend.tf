terraform {
  # Bucket and region come from infrastructure/.generated/backend.hcl, written by
  # `make bootstrap` and passed with `terraform init -backend-config=...`.
  backend "s3" {
    key          = "nemo-helix/terraform.tfstate"
    use_lockfile = true
    encrypt      = true
  }
}
