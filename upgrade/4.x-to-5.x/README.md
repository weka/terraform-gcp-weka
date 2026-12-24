# Upgrading terraform-gcp-weka 4.x to 5.x

4.x creates one VPC per NIC, with full-mesh peering, inside the module (`module.network`).
5.x runs in a single VPC with one subnet per NIC, and takes existing subnets in
`subnets_name`. If you apply 5.x to a 4.x state unchanged, Terraform plans to destroy the VPCs,
the peerings and the VPC connector while the backends still use them.

The upgrade keeps the first 4.x VPC (`<prefix>-vpc-0`) as the 5.x VPC. 5.x needs a subnet per
NIC, so new subnets for NICs 1..N-1 are added to it. NIC 0 keeps `<prefix>-subnet-0`, where the
load balancer and the management IPs are. Running backends are not changed. They are replaced
one batch at a time by backends that have all their NICs in `<prefix>-vpc-0`. Then the other 4.x
VPCs and the peerings are unused and are deleted. The cluster keeps serving IO throughout.

Requirements: `terraform`, `jq`, `gcloud` signed in with rights on the deployment and network
projects. Run both scripts from the Terraform root that holds the 4.x state and `main.tf`, in a
change window with no resize, clusterize or terminate in progress. Terraform runs with
`-input=false`, so give every root variable without a default a value first, for example
`export TF_VAR_get_weka_io_token=...`. The script checks that `terraform plan` works before it
changes anything.

## 1. Upgrade the module

```bash
NEW_RANGES="10.10.0.0/24 10.11.0.0/24 10.12.0.0/24 10.13.0.0/24 10.14.0.0/24 10.15.0.0/24" \
  ./upgrade-4-to-5.sh [version]      # version defaults to 5.0.2
```

N is the number of NICs on the 4.x backends, read from their instance template. 4.x can have
more VPCs than that: the extra VPCs get no new subnet. `NEW_RANGES` holds N-1 ranges, one for
each NIC except the first. They must not overlap the 4.x ranges or any network peered with the
4.x VPCs.

The script:

1. Reads the 4.x network from the state: the VPC, the subnets and their ranges, the private DNS
   zone, the VPC connector, and whether the backends have public IPs.
2. Backs up `main.tf` and the state (`main.tf.v4.<time>.backup`, `terraform.tfstate.v4.<time>.backup`).
3. Creates `<prefix>-v5-subnet-1..N-1` in `<prefix>-vpc-0`, and adds the new ranges to the 4.x
   `<prefix>-sg-all-<i>` rules. The existing peerings carry the new subnets to the other 4.x
   VPCs, so old and new backends reach each other.
4. Removes `module.<name>.module.network[0]` from the state. The network keeps running.
5. Sets the module source to the new version and adds `vpc_name`, `subnets_name`,
   `private_zone_name`, `private_dns_name`, `vpc_connector_id` and `assign_public_ip`.
6. Runs `terraform init -upgrade`, `terraform plan` and `terraform apply`. It stops before the
   apply if the plan fails or destroys anything, and prints the roll-back commands.
7. Replaces the backend instance template with
   `terraform apply -replace=<template> -target=<template>`, so new backends get the new
   subnets. The template ignores `network_interface` changes, so it is not replaced on its own.
   It is replaced in a separate apply: in the same plan as the function updates, the google
   provider fails with `Provider produced inconsistent final plan`. The script then checks that
   `terraform plan` shows no changes and that the template is on the new subnets.

The script asks for confirmation twice: before it changes the network, and before the apply.
`AUTO_APPROVE=1` skips both. Running backends are not touched.

Before each step that needs Google credentials, the script checks the gcloud login and the
application-default credentials that Terraform uses. If a reauth policy has expired them
(`invalid_rapt`), it runs `gcloud auth login --update-adc` and continues. If they expire during
`terraform apply`, it signs in again, makes a new plan and applies that. With `AUTO_APPROVE=1` or
without a terminal, it stops and tells you to sign in.

If the script stops, run it again with the same `NEW_RANGES` and version. Before step 7 it
starts over: existing subnets are kept and the firewall rules are set again. After step 7 it
finds the network gone from the state and `subnets_name` in `main.tf`, and resumes at step 8
with a new plan. Step 9 is skipped if the template is already on the new subnets, so a run after a
successful upgrade changes nothing.

To roll back before the apply:

```bash
cp main.tf.v4.<time>.backup main.tf
terraform init -upgrade
terraform state push -force terraform.tfstate.v4.<time>.backup
```

## 2. Replace the backends and remove the 4.x VPCs

```bash
./replace-backends.sh [batch]      # batch defaults to 1
```

The script replaces the backends that still have NICs in the 4.x VPCs, `batch` backends per
round. Each round grows the cluster by `batch` through the resize function, then shrinks it
back. Scale-down removes the oldest backends first. Before each resize, the script waits until
the cluster is healthy at the new size: status OK, IO started, all drives active, and every
backend's containers active.

When no backend is left in the 4.x VPCs, the script deletes `<prefix>-vpc-1..N-1`: their
peerings, firewall rules, routers and subnets, and their bindings to private DNS zones.
`<prefix>-vpc-0`, its subnets, rules, NAT, the VPC connector and the DNS zone stay: they are the
5.x network now. It asks for confirmation first (`AUTO_APPROVE=1` skips it).

If any other instance still has a NIC in a 4.x VPC, the script stops before deleting anything
and lists those instances. Clients and protocol gateways created by the module are such
instances: their NICs ignore changes, so they keep the 4.x NICs. The script prints the
`terraform apply -replace=...` command for each one. Unmount the clients, recreate them, and run
the script again. It skips backends that are already on the new subnets.

If your functions accept internal traffic only (`function_ingress_settings`), run the script
from inside the VPC.

After step 2, Terraform does not manage the network. If you destroy the deployment later, delete
`<prefix>-vpc-0` and what is in it separately.
