# Infrastructure (Terraform)

Amazon EKS for the app: VPC, EKS cluster, ECR repository, GitHub OIDC roles, the app's
secret, and an optional budget alert. Under cost Option 2 this code is checked
(`fmt`, `validate`, `trivy config`) but not applied.

| File | What it holds |
|------|---------------|
| `bootstrap/` | S3 bucket for remote state (run once, local state) |
| `versions.tf`, `backend.tf`, `providers.tf` | Terraform/provider pins, S3 backend, region and default tags |
| `vpc.tf` | VPC, 2 AZs, public + private subnets, one NAT gateway, flow logs |
| `eks.tf` | EKS cluster, node group, add-ons, access entries |
| `kms.tf` | Customer-managed key for ECR, the secret and log groups |
| `ecr.tf` | Image repository |
| `github-oidc.tf` | OIDC provider and the `gha-plan` / `gha-deploy` / `gha-terraform` roles |
| `app-secret.tf` | Secrets Manager secret and its Pod Identity role |
| `budget.tf` | Monthly budget alert (only if `budget_email` is set) |
| `runner.tf` | CodeBuild runner inside the VPC, used by the EKS deploy job |

## Run it

```bash
# 1. Once per account: create the state bucket (local state, kept off Git).
cd infra/bootstrap
terraform init
terraform apply -var region=eu-west-1 -var state_bucket_name=<unique-name>

# 2. Main stack: bucket and region are passed at init, never committed.
cd ..
cp backend.hcl.example backend.hcl   # fill in; backend.hcl is git-ignored
terraform init -backend-config=backend.hcl
cp terraform.tfvars.example terraform.tfvars   # fill in; terraform.tfvars is git-ignored
terraform plan
```

After apply, set the secret value out of band so it never enters Git or state:
`aws secretsmanager put-secret-value --secret-id <app_secret_arn> --secret-string <value>`.

Check without AWS credentials: `terraform fmt -check -recursive && terraform init -backend=false && terraform validate`.

## Choices and trade-offs

- **Community modules** (`terraform-aws-modules/vpc`, `/eks`, version-pinned): a VPC and an
  EKS cluster are hundreds of resources with many sharp edges. These modules are widely used
  and reviewed, so this repo only holds our decisions, not plumbing. No custom sub-modules.
- **One NAT gateway** instead of one per AZ: roughly half the NAT cost. The trade-off is that
  private subnets lose internet egress if that AZ fails. For production, set
  `single_nat_gateway = false`.
- **S3 native locking** (`use_lockfile = true`, Terraform 1.10+): the lock is a file next to
  the state in the same bucket, so no DynamoDB table to create, pay for or secure. Needs
  Terraform 1.10+ for everyone who runs it.
- **No hard-coded account, region or credentials**: region and repo are variables, account
  ID and partition come from data sources, CI gets credentials through GitHub OIDC.
- **`gha-plan` reads only what a plan needs** (a custom policy, not `ReadOnlyAccess`) and is
  trusted for this repository's pull requests and `main`, where `terraform.yml` plans before
  the approval gate. Adding a new kind of resource means adding its read actions.
- **`gha-terraform` has AdministratorAccess**: Terraform creates IAM, KMS and EKS, so a narrow
  policy is long to write and maintain. The control is the trust policy: only jobs in the
  `production` GitHub environment (required reviewer) can assume it.
