#!/usr/bin/env bash
set -euo pipefail

BATCH="${1:-1}"
TIMEOUT_MIN="${TIMEOUT_MIN:-60}"
gc() {
  local out
  out=$(gcloud "$@" --quiet 2>&1) || { echo "$out" >&2; return 1; }
}
confirm() {
  [ "${AUTO_APPROVE:-}" = "1" ] && return 0
  read -r -p "$1 [y/N] " answer
  [ "$answer" = "y" ] || { echo "aborted"; exit 1; }
}

echo "==> Reading the deployment from the state"
STATE=$(terraform show -json)
q() { jq -r "[.values.root_module | .. | objects | select(has(\"resources\")) | .resources[]] | $1" <<<"$STATE"; }
TEMPLATE='map(select(.type == "google_compute_instance_template" and .name == "this"))[0].values'
PROJECT=$(q "$TEMPLATE.project")
CLUSTER=$(q "$TEMPLATE.labels.weka_cluster_name")
NETWORK_PROJECT=$(q "$TEMPLATE.network_interface[0].subnetwork_project")
read -r -a TEMPLATE_VPCS <<<"$(q "$TEMPLATE.network_interface | map(.network | split(\"/\") | last) | unique | join(\" \")")"
INTERNAL_URI=$(q 'map(select(.name == "cloud_internal_function" or .name == "cloud_internal") | .values | (.service_config[0].uri? // .uri))[0]')
STATUS_URI=$(q 'map(select(.name == "status_function" or (.type == "google_cloud_run_v2_service" and .name == "status")) | .values | (.service_config[0].uri? // .uri))[0]')
for v in PROJECT CLUSTER NETWORK_PROJECT INTERNAL_URI STATUS_URI; do
  [ -n "${!v}" ] && [ "${!v}" != "null" ] || { echo "could not read $v from the state" >&2; exit 1; }
done
[ "${#TEMPLATE_VPCS[@]}" -eq 1 ] || { echo "the backend template spans ${TEMPLATE_VPCS[*]}: run ./upgrade-4-to-5.sh first" >&2; exit 1; }
VPC="${TEMPLATE_VPCS[0]}"

post() { curl -sf -m 120 -X POST "$1" -H "Authorization: bearer $(gcloud auth print-identity-token)" -H 'Content-Type: application/json' -d "$2"; }
cluster_status() { post "$STATUS_URI" '{"type":"status"}'; }
resize() { post "$INTERNAL_URI?action=resize" "{\"value\":$1}" >/dev/null; echo "    resize to $1"; }
instances() { gcloud compute instances list --project "$PROJECT" --filter="labels.weka_cluster_name=$CLUSTER" --format=json; }
old_backends() { instances | jq -r --arg vpc "$VPC" '.[] | select(any(.networkInterfaces[]; .network | endswith("/" + $vpc) | not)) | .name'; }
healthy() {
  cluster_status | jq -e --argjson n "$1" --argjson c "$PER_HOST" '
    .desired_size == $n and .weka_status.status == "OK" and .weka_status.io_status == "STARTED" and
    .weka_status.drives.total > 0 and .weka_status.drives.active == .weka_status.drives.total and
    .weka_status.hosts.backends.total == $n * $c and .weka_status.hosts.backends.active == $n * $c' >/dev/null 2>&1 &&
    [ "$(instances | jq length)" -eq "$1" ]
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
TOTAL=$(instances | jq length)
CONTAINERS=$(cluster_status | jq -r '.weka_status.hosts.backends.total')
[ "$TOTAL" -eq "$SIZE" ] && [ $((CONTAINERS % SIZE)) -eq 0 ] || { echo "cluster is not settled: desired $SIZE, $TOTAL instances, $CONTAINERS containers" >&2; exit 1; }
PER_HOST=$((CONTAINERS / SIZE))
echo "    project $PROJECT, cluster $CLUSTER, VPC $VPC, $SIZE backends, $PER_HOST containers each, batch $BATCH"
healthy "$SIZE" || { echo "cluster is not healthy, fix that first" >&2; exit 1; }

while true; do
  OLD=$(old_backends)
  LEFT=$(grep -c . <<<"$OLD" || true)
  [ "$LEFT" -gt 0 ] || break
  STEP=$((LEFT < BATCH ? LEFT : BATCH))
  echo "==> $LEFT of $SIZE backends still use the 4.x VPCs: adding $STEP new, then removing the $STEP oldest"
  resize $((SIZE + STEP))
  wait_healthy $((SIZE + STEP))
  resize "$SIZE"
  wait_healthy "$SIZE"
done
echo "==> All $SIZE backends are on $VPC"

echo "==> Removing the 4.x VPCs"
BASE="${VPC%-0}"
read -r -a OLD_VPCS <<<"$(gcloud compute networks list --project "$NETWORK_PROJECT" --format='value(name)' | grep -E "^${BASE}-[0-9]+$" | grep -vx "$VPC" | tr '\n' ' ')"
[ "${#OLD_VPCS[@]}" -gt 0 ] || { echo "    none left"; echo "==> Done"; exit 0; }
echo "    ${OLD_VPCS[*]}"
BLOCKERS=$(gcloud compute instances list --project "$PROJECT" --format=json |
  jq -r --arg re "/(${BASE}-[0-9]+)$" --arg vpc "$VPC" '.[] | select(any(.networkInterfaces[]; (.network | test($re)) and (.network | endswith("/" + $vpc) | not))) | .name')
if [ -n "$BLOCKERS" ]; then
  echo "these instances still have NICs in the 4.x VPCs; recreate them on the 5.x subnets, then run this script again:" >&2
  for b in $BLOCKERS; do
    addr=$(q "map(select(.type == \"google_compute_instance\" and .values.name == \"$b\"))[0].address")
    if [ "$addr" != "null" ]; then echo "    $b: terraform apply -replace='$addr'" >&2; else echo "    $b" >&2; fi
  done
  exit 1
fi
confirm "Delete ${OLD_VPCS[*]} with their peerings, firewall rules, subnets and routers?"

NETS=("$VPC" "${OLD_VPCS[@]}")
for net in "${NETS[@]}"; do
  gcloud compute networks peerings list --project "$NETWORK_PROJECT" --network "$net" --format=json |
    jq -r '.[].peerings[]? | "\(.name) \(.network | split("/") | last)"' |
    while read -r peering peer; do
      [[ " ${NETS[*]} " == *" $peer "* ]] || continue
      gc compute networks peerings delete "$peering" --project "$NETWORK_PROJECT" --network "$net"
      echo "    deleted peering $peering ($net -> $peer)"
    done
done
gcloud dns managed-zones list --project "$PROJECT" --filter="visibility=private" --format=json |
  jq -r --arg old " ${OLD_VPCS[*]} " '.[] | [.privateVisibilityConfig.networks[]?.networkUrl] as $all
    | [$all[] | (split("/") | last) as $n | select($old | contains(" " + $n + " ") | not)] as $keep
    | select(($keep | length) < ($all | length)) | "\(.name) \($keep | join(","))"' |
  while read -r zone keep; do
    [ -n "$keep" ] || { echo "DNS zone $zone is bound only to 4.x VPCs, skipping it" >&2; continue; }
    gc dns managed-zones update "$zone" --project "$PROJECT" --networks "$keep"
    echo "    DNS zone $zone: removed the 4.x VPCs"
  done
for net in "${OLD_VPCS[@]}"; do
  for rule in $(gcloud compute firewall-rules list --project "$NETWORK_PROJECT" --filter="network~/${net}\$" --format='value(name)'); do
    gc compute firewall-rules delete "$rule" --project "$NETWORK_PROJECT"
  done
  gcloud compute routers list --project "$NETWORK_PROJECT" --filter="network~/${net}\$" --format='value(name,region.basename())' --verbosity=error |
    while read -r router region; do gc compute routers delete "$router" --project "$NETWORK_PROJECT" --region "$region"; done
  gcloud compute networks subnets list --project "$NETWORK_PROJECT" --network "$net" --format='value(name,region.basename())' |
    while read -r subnet region; do gc compute networks subnets delete "$subnet" --project "$NETWORK_PROJECT" --region "$region"; done
  gc compute networks delete "$net" --project "$NETWORK_PROJECT"
  echo "    deleted $net"
done
echo "==> Done: all backends replaced, the deployment runs on $VPC only"
