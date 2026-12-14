# Names are fixed: `make outputs` flattens them into infrastructure/.generated/outputs.yaml,
# which Helmfile and the manifest templates read.

output "cluster_name" {
  value = module.eks.cluster_name
}

output "region" {
  value = var.region
}

output "account_id" {
  value = data.aws_caller_identity.current.account_id
}

output "data_bucket" {
  value = aws_s3_bucket.data.bucket
}

output "efs_id" {
  value = aws_efs_file_system.jobs.id
}

output "helix_irsa_role_arn" {
  value = module.helix_irsa.arn
}

output "mlflow_irsa_role_arn" {
  value = module.mlflow_irsa.arn
}

output "node_az" {
  value = local.node_az
}
