module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version
  upgrade_policy     = { support_type = "STANDARD" }

  # Keep the cleanup dependency while retaining a known VPC ID on existing stacks.
  vpc_id                                   = terraform_data.vpc_cleanup.input.vpc_id
  subnet_ids                               = module.vpc.private_subnets
  endpoint_private_access                  = true
  endpoint_public_access                   = true
  endpoint_public_access_cidrs             = var.api_cidrs
  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = true
  enable_irsa                              = false

  # EKS uses AWS-owned envelope encryption for Kubernetes API data.
  encryption_config = null

  cloudwatch_log_group_retention_in_days = 7
  addons = {
    coredns                = {}
    kube-proxy             = {}
    vpc-cni                = { before_compute = true }
    eks-pod-identity-agent = { before_compute = true }
  }

  eks_managed_node_groups = {
    system = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = ["m6i.large", "m7i.large"]
      capacity_type  = "ON_DEMAND"
      min_size       = 1
      max_size       = 1
      desired_size   = 1
      labels         = { "karpenter.sh/controller" = "true" }
    }
  }

  node_security_group_tags = local.discovery_tags
  tags                     = local.tags
}
