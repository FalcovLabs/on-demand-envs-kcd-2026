# Cilium is the cluster's CNI, replaces kube-proxy and implements the Gateway
# API. It is installed before any node exists: nodes stay NotReady until
# Cilium runs on them.

# The Gateway API CRDs must exist before Cilium starts. Cilium's operator only
# enables its Gateway API support if it finds them.
data "http" "gateway_api_crds" {
  url = "https://github.com/kubernetes-sigs/gateway-api/releases/download/v${var.gateway_api_version}/standard-install.yaml"
}

resource "helm_release" "gateway_api_crds" {
  name      = "gateway-api-crds"
  chart     = "${path.module}/charts/gateway-api-crds"
  namespace = "kube-system"

  values = [yamlencode({
    manifests = data.http.gateway_api_crds.response_body
  })]

  # Waits for the access entry that lets OpenTofu use the cluster, not only
  # for the cluster itself.
  depends_on = [module.eks]
}

# Cilium's operator creates and attaches ENIs and assigns their addresses to
# pods. These are the permissions listed in Cilium's ENI IPAM documentation.
data "aws_iam_policy_document" "cilium_operator" {
  statement {
    actions = [
      "ec2:AssignPrivateIpAddresses",
      "ec2:AttachNetworkInterface",
      "ec2:CreateNetworkInterface",
      "ec2:CreateTags",
      "ec2:DeleteNetworkInterface",
      "ec2:DescribeInstanceTypes",
      "ec2:DescribeInstances",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeRouteTables",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeSubnets",
      "ec2:DescribeTags",
      "ec2:DescribeVpcs",
      "ec2:ModifyNetworkInterfaceAttribute",
      "ec2:UnassignPrivateIpAddresses",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role" "cilium_operator" {
  name               = "${var.cluster_name}-cilium-operator"
  assume_role_policy = data.aws_iam_policy_document.pod_identity.json
}

resource "aws_iam_role_policy" "cilium_operator" {
  role   = aws_iam_role.cilium_operator.id
  policy = data.aws_iam_policy_document.cilium_operator.json
}

resource "aws_eks_pod_identity_association" "cilium_operator" {
  cluster_name    = module.eks.cluster_name
  namespace       = "kube-system"
  service_account = "cilium-operator"
  role_arn        = aws_iam_role.cilium_operator.arn
}

resource "helm_release" "cilium" {
  name       = "cilium"
  repository = "https://helm.cilium.io"
  chart      = "cilium"
  version    = var.cilium_version
  namespace  = "kube-system"

  # The system nodes are created after this release, so its pods can't be
  # ready yet. Waiting for them here would never finish.
  wait = false

  values = [yamlencode({
    # Pods get VPC addresses from ENIs managed by Cilium's operator.
    eni = {
      enabled = true
      # Assigns /28 prefixes instead of single addresses, so small nodes
      # don't run out of pod addresses.
      awsEnablePrefixDelegation = true
    }

    # EKS runs without kube-proxy here. Cilium handles Services itself, so it
    # can't use the kubernetes Service to reach the API server.
    kubeProxyReplacement = true
    k8sServiceHost       = trimprefix(module.eks.cluster_endpoint, "https://")
    k8sServicePort       = 443

    gatewayAPI = {
      enabled = true
    }

    operator = {
      # The chart's defaults, plus the system node group's taint.
      tolerations = [
        { key = "node-role.kubernetes.io/control-plane", operator = "Exists" },
        { key = "node.kubernetes.io/not-ready", operator = "Exists" },
        { key = "node.cloudprovider.kubernetes.io/uninitialized", operator = "Exists" },
        { key = "CriticalAddonsOnly", operator = "Exists" },
      ]
      affinity = {
        nodeAffinity = local.not_on_karpenter_nodes
        # The chart's default: one operator replica per node.
        podAntiAffinity = {
          requiredDuringSchedulingIgnoredDuringExecution = [{
            topologyKey   = "kubernetes.io/hostname"
            labelSelector = { matchLabels = { "io.cilium/app" = "operator" } }
          }]
        }
      }
    }
  })]

  # The association must exist when the operator pod is created, because
  # EKS injects the credentials settings at that moment.
  depends_on = [
    helm_release.gateway_api_crds,
    aws_eks_pod_identity_association.cilium_operator,
  ]
}
