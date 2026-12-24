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

echo "==> [1/9] Checking the 4.x state"
[ -f main.tf ] || { echo "main.tf not found in $(pwd)" >&2; exit 1; }
NET=$(grep -m1 -o '^module\.[^.]*\.module\.network\[0\]\.' <<<"$(terraform state list)" | sed 's/\.$//') || true
[ -n "$NET" ] || { echo "no module.<name>.module.network[0] in the state: not a 4.x deployment with a module-created network" >&2; exit 1; }
MODULE="${NET%.module.network\[0\]}"
NAME="${MODULE#module.}"
TEMPLATE="$MODULE.google_compute_instance_template.this"
grep -q "^module \"$NAME\"" main.tf || { echo "module \"$NAME\" not found in main.tf" >&2; exit 1; }
terraform plan -input=false -refresh=false -lock=false -no-color > /dev/null ||
  { echo "terraform plan fails on the 4.x main.tf (export TF_VAR_<name> for each variable without a default); nothing was changed" >&2; exit 1; }
echo "    module: $MODULE"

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

echo "==> [8/9] terraform init, plan and apply"
terraform init -upgrade -input=false -no-color > "init-v5.$STAMP.log"
RESTORE="cp main.tf.v4.$STAMP.backup main.tf && terraform init -upgrade && terraform state push -force terraform.tfstate.v4.$STAMP.backup"
terraform plan -input=false -no-color -out="upgrade-v5.tfplan" > "plan-v5.$STAMP.log" 2>&1 ||
  { echo "terraform plan failed, see plan-v5.$STAMP.log; nothing was applied" >&2; echo "restore: $RESTORE" >&2; exit 1; }
grep -E '^Plan:' "plan-v5.$STAMP.log" | sed 's/^/    /'
grep -E '^  # .* (will be destroyed|must be replaced|will be replaced)' "plan-v5.$STAMP.log" | sed 's/^/    /' || true
if grep -qE '^  # .* will be destroyed' "plan-v5.$STAMP.log"; then
  echo "the plan destroys resources, see plan-v5.$STAMP.log; nothing was applied" >&2
  echo "restore: $RESTORE" >&2
  exit 1
fi
confirm "Apply this plan, then replace the backend instance template?"
terraform apply -input=false -no-color upgrade-v5.tfplan > "apply-v5.$STAMP.log" 2>&1 || { echo "apply failed, see apply-v5.$STAMP.log" >&2; exit 1; }
grep -E '^Apply complete' "apply-v5.$STAMP.log" | sed 's/^/    /'
rm -f upgrade-v5.tfplan

echo "==> [9/9] Replacing the backend instance template"
terraform apply -input=false -no-color -auto-approve -replace="$TEMPLATE" -target="$TEMPLATE" > "apply-template-v5.$STAMP.log" 2>&1 || { echo "template replacement failed, see apply-template-v5.$STAMP.log" >&2; exit 1; }
grep -E '^Apply complete' "apply-template-v5.$STAMP.log" | sed 's/^/    /'
terraform plan -input=false -no-color -detailed-exitcode > /dev/null || { echo "terraform plan is not clean after the upgrade" >&2; exit 1; }
TEMPLATE_SUBNETS=$(terraform show -json | jq -r --arg a "$TEMPLATE" '[.values.root_module | .. | objects | select(has("resources")) | .resources[] | select(.address == $a)][0].values.network_interface | map(.subnetwork | split("/") | last) | join(" ")')
[ "$TEMPLATE_SUBNETS" = "${NEW_SUBNETS[*]}" ] || { echo "template NICs are on $TEMPLATE_SUBNETS, expected ${NEW_SUBNETS[*]}" >&2; exit 1; }
echo "    template NICs: $TEMPLATE_SUBNETS"
echo "==> Done: $MODULE runs $REF. Next: ./replace-backends.sh"
