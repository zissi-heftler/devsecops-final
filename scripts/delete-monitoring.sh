#!/usr/bin/env bash
# Deletes the monitoring-config and monitoring-stack Applications and waits
# until they are gone. Used by `make down`.
#
# A plain `kubectl delete` can hang forever: Argo CD deletes the Prometheus
# Operator together with the Prometheus object, and that object has a finalizer
# (monitoring.coreos.com/status-cleanup) that only the operator removes. The
# cluster is about to be destroyed, so the cleanup isn't needed.
set -euo pipefail

apps=(monitoring-config monitoring-stack)
timeout=${TIMEOUT:-600}

kubectl delete application -n argocd "${apps[@]}" --ignore-not-found --wait=false

SECONDS=0
while true; do
  left=$(kubectl get application -n argocd "${apps[@]}" --ignore-not-found -o name)
  [ -z "$left" ] && break

  if [ "$SECONDS" -ge "$timeout" ]; then
    echo "still not deleted after ${timeout}s:" $left >&2
    exit 1
  fi

  # Only objects that are already being deleted and still have a finalizer.
  stuck=$(kubectl get prometheuses.monitoring.coreos.com -n monitoring \
    -o jsonpath='{range .items[?(@.metadata.deletionTimestamp)]}{.metadata.name}{" "}{.metadata.finalizers}{"\n"}{end}' |
    awk 'NF > 1 { print $1 }')
  for name in $stuck; do
    echo "removing the finalizer from prometheus/$name"
    # It may disappear between the two calls, which is what we want anyway.
    kubectl patch prometheuses.monitoring.coreos.com "$name" -n monitoring \
      --type=merge -p '{"metadata":{"finalizers":null}}' || true
  done
  sleep 5
done
echo "monitoring Applications deleted"
