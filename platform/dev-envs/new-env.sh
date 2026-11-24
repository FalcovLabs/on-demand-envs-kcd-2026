#!/usr/bin/env bash
# Adds a dev environment to Git: writes envs/<name>/app.yaml, which names
# the app it runs, and envs/<name>/values.yaml. If the app has an
# apps/<app>/scale-to-zero.yaml, the environment scales to zero: this also
# writes envs/<name>/scale-to-zero.yaml from it, and sends the environment's
# route through the interceptor in values.yaml. make env runs it.
#
# Nothing changes in a cluster until the folder is committed and pushed;
# the ApplicationSets in this folder then create the environment.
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
# own values.yaml.
EOF

scale_to_zero=apps/$app/scale-to-zero.yaml
if [[ -f $scale_to_zero ]]; then
  # The route must wait longer than the interceptor, which holds a request
  # for up to readinessTimeout during a cold start. make lint checks it.
  readiness=$(sed -n 's/^  readinessTimeout: *\([0-9]*\)s$/\1/p' platform/keda-add-ons-http/values.yaml)
  if [[ -z $readiness ]]; then
    echo "can't read interceptor.readinessTimeout (in seconds) from platform/keda-add-ons-http/values.yaml" >&2
    exit 1
  fi
  {
    echo "# This environment scales to zero: platform/dev-envs/scale-to-zero"
    echo "# deploys its KEDA resources from these values. To keep it running all"
    echo "# the time, delete this file and the route in values.yaml."
    sed '/^#/d' "$scale_to_zero"
  } >"$dir/scale-to-zero.yaml"
  cat >>"$dir/values.yaml" <<EOF

# The route goes through the KEDA HTTP add-on's interceptor, which holds a
# request while the environment starts from zero (scale-to-zero.yaml).
route:
  backend:
    name: keda-add-ons-http-interceptor-proxy
    namespace: keda
    port: 8080
  # Longer than the interceptor's readinessTimeout in
  # platform/keda-add-ons-http/values.yaml, or a request held during a
  # cold start fails first. make lint checks it.
  timeout: $((readiness + 30))s
EOF
  scales="It scales to zero (scale-to-zero.yaml)."
else
  scales="It runs all the time: $app has no scale-to-zero.yaml."
fi

cat <<EOF
Created $dir. Commit and push it: Argo CD then creates the Application
env-$name, which runs $app in the namespace env-$name. The environment
answers on $name.<domain>, or $name.localhost on a cluster without a domain.
$scales
EOF
