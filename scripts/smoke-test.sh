#!/usr/bin/env bash
# Call the app through the ingress, like a user would.
# Usage: scripts/smoke-test.sh <expected version> [base url]
# Exit code 0 = healthy and serving the expected version.
set -euo pipefail

EXPECTED="${1:?usage: smoke-test.sh <expected version> [url]}"
URL="${2:-http://localhost:8081}"

for attempt in $(seq 1 10); do
  ready=$(curl -s -o /dev/null -w '%{http_code}' "$URL/readyz" || true)
  body=$(curl -s "$URL/" || true)
  if [[ "$ready" == "200" && "$body" == *"\"version\":\"$EXPECTED\""* ]]; then
    echo "smoke test passed: $body"
    exit 0
  fi
  echo "attempt $attempt: /readyz=$ready body=${body:-<none>}"
  sleep 3
done

echo "smoke test FAILED for version $EXPECTED" >&2
exit 1
