# ── S3 remote-state bucket ────────────────────────────────────────────────────
# Bootstrap itself uses local state (classic chicken-and-egg).
# infra/cluster/ points its backend here.

resource "aws_s3_bucket" "tf_state" {
  bucket = "${var.project}-tf-state"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "tf_state" {
  bucket = aws_s3_bucket.tf_state.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "tf_state" {
  bucket = aws_s3_bucket.tf_state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "tf_state" {
  bucket = aws_s3_bucket.tf_state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ── ECR repository ────────────────────────────────────────────────────────────

resource "aws_ecr_repository" "app" {
  name                 = var.project
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep last 10 images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 10
      }
      action = { type = "expire" }
    }]
  })
}

# ── GitHub Actions OIDC provider ──────────────────────────────────────────────

data "tls_certificate" "github" {
  url = "https://token.actions.githubusercontent.com/.well-known/openid-configuration"
}

resource "aws_iam_openid_connect_provider" "github" {
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.github.certificates[0].sha1_fingerprint]
}

# ── Local: repo path used in trust conditions ─────────────────────────────────

locals {
  repo_ref = "${var.github_org}/${var.github_repo}"
}

# ── CI IAM role (read-only plan; trusted on pull_request) ────────────────────
# ADR-0014: used only by the terraform-plan job in ci.yml. Read-only policy below.

data "aws_iam_policy_document" "ci_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_org}@*/${var.github_repo}@*:pull_request"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

# Read-only role for `terraform plan` on pull requests (infra/cluster). Never
# writes: PR code is untrusted, so PR jobs must not hold write credentials.
# The plan runs with -lock=false, so it does not write a lock file to S3 either.
data "aws_iam_policy_document" "ci_policy" {
  # Read the cluster module's remote state (no write, no lock).
  statement {
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.tf_state.arn]
  }

  statement {
    effect  = "Allow"
    actions = ["s3:GetObject"]
    resources = [
      "${aws_s3_bucket.tf_state.arn}/cluster/terraform.tfstate",
      "${aws_s3_bucket.tf_state.arn}/bootstrap/terraform.tfstate",
    ]
  }

  # Refresh EKS, its node group and access entries.
  statement {
    effect = "Allow"
    actions = [
      "eks:DescribeCluster",
      "eks:ListNodegroups",
      "eks:DescribeNodegroup",
      "eks:ListAccessEntries",
      "eks:DescribeAccessEntry",
      "eks:ListAssociatedAccessPolicies",
      "eks:ListAccessPolicies",
      "eks:ListTagsForResource",
    ]
    resources = [
      "arn:aws:eks:${var.aws_region}:*:cluster/${var.project}",
      "arn:aws:eks:${var.aws_region}:*:nodegroup/${var.project}/*/*",
      # Access entries are a separate ARN type; DescribeAccessEntry needs it.
      "arn:aws:eks:${var.aws_region}:*:access-entry/${var.project}/*",
    ]
  }

  # Refresh the VPC CNI add-on. Add-ons are their own ARN type.
  statement {
    effect = "Allow"
    actions = [
      "eks:DescribeAddon",
      "eks:ListTagsForResource",
    ]
    resources = ["arn:aws:eks:${var.aws_region}:*:addon/${var.project}/vpc-cni/*"]
  }

  # Refresh the cluster and node IAM roles.
  statement {
    effect = "Allow"
    actions = [
      "iam:GetRole",
      "iam:GetRolePolicy",
      "iam:ListRolePolicies",
      "iam:ListAttachedRolePolicies",
      "iam:ListInstanceProfilesForRole",
      "iam:ListRoleTags",
    ]
    resources = ["arn:aws:iam::*:role/${var.project}-*"]
  }

  # Describe-only API: AWS requires "*" as the resource.
  statement {
    effect    = "Allow"
    actions   = ["ec2:Describe*"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "ci" {
  name               = "${var.project}-ci"
  assume_role_policy = data.aws_iam_policy_document.ci_assume.json
}

resource "aws_iam_role_policy" "ci" {
  name   = "ecr-read"
  role   = aws_iam_role.ci.id
  policy = data.aws_iam_policy_document.ci_policy.json
}

# ── CD IAM role (ECR write + EKS; trusted on main + dev environment) ────────────────
# ADR-0014: ECR push + eks:DescribeCluster + eks:AccessKubernetesApi.

data "aws_iam_policy_document" "cd_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values = [
        # ci.yml build-push (no environment)
        "repo:${var.github_org}@*/${var.github_repo}@*:ref:refs/heads/main",
        # cd.yml deploy-dev: a job with `environment:` gets this sub instead of
        # the ref. It carries no branch, so the dev environment itself must be
        # restricted to main in the GitHub repo settings.
        "repo:${var.github_org}@*/${var.github_repo}@*:environment:dev",
        # cd.yml deploy-prod: same reasoning as dev. The production environment
        # must also be restricted to main in the GitHub repo settings.
        "repo:${var.github_org}@*/${var.github_repo}@*:environment:production",
      ]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "cd_policy" {
  statement {
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:GetDownloadUrlForLayer",
      "ecr:BatchGetImage",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
    ]
    resources = [aws_ecr_repository.app.arn]
  }

  # EKS access is added in week 4 when cd.yml wires Argo CD.
  # Scoped here already so the role is correct from day one.
  statement {
    effect = "Allow"
    actions = [
      "eks:DescribeCluster",
      "eks:AccessKubernetesApi",
    ]
    resources = ["arn:aws:eks:${var.aws_region}:*:cluster/${var.project}"]
  }
}

resource "aws_iam_role" "cd" {
  name               = "${var.project}-cd"
  assume_role_policy = data.aws_iam_policy_document.cd_assume.json
}

resource "aws_iam_role_policy" "cd" {
  name   = "ecr-push-eks"
  role   = aws_iam_role.cd.id
  policy = data.aws_iam_policy_document.cd_policy.json
}
