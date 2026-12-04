# No defaults: region and bucket name are chosen per account, never hard-coded.

variable "region" {
  description = "AWS region for the state bucket, e.g. eu-west-1"
  type        = string
}

variable "state_bucket_name" {
  description = "Globally unique S3 bucket name for Terraform state"
  type        = string
}
