#!/usr/bin/env bash
# Prove the NetworkPolicy works: a pod outside the allowed namespaces must NOT
# reach the app, while the ingress path (smoke test) still works.
# Needs a kernel with nftables queue support: works on GitHub's Ubuntu runner,
# not on older WSL2 kernels (see docs/aws-path.md, "NetworkPolicy").
set -euo pipefail

code=$(kubectl run netpol-test --rm -i --quiet --restart=Never \
  --image=curlimages/curl:8.17.0 --namespace default -- \
  curl -s -m 5 -o /dev/null -w '%{http_code}' http://app.app.svc.cluster.local/healthz || true)

if [[ "$code" == "200" ]]; then
  echo "NetworkPolicy FAILED: pod in 'default' namespace reached the app" >&2
  exit 1
fi
echo "NetworkPolicy OK: pod in 'default' namespace was blocked (curl result: ${code:-timeout})"
