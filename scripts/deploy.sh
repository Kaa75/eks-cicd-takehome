#!/usr/bin/env bash
# Build the image, load it into kind, and roll it out with Helm.
# Usage: scripts/deploy.sh <tag> [extra helm args, e.g. --set forceNotReady=true]
# On EKS the image is pushed to ECR instead of "kind load" (docs/aws-path.md).
set -euo pipefail
cd "$(dirname "$0")/.."

TAG="${1:?usage: deploy.sh <tag> [helm args]}"
shift
IMAGE=takehome-app

if [[ "${SKIP_BUILD:-false}" != "true" ]]; then
  docker build -t "$IMAGE:$TAG" app/
fi
kind load docker-image "$IMAGE:$TAG" --name takehome

# --wait: Helm returns only when the new pods are Ready (readiness probe),
# so a broken release fails here instead of serving errors.
helm upgrade --install app deploy/chart \
  --namespace app \
  --set image.repository="$IMAGE" \
  --set image.tag="$TAG" \
  --wait --timeout 3m \
  "$@"

kubectl -n app get pods,svc,hpa,ingress
