module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.30"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets # control plane ENIs and nodes: private only

  # API server: reachable privately from inside the VPC, and publicly only from the
  # CIDRs listed in var.api_allowed_cidrs (e.g. an office or VPN egress IP).
  endpoint_private_access      = true
  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.api_allowed_cidrs

  # The CI runner (runner.tf) reaches the API on the private endpoint.
  security_group_additional_rules = {
    runner_https = {
      description              = "CI runner to the API server"
      from_port                = 443
      to_port                  = 443
      source_security_group_id = aws_security_group.runner.id
    }
  }

  # Access entries only (no aws-auth ConfigMap): cluster access is managed through the
  # EKS API, audited in CloudTrail, and cannot be broken by a bad kubectl edit.
  authentication_mode = "API"

  # Do not silently make whoever runs Terraform a cluster admin; admins are listed explicitly.
  enable_cluster_creator_admin_permissions = false

  # Envelope-encrypt Kubernetes Secrets in etcd with a KMS key the module creates.
  create_kms_key = true
  # Name the key's administrators. The module's default is "whoever runs the plan",
  # and CI applies a plan made by gha-plan: pull requests can assume that role, so it
  # must not end up administering the key.
  kms_key_administrators = concat([aws_iam_role.gha_terraform.arn], var.cluster_admin_principal_arns)
  encryption_config = {
    resources = ["secrets"]
  }

  # Control-plane logs to CloudWatch: who called the API (audit), what (api), and
  # IAM-to-Kubernetes identity mapping (authenticator).
  enabled_log_types                      = ["api", "audit", "authenticator"]
  cloudwatch_log_group_retention_in_days = 30
  cloudwatch_log_group_kms_key_id        = aws_kms_key.main.arn

  addons = {
    # before_compute: CNI and Pod Identity agent must exist before nodes join, or pods
    # start without networking / credentials.
    vpc-cni = {
      before_compute = true
      # Lets the VPC CNI enforce Kubernetes NetworkPolicy (the chart ships one).
      configuration_values = jsonencode({ enableNetworkPolicy = "true" })
    }
    eks-pod-identity-agent = {
      before_compute = true
    }
    coredns        = {}
    kube-proxy     = {}
    metrics-server = {} # feeds the HorizontalPodAutoscaler
  }

  eks_managed_node_groups = {
    default = {
      instance_types = [var.node_instance_type]
      ami_type       = "AL2023_x86_64_STANDARD"

      min_size     = 1
      max_size     = 2
      desired_size = 1

      # IMDSv2 only, hop limit 1: pods cannot reach the node's instance metadata and
      # steal the node role credentials. Pods get their own via Pod Identity instead.
      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 1
      }
    }
  }

  access_entries = merge(
    # Humans or roles that administer the cluster, passed in explicitly.
    {
      for i, arn in var.cluster_admin_principal_arns : "admin-${i}" => {
        principal_arn = arn
        policy_associations = {
          admin = {
            policy_arn   = "arn:${local.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
            access_scope = { type = "cluster" }
          }
        }
      }
    },
    # CI deploy role: can edit workloads in the app namespace only, nothing cluster-wide.
    {
      gha-deploy = {
        principal_arn = aws_iam_role.gha_deploy.arn
        policy_associations = {
          edit = {
            policy_arn = "arn:${local.partition}:eks::aws:cluster-access-policy/AmazonEKSEditPolicy"
            access_scope = {
              type       = "namespace"
              namespaces = [var.app_namespace]
            }
          }
        }
      }
    }
  )
}
