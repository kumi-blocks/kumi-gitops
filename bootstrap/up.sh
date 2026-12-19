#!/bin/bash
# Brings a Kumi environment up on the cluster of the current kubeconfig: installs Argo CD and the app of apps of
# environments/<env>, and waits until every app is synced and healthy. Running it again is safe.
#
#   bootstrap/up.sh <env> [extra values file for platform/ ...]
set -euo pipefail
env=${1:?usage: up.sh <environment> [values file ...]}
shift
here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")
[ -f "$root/environments/$env/platform.yaml" ] || { echo "no environments/$env/platform.yaml" >&2; exit 1; }

argocd_version=10.20.12
helm upgrade --install argocd oci://ghcr.io/argoproj/argo-helm/argo-cd --version "$argocd_version" -n argocd --create-namespace \
  -f "$here/argocd-values.yaml" ${ARGOCD_VALUES:+-f "$ARGOCD_VALUES"} --wait --timeout 10m >/dev/null
echo "argo cd ready"

values=("environments/$env/platform.yaml")
for f in "$@"; do values+=("$f"); done
merged=$(cd "$root" && yq eval-all '. as $item ireduce ({}; . * $item)' platform/values.yaml "${values[@]}")
repo=$(echo "$merged" | yq '.repos.gitops')
revision=$(echo "$merged" | yq '.revision')

kubectl apply -f - >/dev/null <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: kumi
  namespace: argocd
spec:
  project: default
  source:
    repoURL: $repo
    targetRevision: $revision
    path: platform
    helm:
      releaseName: platform
      valueFiles: [$(IFS=,; echo "${values[*]/#/../}")]
  destination:
    server: https://kubernetes.default.svc
    namespace: argocd
  syncPolicy:
    automated: {prune: true, selfHeal: true}
YAML
echo "app of apps applied ($repo @ $revision, environment $env)"

deadline=$((SECONDS + ${TIMEOUT:-1800}))
while :; do
  status=$(kubectl get applications -n argocd -o json | jq -r '.items[] | "\(.metadata.name) \(.status.sync.status // "-") \(.status.health.status // "-")"')
  pending=$(echo "$status" | awk '$2 != "Synced" || $3 != "Healthy"')
  if [ -n "$status" ] && [ -z "$pending" ] && [ "$(echo "$status" | wc -l)" -gt 1 ]; then break; fi
  if [ $SECONDS -ge $deadline ]; then echo "timed out; not ready:"; echo "$pending"; exit 1; fi
  sleep 10
done
echo "$status" | column -t
echo "environment $env is up"
