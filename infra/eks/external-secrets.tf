# The AWS side of External Secrets Operator, which copies secrets from SSM
# Parameter Store into Kubernetes Secrets. Their values never pass through
# OpenTofu, so they stay out of its state. The controller runs in the
# cluster and is deployed by Argo CD (platform/eks/external-secrets).
#
# The parameters are created by hand under /<cluster name>/, as the README
# shows. OpenTofu doesn't manage them, so they survive make destroy.

data "aws_caller_identity" "current" {}

# Read access to the cluster's parameters only. Parameters encrypted with
# the AWS managed key (aws/ssm) need no KMS permission; one encrypted with
# your own KMS key also needs kms:Decrypt on that key.
data "aws_iam_policy_document" "external_secrets" {
  statement {
    actions = ["ssm:GetParameter"]
    resources = [
      "arn:${data.aws_partition.current.partition}:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/${var.cluster_name}/*",
    ]
  }
}

resource "aws_iam_role" "external_secrets" {
  name               = "${var.cluster_name}-external-secrets"
  assume_role_policy = data.aws_iam_policy_document.pod_identity.json
}

resource "aws_iam_role_policy" "external_secrets" {
  role   = aws_iam_role.external_secrets.id
  policy = data.aws_iam_policy_document.external_secrets.json
}

# Expects the controller in the namespace external-secrets with the service
# account external-secrets, the names the Argo CD application gives it. The
# association must exist before the controller's pod is created, because
# EKS injects the credentials settings at that moment.
resource "aws_eks_pod_identity_association" "external_secrets" {
  cluster_name    = module.eks.cluster_name
  namespace       = "external-secrets"
  service_account = "external-secrets"
  role_arn        = aws_iam_role.external_secrets.arn
}
