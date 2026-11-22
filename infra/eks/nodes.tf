# The system node group runs everything that must stay up: Cilium's operator,
# CoreDNS, Karpenter and, later, the platform components. Dev environments
# never run here; Karpenter starts nodes for them.

# A separate module rather than eks_managed_node_groups inside module.eks:
# the nodes must wait for Cilium, and Cilium needs the cluster from
# module.eks. Inside module.eks that would be a dependency cycle.
module "system_nodes" {
  source  = "terraform-aws-modules/eks/aws//modules/eks-managed-node-group"
  version = "21.29.0"

  name                 = "system"
  cluster_name         = module.eks.cluster_name
  kubernetes_version   = var.kubernetes_version
  cluster_service_cidr = module.eks.cluster_service_cidr
  subnet_ids           = module.vpc.private_subnets

  vpc_security_group_ids            = [module.eks.node_security_group_id]
  cluster_primary_security_group_id = module.eks.cluster_primary_security_group_id

  # Graviton (arm64) costs less than x86 for the same size.
  ami_type            = "AL2023_ARM_64_STANDARD"
  ami_release_version = var.eks_ami_release_version
  # The module's default (true) ignores ami_release_version and follows the
  # newest AMI, so every make up after an AWS release would replace the
  # system nodes.
  use_latest_ami_release_version = false
  instance_types                 = ["t4g.medium"]

  min_size     = 2
  max_size     = 2
  desired_size = 2

  # The AMI derives the pod limit from how many addresses the instance's
  # ENIs hold, one per pod, as the AWS VPC CNI needs. Cilium assigns a /28
  # prefix per ENI slot instead, so addresses don't limit pods here; memory
  # does. Don't raise it much: the scheduler places pods by their memory
  # requests, which are below what platform pods use, and the kubelet
  # reserves memory for every pod the limit allows.
  cloudinit_pre_nodeadm = [{
    content_type = "application/node.eks.aws"
    content      = <<-EOT
      apiVersion: node.eks.aws/v1alpha1
      kind: NodeConfig
      spec:
        kubelet:
          config:
            maxPods: 30
    EOT
  }]

  # Cilium's operator manages ENIs with its own role, so nodes don't need
  # the VPC CNI policy.
  iam_role_attach_cni_policy = false

  taints = {
    # Only platform components tolerate this taint, so dev environments
    # always run on Karpenter nodes.
    critical_addons_only = {
      key    = "CriticalAddonsOnly"
      value  = "true"
      effect = "NO_SCHEDULE"
    }
    # Cilium removes this taint once its agent is ready on the node, so no
    # pod starts before pod networking works.
    cilium_agent_not_ready = {
      key    = "node.cilium.io/agent-not-ready"
      value  = "true"
      effect = "NO_EXECUTE"
    }
  }

  depends_on = [
    helm_release.cilium,
    aws_eks_addon.pod_identity_agent,
  ]
}

# Installed after the nodes: EKS waits for an add-on's pods to be ready, and
# they need a node to run on.
resource "aws_eks_addon" "coredns" {
  cluster_name  = module.eks.cluster_name
  addon_name    = "coredns"
  addon_version = "v${var.coredns_addon_version}"

  configuration_values = jsonencode({
    affinity = {
      nodeAffinity = local.not_on_karpenter_nodes
      # The add-on's default: spread replicas across nodes.
      podAntiAffinity = {
        preferredDuringSchedulingIgnoredDuringExecution = [{
          weight = 100
          podAffinityTerm = {
            topologyKey   = "kubernetes.io/hostname"
            labelSelector = { matchExpressions = [{ key = "k8s-app", operator = "In", values = ["kube-dns"] }] }
          }
        }]
      }
    }
  })

  depends_on = [module.system_nodes]
}

# The EBS CSI driver provisions the volumes behind PVCs, such as the dev
# environments' Postgres data. EKS doesn't install it by default.
data "aws_partition" "current" {}

resource "aws_iam_role" "ebs_csi" {
  name               = "${var.cluster_name}-ebs-csi"
  assume_role_policy = data.aws_iam_policy_document.pod_identity.json
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name  = module.eks.cluster_name
  addon_name    = "aws-ebs-csi-driver"
  addon_version = "v${var.ebs_csi_addon_version}"

  pod_identity_association {
    role_arn        = aws_iam_role.ebs_csi.arn
    service_account = "ebs-csi-controller-sa"
  }

  configuration_values = jsonencode({
    # Creates a default StorageClass, so PVCs in envs/ don't name one and
    # work unchanged on kind.
    defaultStorageClass = { enabled = true }
    controller = {
      affinity = { nodeAffinity = local.not_on_karpenter_nodes }
    }
  })

  depends_on = [
    module.system_nodes,
    aws_iam_role_policy_attachment.ebs_csi,
  ]
}
