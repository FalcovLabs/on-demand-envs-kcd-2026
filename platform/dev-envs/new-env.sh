#!/usr/bin/env bash
# Adds a dev environment to Git: writes envs/<name>/app.yaml, which names
# the app it runs and whether it scales to zero, and envs/<name>/values.yaml.
# make env runs it.
#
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

# Previews of pull requests (previews.yaml) take the names pr-<number>.
if [[ $name == pr-[0-9]* ]]; then
  echo "pr-<number> is the name of a pull request's preview: pick another name" >&2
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

if [[ $(sed -nE 's/^  enabledByDefault: *(true|false)$/\1/p' platform/dev-envs/values.yaml) == true ]]; then
  default="scales to zero (opt-out)"
else
  default="runs all the time (opt-in)"
fi

mkdir -p "$dir"
cat >"$dir/app.yaml" <<EOF
# The app this environment runs: the chart in apps/<app>/chart.
app: $app
EOF
if [[ -f apps/$app/scale-to-zero.yaml ]]; then
  cat >>"$dir/app.yaml" <<EOF
# Scales to zero when nobody uses it: enabled or disabled. Without this
# line, scaleToZero.enabledByDefault in platform/dev-envs/values.yaml
# decides. docs/scale_to_zero_rollout.md explains both.
# scaleToZero: enabled
# What starts and stops it: onDemand (requests) or cron (a schedule).
# scalingMethod: onDemand
EOF
  scales="Without a scaleToZero line in app.yaml, it $default."
else
  cat >>"$dir/app.yaml" <<EOF
# $app can't scale to zero: it has no apps/$app/scale-to-zero.yaml.
scaleToZero: disabled
EOF
  scales="It runs all the time: $app has no scale-to-zero.yaml."
fi
cat >"$dir/values.yaml" <<EOF
# Values for this environment's apps/$app/chart, read after the chart's
# own values.yaml.
EOF

cat <<EOF
Created $dir. Commit and push it: Argo CD then creates the Application
env-$name, which runs $app in the namespace env-$name. The environment
answers on $name.<domain>, or $name.localhost on a cluster without a domain.
$scales
EOF
