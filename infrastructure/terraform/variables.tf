variable "name" {
  description = "Name prefix for all resources; also the EKS cluster name."
  type        = string
  default     = "nemo-helix"
}

variable "region" {
  description = "AWS region."
  type        = string
  default     = "us-east-1"
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version."
  type        = string
}

variable "node_az" {
  description = "AZ that all node groups, the EFS mount target and EBS volumes use, e.g. us-east-1d. Any AZ of the region that offers the GPU instance type; empty means the region's first AZ."
  type        = string
  default     = ""

  validation {
    condition     = var.node_az == "" || contains(data.aws_availability_zones.available.names, var.node_az)
    error_message = "node_az must be an available AZ of the configured region (or empty for the first AZ)."
  }
}

variable "allowed_cidrs" {
  description = "Public IPs of the team (/32 each) allowed to reach the EKS public API endpoint."
  type        = list(string)

  validation {
    condition     = length(var.allowed_cidrs) > 0 && alltrue([for c in var.allowed_cidrs : can(cidrhost(c, 0))])
    error_message = "allowed_cidrs must be a non-empty list of valid CIDRs."
  }

  validation {
    condition     = !contains(var.allowed_cidrs, "0.0.0.0/0")
    error_message = "0.0.0.0/0 is not allowed; list the team's public IPs instead."
  }
}

variable "admin_principals" {
  description = "IAM role/user ARNs (ideally SSO roles) that get an EKS access entry with cluster admin."
  type        = list(string)
}

variable "train_node_count" {
  description = "GPU nodes in ng-train: 1 normally, 0 to run with only the serving GPU node (training jobs cannot run then). The EKS module ignores later changes to the desired size, so after raising this from 0 to 1 also run: aws eks update-nodegroup-config --cluster-name <name> --nodegroup-name <ng-train-...> --scaling-config minSize=1,maxSize=1,desiredSize=1 (see the infrastructure README)."
  type        = number
  default     = 1

  validation {
    condition     = contains([0, 1], var.train_node_count)
    error_message = "train_node_count must be 0 or 1."
  }
}

variable "gpu_instance_type" {
  description = "Instance type of the two GPU node groups (one GPU each, at most 8 vCPU each for a 16 vCPU G/VT quota). g6e.2xlarge (L40S, 48 GB) since 2026-12-14: g7e.2xlarge (96 GB) had no capacity in eu-central-1 or us-east-1."
  type        = string
  default     = "g6e.2xlarge"
}

variable "system_instance_type" {
  description = "Instance type of the system node group."
  type        = string
  default     = "m7i.2xlarge"
}

variable "gpu_root_volume_gb" {
  description = "Root volume size (gp3) of the GPU nodes, for container images."
  type        = number
  default     = 250
}

variable "use_placement_group" {
  description = "Put both GPU node groups into one cluster placement group. Drop it if node creation fails for capacity reasons."
  type        = bool
  default     = false
}

variable "keep_efs" {
  description = "Documents intent only: teardown.sh removes the EFS file system from state instead of destroying it when true."
  type        = bool
  default     = false
}
