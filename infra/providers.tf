provider "aws" {
  region = var.region

  # Every resource gets these tags: who owns it, what made it, where the code lives.
  default_tags {
    tags = {
      Project    = var.project
      ManagedBy  = "terraform"
      Repository = var.github_repo
    }
  }
}

# Looked up at plan time instead of hard-coding the account ID or partition.
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition # "aws", or "aws-cn" / "aws-us-gov"
}
