#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-5.0.2}"
REF="$VERSION"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && REF="v$VERSION"
STAMP=$(date +%Y%m%d%H%M%S)

echo "==> [1/8] Checking the 4.x state"
[ -f main.tf ] || { echo "main.tf not found in $(pwd)" >&2; exit 1; }
NET=$(grep -m1 -o '^module\.[^.]*\.module\.network\[0\]\.' <<<"$(terraform state list)" | sed 's/\.$//') || true
[ -n "$NET" ] || { echo "no module.<name>.module.network[0] in the state: not a 4.x deployment with a module-created network" >&2; exit 1; }
MODULE="${NET%.module.network\[0\]}"
NAME="${MODULE#module.}"
grep -q "^module \"$NAME\"" main.tf || { echo "module \"$NAME\" not found in main.tf" >&2; exit 1; }
echo "    module: $MODULE"

echo "==> [2/8] Reading the network values from the state"
terraform show -json > "state-v4.$STAMP.json"
q() { jq -r --arg m "$MODULE" "$1" "state-v4.$STAMP.json"; }
RES='[.values.root_module | .. | objects | select(has("resources")) | .resources[]]'
VPC_NAME=$(q "$RES | map(select(.address == \"$NET.google_compute_network.vpc_network[0]\"))[0].values.name")
SUBNETS=$(q "$RES | map(select(.address | startswith(\"$NET.google_compute_subnetwork.subnetwork[\"))) | sort_by(.index) | map(.values.name) | @json")
ZONE_NAME=$(q "$RES | map(select(.address == \"$NET.google_dns_managed_zone.private_zone[0]\"))[0].values.name")
DNS_NAME=$(q "$RES | map(select(.address == \"$NET.google_dns_managed_zone.private_zone[0]\"))[0].values.dns_name")
CONNECTOR=$(q "$RES | map(select(.address == \"$NET.google_vpc_access_connector.connector[0]\"))[0].values.id")
PUBLIC_IP=$(q "$RES | map(select(.address == \"$MODULE.google_compute_instance_template.this\"))[0].values.network_interface[0].access_config | length > 0")
for v in VPC_NAME ZONE_NAME DNS_NAME CONNECTOR; do
  [ -n "${!v}" ] && [ "${!v}" != "null" ] || { echo "could not read $v from the state" >&2; exit 1; }
done
[ "$SUBNETS" != "[]" ] || { echo "could not read the subnets from the state" >&2; exit 1; }
echo "    vpc_name          = $VPC_NAME"
echo "    subnets_name      = $SUBNETS"
echo "    private_zone_name = $ZONE_NAME"
echo "    private_dns_name  = $DNS_NAME"
echo "    vpc_connector_id  = $CONNECTOR"
echo "    assign_public_ip  = $PUBLIC_IP"

echo "==> [3/8] Backing up main.tf and the state"
cp main.tf "main.tf.v4.$STAMP.backup"
terraform state pull > "terraform.tfstate.v4.$STAMP.backup"
echo "    main.tf.v4.$STAMP.backup, terraform.tfstate.v4.$STAMP.backup"

echo "==> [4/8] Removing the 4.x network module from the state (the network keeps running)"
terraform state rm "$NET" | tail -1

echo "==> [5/8] Updating main.tf to $REF"
awk -v name="$NAME" -v ref="$REF" -v ver="$VERSION" -v vpc="$VPC_NAME" -v subnets="$SUBNETS" \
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
' "main.tf.v4.$STAMP.backup" | terraform fmt - > "main.tf.v5.$STAMP" || { echo "terraform fmt rejected the rewritten main.tf (restore: terraform state push -force terraform.tfstate.v4.$STAMP.backup)" >&2; exit 1; }
mv "main.tf.v5.$STAMP" main.tf
grep -E "terraform-gcp-weka|version" main.tf | sed 's/^/    /' || true

TEMPLATE="$MODULE.google_compute_instance_template.this"
plan_v5() {
  terraform plan -input=false -no-color -out="upgrade-v5.tfplan" > "$1"
  grep -E '^Plan:' "$1" | sed 's/^/    /'
  grep -E '^  # .* (will be destroyed|must be replaced|will be replaced)' "$1" | sed 's/^/    /' || true
  if grep -qE '^  # .* will be destroyed' "$1"; then
    echo "the plan destroys resources, see $1; stopping" >&2
    exit 1
  fi
}

echo "==> [6/8] terraform init and plan"
terraform init -upgrade -input=false -no-color > "init-v5.$STAMP.log"
plan_v5 "plan-v5.$STAMP.log"
if [ "${AUTO_APPROVE:-}" != "1" ]; then
  read -r -p "Apply this plan, then replace the backend instance template? [y/N] " answer
  [ "$answer" = "y" ] || { echo "aborted, nothing applied (restore: cp main.tf.v4.$STAMP.backup main.tf && terraform init -upgrade && terraform state push -force terraform.tfstate.v4.$STAMP.backup)"; exit 1; }
fi

echo "==> [7/8] terraform apply"
terraform apply -input=false -no-color upgrade-v5.tfplan > "apply-v5.$STAMP.log" 2>&1 || { echo "apply failed, see apply-v5.$STAMP.log" >&2; exit 1; }
grep -E '^Apply complete' "apply-v5.$STAMP.log" | sed 's/^/    /'
rm -f upgrade-v5.tfplan

echo "==> [8/8] Replacing the backend instance template"
terraform apply -input=false -no-color -auto-approve -replace="$TEMPLATE" -target="$TEMPLATE" > "apply-template-v5.$STAMP.log" 2>&1 || { echo "template replacement failed, see apply-template-v5.$STAMP.log" >&2; exit 1; }
grep -E '^Apply complete' "apply-template-v5.$STAMP.log" | sed 's/^/    /'
terraform plan -input=false -no-color -detailed-exitcode > /dev/null || { echo "terraform plan is not clean after the upgrade" >&2; exit 1; }
echo "==> Done: $MODULE runs $REF. Next: ./replace-backends.sh"
