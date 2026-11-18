data "aws_availability_zones" "available" {
  # Local Zones and Wavelength Zones need an opt-in and don't support EKS.
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  vpc_cidr = "10.0.0.0/16"
  azs      = slice(data.aws_availability_zones.available.names, 0, 3)
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.7.3"

  name = var.cluster_name
  cidr = local.vpc_cidr
  azs  = local.azs

  # Large private subnets (/19), because Cilium gives every pod an address
  # from its node's subnet.
  private_subnets = [for i, az in local.azs : cidrsubnet(local.vpc_cidr, 3, i)]
  public_subnets  = [for i, az in local.azs : cidrsubnet(local.vpc_cidr, 8, 96 + i)]

  # One NAT gateway instead of one per zone. It is cheaper, and losing
  # internet access when one zone fails is acceptable for dev environments.
  enable_nat_gateway = true
  single_nat_gateway = true

  # EKS places internet-facing load balancers, such as the Gateway's, in
  # subnets with this tag.
  public_subnet_tags = {
    "kubernetes.io/role/elb" = 1
  }

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = 1
    # Karpenter launches nodes in subnets with this tag.
    "karpenter.sh/discovery" = var.cluster_name
  }
}
