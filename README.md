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
  platform/external-secrets.yaml  External Secrets Operator
  dev/<release>.yaml            um Application por bloco e por release de infra no ambiente dev
  dev/core-kura-byoc.yaml       o Kura sozinho no namespace kura-byoc, como uma instalação de cliente (tag fixa, fora do CD)
environments/dev/
  common.yaml                   values de todos os blocos (KUMI_ENV, OTel)
  <bloco>/values.yaml           values do bloco no ambiente
  <bloco>/image.yaml            só a tag da imagem; escrito pelo CD
  infra/<release>.yaml          values das releases de infra (CloudNativePG, Postgres, Redpanda, Valkey, Vault, observabilidade)
  auth-kagi/<bloco>.yaml        overlay que faz o bloco validar tokens do Kagi, o emissor do dev
  secrets/store.yaml            ClusterSecretStore kumi: de onde vêm os segredos do ambiente (Vault no dev)
  secrets/<namespace>/*.yaml    um ExternalSecret por Secret que os values nomeiam
  vault-config/                 ConfigMap e Job que configuram o Vault, e o unsealer só de dev
  guardrails/                   LimitRange e ResourceQuota do namespace kumi e PriorityClasses do nó (ADR-0022)
external-secrets/values.yaml    External Secrets Operator (chart external-secrets)
bootstrap/                      passos únicos num cluster novo (Makefile e vault.sh)
```

O `root` só inclui os diretórios listados em `spec.source.directory.include` (`apps/platform/root.yaml`). Para ligar ou desligar um grupo de apps, mude essa lista.

### Ordem de sync

Os Applications têm `argocd.argoproj.io/sync-wave`, e o `argocd-cm` tem a checagem de saúde de `Application`, então o `root` espera cada onda ficar saudável antes da próxima:

| Onda | Releases |
|---|---|
| -20, -15, -10, -5 | AppProject, limites do namespace `kumi`, Argo CD, External Secrets Operator |
| 0 | CloudNativePG (operador e CRDs) |
| 10 | kumi-postgres, Redpanda, Valkey, Vault, Prometheus, Tempo, Loki, OTel Collector, Grafana |
| 12 | configuração do Vault e unsealer |
| 15 | ExternalSecrets |
| 30 | platform-hashira, platform-kagi, platform-nagare (com o receptor de teste) |
| 40 | core-kura |
| 50 | edge-torii (com o Envoy) |

### Limites do namespace `kumi`

O nó de dev é um só e é compartilhado por todos. No namespace `kumi`:

- um container sem `resources` recebe 64Mi de request e 256Mi de limite;
- nenhum container pode ter limite acima de 1Gi;
- os requests do namespace somam no máximo 3Gi, e os limites no máximo 8Gi.

Um bloco novo (Nagare, workers do M3) que não couber nisso falha no sync com `exceeded quota`. Nesse caso, ajuste os requests dele ou a cota em `environments/dev/guardrails/kumi-limits.yaml`, num PR.

Sob pressão de memória, o kubelet despeja primeiro as prioridades mais baixas. Argo CD, External Secrets, Vault, o operador do CloudNativePG e o Redpanda usam a `PriorityClass` `kumi-platform`; cópias e ferramentas (instalações BYOC, consoles) devem usar `kumi-disposable`, que nunca preempta ninguém. Os blocos ficam sem classe (prioridade 0). As duas classes estão em `environments/dev/guardrails/priority-classes.yaml`.

No dev, cada bloco roda com o mínimo de processos: o Kagi num processo só (`RUN_MODE=all`), o Kura numa API com as duas superfícies e num worker com todos os loops, o Hashira num worker só e o Nagare num pod só (`RUN_MODE=all` com ingest, dispatch e cleanup). Produção mantém os componentes separados do chart. O Envoy continua chamando `core-kura-query-api`, que no dev aponta para os pods do `ledger-api` (`environments/dev/core-kura/manifests`).

### Migrações antes do rollout

Os charts dos blocos declaram as migrações (`<bloco> migrate up`, ADR-0008) e a criação de tópicos como hooks `pre-install,pre-upgrade` do Helm. O Argo CD converte esses hooks em `PreSync`: o Job de migração roda e precisa terminar com sucesso antes de qualquer Deployment novo ser aplicado. Se a migração falhar, o sync para e a versão anterior continua rodando. O hook roda em todo sync, o que é seguro porque o `migrate up` é idempotente e usa advisory lock.

O Kagi ainda migra ao subir (`MIGRATE_ON_START`); o chart dele está com `migrations.enabled: false` até existir um comando de migração separado.

### Redpanda e o endereço do nó

O listener externo do Kafka anuncia o endereço do nó. Esse endereço não é escrito neste repositório: o `bootstrap/Makefile` grava o Secret do cluster com a anotação `kumi.dev/node-ip`, e o `ApplicationSet` `dev-redpanda` lê essa anotação.

## CD dos serviços

Cada serviço chama o workflow reutilizável `kumi-tools/.github/workflows/cd.yml` depois do `ci-ok`. Em PR, só constrói as imagens (sem publicar), para pegar erro de build; em push na `develop`, depois do merge:

1. Build com o Dockerfile do repositório (segredo de build `github_token` com o token do App `kumi-labs-ci`, só leitura) e push para `ghcr.io/kumi-labs/<imagem>:<sha>` com o `GITHUB_TOKEN`.
2. Commit da tag em `environments/dev/<bloco>/image.yaml` neste repositório, pelo GitHub App `kumi-labs-gitops` (Contents de escrita, instalado só aqui). Os runs do mesmo serviço não correm em paralelo, e um push recusado por não ser fast-forward é refeito sobre a `develop` nova.
3. Espera, no runner self-hosted do ambiente de dev, o Application ficar `Synced` e `Healthy` na revisão do commit ou com todas as imagens novas rodando (outro commit pode ter entrado depois).

O ambiente de dev roda só código com merge feito na `develop`: um PR não sobe para o dev. A verificação antes do merge é local ou no CI.

Os charts saem do CI do `kumi-helm`: em push na `develop`, o job `publish` publica em `oci://ghcr.io/kumi-labs/charts` toda versão de chart que ainda não está lá. Para usar uma versão nova, suba o `targetRevision` do app em `apps/<ambiente>/` por PR.

A primeira versão de uma imagem ou chart novo sai sempre pelo workflow do repositório (com o `GITHUB_TOKEN`), nunca à mão: assim o pacote no GHCR nasce ligado ao repositório e o workflow já tem escrita nele. Um pacote criado à mão não fica ligado a nenhum repositório, e cada repositório que publica nele precisa de "Manage Actions access" com papel Write.

## Acessos

O Argo CD só lê:

- **kumi-gitops**: deploy key somente leitura (`make -C bootstrap gitops-key KEY=<arquivo da chave privada>`).
- **Charts no GHCR**: token clássico só com `read:packages` (`make -C bootstrap ghcr-creds GHCR_USER=<login>`, pede o token sem eco).
- **Imagens**: o k3s puxa do GHCR com a autenticação do nó (`/etc/rancher/k3s/registries.yaml`, token só leitura), então nenhum chart precisa de pull secret.

Nenhum token fica neste repositório.

## Segredos

Os values só citam Secrets pelo nome (`existingSecret`); nenhum valor secreto fica neste repositório. Cada Secret vem de um `ExternalSecret` em `environments/<ambiente>/secrets/<namespace>/<secret>.yaml`, que o External Secrets Operator preenche a partir do `ClusterSecretStore` `kumi` do ambiente, na chave `<namespace>/<secret>`.

- **No dev, o store é o Vault do cluster** (`kumi-infra`, KV v2 no mount `kv`). O ESO entra com Kubernetes auth usando a ServiceAccount `vault-secrets-reader` do próprio namespace, e a política `secrets-reader` só deixa cada namespace ler `kv/<namespace>/*`.
- **Em outro ambiente**, trocar o Vault pelo gerenciador de segredos da nuvem (AWS Secrets Manager, GCP Secret Manager, Azure Key Vault) é mudar só o `store.yaml` e gravar os mesmos `<namespace>/<secret>` lá. Charts, values e serviços não mudam. A escolha do store do BYOC é do KUM-75.
- **O Vault do dev é persistente** (raft num volume local-path de 1 GiB), então os segredos e as chaves Transit do Kagi sobrevivem a restart. O Job `vault-config` (a cada sync de `dev-vault-config`) liga os mounts `kv` e `transit`, o Kubernetes auth e as políticas `secrets-reader` e `kagi-transit`, sem apagar nada. O script e as políticas ficam no ConfigMap `vault-configure` (`environments/dev/vault-config/config.yaml`), não no Job: o Job é hook PostSync, e o Argo não compara hooks com o git, então mudar só o Job não deixa o app OutOfSync e nada roda. Mudando o ConfigMap, o app fica OutOfSync, o sync automático aplica e o Job roda de novo. Política nova ou alterada vai nesse arquivo.
- **Unseal só de dev**: o `vault-unsealer` lê a chave Shamir do Secret `vault-unseal` e destrava o `vault-0` depois de cada restart, em até 10s. A chave e o token root (Secret `vault-root`) são criados pelo `make -C bootstrap vault-init` e ficam também em `bootstrap/.secrets/vault-init.json` (ignorado pelo git). Num ambiente real o Vault usa auto-unseal com o KMS da nuvem e não há chave no cluster.
- **Kagi** autentica no Vault com o token `KAGI_VAULT_TOKEN` de `kv/kumi/platform-kagi-env` (o mesmo valor que o perfil `local` usa), criado pelo `make -C bootstrap kagi-token` com a política `kagi-transit` (só `transit/*/kagi*`: gerenciar chaves, assinar e verificar tokens, e cifrar/decifrar os segredos TOTP nas chaves `kagi-<tenant>-mfa`).
- **Nagare** autentica no Vault com o token `NAGARE_VAULT_TOKEN` de `kv/kumi/platform-nagare-env`, criado pelo `make -C bootstrap nagare-token` com a política `nagare-transit` (só cifrar e decifrar em `transit/*/nagare-*`). O mesmo alvo cria a chave `nagare-webhook-secrets` com `derived=true`, que o Nagare não cria sozinho. `make -C bootstrap nagare-values` grava só os valores do Nagare num cluster que já tem o resto.
- **Atualização do Vault**: o chart usa `OnDelete`. Depois de mudar `environments/dev/infra/vault.yaml`, apague o `vault-0`; o unsealer destrava o pod novo.

Para mudar um segredo de dev, grave no Vault; o ESO atualiza o Secret em até 1h, ou na hora se você anotar o ExternalSecret com `force-sync=<qualquer valor>`:

```bash
jq -n '{DATABASE_URL: "postgres://..."}' | KUBECONFIG=~/.kube/kumi-dev.yaml bootstrap/vault.sh put kumi/core-kura-env
```

## Ambiente de dev

Um k3s de um nó (Traefik desligado; servicelb e local-path ligados). O kubeconfig fica em `~/.kube/kumi-dev.yaml`; passe sempre esse arquivo (`--kubeconfig` ou `KUBECONFIG=`) e nunca dependa do contexto padrão. O endereço do nó é `$KUMI_DEV_HOST`.

UI do Argo CD: `http://$KUMI_DEV_HOST:8180` (usuário `admin`). A senha inicial:

```bash
kubectl --kubeconfig ~/.kube/kumi-dev.yaml -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

### Namespaces e releases

| Namespace | Releases |
|---|---|
| `argocd` | Argo CD |
| `external-secrets` | External Secrets Operator |
| `cnpg-system` | CloudNativePG |
| `kumi-infra` | kumi-postgres, redpanda (com o Console), valkey, vault |
| `kumi-observability` | prometheus, tempo, loki, otel-collector, grafana |
| `kumi` | platform-hashira, platform-kagi, platform-nagare, core-kura, edge-torii |
| `kura-byoc` | core-kura sozinho, como um cliente BYOC |

Todos os blocos ficam no namespace `kumi`: a configuração do Envoy (na imagem `edge-envoy`) usa nomes curtos de Service, como `core-kura-ledger-api:8080`.

### Saída do Nagare no dev

O dev não tem saída para a internet a partir do Nagare (`egress.internet.enabled: false`). Ele só fala com as próprias dependências (Postgres, Redpanda, Vault, Kagi e o coletor OTel) e com o `nagare-webhook-sink` (`environments/dev/platform-nagare/manifests`), um nginx que responde 204 em `https://nagare-webhook-sink/ok` e registra o `webhook-id` de cada entrega. `https://nagare-webhook-sink/flaky` responde 503 nos minutos 0 a 4 de cada dezena e 204 no resto, para ver a retentativa e o circuito voltarem. O Service tem o ClusterIP fixo `10.43.45.45`, o único endereço privado liberado no Nagare (`NAGARE_EGRESS_ALLOW_CIDRS`), e o certificado autoassinado dele (`make -C bootstrap nagare-sink-cert`, em `kv/kumi/nagare-webhook-sink-tls`) entra nas raízes do Nagare por `SSL_CERT_DIR`. Para conferir as entregas: `kubectl --kubeconfig ~/.kube/kumi-dev.yaml logs -n kumi deploy/nagare-webhook-sink`.

### Portas na rede local

Todas no IP do nó, por Services `LoadBalancer` do servicelb.

| Porta | Serviço | Observação |
|---|---|---|
| 8180 | Argo CD (UI e API) | HTTP |
| 8443 | Envoy (`edge-envoy`) | HTTPS, única entrada dos blocos |
| 8100 / 8101 | Hashira API / admin | |
| 8110 / 8111 | Kagi API / admin | OAuth 2.1 e OIDC, emissor dos tokens do dev |
| 8140 | Nagare API | direto, até o Torii rotear `/webhooks` |
| 5432 | Postgres (primário) | usuário `kumi`, bancos `kumi`, `hashira`, `kagi`, `nagare` |
| 6379 | Valkey | |
| 19092 | Kafka (Redpanda, listener externo) | anuncia o IP do nó |
| 9644 | Admin API do Redpanda | |
| 8200 | Vault (API e UI) | |
| 3000 | Grafana | anônimo como Admin |
| 4317 / 4318 | OTLP gRPC / HTTP | para processos rodando fora do cluster |

Do Mac:

```bash
psql "postgres://kumi:kumi@$KUMI_DEV_HOST:5432/kumi"
rpk topic list -X brokers=$KUMI_DEV_HOST:19092
TOKEN=$(make -s -C <workspace>/tools kagi-token KAGI_URL=http://$KUMI_DEV_HOST:8110 CLIENT_ID=01990000-0000-7000-8000-00000000000a.ledger-app CLIENT_SECRET=dev-acme-ledger SCOPE=ledger:ledgers:read)
curl -sk -H "Authorization: Bearer $TOKEN" https://$KUMI_DEV_HOST:8443/ledger/v1/ledgers
```

O Prometheus e o Redpanda Console não têm porta no nó (ADR-0022): as métricas aparecem pelo Grafana. Para acessar direto, use port-forward com o kubeconfig do dev:

```bash
kubectl --kubeconfig ~/.kube/kumi-dev.yaml -n kumi-observability port-forward svc/prometheus-server 9090:9090
```

O Console fica com `replicaCount: 0`. Para usá-lo, mude para 1 em `environments/dev/infra/redpanda.yaml` num PR e faça port-forward de `svc/redpanda-console` (porta 8088).

Os blocos do dev confiam só no Kagi (`auth-kagi/<bloco>.yaml`, ADR-0021). O Kagi conhece os tenants estáticos de `TENANCY_TENANTS` (`environments/dev/platform-kagi/values.yaml`) e provisiona sozinho os tenants criados no Hashira (`HASHIRA_IDENTITY_BLOCK=kagi`). A primeira credencial de um tenant do Hashira sai de `POST /v1/tenants/{tenant_id}/admin-apps` no Kagi, com um token do tenant da plataforma com `kagi:tenants:write`. O `dev-issuer` e o `make token` ficam só no compose. O tenant estático `…000c` do Torii é contratado só para `hashira`: o teste ponta a ponta (`kumi-tools/e2e`, ADR-0017) usa ele para o 403 `KUMI-0003`. O certificado do Envoy é autoassinado (`make -C bootstrap edge-cert`, com o IP do nó e `localhost` no SAN; `DEV_DNS=<nome>` acrescenta um nome) e fica em `kv/kumi/edge-envoy-tls`; o par de chaves fica em `bootstrap/.secrets/`.

### BYOC

`dev-core-kura-byoc` instala só o `core-kura` no namespace `kura-byoc`, como um cliente faria (`TENANCY_MODE=single`, tenant `…0ff`, schema `kura_byoc`), contra o Postgres e o Redpanda do dev pelos nomes completos de DNS, com Secrets vindos do External Secrets. O relay e o projector ficam desligados porque o Redpanda é o mesmo da instalação principal. A tag da imagem é fixa (`environments/dev/core-kura-byoc/image.yaml`) e o CD não mexe nela.

### Recursos

O nó tem cerca de 7,5 GB de RAM e 8 CPUs. Cada componente tem requests baixos (5-100m, 16-512Mi) e limites que cabem juntos: o Argo CD pede cerca de 700 MiB, o ESO cerca de 110 MiB e o Vault 96 MiB. O Redpanda usa 1 core e 768Mi (512M para o Seastar), o Kagi 512-768Mi, e Postgres, Loki, Tempo e Prometheus usam 5Gi de disco cada (local-path).

### Cluster novo

```bash
make -C bootstrap up
```

Instala o Argo CD com `argocd/values.yaml`, cria o Secret do cluster e o `root`. Depois:

1. configure os dois acessos acima (`gitops-key`, `ghcr-creds`);
2. quando o `vault-0` estiver rodando, `make -C bootstrap vault-init`;
3. `make -C bootstrap dev-values` grava no Vault os valores descartáveis de dev (os mesmos do compose; qualquer um pode ser trocado por variável, como `PG_OWNER_PASSWORD`), o certificado do Envoy e o token do Kagi. O bootstrap do Kagi vem de `config/kagi-bootstrap.yaml` do repositório `platform-kagi` (`WORKSPACE`, padrão a pasta acima do `kumi-gitops`).

Num cluster que já tem os Secrets, `make -C bootstrap vault-seed` copia cada um para o Vault em vez do passo 3. A versão do chart do Argo CD fica em `bootstrap/Makefile` e em `apps/platform/argocd.yaml`: mude as duas juntas.

### Releases que já existiam

Quando um Application assume uma release instalada antes com `helm upgrade --install`, o Argo CD aplica os mesmos recursos por cima e passa a rastreá-los. Crie o Application sem `automated`, confira `argocd app diff` e só então sincronize.

O Helm 4 também aplica com server-side apply (field manager `helm`). Enquanto essa entrada existir em `metadata.managedFields`, um campo que sair do git continua no objeto, porque o `helm` ainda é dono dele, e o app aparece `Synced`. Depois de assumir uma release, remova a entrada `helm` de cada recurso do app (`kubectl patch --type=json` em `/metadata/managedFields/<i>`) e sincronize de novo. O mesmo vale para campos mudados à mão com `kubectl patch` (manager `kubectl-patch`).

Os Secrets `sh.helm.release.v1.<release>.*` antigos ficam órfãos e podem ser apagados para o `helm list` não mostrar uma versão parada.

## Tarefas comuns

- **Mudar um value:** edite `environments/dev/<bloco>/values.yaml` e faça merge na `develop`.
- **Subir a versão de um chart:** mude `targetRevision` em `apps/dev/<bloco>.yaml`.
- **Voltar uma versão:** `git revert <commit da tag>` e push na `develop`.
- **Bloco novo que valida tokens:** adicione `$values/environments/dev/auth-kagi/<bloco>.yaml` ao fim de `valueFiles` do bloco: o emissor do dev é o Kagi.
- **Novo bloco:** crie `apps/dev/<bloco>.yaml`, `environments/dev/<bloco>/values.yaml` e `image.yaml`, e o caller de CD no repositório do bloco.
- **Novo ambiente:** registre o cluster com o label `kumi.dev/environment=<ambiente>`, crie `apps/<ambiente>/` e `environments/<ambiente>/` e inclua o diretório no `root`.
