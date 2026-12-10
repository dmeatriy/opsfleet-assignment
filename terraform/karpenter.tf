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
  version   = yamldecode(file("${path.module}/charts/node-pools/Chart.yaml")).version
  atomic    = true
  timeout   = 600

  values = [yamlencode({
    discoveryTag    = var.cluster_name
    instanceProfile = module.karpenter.instance_profile_name
    amiAlias        = var.ami_alias
    kubectlVersion  = "v${var.kubernetes_version}.0"
  })]

  depends_on = [helm_release.karpenter]
}
