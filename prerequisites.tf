module "service_account" {
  count                       = var.sa_email == "" ? 1 : 0
  source                      = "./modules/service_account"
  project_id                  = var.project_id
  prefix                      = var.prefix
  cluster_name                = var.cluster_name
  tiering_obs_name            = var.tiering_obs_name
  state_bucket_name           = var.state_bucket_name
  weka_tar_bucket_name        = var.weka_tar_bucket_name
  weka_tar_project_id         = var.weka_tar_project_id
  network_project_id          = var.network_project_id
  allow_artifactregistry_role = var.yum_repository_appstream_url != "" || var.yum_repository_baseos_url != "" ? true : false
}

module "network" {
  count                              = length(var.subnets_name) == 0 ? 1 : 0
  source                             = "./modules/network"
  project_id                         = var.project_id
  prefix                             = var.prefix
  region                             = var.region
  subnets_range                      = var.subnets_range
  vpc_connector_range                = var.vpc_connector_range
  vpc_connector_id                   = var.vpc_connector_id
  allow_ssh_cidrs                    = var.allow_ssh_cidrs
  allow_weka_api_cidrs               = var.allow_weka_api_cidrs
  sg_custom_ingress_rules            = var.sg_custom_ingress_rules
  private_zone_name                  = var.private_zone_name
  mtu_size                           = var.mtu_size
  subnet_autocreate_as_private       = var.subnet_autocreate_as_private
  endpoint_apis_internal_ip_address  = var.endpoint_apis_internal_ip_address
  endpoint_vpcsc_internal_ip_address = var.endpoint_vpcsc_internal_ip_address
  cloud_run_dns_zone_name            = var.cloud_run_dns_zone_name
  googleapis_dns_zone_name           = var.googleapis_dns_zone_name
  psc_subnet_cidr                    = var.psc_subnet_cidr
  network_project_id                 = var.network_project_id
  vpc_name                           = var.vpc_name
  create_nat_gateway                 = var.create_nat_gateway
  labels_map                         = var.labels_map
  ip_stack_type                      = var.ip_stack_type
  functions_subnet_range             = var.functions_subnet_range
  depends_on                         = [module.service_account]
}

locals {
  sa_email      = var.sa_email == "" ? module.service_account[0].service_account_email : var.sa_email
  subnets_name  = length(var.subnets_name) == 0 ? module.network[0].subnetwork_name : var.subnets_name
  subnets_count = length(var.subnets_name) == 0 ? length(var.subnets_range) : length(var.subnets_name)
  # module.network only exists when subnets_name is empty, so fall back through
  # the splat (null when the module is absent) rather than indexing it directly.
  private_zone_name   = var.private_zone_name != "" ? var.private_zone_name : one(module.network[*].private_zone_name)
  private_dns_name    = var.private_dns_name != "" ? var.private_dns_name : one(module.network[*].private_dns_name)
  vpc_name            = var.vpc_name != "" ? var.vpc_name : one(module.network[*].vpc_name)
  network_project_id  = var.network_project_id != "" ? var.network_project_id : var.project_id
  vpc_connector_id    = var.vpc_connector_id != "" ? var.vpc_connector_id : length(module.network) > 0 ? module.network[0].vpc_connector_id : ""
  dns_zone_project_id = var.dns_zone_project_id != "" ? var.dns_zone_project_id : local.network_project_id
  assign_public_ip    = local.ipv6_only ? false : var.assign_public_ip != "auto" ? var.assign_public_ip : length(var.subnets_name) == 0
  ipv6_only           = var.ip_stack_type == "IPV6_ONLY"
}

module "worker_pool" {
  count                        = var.create_worker_pool ? 1 : 0
  source                       = "./modules/worker_pool"
  project_id                   = var.project_id
  prefix                       = var.prefix
  worker_machine_type          = var.worker_machine_type
  worker_disk_size             = var.worker_disk_size
  region                       = var.region
  vpc_name                     = local.vpc_name
  cluster_name                 = var.cluster_name
  worker_address               = var.worker_pool_address_cidr
  worker_pool_id               = var.worker_pool_id
  network_project_id           = local.network_project_id
  worker_address_prefix_length = var.worker_address_prefix_length
  depends_on = [
    module.network, google_project_service.cloud_build_api, google_project_service.compute_api
  ]
}

data "google_compute_network" "this" {
  project    = local.network_project_id
  name       = local.vpc_name
  depends_on = [module.network]

  # When subnets_name is set the network module is not created, so these values
  # have no source to fall back to and must be supplied by the caller.
  lifecycle {
    precondition {
      condition     = length(var.subnets_name) == 0 || var.vpc_name != ""
      error_message = "vpc_name must be set when subnets_name is provided, since no VPC is created in that case."
    }
    precondition {
      condition     = length(var.subnets_name) == 0 || var.private_zone_name != ""
      error_message = "private_zone_name must be set when subnets_name is provided, since no private DNS zone is created in that case."
    }
    precondition {
      condition     = length(var.subnets_name) == 0 || var.private_dns_name != ""
      error_message = "private_dns_name must be set when subnets_name is provided, since no private DNS zone is created in that case."
    }
  }
}

data "google_compute_subnetwork" "this" {
  count      = length(local.subnets_name)
  project    = local.network_project_id
  region     = var.region
  name       = local.subnets_name[count.index]
  depends_on = [module.network, data.google_compute_subnetwork.provided, data.google_compute_network.provided]
}

# read without depends_on so a customer network that cannot carry dual-stack fails at plan, not mid-apply
data "google_compute_subnetwork" "provided" {
  count   = var.ip_stack_type == "IPV4_IPV6" ? length(var.subnets_name) : 0
  project = local.network_project_id
  region  = var.region
  name    = var.subnets_name[count.index]

  lifecycle {
    postcondition {
      condition     = self.stack_type == "IPV4_IPV6" && self.ipv6_access_type == "INTERNAL"
      error_message = "ip_stack_type is IPV4_IPV6, so subnet ${self.name} must be dual-stack (stack_type IPV4_IPV6) with ipv6_access_type INTERNAL."
    }
  }
}

data "google_compute_network" "provided" {
  count   = var.ip_stack_type == "IPV4_IPV6" && var.vpc_name != "" && length(var.subnets_name) == 0 ? 1 : 0
  project = local.network_project_id
  name    = var.vpc_name

  lifecycle {
    postcondition {
      condition     = try(length(self.internal_ipv6_range) > 0, false)
      error_message = "ip_stack_type is IPV4_IPV6, so VPC ${self.name} must have internal IPv6 (ULA) enabled."
    }
  }
}

module "peering" {
  count                                = length(var.vpcs_to_peer_to_deployment_vpc) > 0 ? 1 : 0
  source                               = "./modules/vpc_peering"
  vpc_name                             = local.vpc_name
  vpcs_to_peer_to_deployment_vpc       = var.vpcs_to_peer_to_deployment_vpc
  vpcs_range_to_peer_to_deployment_vpc = var.vpcs_range_to_peer_to_deployment_vpc
  network_project_id                   = local.network_project_id
  depends_on                           = [module.network]
}

module "shared_vpc_peering" {
  count                          = var.host_project == "" ? 0 : 1
  source                         = "./modules/shared_vpcs"
  project_id                     = local.network_project_id
  prefix                         = var.prefix
  shared_vpc_project_id          = var.shared_vpc_project_id
  host_project                   = var.host_project
  shared_vpcs                    = var.shared_vpcs
  vpc_name                       = local.vpc_name
  set_shared_vpc_peering         = var.set_shared_vpc_peering
  host_shared_range              = var.host_shared_range
  enable_shared_vpc_host_project = var.enable_shared_vpc_host_project
  depends_on                     = [module.network]
}


resource "google_artifact_registry_repository_iam_member" "repo_appstream" {
  count      = var.yum_repository_appstream_url != "" ? 1 : 0
  location   = var.region
  repository = split("/", var.yum_repository_appstream_url)[length(split("/", var.yum_repository_appstream_url)) - 1]
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${local.sa_email}"
}

resource "google_artifact_registry_repository_iam_member" "repo_baseos" {
  count      = var.yum_repository_baseos_url != "" ? 1 : 0
  location   = var.region
  repository = split("/", var.yum_repository_baseos_url)[length(split("/", var.yum_repository_baseos_url)) - 1]
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${local.sa_email}"
}
