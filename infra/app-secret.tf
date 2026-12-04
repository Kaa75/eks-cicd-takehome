# The app's API key lives in Secrets Manager. Terraform creates only the empty secret;
# the value is set out of band (console or `aws secretsmanager put-secret-value`), so it
# never appears in Git or in Terraform state.
resource "aws_secretsmanager_secret" "app" {
  name        = "${var.project}/app/api-key"
  description = "API key for the app"
  kms_key_id  = aws_kms_key.main.arn
}

# ---------------------------------------------------------------------------
# EKS Pod Identity: pods using service account app/app get this role, and only them.
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "app_trust" {
  statement {
    # TagSession: Pod Identity tags the session with cluster, namespace and pod names.
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }

    # Only the Pod Identity service acting for this account (confused-deputy guard).
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "app" {
  name               = "${var.project}-app"
  assume_role_policy = data.aws_iam_policy_document.app_trust.json
}

data "aws_iam_policy_document" "app" {
  # Read this one secret, nothing else.
  statement {
    sid       = "ReadAppSecret"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.app.arn]
  }

  # The secret is encrypted with our KMS key, so reading it needs Decrypt, but only
  # when the call comes through Secrets Manager.
  statement {
    sid       = "DecryptViaSecretsManager"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.main.arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["secretsmanager.${var.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "app" {
  name   = "read-app-secret"
  role   = aws_iam_role.app.id
  policy = data.aws_iam_policy_document.app.json
}

# Binds the role to one namespace + service account in this cluster.
resource "aws_eks_pod_identity_association" "app" {
  cluster_name    = module.eks.cluster_name
  namespace       = var.app_namespace
  service_account = var.app_service_account
  role_arn        = aws_iam_role.app.arn
}
