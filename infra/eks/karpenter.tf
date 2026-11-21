# The AWS side of Karpenter. The controller and the dev NodePool run in the
# cluster and are deployed by Argo CD, not by OpenTofu (see
# platform/eks/karpenter and platform/eks/dev-nodepool).
#
# Creates the controller and node IAM roles, the node role's access entry,
# the SQS queue and EventBridge rules for EC2 interruption events, and the
# controller's Pod Identity association. That association expects the
# controller in kube-system with the service account "karpenter", so the
# Argo CD application must install the chart there.
module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.29.0"

  cluster_name = module.eks.cluster_name

  # Fixed names instead of the module's random suffixes, so the manifests
  # deployed by Argo CD can derive them from the cluster name.
  node_iam_role_name            = "${var.cluster_name}-karpenter-node"
  node_iam_role_use_name_prefix = false
  queue_name                    = "${var.cluster_name}-karpenter"

  # Cilium's operator manages ENIs with its own role, so nodes don't need
  # the VPC CNI policy.
  node_iam_role_attach_cni_policy = false

  # The controller policy repeats the cluster name and several ARNs, and
  # with this cluster name it exceeds the 6,144-character limit of a managed
  # IAM policy. An inline role policy allows 10,240 characters.
  enable_inline_policy = true
}
