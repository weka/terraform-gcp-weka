# ======================== labels ============================
locals {
  # only VMs and the bucket: the resources the owner org-policy constraint covers
  vm_labels = merge(
    { owner = substr(replace(lower(split("@", local.user_email)[0]), "/[^a-z0-9_-]/", "-"), 0, 63) },
    var.labels_map,
  )
}

# ======================== bucket ============================
resource "google_storage_bucket" "weka_deployment" {
  count                       = var.state_bucket_name == "" ? 1 : 0
  name                        = "${var.prefix}-${var.cluster_name}-${var.project_id}"
  location                    = var.region
  uniform_bucket_level_access = true
  labels = merge(local.vm_labels, {
    goog-partner-solution = "isol_plb32_0014m00001h34hnqai_by7vmugtismizv6y46toim6jigajtrwh"
  })
  lifecycle {
    ignore_changes = [labels["owner"]]
    precondition {
      condition     = length(var.prefix) + length(var.cluster_name) + length(var.project_id) <= 63
      error_message = "The bucket name maximum allowed length is 63."
    }
  }
}

# ======================== placement policy ============================
locals {
  created_placement_policy_name = "${var.prefix}-${var.cluster_name}-placement-policy"
  # the module creates the policy itself unless an existing one is named
  create_placement_policy = var.use_placement_policy && var.placement_policy_name == ""
  # a single compact placement policy is shared by the backends, clients, protocol gateways and data
  # services, so that all of them are placed close to each other. GCP allows at most one policy per instance.
  placement_policy_self_link = var.use_placement_policy ? (
    var.placement_policy_name != "" ?
    "projects/${var.project_id}/regions/${var.region}/resourcePolicies/${var.placement_policy_name}" :
    google_compute_resource_policy.placement_policy[0].self_link
  ) : ""
  placement_policies = local.placement_policy_self_link != "" ? [local.placement_policy_self_link] : []

  # every instance attached to the policy counts against its instance cap, not just the backends
  placement_policy_instances_count = (
    var.cluster_size + var.clients_number + var.data_services_number +
    var.nfs_protocol_gateways_number + var.smb_protocol_gateways_number + var.s3_protocol_gateways_number
  )
  # GCP derives the cap from the policy's max distance. the 150 at max distance 2 is the cap for the
  # machine series this module deploys; the A3 GPU series, which it does not deploy, gets 256 there.
  placement_policy_max_instances_by_distance = {
    1 = 22
    2 = 150
    3 = 1500
  }
  # max distance left unset bounds the distance by nothing at all, which takes the same 1500 cap as 3.
  # the cap of an existing policy passed through placement_policy_name is a property of that policy,
  # which the provider can neither set nor read, so GCP enforces it when the instances are created.
  created_placement_policy_max_instances = (
    var.placement_policy_max_distance == null ? 1500 :
    local.placement_policy_max_instances_by_distance[var.placement_policy_max_distance]
  )
}

resource "google_compute_resource_policy" "placement_policy" {
  # max_distance is a GCP Preview field that only the beta provider exposes
  provider = google-beta
  count    = local.create_placement_policy ? 1 : 0
  # callers configure only the google provider, so the implicit google-beta one has no project
  project = var.project_id
  name    = local.created_placement_policy_name
  region  = var.region

  # COLLOCATED places the instances on physically close hosts, which lowers the inter-node latency
  # and raises the available bandwidth. vm_count is intentionally left unset: the cluster is resized
  # by the scale-up/scale-down functions, and setting it would pin the policy to a fixed size.
  # max distance 1 and 2 additionally require TERMINATE host maintenance, which every instance
  # attached to the policy already gets, here and in the clients, gateways and data services modules.
  group_placement_policy {
    collocation  = "COLLOCATED"
    max_distance = var.placement_policy_max_distance
  }

  lifecycle {
    precondition {
      condition     = length(local.created_placement_policy_name) <= 63
      error_message = "The placement policy name maximum allowed length is 63."
    }
  }
}

# ======================== instances ============================
locals {
  # Machine family-specific defaults
  # allow_nvmes_override is false for the families that carry their own local SSDs: the count is a
  # property of the shape, so var.nvmes_number is ignored rather than silently attaching scratch disks
  machine_defaults = {
    "z3-highmem" = {
      nvmes_number         = 0
      allow_nvmes_override = false
      boot_disk_type       = "pd-ssd"
      data_disk_type       = "pd-ssd"
      nic_type             = "GVNIC"
      host_maintenance     = "MIGRATE"
    }
    # z4m does not support pd-* disks; hyperdisk-balanced is required, and it cannot live-migrate
    "z4m-highmem" = {
      nvmes_number         = 0
      allow_nvmes_override = false
      boot_disk_type       = "hyperdisk-balanced"
      data_disk_type       = "hyperdisk-balanced"
      nic_type             = "GVNIC"
      host_maintenance     = "TERMINATE"
    }
    "default" = {
      nvmes_number         = 2
      allow_nvmes_override = true
      boot_disk_type       = "pd-standard"
      data_disk_type       = "pd-ssd"
      nic_type             = "VIRTIO_NET"
      host_maintenance     = "MIGRATE"
    }
  }

  # Extract machine family prefix (e.g., "z3-highmem" from "z3-highmem-8-highlssd")
  machine_family = join("-", slice(split("-", var.machine_type), 0, 2))

  # Get machine-specific defaults, fallback to global defaults
  machine_defaults_for_machine_type = contains(keys(local.machine_defaults), local.machine_family) ? local.machine_defaults[local.machine_family] : local.machine_defaults["default"]

  # Effective values: use user-provided or machine defaults
  effective_nvmes_number   = var.nvmes_number != null && local.machine_defaults_for_machine_type.allow_nvmes_override ? var.nvmes_number : local.machine_defaults_for_machine_type.nvmes_number
  effective_boot_disk_type = var.boot_disk_type != null ? var.boot_disk_type : local.machine_defaults_for_machine_type.boot_disk_type
  effective_nic_type       = var.nic_type != null ? var.nic_type : local.machine_defaults_for_machine_type.nic_type

  # a specific reservation is pinned to one machine shape, so a consumer with no name of its own is
  # left with no affinity rather than pointed at another consumer's reservation
  reservation_affinity_type = (
    var.reservation_consume_type == "SPECIFIC_RESERVATION" && var.reservation_name == null
  ) ? null : var.reservation_consume_type

  private_nic_first_index = local.assign_public_ip ? 1 : 0
  containers              = var.containers_config_map[var.machine_type]
  containers_number       = local.containers.compute + local.containers.drive + local.containers.frontend
  # one NIC per container, plus one for management
  nics_number = var.nic_number != -1 ? var.nic_number : local.containers_number + 1
  disk_size   = var.backends_weka_volume_size + var.traces_per_ionode * local.containers_number
}

resource "google_compute_instance_template" "this" {
  name              = "${var.prefix}-${var.cluster_name}-backends"
  region            = var.region
  machine_type      = var.machine_type
  can_ip_forward    = false
  resource_policies = local.placement_policies

  tags = ["${var.prefix}-${var.cluster_name}-backends", "allow-health-check", "backends", "all-apis"]
  labels = merge(local.vm_labels, {
    weka_cluster_name     = var.cluster_name
    goog-partner-solution = "isol_plb32_0014m00001h34hnqai_by7vmugtismizv6y46toim6jigajtrwh"
  })
  service_account {
    email  = local.sa_email
    scopes = ["cloud-platform"]
  }
  disk {
    source_image = var.source_image_id
    boot         = true
    disk_type    = local.effective_boot_disk_type
    disk_size_gb = var.backends_root_volume_size
  }

  disk {
    device_name  = var.default_disk_name
    mode         = "READ_WRITE"
    disk_size_gb = local.disk_size
    disk_type    = local.machine_defaults_for_machine_type.data_disk_type # https://cloud.google.com/compute/docs/disks#disk-types
  }

  dynamic "disk" {
    for_each = range(local.effective_nvmes_number)
    content {
      interface    = "NVME"
      boot         = false
      type         = "SCRATCH"
      disk_type    = "local-ssd"
      disk_size_gb = 375
    }
  }

  # nic with public ip
  dynamic "network_interface" {
    for_each = range(local.private_nic_first_index)
    content {
      nic_type           = local.effective_nic_type
      subnetwork         = data.google_compute_subnetwork.this[network_interface.value].name
      subnetwork_project = local.network_project_id
      access_config {}
    }
  }


  # nics with private ip
  dynamic "network_interface" {
    for_each = range(local.private_nic_first_index, local.nics_number)
    content {
      nic_type           = local.effective_nic_type
      subnetwork_project = local.network_project_id
      subnetwork         = data.google_compute_subnetwork.this[network_interface.value].name
    }
  }

  metadata = {
    ssh-keys = "${var.vm_username}:${local.ssh_public_key}"
  }

  scheduling {
    # instances attached to a placement policy cannot live-migrate. z3-highmem-88-highlssd is the one
    # shape whose maintenance behaviour differs from the rest of its family, so it stays a machine
    # type exception rather than a machine_defaults entry.
    on_host_maintenance = (
      length(local.placement_policies) > 0 || var.machine_type == "z3-highmem-88-highlssd"
    ) ? "TERMINATE" : local.machine_defaults_for_machine_type.host_maintenance
  }

  # unset omits the block: an instance template is immutable, so writing any type here would replace
  # the template of every existing deployment. unset is not NO_RESERVATION either -- with no affinity
  # at all GCP still consumes any matching reservation.
  # the scale-up function never sets reservationAffinity on its insert request, so the backends it
  # creates inherit this. that it does set resourcePolicies explicitly is not an inconsistency: a
  # template stores a policy as a bare name while instances.insert wants a URL, whereas a reservation
  # name is spelled the same in both.
  dynamic "reservation_affinity" {
    for_each = local.reservation_affinity_type == null ? [] : [1]
    content {
      type = local.reservation_affinity_type
      dynamic "specific_reservation" {
        for_each = local.reservation_affinity_type == "SPECIFIC_RESERVATION" ? [1] : []
        content {
          key    = "compute.googleapis.com/reservation-name"
          values = [var.reservation_name]
        }
      }
    }
  }

  lifecycle {
    # templates are immutable, so a changed owner would replace the template of existing deployments
    ignore_changes        = [network_interface, labels["owner"]]
    create_before_destroy = false
    precondition {
      condition     = local.subnets_count == local.nics_number
      error_message = "machine_type ${var.machine_type} attaches ${local.nics_number} NICs and needs one subnet each, but ${local.subnets_count} were provided."
    }
    precondition {
      # only checked for the policy this module creates, whose cap is known
      condition     = !local.create_placement_policy || local.placement_policy_instances_count <= local.created_placement_policy_max_instances
      error_message = "The placement policy supports at most ${local.created_placement_policy_max_instances} instances at max distance ${var.placement_policy_max_distance == null ? "unset" : tostring(var.placement_policy_max_distance)}, but this deployment attaches ${local.placement_policy_instances_count} (backends, clients, protocol gateways and data services). Reduce the instance counts, raise placement_policy_max_distance, or set use_placement_policy to false."
    }
    precondition {
      # GCP refuses an instance that carries a resource policy its target reservation was not created
      # with, and a policy created here cannot be one an existing reservation already names. caught at
      # plan because the backends are created by the scale-up function: apply would report success and
      # the rejection would only ever appear in that function's logs.
      condition     = var.reservation_consume_type != "SPECIFIC_RESERVATION" || !local.create_placement_policy
      error_message = "Targeting a specific reservation requires placement_policy_name to name the placement policy the reservation was created with, or use_placement_policy to be false when the reservation has no placement policy. Leaving placement_policy_name empty makes this module create its own policy, which no pre-existing reservation can match."
    }
  }
  depends_on = [module.network, module.shared_vpc_peering]
}

# ======================== instance-group ============================

resource "google_compute_instance_group" "this" {
  name       = "${var.prefix}-${var.cluster_name}-instance-group"
  zone       = var.zone
  network    = data.google_compute_network.this.self_link
  depends_on = [google_compute_region_health_check.health_check, module.network, module.shared_vpc_peering]
  lifecycle {
    ignore_changes = [network]
  }
}

resource "google_compute_instance_group" "nfs" {
  count      = var.nfs_setup_protocol ? 1 : 0
  name       = "${var.prefix}-${var.cluster_name}-nfs-group"
  zone       = var.zone
  network    = data.google_compute_network.this.self_link
  depends_on = [google_compute_region_health_check.health_check, module.network, module.shared_vpc_peering]
  lifecycle {
    ignore_changes = [network]
  }
}
