#!/usr/bin/env bash
# Puts the demo back in the state the talk starts from, between rehearsals:
#   1. Removes the previews label from every open pull request, so the
#      previews ApplicationSet deletes their previews.
#   2. Opens a pull request, on the branch the cluster deploys, that sets
#      the starting state: demo on the schedule (scalingMethod: cron),
#      develop with no scalingMethod line, and scaleToZero.defaultMethod:
#      cron. It never merges it: merge it yourself, then Argo CD applies it,
#      and the schedule starts both environments during its hours.
#
# It doesn't touch the cluster, and it doesn't prepare the pull requests
# merged on stage. It works in a temporary worktree, so your checkout and
# its uncommitted changes stay as they are.
#
# Usage: demo/reset.sh, with GIT_REPO_URL and GIT_REVISION set as for make
# platform (make demo-reset sets them): the repository and the branch the
# cluster deploys. Needs git, and the GitHub CLI logged in with the right to
# push to the repository and to edit its pull requests.

set -euo pipefail

: "${GIT_REPO_URL:?GIT_REPO_URL must be set}"
: "${GIT_REVISION:?GIT_REVISION must be set}"
cd "$(dirname "$0")/.."

github='^https://github\.com/([^/]+)/([^/]+)$'
if [[ ! "$GIT_REPO_URL" =~ $github ]]; then
  echo "make demo-reset needs a repository on GitHub, such as https://github.com/<owner>/<repo>.git, not '$GIT_REPO_URL'" >&2
  exit 1
fi
repo=${BASH_REMATCH[1]}/${BASH_REMATCH[2]%.git}
base=$GIT_REVISION

# The label the previews ApplicationSet deploys, read the way make lint
# reads it.
label=$(awk 'list && /^ +- / { sub(/^ +- */, ""); print } { list = /^ +labels:$/ }' platform/dev-envs/previews.yaml)
if [[ -z $label ]]; then
  echo "platform/dev-envs/previews.yaml names no label" >&2
  exit 1
fi

# 1. Previews.
prs=$(gh pr list --repo "$repo" --state open --label "$label" --json number --jq '.[].number')
for pr in $prs; do
  gh pr edit "$pr" --repo "$repo" --remove-label "$label" >/dev/null
  echo "Removed the label $label from pull request #$pr: its preview, pr-$pr, will be deleted."
done
if [[ -z $prs ]]; then
  echo "No open pull request has the label $label."
fi

# 2. The starting state, written on what the cluster deploys now.
git fetch --quiet origin "$base"
worktree=$(mktemp -d)
branch=""
cleanup() {
  git worktree remove --force "$worktree" >/dev/null 2>&1 || true
  if [[ -n $branch ]]; then git branch --quiet -D "$branch" 2>/dev/null || true; fi
}
trap cleanup EXIT
git worktree add --quiet --detach "$worktree" "origin/$base"

for env in demo develop; do
  if [[ ! -f $worktree/envs/$env/app.yaml ]]; then
    echo "envs/$env/app.yaml doesn't exist on $base: the demo needs it" >&2
    exit 1
  fi
done
# The line stays in develop's app.yaml as a comment, like scaleToZero's,
# so that the file still says how to set it.
sed -i.bak -E 's/^#? *scalingMethod:.*/scalingMethod: cron/' "$worktree/envs/demo/app.yaml"
sed -i.bak -E 's/^scalingMethod:(.*)/# scalingMethod:\1/' "$worktree/envs/develop/app.yaml"
sed -i.bak -E 's/^(  defaultMethod:).*/\1 cron/' "$worktree/platform/dev-envs/values.yaml"
rm -f "$worktree"/envs/demo/app.yaml.bak "$worktree"/envs/develop/app.yaml.bak "$worktree"/platform/dev-envs/values.yaml.bak
if ! grep -q '^scalingMethod: cron$' "$worktree/envs/demo/app.yaml"; then
  echo "envs/demo/app.yaml has no scalingMethod line to set" >&2
  exit 1
fi

if git -C "$worktree" diff --quiet; then
  echo "$base already has the starting state: demo on cron, develop on the default, the default on cron."
  exit 0
fi
git -C "$worktree" diff --stat
branch=demo-reset-$(date +%Y%m%d-%H%M%S)
git -C "$worktree" switch --quiet -c "$branch"
git -C "$worktree" commit --quiet -am "Put the demo back in its starting state

demo runs on the schedule, develop follows the default, and the default
is the schedule, as the talk starts. Opened by make demo-reset."
git -C "$worktree" push --quiet origin "$branch"
gh pr create --repo "$repo" --base "$base" --head "$branch" \
  --title "Put the demo back in its starting state" \
  --body "Opened by \`make demo-reset\`. Once merged, Argo CD puts \`demo\` back on the schedule, \`develop\` on the default, and the default on the schedule. During the schedule's hours, both environments start again; outside them, they stay at zero."
echo "Merge it to reset the cluster. The schedule's hours are in platform/dev-envs/scale-to-zero/values.yaml."
