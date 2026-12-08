# AWS path: what is written but not run, and how to turn it on

This repo uses **cost Option 2**: nothing touches a real AWS account. The Terraform is
complete and checked in CI (`fmt`, `validate`, `tflint`, `trivy config`), and every AWS
step in the workflows is guarded by the GitHub variable `AWS_ENABLED` (unset = off).

Each section below is one AWS-only piece:

- **Why**: what it is for.
- **Steps**: how to turn it on, in order.
- **Verify**: how to check it works.
- **kind stand-in**: what runs instead today.

Do the sections in order. Placeholders look like `<this>`.

---

## 1. Remote state bucket

**Why.** Terraform state lists every resource and can contain sensitive values. It must
not live on a laptop or in Git, and two people must not apply at the same time.
`infra/bootstrap` creates an S3 bucket with versioning (undo a bad state write),
KMS encryption, public access blocked, a TLS-only bucket policy and `prevent_destroy`.
Locking uses the S3 native lockfile (`use_lockfile = true`, Terraform 1.10+), so there
is no DynamoDB table.

**Steps.**
1. Sign in with an admin profile for the target account (`aws sso login` or similar).
2. Create the bucket. Bootstrap uses local state on purpose: it cannot store its state in
   the bucket it is creating. Keep `infra/bootstrap/terraform.tfstate` off Git (it is
   git-ignored), for example in a password manager or an encrypted drive.
   ```bash
   cd infra/bootstrap
   terraform init
   terraform apply -var region=<region> -var state_bucket_name=<globally-unique-name>
   ```
3. Point the main stack at it. `backend.hcl` is git-ignored.
   ```bash
   cd ..
   cp backend.hcl.example backend.hcl   # set bucket and region
   terraform init -backend-config=backend.hcl
   ```

**Verify.** `aws s3api get-bucket-versioning --bucket <name>` shows `Enabled`.
`aws s3api get-public-access-block --bucket <name>` shows all four set to `true`.
After the first plan, `aws s3 ls s3://<name>/eks/` lists `terraform.tfstate`.

**kind stand-in.** None needed: CI runs `terraform init -backend=false` and `validate`.

---

## 2. Real `terraform plan` in pull requests and approved `apply`

**Why.** Reviewers should read the real plan before merging, and nobody should be able
to change infrastructure without a second person approving.

**Chicken-and-egg.** The roles that CI uses (`gha-plan`, `gha-terraform`) are created
by this same stack. So the **first apply is done once by a human** with admin
credentials. After that, CI takes over.

**Steps.**
1. First apply, from a laptop:
   ```bash
   cd infra
   terraform apply \
     -var region=<region> \
     -var github_repo=<owner>/<repo> \
     -var state_bucket_name=<bucket from section 1> \
     -var 'api_allowed_cidrs=["<your-ip>/32"]' \
     -var 'cluster_admin_principal_arns=["<your-admin-role-arn>"]' \
     -var codeconnection_arn=<arn> \
     -var 'runner_actor_ids=["<repository owner id>"]'
   # codeconnection_arn: create the connection first (section 5, step 1)
   # owner id: gh api repos/<owner>/<repo> -q .owner.id (CI passes the same value itself)
   # optional: -var budget_email=<you@example.com> -var budget_limit_usd=150
   terraform output    # role ARNs and the ECR URL for step 2
   ```
2. In GitHub → Settings → Secrets and variables → Actions → **Variables**, set:

   | Variable | Value |
   |---|---|
   | `AWS_ENABLED` | `true` |
   | `AWS_REGION` | `<region>` |
   | `TF_STATE_BUCKET` | bucket from section 1 |
   | `API_ALLOWED_CIDRS` | `["<office-or-vpn-cidr>"]` (`0.0.0.0/0` is refused by validation) |
   | `AWS_PLAN_ROLE_ARN` | output `gha_plan_role_arn` |
   | `AWS_TERRAFORM_ROLE_ARN` | output `gha_terraform_role_arn` |
   | `AWS_DEPLOY_ROLE_ARN` | output `gha_deploy_role_arn` |
   | `ECR_REPOSITORY` | `takehome-api` (name only, not the URL) |
   | `CLUSTER_ADMIN_ARNS` | `["<your-admin-role-arn>"]`, same as the first apply |
   | `CODECONNECTION_ARN` | the GitHub connection (section 5), same as the first apply |
   | `BUDGET_LIMIT_USD` | only if you changed it from 150 |

   These are not secrets: role ARNs only work from this repo through OIDC.

   If you set a budget email, add it as the **secret** `BUDGET_EMAIL`, because logs of a
   public repository are public. CI must receive the same inputs as the first apply:
   a missing `CLUSTER_ADMIN_ARNS` or `BUDGET_EMAIL` means CI removes the admin access
   entry or the budget.
   Also add the **secret** `TF_PLAN_PASSPHRASE`, a long random value
   (`openssl rand -base64 32`). `terraform.yml` encrypts the saved plan with it before
   uploading it as an artifact: a plan file holds sensitive values in clear text, and
   anyone signed in to GitHub can download a public repository's artifacts.
3. GitHub → Settings → Environments → `production` → **Required reviewers**: add
   yourself (and ideally one more person). Tick "Prevent self-review" if you have two.
4. Open a PR that touches `infra/`. `pr.yml` runs `terraform plan` with the read-only
   `gha-plan` role (`-lock=false`, since it never writes). Merge it. `terraform.yml`
   plans again on `main`, saves that plan, and the `apply` job waits for approval. Read
   the plan in the run summary, then approve: the job applies that saved file.

**If apply fails with "Saved plan is stale"**, the state changed after the plan was made
(another apply). Choose **Re-run all jobs**, read the new plan and approve again.
Re-running only the failed job would reuse the old plan and fail again. A change made by
hand in the AWS console does not change the state, so it is not detected this way.

**Verify.** The PR log shows a plan. The `apply` job shows "Waiting for review".
After approval, `terraform plan` locally shows "No changes".

**kind stand-in.** The `apply` job still waits for approval, then prints the Option 2
stop message instead of applying.

---

## 3. GitHub OIDC (no AWS keys in GitHub)

**Why.** Long-lived access keys in GitHub secrets can leak and must be rotated. With
OIDC, each job gets a signed token from GitHub and swaps it for 1-hour AWS credentials.
Each role's trust policy checks two claims:

- `aud` = `sts.amazonaws.com`
- `sub`, which names exactly where the job runs:

| Role | Trusted `sub` | Permissions |
|---|---|---|
| `gha-plan` | `repo:<owner>/<repo>:pull_request` or `...:ref:refs/heads/main` | describe/get actions for this stack's resource types, one state file and its key |
| `gha-deploy` | `repo:<owner>/<repo>:ref:refs/heads/main` | push to one ECR repo, `eks:DescribeCluster`; inside the cluster: `edit` in namespace `app` only |
| `gha-terraform` | `repo:<owner>/<repo>:environment:production` | `AdministratorAccess` (Terraform creates IAM and KMS), gated by the required reviewer |

A fork or another branch gets a different `sub` and is refused by STS.

**Steps.** Already in `infra/github-oidc.tf`; the variables from section 2 switch it on.
Workflows request the token with `permissions: id-token: write` on the jobs that need
AWS only.

**Verify.** Add a temporary step after "AWS credentials" in `deploy.yml`:
`aws sts get-caller-identity`. It should print `assumed-role/gha-deploy/...`. Then push
the same workflow on another branch and run it: the credentials step must fail with
`Not authorized to perform sts:AssumeRoleWithWebIdentity`. Remove the step afterwards.

**kind stand-in.** None. The jobs run with no cloud credentials at all.

---

## 4. Push the image to ECR

**Why.** The cluster needs a registry it can pull from without public exposure. The ECR
repo has **immutable tags** (a SHA tag always means the same image, so rollback is
exact), scan on push, KMS encryption and a lifecycle rule that keeps the last 20 images.

**Steps.** Nothing to write: `deploy.yml` already logs in to ECR and pushes
`<registry>/<ECR_REPOSITORY>:<git-sha>` when `AWS_ENABLED` is `true`. The Trivy gate runs
before the push, so a fixable CRITICAL never reaches the registry.

**Verify.**
```bash
aws ecr describe-images --repository-name takehome-api \
  --query 'imageDetails[].imageTags' --output text   # contains the commit SHA
aws ecr describe-image-scan-findings --repository-name takehome-api --image-id imageTag=<sha>
```
Pushing the same tag twice must fail with `ImageTagAlreadyExistsException`.

**kind stand-in.** `kind load docker-image takehome-app:<sha>` copies the image straight
into the kind node.

---

## 5. Deploy to EKS (CI runner, ingress, TLS)

**Why.** On EKS the ingress is an AWS Application Load Balancer with an ACM certificate
(HTTPS). It sends traffic straight to pod IPs (`target-type: ip`) in the private
subnets. The deploy itself is the `deploy-eks` job in `deploy.yml`, which runs only when
`AWS_ENABLED` is `true`.

**How the job reaches the EKS API.** From outside the VPC the API accepts only the CIDRs
in `api_allowed_cidrs`, and GitHub-hosted runners have changing addresses. So the job
runs on a **CodeBuild-hosted GitHub Actions runner inside the VPC** (`infra/runner.tf`):

- GitHub queues the job with the label `codebuild-takehome-runner-<run>-<attempt>`;
- CodeBuild starts a fresh container in the private subnets, which takes that one job;
- `kubectl` and `helm` use the cluster's **private endpoint**, allowed by one security
  group rule from the runner (`infra/eks.tf`);
- the runner's own IAM role has no EKS or ECR rights: the job gets the `gha-deploy` role
  through OIDC.

**Steps (one-time).**
1. **GitHub connection**, before the first apply: AWS console → Developer Tools →
   Settings → Connections → create a GitHub connection and authorize it for this
   repository. Pass its ARN as `codeconnection_arn` (GitHub variable
   `CODECONNECTION_ARN`).
2. **Protect the runner.** The repository is public, and any workflow file can ask for
   the runner. Two controls that a pull request cannot edit:
   - **GitHub:** Settings → Actions → General → **Require approval for all external
     contributors** (already set on this repository). A fork's workflows do not run until
     you approve them. Never approve a run that changes `.github/`.
   - **AWS:** the webhook has an `ACTOR_ACCOUNT_ID` filter (`runner_actor_ids`), so only
     jobs triggered by the repository owner start a runner. Add a teammate's ID to the
     list to let them deploy. AWS documents this filter type but does not say how it
     behaves for runner jobs, so **test it once**: after the first apply, a run started by
     the owner must get a runner, and one started by another account must stay queued
     with no new build in the CodeBuild project.
3. **Certificate.** Request an ACM certificate for your host name in the cluster's region
   and validate it by DNS.
4. **AWS Load Balancer Controller** (by a cluster admin). It needs an IAM role:
   - Add to Terraform: an `aws_iam_role` trusted by `pods.eks.amazonaws.com`.
   - Attach the controller's published IAM policy.
   - Add an `aws_eks_pod_identity_association` for `kube-system/aws-load-balancer-controller`.
     This uses the same pattern as `infra/app-secret.tf`.

   Then install the controller:
   ```bash
   helm repo add eks https://aws.github.io/eks-charts
   helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
     -n kube-system --set clusterName=takehome-eks --set vpcId=<vpc-id>
   ```
   The subnets already carry the `kubernetes.io/role/elb` tags the controller looks for.
5. **Namespace** (by a cluster admin; `gha-deploy` cannot create namespaces):
   `kubectl apply -f deploy/namespace.yaml`.
6. **GitHub variables and secret** used by the job:

   | Name | Value |
   |---|---|
   | variable `APP_HOST` | the host name, for example `app.example.com` |
   | variable `ACM_CERTIFICATE_ARN` | the certificate from step 3 |
   | secret `APP_API_KEY` | the app's key (until section 6 is in place) |

7. **DNS**, after the first deploy: point the host at the ALB
   (`kubectl -n app get ingress app` shows its name), with a Route 53 alias or a CNAME.
   The first run's smoke test fails if DNS is not there yet: add the record and re-run.

**What the job does:** connects, writes the Secret, `helm upgrade --install --wait` with
`values-eks.yaml`, smoke-tests `https://<host>`, and rolls back if the deploy or the
smoke test fails. It starts only after the kind job passed.

**Verify.** `curl https://<host>/` returns `{"message":"hello from EKS","version":"<sha>"}`.
`kubectl -n app get pods -o wide` shows pods on nodes in both AZs. The CodeBuild project
shows one build per deploy.

**Not run yet.** There is no AWS account behind this repository, so the runner and the
job have been checked only as code (`terraform validate`, `trivy config`, `helm
template`).

**kind stand-in.** Traefik ingress on NodePort 30080, plain HTTP, mapped to
`localhost:8081` by `scripts/kind-config.yaml`, deployed on a GitHub-hosted runner.

---

## 6. App secret from Secrets Manager via EKS Pod Identity

**Why.** On kind, the API key is a Kubernetes Secret created from the GitHub secret
`APP_API_KEY`. On AWS the source of truth should be Secrets Manager:

- Audited: CloudTrail logs every read.
- Rotatable without a redeploy.
- KMS-encrypted.
- Readable only by the app's role.

Terraform already creates:

- the secret, with no value: the value never enters Git or state;
- a role `takehome-app`, allowed `GetSecretValue` on that one secret and `kms:Decrypt`
  on the key;
- a Pod Identity association binding the role to service account `app/app`.

**How the pod gets it.** Use the **Secrets Store CSI driver** with the AWS provider in
Pod Identity mode:

1. When the pod starts, the CSI driver uses the pod's own service account to fetch the
   secret.
2. It mounts the secret as a file.
3. It also syncs the value to the Kubernetes Secret `app-secret`.

The app keeps reading `API_KEY` from env, so **no app code change** is needed. The
NetworkPolicy keeps blocking pod egress: the fetch runs in the CSI driver on the node,
not in the pod.

**Steps.**
1. Set the value out of band (never in Terraform):
   ```bash
   aws secretsmanager put-secret-value --secret-id takehome/app/api-key \
     --secret-string "$(openssl rand -hex 32)"
   ```
2. Install the driver and the AWS provider (cluster admin, one-time):
   ```bash
   helm repo add secrets-store-csi-driver https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts
   helm install csi-secrets-store secrets-store-csi-driver/secrets-store-csi-driver \
     -n kube-system --set syncSecret.enabled=true
   aws eks create-addon --cluster-name takehome-eks --addon-name aws-secrets-store-csi-driver-provider
   ```
3. Add to the chart, behind a value such as `secretsManager.enabled`:
   - A `SecretProviderClass`:
     - `provider: aws`
     - `usePodIdentity: "true"`
     - object `takehome/app/api-key`
     - `secretObjects` mapping it to Secret `app-secret`, key `API_KEY`
   - In the Deployment:
     - a `csi` volume (`secrets-store.csi.k8s.io`, read-only), mounted at `/mnt/secrets`;
     - `serviceAccountName: app`, which the chart already sets.
   - Remove the "App secret" step of the `deploy-eks` job: the driver owns the Secret now.
4. Deploy. The Secret appears after the first pod mounts the volume.

**Verify.**
- `kubectl -n app get secret app-secret` exists.
- `/readyz` returns 200.
- CloudTrail shows `GetSecretValue` by `takehome-app` with session tags
  `kubernetes-namespace=app`.
- Change the value in Secrets Manager and restart the pods: the new value is used.

**Alternative.** External Secrets Operator does the same sync, but authenticates as its
own controller, not the app's service account. That would need the Pod Identity
association moved to the operator.

**kind stand-in.** `scripts/cluster-up.sh` creates `app-secret` from `$API_KEY` (from
the GitHub secret in CI), or from a random value if `$API_KEY` is unset. The value is
never printed or logged. A unit test proves the key never appears in logs or responses.

---

## 7. NetworkPolicy on EKS

**Why.** A NetworkPolicy does nothing unless the network plugin enforces it. On EKS that
is the VPC CNI's network policy agent, which `infra/eks.tf` already turns on
(`enableNetworkPolicy = "true"`).

**Steps.**
1. Nothing to add for enforcement.
2. Check `networkPolicy.allowFromCIDRs` in `values-eks.yaml`. The ALB is not a pod, so
   the namespace rule cannot match it. Its traffic comes from the public subnets
   (`10.0.128.0/20`, `10.0.144.0/20` with the default `vpc_cidr`). If you change
   `vpc_cidr`, update these.

**Verify.** Run `scripts/netpol-test.sh` against the EKS context. A curl pod in `default`
must get no response, and the site must still load through the ALB.

**kind stand-in.** kindnet enforces NetworkPolicy, and `deploy.yml` runs
`netpol-test.sh` on every deploy. It passes on the GitHub runner. It does not enforce on
the WSL2 kernel this was built on, which is why the test runs in CI.

---

## 8. Observability on AWS

**Why.** The laptop stack keeps one day of metrics and has no paging.

**Already on in Terraform:**
- EKS control-plane logs (`api`, `audit`, `authenticator`) to CloudWatch, 30 days,
  KMS-encrypted.
- VPC flow logs.

**Steps (pick one path).**
- **Same stack as kind.** Install `observability/install.sh` on EKS, then:
  - add a persistent volume for Prometheus;
  - turn Alertmanager on, with a Slack or PagerDuty receiver;
  - expose Grafana only through SSO.

  Lowest change, but you run it yourself.
- **Managed.** Use Amazon Managed Service for Prometheus (AMP) and Amazon Managed
  Grafana. Collect with the AMP managed collector, or with the Prometheus agent doing
  `remote_write`, authenticated by Pod Identity. Load `observability/alerts.yaml` into
  AMP's rule manager, and import `dashboard.json` as is: the queries do not change.
- **Logs.** Ship container stdout (already JSON) with Fluent Bit or the CloudWatch
  Observability add-on to CloudWatch Logs, then query with Logs Insights.

**Verify.** All five alert rules show in the alert view, the dashboard shows the EKS
pods, and a `kubectl -n app scale deploy app --replicas=0` fires `AppDown` within 2 minutes.

**kind stand-in.** kube-prometheus-stack in namespace `monitoring`, including the
dashboard and alert rules, installed by `observability/install.sh`.

---

## 9. Budget alert and safe teardown

**Why.** EKS costs money every hour, even when idle. In `eu-west-1` this stack is
roughly $0.10/h for the control plane, plus about $0.05/h each for the NAT gateway and
one t3.medium node, plus the ALB and data transfer: around $150/month if left running.
Check the pricing page for your region.

**Steps.**
1. Budget: pass `-var budget_email=<you@example.com>` (and optionally
   `budget_limit_usd`). `infra/budget.tf` emails at 80% of forecast and at 100% of
   actual spend.
2. Teardown, in this order:
   1. `helm uninstall app -n app`. This deletes the Ingress, so the controller removes
      the ALB and its ENIs. If you skip it, the leftover ALB and security groups block
      VPC deletion.
   2. `helm uninstall aws-load-balancer-controller -n kube-system` and the CSI driver.
   3. Delete images:
      `aws ecr batch-delete-image --repository-name takehome-api --image-ids "$(aws ecr list-images --repository-name takehome-api --query 'imageIds' --output json)"`.
      The repo has no `force_delete`, so it will not be destroyed while it holds images.
   4. `cd infra && terraform destroy` with the same `-var`s as apply.
   5. Only if you are done for good: remove `prevent_destroy` in `infra/bootstrap`,
      empty the bucket, all versions included, and `terraform destroy` there.
3. Things that stay pending deletion:
   - KMS keys, for a 30-day window;
   - the Secrets Manager secret, for a 30-day recovery window. Creating it again with the
     same name fails until then; use `--force-delete-without-recovery` only if you mean it.

**Verify.** `aws eks list-clusters`, `aws ec2 describe-nat-gateways` and
`aws elbv2 describe-load-balancers` are empty for the region. Cost Explorer shows no
new EKS charges the next day.

**kind stand-in.** `scripts/cluster-down.sh` deletes the kind cluster.

---

## 10. Scaling beyond the pods

**Why.** The HPA adds pods, but on EKS pods need nodes. The node group is `min 1, max 2`
t3.medium, and nothing adds nodes automatically. The stress test
(`docs/proof/loadtest-results.md`) showed the app reaching the HPA max (5 pods) at
60 virtual users. With more traffic, the next limit is nodes, then `maxReplicas`.

**Steps.**
1. Add **Karpenter**: the `terraform-aws-modules/eks//modules/karpenter` submodule
   (controller IAM role, SQS interruption queue, node IAM role), its Helm chart, and a
   `NodePool` allowing small burstable instances in the private subnets. Or, the simpler
   option: Cluster Autoscaler on the managed node group, with a higher `max_size`.
2. Raise `autoscaling.maxReplicas`, and set the HPA's `behavior.scaleDown` so short
   dips do not thrash.
3. Re-run `loadtest/run.sh autoscale` against the ALB host with `BASE_URL` set (the
   script defaults to the kind node, so call k6 directly).

**Verify.** During the test, `kubectl get nodes` shows a new node join, and pods that
were `Pending` (`kubectl get pods`) become `Running`.

**kind stand-in.** kind's single node is fixed, and the HPA scales pods inside it
(2 → 5 proven in `docs/proof/loadtest-autoscale-hpa.txt`).
