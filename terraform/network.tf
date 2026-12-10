data "aws_availability_zones" "available" {
  state = "available"

  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name            = var.cluster_name
  cidr            = "10.42.0.0/16"
  azs             = local.azs
  private_subnets = ["10.42.0.0/20", "10.42.16.0/20"]
  public_subnets  = ["10.42.240.0/24", "10.42.241.0/24"]

  enable_nat_gateway  = true
  single_nat_gateway  = true
  private_subnet_tags = local.discovery_tags
  tags                = local.tags
}
