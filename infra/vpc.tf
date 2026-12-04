# Only the first two AZs: enough for high availability, half the subnets of three.
data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, 2)
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.9"

  name = var.project
  cidr = var.vpc_cidr
  azs  = local.azs

  # /20 per subnet (4 096 IPs): the VPC CNI gives every pod a VPC IP, so leave room.
  private_subnets = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, i)]
  public_subnets  = [for i, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, i + 8)]

  # Nodes live in private subnets and reach the internet (ECR, AWS APIs) through NAT.
  # One NAT gateway instead of one per AZ: about half the cost, but egress stops if its AZ fails.
  enable_nat_gateway = true
  single_nat_gateway = true

  enable_dns_hostnames = true # required by EKS private endpoint and nodes
  enable_dns_support   = true

  # Tags the AWS Load Balancer Controller uses to pick subnets.
  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1 # internet-facing load balancers
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = 1 # internal load balancers
  }

  # Flow logs record accepted/rejected traffic: needed for incident investigation.
  enable_flow_log                                 = true
  create_flow_log_cloudwatch_log_group            = true
  create_flow_log_cloudwatch_iam_role             = true
  flow_log_max_aggregation_interval               = 60
  flow_log_cloudwatch_log_group_retention_in_days = 30
  flow_log_cloudwatch_log_group_kms_key_id        = aws_kms_key.main.arn
}
