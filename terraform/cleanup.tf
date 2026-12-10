data "aws_caller_identity" "cleanup" {}

resource "terraform_data" "vpc_cleanup" {
  input = {
    account_id   = data.aws_caller_identity.cleanup.account_id
    region       = var.region
    vpc_id       = module.vpc.vpc_id
    cluster_name = var.cluster_name
    project      = local.tags.Project
  }

  # Keep the NAT gateway and routes until EKS and its nodes have been deleted.
  depends_on = [module.vpc]

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash"]
    working_dir = path.module
    command     = "scripts/cleanup-vpc.sh"
    environment = {
      OPSFLEET_ACCOUNT_ID = self.input.account_id
      OPSFLEET_REGION     = self.input.region
      OPSFLEET_VPC_ID     = self.input.vpc_id
      OPSFLEET_CLUSTER    = self.input.cluster_name
      OPSFLEET_PROJECT    = self.input.project
    }
  }
}
