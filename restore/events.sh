#!/bin/bash
# Lines the events up with databases restored to an instant (docs/restauracao.md). The topics did not go back in time
# with the database, so some events tell of changes that no longer exist, and some consumers skip what they had not written.
#
#   restore/events.sh list <restored host> <instant>        what was undone, one event per line; changes nothing
#   restore/events.sh reconcile <restored host> <instant>   run with the restored services stopped, before they start
#
# The instant is RFC 3339. The environment changes the defaults:
#   DATABASES      the databases that go back, all of them by default; "kura" when only the Kura does
#   MARGIN         seconds before the instant to publish again (600); more than any consumer was behind at that instant
#   CURRENT_HOST   for list: where the Nagare that stayed in the present is, to count the webhooks already delivered
#   NAMESPACE (kumi), KAFKA_BROKERS, ADMIN_SECRET (kumi-pg-admin), CA_CONFIGMAP (kumi-ca-bundle)
#
# reconcile moves the consumers that went back past the events that were undone, moves the audit trail back, since what
# it recorded did happen, and publishes again, from each outbox, the events of the margin. They keep their ids and
# every consumer drops the ones it has, so running it again is safe.
set -euo pipefail
usage() { sed -n '5,6p' "$0" | cut -c5- >&2; exit 2; }
[ $# = 3 ] || usage
action=$1 host=$2
instant=$(date -u -d "$3" +%s)
databases=${DATABASES:-kagi kanri kiroku kura mado mamori nagare}
since=$((instant - ${MARGIN:-600}))
ns=${NAMESPACE:-kumi}
week=$((7 * 24 * 3600))
pod=restore-events-$$

start_tools() {
  trap 'kubectl -n "$ns" delete pod "$pod" --ignore-not-found --wait=false >/dev/null' EXIT
  kubectl -n "$ns" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  # The network policy opens the databases and the Kafka to this name.
  labels: {app.kubernetes.io/name: kumi-restore}
spec:
  restartPolicy: Never
  activeDeadlineSeconds: 3600
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 70, runAsGroup: 70, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: kafka
      image: redpandadata/redpanda:v26.3.2
      command: [sleep, "3600"]
      env:
        - {name: RPK_BROKERS, value: "${KAFKA_BROKERS:-redpanda.$ns.svc.cluster.local:9092}"}
        - {name: HOME, value: /tmp}
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
    - name: postgres
      image: postgres:18-alpine
      command: [sleep, "3600"]
      env:
        - {name: PGSSLMODE, value: verify-full}
        - {name: PGSSLROOTCERT, value: /etc/kumi/ca/ca.crt}
        - name: PGUSER
          valueFrom: {secretKeyRef: {name: ${ADMIN_SECRET:-kumi-pg-admin}, key: username}}
        - name: PGPASSWORD
          valueFrom: {secretKeyRef: {name: ${ADMIN_SECRET:-kumi-pg-admin}, key: password}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      volumeMounts: [{name: ca, mountPath: /etc/kumi/ca, readOnly: true}]
  volumes: [{name: ca, configMap: {name: ${CA_CONFIGMAP:-kumi-ca-bundle}}}]
YAML
  kubectl -n "$ns" wait pod "$pod" --for=condition=Ready --timeout=180s >/dev/null
}
kafka() { kubectl -n "$ns" exec -i "$pod" -c kafka -- rpk "$@"; }
# sql <host> <database>: runs the script of stdin
sql() { kubectl -n "$ns" exec -i "$pod" -c postgres -- psql -XqAt -F $'\t' -v ON_ERROR_STOP=1 -h "$1" -d "$2"; }

require_stopped() {
  local running
  running=$(kubectl -n "$ns" get deployments -o json | jq -r --arg names "$databases" '
    ($names | split(" ")) as $names | .items[]
    | select((.metadata.labels["app.kubernetes.io/name"] // "") | test("^(core|platform)-(" + ($names | join("|")) + ")$"))
    | select((.status.replicas // 0) > 0) | .metadata.name')
  [ -z "$running" ] || { echo "stop these first, with componentDefaults.replicas: 0:" "$running" >&2; exit 1; }
}

# seek <group> <where>: rpk answers success even when the broker refuses, as it does while a stopped consumer is still in
# the group, so read the answer and wait for the consumer to leave.
seek() {
  local answer
  for _ in $(seq 30); do
    answer=$(kafka group seek "$1" --to "$2")
    if ! grep -qw ERROR <<<"$answer"; then echo "group $1"; echo "$answer"; return; fi
    sleep 3
  done
  echo "the group $1 did not move:" "$answer" >&2
  return 1
}

reconcile() {
  local db
  for db in $databases; do
    case $db in
      kura) seek core-kura-projector end ;;
      nagare) seek platform-nagare-ingest end ;;
      kiroku)
        for group in kiroku kiroku-access; do seek "$group" "${since}000"; done
        # The names are a compacted topic with the state of today: read whole, it forgets again who asked for it after
        # the instant (ADR 27).
        seek kiroku-directory start ;;
    esac
  done
  for db in $databases; do
    echo "database $db"
    sql "$host" "$db" <<SQL
DO \$do\$
DECLARE
  box record;
  n bigint;
BEGIN
  -- The owner is under RLS too, and there is no tenant here: the outbox opens only inside this transaction.
  FOR box IN SELECT oid::regclass AS name, relforcerowsecurity AS forced FROM pg_class
             WHERE relname = 'outbox' AND relkind IN ('r', 'p') LOOP
    IF box.forced THEN EXECUTE format('ALTER TABLE %s NO FORCE ROW LEVEL SECURITY', box.name); END IF;
    EXECUTE format('UPDATE %s SET published_at = NULL, attempts = 0 WHERE published_at IS NOT NULL AND created_at >= to_timestamp($since)', box.name);
    GET DIAGNOSTICS n = ROW_COUNT;
    IF box.forced THEN EXECUTE format('ALTER TABLE %s FORCE ROW LEVEL SECURITY', box.name); END IF;
    RAISE NOTICE '%: % events to publish again', box.name, n;
  END LOOP;
END
\$do\$;
SQL
  done
}

# Reads "tenant id" lines and prints the ones for which the query finds a row; the query reads the table pg_temp.asked.
ask() {
  local where=$1 db=$2 query=$3 rows=$4 tenant
  { echo "CREATE TEMP TABLE asked (tenant uuid, id uuid);"
    echo "COPY asked FROM stdin;"; cat "$rows"; echo '\.'
    # One tenant at a time, as the services do: the admin of a managed Postgres is under RLS.
    cut -f1 "$rows" | sort -u | while read -r tenant; do
      echo "SELECT set_config('kumi.tenant_id', '$tenant', false) \\g /dev/null"
      echo "${query//TENANT/$tenant};"
    done
  } | sql "$where" "$db"
}

list() {
  local work db topics table
  work=$(mktemp -d)
  if [ $(($(date +%s) - instant)) -gt $week ]; then
    echo "the instant is more than 7 days ago: the topics no longer hold the first events after it, and this list is partial" >&2
  fi
  printf 'published_at\ttenant\ttype\tsubject\tevent_id\twebhooks_delivered\n'
  for db in $databases; do
    topics=$(kafka topic list | awk -v db="$db." 'index($1, db) == 1 {print $1}')
    table=$(echo "SELECT oid::regclass FROM pg_class WHERE relname = 'outbox' AND relkind IN ('r', 'p')" | sql "$host" "$db")
    [ -n "$topics" ] && [ -n "$table" ] || { echo "$db: publishes nothing" >&2; continue; }
    # shellcheck disable=SC2086
    kafka topic consume $topics -o "@${since}000:end" -f '%d\t%h{%k=%v\t}\n' | awk -F'\t' -v OFS='\t' '
      { split("", h); for (i = 2; i <= NF; i++) { p = index($i, "="); h[substr($i, 1, p - 1)] = substr($i, p + 1) } }
      h["ce_id"] != "" && h["ce_tenantid"] != "" && !seen[h["ce_id"]]++ {
        print h["ce_tenantid"], h["ce_id"], strftime("%Y-%m-%dT%H:%M:%SZ", $1 / 1000, 1), h["ce_type"], h["ce_subject"] }' > "$work/published"
    if [ ! -s "$work/published" ]; then echo "$db: no events in its topics since the margin" >&2; continue; fi
    cut -f1,2 "$work/published" > "$work/ids"
    ask "$host" "$db" "SELECT a.id FROM asked a JOIN $table o ON o.id = a.id AND o.tenant_id = a.tenant WHERE a.tenant = 'TENANT'" "$work/ids" > "$work/kept"
    awk -F'\t' 'FILENAME == ARGV[1] {kept[$1]; next} !($2 in kept)' "$work/kept" "$work/published" > "$work/undone"
    echo "$db: $(wc -l < "$work/published") events since the margin, $(wc -l < "$work/undone") of them undone" >&2
    : > "$work/delivered"
    if [ -n "${CURRENT_HOST:-}" ] && [ -s "$work/undone" ]; then
      cut -f1,2 "$work/undone" > "$work/ids"
      ask "$CURRENT_HOST" nagare "SELECT a.id, count(*) FROM asked a JOIN nagare_nagare.deliveries d ON d.event_id = a.id AND d.tenant_id = a.tenant AND d.status = 'delivered' WHERE a.tenant = 'TENANT' GROUP BY 1" "$work/ids" > "$work/delivered"
    fi
    awk -F'\t' -v OFS='\t' -v asked="${CURRENT_HOST:-}" 'FILENAME == ARGV[1] {sent[$1] = $2; next}
      {print $3, $1, $4, $5, $2, asked == "" ? "-" : sent[$2] + 0}' "$work/delivered" "$work/undone"
  done
  rm -rf "$work"
}

case $action in
  list) start_tools; list ;;
  reconcile) require_stopped; start_tools; reconcile ;;
  *) usage ;;
esac
