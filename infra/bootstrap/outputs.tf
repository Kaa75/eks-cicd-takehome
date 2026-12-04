# Feed this into the main stack: terraform init -backend-config="bucket=<value>"
output "state_bucket_name" {
  description = "Name of the S3 bucket holding Terraform state"
  value       = aws_s3_bucket.state.bucket
}
