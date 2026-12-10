variable "karpenter_version" {
  type    = string
  default = "1.15.4"
}

variable "ami_alias" {
  description = "Amazon Linux 2023 alias for Karpenter nodes. Pin a release to hold AMI selection fixed."
  type        = string
  default     = "al2023@v20261204"
}

provider "helm" {
  kubernetes = {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--region", var.region, "--cluster-name", module.eks.cluster_name]
    }
  }
}

module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.30.2"

  cluster_name                    = module.eks.cluster_name
  enable_inline_policy            = true
  create_pod_identity_association = true
  create_instance_profile         = true

  tags = {
    Project     = "opsfleet-assignment"
    Environment = var.cluster_name
  }
}

resource "helm_release" "karpenter" {
  name       = "karpenter"
  namespace  = module.karpenter.namespace
  repository = "oci://public.ecr.aws/karpenter"
  chart      = "karpenter"
  version    = var.karpenter_version
  atomic     = true

  values = [yamlencode({
    replicas  = 1
    dnsPolicy = "Default"
    nodeSelector = {
      "karpenter.sh/controller" = "true"
    }
    settings = {
      clusterName       = module.eks.cluster_name
      clusterEndpoint   = module.eks.cluster_endpoint
      interruptionQueue = module.karpenter.queue_name
    }
  })]

  depends_on = [module.eks, module.karpenter]
}

resource "helm_release" "node_pools" {
  name      = "karpenter-pools"
  namespace = module.karpenter.namespace
  chart     = "${path.module}/charts/node-pools"
  atomic    = true

  values = [yamlencode({
    discoveryTag    = var.cluster_name
    instanceProfile = module.karpenter.instance_profile_name
    amiAlias        = var.ami_alias
  })]

  depends_on = [helm_release.karpenter]
}
