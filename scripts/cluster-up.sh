#!/usr/bin/env bash
# Create the kind cluster and the add-ons the app needs. Safe to re-run.
# Used on a laptop and by .github/workflows/deploy.yml.
set -euo pipefail
cd "$(dirname "$0")/.."

CLUSTER=takehome
TRAEFIK_CHART_VERSION=43.0.0
METRICS_SERVER_CHART_VERSION=3.14.0

if ! grep -qx "$CLUSTER" <<<"$(kind get clusters)"; then
  kind create cluster --config scripts/kind-config.yaml --wait 120s
fi
kubectl config use-context "kind-$CLUSTER"

helm repo add traefik https://traefik.github.io/charts >/dev/null
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ >/dev/null
helm repo update traefik metrics-server >/dev/null

# Ingress controller. Stands in for the AWS Load Balancer Controller + ALB.
# (ingress-nginx was retired in March 2026, so it gets no more security fixes.)
helm upgrade --install traefik traefik/traefik \
  --version "$TRAEFIK_CHART_VERSION" \
  --namespace traefik --create-namespace \
  --set service.spec.type=NodePort \
  --set ports.web.nodePort=30080 \
  --set ports.websecure.expose.default=false \
  --wait

# metrics-server feeds CPU numbers to the HPA. On kind the kubelet uses a
# self-signed certificate, hence --kubelet-insecure-tls (kind only; EKS
# installs metrics-server as a managed add-on with proper TLS).
helm upgrade --install metrics-server metrics-server/metrics-server \
  --version "$METRICS_SERVER_CHART_VERSION" \
  --namespace kube-system \
  --set 'args={--kubelet-insecure-tls}' \
  --wait

kubectl apply -f deploy/namespace.yaml

# The app secret. Value comes from the environment (a GitHub secret in CI);
# on a laptop a random one is made. It is never written to a file.
if ! kubectl -n app get secret app-secret >/dev/null 2>&1; then
  API_KEY="${API_KEY:-$(openssl rand -hex 16)}"
  kubectl -n app create secret generic app-secret --from-literal=API_KEY="$API_KEY" >/dev/null
  echo "created secret app-secret (value not shown)"
fi

echo "cluster ready: kind-$CLUSTER"
