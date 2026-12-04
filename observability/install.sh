#!/usr/bin/env bash
# Install monitoring on the local kind cluster and connect the app to it.
# Run after scripts/cluster-up.sh and scripts/deploy.sh. Safe to re-run.
set -euo pipefail
cd "$(dirname "$0")/.."

CHART_VERSION=94.4.2

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null
helm repo update prometheus-community >/dev/null

# Release name must stay "kube-prometheus-stack": Prometheus picks up
# ServiceMonitors and PrometheusRules that carry this release label.
helm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --version "$CHART_VERSION" \
  --namespace monitoring --create-namespace \
  --values observability/values.yaml \
  --wait --timeout 10m

# Alert rules and the dashboard.
kubectl apply -f observability/alerts.yaml
kubectl -n monitoring create configmap app-dashboard \
  --from-file=app-dashboard.json=observability/dashboard.json \
  --dry-run=client -o yaml |
  kubectl label --local -f - grafana_dashboard=1 -o yaml |
  kubectl apply -f -

# Tell Prometheus to scrape the app (adds the chart's ServiceMonitor).
helm upgrade app deploy/chart --namespace app --reuse-values \
  --set serviceMonitor.enabled=true --wait

cat <<'EOF'

Monitoring ready.
  Grafana:     kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80
               open http://localhost:3000  (user: admin)
               password: kubectl -n monitoring get secret kube-prometheus-stack-grafana -o jsonpath='{.data.admin-password}' | base64 -d
  Prometheus:  kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090
               open http://localhost:9090/alerts
EOF
