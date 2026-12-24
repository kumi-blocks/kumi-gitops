# Kumi GitOps

O estado desejado de cada ambiente da Kumi. Serve a todos os módulos da Kumi (Kagi, Kanri, Kura, Mamori, Nagare, Kiroku e Mado) e à infra de que eles dependem. Um script instala o Argo CD e o app of apps. Daí em diante o Argo CD aplica o que está aqui e nos charts do `kumi-helm`, e a mudança entra por commit.

## Objetivo

- Subir um ambiente inteiro a partir de um cluster vazio e um kubeconfig, sem passo manual além desse.
- Derrubar e subir de novo o ambiente só a partir dos repositórios, como no BYOC.
- Guardar os values de cada ambiente: domínio, tags das imagens, tamanhos e a licença do dev. Os charts ficam no `kumi-helm`.

Este repositório é público. Nenhum segredo entra aqui: o `kumi-secrets` os gera no cluster (ADR 35). A licença do dev entra porque a licença é pública (ADR 22).

## Estrutura

```
bootstrap/up.sh, down.sh     sobe e derruba um ambiente no cluster do kubeconfig atual
restore/events.sh            acerta os eventos com um banco restaurado (docs/restauracao.md)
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
| -10 | CloudNativePG, Envoy Gateway, cert-manager |
| -9 | `cnpg-barman-cloud`: o plugin de backup do CloudNativePG (ADR 45), que precisa do cert-manager |
| -6 | `kumi-network`: nega todo o tráfego e abre só a lista (ADR 46) |
| -5 | `kumi-secrets`: gera os Secrets do ambiente (ADR 35). `kumi-ca`: a CA interna e o que os pods confiam (ADR 47) |
| -1 | `kumi-objectstore`: antes do Postgres, porque a primeira cópia falha sem o bucket e não é repetida |
| 0 | `kumi-postgres`, Redpanda, `kumi-gateway`, `kumi-lgtm`, `kumi-mailpit` (só no dev e no local), OTel Collector |
| 5 | `kumi-provision`: roles, bancos, schemas e tópicos (ADR 36) |
| 10 a 40 | Kagi; Kanri; Kura, Mamori, Nagare e Kiroku; Mado |

O `kumi-secrets` gera também o `kanri-keys`, a chave com que o Kanri entra no Kagi como `<global.platformTenantId>.kanri`, o único app que aplica o estado de um tenant. O Kagi lê a parte pública no endereço do Kanri em `KAGI_SERVICES`, dentro do cluster, e nenhum dos dois espera pelo outro para subir.

O `argocd-cm` tem a checagem de saúde de `Application`, então cada onda espera a anterior ficar saudável e terminar o sync, hooks `PostSync` incluídos.

## Rodar: subir um ambiente do zero

1. Um cluster Kubernetes e um kubeconfig apontando para ele. Na nuvem do cliente, essa é a credencial inicial, e o único passo manual.
2. `bootstrap/up.sh dev`. O script instala o Argo CD, aplica o app of apps e espera todo app ficar `Synced` e `Healthy`.

Derrubar: `bootstrap/down.sh`. Apaga os apps, os namespaces (e com eles os Secrets gerados e os volumes) e o Argo CD. Subir de novo gera segredos novos e um banco vazio.

O dev precisa ainda:
- **das imagens** `ghcr.io/kumi-blocks/<serviço>:<tag>`, publicadas pelo CI de cada serviço. A tag de cada serviço vai em `image.tag` de `environments/dev/<chart>.yaml` e muda por PR. Sem ela, vale o `appVersion` do chart;
- **da licença do dev** em `environments/dev/kumi-secrets.yaml` (`static.kumi-license`), emitida pelo dono da chave (ADR 22) com os produtos `kura` e `mamori` e sem `-tenants-file`, porque o dev lê o registro do Kanri (ADR 39). Sem ela, o Kura, o Mamori e o Nagare não sobem. Uma licença sem `mamori` deixa só o Mamori fora do ar, e o Mado, que está na onda seguinte, espera por ele;
- **do domínio** em `environments/dev/global.yaml` (`global.domain`) e do DNS de `auth`, `console` e `api` nele, apontando para o Service `kumi-gateway` do namespace `envoy-gateway-system`. O certificado vem do Let's Encrypt pelo cert-manager, por HTTP-01 no próprio gateway, e só sai com o DNS no lugar;
- **do CIDR da rede de pods** em `global.trustedProxies`, se o cluster não usar o padrão do k3s.

## Rodar: ambiente local

```sh
KUMI_SOURCES=<pasta com kagi, kanri, kura, mamori, nagare, kiroku, mado e libs> KUMI_TOOLS=<pasta tools> local/up.sh
local/down.sh
```

O `up.sh` constrói as sete imagens (`kumi.local/<serviço>:dev`; kanri, kura, mamori, nagare e kiroku saem com a build tag Go `kumi_dev`) e uma licença descartável com a chave dela, cria o cluster k3d `kumi`, importa as imagens, copia este repositório e o `kumi-helm` (com as mudanças não commitadas) para espelhos git que o Argo CD lê, e roda `bootstrap/up.sh local`. Rodar de novo atualiza as imagens e os espelhos. Precisa de Docker, k3d, kubectl, helm, jq e yq.

- Console: <http://console.kumi.localhost:8080>, usuário `root`, senha no Secret `kagi-bootstrap-admin` do namespace `kumi`.
- Grafana: `kubectl -n kumi-observability port-forward svc/kumi-lgtm 3000`.
- Emails: `kubectl -n kumi port-forward svc/kumi-mailpit 8025`, em <http://localhost:8025>. O link do convite do primeiro admin de um cliente e o de recuperação de senha chegam ali.

O `down.sh` apaga o cluster com os volumes. As imagens e a licença local ficam para o próximo `up.sh`.

## Backup e restauração

O Postgres do dev e do local arquiva o WAL a cada minuto e faz uma cópia base por dia no bucket `kumi-pg-backup`, em que ninguém apaga uma cópia por 30 dias (ADR 45). Como restaurar, testar a restauração e o que um cliente com banco gerenciado precisa ter: [docs/restauracao.md](docs/restauracao.md).

## Ambiente sem uma extensão

O Nagare e o Kiroku são extensões (ADR 41): um ambiente BYOC as desliga em `apps.<app>.enabled: false` do seu `platform.yaml`. Sem o Kiroku, o `global.yaml` dele precisa de `AUDIT_ACCESS_READS: "off"`, com aspas. O resto está no [README do `kumi-helm`](https://github.com/kumi-blocks/kumi-helm#byoc-licença-e-extensões).

## Testar

Não há CI neste repositório. Antes de commitar, renderize o app of apps de cada ambiente que você mudou:

```sh
helm template platform platform -f environments/dev/platform.yaml
helm template platform platform -f environments/local/platform.yaml
```

Para testar a mudança num cluster, rode `local/up.sh`. Ele lê o working tree, inclusive o que não foi commitado.

`KUBECONFIG=local/.state/kubeconfig local/network-test.sh` prova que a política de rede vale: os fluxos da lista abrem, e um pod estranho não alcança banco, Kafka, arquivos nem serviço nenhum. Rode depois de mudar o `kumi-network`.

`KUBECONFIG=local/.state/kubeconfig local/tls-test.sh` prova o TLS do Postgres e da borda (ADR 47): o banco recusa quem vem sem TLS, um cliente com outra CA não conecta, e a porta 80 só redireciona e ainda emite o certificado. O local fala HTTP com o navegador, então o teste sobe uma borda à parte, com o Pebble no lugar do Let's Encrypt.

## Configuração

| Arquivo | O que define |
|---|---|
| `platform/values.yaml` | os repositórios, a revisão (`revision`, `helmRevision`), a lista `environments` e cada app com onda, namespace e chart |
| `environments/<env>/platform.yaml` | o que o ambiente muda nesses padrões |
| `environments/<env>/global.yaml` | domínio, registry, OTel e Postgres comuns aos charts da Kumi |
| `environments/<env>/<app>.yaml` | os values de um app |

`bootstrap/up.sh` aceita `ARGOCD_VALUES` (values extras do Argo CD) e `TIMEOUT` (segundos de espera, padrão 1800). `local/up.sh` aceita `KUMI_SOURCES`, `KUMI_TOOLS`, `KUMI_HELM` (padrão `../kumi-helm`) e `KUMI_CLUSTER` (padrão `kumi`).

## ADRs

- [22: Chave de assinatura da licença e pacote do BYOC](https://github.com/kumi-blocks/architecture/blob/develop/adr/22-chave-da-licenca-e-pacote-do-byoc.md)
- [35: Segredos do ambiente](https://github.com/kumi-blocks/architecture/blob/develop/adr/35-segredos-do-ambiente.md)
- [36: Postgres do ambiente](https://github.com/kumi-blocks/architecture/blob/develop/adr/36-postgres-do-ambiente.md)
- [37: Observabilidade do ambiente](https://github.com/kumi-blocks/architecture/blob/develop/adr/37-observabilidade-do-ambiente.md)
- [45: Backup e restauração do Postgres](https://github.com/kumi-blocks/architecture/blob/develop/adr/45-backup-e-restauracao-do-postgres.md)
- [46: Política de rede](https://github.com/kumi-blocks/architecture/blob/develop/adr/46-politica-de-rede.md)
- [47: Cifra em trânsito e no disco](https://github.com/kumi-blocks/architecture/blob/develop/adr/47-cifra-em-transito-e-disco.md)
