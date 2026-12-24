#!/bin/bash
# Proves on the local cluster that the network policy is enforced, in both directions (ADR 46): a flow of kumi-network is
# open, and everything else is closed. Each "closed" has an "open" to the same address, so a target that is down, or a
# cluster that ignores the policy, fails the test instead of passing it.
#
#   KUBECONFIG=local/.state/kubeconfig local/network-test.sh
#
# The internet is a container with a public address on the Docker network of a second, throwaway bridge.
set -euo pipefail
cluster=${KUMI_CLUSTER:-kumi}
image=postgres:18-alpine
net=kumi-network-test
public=198.51.99.10
failures=0

cleanup() {
  for ns in kumi kumi-observability default; do
    kubectl -n "$ns" delete pod -l kumi-network-test=true --ignore-not-found --wait=false >/dev/null
  done
  docker rm -f "$net" >/dev/null 2>&1 || true
  docker network disconnect "$net" "k3d-$cluster-server-0" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup

docker network create --subnet 198.51.99.0/24 "$net" >/dev/null
docker run -d --name "$net" --network "$net" --ip "$public" "$image" \
  sh -c 'for p in 443 25; do while :; do echo ok | nc -l -p $p; done & done; wait' >/dev/null
docker network connect "$net" "k3d-$cluster-server-0"
# The same machine, by its private address on the network of the cluster.
docker network connect "k3d-$cluster" "$net"
private=$(docker inspect "$net" --format "{{(index .NetworkSettings.Networks \"k3d-$cluster\").IPAddress}}")

# probe_pod <name> <namespace> <value of app.kubernetes.io/name>
probe_pod() {
  kubectl -n "$2" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: network-test-$1
  labels: {kumi-network-test: "true", app.kubernetes.io/name: $3}
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 70, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: probe
      image: $image
      command: [sleep, "900"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
}
probe_pod stranger kumi stranger
probe_pod outsider default stranger
for name in platform-nagare platform-mado platform-kiroku platform-kagi kumi-restore; do probe_pod "${name#*-}" kumi "$name"; done
for ns in kumi default; do kubectl -n "$ns" wait pod -l kumi-network-test=true --for=condition=Ready --timeout=120s >/dev/null; done
# The rules of a new pod take a moment to reach the node.
sleep 5

# expect <open|closed> <pod> <host> <port>
expect() {
  local want=$1 pod=network-test-$2 ns=kumi got=closed
  [ "$2" = outsider ] && ns=default
  if kubectl -n "$ns" exec "$pod" -- nc -z -w 3 "$3" "$4" >/dev/null 2>&1; then got=open; fi
  if [ "$got" = "$want" ]; then printf 'ok    %-9s %-6s %s:%s\n' "$2" "$got" "$3" "$4"
  else printf 'FAIL  %-9s is %s, want %s: %s:%s\n' "$2" "$got" "$want" "$3" "$4"; failures=$((failures + 1)); fi
}

svc() { echo "$1.${2:-kumi}.svc.cluster.local"; }
postgres=$(svc kumi-pg-rw) kafka=$(svc redpanda) files=$(svc kumi-objectstore)

expect open restore "$postgres" 5432
expect open restore "$kafka" 9092
expect open kiroku "$files" 8333
expect open mado "$(svc platform-kanri-server)" 8080
expect open mado "$(svc platform-kagi-server)" 8000
expect open nagare "$(svc otel-collector kumi-observability)" 4318
for who in stranger outsider; do
  expect closed "$who" "$postgres" 5432
  expect closed "$who" "$kafka" 9092
  expect closed "$who" "$files" 8333
  expect closed "$who" "$(svc platform-kanri-server)" 8080
  expect closed "$who" "$(svc platform-kagi-server)" 8000
  expect closed "$who" "$(svc otel-collector kumi-observability)" 4318
done

# A service reaches what it needs, and not what it does not.
expect closed mado "$kafka" 9092
expect closed mado "$files" 8333
expect closed nagare "$files" 8333
expect closed nagare "$(svc platform-kanri-server)" 8080
expect closed nagare "$(svc core-kura-server)" 8080

# The way out: Nagare calls the internet, and neither the private network nor a port that no endpoint may have.
expect open nagare "$public" 443
expect closed nagare "$public" 25
expect closed nagare "$private" 443
expect open outsider "$private" 443
expect open outsider "$public" 25
expect open kagi "$public" 443
for who in stranger mado kiroku; do expect closed "$who" "$public" 443; done
expect closed nagare kubernetes.default.svc.cluster.local 443
expect open outsider kubernetes.default.svc.cluster.local 443

[ "$failures" = 0 ] || { echo "$failures failures" >&2; exit 1; }
echo "the network policy holds"
