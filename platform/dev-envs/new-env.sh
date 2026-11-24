#!/usr/bin/env bash
# Adds a dev environment to Git: writes envs/<name>/app.yaml, which names
# the app it runs, and an empty envs/<name>/values.yaml. make env runs it.
# Nothing changes in a cluster until the folder is committed and pushed;
# the ApplicationSet in this folder then creates the environment.
#
# Usage: platform/dev-envs/new-env.sh <name> <app>

set -euo pipefail

name=${1:-}
app=${2:-}
cd "$(dirname "$0")/../.."

# The name ends up in the namespace env-<name> and the host name
# <name>.<domain>, so it must be a DNS label that still fits in 63
# characters after the env- prefix.
if [[ ! $name =~ ^[a-z0-9]([-a-z0-9]{0,57}[a-z0-9])?$ ]]; then
  echo "usage: make env NAME=<name> [APP=<app>], with lowercase letters, digits and dashes in the name, at most 59 characters, starting and ending with a letter or digit" >&2
  exit 1
fi

if [[ -z $app || ! -f apps/$app/chart/Chart.yaml ]]; then
  echo "APP must name a folder in apps/ that has a chart/. Found: $(cd apps && ls -d */chart 2>/dev/null | cut -d/ -f1 | tr '\n' ' ')" >&2
  exit 1
fi

dir=envs/$name
if [[ -e $dir ]]; then
  echo "$dir already exists" >&2
  exit 1
fi

mkdir -p "$dir"
cat >"$dir/app.yaml" <<EOF
# The app this environment runs: the chart in apps/<app>/chart.
app: $app
EOF
cat >"$dir/values.yaml" <<EOF
# Values for this environment's apps/$app/chart, read after the chart's
# own values.yaml. Empty: the chart's defaults.
EOF

cat <<EOF
Created $dir. Commit and push it: Argo CD then creates the Application
env-$name, which runs $app in the namespace env-$name. The environment
answers on $name.<domain>, or $name.localhost on a cluster without a domain.
EOF
