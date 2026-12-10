locals {
  azs = slice(data.aws_availability_zones.available.names, 0, 2)
  tags = {
    Project     = "opsfleet-assignment"
    Environment = var.cluster_name
  }
  discovery_tags = { "karpenter.sh/discovery" = var.cluster_name }
}
