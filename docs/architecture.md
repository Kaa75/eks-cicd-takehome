# Architecture

Two pictures: what is built and tested today (kind, cost Option 2), and what the
Terraform in `infra/` creates on AWS. The app, the Helm chart and the pipeline logic
are the same in both. Only the cluster, registry, load balancer and secret source change.

## Today: kind (laptop and GitHub runner)

```mermaid
flowchart LR
  dev[Developer] -->|pull request| pr[pr.yml<br/>ruff + pytest<br/>terraform fmt/validate/tflint<br/>docker build + Trivy gate<br/>gitleaks, trivy config, kubeconform]
  pr -->|merge to main| deploy[deploy.yml]

  subgraph runner[GitHub Actions runner]
    deploy -->|docker build<br/>tag = git SHA| img[(image)]
    img -->|kind load| kind
    deploy -->|helm upgrade --wait| kind
    deploy -->|smoke test fails| rb[helm rollback<br/>to last good revision]
    subgraph kind[kind cluster]
      traefik[Traefik ingress<br/>NodePort 30080] --> svc[Service app]
      svc --> pods[app pods x2..5<br/>non-root, read-only FS]
      hpa[HPA 2-5 @ 70% CPU] -.scales.-> pods
      ms[metrics-server] -.CPU.-> hpa
      cm[ConfigMap GREETING] -.env.-> pods
      sec[Secret app-secret<br/>from GitHub secret] -.env.-> pods
      np[NetworkPolicy<br/>in: traefik + monitoring<br/>out: DNS only] -.guards.-> pods
    end
  end

  subgraph laptop[Laptop only]
    prom[Prometheus]
    graf[Grafana dashboard] --> prom
    k6[k6 load test]
  end
  prom -->|scrape /metrics| pods
  k6 --> traefik
```

## Target: AWS (Terraform in `infra/`, not applied)

```mermaid
flowchart LR
  gh[GitHub Actions] -->|OIDC token<br/>sub = repo:main| sts[AWS STS]
  sts -->|gha-deploy role, 1h| ecr[(ECR<br/>immutable tags, scan on push, KMS)]
  sts -->|gha-terraform role<br/>environment: production only| tf[terraform apply]
  tf --> state[(S3 state bucket<br/>versioned, KMS, lockfile)]

  user[User] -->|HTTPS| alb[ALB + ACM cert<br/>public subnets]

  subgraph vpc[VPC 10.0.0.0/16, 2 AZs]
    subgraph private[Private subnets]
      subgraph eks[EKS 1.34: Secrets KMS-encrypted, audit logs on]
        pods[app pods<br/>managed node group t3.medium, IMDSv2]
        pia[Pod Identity agent]
      end
    end
    nat[NAT gateway x1] --> igw[Internet]
    private --> nat
  end

  gh -->|deploy-eks job| runner[CodeBuild runner<br/>in the private subnets]
  runner -->|private API endpoint| eks
  alb -->|pod IPs| pods
  pods -.image pull.-> ecr
  pia -->|app role: GetSecretValue<br/>on one secret| sm[(Secrets Manager)]
  eks -.control-plane logs.-> cw[CloudWatch Logs]
  vpc -.flow logs.-> cw
```

## Request path

1. Client → ingress (Traefik on kind, ALB on EKS) → Service `app` → a Ready pod.
2. Only pods whose `/readyz` returns 200 are in the Service endpoints. `/readyz` is 503
   until the API key is loaded, so a pod with missing config never gets traffic.
3. `/metrics` is not routed by the ingress. Prometheus scrapes pods directly, and the
   NetworkPolicy allows that only from the `monitoring` namespace.

## Release path

1. PR: lint, tests, Terraform checks, image build + Trivy, secret/IaC/manifest scans.
2. Merge to `main`: build image tagged with the commit SHA → Trivy gate → (EKS: push to
   ECR) → `helm upgrade --install --wait` on kind → smoke test checks the served
   `version` equals the SHA. With `AWS_ENABLED`, a second job then does the same on EKS
   from a runner inside the VPC.
3. Smoke test or rollout fails → `scripts/rollback.sh` rolls back to the newest earlier
   revision that was `deployed` or `superseded` and smoke-tests it again. The job
   still ends red, so a failed release is visible.
4. Infra: `terraform.yml` plans, then the `apply` job waits for approval in the GitHub
   `production` environment.
