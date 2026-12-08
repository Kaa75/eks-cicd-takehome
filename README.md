# EKS + CI/CD take-home

A small FastAPI service, packaged with a Helm chart and shipped by GitHub Actions.
Infrastructure for Amazon EKS is written in Terraform.

**Cost option: Option 2 (free).** Everything runs on [kind](https://kind.sigs.k8s.io/),
both on a laptop and inside the GitHub Actions runner. Terraform is complete and checked
in CI (`fmt`, `validate`, `tflint`, `trivy config`) but not applied. Every AWS-only step
is written up in [docs/aws-path.md](docs/aws-path.md): why it is needed, how to turn it
on step by step, how to verify it, and what runs on kind meanwhile.

Proof of the running system is in [docs/proof/](docs/proof/):

- deploy output: pods, HPA, curl;
- a rollback demo from CI;
- stress test results;
- screenshots in [docs/imgs/](docs/imgs/):
  - `CICD.png`: workflow runs on `main` and pull requests;
  - `CICD2.png`: a Terraform run approved in the `production` environment;
  - `Graphana1.png`, `Graphana2.png`: dashboard during the stress test (requests, latency,
    HPA 2 to 5, CPU, memory);
  - `Trivy.png`, `Trivy1.png`, `Trivy2.png`: the Trivy gate demo
    (`scripts/trivy-gate-demo.sh`): clean app image, a fixable CRITICAL that fails with
    exit code 1, and the unfixed-vulnerability check.

## Repository layout

```
app/                service code, unit tests, Dockerfile
infra/              Terraform: VPC, EKS, ECR, KMS, OIDC roles, app secret, budget, CI runner
infra/bootstrap/    S3 bucket for remote state (run once)
deploy/chart/       Helm chart (values.yaml = kind, values-eks.yaml = EKS overrides)
deploy/namespace.yaml  namespace with Pod Security "restricted"
deploy/secret.example.yaml  shape of the app Secret, placeholder value only
.github/workflows/  pr.yml, deploy.yml, terraform.yml  (+ dependabot.yml)
scripts/            kind cluster up/down, deploy, smoke test, rollback, NetworkPolicy test
observability/      Prometheus + Grafana on kind: dashboard and alert rules
loadtest/           k6 stress tests (autoscaling, zero-downtime rollout)
docs/               architecture, AWS path, proof, screenshots
```

`scripts/`, `observability/` and `loadtest/` are additions to the suggested layout. Each
one is a single concern a reviewer can find by name.

---

## 1. Architecture

Full diagrams (kind today, AWS target) and the request and release paths are in
[docs/architecture.md](docs/architecture.md). Short version:

```mermaid
flowchart LR
  pr[Pull request<br/>lint, tests, Terraform checks,<br/>image + Trivy, secret/IaC scans] -->|merge| main[deploy.yml on main]
  main -->|image tag = git SHA| reg[(kind load<br/>EKS: ECR)]
  main -->|helm upgrade --wait| k8s
  main -->|smoke test fails| rb[helm rollback<br/>to last good]
  subgraph k8s[Kubernetes: kind / EKS]
    ing[Ingress<br/>Traefik / ALB] --> svc[Service] --> pods[app pods 2-5<br/>HPA @ 70% CPU]
    cfg[ConfigMap + Secret] -.-> pods
    np[NetworkPolicy] -.-> pods
  end
  prom[Prometheus + Grafana] -.scrape /metrics.-> pods
```

**The app** ([app/main.py](app/main.py)):

| Endpoint | Purpose |
|---|---|
| `GET /` | `{"message": GREETING, "version": APP_VERSION}`: greeting from a ConfigMap, version = image tag |
| `GET /healthz` | liveness: the process is up |
| `GET /readyz` | readiness: 200 only once the API key (from a Secret) is loaded |
| `GET /metrics` | Prometheus metrics: request count and latency by route |

Logs are JSON, one line per request. The secret value is never logged; only
`api_key_configured: true` is. A unit test asserts this.

## 2. Prerequisites and deploy from zero

**Tools** (versions used):

- Docker
- [kind](https://kind.sigs.k8s.io/) 0.33
- kubectl
- [Helm](https://helm.sh/) 4.x
- Python 3.12, for unit tests only
- bash (on Windows: Git Bash)
- [jq](https://jqlang.org/), used by `scripts/rollback.sh` (on Windows: `winget install jqlang.jq`)
- Terraform ≥ 1.10, for the infra checks only (built with 1.14)

k6 runs from its Docker image, so it needs no install.

**On a laptop, from nothing (about 5 minutes):**

```bash
git clone https://github.com/Kaa75/eks-cicd-takehome.git && cd eks-cicd-takehome

scripts/cluster-up.sh                 # kind cluster, Traefik, metrics-server, namespace, app-secret
scripts/deploy.sh "$(git rev-parse --short HEAD)"   # build, kind load, helm upgrade --install --wait
scripts/smoke-test.sh "$(git rev-parse --short HEAD)"
curl localhost:8081/                  # {"message":"hello from kind","version":"<sha>"}
```

`cluster-up.sh` creates the Secret from `$API_KEY` if set, else from a random value. The
value is never printed or written to a file. The Secret's manifest is shown, with a
placeholder value, in [deploy/secret.example.yaml](deploy/secret.example.yaml).

**Optional extras:**

```bash
observability/install.sh              # Prometheus + Grafana, dashboard, alert rules
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80
#   http://localhost:3000, user admin, password:
#   kubectl -n monitoring get secret kube-prometheus-stack-grafana -o jsonpath='{.data.admin-password}' | base64 -d
loadtest/run.sh autoscale             # k6: HPA must scale 2 -> 5 (9 min)
loadtest/run.sh rollout               # k6: helm upgrade under load must drop 0 requests (3 min)
loadtest/run.sh breakpoint            # k6: raise req/s until p95 > 500 ms: the real max (~7 min)
loadtest/run.sh overload              # k6: 2,000 req/s for 2 min, rate limit sheds the excess (~3.5 min)
scripts/rollback.sh                   # roll back to the last good Helm revision + smoke test
```

**Through CI** (what the brief means by "ship"):

1. Open a PR. `pr.yml` runs four parallel jobs in about 1 minute:
   - app lint and tests;
   - Terraform fmt, validate and tflint (plan when AWS is on);
   - image build with a Trivy gate;
   - gitleaks, `trivy config`, `helm lint` and kubeconform, on the chart with both the
     kind values and `values-eks.yaml`.
2. Merge. `deploy.yml` builds the image tagged with the commit SHA, runs the Trivy gate,
   creates a kind cluster, deploys with `helm --wait`, then runs:
   - a smoke test that checks the served version equals the SHA;
   - the NetworkPolicy test;
   - a wait for the HPA.

   It uploads the proof as an artifact. If the smoke test fails, it rolls back.
   With `AWS_ENABLED`, a second job, `deploy-eks`, then deploys the same image to EKS
   from a CodeBuild runner inside the VPC, with the same smoke test and rollback.
3. **Rollback demo:** Actions → deploy → Run workflow → tick `simulate_bad_release`.
   After a good deploy it ships a release whose readiness always fails. Helm `--wait`
   times out while the old pods keep serving, then `rollback.sh` restores the last good
   revision. Output: [docs/proof/rollback-proof.txt](docs/proof/rollback-proof.txt).
4. Infra: `terraform.yml` plans on changes to `infra/` and saves the plan. The `apply`
   job uses GitHub environment `production`, which needs a reviewer's approval, and
   applies that saved plan. If the state changed since, it fails as stale.

**On AWS:** follow [docs/aws-path.md](docs/aws-path.md) sections 1 to 6 in order:

1. state bucket;
2. first apply by hand, then the GitHub variables;
3. OIDC;
4. ECR;
5. EKS deploy;
6. secrets.

## 3. Destroy

- **kind:** `scripts/cluster-down.sh` deletes the cluster and everything in it.
- **AWS:** order matters. Uninstall the app first, so the ALB and its ENIs go before the
  VPC, then empty ECR, then `terraform destroy`. The state bucket goes last, and only if
  you are done for good. Exact commands are in
  [docs/aws-path.md §9](docs/aws-path.md#9-budget-alert-and-safe-teardown).

## 4. Cost option

**Option 2: free.** No AWS account is used.

- The Terraform is complete and validated.
- Workflows run the real pipeline against a kind cluster on the GitHub runner.
- The Terraform `apply` job waits for approval and then stops with a message.

Every AWS step in the workflows already exists and is switched off by the variable
`AWS_ENABLED`. Turning it on is the list in docs/aws-path.md §2.

If applied, the stack would cost roughly $150/month in `eu-west-1`: the EKS control plane
about $73, plus a NAT gateway, one t3.medium node, an ALB and logs.
`infra/budget.tf` adds a budget alert at 80% of forecast and 100% of actual spend when
`budget_email` is set.

## 5. Decisions and trade-offs

### Assumptions

Where the brief was open, or where a strict reading would hurt, this is what I assumed:

- **"Fails on critical vulnerabilities" = fails on *fixable* CRITICAL.** The gate runs
  Trivy with `--severity CRITICAL --ignore-unfixed --exit-code 1`. A CRITICAL with no
  fixed version yet cannot be fixed by upgrading, and blocking on it would block every
  release until upstream ships a patch. Those are still listed in the report step (HIGH
  and CRITICAL, not blocking). Demo: `scripts/trivy-gate-demo.sh`. The app image passes,
  an image with a fixable CRITICAL (PyYAML 5.3.1, CVE-2020-14343) fails with exit code 1,
  and the unfixed ones are shown separately.
- **"`terraform plan` on pull request" needs AWS access from PRs.** PRs from forks get no
  OIDC token (GitHub does not issue one to fork PRs), so plan runs only for PRs from this
  repository. Plan output can also show resource details in the logs. Mitigations:
  - a separate role, `gha-plan`, trusted only for this repo's pull requests and `main`,
    that can change nothing and reads only what a plan needs (see below);
  - `-lock=false`, since plan never writes;
  - no secret values in Terraform: the app secret's value is set outside it, so it is
    never in state or plan output.

  Under Option 2 the step exists but is switched off (`AWS_ENABLED`).
- **"Deployment (2 replicas)" + "HPA min 2".** The Deployment has no `replicas` field,
  and the HPA's `minReplicas: 2` keeps 2 pods. If both set the count, every
  `helm upgrade` resets it to 2 while the HPA may have scaled up.
- **No domain, so HTTP on kind.** HTTPS is designed for EKS (ALB + ACM certificate,
  `values-eks.yaml`) but needs a real domain.
- **Rollback "to the last good version" under Option 2** works within one pipeline run:
  each deploy creates a new kind cluster, so there is no release history from an earlier
  run. On a persistent EKS cluster, Helm history covers earlier deploys too.

### Decisions

| Decision | Why | Trade-off |
|---|---|---|
| **FastAPI**, single uvicorn worker per pod | Small, typed, easy to test. Scale by pods (HPA), not by workers, so CPU per pod maps cleanly to the HPA target | One worker can use only one core; fine at 500m limit |
| **Helm** over Kustomize | `helm rollback` gives "back to the last good release" with history, and `--wait` makes a failed rollout fail the job. One chart, a values file per environment | Templates are harder to read than plain YAML |
| **Image tag = git SHA**, ECR immutable | A tag always means the same bytes, so a rollback is exact, and the served `version` proves which commit is live | No "latest"; you always deploy a specific commit |
| **Zero-downtime rollout:** `maxUnavailable 0`, `maxSurge 1`, readiness probe, `preStop` sleep, PDB `minAvailable 1` | Old pods serve until a new pod is Ready. The pre-stop sleep covers the gap while the ingress stops routing to a terminating pod. Proven: 0 failed of 34,691 requests during a rollout | Rollouts are one pod at a time, so slower |
| **No `replicas` in the Deployment** | The HPA owns the count. Otherwise every `helm upgrade` resets it to 2 mid-traffic | |
| **Secret not in the chart** (`existingSecret`) | Chart and Git never hold a secret value. kind: created from a GitHub secret. EKS: synced from Secrets Manager via Pod Identity | One more moving part outside Helm |
| **Hardened pods:** non-root uid 10001, read-only root FS, all capabilities dropped, seccomp, no service-account token; namespace enforces Pod Security `restricted` | Limits what a compromised app can do. The namespace rejects any pod that is not hardened | `/tmp` needs an `emptyDir` |
| **NetworkPolicy:** ingress only from the ingress controller and monitoring, egress only DNS | The app calls nothing, so it should reach nothing. Stops lateral movement | Must be updated when the app gains a dependency. On EKS the ALB needs a CIDR rule |
| **Community Terraform modules** (vpc, eks), pinned | Hundreds of resources with sharp edges, widely reviewed. This repo holds only our decisions | Less control over internals; upgrades need reading changelogs |
| **One NAT gateway** | About half the NAT cost | Private subnets lose egress if that AZ fails |
| **S3 native state locking** (no DynamoDB) | One fewer resource to create, pay for and secure | Needs Terraform ≥ 1.10 |
| **Apply the approved plan file**, passed between jobs as an encrypted artifact | What is applied is exactly what the reviewer read; a stale plan fails. Encrypted because a plan holds sensitive values and artifacts of a public repo can be downloaded | One more secret (`TF_PLAN_PASSPHRASE`). "Stale" means the state changed: a change made by hand in the console is not detected |
| **GitHub OIDC, three roles** | No AWS keys stored anywhere. `sub` claim pins each role to where it runs: PR and `main` (plan), `main` (deploy), `production` env (apply) | `gha-terraform` is admin; the control is the required reviewer |
| **Private nodes, public API endpoint limited to given CIDRs** (`0.0.0.0/0` refused by validation), IMDSv2 hop limit 1, KMS for Secrets/ECR/logs, audit logs on | Defence in depth for the cluster | Turning the public endpoint off entirely would need a VPN for humans (CI already uses a runner in the VPC) |
| **CodeBuild runner inside the VPC** for the EKS deploy | The runner goes to the cluster, over the private endpoint: CI never changes who may reach the API, and the deploy role gains no cluster rights | More infrastructure than opening the runner's IP for a moment. Public repo, so the runner is guarded outside the workflow files: AWS starts it only for the owner's GitHub account, and fork workflows need approval (aws-path.md §5) |
| **Trivy gate on fixable CRITICAL only** (HIGH reported, not blocking) | Blocks what can be fixed now, does not block a release on CVEs with no patch | A HIGH can ship; it is visible in the log |
| **`main` protected** by a repository ruleset: pull request required, all four `pr.yml` checks must pass, no force push or deletion, no bypass | A push to `main` deploys, and the AWS roles trust `main`, so nothing may reach it unchecked | Zero required approvals because I work alone; a team would require one, plus CODEOWNERS for `infra/` and `.github/` |
| **All actions pinned by commit SHA**, read-only default token, Dependabot | A moved tag cannot inject code into the pipeline; Dependabot keeps pins fresh | SHA pins need the bot to stay current |
| **Rate limit at the ingress** (Traefik, 800 req/s per IP, below the measured ~1,100 max) | Excess load gets a fast 429 instead of queueing and toppling the pods. Measured: at 2,000 req/s, 0 errors/timeouts vs 36% without it | Per IP only; a wide spike needs a global limit (WAF). The number must be re-measured when the app changes |
| **Traefik** on kind instead of ingress-nginx | ingress-nginx was retired in March 2026 (no more security fixes) | Differs from the ALB on EKS; the chart handles both |
| **kube-prometheus-stack** for observability | One install gives Prometheus, Grafana and kube-state-metrics, and the same alert rules work on AMP later | Heavy for a laptop (Grafana needed a 512Mi limit) |

### The plan role: a custom policy

A pull request runs code nobody has reviewed, and that code gets the plan role's
credentials. So the role should read as little as possible.

- **Before:** the AWS managed `ReadOnlyAccess` policy, plus decrypt through S3 with any
  key. Any pull request from a branch of this repository could read every S3 object in the
  account, the state bucket included, as well as parameters, tables and logs.
- **Now:** a custom policy in [infra/github-oidc.tf](infra/github-oidc.tf). Describe and
  get actions for the resource types this stack manages, one state file, and decrypt with
  that bucket's key only. No `GetSecretValue`.
- **Why not a protected environment instead:** approval controls *who may start* a plan,
  but an approved plan would still hold `ReadOnlyAccess`, and every pull request would
  wait for a click. The custom policy limits *what can be read*, which is the actual risk.
- **What is left:** a pull request can still read this stack's state, because a plan needs
  it, and can describe resources of the listed types account-wide. The state holds no app
  secret, but it does hold the budget email if one is set. Adding a required reviewer for
  plans would close this; for a one-person repository I did not.
- **Not tested against AWS:** the action list comes from the resources in the code. The
  first real plan may stop with `AccessDenied` for a missing read action; the fix is to
  add that one action.

## 6. What I would add for production (priority order)

1. **Turn on the AWS path**:
   - apply with state in S3;
   - real `terraform plan` on PRs;
   - first run of the EKS deploy job, with ALB + ACM TLS;
   - Secrets Manager via the CSI driver.

   Without this, nothing is in the cloud. All steps are in docs/aws-path.md.
2. **Alert routing and SLOs**: Alertmanager to PagerDuty/Slack, an availability and
   latency SLO with burn-rate alerts instead of fixed thresholds, persistent metrics
   (AMP or Prometheus with storage), and logs to CloudWatch.
3. **Node autoscaling** (Karpenter), a higher HPA max, and a **global rate limit**
   (AWS WAF rate rule on the ALB). The stress test hit the 5-pod cap at about
   575 req/s and broke at about 1,100 req/s. At 2,000 req/s with no limit, only
   ~444 req/s were served; the per-IP Traefik limit added on kind serves 800 req/s
   cleanly and answers the rest with 429. Per IP is not enough against many clients
   (docs/proof/loadtest-results.md, docs/aws-path.md §10).
4. **Supply chain**: sign images with cosign in CI and enforce signatures plus Pod
   Security with an admission policy (Kyverno). Generate an SBOM per image.
5. **Separate environments**: staging and production as separate AWS accounts with the
   same Terraform, promoting the same image digest. GitOps (Argo CD) for drift
   detection.
6. **Network hardening**: VPC endpoints for ECR, S3, STS and Secrets Manager (less NAT
   traffic, no internet path), a NAT gateway per AZ, WAF on the ALB, and the public API
   endpoint turned off (CI already deploys through the private one).
7. **Narrow `gha-terraform`** from AdministratorAccess to the services the stack
   uses, and use permission boundaries for the IAM roles it creates.
8. **Backups and DR**: Velero for cluster state (the app is stateless, so this matters
   once it is not), and a tested restore of the Terraform state.

## 7. Not finished, and time spent

**Not finished:**

- Nothing was applied to AWS (Option 2). That means none of these ran: real plan/apply,
  ECR push, EKS deploy, Pod Identity, ALB.
- The `deploy-eks` job and the CodeBuild runner it uses have never run: they are checked
  only as code. The one-time setup is in docs/aws-path.md §5, including the test of the
  filter that limits who can start the runner.
- The plan role's custom policy has never met a real plan (see section 5).
- Not in Terraform yet: the AWS Load Balancer Controller's IAM role, and the Secrets
  Store CSI driver wiring in the chart. Both are described in aws-path.md §5 and §6.
- NetworkPolicy is not enforced on my laptop (kindnet on the WSL2 5.15 kernel). It is
  enforced and tested on the GitHub runner on every deploy.
- No Alertmanager receivers. Alerts are visible in Prometheus and Grafana only, and
  none has been triggered on purpose yet.
- shellcheck and actionlint are run by hand (all scripts and workflows are clean), not in CI yet.

**Stretch tasks:**

- **S1 (GitOps): not done.** Argo CD is listed in section 6.
- **S2 (secrets and access): partly done.**
  - Done: the OIDC roles trust only this repository, each pinned to where it runs
    (deploy: `main`; plan: pull requests and `main`; apply: the `production`
    environment).
  - Done: a NetworkPolicy admits only the ingress controller, plus monitoring so
    Prometheus can scrape `/metrics`.
  - Written in Terraform, not applied: the Secrets Manager secret and a Pod Identity
    role that can read only that secret (`infra/app-secret.tf`).
  - Not done: the app does not read from Secrets Manager yet. The CSI driver wiring is
    described in [docs/aws-path.md §6](docs/aws-path.md#6-app-secret-from-secrets-manager-via-eks-pod-identity).

**Time spent: about 5 h 45 min before submitting**, plus about 45 min on the review
feedback afterwards, from the session log and commit times (installing tools is not counted):

| Block | Time |
|---|---|
| App, tests, Dockerfile, Helm chart, kind scripts | 0:45 |
| Terraform (VPC, EKS, ECR, OIDC, secret, bootstrap) | 1:00 |
| CI workflows, getting PRs green, rollback fix | 1:00 |
| Observability (Prometheus, Grafana, alerts) and stress tests | 1:15 |
| Docs (README, architecture, AWS path) | 0:45 |
| After the core: breakpoint and overload tests, rate limit, dependency pin fix | 1:00 |
| After review: saved plan, narrower plan role, EKS deploy job and runner, EKS values check | 0:45 |
