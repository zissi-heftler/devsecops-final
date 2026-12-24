# ── Monitoring: Prometheus and Grafana (ADR-0015) ────────────────────────────
# Terraform creates the namespace and three Argo CD Applications, and Argo CD
# installs the rest from the chart repository and from Git.
#
# The Applications are not ordered. Until the CRDs exist, the other two fail to
# sync and retry.

# scripts/validate-monitoring.sh reads the chart versions from here.
# They are updated by hand: Dependabot does not see them.
locals {
  prometheus_operator_crds_version = "34.0.0" # operator v0.96.0, same as the stack chart
  kube_prometheus_stack_version    = "96.9.4"
}

resource "kubectl_manifest" "ns_monitoring" {
  yaml_body = <<-YAML
    apiVersion: v1
    kind: Namespace
    metadata:
      name: monitoring
  YAML

  depends_on = [aws_eks_node_group.main]
}

# The CRDs are too large for a client-side apply, so this one uses server-side
# apply and holds nothing else.
resource "kubectl_manifest" "argocd_app_monitoring_crds" {
  yaml_body = <<-YAML
    apiVersion: argoproj.io/v1alpha1
    kind: Application
    metadata:
      name: monitoring-crds
      namespace: argocd
      finalizers:
        - resources-finalizer.argocd.argoproj.io
    spec:
      project: default
      source:
        repoURL: https://prometheus-community.github.io/helm-charts
        chart: prometheus-operator-crds
        targetRevision: ${local.prometheus_operator_crds_version}
      destination:
        server: https://kubernetes.default.svc
        namespace: monitoring
      syncPolicy:
        automated:
          prune: true
          selfHeal: true
        syncOptions:
          - ServerSideApply=true
        retry:
          limit: 10
          backoff:
            duration: 15s
            factor: 2
            maxDuration: 3m
  YAML

  depends_on = [helm_release.argocd]
}

# Two sources: the chart, and this repository for its values file.
# Don't set a releaseName: Argo CD overwrites the app.kubernetes.io/instance
# label with the Application name, and the chart's selectors rely on that label.
resource "kubectl_manifest" "argocd_app_monitoring_stack" {
  yaml_body = <<-YAML
    apiVersion: argoproj.io/v1alpha1
    kind: Application
    metadata:
      name: monitoring-stack
      namespace: argocd
      finalizers:
        - resources-finalizer.argocd.argoproj.io
    spec:
      project: default
      sources:
        - repoURL: https://prometheus-community.github.io/helm-charts
          chart: kube-prometheus-stack
          targetRevision: ${local.kube_prometheus_stack_version}
          helm:
            skipCrds: true
            valueFiles:
              - $values/deploy/monitoring/values.yaml
        - repoURL: https://github.com/zissi-heftler/devsecops-final.git
          targetRevision: ${var.monitoring_revision}
          ref: values
      destination:
        server: https://kubernetes.default.svc
        namespace: monitoring
      syncPolicy:
        automated:
          prune: true
          selfHeal: true
        syncOptions:
          - SkipDryRunOnMissingResource=true
        retry:
          limit: 10
          backoff:
            duration: 15s
            factor: 2
            maxDuration: 3m
  YAML

  depends_on = [helm_release.argocd, kubectl_manifest.ns_monitoring]
}

# Our own ServiceMonitors and dashboards.
resource "kubectl_manifest" "argocd_app_monitoring_config" {
  yaml_body = <<-YAML
    apiVersion: argoproj.io/v1alpha1
    kind: Application
    metadata:
      name: monitoring-config
      namespace: argocd
      finalizers:
        - resources-finalizer.argocd.argoproj.io
    spec:
      project: default
      source:
        repoURL: https://github.com/zissi-heftler/devsecops-final.git
        targetRevision: ${var.monitoring_revision}
        path: deploy/monitoring
      destination:
        server: https://kubernetes.default.svc
        namespace: monitoring
      syncPolicy:
        automated:
          prune: true
          selfHeal: true
        syncOptions:
          - SkipDryRunOnMissingResource=true
        retry:
          limit: 10
          backoff:
            duration: 15s
            factor: 2
            maxDuration: 3m
  YAML

  depends_on = [helm_release.argocd, kubectl_manifest.ns_monitoring]
}
