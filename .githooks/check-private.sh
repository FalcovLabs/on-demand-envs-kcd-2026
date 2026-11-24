#!/usr/bin/env bash
# Stops values tied to one AWS account or one person's domain from being
# committed: AWS account IDs (12 digits, also inside ARNs) and the DOMAIN
# set in local.mk. .gitignore keeps whole files such as state and
# kubeconfigs out; this checks what is written in the other files.
#
# It doesn't look for secrets such as API tokens. Keep those out of files
# altogether, as the README does with read -rs.
#
# make lint runs it on every file Git would commit. The pre-commit hook
# (make hooks) runs it with --staged, on what is about to be committed.
#
# Usage: .githooks/check-private.sh [--staged]

set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

if [[ ${1:-} == --staged ]]; then
  where=--cached
else
  # Tracked files, and new files not added yet. Ignored files are skipped.
  where=--untracked
fi

failed=0

# An account ID is 12 digits with no letter or digit right next to them,
# which leaves out commit SHAs and other hashes. Checksum and lock files
# are made of hashes only.
if git grep -nIE "$where" '(^|[^0-9A-Za-z])[0-9]{12}([^0-9A-Za-z]|$)' \
  -- . ':!*.sum' ':!*.terraform.lock.hcl'; then
  echo "These lines look like AWS account IDs. Use a variable instead." >&2
  failed=1
fi

# make passes DOMAIN, which may come from its command line. Run on its own,
# as by the hook, the script reads it from local.mk.
domain=${DOMAIN:-}
if [[ -z $domain && -f local.mk ]]; then
  domain=$(sed -n 's/^[[:space:]]*DOMAIN[[:space:]]*[:?]*=[[:space:]]*//p' local.mk | tail -n 1)
fi
if [[ -n $domain ]] && git grep -nIiF "$where" -e "$domain" -- .; then
  echo "These lines contain your domain, $domain. Write <domain> or dev.example.com instead." >&2
  failed=1
fi

exit "$failed"
