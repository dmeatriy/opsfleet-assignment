terraform {
  required_version = ">= 1.8.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.59"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.1"
    }
  }
}

variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "cluster_name" {
  type    = string
  default = "opsfleet-poc"
}

variable "karpenter_version" {
  type    = string
  default = "1.15.4"
}

variable "ami_alias" {
  description = "Amazon Linux 2023 alias for Karpenter nodes. Pin a release to hold AMI selection fixed."
  type        = string
  default     = "al2023@v20261204"
}

provider "aws" {
  region = var.region
}

data "aws_eks_cluster" "poc" {
  name = var.cluster_name
}

provider "helm" {
  kubernetes = {
    host                   = data.aws_eks_cluster.poc.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.poc.certificate_authority[0].data)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--region", var.region, "--cluster-name", var.cluster_name]
    }
  }
}

module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.30.2"

  cluster_name                    = data.aws_eks_cluster.poc.name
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
      clusterName       = data.aws_eks_cluster.poc.name
      clusterEndpoint   = data.aws_eks_cluster.poc.endpoint
      interruptionQueue = module.karpenter.queue_name
    }
  })]

  depends_on = [module.karpenter]
}

resource "helm_release" "node_pools" {
  name      = "karpenter-pools"
  namespace = module.karpenter.namespace
  chart     = "${path.module}/node-pools"
  atomic    = true

  values = [yamlencode({
    discoveryTag    = var.cluster_name
    instanceProfile = module.karpenter.instance_profile_name
    amiAlias        = var.ami_alias
  })]

  depends_on = [helm_release.karpenter]
}
