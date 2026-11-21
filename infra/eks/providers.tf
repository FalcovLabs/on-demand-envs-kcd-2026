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

# What OpenTofu installs in the cluster must plan before the cluster exists,
# or a fresh make up fails at the plan step. Helm releases and the kubernetes
# provider's typed resources (kubernetes_config_map_v1) can. The kubectl
# provider and kubernetes_manifest can't: they need the API server during the
# plan. Both providers get the cluster's address and a token from the AWS
# CLI, so they use the same AWS_PROFILE as everything else.
provider "helm" {
  kubernetes = {
    host                   = module.eks.cluster_endpoint
    cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.region]
    }
  }
}

provider "kubernetes" {
  host                   = module.eks.cluster_endpoint
  cluster_ca_certificate = base64decode(module.eks.cluster_certificate_authority_data)
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", module.eks.cluster_name, "--region", var.region]
  }
}
