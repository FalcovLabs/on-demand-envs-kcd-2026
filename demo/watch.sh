#!/usr/bin/env bash
# Shows a dev environment's starts and stops as they happen: KEDA's trigger,
# the Deployments' replica counts, Postgres's hibernation, the pods and
# Karpenter's nodes, each with the time since the start or the stop began.
# Read only. make watch runs it, on stage and to measure cold starts.
#
# It reads the cluster about every second, so each time is when the change
# was seen, up to about a second after it happened. The nodes are all of
# Karpenter's nodes, whichever environment runs on them.
#
# Usage: demo/watch.sh <name>, with KUBECONFIG set

set -euo pipefail

name=${1:-}
if [[ -z $name ]]; then
  echo "usage: make watch NAME=<name>, an environment in envs/ or a preview (pr-<number>)" >&2
  exit 1
fi
namespace=env-$name
kubectl get namespace "$namespace" -o name >/dev/null

# kind has no Karpenter, and an environment that doesn't scale to zero has
# no ScaledObject: read only the kinds of resource the cluster has.
# An aggregated API that doesn't answer, such as metrics, makes the list
# fail, but the rest of it is still printed.
resources=$(kubectl api-resources -o name 2>/dev/null || true)
has() { grep -qx "$1" <<<"$resources"; }
namespaced=deployments
if has clusters.postgresql.cnpg.io; then namespaced=$namespaced,clusters.postgresql.cnpg.io; fi
namespaced=$namespaced,pods
if has scaledobjects.keda.sh; then namespaced=scaledobjects.keda.sh,$namespaced; fi
karpenter=""
if has nodeclaims.karpenter.sh; then karpenter=yes; fi

# Each template prints one line per fact: a key, a name to show, and a
# state. The script prints a line each time a state changes. ready/ lines
# are only counted, to tell when the environment is up. Finished pods are
# left out: a CronJob keeps its last ones, and they hold nothing up.
# shellcheck disable=SC2016 # Go template variables, not the shell's.
namespaced_template='{{- range .items }}
{{- if eq .kind "ScaledObject" }}
  {{- $state := "inactive" }}
  {{- with .status }}{{ range .conditions }}{{ if and (eq .type "Active") (eq .status "True") }}{{ $state = "active" }}{{ end }}{{ end }}{{ end }}
  {{- printf "keda/%s\t%s\ttrigger %s\n" .metadata.name .metadata.name $state }}
{{- else if eq .kind "Deployment" }}
  {{- $ready := 0 }}
  {{- with .status }}{{ with .readyReplicas }}{{ $ready = . }}{{ end }}{{ end }}
  {{- printf "deploy/%s\t%s\t%v\n" .metadata.name .metadata.name .spec.replicas }}
  {{- printf "ready/%s\t%s\t%v\n" .metadata.name .metadata.name $ready }}
{{- else if eq .kind "Cluster" }}
  {{- $state := "unset" }}
  {{- with .metadata.annotations }}{{ with index . "cnpg.io/hibernation" }}{{ $state = . }}{{ end }}{{ end }}
  {{- printf "pg/%s\t%s\thibernation %s\n" .metadata.name .metadata.name $state }}
{{- else if and (eq .kind "Pod") (ne .status.phase "Succeeded") (ne .status.phase "Failed") }}
  {{- $state := "waiting for a node" }}
  {{- if .spec.nodeName }}
    {{- $state = printf "starting on %s" .spec.nodeName }}
    {{- with .status }}{{ range .conditions }}{{ if and (eq .type "Ready") (eq .status "True") }}{{ $state = "ready" }}{{ end }}{{ end }}{{ end }}
  {{- end }}
  {{- if .metadata.deletionTimestamp }}{{ $state = "stopping" }}{{ end }}
  {{- printf "pod/%s\t%s\t%s\n" .metadata.name .metadata.name $state }}
{{- end }}
{{- end }}'

# shellcheck disable=SC2016 # Go template variables, not the shell's.
nodes_template='{{- range .items }}
{{- if eq .kind "NodeClaim" }}
  {{- $launched := "" }}{{ $registered := "" }}{{ $initialized := "" }}
  {{- with .status }}{{ range .conditions }}{{ if eq .status "True" }}
    {{- if eq .type "Launched" }}{{ $launched = "yes" }}{{ end }}
    {{- if eq .type "Registered" }}{{ $registered = "yes" }}{{ end }}
    {{- if eq .type "Initialized" }}{{ $initialized = "yes" }}{{ end }}
  {{- end }}{{ end }}{{ end }}
  {{- $state := "launching" }}
  {{- if $initialized }}{{ $state = "initialized" }}{{ else if $registered }}{{ $state = "registered" }}{{ else if $launched }}{{ $state = "launched" }}{{ end }}
  {{- with .metadata.labels }}{{ with index . "node.kubernetes.io/instance-type" }}{{ $state = printf "%s, %s" $state . }}{{ end }}{{ end }}
  {{- if .metadata.deletionTimestamp }}{{ $state = "being removed" }}{{ end }}
  {{- printf "nodeclaim/%s\t%s\t%s\n" .metadata.name .metadata.name $state }}
{{- else if eq .kind "Node" }}
  {{- $state := "not ready" }}
  {{- with .status }}{{ range .conditions }}{{ if and (eq .type "Ready") (eq .status "True") }}{{ $state = "ready" }}{{ end }}{{ end }}{{ end }}
  {{- with .spec.taints }}{{ range . }}
    {{- if eq .key "node.cilium.io/agent-not-ready" }}{{ $state = printf "%s, waiting for Cilium" $state }}{{ end }}
    {{- if eq .key "karpenter.sh/disrupted" }}{{ $state = printf "%s, being removed" $state }}{{ end }}
  {{- end }}{{ end }}
  {{- printf "node/%s\t%s\t%s\n" .metadata.name .metadata.name $state }}
{{- end }}
{{- end }}'

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'echo; exit 0' INT TERM
: >"$work/previous"

# On EKS each kubectl call fetches a token first, so the two calls run side
# by side to keep each round near a second.
snapshot() {
  local status=0 nodes=""
  kubectl -n "$namespace" get "$namespaced" -o go-template="$namespaced_template" \
    >"$work/namespaced" 2>"$work/error" &
  local namespaced_pid=$!
  if [[ -n $karpenter ]]; then
    kubectl get nodeclaims.karpenter.sh,nodes -l karpenter.sh/nodepool -o go-template="$nodes_template" \
      >"$work/nodes" 2>>"$work/error" &
    nodes=$!
  else
    : >"$work/nodes"
  fi
  wait "$namespaced_pid" || status=1
  if [[ -n $nodes ]]; then wait "$nodes" || status=1; fi
  ((status == 0)) && cat "$work/namespaced" "$work/nodes" >"$work/current"
}

# One line per change between the last two snapshots, then a line of
# totals, with the Deployments at zero. Fields are separated by \037: a
# change can have empty fields, which read would merge if they were tabs.
changes() {
  awk -F '\t' -v OFS=$'\037' '
    FILENAME == ARGV[1] { before[$1] = $3; shown[$1] = $2; keys[++n] = $1; next }
    {
      now[$1] = 1
      if (!($1 in before)) print "new", $1, $2, "", $3
      else if (before[$1] != $3) print "changed", $1, $2, before[$1], $3
      if ($1 ~ /^deploy\//) { wanted += $3; if ($3 == 0) idle = idle (idle == "" ? "" : ", ") $2 }
      if ($1 ~ /^ready\//) ready += $3
      if ($1 ~ /^pod\//) pods++
      if ($1 ~ /^pg\//) { databases++; if ($3 == "hibernation on") hibernated++ }
    }
    END {
      for (i = 1; i <= n; i++) if (!(keys[i] in now)) print "gone", keys[i], shown[keys[i]], before[keys[i]], ""
      print "totals", wanted + 0, ready + 0, pods + 0, databases + 0, hibernated + 0, idle
    }' "$work/previous" "$work/current"
}

bold="" plain=""
if [[ -t 1 ]]; then bold=$'\033[1m' plain=$'\033[0m'; fi

elapsed() {
  local seconds=$((now - began))
  if ((seconds < 60)); then
    echo "${seconds}s"
  else
    printf '%dm%02ds\n' $((seconds / 60)) $((seconds % 60))
  fi
}

say() { printf '%s%s  %s%s\n' "$bold" "$clock" "$1" "$plain"; }

show() {
  local key=$1 label=$2 before=$3 state=$4 change=$5 what text since=""
  case $key in
    keda/*) what=KEDA ;;
    deploy/*) what=replicas ;;
    pg/*) what=Postgres ;;
    pod/*)
      what=pod
      # A Deployment's pods end with two generated parts: show the
      # Deployment's name. Node names lose their domain.
      if [[ $label =~ ^(.+)-[a-z0-9]+-[a-z0-9]{5}$ ]]; then label=${BASH_REMATCH[1]}; fi
      state=${state%%.*}
      ;;
    nodeclaim/*) what=NodeClaim ;;
    node/*) what=node label=${label%%.*} ;;
    *) return 0 ;;
  esac
  case $change in
    gone) text="$label: gone" ;;
    changed) if [[ $what == replicas ]]; then text="$label: $before → $state"; else text="$label: $state"; fi ;;
    *) text="$label: $state" ;;
  esac
  if [[ -n $began ]]; then since=+$(elapsed); fi
  printf '%s %8s  %-9s  %s\n' "$clock" "$since" "$what" "$text"
}

echo "Watching $namespace. Ctrl-C to stop."
echo "Times are when a change was seen, up to about a second after it happened."
echo

wanted_before="" began="" phase="" summarized="" failing=""
while :; do
  read -r now clock < <(date '+%s %H:%M:%S')
  if ! snapshot; then
    if [[ -z $failing ]]; then
      echo "$clock  can't read the cluster, trying again: $(head -n 1 "$work/error")" >&2
      failing=yes
    fi
    sleep 1
    continue
  fi
  failing=""
  out=$(changes)
  IFS=$'\037' read -r _ wanted ready pods databases hibernated idle <<<"${out##*$'\n'}"

  if [[ -n $wanted_before ]]; then
    # A job or an entry point can start only the Deployments it needs
    # (jobs and entryPoints in apps/<app>/scale-to-zero.yaml), and a visit
    # then starts the others:
    # each is a start of its own.
    if ((wanted > wanted_before)); then
      phase=start began=$now summarized=""
      echo
      say "$namespace starts"
    elif ((wanted_before > 0 && wanted == 0)); then
      phase=stop began=$now summarized=""
      echo
      say "$namespace stops"
    fi
  fi

  while IFS=$'\037' read -r change key label before state; do
    if [[ $change != totals ]]; then show "$key" "$label" "$before" "$state" "$change"; fi
  done <<<"$out"

  if [[ -z $wanted_before ]]; then
    if ((wanted > 0)); then say "$namespace is running"; else say "$namespace is stopped"; fi
  elif [[ $phase == start && -z $summarized ]] && ((ready == wanted)); then
    if [[ -n $idle ]]; then
      say "$namespace is up without $idle, $(elapsed) after the start"
    else
      say "$namespace is up, $(elapsed) after the start"
    fi
    summarized=yes
  elif [[ $phase == stop && -z $summarized ]] && ((pods == 0 && hibernated == databases)); then
    if ((databases > 0)); then
      say "$namespace is down, Postgres hibernated, $(elapsed) after the stop"
    else
      say "$namespace is down, $(elapsed) after the stop"
    fi
    summarized=yes
  fi

  wanted_before=$wanted
  cp "$work/current" "$work/previous"
  sleep 0.5
done
