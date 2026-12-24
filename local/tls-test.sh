#!/bin/bash
# Proves on the local cluster what the ADR 47 asks of Postgres and of the edge. Each refusal has a connection to the same
# address that works, so a target that is down fails the test instead of passing it.
#
#   KUBECONFIG=local/.state/kubeconfig local/tls-test.sh
#
# The local environment serves the browser over HTTP, so the edge runs here in a namespace of its own, with the
# kumi-gateway chart as an environment with a domain installs it and with Pebble, the test server of Let's Encrypt.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
charts=${KUMI_HELM:-$here/../../kumi-helm}/charts
postgres_image=postgres:18-alpine
pebble_image=ghcr.io/letsencrypt/pebble@sha256:0c81f05db371f436c97fb894bd6d2ab8fc9c8e2ce40f8bef8a8e15941bcd75ef
ns=kumi-tls-test
# Pebble finds the domain by the DNS of the cluster, so the domain is the name of the Service of the proxy.
domain=kumi-tls-test.envoy-gateway-system.svc.cluster.local
work=$(mktemp -d)
failures=0

cleanup() {
  kubectl delete namespace "$ns" --ignore-not-found --wait=false >/dev/null
  kubectl -n kumi delete pod tls-test --ignore-not-found --wait=false >/dev/null
  rm -rf "$work"
}
trap cleanup EXIT

# check <what> <text the output must have> <command...>
check() {
  local what=$1 want=$2 got
  shift 2
  got=$("$@" 2>&1 || true)
  if [[ "$got" == *"$want"* ]]; then printf 'ok    %s\n' "$what"
  else printf 'FAIL  %s: want "%s", got "%s"\n' "$what" "$want" "$got"; failures=$((failures + 1)); fi
}

# --- Postgres. The label is the one of the restore, which the network policy lets reach the database.
kubectl -n kumi delete pod tls-test --ignore-not-found >/dev/null
kubectl -n kumi apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: tls-test
  labels: {app.kubernetes.io/name: kumi-restore}
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 0
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 70, seccompProfile: {type: RuntimeDefault}}
  volumes:
    - {name: ca, configMap: {name: kumi-ca-bundle}}
  containers:
    - name: psql
      image: $postgres_image
      command: [sleep, "900"]
      env:
        - {name: PGHOST, value: kumi-pg-rw}
        - {name: PGDATABASE, value: postgres}
        - {name: PGCONNECT_TIMEOUT, value: "10"}
        - name: PGUSER
          valueFrom: {secretKeyRef: {name: kumi-pg-admin, key: username}}
        - name: PGPASSWORD
          valueFrom: {secretKeyRef: {name: kumi-pg-admin, key: password}}
      volumeMounts:
        - {name: ca, mountPath: /etc/kumi/ca, readOnly: true}
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
kubectl -n kumi wait pod tls-test --for=condition=Ready --timeout=120s >/dev/null
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 -subj /CN=another-ca \
  -keyout "$work/other.key" -out "$work/other.crt" 2>/dev/null
kubectl -n kumi exec -i tls-test -- sh -c 'cat > /tmp/other.crt' < "$work/other.crt"
for _ in $(seq 30); do kubectl -n kumi exec tls-test -- nc -z -w 1 kumi-pg-rw 5432 && break; sleep 1; done

sql() { kubectl -n kumi exec tls-test -- psql "$1" -Atc "select version from pg_stat_ssl where pid = pg_backend_pid()"; }
ours=sslrootcert=/etc/kumi/ca/ca.crt
address=$(kubectl -n kumi get service kumi-pg-rw -o jsonpath='{.spec.clusterIP}')
check "Postgres accepts who verifies it with our CA" TLSv1.3 sql "sslmode=verify-full $ours"
check "Postgres refuses a connection without TLS" "no encryption" sql "sslmode=disable"
check "a client with another CA does not connect" "certificate verify failed" sql "sslmode=verify-full sslrootcert=/tmp/other.crt"
check "a client does not connect to a name the certificate lacks" "does not match host name" sql "host=$address sslmode=verify-full $ours"

# --- The edge.
kubectl delete namespace "$ns" --ignore-not-found >/dev/null
kubectl create namespace "$ns" >/dev/null
kubectl -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata: {name: pebble}
data:
  config.json: |
    {"pebble": {"listenAddress": "0.0.0.0:14000", "managementListenAddress": "0.0.0.0:15000",
      "certificate": "test/certs/localhost/cert.pem", "privateKey": "test/certs/localhost/key.pem",
      "httpPort": 80, "tlsPort": 443}}
---
apiVersion: v1
kind: Pod
metadata: {name: pebble, labels: {app: pebble}}
spec:
  volumes:
    - {name: config, configMap: {name: pebble}}
  containers:
    - name: pebble
      image: $pebble_image
      args: [-config, /config/config.json]
      volumeMounts:
        - {name: config, mountPath: /config}
---
apiVersion: v1
kind: Service
metadata: {name: pebble}
spec: {selector: {app: pebble}, ports: [{port: 14000}]}
---
apiVersion: v1
kind: Pod
metadata: {name: app, labels: {app: app}}
spec:
  containers:
    - {name: app, image: $postgres_image, command: [sh, -c, 'while :; do printf "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nserved" | nc -l -p 8080; done']}
---
apiVersion: v1
kind: Service
metadata: {name: app}
spec: {selector: {app: app}, ports: [{port: 8080}]}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: app}
spec:
  parentRefs: [{name: kumi, sectionName: https}]
  hostnames: [$domain]
  rules: [{backendRefs: [{name: app, port: 8080}]}]
YAML
# Only here: the certificate of Pebble itself comes from a CA that nobody trusts.
helm template edge "$charts/kumi-gateway" -n "$ns" --set gatewayClass.create=false --set tls.enabled=true \
  --set "tls.hostnames={$domain}" --set tls.acme.server="https://pebble.$ns.svc.cluster.local:14000/dir" \
  --set envoyProxy.service.name=kumi-tls-test --set envoyProxy.service.type=ClusterIP |
  yq '(select(.kind == "Issuer") | .spec.acme.skipTLSVerify) = true' | kubectl -n "$ns" apply -f - >/dev/null
check "ACME issues the certificate through port 80, which redirects" "condition met" \
  kubectl -n "$ns" wait certificate kumi --for=condition=Ready --timeout=180s

request() { kubectl -n "$ns" exec app -- sh -c "wget -S -T 10 --no-check-certificate -O - $* 2>&1"; }
# nc of busybox closes with its input, so the sleep keeps it open for the answer.
raw() { kubectl -n "$ns" exec app -- sh -c "(printf 'GET /v1/x?y=1 HTTP/1.1\\r\\nHost: $domain\\r\\nConnection: close\\r\\n\\r\\n'; sleep 2) | nc -w 5 $domain 80"; }
# The route takes a moment to reach the proxy.
for _ in $(seq 30); do raw | grep -q " 301 " && break; sleep 2; done
check "port 80 answers 301" "301 Moved Permanently" raw
check "port 80 sends the same address to https" "location: https://$domain/v1/x?y=1" raw
for _ in $(seq 30); do request "https://$domain/" | grep -q served && break; sleep 2; done
check "port 443 reaches the application" served request "https://$domain/"

[ "$failures" = 0 ] || { echo "$failures failures" >&2; exit 1; }
echo "the TLS of the Postgres and of the edge holds"
