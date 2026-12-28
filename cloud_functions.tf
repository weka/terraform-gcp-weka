data "google_client_openid_userinfo" "user" {
}

# ======================== cloud function ============================
locals {
  function_zip_path       = "/tmp/${var.project_id}-${var.cluster_name}-cloud-functions.zip"
  worker_pool_id          = var.create_worker_pool ? module.worker_pool[0].worker_pool_id : var.worker_pool_id
  stripe_width_calculated = var.cluster_size - var.protection_level - 1
  stripe_width            = local.stripe_width_calculated < 16 ? local.stripe_width_calculated : 16
  get_compute_memory      = var.set_dedicated_fe_container ? var.containers_config_map[var.machine_type].memory[1] : var.containers_config_map[var.machine_type].memory[0]
  state_bucket            = var.state_bucket_name == "" ? google_storage_bucket.weka_deployment[0].name : var.state_bucket_name
  install_weka_url        = var.install_weka_url != "" ? var.install_weka_url : "https://$TOKEN@get.weka.io/dist/v1/install/${var.weka_version}/${var.weka_version}"
  gateways_name           = "${var.prefix}-${var.cluster_name}-nfs-protocol-gateway"
  smb_gateways_name       = "${var.prefix}-${var.cluster_name}-smb-protocol-gateway"
  s3_gateways_name        = "${var.prefix}-${var.cluster_name}-s3-protocol-gateway"
  clients_name            = "${var.prefix}-${var.cluster_name}-client"
  data_services_name      = "${var.prefix}-${var.cluster_name}-data-services"

  # common function for multiple actions
  cloud_internal_function_name = "${var.prefix}-${var.cluster_name}-weka-functions"
  function_ingress_settings    = coalesce(var.function_ingress_settings, var.subnet_autocreate_as_private ? "ALLOW_INTERNAL_ONLY" : "ALLOW_ALL")
  # the connector carries ipv4 only, so ipv6-only functions use direct vpc egress instead; all traffic,
  # because the backends' management addresses are public ipv6, which private-ranges-only sends to the internet
  function_vpc_connector_id              = local.ipv6_only ? null : local.vpc_connector_id
  function_vpc_connector_egress_settings = local.ipv6_only ? null : var.vpc_connector_egress_settings
  function_direct_vpc_egress             = local.ipv6_only ? "VPC_EGRESS_ALL_TRAFFIC" : null
  function_direct_vpc_subnetworks        = local.ipv6_only ? module.network[*].functions_subnetwork_name : []
  deployment_project_number              = data.google_project.project.number

  user_email                             = data.google_client_openid_userinfo.user.email
  domain_name                            = split("@", local.user_email)[1]
  cloud_function_invoker_allowed_members = endswith(local.user_email, "gserviceaccount.com") ? concat(["serviceAccount:${local.user_email}", "serviceAccount:${local.sa_email}"]) : concat(["domain:${local.domain_name}", "serviceAccount:${local.sa_email}"])

  # Keep every value known at plan time, hence ids built from configured names: when one is unknown, the
  # google provider plans this map with only LOG_EXECUTION_ID and the apply fails with "Provider produced
  # inconsistent final plan" (https://github.com/GoogleCloudPlatform/magic-modules/pull/21328).
  cloud_internal_function_environment = {
    PROJECT             = var.project_id
    ZONE                = var.zone
    REGION              = var.region
    CLOUD_FUNCTION_NAME = local.cloud_internal_function_name
    INSTANCE_GROUP      = google_compute_instance_group.this.name
    NFS_INSTANCE_GROUP  = var.nfs_setup_protocol ? google_compute_instance_group.nfs[0].name : ""
    # ipv6-only subnets have no ipv4 gateway; a placeholder keeps go-cloud-lib on the bare-pci --net path,
    # where WEKA discovers each nic's ipv6 address and gateway itself
    GATEWAYS               = join(",", [for s in data.google_compute_subnetwork.this : local.ipv6_only ? "-" : s.gateway_address])
    SUBNETS                = format("(%s)", join(" ", [for s in data.google_compute_subnetwork.this : s.ip_cidr_range]))
    USER_NAME_ID           = google_secret_manager_secret.secret_weka_username.id
    ADMIN_PASSWORD_ID      = google_secret_manager_secret.secret_weka_password.id
    DEPLOYMENT_PASSWORD_ID = google_secret_manager_secret.weka_deployment_password.id
    TOKEN_ID               = var.get_weka_io_token == "" ? "" : google_secret_manager_secret.secret_token[0].id
    BUCKET                 = local.state_bucket
    STATE_OBJ_NAME         = local.state_object_name
    INSTALL_URL            = local.install_weka_url
    # Configuration for google_cloudfunctions2_function.cloud_internal_function may not refer to itself.
    # REPORT_URL = format("%s%s", google_cloudfunctions2_function.cloud_internal_function.service_config[0].uri, "?action=report")
    NICS_NUM                     = local.nics_number
    COMPUTE_MEMORY               = local.get_compute_memory
    DRIVE_CONTAINER_CORES_NUM    = var.containers_config_map[var.machine_type].drive
    COMPUTE_CONTAINER_CORES_NUM  = var.set_dedicated_fe_container ? var.containers_config_map[var.machine_type].compute : var.containers_config_map[var.machine_type].compute + 1
    FRONTEND_CONTAINER_CORES_NUM = var.set_dedicated_fe_container ? var.containers_config_map[var.machine_type].frontend : 0
    NVMES_NUM                    = local.effective_nvmes_number
    HOSTS_NUM                    = var.cluster_size
    NICS_NUM                     = local.nics_number
    CLUSTER_NAME                 = var.cluster_name
    PREFIX                       = var.prefix
    INSTALL_DPDK                 = var.install_cluster_dpdk
    PROTECTION_LEVEL             = var.protection_level
    STRIPE_WIDTH                 = var.stripe_width != -1 ? var.stripe_width : local.stripe_width
    HOTSPARE                     = var.hotspare
    SET_OBS                      = var.tiering_enable_obs_integration
    OBS_NAME                     = var.tiering_obs_name == "" ? "" : var.tiering_obs_name
    OBS_TIERING_SSD_PERCENT      = var.tiering_enable_ssd_percent
    TIERING_TARGET_SSD_RETENTION = var.tiering_obs_target_ssd_retention
    TIERING_START_DEMOTE         = var.tiering_obs_start_demote
    DISK_NAME                    = var.default_disk_name
    # for terminate
    LOAD_BALANCER_NAME = google_compute_region_backend_service.backend_service.name
    # for scale_up
    YUM_REPOSITORY_BASEOS_URL    = var.yum_repository_baseos_url
    YUM_REPOSITORY_APPSTREAM_URL = var.yum_repository_appstream_url
    BACKEND_TEMPLATE             = "projects/${var.project_id}/global/instanceTemplates/${google_compute_instance_template.this.name}"
    MODULE_VERSION               = local.module_version
    RESOURCE_POLICY              = local.placement_policy_self_link
    MAX_CONCURRENT_REPLACEMENTS  = var.max_concurrent_replacements
    # SMBW
    CREATE_CONFIG_FS = (var.smbw_enabled && var.smb_setup_protocol) || var.s3_setup_protocol
    # Weka proxy url
    PROXY_URL     = var.proxy_url
    WEKA_HOME_URL = var.weka_home_url
    # for report_weka_home
    WEKA_HOME_SECRET_ID           = var.weka_home_reporting_enabled ? "projects/${var.project_id}/secrets/${google_secret_manager_secret.weka_home[0].secret_id}" : ""
    PARTNER_ID                    = local.partner_solution_id
    CLIENTS_NAME                  = var.clients_number > 0 ? local.clients_name : ""
    DATA_SERVICES_NAME            = var.data_services_number > 0 ? local.data_services_name : ""
    NFS_PROTOCOL_GATEWAYS_NAME    = var.nfs_protocol_gateways_number > 0 ? local.gateways_name : ""
    SMB_PROTOCOL_GATEWAYS_NAME    = var.smb_protocol_gateways_number > 0 ? local.smb_gateways_name : ""
    S3_PROTOCOL_GATEWAYS_NAME     = var.s3_protocol_gateways_number > 0 ? local.s3_gateways_name : ""
    DOWN_BACKENDS_REMOVAL_TIMEOUT = var.debug_down_backends_removal_timeout
    BACKEND_LB_IP                 = local.backend_lb_ip
    TRACES_PER_FRONTEND           = var.traces_per_ionode
    # NFS vars
    NFS_GATEWAYS_NAME                 = var.nfs_setup_protocol ? local.gateways_name : ""
    NFS_STATE_OBJ_NAME                = var.nfs_setup_protocol ? local.nfs_state_object_name : ""
    NFS_GATEWAYS_TEMPLATE_NAME        = var.nfs_setup_protocol ? local.gateways_name : ""
    NFS_INTERFACE_GROUP_NAME          = var.nfs_interface_group_name
    NFS_SECONDARY_IPS_NUM             = var.nfs_protocol_gateway_secondary_ips_per_nic
    NFS_PROTOCOL_GATEWAY_FE_CORES_NUM = var.nfs_protocol_gateway_fe_cores_num
    NFS_PROTOCOL_GATEWAYS_NUM         = var.nfs_protocol_gateways_number
    NFS_DISK_SIZE                     = var.nfs_protocol_gateway_disk_size
    SMB_DISK_SIZE                     = var.smb_protocol_gateway_disk_size
    S3_DISK_SIZE                      = var.s3_protocol_gateway_disk_size
    SMB_PROTOCOL_GATEWAY_FE_CORES_NUM = var.smb_protocol_gateway_fe_cores_num
    S3_PROTOCOL_GATEWAY_FE_CORES_NUM  = var.s3_protocol_gateway_fe_cores_num
    SET_DEFAULT_FS                    = var.set_default_fs
    POST_CLUSTER_SETUP_SCRIPT         = var.post_cluster_setup_script
    CGROUPS_MODE                      = var.weka_cgroups_mode
    # data services vars
    DATA_SERVICES_DISK_SIZE    = var.data_services_weka_volume_size
    DATA_SERVICES_CGROUPS_MODE = var.data_services_weka_cgroups_mode
  }

  status_function_environment = {
    PROJECT                = var.project_id
    ZONE                   = var.zone
    BUCKET                 = local.state_bucket
    STATE_OBJ_NAME         = local.state_object_name
    NFS_STATE_OBJ_NAME     = var.nfs_setup_protocol ? local.nfs_state_object_name : ""
    INSTANCE_GROUP         = google_compute_instance_group.this.name
    NFS_INSTANCE_GROUP     = var.nfs_setup_protocol ? google_compute_instance_group.nfs[0].name : ""
    USER_NAME_ID           = google_secret_manager_secret.secret_weka_username.id
    ADMIN_PASSWORD_ID      = google_secret_manager_secret.secret_weka_password.id
    DEPLOYMENT_PASSWORD_ID = google_secret_manager_secret.weka_deployment_password.id
  }
  is_using_cloudfunctions = var.cloud_run_image_prefix == null
  internal_function_uri   = local.is_using_cloudfunctions ? google_cloudfunctions2_function.cloud_internal_function[0].service_config[0].uri : google_cloud_run_v2_service.cloud_internal[0].uri
  scaleup_function_uri    = local.is_using_cloudfunctions ? google_cloudfunctions2_function.scale_down_function[0].service_config[0].uri : google_cloud_run_v2_service.scale_down[0].uri
  status_function_uri     = local.is_using_cloudfunctions ? google_cloudfunctions2_function.status_function[0].service_config[0].uri : google_cloud_run_v2_service.status[0].uri

}

data "archive_file" "function_zip" {
  type        = "zip"
  output_path = local.function_zip_path
  excludes    = ["${path.module}/cloud-functions/cloud_functions_test.go"]
  source_dir  = "${path.module}/cloud-functions/"
}

# ================== function zip =======================
resource "google_storage_bucket_object" "cloud_functions_zip" {
  name       = "${var.prefix}-${var.cluster_name}-cloud-functions-${filemd5(local.function_zip_path)}.zip"
  bucket     = local.state_bucket
  source     = local.function_zip_path
  depends_on = [data.archive_file.function_zip, google_project_service.run_api, google_project_service.artifactregistry_api]
}


# ======================== deploy ============================
resource "google_cloudfunctions2_function" "cloud_internal_function" {
  count       = local.is_using_cloudfunctions ? 1 : 0
  name        = local.cloud_internal_function_name
  description = "deploy, fetch, resize, clusterize, clusterize finalization, join, join_finalization, join_nfs_finalization, terminate, transient, terminate_cluster, scale_up, tag_replacements functions"
  location    = lookup(var.cloud_functions_region_map, var.region, var.region)
  build_config {
    runtime         = "go126"
    entry_point     = "CloudInternal"
    worker_pool     = local.worker_pool_id
    service_account = var.cloud_functions_build_service_account
    source {
      storage_source {
        bucket = local.state_bucket
        object = google_storage_bucket_object.cloud_functions_zip.name
      }
    }
  }
  service_config {
    max_instance_count            = 20
    min_instance_count            = 1
    available_memory              = "256Mi"
    timeout_seconds               = 540
    vpc_connector                 = local.function_vpc_connector_id
    ingress_settings              = local.function_ingress_settings
    vpc_connector_egress_settings = local.function_vpc_connector_egress_settings
    direct_vpc_egress             = local.function_direct_vpc_egress
    dynamic "direct_vpc_network_interface" {
      for_each = local.function_direct_vpc_subnetworks
      content {
        network    = local.vpc_name
        subnetwork = direct_vpc_network_interface.value
      }
    }
    all_traffic_on_latest_revision = true
    service_account_email          = local.sa_email
    environment_variables          = local.cloud_internal_function_environment
  }
  labels = local.labels
  lifecycle {
    precondition {
      condition     = var.install_weka_url != "" || var.weka_version != ""
      error_message = "Please provide either 'install_weka_url' or 'weka_version' variables."
    }
  }
  depends_on = [module.network, module.worker_pool, module.shared_vpc_peering, module.peering, google_project_service.project_function_api, google_project_service.run_api, google_project_service.artifactregistry_api]
}

# IAM entry for all users to invoke the function
resource "google_cloudfunctions2_function_iam_member" "cloud_internal_invoker" {
  count          = local.is_using_cloudfunctions ? length(local.cloud_function_invoker_allowed_members) : 0
  location       = google_cloudfunctions2_function.cloud_internal_function[0].location
  cloud_function = google_cloudfunctions2_function.cloud_internal_function[0].name
  role           = "roles/cloudfunctions.invoker"
  member         = local.cloud_function_invoker_allowed_members[count.index]
}



# ======================== scale_down ============================
resource "google_cloudfunctions2_function" "scale_down_function" {
  count       = local.is_using_cloudfunctions ? 1 : 0
  name        = "${var.prefix}-${var.cluster_name}-scale-down"
  description = "scale cluster down"
  location    = lookup(var.cloud_functions_region_map, var.region, var.region)
  build_config {
    runtime         = "go126"
    entry_point     = "ScaleDown"
    worker_pool     = local.worker_pool_id
    service_account = var.cloud_functions_build_service_account
    source {
      storage_source {
        bucket = local.state_bucket
        object = google_storage_bucket_object.cloud_functions_zip.name
      }
    }
  }
  service_config {
    max_instance_count            = 3
    min_instance_count            = 1
    available_memory              = "256Mi"
    timeout_seconds               = 540
    vpc_connector                 = local.function_vpc_connector_id
    ingress_settings              = local.function_ingress_settings
    vpc_connector_egress_settings = local.function_vpc_connector_egress_settings
    direct_vpc_egress             = local.function_direct_vpc_egress
    dynamic "direct_vpc_network_interface" {
      for_each = local.function_direct_vpc_subnetworks
      content {
        network    = local.vpc_name
        subnetwork = direct_vpc_network_interface.value
      }
    }
    all_traffic_on_latest_revision = true
    service_account_email          = local.sa_email
  }
  labels     = local.labels
  depends_on = [module.network, module.worker_pool, module.shared_vpc_peering, google_project_service.project_function_api, google_project_service.run_api, google_project_service.artifactregistry_api]
}

# IAM entry for all users to invoke the function
resource "google_cloudfunctions2_function_iam_member" "weka_internal_invoker" {
  count          = local.is_using_cloudfunctions ? length(local.cloud_function_invoker_allowed_members) : 0
  location       = google_cloudfunctions2_function.cloud_internal_function[0].location
  cloud_function = google_cloudfunctions2_function.cloud_internal_function[0].name
  role           = "roles/cloudfunctions.invoker"
  member         = local.cloud_function_invoker_allowed_members[count.index]
}

# ======================== status ============================
resource "google_cloudfunctions2_function" "status_function" {
  count       = local.is_using_cloudfunctions ? 1 : 0
  name        = "${var.prefix}-${var.cluster_name}-status"
  description = "get cluster status"
  location    = lookup(var.cloud_functions_region_map, var.region, var.region)
  build_config {
    runtime         = "go126"
    entry_point     = "Status"
    worker_pool     = local.worker_pool_id
    service_account = var.cloud_functions_build_service_account
    source {
      storage_source {
        bucket = local.state_bucket
        object = google_storage_bucket_object.cloud_functions_zip.name
      }
    }
  }

  service_config {
    max_instance_count            = 3
    min_instance_count            = 1
    available_memory              = "256Mi"
    timeout_seconds               = 540
    vpc_connector                 = local.function_vpc_connector_id
    ingress_settings              = local.function_ingress_settings
    vpc_connector_egress_settings = local.function_vpc_connector_egress_settings
    direct_vpc_egress             = local.function_direct_vpc_egress
    dynamic "direct_vpc_network_interface" {
      for_each = local.function_direct_vpc_subnetworks
      content {
        network    = local.vpc_name
        subnetwork = direct_vpc_network_interface.value
      }
    }
    all_traffic_on_latest_revision = true
    service_account_email          = local.sa_email
    environment_variables          = local.status_function_environment
  }
  labels     = local.labels
  depends_on = [module.network, module.worker_pool, module.shared_vpc_peering, google_project_service.project_function_api, google_project_service.run_api, google_project_service.artifactregistry_api]
}

# IAM entry for all users to invoke the function
resource "google_cloudfunctions2_function_iam_member" "status_invoker" {
  count          = local.is_using_cloudfunctions ? length(local.cloud_function_invoker_allowed_members) : 0
  location       = google_cloudfunctions2_function.status_function[0].location
  cloud_function = google_cloudfunctions2_function.status_function[0].name
  role           = "roles/cloudfunctions.invoker"
  member         = local.cloud_function_invoker_allowed_members[count.index]
}
