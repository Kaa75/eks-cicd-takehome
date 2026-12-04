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

## Test 3: breakpoint, the real maximum (`loadtest/run.sh breakpoint`)

Open model: k6 sends a set number of requests per second, rising in a straight
line from 50 to 2,000 req/s over 10 min, whatever the latency. It stops itself
when p95 > 500 ms or errors > 1%. Requests served per second and in-app p95
come from Prometheus.

| | Run 1 (started at 2 pods) | Run 2 (started at 5 pods, liveness fix) |
|---|---|---|
| Stopped by | p95 517 ms after 362 s | p95 507 ms after 394 s |
| Highest rate served | ~1,090 req/s | ~1,165 req/s |
| In-app p95 until then | 5 ms | 5 ms |
| Failed requests | 0 | 0 |
| CPU at the end | ~435% of request (~435m of 500m limit) | ~477% of request |

**Maximum on this setup: about 1,100 req/s** (5 pods, 500m CPU limit each,
one kind node on a 16-core laptop that also runs Traefik and k6). Past that,
pods hit their CPU limit, requests queue, and p95 jumps from 5 ms to about 2 s.
Each request costs about 2 millicores (5 × ~435m ÷ ~1,090 req/s).

Capacity in plain numbers:

| Level | req/s | Why |
|---|---|---|
| Planned (HPA target) | ~175 | 5 pods × 70m ÷ 2m per request; above this the HPA has no pods left to add |
| Proven with steady load | ~575 | Test 1, p95 5 ms |
| Breaking point | ~1,100 | Test 3, pods at their CPU limit |

### What broke first, and what changed

Run 1 showed `/healthz` taking longer than the 1 s liveness timeout on busy pods
(liveness failures, no restart yet). Three misses in a row would have restarted
those pods, which removes capacity and pushes more load on the rest. That is a
crash cascade under load. Busy is not stuck, so the liveness probe now allows 5 s
per check (`deploy/chart/templates/deployment.yaml`). Run 2 had no liveness
failures.

Still open: readiness also times out under overload. At the end of run 2,
3 of 5 pods were briefly marked not ready, so the other 2 took all the traffic.
Removing an overloaded pod from service is correct, but when all pods are equally
overloaded it makes things worse. The fix is to never reach that point:

- rate limiting at the ingress or WAF, so excess requests get a fast 429;
- `maxReplicas` above the breaking load;
- node autoscaling on EKS.

Files: `loadtest-breakpoint-k6.txt` (run 2) and `loadtest-breakpoint-hpa.txt` (run 2).

## Test 4: overload, 2,000 req/s for 2 min (`loadtest/run.sh overload`)

About 1.8× the breaking point, on purpose. There are no pass/fail thresholds: the
point is to see how it fails and whether it recovers. Clients give up after 10 s.
Run twice: first with no protection, then with a Traefik rate limit of 800 req/s
per client IP and a burst of 200 (`deploy/chart/templates/ratelimit.yaml`).

| | Before (no limit) | After (rate limit 800/s) |
|---|---|---|
| Requests k6 could send | 87,464 of 240,000 (all 3,000 VUs stuck waiting) | 240,001 of 240,000 |
| 200 OK | 55,447 (**~444/s**) | 96,087 (**~800/s**) |
| 429 Too Many Requests | 0 | 143,914 (~1,200/s, answered at once) |
| 5xx | 20,283 | 0 |
| No answer (timeout) | 11,734 | 0 |
| p95 latency (all responses) | 10 s (timeouts) | 6 ms |
| Pods Ready during the test | dropped to 1 of 2, then 4 of 5 several times | 5 of 5 the whole time |
| Liveness failures / restarts | 4 failures, 0 restarts | 0 / 0 |
| Recovery after load stopped | ~30 s | immediate |

What this shows:

- **Overload lowers useful throughput.** With no limit, the app served only ~444
  good responses per second, far below the ~1,100 it can do. Its time went on
  requests that later timed out, and on pods dropping out of service and coming
  back. Traefik's 5xx are its answer when no Ready pod is left.
- **Shedding at the edge keeps the app in its safe zone.** Excess requests are
  rejected in microseconds, before they reach the app, so the pods run at about
  360% of their CPU request (under their limit) and every accepted request is fast.
  A client getting 429 can retry with backoff. A client waiting 10 s for nothing
  cannot.
- **The new 5 s liveness timeout held:** liveness checks failed under overload,
  but never three in a row, so no pod was restarted.

Caveats:

- The "before" run started at 2 pods and "after" at 5 (the HPA had not scaled
  down yet). 2,000 req/s is far above what 5 pods can serve, so "before" would
  still have collapsed at 5 pods.
- The "after" run had 2 readiness probe timeouts in the first seconds (the burst
  hitting at once). No pod left service.
- The limit is per client IP. k6 is one IP, so here it acts as a global limit.
  Against many clients (a real spike or a DDoS), per-IP limits are not enough.
  You also need a global limit (Traefik's Redis-backed rate limit, AWS WAF rate
  rules, CloudFront), capacity headroom (`maxReplicas`, node autoscaling) and
  ideally a bounded queue in the app.

Files: `loadtest-overload-{before,after}-{k6,hpa}.txt`.
