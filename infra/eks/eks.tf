module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.29.0"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # The API endpoint is public but still requires AWS IAM credentials.
  # Set endpoint_public_access_cidrs to restrict it further.
  endpoint_public_access = true

  # Gives the IAM role that runs make up admin access to the cluster.
  enable_cluster_creator_admin_permissions = true

  # No control plane logs: CloudWatch charges per GB ingested, and the audit
  # log grows quickly with controllers such as Karpenter and KEDA calling the
  # API all day. Turn them on when debugging the control plane.
  enabled_log_types           = []
  create_cloudwatch_log_group = false

  # No customer-managed KMS key: EKS already encrypts secrets with an
  # AWS-owned key, and a customer-managed key would outlive every make
  # destroy until its deletion window ends.
  create_kms_key    = false
  encryption_config = null

  # Pods get AWS credentials through EKS Pod Identity (the Karpenter module
  # requires it), so the cluster needs no OIDC provider.
  enable_irsa = false

  # With Cilium, pods have VPC addresses, and pods on different nodes talk to
  # each other directly on any port. The module's default rules only open a
  # few ports between nodes.
  node_security_group_additional_rules = {
    node_to_node_all = {
      description = "Node to node, all traffic"
      protocol    = "-1"
      from_port   = 0
      to_port     = 0
      type        = "ingress"
      self        = true
    }
  }

  node_security_group_tags = {
    # Karpenter attaches the security group with this tag to its nodes.
    "karpenter.sh/discovery" = var.cluster_name
    # Removes the tag the module adds. EKS's load balancer controller, which
    # creates the Gateway's load balancer, needs exactly one security group
    # with this tag on each node, and the system nodes also have the
    # cluster's primary security group, which EKS tags.
    "kubernetes.io/cluster/${var.cluster_name}" = null
  }
}

# Serves AWS credentials to pods through EKS Pod Identity. Cilium's operator,
# Karpenter and the EBS CSI driver depend on it. It runs on the host network,
# so it works before Cilium is ready on a node.
resource "aws_eks_addon" "pod_identity_agent" {
  cluster_name  = module.eks.cluster_name
  addon_name    = "eks-pod-identity-agent"
  addon_version = "v${var.pod_identity_agent_addon_version}"

  # A node agent: it must run on every node, whatever the node's taints.
  configuration_values = jsonencode({
    tolerations = [{ operator = "Exists" }]
  })
}

# Node affinity that keeps a pod off Karpenter nodes. Every component that
# must stay up uses it, so that Karpenter nodes can become empty and be
# removed. Karpenter's own chart uses the same rule.
locals {
  not_on_karpenter_nodes = {
    requiredDuringSchedulingIgnoredDuringExecution = {
      nodeSelectorTerms = [{
        matchExpressions = [{ key = "karpenter.sh/nodepool", operator = "DoesNotExist" }]
      }]
    }
  }
}

# Trust policy shared by every IAM role used through EKS Pod Identity.
data "aws_iam_policy_document" "pod_identity" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}
