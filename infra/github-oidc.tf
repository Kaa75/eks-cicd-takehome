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
# approval gate (terraform.yml). PR code is not reviewed yet, so this role cannot change
# anything and can read only what a plan needs.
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

# What "terraform plan" needs and nothing more: describe the resources this stack
# manages, and read this stack's state. Deliberately not the AWS "ReadOnlyAccess" policy,
# which would let any pull request read every S3 object, parameter, table and log in the
# account. It fails closed: when a new kind of resource is added, plan stops with
# AccessDenied until its read actions are listed here.

data "aws_kms_alias" "state" {
  name = "alias/${var.state_bucket_name}" # the state bucket's key, made by infra/bootstrap
}

data "aws_iam_policy_document" "gha_plan" {
  # Configuration of resources, not their contents. Most of these actions cannot be
  # limited to particular resources, hence "*".
  statement {
    sid = "DescribeStackResources"
    actions = [
      "budgets:ListTagsForResource",
      "budgets:ViewBudget",
      "codebuild:BatchGetProjects",
      "ec2:DescribeAddresses",
      "ec2:DescribeAddressesAttribute",
      "ec2:DescribeAvailabilityZones",
      "ec2:DescribeFlowLogs",
      "ec2:DescribeInstanceTypes",
      "ec2:DescribeInternetGateways",
      "ec2:DescribeLaunchTemplateVersions",
      "ec2:DescribeLaunchTemplates",
      "ec2:DescribeNatGateways",
      "ec2:DescribeNetworkAcls",
      "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeRouteTables",
      "ec2:DescribeSecurityGroupRules",
      "ec2:DescribeSecurityGroups",
      "ec2:DescribeSubnets",
      "ec2:DescribeTags",
      "ec2:DescribeVpcAttribute",
      "ec2:DescribeVpcs",
      "ecr:DescribeRepositories",
      "ecr:GetLifecyclePolicy",
      "ecr:ListTagsForResource",
      "eks:DescribeAccessEntry",
      "eks:DescribeAddon",
      "eks:DescribeAddonVersions",
      "eks:DescribeCluster",
      "eks:DescribeClusterVersions",
      "eks:DescribeNodegroup",
      "eks:DescribePodIdentityAssociation",
      "eks:ListAssociatedAccessPolicies",
      "eks:ListTagsForResource",
      "iam:GetOpenIDConnectProvider",
      "iam:GetPolicy",
      "iam:GetPolicyVersion",
      "iam:GetRole",
      "iam:GetRolePolicy",
      "iam:ListAttachedRolePolicies",
      "iam:ListPolicyVersions",
      "iam:ListRolePolicies",
      "kms:DescribeKey",
      "kms:GetKeyPolicy",
      "kms:GetKeyRotationStatus",
      "kms:ListAliases",
      "kms:ListResourceTags",
      "logs:DescribeLogGroups",
      "logs:ListTagsForResource",
      "secretsmanager:DescribeSecret", # metadata only, never GetSecretValue
      "secretsmanager:GetResourcePolicy",
    ]
    resources = ["*"]
  }

  # AWS publishes the recommended node AMI version here; the EKS module looks it up.
  statement {
    sid       = "ReadPublicNodeImageVersion"
    actions   = ["ssm:GetParameter"]
    resources = ["arn:${local.partition}:ssm:${var.region}::parameter/aws/service/eks/optimized-ami/*"]
  }

  statement {
    sid       = "ListStateBucket"
    actions   = ["s3:ListBucket"]
    resources = ["arn:${local.partition}:s3:::${var.state_bucket_name}"]
  }

  # One object: the state of this stack (the key in backend.tf).
  statement {
    sid       = "ReadStateFile"
    actions   = ["s3:GetObject"]
    resources = ["arn:${local.partition}:s3:::${var.state_bucket_name}/eks/terraform.tfstate"]
  }

  # The state is encrypted: decrypt with that one key, and only when S3 asks for it.
  statement {
    sid       = "DecryptStateViaS3"
    actions   = ["kms:Decrypt"]
    resources = [data.aws_kms_alias.state.target_key_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${var.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "gha_plan" {
  name   = "plan"
  role   = aws_iam_role.gha_plan.id
  policy = data.aws_iam_policy_document.gha_plan.json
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
