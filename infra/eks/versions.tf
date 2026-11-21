terraform {
  # Tested with OPENTOFU_VERSION from versions.env.
  required_version = ">= 1.13.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "6.73.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "3.3.0"
    }
    http = {
      source  = "hashicorp/http"
      version = "3.6.3"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "3.5.0"
    }
  }

  # The bucket, region and key are passed by the Makefile through
  # -backend-config, because the bucket name contains the AWS account ID.
  # See state-bucket.sh.
  backend "s3" {
    encrypt = true
    # Locks the state with a file next to it in the bucket, so two people
    # running make up at the same time can't corrupt it.
    use_lockfile = true
  }
}
