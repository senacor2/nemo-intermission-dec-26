data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  # The EKS control plane uses the region's first two AZs (local.control_plane_subnet_ids in eks.tf). All node
  # groups, the EFS mount target and EBS volumes use one AZ, var.node_az, which may be any AZ of the region (GPU
  # capacity moves around); if it is not one of the first two, it gets a third private subnet. The node AZ always
  # comes last, so changing it never renumbers the control-plane subnets.
  control_plane_azs = slice(data.aws_availability_zones.available.names, 0, 2)
  node_az           = var.node_az == "" ? local.control_plane_azs[0] : var.node_az
  azs               = distinct(concat(local.control_plane_azs, [local.node_az]))
  node_subnet_index = index(local.azs, local.node_az)

  # Private /19s: 0 and 1 for the first two AZs. A node AZ outside them gets a /19 of its own, picked by its
  # position in the region, so switching node_az gives a different CIDR: the node groups are create-before-destroy,
  # which makes Terraform create the new third subnet before deleting the old one, and equal CIDRs would collide.
  # Slot 4 (10.40.128.0/19) holds the public /24s.
  az_position      = index(data.aws_availability_zones.available.names, local.node_az)
  extra_cidr_slots = [2, 3, 5, 6, 7]
  private_subnets = concat(
    [for i in [0, 1] : cidrsubnet("10.40.0.0/16", 3, i)],
    local.node_subnet_index == 2 ? [cidrsubnet("10.40.0.0/16", 3, local.extra_cidr_slots[local.az_position - 2])] : []
  )
}

# https://registry.terraform.io/modules/terraform-aws-modules/vpc/aws/6.9.0
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = var.name
  cidr = "10.40.0.0/16"
  azs  = local.azs

  # See local.private_subnets. Two public subnets are enough for the single NAT gateway.
  private_subnets = local.private_subnets
  public_subnets  = ["10.40.128.0/24", "10.40.129.0/24"]

  enable_nat_gateway   = true
  single_nat_gateway   = true
  enable_dns_hostnames = true
  enable_dns_support   = true

  # Tagged for EKS even though no load balancers are planned (access is port-forward only).
  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
  }
}
