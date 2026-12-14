locals {
  node_subnet_ids = [module.vpc.private_subnets[local.node_subnet_index]]
  # The control plane stays in the first two AZs, whichever AZ the nodes use (changing them would replace subnets).
  control_plane_subnet_ids = slice(module.vpc.private_subnets, 0, 2)

  # Exact add-on versions: the default version EKS recommends for var.kubernetes_version
  # (data source with most_recent = false), so a plan never drifts to a newer add-on by itself.
  addon_names = ["vpc-cni", "coredns", "kube-proxy", "aws-ebs-csi-driver", "aws-efs-csi-driver"]

  gpu_root_block_device = {
    xvda = {
      device_name = "/dev/xvda"
      ebs = {
        volume_size           = var.gpu_root_volume_gb
        volume_type           = "gp3"
        encrypted             = true
        delete_on_termination = true
      }
    }
  }

  gpu_placement = var.use_placement_group ? { group_name = aws_placement_group.gpu[0].name } : null
}

data "aws_eks_addon_version" "this" {
  for_each = toset(local.addon_names)

  addon_name         = each.key
  kubernetes_version = var.kubernetes_version
  most_recent        = false
}

resource "aws_placement_group" "gpu" {
  count = var.use_placement_group ? 1 : 0

  name     = "${var.name}-gpu"
  strategy = "cluster"
}

# https://registry.terraform.io/modules/terraform-aws-modules/eks/aws/21.30.2
# v21 variable names (name, kubernetes_version, endpoint_public_access_cidrs, addons).
module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"

  name               = var.name
  kubernetes_version = var.kubernetes_version

  vpc_id     = module.vpc.vpc_id
  subnet_ids = local.control_plane_subnet_ids

  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.allowed_cidrs
  endpoint_private_access      = true

  enable_irsa = true

  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = true
  access_entries = {
    for idx, arn in var.admin_principals : "admin-${idx}" => {
      principal_arn = arn
      policy_associations = {
        cluster_admin = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = {
            type = "cluster"
          }
        }
      }
    }
  }

  # IRSA everywhere, no Pod Identity agent.
  addons = {
    vpc-cni = {
      addon_version  = data.aws_eks_addon_version.this["vpc-cni"].version
      most_recent    = false
      before_compute = true
    }
    coredns = {
      addon_version = data.aws_eks_addon_version.this["coredns"].version
      most_recent   = false
      configuration_values = jsonencode({
        nodeSelector = { role = "system" }
      })
    }
    kube-proxy = {
      addon_version = data.aws_eks_addon_version.this["kube-proxy"].version
      most_recent   = false
    }
    aws-ebs-csi-driver = {
      addon_version            = data.aws_eks_addon_version.this["aws-ebs-csi-driver"].version
      most_recent              = false
      service_account_role_arn = module.ebs_csi_irsa.arn
      # Tags every volume with nemo-helix/cluster=<name>, which teardown.sh uses to find leftovers. The add-on
      # (v1.69) no longer accepts controller.k8sTagClusterId and reserves the kubernetes.io prefix for extra tags.
      configuration_values = jsonencode({
        controller = {
          nodeSelector    = { role = "system" }
          extraVolumeTags = { "nemo-helix/cluster" = var.name }
        }
      })
    }
    aws-efs-csi-driver = {
      addon_version            = data.aws_eks_addon_version.this["aws-efs-csi-driver"].version
      most_recent              = false
      service_account_role_arn = module.efs_csi_irsa.arn
      configuration_values = jsonencode({
        controller = { nodeSelector = { role = "system" } }
      })
    }
  }

  # NCCL (multi-node training) uses random ports between the nodes.
  node_security_group_additional_rules = {
    ingress_self_all_nccl = {
      description = "Node to node, all protocols and ports (NCCL over TCP)"
      protocol    = "-1"
      from_port   = 0
      to_port     = 0
      type        = "ingress"
      self        = true
    }
  }

  eks_managed_node_groups = {
    ng-system = {
      name           = "ng-system"
      instance_types = [var.system_instance_type]
      ami_type       = "AL2023_x86_64_STANDARD"
      subnet_ids     = local.node_subnet_ids
      min_size       = 1
      max_size       = 1
      desired_size   = 1

      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = 50
            volume_type           = "gp3"
            encrypted             = true
            delete_on_termination = true
          }
        }
      }

      labels = { role = "system" }
    }

    # GPU nodes: AL2023 NVIDIA AMI ships driver + container toolkit.
    # No taints: Helix offers no tolerations for jobs and deployments (plan Phase 1).
    ng-train = {
      name           = "ng-train"
      instance_types = [var.gpu_instance_type]
      ami_type       = "AL2023_x86_64_NVIDIA"
      subnet_ids     = local.node_subnet_ids
      # 0 while only one GPU is available (var.train_node_count); max stays 1 so it can be scaled up later.
      min_size              = var.train_node_count
      max_size              = 1
      desired_size          = var.train_node_count
      block_device_mappings = local.gpu_root_block_device
      placement             = local.gpu_placement
      labels                = { role = "training" }
    }

    ng-serve = {
      name                  = "ng-serve"
      instance_types        = [var.gpu_instance_type]
      ami_type              = "AL2023_x86_64_NVIDIA"
      subnet_ids            = local.node_subnet_ids
      min_size              = 1
      max_size              = 1
      desired_size          = 1
      block_device_mappings = local.gpu_root_block_device
      placement             = local.gpu_placement
      labels                = { role = "serving" }
    }
  }
}
