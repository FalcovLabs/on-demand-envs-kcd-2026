# Cilium is the cluster's CNI, replaces kube-proxy and implements the Gateway
# API. It is installed before any node exists: nodes stay NotReady until
# Cilium runs on them.
#
# OpenTofu installs Cilium and the Gateway API CRDs once per cluster, from
# the same files that Argo CD reads (platform/eks/cilium and
# platform/gateway-api). Argo CD manages them afterwards, and ignore_changes
# keeps OpenTofu from changing them again. Their Helm releases therefore stay
# at the first install: never run helm upgrade, rollback or uninstall on them.

locals {
  platform    = "${path.module}/../../platform"
  cilium_app  = yamldecode(file("${local.platform}/eks/cilium/app.yaml"))
  gateway_api = yamldecode(file("${local.platform}/gateway-api/kustomization.yaml"))
}

# The Gateway API CRDs must exist before Cilium starts. Cilium's operator only
# enables its Gateway API support if it finds them.
data "http" "gateway_api_crds" {
  url = local.gateway_api.resources[0]
}

resource "helm_release" "gateway_api_crds" {
  name      = "gateway-api-crds"
  chart     = "${path.module}/charts/gateway-api-crds"
  namespace = "kube-system"

  values = [yamlencode({
    manifests = data.http.gateway_api_crds.response_body
  })]

  lifecycle {
    ignore_changes = all
  }

  # Waits for the access entry that lets OpenTofu use the cluster, not only
  # for the cluster itself.
  depends_on = [module.eks]
}

# Cilium reads the API server's address from this ConfigMap (k8sServiceHostRef
# in its values). The address differs per cluster, so it isn't in Git, and
# OpenTofu keeps managing it.
resource "kubernetes_config_map_v1" "api_endpoint" {
  metadata {
    # platform/eks/cilium/values.yaml refers to this name.
    name      = "kubernetes-api-endpoint"
    namespace = "kube-system"
  }

  data = {
    host = trimprefix(module.eks.cluster_endpoint, "https://")
  }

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
  repository = local.cilium_app.chartRepo
  chart      = local.cilium_app.chart
  version    = local.cilium_app.chartVersion
  namespace  = "kube-system"

  # The system nodes are created after this release, so its pods can't be
  # ready yet. Waiting for them here would never finish.
  wait = false

  values = [file("${local.platform}/eks/cilium/values.yaml")]

  lifecycle {
    ignore_changes = all
  }

  # The association must exist when the operator pod is created, because
  # EKS injects the credentials settings at that moment.
  #
  # Not the api_endpoint ConfigMap, on purpose: the system nodes depend on
  # this release, and OpenTofu would then read every data source of the node
  # group during apply whenever the ConfigMap changes, which replaces the
  # node role's policy attachments. Cilium doesn't need the order anyway: its
  # pods wait until the ConfigMap exists.
  depends_on = [
    helm_release.gateway_api_crds,
    aws_eks_pod_identity_association.cilium_operator,
  ]
}
