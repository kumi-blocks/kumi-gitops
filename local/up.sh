#!/bin/bash
# Local Kumi environment on k3d, with no GitHub and no registry: builds the images from the service checkouts,
# snapshots this repository and kumi-helm (working trees included) into bare mirrors that Argo CD reads, and runs
# bootstrap/up.sh local. Running it again updates the images and the mirrors and lets Argo CD sync.
#
#   KUMI_SOURCES=<dir with kagi, kanri, kura, nagare, kiroku, mado, libs> local/up.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
gitops=$(dirname "$here")
helm_repo=$(cd "${KUMI_HELM:-$gitops/../kumi-helm}" && pwd)
cluster=${KUMI_CLUSTER:-kumi}
state=$here/.state
mkdir -p "$state/git"

"$here/images.sh"

snapshot() {
  local src=$1 mirror=$2 index tree commit
  [ -d "$mirror" ] || git init -q --bare "$mirror"
  index=$(mktemp)
  GIT_INDEX_FILE=$index git -C "$src" read-tree HEAD
  GIT_INDEX_FILE=$index git -C "$src" add -A
  tree=$(GIT_INDEX_FILE=$index git -C "$src" write-tree)
  rm -f "$index"
  commit=$(git -C "$src" commit-tree "$tree" -p HEAD -m "local snapshot")
  git -C "$src" push -q --force "$mirror" "$commit:refs/heads/local"
  echo "mirror $(basename "$mirror") at $commit"
}
snapshot "$gitops" "$state/git/kumi-gitops.git"
snapshot "$helm_repo" "$state/git/kumi-helm.git"

# The kumi.local images exist only on this machine, so the kubelet must not garbage collect them before use.
if ! k3d cluster get "$cluster" >/dev/null 2>&1; then
  k3d cluster create "$cluster" --wait --timeout 300s \
    -p "8080:8080@loadbalancer" \
    -v "$state/git:/repos@server:0" \
    --k3s-arg "--disable=traefik@server:0" \
    --k3s-arg "--disable=metrics-server@server:0" \
    --k3s-arg "--kubelet-arg=image-gc-high-threshold=100@server:0" \
    --k3s-arg "--kubelet-arg=image-gc-low-threshold=99@server:0" \
    --kubeconfig-update-default=false
fi
export KUBECONFIG=$state/kubeconfig
k3d kubeconfig get "$cluster" > "$KUBECONFIG"
if ! kubectl apply -f "$here/coredns-custom.yaml" | grep -q unchanged; then
  kubectl -n kube-system rollout restart deploy/coredns >/dev/null
  kubectl -n kube-system rollout status deploy/coredns --timeout=180s >/dev/null
fi

k3d image import -c "$cluster" kumi.local/{kagi,kanri,kura,nagare,kiroku,mado}:dev >/dev/null
kubectl get pods -A -o json | jq -r '.items[] | select(.spec.containers[].image | startswith("kumi.local/")) | "\(.metadata.namespace) \(.metadata.name)"' |
  while read -r ns pod; do kubectl delete pod -n "$ns" "$pod" --wait=false >/dev/null; done

kubectl create namespace kumi --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl create secret generic kumi-license -n kumi --from-file="$state/license/license.jwt" \
  --from-file="$state/license/trusted_keys.json" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

if kubectl get crd applications.argoproj.io >/dev/null 2>&1; then
  kubectl -n argocd annotate application --all argocd.argoproj.io/refresh=hard --overwrite >/dev/null
fi
ARGOCD_VALUES=$here/argocd-values.yaml "$gitops/bootstrap/up.sh" local

cat <<MSG

Console: http://console.kumi.localhost:8080   Kagi: http://auth.kumi.localhost:8080
Sign in as root with the password in the Secret kagi-bootstrap-admin:
  KUBECONFIG=$KUBECONFIG kubectl -n kumi get secret kagi-bootstrap-admin -o jsonpath='{.data.KAGI_BOOTSTRAP_ADMIN_PASSWORD}' | base64 -d
Grafana: KUBECONFIG=$KUBECONFIG kubectl -n kumi-observability port-forward svc/kumi-lgtm 3000
MSG
