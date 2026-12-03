#!/usr/bin/env bash
# Installs Argo CD and the ApplicationSet in platform/root, which creates one
# Application per folder in platform/, including Argo CD's own and its own.
# Argo CD can't deploy itself before it runs, so this script installs it
# once. From then on Argo CD manages everything from Git.
#
# It also writes what differs between clusters (repository, revision, EKS
# or not, domain, previews of pull requests or not) on Argo CD's cluster
# Secret, where the ApplicationSets read it. Run it again to change it, for
# example to deploy main after a merge.
#
# If a broken change stops Argo CD, it can't fix itself from Git. Delete the
# argocd Application (its resources stay) and run this again to reinstall
# Argo CD from your checkout.
#
# make platform runs it. Reads KUBECONFIG, GIT_REPO_URL, GIT_REVISION, EKS
# and, optionally, DOMAIN and PREVIEWS from the environment.

set -euo pipefail

: "${KUBECONFIG:?KUBECONFIG must be set}"
: "${GIT_REPO_URL:?GIT_REPO_URL must be set}"
: "${GIT_REVISION:?GIT_REVISION must be set}"
if [[ "${EKS:-}" != true && "${EKS:-}" != false ]]; then
  echo "EKS must be true or false" >&2
  exit 1
fi

# The domain only applies on EKS: a kind cluster's Gateway has no public
# address to publish. The dns label turns on the components in
# platform/dns/, which need a domain.
domain=${DOMAIN:-}
if [[ -n "$domain" && ! "$domain" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]]; then
  echo "DOMAIN must be a lowercase domain name such as dev.example.com, not '$domain'" >&2
  exit 1
fi
if [[ "$EKS" == false && -n "$domain" ]]; then
  echo "DOMAIN is ignored on kind." >&2
  domain=""
fi
dns=$([[ -n "$domain" ]] && echo true || echo false)

# Previews of pull requests (platform/dev-envs/previews.yaml) only run on
# EKS, where External Secrets copies the GitHub token they need from SSM
# (platform/previews/). The previews label turns both on. The ApplicationSet
# lists the pull requests of the repository Argo CD deploys, so it must be
# on GitHub. Turning previews off deletes every preview, database included.
previews=${PREVIEWS:-false}
github_owner=""
github_repo=""
if [[ "$previews" != true && "$previews" != false ]]; then
  echo "PREVIEWS must be true or false, not '$previews'" >&2
  exit 1
fi
if [[ "$EKS" == false && "$previews" == true ]]; then
  echo "PREVIEWS is ignored on kind." >&2
  previews=false
fi
github='^https://github\.com/([^/]+)/([^/]+)$'
if [[ "$previews" == true ]]; then
  if [[ ! "$GIT_REPO_URL" =~ $github ]]; then
    echo "PREVIEWS needs a repository on GitHub, such as https://github.com/<owner>/<repo>.git, not '$GIT_REPO_URL'" >&2
    exit 1
  fi
  github_owner=${BASH_REMATCH[1]}
  github_repo=${BASH_REMATCH[2]%.git}
fi

dir=$(cd "$(dirname "$0")" && pwd)
platform=$(dirname "$dir")

# Prints <key> from app.yaml in this folder, which names the chart Argo CD
# is installed from.
app_value() {
  sed -n "s/^$1: *//p" "$dir/app.yaml"
}

chart=$(app_value chart)
chart_repo=$(app_value chartRepo)
chart_version=$(app_value chartVersion)
if [[ -z "$chart" || -z "$chart_repo" || -z "$chart_version" ]]; then
  echo "chart, chartRepo or chartVersion is missing in $dir/app.yaml" >&2
  exit 1
fi

# Once the argocd Application exists, Argo CD upgrades itself from Git.
# Installing it again from here would undo upgrades that aren't checked out.
if kubectl -n argocd get applications.argoproj.io argocd >/dev/null 2>&1; then
  echo "Argo CD manages itself from Git, skipping its install."
  install=false
else
  install=true
  echo "Installing Argo CD from chart $chart $chart_version..."
  kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply --server-side -f - >/dev/null
  # helm template rather than helm install: Argo CD takes these resources
  # over, and a Helm release left behind would keep showing the version
  # installed on day one. Server-side apply, because the ApplicationSet CRD
  # is too large for client-side apply. --force-conflicts, because when this
  # runs again over an existing install (after a recovery, or over one
  # installed with Helm), other managers own fields the API server filled in
  # with defaults, and this script must take them back.
  helm template argocd "$chart" --repo "$chart_repo" --version "$chart_version" \
    --namespace argocd --values "$dir/values.yaml" \
    | kubectl apply --server-side --force-conflicts --namespace argocd -f - >/dev/null
  kubectl wait --for=condition=Established crd/applicationsets.argoproj.io --timeout=2m
  kubectl -n argocd wait --for=condition=Available deployment --all --timeout=5m
  kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=5m
fi

# The cluster Argo CD runs in. Argo CD uses its own service account for this
# address, so the Secret holds no credentials, only where to deploy from.
echo "Cluster settings: $GIT_REPO_URL at $GIT_REVISION, eks=$EKS, domain=${domain:-none}, previews=$previews"
kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: in-cluster
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    eks: "$EKS"
    dns: "$dns"
    previews: "$previews"
  annotations:
    repoURL: "$GIT_REPO_URL"
    revision: "$GIT_REVISION"
    domain: "$domain"
    githubOwner: "$github_owner"
    githubRepo: "$github_repo"
stringData:
  name: in-cluster
  server: https://kubernetes.default.svc
  config: '{"tlsClientConfig":{"insecure":false}}'
EOF

# Only on the first install: after that the ApplicationSet manages itself.
if [[ "$install" == true ]]; then
  kubectl apply -f "$platform/root/applicationset.yaml"
fi
