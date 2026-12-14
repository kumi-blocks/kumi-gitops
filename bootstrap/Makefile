# One-time steps on a new cluster: Argo CD itself, the cluster Secret, the edge certificate and the root app.
# After `make up`, Argo CD manages itself and everything under apps/ from the develop branch.
KUBECONFIG ?= $(HOME)/.kube/kumi-dev.yaml
export KUBECONFIG

ENVIRONMENT ?= dev
ARGOCD_CHART_VERSION := 10.20.12
NS := argocd
SECRETS := .secrets
NODE_IP = $(firstword $(shell kubectl --kubeconfig $(KUBECONFIG) get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}'))
comma := ,

.PHONY: up argocd cluster edge-cert root gitops-key ghcr-creds status

up: argocd cluster edge-cert root

argocd:
	@helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null
	helm upgrade --install argocd argo/argo-cd --version $(ARGOCD_CHART_VERSION) -n $(NS) --create-namespace \
		-f ../argocd/values.yaml --wait --timeout 10m

# The in-cluster destination, labelled with its environment and annotated with the node address, which
# ApplicationSets read (Redpanda's external listener) so it never has to be written in this repository.
cluster:
	@printf '%s\n' \
		'apiVersion: v1' 'kind: Secret' 'metadata:' '  name: cluster-$(ENVIRONMENT)' '  namespace: $(NS)' \
		'  labels:' '    argocd.argoproj.io/secret-type: cluster' '    kumi.dev/environment: $(ENVIRONMENT)' \
		'  annotations:' '    kumi.dev/node-ip: "$(NODE_IP)"' 'stringData:' '  name: in-cluster' \
		'  server: https://kubernetes.default.svc' | kubectl apply -f -

# Self-signed certificate for Envoy, for the node address and localhost. The key stays in .secrets (gitignored).
edge-cert:
	@mkdir -p $(SECRETS)
	@test -f $(SECRETS)/tls.crt || { openssl ecparam -name prime256v1 -genkey -noout -out $(SECRETS)/tls.key && \
		openssl req -x509 -new -key $(SECRETS)/tls.key -days 365 -subj "/CN=kumi-$(ENVIRONMENT)" -out $(SECRETS)/tls.crt \
		-addext "subjectAltName=DNS:localhost,DNS:edge-envoy,IP:127.0.0.1,IP:$(NODE_IP)$(if $(DEV_DNS),$(comma)DNS:$(DEV_DNS))"; }
	@kubectl create namespace kumi --dry-run=client -o yaml | kubectl apply -f - >/dev/null
	@kubectl create secret tls edge-envoy-tls -n kumi --cert=$(SECRETS)/tls.crt --key=$(SECRETS)/tls.key \
		--dry-run=client -o yaml | kubectl apply -f - >/dev/null

root:
	kubectl apply -f ../apps/platform/root.yaml

# Read-only deploy key of kumi-gitops. KEY is the private key file; it is read by kubectl, never printed.
gitops-key:
	@test -f "$(KEY)" || { echo "usage: make gitops-key KEY=<private key file>" >&2; exit 1; }
	kubectl create secret generic repo-kumi-gitops -n $(NS) --dry-run=client -o yaml \
		--from-literal=type=git --from-literal=url=git@github.com:kumi-labs/kumi-gitops.git \
		--from-file=sshPrivateKey=$(KEY) | kubectl apply -f -
	kubectl label secret repo-kumi-gitops -n $(NS) argocd.argoproj.io/secret-type=repository --overwrite

# The charts on GHCR (OCI). The token (classic, read:packages only) is read from stdin without echo.
ghcr-creds:
	@test -n "$(GHCR_USER)" || { echo "usage: make ghcr-creds GHCR_USER=<github login>" >&2; exit 1; }
	@printf 'read:packages token: ' >&2; stty -echo; read -r token; stty echo; echo >&2; \
	printf '%s' "$$token" | kubectl create secret generic repo-ghcr-charts -n $(NS) --dry-run=client -o yaml \
		--from-literal=type=helm --from-literal=name=kumi-charts --from-literal=url=ghcr.io/kumi-labs/charts \
		--from-literal=enableOCI=true --from-literal=username=$(GHCR_USER) --from-file=password=/dev/stdin \
		| kubectl apply -f - >/dev/null && echo "secret repo-ghcr-charts applied" >&2
	kubectl label secret repo-ghcr-charts -n $(NS) argocd.argoproj.io/secret-type=repository --overwrite

status:
	@kubectl get applications,applicationsets -n $(NS)
