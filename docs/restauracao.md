# Restaurar o Postgres

O roteiro para voltar um banco a um instante, ou para refazer a instância inteira. O porquê de cada passo está no [ADR 45](https://github.com/kumi-blocks/architecture/blob/develop/adr/45-backup-e-restauracao-do-postgres.md).

Precisa de `kubectl`, `jq` e acesso de escrita a este repositório. Os exemplos usam o Kura, o namespace `kumi` e o ambiente `environments/<env>`.

## Antes de tudo

- **Não apague o `Cluster` atual.** O Argo CD criaria outro, vazio, no lugar.
- **Um instante do passado é por produto.** Só troque de banco o produto com o erro. A instância inteira só volta ao fim do arquivo, quando ela se perdeu.
- **O instante serve se tiver até 30 dias.** Com mais de 7 dias, a lista do que foi desfeito sai incompleta.
- Anote a hora de cada passo: é ela que diz a perda e o tempo de retorno reais.

## 1. Restaurar ao lado

Em `environments/<env>/kumi-postgres.yaml`:

```yaml
clusterName: kumi-pg-r1              # um nome que nunca foi usado
recovery:
  source: kumi-pg                    # o cluster que gravou a cópia
  targetTime: "2026-12-24T14:05:00Z" # vazio, na perda total
```

Faça o commit e espere `kubectl -n kumi get cluster kumi-pg-r1` ficar saudável. O cluster antigo e os serviços seguem no ar. O app `kumi-postgres` fica `OutOfSync` enquanto os dois existem.

## 2. Conferir

- O último lançamento é o esperado para o instante.
- As invariantes do Kura passam. Enquanto não existe `core-kura verify`, são os testes de `tests/invariants` do repositório `kura`.

Num **teste de restauração**, pare aqui: anote os tempos, volte o `kumi-postgres.yaml` ao que era e apague o cluster de teste (`kubectl -n kumi delete cluster,scheduledbackup kumi-pg-r1`, depois `kubectl -n kumi delete certificate,secret kumi-pg-r1-server`).

## 3. Listar o que foi desfeito

```sh
DATABASES=kura CURRENT_HOST=kumi-pg-rw \
  restore/events.sh list kumi-pg-r1-rw 2026-12-24T14:05:00Z > desfeitos.tsv
```

Não muda nada, e pode rodar com tudo no ar. Cada linha é um evento que aconteceu e não existe no banco restaurado, com a hora, o tenant, o tipo, o objeto e quantos webhooks foram entregues. Na perda total não há `CURRENT_HOST`. O `kanri.registry.checkpointed.v1` é um sinal periódico: ignore.

Rode de novo depois do passo 4, com o serviço parado: entre os dois, ele continuou escrevendo.

## 4. Parar os serviços restaurados

No arquivo de cada um, `environments/<env>/core-kura.yaml`:

```yaml
componentDefaults:
  replicas: 0
```

Na perda total, pare os sete.

## 5. Acertar os eventos

```sh
DATABASES=kura restore/events.sh reconcile kumi-pg-r1-rw 2026-12-24T14:05:00Z
```

Recusa rodar enquanto um dos serviços está no ar. Na perda total, tire o `DATABASES` e use como instante a hora do último lançamento do banco restaurado. Rodar de novo é seguro.

`MARGIN` (600 segundos) precisa ser maior que o atraso dos consumidores no instante. Na dúvida, aumente, até 604800.

## 6. Trocar o banco e subir

Tire o `replicas: 0` e aponte só o produto restaurado para o cluster novo, em `core-kura.yaml`:

```yaml
database:
  host: kumi-pg-r1-rw.kumi.svc.cluster.local
```

Na perda total, troque em `global.yaml` (`database.host`) e em `kumi-provision.yaml` (`postgres.host`).

Antes de subir, com um tenant removido depois do instante, siga a decisão 7 do ADR 45. Com o Kagi restaurado, refaça as remoções de pessoas, as trocas de senha e as revogações da lista antes de abrir o login.

## 7. Avisar

- Mande a cada tenant as linhas dele. Quem refaz o lançamento usa uma chave de idempotência nova, e só para o que está na lista.
- Anexe a lista ao registro do incidente. A trilha do Kiroku continua mostrando o que foi desfeito.

## 8. Limpar

Depois da conferência, e só então:

1. Tire o bloco `recovery` do `kumi-postgres.yaml`.
2. Se todos os produtos saíram do cluster antigo: `kubectl -n kumi delete cluster,scheduledbackup kumi-pg`, depois `kubectl -n kumi delete certificate,secret kumi-pg-server`. As cópias dele continuam no bucket até vencer.

Se só um produto mudou, os dois clusters ficam, e o antigo sai do git: enquanto for assim, o Argo CD não o corrige nem recria. Para voltar a um só, leve os outros bancos para o novo com `pg_dump` numa janela combinada.

## Banco gerenciado

Os requisitos estão no ADR 45. O passo 1 vira a restauração da nuvem para uma instância nova. O resto é igual, com o endereço dela no lugar de `kumi-pg-r1-rw`, e com `ADMIN_SECRET` (o admin do `kumi-provision`), `CA_CONFIGMAP` (a CA que assina o certificado do banco, na chave `ca.crt`), `KAFKA_BROKERS` e `NAMESPACE` do ambiente. Não foi testado numa nuvem.

## Teste periódico

Os passos 1 e 2, por trimestre em produção, e a cada mudança do chart, do operador, do plugin ou da versão do Postgres. Registre: instante pedido, último lançamento encontrado, tempo até o cluster ficar saudável, tamanho do banco e resultado das invariantes.

## Medidas de 2026-12-24, no k3d

| Teste | Perda | Restauração | Eventos | Integridade |
|---|---|---|---|---|
| Voltar a um instante, todos os produtos | nada antes do instante, nada depois dele | 41 s | 6,5 s | passa |
| Perda total, cerca de 500 MB | 47,9 s | 40 s | leitura do Kura completa | passa |
| Voltar a um instante, só o Kura | nada antes do instante, nada depois dele | cerca de 30 s | 1,5 s | passa |
| O mesmo, com o TLS conferido (ADR 47), banco quase vazio | nada antes do instante, nada depois dele | 40 s | 2,9 s | não rodada |

Parar e subir os serviços levou 24 s cada. No último teste, subir os sete no banco restaurado levou 50 s.
