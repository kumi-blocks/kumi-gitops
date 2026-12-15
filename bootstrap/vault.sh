#!/usr/bin/env bash
# Vault helpers for the bootstrap Makefile. The root token is read from the vault-root Secret and passed to
# vault-0 on stdin, never as an argument, never printed.
#   vault.sh put <namespace>/<secret>   JSON object on stdin -> kv/<namespace>/<secret>
#   vault.sh kagi-token                 Kagi's token (id from kv/kumi/platform-kagi-env), policy kagi-transit
#   vault.sh nagare-token               Nagare's Transit key (derived) and token (id from kv/kumi/platform-nagare-env),
#                                       policy nagare-transit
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
    { root_token; echo; cat; } | vault_exec "vault kv put -mount=kv '$path' - >/dev/null"
    echo "kv/$path"
    ;;
  kagi-token)
    { root_token; echo; } | vault_exec '
      id=$(vault kv get -mount=kv -field=KAGI_VAULT_TOKEN kumi/platform-kagi-env)
      vault token lookup "$id" >/dev/null 2>&1 ||
        vault token create -id="$id" -policy=kagi-transit -orphan -ttl=87600h -display-name=kagi-dev >/dev/null
      echo "kagi token ready"'
    ;;
  nagare-token)
    { root_token; echo; } | vault_exec '
      vault read transit/keys/nagare-webhook-secrets >/dev/null 2>&1 ||
        vault write -f transit/keys/nagare-webhook-secrets derived=true >/dev/null
      id=$(vault kv get -mount=kv -field=NAGARE_VAULT_TOKEN kumi/platform-nagare-env)
      vault token lookup "$id" >/dev/null 2>&1 ||
        vault token create -id="$id" -policy=nagare-transit -orphan -ttl=87600h -display-name=nagare-dev >/dev/null
      echo "nagare key and token ready"'
    ;;
  *)
    echo "usage: vault.sh put <namespace>/<secret> | kagi-token | nagare-token" >&2
    exit 1
    ;;
esac
