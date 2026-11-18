# Versions have no defaults on purpose: the Makefile sets them from
# versions.env, so they are defined in one place only.

variable "region" {
  description = "AWS region for the VPC and the cluster."
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster name. Also tags the subnets and the security group that Karpenter uses."
  type        = string
}

variable "kubernetes_version" {
  description = "Kubernetes minor version of the cluster, for example 1.36."
  type        = string
}

variable "cilium_version" {
  description = "Cilium Helm chart version."
  type        = string
}

variable "gateway_api_version" {
  description = "Gateway API release whose standard CRDs are installed before Cilium."
  type        = string
}

variable "pod_identity_agent_addon_version" {
  description = "Version of the eks-pod-identity-agent add-on, without the leading v."
  type        = string
}

variable "eks_ami_release_version" {
  description = "EKS-optimized AL2023 AMI release of the system nodes, for example 1.36.5-20261112."
  type        = string
}

variable "coredns_addon_version" {
  description = "Version of the coredns add-on, without the leading v."
  type        = string
}

variable "ebs_csi_addon_version" {
  description = "Version of the aws-ebs-csi-driver add-on, without the leading v."
  type        = string
}