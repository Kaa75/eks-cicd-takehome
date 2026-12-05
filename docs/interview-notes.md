# Interview notes

Short answers to rehearse, plus drills for the "change one requirement live" part.
Point at files and proof while answering: it is faster and more convincing.

## 5-minute walkthrough (in this order)

1. **README top**: Option 2, why, and that docs/aws-path.md covers every AWS step.
2. **Architecture diagram**: request path and release path.
3. **A PR run**: four parallel jobs, about 1 minute, Trivy gate, gitleaks.
4. **A deploy run**:
   - SHA tag;
   - `helm --wait`;
   - smoke test checks the version;
   - NetworkPolicy test;
   - proof artifact.
5. **The rollback demo run** and `scripts/rollback.sh`: why it accepts `deployed` or
   `superseded`.
6. **The stress test**: 2 → 5 pods in about 90 s; 0 failed of 34,691 requests during a
   rollout.
7. **Terraform**: OIDC trust policy with the `sub` claim, private nodes, KMS, the
   required reviewer on apply.

## Likely questions

**Why Option 2?** No cost, and the pipeline is still real: the same chart, image and
scripts run against a real Kubernetes API in CI. Everything AWS-specific is written and
validated, and turning it on is a variable plus a documented one-time setup.

**Why Helm over Kustomize?** Release history and `helm rollback`. `--wait` turns a bad
rollout into a failed job. Values files per environment. Cost: templating is less
readable.

**Walk me through OIDC.**
1. The job asks GitHub for a signed JWT (`id-token: write`).
2. `configure-aws-credentials` calls `sts:AssumeRoleWithWebIdentity`.
3. AWS checks the signature against the OIDC provider, then the trust conditions:
   `aud = sts.amazonaws.com` and `sub = repo:<owner>/<repo>:ref:refs/heads/main`.
4. AWS returns 1-hour credentials. No keys are stored anywhere.

*What about a fork?* Its `sub` names the fork's repo and is refused. A PR from this
repo gets `...:pull_request` and can only assume the read-only plan role.

**What stops someone pushing straight to `main`?** A ruleset on `main`: pull request
required, the four `pr.yml` checks must pass, no force push or deletion, no bypass. It
matters because a push to `main` deploys and the AWS roles trust `main`. Zero required
approvals because I work alone; a team would require one, plus CODEOWNERS.

**Why does CI pass the admin ARNs and budget email to Terraform?** Terraform compares
the code and inputs with the state. A missing input falls back to its empty default,
which means "remove it". CI must get the same inputs as the first manual apply. The
email is a secret because logs of a public repository are public.

**How does rollback work? What if there were a DB migration?** Helm keeps revisions.
`rollback.sh` picks the newest earlier revision whose status is `deployed` or
`superseded`, never `failed`.

Why both statuses: when `--wait` fails, Helm leaves the previous release as `deployed`;
when Helm succeeded but the smoke test failed, it is `superseded`.

With a DB, rollback only works if migrations are backward compatible
(expand → migrate → contract). The schema change ships first and works with old and new
code, so the app can roll back without touching the DB.

**Why SHA tags and immutable ECR?** A tag always means the same bytes, so rollback
restores exactly what ran before, and `version` in the response proves what is live.

**How is zero downtime guaranteed?**
- `maxUnavailable: 0` / `maxSurge: 1`: never fewer Ready pods than wanted.
- Readiness probe: traffic only goes to Ready pods.
- `preStop` sleep: the endpoint is removed before the process gets SIGTERM.
- Graceful shutdown timeout 20 s: requests already in flight finish.
- PDB `minAvailable: 1`: node drains cannot take all pods.

Proof: k6 during `helm upgrade`, 0 failed requests.

**Liveness vs readiness?**
- Liveness: is the process stuck? If it fails, the pod is restarted.
- Readiness: can it serve right now? If it fails, the pod is removed from the Service.

Never check a dependency in liveness: if the DB is down, every pod restarts in a loop
and makes the outage worse.

**HPA math.** `desired = ceil(current × currentUtilisation / target)`. Utilisation is
relative to the CPU **request** (100m), which is why requests are required.
metrics-server provides the numbers.

Example from the test: 2 pods at 135% → ceil(2 × 135 / 70) = 4.

Scale-down waits 5 minutes by default (stabilisation window), so short dips do not
thrash.

**What did the stress test find?** At 60 virtual users the HPA was at max (5) with pods
at about 200% of their request. Latency was still fine, because the limit is 500m, but
nothing was left to scale. On EKS: Karpenter plus a higher max, or a bigger request so
70% means more.

**Secret path end to end.**
- kind: GitHub secret `APP_API_KEY` → Kubernetes Secret `app-secret` → env var
  `API_KEY` → `/readyz` 200. Never logged; a unit test checks it.
- EKS: Secrets Manager → CSI driver using the app's Pod Identity role → the same
  Kubernetes Secret.

A Kubernetes Secret is base64, not encryption. On EKS, etcd encrypts Secrets with KMS
(envelope encryption), and RBAC limits who can read them.

**Pod Identity vs IRSA?** Both give a pod AWS credentials without keys.

- IRSA: one OIDC provider per cluster, and the trust policy names the service account.
- Pod Identity: an agent on the node, roles trust `pods.eks.amazonaws.com`, and the
  association binds role ↔ namespace/service account. Roles are reusable across
  clusters, and sessions are tagged with namespace and pod. Simpler.

**What does a NetworkPolicy do without CNI support?** Nothing, silently. That is why
there is `netpol-test.sh`: it proves enforcement, not just that the object exists.
My laptop (WSL2 kernel) does not enforce; the GitHub runner does. On EKS, the VPC CNI
network policy agent is turned on in Terraform.

**How do private nodes pull from ECR?** Through the NAT gateway. In production, use VPC
endpoints (ECR API, ECR DKR, S3 gateway, STS): cheaper and no internet path.

**Trivy fails on a CRITICAL with no fix?** `--ignore-unfixed`: block only what can be
fixed. A real exception goes in `.trivyignore` with a reason and expiry, reviewed in
the PR. HIGH is reported but not blocking. That is a choice, and easy to tighten.

**Why one NAT? Why no DynamoDB?**
- One NAT: cost. Risk: AZ failure stops egress. Production: one per AZ.
- No DynamoDB: S3 native lockfile (Terraform 1.10+) does the locking.

**Why is the Terraform role admin?** It creates IAM, KMS, EKS and VPC, so a
least-privilege policy is large and brittle. The control is the trust: only jobs in
GitHub environment `production`, which needs a reviewer. Production: narrow it, and
add permission boundaries.

**What is not done?** README part 7: no AWS apply, no EKS deploy step, LB controller
IAM and CSI wiring not written. Be upfront, and point at aws-path.md.

## Live-change drills (aim: under 10 minutes each)

Show the loop each time: change → branch → PR → checks green → merge → deploy run →
verify. `main` rejects direct pushes.

| Change | Where | Verify |
|---|---|---|
| HPA target 70% → 50% | `deploy/chart/values.yaml` `autoscaling.targetCPUUtilizationPercentage` | `kubectl -n app get hpa` shows `/50%` |
| Min replicas 2 → 3 | `autoscaling.minReplicas` (not `replicas`: the HPA owns the count) | 3 pods; PDB still `minAvailable 1` |
| New config value as env var | add to `config:` in values.yaml, `configmap.yaml`, env in `deployment.yaml` | `kubectl exec` → `env`; or expose it in `/` and add a test |
| New endpoint, e.g. `/info` | `app/main.py` + test in `test_main.py`; add to the ingress path list if public | `pytest`; smoke test; `curl localhost:8081/info` |
| Make Trivy also block HIGH | `pr.yml` and `deploy.yml`: `severity: CRITICAL,HIGH` on the gate step | the PR job stays green (no fixable HIGH on 2026-12-05; re-check before the call) |
| Allow deploys from tags `v*` too | OIDC trust `sub` add `repo:<r>:ref:refs/tags/v*` with `StringLike`; `deploy.yml` `on.push.tags` | `terraform validate`; explain why `StringLike` is needed |
| Restrict API endpoint to a new CIDR | `API_ALLOWED_CIDRS` var / `api_allowed_cidrs` | validation refuses `0.0.0.0/0` |
| Second node group (e.g. spot) | `eks_managed_node_groups` in `infra/eks.tf`, `capacity_type = "SPOT"` | `terraform validate` + plan |
| Change memory limit | `resources.limits.memory` in values.yaml | rollout under k6 still 0 failed (`loadtest/run.sh rollout`) |
| Add an alert | `observability/alerts.yaml` | Prometheus `/alerts` shows it; `kubectl apply` |

**Before the call:** run `scripts/cluster-up.sh` and deploy once, so the cluster is
warm. Keep Grafana port-forwarded and the latest green runs open in tabs.
