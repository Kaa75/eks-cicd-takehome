# Stress test results (local kind, 2026-12-04)

k6 2.4.0 in Docker on the `kind` network, calling `GET /` through Traefik.
Each virtual user (VU) sends a request, then waits 100 ms. Run with `loadtest/run.sh <profile>`.
Pod sizing: CPU request 100m, limit 500m. HPA min 2, max 5, target 70% CPU.

## Test 1: autoscale (`loadtest/run.sh autoscale`)

Ramp 20 VUs (4 min) then 60 VUs (4 min), 9 min total.

| Result | Value |
|---|---|
| Requests | 184,961 (342 req/s average) |
| Failed requests | 0 (0.00%) |
| Latency p95 / max | 5.13 ms / 763 ms |
| Scale-out | 2 → 5 pods in ~90 s (17:15:08 CPU 75% → 17:16:42 5 ready) |

Timeline: `loadtest-autoscale-hpa.txt`. Full k6 output: `loadtest-autoscale-k6.txt`.

Finding: at 60 VUs the HPA sat at max (5 pods) with average CPU around 200% of
the request, i.e. ~200m per pod of a 500m limit. Latency stayed low, so the pods
had headroom up to their limit, but the HPA could not add more. If that lasted
10 minutes, `AppAtMaxReplicas` would fire. Next step: raise `maxReplicas` (on EKS,
together with node autoscaling) or a larger CPU request so the 70% target means more.

## Test 2: zero-downtime rollout (`loadtest/run.sh rollout`)

20 VUs for 3 min; after 30 s, `helm upgrade` to a new image tag
(all 5 pods replaced, one at a time: maxSurge 1, maxUnavailable 0).

| Result | Value |
|---|---|
| Requests | 34,691 (193 req/s) |
| Failed requests | **0** (threshold `rate==0` passed) |
| Latency p95 / max | 4.89 ms / 39.6 ms |

Why no requests failed: a new pod gets traffic only after `/readyz` passes, an old
pod stays in service until a new one is ready, and `preStop` sleep keeps the old
pod serving while the ingress stops sending it traffic.
Output: `loadtest-rollout-k6.txt`, `loadtest-rollout-deploy.txt`.
