#!/usr/bin/env bash
# Renders the monitoring charts and manifests and validates them against the
# Kubernetes and CRD schemas. Needs helm, kubectl and kubeconform. CI runs this.
set -euo pipefail
cd "$(dirname "$0")/.."

version() {
  sed -nE "s/^ *$1 *= *\"([^\"]+)\".*/\1/p" infra/cluster/monitoring.tf
}

repo=https://prometheus-community.github.io/helm-charts
kube=1.35.0
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

helm template monitoring-crds prometheus-operator-crds --repo "$repo" \
  --version "$(version prometheus_operator_crds_version)" >"$out/crds.yaml"
helm template monitoring-stack kube-prometheus-stack --repo "$repo" \
  --version "$(version kube_prometheus_stack_version)" \
  --namespace monitoring --kube-version "$kube" --skip-tests \
  --values deploy/monitoring/values.yaml >"$out/stack.yaml"
kubectl kustomize deploy/monitoring >"$out/config.yaml"

# To kubeconform a dashboard is only a string in a ConfigMap, so parse it here.
for dashboard in deploy/monitoring/dashboards/*.json; do
  python3 -m json.tool "$dashboard" >/dev/null || {
    echo "invalid JSON: $dashboard" >&2
    exit 1
  }
done

# CustomResourceDefinition has no schema in the default set. The catalog is
# pinned to a commit, so a change there can't break this check.
catalog=https://raw.githubusercontent.com/datreeio/CRDs-catalog/949aa8790a8382b195262b7b0655f7c91989fb62
kubeconform -strict -summary -kubernetes-version "$kube" \
  -skip CustomResourceDefinition \
  -schema-location default \
  -schema-location "$catalog/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
  "$out"/*.yaml
