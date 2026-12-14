output "state_bucket" {
  description = "Name of the Terraform state bucket for the main stack."
  value       = aws_s3_bucket.state.bucket
}

output "region" {
  description = "Region of the state bucket."
  value       = var.region
}
