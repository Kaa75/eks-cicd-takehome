# GitHub Actions runner inside the VPC, run by AWS CodeBuild. The deploy-eks job in
# deploy.yml uses it to reach the EKS API on its private endpoint, so CI never needs an
# entry in api_allowed_cidrs. Each job gets a fresh container.
#
# The runner has no rights on the cluster or on ECR: the job gets those from the
# gha-deploy role through OIDC, exactly as on a GitHub-hosted runner.
#
# Public repository: anyone can open a pull request with a workflow that asks for this
# runner. Two controls outside the workflow files stop that: the webhook below starts a
# runner only for the accounts in var.runner_actor_ids, and GitHub requires approval
# before a fork's workflows run at all (docs/aws-path.md section 5).

resource "aws_security_group" "runner" {
  name        = "${var.project}-runner"
  description = "CodeBuild runner: outbound HTTPS only, nothing inbound"
  vpc_id      = module.vpc.vpc_id
}

resource "aws_vpc_security_group_egress_rule" "runner_https" {
  security_group_id = aws_security_group.runner.id
  description       = "HTTPS to the EKS API, AWS APIs and GitHub (through NAT)"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_cloudwatch_log_group" "runner" {
  name              = "/aws/codebuild/${var.project}-runner"
  retention_in_days = 30
  kms_key_id        = aws_kms_key.main.arn
}

data "aws_iam_policy_document" "runner_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["codebuild.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "runner" {
  name               = "${var.project}-runner"
  assume_role_policy = data.aws_iam_policy_document.runner_trust.json
}

# Only what CodeBuild needs to start the runner in the VPC and talk to GitHub.
data "aws_iam_policy_document" "runner" {
  statement {
    sid       = "WriteOwnLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.runner.arn}:*"]
  }

  # These EC2 actions do not support resource scoping.
  statement {
    sid = "VpcNetworkInterfaces"
    actions = [
      "ec2:CreateNetworkInterface",
      "ec2:DeleteNetworkInterface",
      "ec2:DescribeDhcpOptions",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeSubnets",
      "ec2:DescribeVpcs",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "NetworkInterfaceInPrivateSubnetsOnly"
    actions   = ["ec2:CreateNetworkInterfacePermission"]
    resources = ["arn:${local.partition}:ec2:${var.region}:${local.account_id}:network-interface/*"]

    condition {
      test     = "StringEquals"
      variable = "ec2:AuthorizedService"
      values   = ["codebuild.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "ec2:Subnet"
      values   = module.vpc.private_subnet_arns
    }
  }

  statement {
    sid       = "GitHubConnection"
    actions   = ["codeconnections:GetConnection", "codeconnections:GetConnectionToken"]
    resources = [var.codeconnection_arn]
  }
}

resource "aws_iam_role_policy" "runner" {
  name   = "runner"
  role   = aws_iam_role.runner.id
  policy = data.aws_iam_policy_document.runner.json
}

resource "aws_codebuild_project" "runner" {
  name                   = "${var.project}-runner" # part of the runs-on label in deploy.yml
  service_role           = aws_iam_role.runner.arn
  build_timeout          = 20 # minutes
  concurrent_build_limit = 1

  source {
    type     = "GITHUB"
    location = "https://github.com/${var.github_repo}.git"

    auth {
      type     = "CODECONNECTIONS"
      resource = var.codeconnection_arn
    }
  }

  artifacts {
    type = "NO_ARTIFACTS"
  }

  environment {
    type         = "LINUX_CONTAINER"
    compute_type = "BUILD_GENERAL1_SMALL"
    image        = "aws/codebuild/amazonlinux-x86_64-standard:5.0"
  }

  vpc_config {
    vpc_id             = module.vpc.vpc_id
    subnets            = module.vpc.private_subnets
    security_group_ids = [aws_security_group.runner.id]
  }

  logs_config {
    cloudwatch_logs {
      group_name = aws_cloudwatch_log_group.runner.name
    }
  }

  depends_on = [aws_iam_role_policy.runner]
}

# Start a runner whenever GitHub queues a job that asks for this project.
resource "aws_codebuild_webhook" "runner" {
  project_name = aws_codebuild_project.runner.name
  build_type   = "BUILD"

  filter_group {
    filter {
      type    = "EVENT"
      pattern = "WORKFLOW_JOB_QUEUED"
    }

    # Keeps other workflows off the runner. Not a security control: any workflow file
    # can call itself "deploy".
    filter {
      type    = "WORKFLOW_NAME"
      pattern = "^deploy$"
    }

    # The security control: only jobs triggered by these GitHub accounts (the sender of
    # the webhook event) get a runner. A pull request cannot change this, it is set in
    # AWS. Any other account's job stays queued and no container starts.
    filter {
      type    = "ACTOR_ACCOUNT_ID"
      pattern = "^(${join("|", var.runner_actor_ids)})$"
    }
  }
}
