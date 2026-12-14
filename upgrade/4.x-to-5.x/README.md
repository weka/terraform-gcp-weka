# Upgrading terraform-gcp-weka 4.x to 5.x

In 4.x the module creates the network itself (`module.network`). 5.x leaves that module out
when you pass existing subnets in `subnets_name`. If you apply 5.x to a 4.x state unchanged,
Terraform plans to destroy the VPCs, peerings and the VPC connector. The upgrade avoids that:
Terraform stops managing the 4.x network, and the 5.x module receives it as existing subnets.
The network and the running backends stay as they are.

Requirements: `terraform`, `jq`, `gcloud` signed in to the deployment project. Run the scripts
from the Terraform root that holds the 4.x state and `main.tf`.

## 1. Upgrade the module

```bash
./upgrade-4-to-5.sh [version]      # version defaults to 5.0.2
```

The script:

1. Reads the 4.x network from the state: the VPC, the subnets, the private DNS zone, the VPC
   connector, and whether the backends have public IPs.
2. Backs up `main.tf` and the state (`main.tf.v4.<time>.backup`, `terraform.tfstate.v4.<time>.backup`).
3. Removes `module.<name>.module.network[0]` from the state. The network keeps running.
4. Sets the module source to the new version and adds `vpc_name`, `subnets_name`,
   `private_zone_name`, `private_dns_name`, `vpc_connector_id` and `assign_public_ip` with the
   values from step 1.
5. Runs `terraform init -upgrade` and `terraform plan`. It stops if the plan destroys anything.
   The expected plan replaces only the function source zip and updates the three functions
   and the scale-down workflow.
6. Asks for confirmation (`AUTO_APPROVE=1` skips it), then applies.
7. Replaces the backend instance template with
   `terraform apply -replace=<template> -target=<template>`, so new backends get the 5.x
   template. The template ignores `network_interface` changes, so it is not replaced on its
   own. It is replaced in a separate apply: in the same plan as the function updates, the
   google provider fails with `Provider produced inconsistent final plan`. The template keeps
   its name, so the functions need no update. Then the script checks that `terraform plan`
   shows no changes.

The network and the running backends are not touched. Step 2 replaces the backends.

To roll back before the apply:

```bash
cp main.tf.v4.<time>.backup main.tf
terraform init -upgrade
terraform state push -force terraform.tfstate.v4.<time>.backup
```

## 2. Replace the backends

```bash
./replace-backends.sh [batch]      # batch defaults to 1
```

The script replaces the backends in rounds, `batch` backends per round, until none of the
original backends is left. Each round grows the cluster by `batch` through the resize
function, then shrinks it back. Scale-down removes the oldest backends first. Before each
resize, the script waits until the cluster is healthy at the new size: status OK, IO started,
all drives active, and every backend's containers active.

If your functions accept internal traffic only (`function_ingress_settings`), run the script
from inside the VPC.

Clients and protocol gateways created by the module are not replaced. Their NICs ignore
changes, so they keep running as they are.
