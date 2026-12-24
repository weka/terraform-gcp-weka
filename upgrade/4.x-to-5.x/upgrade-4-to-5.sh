#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-5.0.2}"
REF="$VERSION"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && REF="v$VERSION"
STAMP=$(date +%Y%m%d%H%M%S)
gc() {
  local out
  out=$(gcloud "$@" --quiet 2>&1) || { echo "$out" >&2; return 1; }
}
confirm() {
  [ "${AUTO_APPROVE:-}" = "1" ] && return 0
  read -r -p "$1 [y/N] " answer
  [ "$answer" = "y" ] || { echo "aborted"; exit 1; }
}
# gcloud runs on the user login, Terraform on application-default credentials (ADC), unless
# GOOGLE_CREDENTIALS / GOOGLE_APPLICATION_CREDENTIALS / GOOGLE_OAUTH_ACCESS_TOKEN point elsewhere.
# Org reauth policies (invalid_rapt) expire both after a while, also in the middle of a run.
auth_ok() {
  gcloud auth print-access-token >/dev/null 2>&1 || return 1
  [ -n "${GOOGLE_CREDENTIALS:-}${GOOGLE_APPLICATION_CREDENTIALS:-}${GOOGLE_OAUTH_ACCESS_TOKEN:-}" ] ||
    gcloud auth application-default print-access-token >/dev/null 2>&1
}
ensure_auth() {
  auth_ok && return 0
  echo "    Google credentials expired or need re-authentication" >&2
  if [ -t 0 ] && [ "${AUTO_APPROVE:-}" != "1" ]; then
    gcloud auth login --update-adc && auth_ok && return 0
  fi
  echo "run: gcloud auth login --update-adc, then run this script again: it resumes where it stopped" >&2
  exit 1
}
is_auth_error() { grep -qE 'invalid_grant|invalid_rapt|reauth related error' "$1"; }
# terraform with its output appended to log $1; signs in again and retries when the credentials expire.
tf() {
  local log=$1 attempt out
  shift
  out=$(mktemp)
  for attempt in 1 2 3; do
    ensure_auth
    if terraform "$@" >"$out" 2>&1; then cat "$out" >>"$log"; rm -f "$out"; return 0; fi
    cat "$out" >>"$log"
    is_auth_error "$out" && [ "$attempt" -lt 3 ] || { rm -f "$out"; return 1; }
    echo "    Google credentials expired during terraform $1, retrying after sign-in" >&2
  done
}

echo "==> [1/9] Checking the 4.x state"
[ -f main.tf ] || { echo "main.tf not found in $(pwd)" >&2; exit 1; }
ensure_auth
STATE_LIST=$(terraform state list)
NET=$(grep -m1 -o '^module\.[^.]*\.module\.network\[0\]\.' <<<"$STATE_LIST" | sed 's/\.$//') || true
RESUME=
if [ -n "$NET" ]; then
  MODULE="${NET%.module.network\[0\]}"
else
  # Resume: an earlier run already removed the network from the state and wrote the 5.x main.tf
  # (steps 2..7), then stopped in step 8 or 9.
  MODULE=$(grep -m1 -o '^module\.[^.]*\.google_compute_instance_template\.this$' <<<"$STATE_LIST" | sed 's/\.google_compute_instance_template\.this$//') || true
  [ -n "$MODULE" ] && grep -qE '^[[:space:]]*subnets_name[[:space:]]*=' main.tf ||
    { echo "no module.<name>.module.network[0] in the state: not a 4.x deployment with a module-created network" >&2; exit 1; }
  RESUME=1
fi
NAME="${MODULE#module.}"
TEMPLATE="$MODULE.google_compute_instance_template.this"
grep -q "^module \"$NAME\"" main.tf || { echo "module \"$NAME\" not found in main.tf" >&2; exit 1; }
if [ -n "$RESUME" ]; then
  REF=$(grep -m1 -o 'terraform-gcp-weka\(\.git\)\{0,1\}?ref=[^"]*' main.tf | sed 's/.*ref=//')
  read -r -a NEW_SUBNETS <<<"$(grep -m1 -E '^[[:space:]]*subnets_name[[:space:]]*=' main.tf | sed 's/^[^=]*=//' | jq -r 'join(" ")')"
  [ "${#NEW_SUBNETS[@]}" -gt 1 ] || { echo "could not read subnets_name from main.tf" >&2; exit 1; }
  BACKUP_STAMP=$(ls -t main.tf.v4.*.backup 2>/dev/null | head -1 | sed 's/^main\.tf\.v4\.//; s/\.backup$//')
  echo "    module: $MODULE (already on $REF: the network is out of the state, resuming at step 8)"
  echo "    subnets_name: ${NEW_SUBNETS[*]}"
else
  BACKUP_STAMP=$STAMP
  terraform plan -input=false -refresh=false -lock=false -no-color > /dev/null ||
    { echo "terraform plan fails on the 4.x main.tf (export TF_VAR_<name> for each variable without a default); nothing was changed" >&2; exit 1; }
  echo "    module: $MODULE"
fi

if [ -z "$RESUME" ]; then
echo "==> [2/9] Reading the 4.x network from the state"
terraform show -json > "state-v4.$STAMP.json"
q() { jq -r "[.values.root_module | .. | objects | select(has(\"resources\")) | .resources[]] | $1" "state-v4.$STAMP.json"; }
at() { q "map(select(.address == \"$1\"))[0].values.$2"; }
VPC_NAME=$(at "$NET.google_compute_network.vpc_network[0]" name)
NETWORK_PROJECT=$(at "$NET.google_compute_network.vpc_network[0]" project)
ZONE_NAME=$(at "$NET.google_dns_managed_zone.private_zone[0]" name)
DNS_NAME=$(at "$NET.google_dns_managed_zone.private_zone[0]" dns_name)
CONNECTOR=$(at "$NET.google_vpc_access_connector.connector[0]" id)
PUBLIC_IP=$(at "$TEMPLATE" 'network_interface[0].access_config | length > 0')
REGION=$(at "$NET.google_compute_subnetwork.subnetwork[0]" region)
read -r -a OLD_SUBNETS <<<"$(q "map(select(.address | startswith(\"$NET.google_compute_subnetwork.subnetwork[\"))) | sort_by(.index) | map(.values.name) | join(\" \")")"
read -r -a OLD_RANGES <<<"$(q "map(select(.address | startswith(\"$NET.google_compute_subnetwork.subnetwork[\"))) | sort_by(.index) | map(.values.ip_cidr_range) | join(\" \")")"
read -r -a SG_ALL <<<"$(q "map(select(.address | startswith(\"$NET.google_compute_firewall.sg_private[\"))) | sort_by(.index) | map(.values.name) | join(\" \")")"
for v in VPC_NAME NETWORK_PROJECT ZONE_NAME DNS_NAME CONNECTOR REGION; do
  [ -n "${!v}" ] && [ "${!v}" != "null" ] || { echo "could not read $v from the state" >&2; exit 1; }
done
N=$(at "$TEMPLATE" 'network_interface | length')
[ "$N" -gt 1 ] || { echo "the backends have $N NIC, nothing to consolidate" >&2; exit 1; }
read -r -a NEW_RANGES <<<"${NEW_RANGES:?set NEW_RANGES to $((N - 1)) space separated CIDRs for NICs 1..$((N - 1)), not overlapping ${OLD_RANGES[*]}}"
[ "${#NEW_RANGES[@]}" -eq $((N - 1)) ] || { echo "NEW_RANGES needs $((N - 1)) ranges, got ${#NEW_RANGES[@]}" >&2; exit 1; }
PREFIX="${VPC_NAME%-vpc-0}"
NEW_SUBNETS=("${OLD_SUBNETS[0]}")
for i in $(seq 1 $((N - 1))); do NEW_SUBNETS+=("$PREFIX-v5-subnet-$i"); done
SUBNETS_JSON=$(printf '%s\n' "${NEW_SUBNETS[@]}" | jq -R . | jq -sc .)
ALL_RANGES=$(IFS=,; echo "${OLD_RANGES[*]},${NEW_RANGES[*]}")
echo "    vpc_name          = $VPC_NAME (project $NETWORK_PROJECT, region $REGION)"
echo "    4.x subnets       = ${OLD_SUBNETS[*]} (${OLD_RANGES[*]})"
echo "    backend NICs      = $N"
echo "    subnets_name      = $SUBNETS_JSON"
echo "    new subnet ranges = ${NEW_RANGES[*]}"
echo "    private_zone_name = $ZONE_NAME"
echo "    private_dns_name  = $DNS_NAME"
echo "    vpc_connector_id  = $CONNECTOR"
echo "    assign_public_ip  = $PUBLIC_IP"
echo "==> [3/9] Writing the 5.x main.tf (main.tf.v5.$STAMP)"
awk -v name="$NAME" -v ref="$REF" -v ver="$VERSION" -v vpc="$VPC_NAME" -v subnets="$SUBNETS_JSON" \
  -v zone="$ZONE_NAME" -v dns="$DNS_NAME" -v conn="$CONNECTOR" -v pip="$PUBLIC_IP" '
  $0 ~ "^module \"" name "\"" { inb = 1; depth = 0 }
  inb && skip > 0 { skip += gsub(/[[({]/, "&") - gsub(/[])}]/, "&"); next }
  inb && $0 ~ /^[ \t]*(subnets_range|subnets_name|vpcs_name|vpc_name|set_peering|private_zone_name|private_dns_name|vpc_connector_id|assign_public_ip)[ \t]*=/ {
    skip = gsub(/[[({]/, "&") - gsub(/[])}]/, "&")
    next
  }
  inb {
    sub(/terraform-gcp-weka(\.git)?\?ref=[^"]*/, "terraform-gcp-weka.git?ref=" ref)
    if ($0 ~ /^[ \t]*version[ \t]*=/) sub(/"[^"]*"/, "\"" ver "\"")
    o = gsub(/\{/, "{"); c = gsub(/\}/, "}"); depth += o - c
    if (depth == 0) {
      print "  subnets_range     = []"
      print "  vpc_name          = \"" vpc "\""
      print "  subnets_name      = " subnets
      print "  private_zone_name = \"" zone "\""
      print "  private_dns_name  = \"" dns "\""
      print "  vpc_connector_id  = \"" conn "\""
      print "  assign_public_ip  = \"" pip "\""
      inb = 0
    }
  }
  { print }
' main.tf | terraform fmt - > "main.tf.v5.$STAMP" || { echo "terraform fmt rejected the rewritten main.tf; nothing was changed" >&2; exit 1; }
grep -E "terraform-gcp-weka|version" "main.tf.v5.$STAMP" | sed 's/^/    /' || true

confirm "Create the new subnets in $VPC_NAME, open ${SG_ALL[*]} to them and remove the network from the Terraform state?"
ensure_auth

echo "==> [4/9] Backing up main.tf and the state"
cp main.tf "main.tf.v4.$STAMP.backup"
terraform state pull > "terraform.tfstate.v4.$STAMP.backup"
echo "    main.tf.v4.$STAMP.backup, terraform.tfstate.v4.$STAMP.backup"

echo "==> [5/9] Creating the subnets for NICs 1..$((N - 1)) in $VPC_NAME"
for i in $(seq 1 $((N - 1))); do
  if gcloud compute networks subnets describe "${NEW_SUBNETS[$i]}" --project "$NETWORK_PROJECT" --region "$REGION" >/dev/null 2>&1; then
    echo "    ${NEW_SUBNETS[$i]} exists"
  else
    gc compute networks subnets create "${NEW_SUBNETS[$i]}" --project "$NETWORK_PROJECT" --network "$VPC_NAME" --region "$REGION" \
      --range "${NEW_RANGES[$((i - 1))]}" --enable-private-ip-google-access
    echo "    created ${NEW_SUBNETS[$i]} ${NEW_RANGES[$((i - 1))]}"
  fi
done

echo "==> [6/9] Allowing the new ranges in the 4.x backend firewall rules"
for rule in "${SG_ALL[@]}"; do
  gc compute firewall-rules update "$rule" --project "$NETWORK_PROJECT" --source-ranges "$ALL_RANGES"
  echo "    $rule"
done

echo "==> [7/9] Removing the 4.x network module from the state (the network keeps running)"
terraform state rm "$NET" | tail -1
mv "main.tf.v5.$STAMP" main.tf
echo "    main.tf now runs $REF"
fi

echo "==> [8/9] terraform init, plan and apply"
tf "init-v5.$STAMP.log" init -upgrade -input=false -no-color || { echo "terraform init failed, see init-v5.$STAMP.log" >&2; exit 1; }
RESTORE="cp main.tf.v4.$BACKUP_STAMP.backup main.tf && terraform init -upgrade && terraform state push -force terraform.tfstate.v4.$BACKUP_STAMP.backup"
for attempt in 1 2 3; do
  # Always plan afresh: a saved plan is stale once an apply has changed anything.
  rm -f "plan-v5.$STAMP.log"
  tf "plan-v5.$STAMP.log" plan -input=false -no-color -out="upgrade-v5.tfplan" ||
    { echo "terraform plan failed, see plan-v5.$STAMP.log; nothing was applied" >&2; echo "restore: $RESTORE" >&2; exit 1; }
  grep -E '^(Plan:|No changes)' "plan-v5.$STAMP.log" | sed 's/^/    /'
  grep -E '^  # .* (will be destroyed|must be replaced|will be replaced)' "plan-v5.$STAMP.log" | sed 's/^/    /' || true
  if grep -qE '^  # .* will be destroyed' "plan-v5.$STAMP.log"; then
    echo "the plan destroys resources, see plan-v5.$STAMP.log; nothing was applied" >&2
    echo "restore: $RESTORE" >&2
    exit 1
  fi
  [ "$attempt" -eq 1 ] && confirm "Apply this plan, then replace the backend instance template?"
  ensure_auth
  terraform apply -input=false -no-color upgrade-v5.tfplan > "apply-v5.$STAMP.$attempt.log" 2>&1 && break
  rm -f upgrade-v5.tfplan
  if is_auth_error "apply-v5.$STAMP.$attempt.log" && [ "$attempt" -lt 3 ]; then
    echo "    Google credentials expired during the apply (apply-v5.$STAMP.$attempt.log), planning again after sign-in" >&2
    continue
  fi
  echo "apply failed, see apply-v5.$STAMP.$attempt.log; fix the cause and run this script again: it resumes at step 8" >&2
  exit 1
done
grep -E '^Apply complete' "apply-v5.$STAMP.$attempt.log" | sed 's/^/    /'
rm -f upgrade-v5.tfplan

echo "==> [9/9] Replacing the backend instance template"
template_subnets() {
  terraform show -json | jq -r --arg a "$TEMPLATE" '[.values.root_module | .. | objects | select(has("resources")) | .resources[] | select(.address == $a)][0].values.network_interface | map(.subnetwork | split("/") | last) | join(" ")'
}
if [ "$(template_subnets)" = "${NEW_SUBNETS[*]}" ]; then
  echo "    already on the new subnets"
else
  tf "apply-template-v5.$STAMP.log" apply -input=false -no-color -auto-approve -replace="$TEMPLATE" -target="$TEMPLATE" ||
    { echo "template replacement failed, see apply-template-v5.$STAMP.log; run this script again: it resumes at step 8" >&2; exit 1; }
  grep -E '^Apply complete' "apply-template-v5.$STAMP.log" | sed 's/^/    /'
fi
ensure_auth
terraform plan -input=false -no-color -detailed-exitcode > /dev/null || { echo "terraform plan is not clean after the upgrade" >&2; exit 1; }
TEMPLATE_SUBNETS=$(template_subnets)
[ "$TEMPLATE_SUBNETS" = "${NEW_SUBNETS[*]}" ] || { echo "template NICs are on $TEMPLATE_SUBNETS, expected ${NEW_SUBNETS[*]}" >&2; exit 1; }
echo "    template NICs: $TEMPLATE_SUBNETS"
echo "==> Done: $MODULE runs $REF. Next: ./replace-backends.sh"
