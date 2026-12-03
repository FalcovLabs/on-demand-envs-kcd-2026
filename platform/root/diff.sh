#!/usr/bin/env bash
# Shows what Argo CD would deploy from one checkout compared to another,
# without a cluster. The pull request workflow
# (.github/workflows/argocd-diff.yaml) runs it on the commit a pull request
# merges into and on the merge commit, and posts the result as a comment.
#
# It renders, with the commands Argo CD runs (helm template for a chart,
# kustomize build for a Kustomize folder):
#   - every Application the ApplicationSet in this folder creates on EKS
#     with a domain and previews of pull requests, platform/eks/,
#     platform/dns/ and platform/previews/ included;
#   - every dev environment the ApplicationSet in platform/dev-envs creates
#     from envs/: the chart in apps/ that its app.yaml names, and, if it
#     scales to zero, its KEDA resources.
# Change it together with either ApplicationSet. The previews of pull
# requests (platform/dev-envs/previews.yaml) aren't rendered: they come from
# GitHub's list of pull requests, not from Git. The previews ApplicationSet
# itself is, with the rest of platform/dev-envs.
#
# It doesn't read the cluster. Argo CD also passes the API versions the
# cluster serves to Helm, so a chart that checks for one may render a little
# differently on the cluster. Both checkouts render the same way here, so
# the diff still shows what the change does.
#
# Usage: platform/root/diff.sh <base checkout> <checkout> <empty output dir>
# For example, to compare your branch with main:
#   git worktree add /tmp/main origin/main
#   platform/root/diff.sh /tmp/main . /tmp/argocd-diff
#
# It writes to the output dir:
#   base/, head/  the rendered manifests, one file per Application
#   full.diff     every change, in full
#   comment.md    the pull request comment
#
# BASE_LABEL names the base in the comment, for example main. RUN_URL, when
# set, links the comment to the workflow run that holds full.diff.
# CHART_CACHE, when set, is a folder that keeps the downloaded charts for
# the next run. The workflow keeps it between runs.

set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $0 <base checkout> <checkout> <empty output dir>" >&2
  exit 1
fi
base=$1
head=$2
out=$3
# The output dir is only ever added to, so nothing else is deleted by
# mistake, and nothing left from an earlier run ends up in the diff.
if [[ -e $out && -n $(ls -A "$out") ]]; then
  echo "$out isn't empty: delete it, or pick another output dir" >&2
  exit 1
fi
mkdir -p "$out"

base_label=${BASE_LABEL:-the base commit}
run_url=${RUN_URL:-}
# GitHub refuses comments longer than 65536 characters. Diffs take at most
# this much, which leaves room for the text around them.
budget=60000

# Argo CD runs kustomize itself. kubectl's built-in copy is a fallback for
# local use only.
kustomize_build() {
  if command -v kustomize >/dev/null; then
    kustomize build "$1"
  else
    kubectl kustomize "$1"
  fi
}

# Charts from a registry are downloaded once per version, for both
# checkouts. Without CHART_CACHE, a temporary folder, deleted on exit.
chart_cache=${CHART_CACHE:-}
if [[ -z $chart_cache ]]; then
  chart_cache=$(mktemp -d)
  trap 'rm -rf "$chart_cache"' EXIT
fi
mkdir -p "$chart_cache"

# fetch_chart <chartRepo> <chart> <version> prints the path of the chart's
# archive, and downloads it first if the cache doesn't have it. Public
# registries limit anonymous downloads by IP address, and GitHub's runners
# share theirs, so a download that fails is tried again after a pause.
fetch_chart() {
  local repo=$1 chart=$2 version=$3 dir attempt
  local -a ref
  # A chartRepo without a scheme is an OCI registry: Argo CD expects it
  # without oci://, Helm with it.
  if [[ $repo == *://* ]]; then
    ref=("$chart" --repo "$repo")
  else
    ref=("oci://$repo/$chart")
  fi
  # One folder per repository, as two repositories may have a chart of the
  # same name.
  dir=$chart_cache/$(printf '%s' "$repo" | tr -c 'A-Za-z0-9.-' '_')
  if [[ ! -f $dir/$chart-$version.tgz ]]; then
    mkdir -p "$dir"
    for attempt in 1 2 3 4; do
      if helm pull "${ref[@]}" --version "$version" --destination "$dir" >&2; then
        break
      fi
      if [[ $attempt -eq 4 ]]; then
        echo "Couldn't download $chart $version from $repo" >&2
        return 1
      fi
      echo "Downloading $chart $version failed, trying again in $((attempt * 15))s" >&2
      sleep $((attempt * 15))
    done
  fi
  printf '%s\n' "$dir/$chart-$version.tgz"
}

# Prints <key> from an app.yaml, which uses plain "key: value" lines.
app_value() {
  sed -n "s/^$2: *//p" "$1"
}

# The domain the ApplicationSet passes to an app.yaml's domainParameter,
# after its domainPrefix. A fixed example, never your own DOMAIN: the result
# is posted on GitHub.
domain=dev.example.com

# render <checkout> <dir> writes <dir>/<Application>.yaml for every
# Application the ApplicationSet creates from <checkout>.
render() {
  local checkout=$1 dest=$2 app dir name namespace chart archive param domain_values env
  local -a domain_args values_args route_values stz_values
  local stz_name method
  mkdir -p "$dest"
  for app in "$checkout"/platform/*/app.yaml "$checkout"/platform/eks/*/app.yaml \
    "$checkout"/platform/dns/*/app.yaml "$checkout"/platform/previews/*/app.yaml; do
    [[ -f $app ]] || continue
    dir=$(dirname "$app")
    name=$(basename "$dir")
    namespace=$(app_value "$app" namespace)
    if [[ -e $dest/$name.yaml ]]; then
      echo "${dir#"$checkout"/}: another folder is named $name too, and Application names must be unique" >&2
      return 1
    fi
    echo "Rendering ${dir#"$checkout"/}" >&2
    param=$(app_value "$app" domainParameter)
    domain_args=()
    if [[ -n $param ]]; then
      domain_args=(--set "$param=$(app_value "$app" domainPrefix)$domain")
    fi
    domain_values=$(app_value "$app" domainValues)
    chart=$(app_value "$app" chart)
    if [[ -z $chart && -n $domain_values ]]; then
      echo "${dir#"$checkout"/}: domainValues only works for a chart named in app.yaml" >&2
      return 1
    fi
    if [[ -n $chart ]]; then
      values_args=(--values "$dir/values.yaml")
      if [[ -n $domain_values ]]; then
        values_args+=(--values "$dir/$domain_values")
      fi
      archive=$(fetch_chart "$(app_value "$app" chartRepo)" "$chart" "$(app_value "$app" chartVersion)")
      helm template "$archive" \
        --name-template "$name" --namespace "$namespace" --kube-version "$kube_version" \
        "${values_args[@]}" ${domain_args[@]+"${domain_args[@]}"} \
        --include-crds >"$dest/$name.yaml"
    elif [[ -f $dir/Chart.yaml ]]; then
      helm template "$dir" \
        --name-template "$name" --namespace "$namespace" --kube-version "$kube_version" \
        ${domain_args[@]+"${domain_args[@]}"} --include-crds >"$dest/$name.yaml"
    elif [[ -f $dir/kustomization.yaml ]]; then
      if [[ -n $param ]]; then
        echo "${dir#"$checkout"/}: domainParameter only works for charts, not Kustomize folders" >&2
        return 1
      fi
      kustomize_build "$dir" >"$dest/$name.yaml"
    else
      # Argo CD would apply every YAML file in the folder, app.yaml included,
      # and fail.
      echo "${dir#"$checkout"/}: app.yaml names no chart, and the folder has no Chart.yaml or kustomization.yaml" >&2
      return 1
    fi
  done

  # The dev environments: the Application env-<folder> for every
  # envs/<folder>/app.yaml, from the ApplicationSet in platform/dev-envs.
  for app in "$checkout"/envs/*/app.yaml; do
    [[ -f $app ]] || continue
    dir=$(dirname "$app")
    env=$(basename "$dir")
    name=env-$env
    chart=$(app_value "$app" app)
    if [[ -e $dest/$name.yaml ]]; then
      echo "${dir#"$checkout"/}: a folder in platform/ is named $name too, and Application names must be unique" >&2
      return 1
    fi
    # The ApplicationSet would fail for every environment, not only this one.
    if [[ -z $chart || ! -f $checkout/apps/$chart/chart/Chart.yaml ]]; then
      echo "${dir#"$checkout"/}: app.yaml must name a folder in apps/ that has a chart/, got '$chart'" >&2
      return 1
    fi
    # Whether it scales to zero: scaleToZero in its app.yaml, or
    # scaleToZero.enabledByDefault in platform/dev-envs/values.yaml. The
    # environment's Application then also deploys the KEDA resources, and
    # routes through the interceptor. Before that setting existed, an
    # environment scaled to zero when its folder had a scale-to-zero.yaml,
    # which a second ApplicationSet deployed as env-<folder>-scale-to-zero,
    # and its values.yaml routed it through the interceptor.
    stz_values=()
    route_values=()
    stz_name=$name
    if [[ -f $dir/scale-to-zero.yaml ]]; then
      stz_values=(--values "$dir/scale-to-zero.yaml")
      stz_name=env-$env-scale-to-zero
    elif [[ $(scale_to_zero "$checkout" "$app") == enabled ]]; then
      method=$(scaling_method "$checkout" "$app")
      stz_values=(--values "$checkout/apps/$chart/scale-to-zero.yaml" --set "method=$method")
      # With cron, the route goes straight to the app.
      if [[ $method == onDemand ]]; then
        route_values=(--values "$checkout/platform/dev-envs/interceptor-route.yaml")
      fi
    fi
    echo "Rendering ${dir#"$checkout"/}" >&2
    helm template "$checkout/apps/$chart/chart" \
      --name-template "$chart" --namespace "$name" --kube-version "$kube_version" \
      ${route_values[@]+"${route_values[@]}"} --values "$dir/values.yaml" \
      --set "environment=$env" --set "host=$env.$domain" \
      >"$dest/$name.yaml"

    [[ ${#stz_values[@]} -gt 0 ]] || continue
    if [[ $stz_name != "$name" && -e $dest/$stz_name.yaml ]]; then
      echo "${dir#"$checkout"/}: another Application is named $stz_name too, and Application names must be unique" >&2
      return 1
    fi
    echo "Rendering ${dir#"$checkout"/} scale-to-zero" >&2
    {
      [[ $stz_name != "$name" ]] || echo "---"
      helm template "$checkout/platform/dev-envs/scale-to-zero" \
        --name-template scale-to-zero --namespace "env-$env" --kube-version "$kube_version" \
        "${stz_values[@]}" --set "host=$env.$domain"
    } >>"$dest/$stz_name.yaml"
  done
}

# scale_to_zero <checkout> <app.yaml> prints enabled or disabled, as the
# ApplicationSet in platform/dev-envs decides it.
scale_to_zero() {
  local value
  value=$(app_value "$2" scaleToZero | tr -d "\"'")
  if [[ -z $value ]]; then
    if [[ $(sed -n 's/^  enabledByDefault: *//p' "$1/platform/dev-envs/values.yaml" 2>/dev/null) == true ]]; then
      value=enabled
    else
      value=disabled
    fi
  fi
  echo "$value"
}

# scaling_method <checkout> <app.yaml> prints onDemand or cron, the same way.
# A checkout from before the setting existed only knows onDemand.
scaling_method() {
  local value
  value=$(app_value "$2" scalingMethod | tr -d "\"'")
  if [[ -z $value ]]; then
    value=$(sed -n 's/^  defaultMethod: *//p' "$1/platform/dev-envs/values.yaml" 2>/dev/null || true)
  fi
  echo "${value:-onDemand}"
}

# Argo CD passes the cluster's Kubernetes version to Helm. When it syncs the
# merge, the cluster still runs the version the base names: a new one in
# versions.env only takes effect with make up. So both sides use the base's.
kube_version=$(sed -n 's/^KUBERNETES_VERSION=//p' "$base/versions.env")
render "$base" "$out/base"
render "$head" "$out/head"

table=""
details=""
too_long=""
used=0
: >"$out/full.diff"
names=$(for file in "$out"/base/*.yaml "$out"/head/*.yaml; do
  if [[ -f $file ]]; then basename "$file" .yaml; fi
done | sort -u)
for name in $names; do
  before=$out/base/$name.yaml
  after=$out/head/$name.yaml
  if [[ ! -f $after ]]; then
    table+="| \`$name\` | No longer generated. An ApplicationSet never deletes an Application, so this one keeps running as it is. To delete it, follow \"Remove a component\" in the README. |"$'\n'
    continue
  fi
  [[ -f $before ]] || before=/dev/null
  # -F puts the latest metadata.name line in each hunk's header, so the diff
  # says which object changed.
  if diff -u -F '^  name: ' --label "before/$name.yaml" --label "after/$name.yaml" \
    "$before" "$after" >"$out/$name.diff"; then
    rm "$out/$name.diff"
    continue
  fi
  cat "$out/$name.diff" >>"$out/full.diff"
  # The first two lines are the file names.
  added=$(tail -n +3 "$out/$name.diff" | grep -c '^+' || true)
  removed=$(tail -n +3 "$out/$name.diff" | grep -c '^-' || true)
  if [[ $before == /dev/null ]]; then
    change="new Application, +$added"
  else
    change="+$added −$removed"
  fi
  table+="| \`$name\` | $change |"$'\n'
  # Four backticks, so a line of three in a manifest can't end the block.
  block="<details><summary><code>$name</code>: $change</summary>"$'\n\n'
  block+='````diff'$'\n'"$(cat "$out/$name.diff")"$'\n''````'$'\n\n'"</details>"$'\n\n'
  if ((used + ${#block} <= budget)); then
    details+=$block
    used=$((used + ${#block}))
  else
    too_long+=" \`$name\`"
  fi
done

if command -v kustomize >/dev/null; then
  kustomize_version="kustomize $(kustomize version)"
else
  kustomize_version="kubectl kustomize"
fi

{
  # The workflow finds its earlier comment by this first line.
  echo "<!-- argocd-diff -->"
  echo "### Argo CD diff"
  echo
  if [[ -z $table ]]; then
    echo "No change to what Argo CD deploys, compared to $base_label."
    echo
  else
    echo "What Argo CD deploys once this is merged, compared to $base_label."
    echo
    echo "| Application | Change |"
    echo "| --- | --- |"
    printf '%s\n' "$table"
    printf '%s' "$details"
    if [[ -n $too_long ]]; then
      echo "Too long for a comment:$too_long. The whole diff is in \`full.diff\`${run_url:+, in the \`argocd-diff\` artifact of the [workflow run]($run_url)}."
      echo
    fi
  fi
  echo "<sub>Rendered from Git as the ApplicationSets in \`platform/root\` and \`platform/dev-envs\` would on EKS with the domain \`$domain\` and previews of pull requests, with Helm $(helm version --template '{{.Version}}') and $kustomize_version. The cluster isn't read, so changes made outside Git don't show here.</sub>"
} >"$out/comment.md"

echo "Wrote $out/comment.md and $out/full.diff" >&2
