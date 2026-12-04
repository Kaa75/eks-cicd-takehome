#!/usr/bin/env bash
# Roll the app back to the last good release, then smoke test it.
# "Last good" = the newest revision older than the current one that Helm
# installed successfully. Its status depends on how the new release failed:
#   - Helm --wait failed (pods never Ready): old one is still "deployed"
#   - Helm succeeded but the smoke test failed: old one is "superseded"
# Failed revisions are never picked.
# Exit 1 if there is nothing to roll back to (for example the first deploy).
set -euo pipefail
cd "$(dirname "$0")/.."

current=$(helm -n app history app -o json | jq '[.[].revision] | max')
target=$(helm -n app history app -o json |
  jq --argjson cur "$current" \
    '[.[] | select(.revision < $cur and (.status == "deployed" or .status == "superseded"))]
     | last | .revision // empty')

if [[ -z "$target" ]]; then
  echo "no earlier good release to roll back to (current revision $current)" >&2
  exit 1
fi

echo "rolling back from revision $current to revision $target"
helm -n app rollback app "$target" --wait --timeout 3m

# The image tag of the restored release is the version we expect to see.
version=$(kubectl -n app get deploy app -o jsonpath='{.spec.template.spec.containers[0].image}' | cut -d: -f2)
bash scripts/smoke-test.sh "$version" "${SMOKE_URL:-http://localhost:8081}"
helm -n app history app
