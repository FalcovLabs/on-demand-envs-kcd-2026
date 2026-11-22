#!/usr/bin/env bash
# Deletes the AWS resources that Kubernetes created and OpenTofu doesn't know
# about, so that `tofu destroy` can delete the VPC afterwards:
#   - EBS volumes behind the dev environments' PVCs
#   - load balancers created for Gateways and LoadBalancer Services
#   - EC2 instances started by Karpenter, and the instance profiles it created
# It also waits until ExternalDNS has deleted the DNS record that pointed at
# the Gateway's load balancer.
#
# make destroy runs it before `tofu destroy`. Reads KUBECONFIG, AWS_PROFILE
# and AWS_REGION from the environment.
#
# Usage: teardown.sh <cluster-name>

set -euo pipefail

cluster=${1:?usage: teardown.sh <cluster-name>}
: "${KUBECONFIG:?KUBECONFIG must be set}"

# Waits until a command prints nothing, checking every 10 seconds. Stops the
# script if the command fails, so a kubectl error is never read as "done".
# Usage: wait_until_empty <description> <timeout-seconds> <command...>
wait_until_empty() {
  local description=$1 timeout=$2
  shift 2
  local waited=0 remaining
  while true; do
    remaining=$("$@")
    [[ -z "$remaining" ]] && return 0
    if (( waited >= timeout )); then
      echo "Timed out waiting for $description. Still present:" >&2
      echo "$remaining" >&2
      exit 1
    fi
    sleep 10
    waited=$((waited + 10))
  done
}

# A missing cluster means there is nothing left to clean up in Kubernetes.
# Any other error stops here, because skipping the cleanup would leave
# resources that block `tofu destroy`.
if ! status=$(aws eks describe-cluster --name "$cluster" --query cluster.status --output text 2>&1); then
  if [[ "$status" == *ResourceNotFoundException* ]]; then
    echo "Cluster $cluster not found, skipping Kubernetes cleanup."
    exit 0
  fi
  echo "$status" >&2
  exit 1
fi

aws eks update-kubeconfig --name "$cluster" --alias "$cluster" \
  --kubeconfig "$KUBECONFIG" ${AWS_PROFILE:+--profile "$AWS_PROFILE"} >/dev/null

# Argo CD would recreate what this script deletes. Scaling its application
# controller to zero stops all syncing without deleting anything; Karpenter
# keeps running and can still drain and remove its nodes.
if kubectl -n argocd get statefulset argocd-application-controller >/dev/null 2>&1; then
  echo "Stopping Argo CD..."
  kubectl -n argocd scale statefulset argocd-application-controller --replicas=0
  wait_until_empty "Argo CD's controller to stop" 120 \
    kubectl -n argocd get pods -l app.kubernetes.io/name=argocd-application-controller -o name
fi

# Dev environments first, while the operators that remove their finalizers
# (CloudNativePG, KEDA) are still running. Deleting a namespace deletes its
# PVCs, and the EBS CSI driver then deletes the volumes.
echo "Deleting dev environments..."
kubectl delete namespaces -l on-demand-dev-envs/environment --wait --timeout=10m

echo "Deleting Gateways and LoadBalancer Services..."
# ExternalDNS's log from this moment on says when it deletes the record.
gateways_deleted_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
if kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
  kubectl delete gateways.gateway.networking.k8s.io --all --all-namespaces --wait --timeout=10m
fi

load_balancer_services() {
  kubectl get services --all-namespaces \
    -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}'
}

for service in $(load_balancer_services); do
  kubectl delete service --namespace "${service%%/*}" "${service#*/}" --wait --timeout=10m
done

# Cilium deletes a Gateway's Service in the background, so wait for it too.
# The Service only disappears once its load balancer is deleted.
wait_until_empty "load balancers" 600 load_balancer_services

# ExternalDNS deletes *.<domain> once the Gateway's Service is gone, and only
# while it runs, so wait for it here. A record left behind does no harm: it
# points at a load balancer name that AWS doesn't reuse, and the next
# cluster's ExternalDNS, with the same owner, takes it over. So this only
# warns. The log is read into a variable first: grep -q in a pipe can stop
# kubectl early, which pipefail would count as a failure.
domain=$(kubectl -n argocd get secret in-cluster -o jsonpath='{.metadata.annotations.domain}' 2>/dev/null || true)
if [[ -n "$domain" ]] && kubectl -n external-dns get deployment external-dns >/dev/null 2>&1; then
  echo "Waiting for ExternalDNS to delete *.$domain..."
  waited=0
  while true; do
    log=$(kubectl -n external-dns logs deployment/external-dns --since-time="$gateways_deleted_at" 2>/dev/null || true)
    [[ "$log" == *"action=DELETE record=\"*.$domain\""* ]] && break
    if (( waited >= 300 )); then
      echo "ExternalDNS didn't delete *.$domain within 5 minutes. If you won't create the cluster again, delete it and cname-wildcard.$domain (TXT) in Cloudflare." >&2
      break
    fi
    sleep 10
    waited=$((waited + 10))
  done
fi

echo "Waiting for EBS volumes to be deleted..."
wait_until_empty "persistent volumes" 600 kubectl get persistentvolumes -o name

echo "Deleting Karpenter NodePools and their nodes..."
if kubectl get crd nodepools.karpenter.sh >/dev/null 2>&1; then
  kubectl delete nodepools.karpenter.sh --all --wait --timeout=10m
  # Deleting a NodePool only starts draining its nodes. A NodeClaim is
  # removed once Karpenter has terminated its EC2 instance.
  wait_until_empty "Karpenter nodes" 600 kubectl get nodeclaims.karpenter.sh -o name
fi

# Karpenter creates an instance profile for each EC2NodeClass and deletes it
# with the EC2NodeClass, but only while the controller runs. A leftover
# instance profile stops tofu destroy from deleting the node role.
if kubectl get crd ec2nodeclasses.karpenter.k8s.aws >/dev/null 2>&1; then
  kubectl delete ec2nodeclasses.karpenter.k8s.aws --all --wait --timeout=10m
fi

echo "Kubernetes cleanup done."
