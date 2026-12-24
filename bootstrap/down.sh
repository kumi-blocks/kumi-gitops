#!/bin/bash
# Removes a Kumi environment from the cluster of the current kubeconfig: the apps with everything they created,
# the namespaces (and so the generated Secrets and the data volumes), and Argo CD.
set -euo pipefail
if kubectl get crd applications.argoproj.io >/dev/null 2>&1; then
  if kubectl get application kumi -n argocd >/dev/null 2>&1; then
    kubectl patch application kumi -n argocd --type=merge -p '{"spec":{"syncPolicy":null}}' >/dev/null
  fi
  # Before the Envoy Gateway, which has to be there to release the GatewayClass.
  kubectl delete application kumi-gateway -n argocd --ignore-not-found --wait=true --timeout=5m
  kubectl delete applications -n argocd --all --wait=true --timeout=10m
fi
kubectl delete namespace kumi kumi-observability envoy-gateway-system cnpg-system cert-manager --ignore-not-found --wait=true --timeout=10m
helm uninstall argocd -n argocd --wait >/dev/null 2>&1 || true
kubectl delete namespace argocd --ignore-not-found --wait=true --timeout=5m
echo "environment removed"
