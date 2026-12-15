# One-time steps on a new cluster. `make up` installs Argo CD, the cluster Secret and the root app; Argo CD then
# installs everything under apps/ from the develop branch. Vault starts sealed and empty: `make vault-init`
# initializes it, then `make dev-values` (fresh cluster) or `make vault-seed` (copy the Secrets a cluster already
# has) fills kv/<namespace>/<secret>, which External Secrets turns into the Secrets the charts name.
KUBECONFIG ?= $(HOME)/.kube/kumi-dev.yaml
export KUBECONFIG

ENVIRONMENT ?= dev
ARGOCD_CHART_VERSION := 10.20.12
NS := argocd
SECRETS := .secrets
KUBECTL := kubectl --kubeconfig $(KUBECONFIG)
NODE_IP = $(firstword $(shell $(KUBECTL) get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}'))
comma := ,

.PHONY: up argocd cluster root gitops-key ghcr-creds vault-init vault-seed dev-values nagare-values edge-cert nagare-sink-cert kagi-token nagare-token status

up: argocd cluster root

argocd:
	@helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null
	helm --kubeconfig $(KUBECONFIG) upgrade --install argocd argo/argo-cd --version $(ARGOCD_CHART_VERSION) -n $(NS) --create-namespace \
		-f ../argocd/values.yaml --wait --timeout 10m

# The in-cluster destination, labelled with its environment and annotated with the node address, which
# ApplicationSets read (Redpanda's external listener) so it never has to be written in this repository.
cluster:
	@printf '%s\n' \
		'apiVersion: v1' 'kind: Secret' 'metadata:' '  name: cluster-$(ENVIRONMENT)' '  namespace: $(NS)' \
		'  labels:' '    argocd.argoproj.io/secret-type: cluster' '    kumi.dev/environment: $(ENVIRONMENT)' \
		'  annotations:' '    kumi.dev/node-ip: "$(NODE_IP)"' 'stringData:' '  name: in-cluster' \
		'  server: https://kubernetes.default.svc' | $(KUBECTL) apply -f -

root:
	$(KUBECTL) apply -f ../apps/platform/root.yaml

# Read-only deploy key of kumi-gitops. KEY is the private key file; it is read by kubectl, never printed.
gitops-key:
	@test -f "$(KEY)" || { echo "usage: make gitops-key KEY=<private key file>" >&2; exit 1; }
	$(KUBECTL) create secret generic repo-kumi-gitops -n $(NS) --dry-run=client -o yaml \
		--from-literal=type=git --from-literal=url=git@github.com:kumi-labs/kumi-gitops.git \
		--from-file=sshPrivateKey=$(KEY) | $(KUBECTL) apply -f -
	$(KUBECTL) label secret repo-kumi-gitops -n $(NS) argocd.argoproj.io/secret-type=repository --overwrite

# The charts on GHCR (OCI). The token (classic, read:packages only) is read from stdin without echo.
ghcr-creds:
	@test -n "$(GHCR_USER)" || { echo "usage: make ghcr-creds GHCR_USER=<github login>" >&2; exit 1; }
	@printf 'read:packages token: ' >&2; stty -echo; read -r token; stty echo; echo >&2; \
	printf '%s' "$$token" | $(KUBECTL) create secret generic repo-ghcr-charts -n $(NS) --dry-run=client -o yaml \
		--from-literal=type=helm --from-literal=name=kumi-charts --from-literal=url=ghcr.io/kumi-labs/charts \
		--from-literal=enableOCI=true --from-literal=username=$(GHCR_USER) --from-file=password=/dev/stdin \
		| $(KUBECTL) apply -f - >/dev/null && echo "secret repo-ghcr-charts applied" >&2
	$(KUBECTL) label secret repo-ghcr-charts -n $(NS) argocd.argoproj.io/secret-type=repository --overwrite

# Vault (dev). The root token and the unseal key go to the Secrets vault-root and vault-unseal (read by the
# vault-config Job and the dev-only unsealer) and to .secrets/vault-init.json (gitignored), never to the terminal.
VAULT_NS := kumi-infra
VAULT_POD := vault-0
VAULT := ./vault.sh
SECRET_FILES = $(wildcard ../environments/$(ENVIRONMENT)/secrets/*/*.yaml)

vault-init:
	@$(KUBECTL) wait --for=jsonpath='{.status.phase}'=Running pod/$(VAULT_POD) -n $(VAULT_NS) --timeout=5m >/dev/null
	@if $(KUBECTL) exec -n $(VAULT_NS) $(VAULT_POD) -- vault status -format=json | grep -q '"initialized": true'; then \
		echo "Vault is already initialized"; exit 0; fi; \
	mkdir -p $(SECRETS) && umask 077 && \
	$(KUBECTL) exec -n $(VAULT_NS) $(VAULT_POD) -- vault operator init -key-shares=1 -key-threshold=1 -format=json \
		> $(SECRETS)/vault-init.json && \
	jq --arg ns $(VAULT_NS) '{apiVersion: "v1", kind: "List", items: [ \
		{apiVersion: "v1", kind: "Secret", metadata: {name: "vault-unseal", namespace: $$ns}, stringData: {key: .unseal_keys_b64[0]}}, \
		{apiVersion: "v1", kind: "Secret", metadata: {name: "vault-root", namespace: $$ns}, stringData: {token: .root_token}}]}' \
		$(SECRETS)/vault-init.json | $(KUBECTL) apply -f - >/dev/null && \
	echo "Vault initialized; the unsealer unseals it within 10s (keys kept in $(SECRETS)/vault-init.json)"

# Copies every Secret that an ExternalSecret in environments/$(ENVIRONMENT)/secrets names from the cluster into Vault.
vault-seed:
	@for f in $(SECRET_FILES); do \
		ns=$$(basename $$(dirname $$f)); name=$$(basename $$f .yaml); \
		if ! $(KUBECTL) get secret $$name -n $$ns >/dev/null 2>&1; then echo "skip $$ns/$$name (no Secret)"; continue; fi; \
		$(KUBECTL) get secret $$name -n $$ns -o json | jq -c '.data | map_values(@base64d)' | $(VAULT) put $$ns/$$name; \
	done
	@$(VAULT) kagi-token
	@$(VAULT) nagare-token

# Dev values for a fresh cluster: the same throwaway credentials as the compose stack (the local profiles and
# tools expect them). Override any of them from the environment.
PG_OWNER_PASSWORD ?= kumi
KURA_APP_PASSWORD ?= kura_app
HASHIRA_APP_PASSWORD ?= hashira_app
KAGI_APP_PASSWORD ?= kagi_app
KAGI_VAULT_TOKEN ?= kumi-dev-root
NAGARE_APP_PASSWORD ?= nagare_app
NAGARE_VAULT_TOKEN ?= kumi-dev-nagare
DEV_ISSUER_CLIENT_SECRET ?= dev-only
KAGI_TENANCY_CLIENT_SECRET ?= dev-platform-tenancy
KAGI_EDGE_CLIENT_SECRET ?= dev-platform-edge
WORKSPACE ?= $(abspath ../..)
KAGI_BOOTSTRAP ?= $(WORKSPACE)/services/platform-kagi/config/kagi-bootstrap.yaml
PG = postgres://$(1):$(2)@kumi-pg-rw.kumi-infra.svc.cluster.local:5432/$(3)?sslmode=disable
PG_KURA := $(call PG,kura_app,$(KURA_APP_PASSWORD),kumi)
PG_OWNER_KUMI := $(call PG,kumi,$(PG_OWNER_PASSWORD),kumi)

dev-values: edge-cert nagare-values
	@test -f "$(KAGI_BOOTSTRAP)" || { echo "missing $(KAGI_BOOTSTRAP); set WORKSPACE or KAGI_BOOTSTRAP" >&2; exit 1; }
	@jq -n --arg p '$(PG_OWNER_PASSWORD)' '{username: "kumi", password: $$p}' | $(VAULT) put kumi-infra/kumi-pg-dev-kumi
	@jq -n --arg p '$(KURA_APP_PASSWORD)' '{username: "kura_app", password: $$p}' | $(VAULT) put kumi-infra/kumi-pg-dev-kura-app
	@jq -n --arg p '$(HASHIRA_APP_PASSWORD)' '{username: "hashira_app", password: $$p}' | $(VAULT) put kumi-infra/kumi-pg-dev-hashira-app
	@jq -n --arg p '$(KAGI_APP_PASSWORD)' '{username: "kagi_app", password: $$p}' | $(VAULT) put kumi-infra/kumi-pg-dev-kagi-app
	@jq -n --arg d '$(PG_KURA)' --arg c '$(DEV_ISSUER_CLIENT_SECRET)' '{DATABASE_URL: $$d, TENANCY_HASHIRA_CLIENT_SECRET: $$c}' | $(VAULT) put kumi/core-kura-env
	@jq -n --arg d '$(PG_KURA)' --arg c '$(KAGI_TENANCY_CLIENT_SECRET)' '{DATABASE_URL: $$d, TENANCY_HASHIRA_CLIENT_SECRET: $$c}' | $(VAULT) put kumi/core-kura-env-kagi
	@jq -n --arg d '$(PG_OWNER_KUMI)' '{KURA_PARTITIONS_DATABASE_URL: $$d, KURA_PROVISIONER_DATABASE_URL: $$d}' | $(VAULT) put kumi/core-kura-admin
	@jq -n --arg d '$(PG_OWNER_KUMI)' '{DATABASE_URL: $$d}' | $(VAULT) put kumi/core-kura-db-owner
	@jq -n --arg d '$(call PG,hashira_app,$(HASHIRA_APP_PASSWORD),hashira)' '{DATABASE_URL: $$d}' | $(VAULT) put kumi/platform-hashira-env
	@jq -n --arg d '$(call PG,kumi,$(PG_OWNER_PASSWORD),hashira)' '{DATABASE_URL: $$d}' | $(VAULT) put kumi/platform-hashira-db-owner
	@jq -n --arg a '$(KAGI_APP_PASSWORD)' --arg o '$(PG_OWNER_PASSWORD)' --arg t '$(KAGI_VAULT_TOKEN)' \
		'{DATABASE_PASSWORD: $$a, DATABASE_MIGRATION_PASSWORD: $$o, KAGI_VAULT_TOKEN: $$t}' | $(VAULT) put kumi/platform-kagi-env
	@jq -n --rawfile b "$(KAGI_BOOTSTRAP)" '{"kagi-bootstrap.yaml": $$b}' | $(VAULT) put kumi/platform-kagi-bootstrap
	@jq -n --arg c '$(DEV_ISSUER_CLIENT_SECRET)' '{TENANCY_HASHIRA_CLIENT_SECRET: $$c}' | $(VAULT) put kumi/edge-torii-env
	@jq -n --arg c '$(KAGI_EDGE_CLIENT_SECRET)' '{TENANCY_HASHIRA_CLIENT_SECRET: $$c}' | $(VAULT) put kumi/edge-torii-env-kagi
	@jq -n --arg d '$(PG_KURA)' '{DATABASE_URL: $$d}' | $(VAULT) put kura-byoc/kura-byoc-app
	@jq -n --arg d '$(PG_OWNER_KUMI)' '{KURA_PARTITIONS_DATABASE_URL: $$d}' | $(VAULT) put kura-byoc/kura-byoc-admin
	@jq -n --arg d '$(PG_OWNER_KUMI)' '{DATABASE_URL: $$d}' | $(VAULT) put kura-byoc/kura-byoc-migrate
	@jq -n --arg p "$$(openssl rand -hex 16)" '{"admin-user": "admin", "admin-password": $$p}' | $(VAULT) put kumi-observability/grafana-admin
	@$(VAULT) kagi-token

# Nagare alone, for a cluster that already has the rest: its database role, env, migration owner, the webhook
# sink certificate, the Transit key and the token.
nagare-values: nagare-sink-cert
	@jq -n --arg p '$(NAGARE_APP_PASSWORD)' '{username: "nagare_app", password: $$p}' | $(VAULT) put kumi-infra/kumi-pg-dev-nagare-app
	@jq -n --arg d '$(call PG,nagare_app,$(NAGARE_APP_PASSWORD),nagare)' --arg t '$(NAGARE_VAULT_TOKEN)' \
		'{DATABASE_URL: $$d, NAGARE_VAULT_TOKEN: $$t}' | $(VAULT) put kumi/platform-nagare-env
	@jq -n --arg d '$(call PG,kumi,$(PG_OWNER_PASSWORD),nagare)' '{DATABASE_URL: $$d}' | $(VAULT) put kumi/platform-nagare-db-owner
	@$(VAULT) nagare-token

# Self-signed certificate of the dev webhook sink, which Nagare trusts through SSL_CERT_DIR. The key stays in
# .secrets (gitignored), so a rerun keeps the same certificate.
nagare-sink-cert:
	@mkdir -p $(SECRETS)
	@test -f $(SECRETS)/nagare-sink.crt || { openssl ecparam -name prime256v1 -genkey -noout -out $(SECRETS)/nagare-sink.key && \
		openssl req -x509 -new -key $(SECRETS)/nagare-sink.key -days 365 -subj "/CN=nagare-webhook-sink" -out $(SECRETS)/nagare-sink.crt \
		-addext "subjectAltName=DNS:nagare-webhook-sink,DNS:nagare-webhook-sink.kumi.svc,DNS:nagare-webhook-sink.kumi.svc.cluster.local"; }
	@jq -n --rawfile c $(SECRETS)/nagare-sink.crt --rawfile k $(SECRETS)/nagare-sink.key '{"tls.crt": $$c, "tls.key": $$k}' | $(VAULT) put kumi/nagare-webhook-sink-tls

# Self-signed certificate for Envoy, for the node address and localhost, into kv/kumi/edge-envoy-tls. The key
# stays in .secrets (gitignored), so a rerun keeps the same certificate.
edge-cert:
	@mkdir -p $(SECRETS)
	@test -f $(SECRETS)/tls.crt || { openssl ecparam -name prime256v1 -genkey -noout -out $(SECRETS)/tls.key && \
		openssl req -x509 -new -key $(SECRETS)/tls.key -days 365 -subj "/CN=kumi-$(ENVIRONMENT)" -out $(SECRETS)/tls.crt \
		-addext "subjectAltName=DNS:localhost,DNS:edge-envoy,IP:127.0.0.1,IP:$(NODE_IP)$(if $(DEV_DNS),$(comma)DNS:$(DEV_DNS))"; }
	@jq -n --rawfile c $(SECRETS)/tls.crt --rawfile k $(SECRETS)/tls.key '{"tls.crt": $$c, "tls.key": $$k}' | $(VAULT) put kumi/edge-envoy-tls

kagi-token:
	@$(VAULT) kagi-token

nagare-token:
	@$(VAULT) nagare-token

status:
	@$(KUBECTL) get applications,applicationsets -n $(NS)
