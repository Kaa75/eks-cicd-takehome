# Values the CI workflows and Helm chart need after apply.

output "cluster_name" {
  description = "EKS cluster name (for aws eks update-kubeconfig)"
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "EKS API server endpoint"
  value       = module.eks.cluster_endpoint
}

output "ci_runner_project" {
  description = "CodeBuild project of the in-VPC runner (runs-on label in deploy.yml)"
  value       = aws_codebuild_project.runner.name
}

output "ecr_repository_url" {
  description = "Push target for the app image"
  value       = aws_ecr_repository.app.repository_url
}

output "gha_deploy_role_arn" {
  description = "Role the deploy workflow assumes (GitHub variable AWS_DEPLOY_ROLE_ARN)"
  value       = aws_iam_role.gha_deploy.arn
}

output "gha_terraform_role_arn" {
  description = "Role the Terraform workflow assumes in the production environment"
  value       = aws_iam_role.gha_terraform.arn
}

output "app_role_arn" {
  description = "Pod Identity role of the app service account"
  value       = aws_iam_role.app.arn
}

output "app_secret_arn" {
  description = "Secrets Manager secret holding the app API key (value set out of band)"
  value       = aws_secretsmanager_secret.app.arn
}

output "gha_plan_role_arn" {
  description = "Role for terraform plan (pull requests and main): reads only what a plan needs"
  value       = aws_iam_role.gha_plan.arn
}
