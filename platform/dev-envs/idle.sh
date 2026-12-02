#!/usr/bin/env bash
# Shows how long a dev environment has been running, and when it last got a
# request: what a schedule costs while nobody uses the environment. Read
# only. make idle runs it.
#
# The requests come from the access log of the Service in
# apps/<app>/scale-to-zero.yaml, without Kubernetes' probes, so from the
# start of the pod at most. The app must log its requests as nginx does.
#
# Usage: platform/dev-envs/idle.sh <name>, with KUBECONFIG set

set -euo pipefail

name=${1:-}
cd "$(dirname "$0")/../.."

if [[ -z $name || ! -f envs/$name/app.yaml ]]; then
  echo "usage: make idle NAME=<name>, with a folder in envs/" >&2
  exit 1
fi
app=$(sed -n 's/^app: *//p' "envs/$name/app.yaml")
service=$(sed -n 's/^service: *//p' "apps/$app/scale-to-zero.yaml")
namespace=env-$name

# date reads a time with -d on Linux, and with -f on macOS.
epoch() {
  date -u -d "$1" +%s 2>/dev/null || date -u -j -f %Y-%m-%dT%H:%M:%SZ "$1" +%s
}

ago() {
  local seconds=$(($(date +%s) - $1))
  ((seconds >= 0)) || seconds=0
  if ((seconds < 60)); then
    echo "${seconds}s"
  else
    printf '%dh %02dm\n' $((seconds / 3600)) $((seconds % 3600 / 60))
  fi
}

selector=$(kubectl -n "$namespace" get service "$service" \
  -o go-template='{{ range $k, $v := .spec.selector }}{{ $k }}={{ $v }},{{ end }}')
pod=$(kubectl -n "$namespace" get pods -l "${selector%,}" --field-selector status.phase=Running \
  -o jsonpath='{.items[*].metadata.name}')
pod=${pod%% *}
if [[ -z $pod ]]; then
  echo "$namespace: stopped, no $service pod is running"
  exit 0
fi

method=$(kubectl get namespace "$namespace" \
  -o go-template='{{ index .metadata.labels "on-demand-dev-envs/scaling-method" }}')
started=$(kubectl -n "$namespace" get pod "$pod" -o jsonpath='{.status.startTime}')
echo "$namespace: running for $(ago "$(epoch "$started")"), scaling method ${method:-none}"

# Access log lines only, with a status after the request: an error log line,
# as when the backend isn't up yet, names the request but not who sent it.
last=$(kubectl -n "$namespace" logs "$pod" --timestamps | awk '/HTTP\/[0-9.]+" [0-9][0-9][0-9] / && !/kube-probe\// { last = $1 } END { print last }')
if [[ -z $last ]]; then
  echo "Requests: none since it started"
else
  echo "Last request: $(ago "$(epoch "${last%%.*}Z")") ago"
fi
