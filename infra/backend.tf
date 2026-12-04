# Remote state in the S3 bucket made by infra/bootstrap.
# Partial configuration: bucket and region are passed at init time, so no account-specific
# value lives in Git:
#   terraform init -backend-config="bucket=<state bucket>" -backend-config="region=<region>"
terraform {
  backend "s3" {
    key          = "eks/terraform.tfstate"
    encrypt      = true # server-side encryption (the bucket default is SSE-KMS)
    use_lockfile = true # S3 conditional writes lock the state; no DynamoDB table needed
  }
}
