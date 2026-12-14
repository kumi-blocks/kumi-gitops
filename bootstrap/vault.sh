#!/usr/bin/env bash
# Vault helpers for the bootstrap Makefile. The root token is read from the vault-root Secret and passed to
# vault-0 on stdin, never as an argument, never printed.
#   vault.sh put <namespace>/<secret>   JSON object on stdin -> kv kumi/<namespace>/<secret>
#   vault.sh kagi-token                 Kagi's token (id from kumi/kumi/platform-kagi-env), policy kagi-transit
set -euo pipefail
: "${KUBECONFIG:?set KUBECONFIG}"
NS=${VAULT_NS:-kumi-infra}
POD=${VAULT_POD:-vault-0}

root_token() {
  kubectl --kubeconfig "$KUBECONFIG" get secret vault-root -n "$NS" -o jsonpath='{.data.token}' | base64 -d
}

vault_exec() {
  kubectl --kubeconfig "$KUBECONFIG" exec -i -n "$NS" "$POD" -- \
    sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; '"$1"
}

case ${1:-} in
  put)
    path=${2:?usage: vault.sh put <namespace>/<secret>}
    { root_token; echo; cat; } | vault_exec "vault kv put -mount=kumi '$path' - >/dev/null"
    echo "kumi/$path"
    ;;
  kagi-token)
    { root_token; echo; } | vault_exec '
      id=$(vault kv get -mount=kumi -field=KAGI_VAULT_TOKEN kumi/platform-kagi-env)
      vault token lookup "$id" >/dev/null 2>&1 ||
        vault token create -id="$id" -policy=kagi-transit -orphan -ttl=87600h -display-name=kagi-dev >/dev/null
      echo "kagi token ready"'
    ;;
  *)
    echo "usage: vault.sh put <namespace>/<secret> | kagi-token" >&2
    exit 1
    ;;
esac
