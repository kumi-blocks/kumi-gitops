# kumi-gitops

O estado desejado de cada ambiente da Kumi. O Argo CD do cluster lê este repositório (branch `develop`) e aplica o que estiver aqui. Ninguém roda `helm upgrade` no cluster à mão: a mudança entra por commit.

- **Charts** vêm do `kumi-helm`, publicados em `oci://ghcr.io/kumi-labs/charts`. Aqui ficam só a versão do chart e os values do ambiente.
- **Imagens** são publicadas pelo CD de cada serviço em `ghcr.io/kumi-labs/<imagem>:<sha do commit>`. O CD grava a tag nova em `environments/<ambiente>/<bloco>/image.yaml` com um commit neste repositório.
- **Rollback** é `git revert` do commit da tag. O Argo CD volta à versão anterior sozinho.

## Estrutura

```
argocd/values.yaml              Argo CD (chart argo/argo-cd), dimensionado para um nó pequeno
apps/
  platform/root.yaml            app-of-apps: lê apps/ e cria os Applications abaixo
  platform/project.yaml         AppProject kumi (repositórios e destinos permitidos)
  platform/argocd.yaml          o próprio Argo CD, gerenciado por ele mesmo
  dev/<release>.yaml            um Application por bloco e por release de infra no ambiente dev
  dev/core-kura-byoc.yaml       o Kura sozinho no namespace kura-byoc, como uma instalação de cliente (tag fixa, fora do CD)
charts/dev-issuer               chart do emissor de tokens de dev (não é publicado)
environments/dev/
  common.yaml                   values de todos os blocos (KUMI_ENV, OTel)
  <bloco>/values.yaml           values do bloco no ambiente
  <bloco>/image.yaml            só a tag da imagem; escrito pelo CD
  infra/<release>.yaml          values das releases de infra (CloudNativePG, Postgres, Redpanda, Valkey, Vault, observabilidade)
  auth-kagi/<bloco>.yaml        overlay para os blocos validarem tokens do Kagi em vez do dev-issuer
bootstrap/Makefile              passos únicos num cluster novo
```

O `root` só inclui os diretórios listados em `spec.source.directory.include` (`apps/platform/root.yaml`). Para ligar ou desligar um grupo de apps, mude essa lista.

### Ordem de sync

Os Applications têm `argocd.argoproj.io/sync-wave`, e o `argocd-cm` tem a checagem de saúde de `Application`, então o `root` espera cada onda ficar saudável antes da próxima:

| Onda | Releases |
|---|---|
| -20, -10 | AppProject, Argo CD |
| 0 | CloudNativePG (operador e CRDs) |
| 10 | kumi-postgres, Redpanda, Valkey, Vault, Prometheus, Tempo, Loki, OTel Collector, Grafana |
| 20 | dev-issuer |
| 30 | platform-hashira, platform-kagi |
| 40 | core-kura |
| 50 | edge-torii (com o Envoy) |

### Migrações antes do rollout

Os charts dos blocos declaram as migrações (`<bloco> migrate up`, ADR-0008) e a criação de tópicos como hooks `pre-install,pre-upgrade` do Helm. O Argo CD converte esses hooks em `PreSync`: o Job de migração roda e precisa terminar com sucesso antes de qualquer Deployment novo ser aplicado. Se a migração falhar, o sync para e a versão anterior continua rodando. O hook roda em todo sync, o que é seguro porque o `migrate up` é idempotente e usa advisory lock.

O Kagi ainda migra ao subir (`MIGRATE_ON_START`); o chart dele está com `migrations.enabled: false` até existir um comando de migração separado.

### Redpanda e o endereço do nó

O listener externo do Kafka anuncia o endereço do nó. Esse endereço não é escrito neste repositório: o `bootstrap/Makefile` grava o Secret do cluster com a anotação `kumi.dev/node-ip`, e o `ApplicationSet` `dev-redpanda` lê essa anotação.

## CD dos serviços

Cada serviço chama o workflow reutilizável `kumi-tools/.github/workflows/cd.yml` depois do `ci-ok`, em PR para a `develop` e em push na `develop`:

1. Build com o Dockerfile do repositório (segredo de build `github_token` com o token do App `kumi-labs-ci`, só leitura) e push para `ghcr.io/kumi-labs/<imagem>:<sha>` com o `GITHUB_TOKEN`.
2. Commit da tag em `environments/dev/<bloco>/image.yaml` neste repositório, pelo GitHub App `kumi-labs-gitops` (Contents de escrita, instalado só aqui). Os runs do mesmo serviço não correm em paralelo, e um push recusado por não ser fast-forward é refeito sobre a `develop` nova.
3. Espera, no runner self-hosted do ambiente de dev, o Application ficar `Synced` e `Healthy` na revisão do commit.

Em PR, a tag é o sha do último commit do PR. O ambiente de dev fica com a versão do último PR ou merge que passou.

## Acessos

O Argo CD só lê:

- **kumi-gitops**: deploy key somente leitura (`make -C bootstrap gitops-key KEY=<arquivo da chave privada>`).
- **Charts no GHCR**: token clássico só com `read:packages` (`make -C bootstrap ghcr-creds GHCR_USER=<login>`, pede o token sem eco).
- **Imagens**: o k3s puxa do GHCR com a autenticação do nó (`/etc/rancher/k3s/registries.yaml`, token só leitura), então nenhum chart precisa de pull secret.

Nenhum token fica neste repositório.

### Segredos de dev

Os values só citam Secrets pelo nome (`existingSecret`). Por enquanto quem cria esses Secrets é o `make dev-secrets` do `kumi-helm` (lista no README dele), com os valores descartáveis de dev; o Argo CD não gerencia esses Secrets. O Grafana lê o login de `grafana-admin`, porque o chart geraria uma senha aleatória nova a cada sync.

## Ambiente de dev

UI do Argo CD: `http://$KUMI_DEV_HOST:8180` (usuário `admin`). A senha inicial:

```bash
kubectl --kubeconfig ~/.kube/kumi-dev.yaml -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

As portas dos outros serviços estão no README do `kumi-helm`.

### Cluster novo

```bash
make -C bootstrap up
```

Instala o Argo CD com `argocd/values.yaml`, cria o Secret do cluster, o certificado do Envoy e o `root`. Depois disso, configure os dois acessos acima. A versão do chart do Argo CD fica em `bootstrap/Makefile` e em `apps/platform/argocd.yaml`: mude as duas juntas.

### Releases que já existiam

Quando um Application assume uma release instalada antes com `helm upgrade --install`, o Argo CD aplica os mesmos recursos por cima e passa a rastreá-los. Crie o Application sem `automated`, confira `argocd app diff` e só então sincronize.

O Helm 4 também aplica com server-side apply (field manager `helm`). Enquanto essa entrada existir em `metadata.managedFields`, um campo que sair do git continua no objeto, porque o `helm` ainda é dono dele, e o app aparece `Synced`. Depois de assumir uma release, remova a entrada `helm` de cada recurso do app (`kubectl patch --type=json` em `/metadata/managedFields/<i>`) e sincronize de novo. O mesmo vale para campos mudados à mão com `kubectl patch` (manager `kubectl-patch`).

Os Secrets `sh.helm.release.v1.<release>.*` antigos ficam órfãos e podem ser apagados para o `helm list` não mostrar uma versão parada.

## Tarefas comuns

- **Mudar um value:** edite `environments/dev/<bloco>/values.yaml` e faça merge na `develop`.
- **Subir a versão de um chart:** mude `targetRevision` em `apps/dev/<bloco>.yaml`.
- **Voltar uma versão:** `git revert <commit da tag>` e push na `develop`.
- **Usar o Kagi como emissor:** adicione `$values/environments/dev/auth-kagi/<bloco>.yaml` ao fim de `valueFiles` do bloco.
- **Novo bloco:** crie `apps/dev/<bloco>.yaml`, `environments/dev/<bloco>/values.yaml` e `image.yaml`, e o caller de CD no repositório do bloco.
- **Novo ambiente:** registre o cluster com o label `kumi.dev/environment=<ambiente>`, crie `apps/<ambiente>/` e `environments/<ambiente>/` e inclua o diretório no `root`.
