#!/usr/bin/env bash
set -euo pipefail

BATCH="${1:-1}"
TIMEOUT_MIN="${TIMEOUT_MIN:-60}"

echo "==> Reading the deployment from the state"
STATE=$(terraform show -json)
q() { jq -r "[.values.root_module | .. | objects | select(has(\"resources\")) | .resources[]] | $1" <<<"$STATE"; }
TEMPLATE='map(select(.type == "google_compute_instance_template" and .name == "this"))[0].values'
PROJECT=$(q "$TEMPLATE.project")
CLUSTER=$(q "$TEMPLATE.labels.weka_cluster_name")
INTERNAL_URI=$(q 'map(select(.name == "cloud_internal_function" or .name == "cloud_internal") | .values | (.service_config[0].uri? // .uri))[0]')
STATUS_URI=$(q 'map(select(.name == "status_function" or (.type == "google_cloud_run_v2_service" and .name == "status")) | .values | (.service_config[0].uri? // .uri))[0]')
for v in PROJECT CLUSTER INTERNAL_URI STATUS_URI; do
  [ -n "${!v}" ] && [ "${!v}" != "null" ] || { echo "could not read $v from the state" >&2; exit 1; }
done

post() { curl -sf -m 120 -X POST "$1" -H "Authorization: bearer $(gcloud auth print-identity-token)" -H 'Content-Type: application/json' -d "$2"; }
cluster_status() { post "$STATUS_URI" '{"type":"status"}'; }
resize() { post "$INTERNAL_URI?action=resize" "{\"value\":$1}" >/dev/null; echo "    resize to $1"; }
instances() { gcloud compute instances list --project "$PROJECT" --filter="labels.weka_cluster_name=$CLUSTER" --format='value(name)' | sort; }
healthy() {
  cluster_status | jq -e --argjson n "$1" --argjson c "$PER_HOST" '
    .desired_size == $n and .weka_status.status == "OK" and .weka_status.io_status == "STARTED" and
    .weka_status.drives.total > 0 and .weka_status.drives.active == .weka_status.drives.total and
    .weka_status.hosts.backends.total == $n * $c and .weka_status.hosts.backends.active == $n * $c' >/dev/null 2>&1 &&
    [ "$(instances | wc -l | tr -d ' ')" -eq "$1" ]
}
wait_healthy() {
  for ((i = 0; i < TIMEOUT_MIN * 2; i++)); do
    healthy "$1" && { echo "    healthy with $1 backends"; return 0; }
    sleep 30
  done
  echo "cluster is not healthy with $1 backends after $TIMEOUT_MIN min" >&2
  exit 1
}

SIZE=$(cluster_status | jq -r '.desired_size')
ORIGINAL=$(instances)
TOTAL=$(echo "$ORIGINAL" | wc -l | tr -d ' ')
CONTAINERS=$(cluster_status | jq -r '.weka_status.hosts.backends.total')
[ "$TOTAL" -eq "$SIZE" ] && [ $((CONTAINERS % SIZE)) -eq 0 ] || { echo "cluster is not settled: desired $SIZE, $TOTAL instances, $CONTAINERS containers" >&2; exit 1; }
PER_HOST=$((CONTAINERS / SIZE))
echo "    project $PROJECT, cluster $CLUSTER, $SIZE backends, $PER_HOST containers each, batch $BATCH"
healthy "$SIZE" || { echo "cluster is not healthy, fix that first" >&2; exit 1; }

while true; do
  CURRENT=$(instances)
  LEFT=$(comm -12 <(echo "$ORIGINAL") <(echo "$CURRENT") | grep -c . || true)
  [ "$LEFT" -gt 0 ] || break
  STEP=$((LEFT < BATCH ? LEFT : BATCH))
  echo "==> $LEFT of $TOTAL original backends left: adding $STEP new, then removing the $STEP oldest"
  resize $((SIZE + STEP))
  wait_healthy $((SIZE + STEP))
  resize "$SIZE"
  wait_healthy "$SIZE"
done
echo "==> Done: all $TOTAL backends were replaced"
