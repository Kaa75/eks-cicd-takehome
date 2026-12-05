# GitHub Actions gets short-lived AWS credentials through OIDC: no access keys stored
# in GitHub secrets, nothing to leak or rotate.
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  # No thumbprint: AWS validates GitHub's certificate against its own trusted CAs.
}

locals {
  github_oidc = "token.actions.githubusercontent.com"
}

# ---------------------------------------------------------------------------
# gha-deploy: used by the deploy workflow on pushes to main.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "gha_deploy_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    # Token must be meant for AWS STS...
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc}:aud"
      values   = ["sts.amazonaws.com"]
    }

    # ...and come from this repository's main branch only. Forks, PRs and other
    # branches get a different "sub" and are refused.
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc}:sub"
      values   = ["repo:${var.github_repo}:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "gha_deploy" {
  name                 = "gha-deploy"
  assume_role_policy   = data.aws_iam_policy_document.gha_deploy_trust.json
  max_session_duration = 3600 # one hour is plenty for a deploy job
}

data "aws_iam_policy_document" "gha_deploy" {
  # GetAuthorizationToken does not support resource scoping, so "*" is required here.
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Push (and read layers back) to this one repository only.
  statement {
    sid = "EcrPushThisRepo"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
    ]
    resources = [aws_ecr_repository.app.arn]
  }

  # Needed by "aws eks update-kubeconfig". What the role may do inside the cluster is
  # decided by its EKS access entry (eks.tf): edit in the app namespace only.
  statement {
    sid       = "DescribeThisCluster"
    actions   = ["eks:DescribeCluster"]
    resources = [module.eks.cluster_arn]
  }
}

resource "aws_iam_role_policy" "gha_deploy" {
  name   = "deploy"
  role   = aws_iam_role.gha_deploy.id
  policy = data.aws_iam_policy_document.gha_deploy.json
}

# ---------------------------------------------------------------------------
# gha-terraform: used by the Terraform workflow, only inside the "production"
# GitHub environment, which requires a reviewer's approval before the job runs.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "gha_terraform_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc}:sub"
      values   = ["repo:${var.github_repo}:environment:production"]
    }
  }
}

resource "aws_iam_role" "gha_terraform" {
  name                 = "gha-terraform"
  assume_role_policy   = data.aws_iam_policy_document.gha_terraform_trust.json
  max_session_duration = 3600
}

# ---------------------------------------------------------------------------
# gha-plan: used for "terraform plan" on pull requests (pr.yml) and on main before the
# approval gate (terraform.yml). Read-only: PR code is not reviewed yet, so it must not
# be able to change anything.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "gha_plan_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc}:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Pull requests in this repository, and its main branch. Either value matches; no
    # wildcards. PRs from forks get no OIDC token at all.
    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc}:sub"
      values = [
        "repo:${var.github_repo}:pull_request",
        "repo:${var.github_repo}:ref:refs/heads/main",
      ]
    }
  }
}

resource "aws_iam_role" "gha_plan" {
  name                 = "gha-plan"
  assume_role_policy   = data.aws_iam_policy_document.gha_plan_trust.json
  max_session_duration = 3600
}

# Read every resource Terraform manages (plan refreshes them). ReadOnlyAccess does not
# include reading secret values.
resource "aws_iam_role_policy_attachment" "gha_plan_read" {
  role       = aws_iam_role.gha_plan.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/ReadOnlyAccess"
}

# The state file is encrypted with KMS: allow decrypt, but only when S3 asks for it.
data "aws_iam_policy_document" "gha_plan_state" {
  statement {
    sid       = "DecryptStateViaS3"
    actions   = ["kms:Decrypt"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${var.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "gha_plan_state" {
  name   = "read-state"
  role   = aws_iam_role.gha_plan.id
  policy = data.aws_iam_policy_document.gha_plan_state.json
}

# ---------------------------------------------------------------------------
# gha-terraform permissions
# ---------------------------------------------------------------------------

# Terraform creates VPCs, IAM roles, KMS keys and the cluster, so it needs broad rights.
# The control is who can assume it (protected environment + required reviewer), not
# the policy. Narrowing this to a hand-written policy is a documented next step.
resource "aws_iam_role_policy_attachment" "gha_terraform" {
  role       = aws_iam_role.gha_terraform.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AdministratorAccess"
}
