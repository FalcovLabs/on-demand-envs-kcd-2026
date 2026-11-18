provider "aws" {
  region = var.region

  # Makes every resource of this cluster easy to find in the AWS console and
  # in Cost Explorer.
  default_tags {
    tags = {
      Project = "on-demand-dev-envs"
      Cluster = var.cluster_name
    }
  }
}

# Everything installed in the cluster goes through Helm, because the Helm
# provider can plan before the cluster exists. The kubectl and kubernetes
# providers can't, so a fresh make up would fail at the plan step.
provider "helm" {
  kubernetes = {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
    # The token comes from the AWS CLI, so it uses the same AWS_PROFILE as
    # everything else.
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.region]
    }
  }
}
