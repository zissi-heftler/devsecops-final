# ── Data sources ──────────────────────────────────────────────────────────────

data "aws_caller_identity" "current" {}

# Use the default VPC and its subnets — ADR (see DESIGN.md)
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }

  # us-east-1e has never supported EKS control plane instances.
  # Exclude it so the cluster creation does not hit UnsupportedAvailabilityZoneException.
  filter {
    name   = "availabilityZone"
    values = ["us-east-1a", "us-east-1b", "us-east-1c", "us-east-1d", "us-east-1f"]
  }
}

# ── EKS cluster ───────────────────────────────────────────────────────────────
# ADR-0001: EKS with a single t3.large node; destroyed after every session.

resource "aws_eks_cluster" "main" {
  name     = var.project
  role_arn = aws_iam_role.cluster.arn
  version  = "1.35"

  vpc_config {
    subnet_ids              = data.aws_subnets.default.ids
    endpoint_public_access  = true
    endpoint_private_access = false
  }

  access_config {
    authentication_mode = "API"
    # Automatically grant the IAM entity that runs terraform apply cluster-admin
    # access via an access entry.  Without this, only explicitly added principals
    # can reach the API — which blocks the helm and kubectl providers.
    bootstrap_cluster_creator_admin_permissions = true
  }

  depends_on = [aws_iam_role_policy_attachment.cluster_policy]
}

# ── EKS cluster IAM role ──────────────────────────────────────────────────────

resource "aws_iam_role" "cluster" {
  name = "${var.project}-eks-cluster"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cluster_policy" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# ── VPC CNI add-on ────────────────────────────────────────────────────────────
# ADR-0015: without this the cluster accepts NetworkPolicy objects and ignores
# them. It takes over the VPC CNI that EKS installs by itself. The version is
# pinned (EKS 1.35 default), so plan needs no permission to look it up. Update it
# by hand: Dependabot does not see it.

resource "aws_eks_addon" "vpc_cni" {
  cluster_name  = aws_eks_cluster.main.name
  addon_name    = "vpc-cni"
  addon_version = "v1.23.3-eksbuild.2"

  configuration_values = jsonencode({
    enableNetworkPolicy = "true"
  })

  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
}

# ── EKS managed node group ────────────────────────────────────────────────────

resource "aws_eks_node_group" "main" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${var.project}-nodes"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = data.aws_subnets.default.ids
  instance_types  = [var.node_instance_type]

  scaling_config {
    desired_size = 1
    min_size     = 1
    max_size     = 1
  }

  depends_on = [
    aws_iam_role_policy_attachment.node_worker_policy,
    aws_iam_role_policy_attachment.node_cni_policy,
    aws_iam_role_policy_attachment.node_ecr_policy,
  ]
}

# ── EKS node IAM role ─────────────────────────────────────────────────────────

resource "aws_iam_role" "node" {
  name = "${var.project}-eks-node"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "node_worker_policy" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "node_cni_policy" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_iam_role_policy_attachment" "node_ecr_policy" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

# ── EKS access entry for the CD IAM role ─────────────────────────────────────
# ADR-0014: CD role needs EKS API access to run kubectl rollout status in cd.yml.
# access_config.authentication_mode = "API" enables access entries (no aws-auth ConfigMap).

resource "aws_eks_access_entry" "cd" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = var.cd_role_arn
  type          = "STANDARD"
}

# CI plan role (read-only): view-only access, so `terraform plan` on pull
# requests can refresh Kubernetes objects without being able to change them.
resource "aws_eks_access_entry" "ci" {
  count         = var.ci_role_arn == null ? 0 : 1
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = var.ci_role_arn
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "ci_view" {
  count         = var.ci_role_arn == null ? 0 : 1
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = var.ci_role_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"

  access_scope {
    type = "cluster"
  }

  depends_on = [aws_eks_access_entry.ci]
}

resource "aws_eks_access_policy_association" "cd_admin" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = var.cd_role_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }

  depends_on = [aws_eks_access_entry.cd]
}

# ── Helm and kubectl providers (after cluster exists) ─────────────────────────
# Use exec instead of a static token: aws_eks_cluster_auth fetches the token at
# plan time and it expires before the helm/kubectl resources run after the
# ~10 min cluster creation.  exec calls `aws eks get-token` fresh at connect time.

provider "helm" {
  kubernetes {
    host                   = aws_eks_cluster.main.endpoint
    cluster_ca_certificate = base64decode(aws_eks_cluster.main.certificate_authority[0].data)
    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", aws_eks_cluster.main.name, "--region", var.aws_region]
    }
  }
}

provider "kubectl" {
  host                   = aws_eks_cluster.main.endpoint
  cluster_ca_certificate = base64decode(aws_eks_cluster.main.certificate_authority[0].data)
  load_config_file       = false
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", aws_eks_cluster.main.name, "--region", var.aws_region]
  }
}

# ── Namespaces ────────────────────────────────────────────────────────────────

resource "kubectl_manifest" "ns_dev" {
  yaml_body = <<-YAML
    apiVersion: v1
    kind: Namespace
    metadata:
      name: dev
  YAML

  depends_on = [aws_eks_node_group.main]
}

resource "kubectl_manifest" "ns_production" {
  yaml_body = <<-YAML
    apiVersion: v1
    kind: Namespace
    metadata:
      name: production
  YAML

  depends_on = [aws_eks_node_group.main]
}

# ── Argo CD — installed via Helm (ADR-0008) ───────────────────────────────────

resource "helm_release" "argocd" {
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = "7.7.11"
  namespace        = "argocd"
  create_namespace = true

  # Minimal values: disable dex (SSO), use insecure mode (no TLS on internal
  # server — port-forward already encrypts the connection).
  set {
    name  = "configs.params.server\\.insecure"
    value = "true"
  }

  # Reduce resource footprint for a single-node cluster.
  set {
    name  = "redis-ha.enabled"
    value = "false"
  }
  set {
    name  = "controller.replicas"
    value = "1"
  }
  set {
    name  = "server.replicas"
    value = "1"
  }
  set {
    name  = "repoServer.replicas"
    value = "1"
  }
  set {
    name  = "applicationSet.replicas"
    value = "1"
  }

  # Metrics Services, scraped by Prometheus (ADR-0015). The ServiceMonitor is in
  # deploy/monitoring/.
  set {
    name  = "controller.metrics.enabled"
    value = "true"
  }
  set {
    name  = "server.metrics.enabled"
    value = "true"
  }
  set {
    name  = "repoServer.metrics.enabled"
    value = "true"
  }

  depends_on = [aws_eks_node_group.main]

  timeout = 600
}

# ── Argo CD Application — dev overlay (ADR-0008, ADR-0009) ───────────────────

resource "kubectl_manifest" "argocd_app_dev" {
  yaml_body = <<-YAML
    apiVersion: argoproj.io/v1alpha1
    kind: Application
    metadata:
      name: items-api-dev
      namespace: argocd
      finalizers:
        - resources-finalizer.argocd.argoproj.io
    spec:
      project: default
      source:
        repoURL: https://github.com/zissi-heftler/devsecops-final.git
        targetRevision: HEAD
        path: deploy/overlays/dev
      destination:
        server: https://kubernetes.default.svc
        namespace: dev
      syncPolicy:
        automated:
          prune: true
          selfHeal: true
        syncOptions:
          - CreateNamespace=true
  YAML

  depends_on = [helm_release.argocd]
}

# ── Argo CD Application — production overlay (ADR-0009) ──────────────────────

resource "kubectl_manifest" "argocd_app_production" {
  yaml_body = <<-YAML
    apiVersion: argoproj.io/v1alpha1
    kind: Application
    metadata:
      name: items-api-production
      namespace: argocd
      finalizers:
        - resources-finalizer.argocd.argoproj.io
    spec:
      project: default
      source:
        repoURL: https://github.com/zissi-heftler/devsecops-final.git
        targetRevision: HEAD
        path: deploy/overlays/production
      destination:
        server: https://kubernetes.default.svc
        namespace: production
      syncPolicy:
        automated:
          prune: true
          selfHeal: true
        syncOptions:
          - CreateNamespace=true
  YAML

  depends_on = [helm_release.argocd]
}
