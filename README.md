# EKS + CI/CD take-home

Small FastAPI service, deployed to Kubernetes with Helm and shipped by GitHub Actions.
Infrastructure for Amazon EKS is written in Terraform.

**Cost option: Option 2 (free).** Everything runs on a local [kind](https://kind.sigs.k8s.io/) cluster,
on a laptop and inside the GitHub Actions runner. Terraform passes `fmt` and `validate` but is not
applied. Every AWS-only step is explained in [docs/aws-path.md](docs/aws-path.md).

> Work in progress. Sections below are filled in as each part lands.

## Repository layout

```
app/                service code, unit tests, Dockerfile
infra/              Terraform: VPC, EKS, ECR, GitHub OIDC roles, app secret
infra/bootstrap/    S3 bucket for remote state (run once)
deploy/chart/       Helm chart
.github/workflows/  pull request, deploy and Terraform workflows
observability/      Prometheus + Grafana on kind: dashboard and alerts
loadtest/           k6 stress tests
scripts/            bring the local kind cluster up and down
docs/               diagram, AWS path, proof of deploy, interview notes
```

`observability/`, `loadtest/` and `scripts/` are additions to the suggested layout: each is one
concern a reviewer can find by name.

## Run the app locally

```bash
cd app
python -m venv .venv && . .venv/bin/activate   # Windows: .venv\Scripts\activate
pip install -r requirements-dev.txt
pytest
API_KEY=dev-only-value uvicorn main:app --port 8080
curl localhost:8080/
```
