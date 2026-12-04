#!/usr/bin/env bash
# Stress tests against the local kind cluster. Results go to docs/proof/.
#   loadtest/run.sh autoscale   HPA must scale 2 -> 5 under load
#   loadtest/run.sh rollout     helm upgrade under load must drop 0 requests
#   loadtest/run.sh breakpoint  raise req/s until p95 > 500 ms or errors > 1%
#   loadtest/run.sh overload    2,000 req/s for 2 min: how it fails and recovers
# k6 runs in Docker on the "kind" network and calls the node's ingress port.
set -euo pipefail
cd "$(dirname "$0")/.."

PROFILE="${1:?usage: run.sh autoscale|rollout|breakpoint|overload}"
K6_IMAGE=grafana/k6:2.4.0
PROOF=docs/proof
mkdir -p "$PROOF"

k6() {
  docker run --rm -i --network kind \
    -e PROFILE="$PROFILE" -e BASE_URL=http://takehome-control-plane:30080 \
    "$K6_IMAGE" run --quiet - <loadtest/k6.js
}

# Record HPA and pod count every 10 s while the test runs.
watch_scaling() {
  while true; do
    printf '%s  ' "$(date +%T)"
    kubectl -n app get hpa app --no-headers \
      -o custom-columns='CPU:.status.currentMetrics[0].resource.current.averageUtilization,CURRENT:.status.currentReplicas,DESIRED:.status.desiredReplicas' |
      awk '{printf "cpu=%s%% current=%s desired=%s  ", $1, $2, $3}'
    echo "ready=$(kubectl -n app get deploy app -o jsonpath='{.status.readyReplicas}')"
    sleep 10
  done
}

case "$PROFILE" in
  autoscale | breakpoint | overload)
    watch_scaling >"$PROOF/loadtest-$PROFILE-hpa.txt" &
    WATCH=$!
    trap 'kill $WATCH 2>/dev/null' EXIT
    # breakpoint exits non-zero by design when it finds the limit
    k6 2>&1 | tee "$PROOF/loadtest-$PROFILE-k6.txt" || true
    echo "HPA timeline: $PROOF/loadtest-$PROFILE-hpa.txt"
    if [[ "$PROFILE" == overload ]]; then
      # Recovery: keep recording 60 s after the load stops, then list restarts.
      sleep 60
      kubectl -n app get pods >>"$PROOF/loadtest-$PROFILE-hpa.txt"
    fi
    ;;
  rollout)
    # New tag for the same image: Kubernetes sees a new version and rolls it.
    CUR=$(kubectl -n app get deploy app -o jsonpath='{.spec.template.spec.containers[0].image}')
    NEW_TAG="rollout-$(date +%s)"
    docker tag "$CUR" "takehome-app:$NEW_TAG"
    k6 >"$PROOF/loadtest-rollout-k6.txt" 2>&1 &
    K6=$!
    sleep 30   # let load settle first
    SKIP_BUILD=true scripts/deploy.sh "$NEW_TAG" --set serviceMonitor.enabled=true \
      >"$PROOF/loadtest-rollout-deploy.txt"
    wait $K6 && RESULT=0 || RESULT=$?
    cat "$PROOF/loadtest-rollout-k6.txt"
    echo "rolled $CUR -> takehome-app:$NEW_TAG, k6 exit code $RESULT"
    exit $RESULT
    ;;
  *) echo "unknown profile: $PROFILE" >&2; exit 2 ;;
esac
