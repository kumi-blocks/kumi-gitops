# kumi-gitops

O estado desejado de cada ambiente da Kumi. Um script instala o Argo CD e o app of apps; daí em diante o Argo CD aplica o que está aqui e nos charts do `kumi-helm`, e a mudança entra por commit.

## Estrutura

```
bootstrap/up.sh, down.sh     sobe e derruba um ambiente no cluster do kubeconfig atual
bootstrap/argocd-values.yaml o Argo CD (chart argo-cd, OCI), sem Dex, notificações nem ApplicationSet
platform/                    o app of apps: um Application por app, em ondas de sync
environments/<env>/          platform.yaml (repositórios, revisão, overlays) e um <app>.yaml por app
  global.yaml                aplicado antes do arquivo de cada chart da Kumi (domínio, registry, OTel, Postgres)
local/                       o ambiente local em k3d, sem GitHub nem registry
```

Os values de um app são `environments/<env>/global.yaml` e `environments/<env>/<app>.yaml` de cada ambiente listado em `environments` do `platform.yaml`, nessa ordem. O `local` lista `[dev, local]`: é o dev com poucas diferenças.

## Ondas

| Onda | Apps |
|---|---|
| -10 | CloudNativePG, Envoy Gateway, cert-manager (fora do local) |
| -5 | `kumi-secrets`: gera os Secrets do ambiente (ADR 35) |
| 0 | `kumi-postgres`, Redpanda, `kumi-objectstore`, `kumi-gateway`, `kumi-lgtm`, OTel Collector |
| 5 | `kumi-provision`: roles, bancos, schemas e tópicos (ADR 36) |
| 10 a 40 | Kagi; Kanri; Kura, Nagare e Kiroku; Mado |

O `argocd-cm` tem a checagem de saúde de `Application`, então cada onda espera a anterior ficar saudável e terminar o sync, hooks `PostSync` incluídos.

## Subir um ambiente do zero

1. Um cluster Kubernetes e um kubeconfig apontando para ele. Na nuvem do cliente, essa é a credencial inicial, e o único passo manual.
2. `bootstrap/up.sh dev`. O script instala o Argo CD, aplica o app of apps e espera todo app ficar `Synced` e `Healthy`.

Derrubar: `bootstrap/down.sh`. Apaga os apps, os namespaces (e com eles os Secrets gerados e os volumes) e o Argo CD. Subir de novo gera segredos novos e um banco vazio.

O dev precisa ainda:
- **das imagens** `ghcr.io/kumi-blocks/<serviço>:<tag>`, publicadas pelo CI de cada serviço. A tag de cada serviço fica em `environments/dev/<chart>.yaml` (`image.tag`) e muda por PR;
- **da licença do dev** em `environments/dev/kumi-secrets.yaml` (`static.kumi-license`), emitida uma vez pelo dono da chave (ADR 22). Sem ela, o Kura e o Nagare não sobem;
- **do domínio** em `environments/dev/global.yaml` (`global.domain`) e do DNS de `auth`, `console` e `api` nele, apontando para o Service `kumi-gateway` do namespace `envoy-gateway-system`. O certificado vem do Let's Encrypt pelo cert-manager, por HTTP-01 no próprio gateway, e só sai com o DNS no lugar;
- **do CIDR da rede de pods** em `global.trustedProxies`, se o cluster não usar o padrão do k3s.

## Ambiente local

```sh
KUMI_SOURCES=<pasta com kagi, kanri, kura, nagare, kiroku, mado e libs> KUMI_TOOLS=<pasta tools> local/up.sh
local/down.sh
```

O `up.sh` constrói as seis imagens (`kumi.local/<serviço>:dev`, com a tag `kumi_dev`) e uma licença descartável com a chave dela, cria o cluster k3d `kumi`, importa as imagens, copia este repositório e o `kumi-helm` (com as mudanças não commitadas) para espelhos git que o Argo CD lê, e roda `bootstrap/up.sh local`. Rodar de novo atualiza as imagens e os espelhos. Precisa de Docker, k3d, kubectl, helm, jq e yq.

- Console: <http://console.kumi.localhost:8080>, usuário `root`, senha no Secret `kagi-bootstrap-admin` do namespace `kumi`.
- Grafana: `kubectl -n kumi-observability port-forward svc/kumi-lgtm 3000`.

O `down.sh` apaga o cluster com os volumes. As imagens e a licença local ficam para o próximo `up.sh`.
