#!/usr/bin/env bash
# Calls a dev environment's API from this machine, as a client outside the
# cluster would, such as a CI job: on its entry point, <name>-api.<domain>
# (entryPoints in apps/<app>/scale-to-zero.yaml), which starts the backend
# and Postgres but not the frontend. While they start, the interceptor
# answers at once with a 503 and Retry-After: this waits as long as that
# says and tries again, printing each answer with the time since the first
# call. make watch, in another terminal, shows what the call starts.
#
# It sends requests, so it can start the environment, and a Karpenter node
# with it.
#
# Usage: demo/call-api.sh <name> [path], with DOMAIN set, as make call-api
# does from local.mk. Without DOMAIN, it calls <name>-api.localhost.
#   TIMEOUT     seconds to wait for an answer, 300 by default: a cold start
#               that needs a node and Postgres takes 1.5 to 2 minutes.
#   CONNECT_TO  <host>:<port> to send the requests to instead, with the
#               same host name, such as a port-forward of the interceptor
#               on kind:
#                 kubectl -n keda port-forward svc/keda-add-ons-http-interceptor-proxy 8080
#                 CONNECT_TO=localhost:8080 demo/call-api.sh demo

set -euo pipefail

name=${1:-}
path=${2:-/api/questions}
if [[ -z $name ]]; then
  echo "usage: make call-api NAME=<name>, an environment in envs/ or a preview (pr-<number>)" >&2
  exit 1
fi
timeout=${TIMEOUT:-300}

if [[ -n ${DOMAIN:-} ]]; then
  host=$name-api.$DOMAIN url=https://$name-api.$DOMAIN$path port=443
else
  host=$name-api.localhost url=http://$name-api.localhost$path port=80
fi
connect=()
if [[ -n ${CONNECT_TO:-} ]]; then connect=(--connect-to "$host:$port:$CONNECT_TO"); fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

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
line() { printf '%s %8s  %-9s  %s\n' "$clock" "+$(elapsed)" "$1" "$2"; }

# The last value of a response header, whatever its case.
header() {
  awk -F': *' -v name="$(tr '[:upper:]' '[:lower:]' <<<"$1")" \
    'tolower($1) == name { v = $2; sub(/\r$/, "", v) } END { print v }' "$work/headers"
}

# The start of the body, on one line.
body() { tr -d '\r' <"$work/body" | tr '\n' ' ' | cut -c 1-120; }

# What the app answered: for the questions, how many, and how many are
# answered, as the analytics CronJob counts them.
answer() {
  if [[ $path == /api/questions ]]; then
    echo "$(grep -o '"id":' "$work/body" | wc -l | tr -d ' ') questions," \
      "$(grep -o '"answered":true' "$work/body" | wc -l | tr -d ' ') answered"
  else
    body
  fi
}

read -r began clock < <(date '+%s %H:%M:%S')
now=$began
say "Calling $url, as a client outside the cluster would"
while :; do
  : >"$work/headers"
  : >"$work/body"
  set +e
  code=$(curl -sS --max-time 30 ${connect[@]+"${connect[@]}"} -D "$work/headers" -o "$work/body" \
    -w '%{http_code}' "$url" 2>"$work/error")
  status=$?
  set -e
  read -r now clock < <(date '+%s %H:%M:%S')
  retry=5

  if ((status != 0)); then
    error=$(head -n 1 "$work/error")
    case $status in
      # Can't resolve, can't connect, or TLS fails: trying again won't help.
      6 | 7 | 35 | 60)
        line "no answer" "$error"
        exit 1
        ;;
    esac
    text="$error"
    what="no answer"
  else
    what="HTTP $code"
    case $code in
      200)
        line "$what" "$(answer)"
        say "The API answered, $(elapsed) after the first call"
        exit 0
        ;;
      502 | 503 | 504)
        retry=$(header Retry-After)
        retry=${retry:-5}
        if [[ $(header X-Environment-Waking) == true ]]; then
          text="$(body): the environment is starting"
        else
          text=$(body)
        fi
        ;;
      404)
        line "$what" "$(body)"
        say "Nothing answers on $host: check NAME, and that the environment scales to zero on demand"
        exit 1
        ;;
      *)
        line "$what" "$(body)"
        exit 1
        ;;
    esac
  fi

  if ((now - began + retry > timeout)); then
    line "$what" "$text"
    say "No answer after $(elapsed), and the next try would be past TIMEOUT (${timeout}s): giving up"
    exit 1
  fi
  line "$what" "$text, trying again in ${retry}s"
  sleep "$retry"
done
