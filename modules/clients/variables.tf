variable "project_id" {
  type        = string
  description = "project name"
}

variable "region" {
  type        = string
  description = "region name"
}

variable "zone" {
  type        = string
  description = "zone name"
}

variable "assign_public_ip" {
  type        = bool
  default     = true
  description = "Determines whether to assign public ip."
}

variable "subnets_list" {
  type        = list(string)
  description = "list of subnet names"
}

variable "yum_repository_baseos_url" {
  type        = string
  description = "URL of the AppStream repository for baseos. Leave blank to use the default repositories."
  default     = ""
}

variable "yum_repository_appstream_url" {
  type        = string
  description = "URL of the AppStream repository for appstream. Leave blank to use the default repositories."
  default     = ""
}

variable "machine_type" {
  type        = string
  description = "weka cluster clients machines type"
}

variable "sa_email" {
  type        = string
  description = "service account email"
}

variable "clients_number" {
  type    = string
  default = "Number of clients"
}

variable "source_image_id" {
  type        = string
  description = "os of image"
  default     = "rocky-linux-8-v20261110"
}

variable "frontend_container_cores_num" {
  type        = number
  description = "Number of frontend cores to use on client instances, this number will reflect on number of NICs attached to instance, as each weka core requires dedicated NIC"
  default     = 1
}

variable "clients_use_dpdk" {
  type        = bool
  default     = true
  description = "Mount weka clients in DPDK mode"
}

variable "backend_lb_ip" {
  type        = string
  description = "The backend load balancer ip address."
}

variable "clients_name" {
  type        = string
  description = "Prefix clients name."
}

variable "vm_username" {
  type        = string
  description = "The user name for logging in to the virtual machines."
  default     = "weka"
}

variable "ssh_public_key" {
  type        = string
  description = "Ssh public key to pass to vms."
}

variable "instance_config_overrides" {
  type = map(object({
    dpdk_base_memory_mb = optional(number, 0)
    host_maintenance    = optional(string, "MIGRATE")
  }))
  description = "Maps the number of objects and memory size per machine type."
  default = {
    n2-standard-32 = {
      dpdk_base_memory_mb = 32
    },
    c2d-standard-32 = {
      dpdk_base_memory_mb = 32
    },
    c2d-standard-56 = {
      dpdk_base_memory_mb = 32
    },
    c2d-standard-112 = {
      dpdk_base_memory_mb = 32
    },
    n2-standard-48 = {
      dpdk_base_memory_mb = 32
    },
    n2-standard-80 = {
      dpdk_base_memory_mb = 32
    },
    n2-standard-96 = {
      dpdk_base_memory_mb = 32
    },
    n2-standard-128 = {
      dpdk_base_memory_mb = 32
    },
    n2d-standard-32 = {
      dpdk_base_memory_mb = 32
    },
    n2d-standard-64 = {
      dpdk_base_memory_mb = 32
    },
    n2d-highmem-32 = {
      dpdk_base_memory_mb = 32
    },
    n2d-highmem-64 = {
      dpdk_base_memory_mb = 32
    },
    n2-highmem-32 = {
      dpdk_base_memory_mb = 32
    },
    c2d-highmem-56 = {
      dpdk_base_memory_mb = 32
    },
    a2-highgpu-1g = {
      host_maintenance = "TERMINATE"
    },
    a2-highgpu-2g = {
      host_maintenance    = "TERMINATE"
      dpdk_base_memory_mb = 32
    },
    a2-highgpu-4g = {
      host_maintenance    = "TERMINATE"
      dpdk_base_memory_mb = 32
    },
    a2-highgpu-8g = {
      host_maintenance    = "TERMINATE"
      dpdk_base_memory_mb = 32
    },
    a2-megagpu-16g = {
      host_maintenance    = "TERMINATE"
      dpdk_base_memory_mb = 32
    }
  }
}

variable "network_project_id" {
  type        = string
  default     = ""
  description = "Network project id"
}

variable "nic_type" {
  type        = string
  default     = null
  description = "The type of vNIC. Possible values: GVNIC, VIRTIO_NET."
}

variable "custom_data" {
  type        = string
  description = "Custom data to pass to the instances"
  default     = ""
}

variable "labels_map" {
  type        = map(string)
  default     = {}
  description = "A map of labels to assign the same metadata to all resources in the environment. Format: key:value."
}

variable "root_volume_size" {
  type        = number
  description = "The client's root volume size in GB"
  default     = null
}

variable "weka_cgroups_mode" {
  type        = string
  description = "Weka cgroups mode, valid values are 'auto' and 'force_v2'"
  default     = "auto"
  validation {
    condition     = var.weka_cgroups_mode == "auto" || var.weka_cgroups_mode == "force_v2"
    error_message = "Allowed weka_cgroups_mode values: [\"auto\", \"force_v2\"]."
  }
}

variable "placement_policies" {
  type        = list(string)
  default     = []
  description = "Self links of the placement resource policies to attach to the instances. GCP supports at most one policy per instance."
}

variable "reservation_consume_type" {
  type        = string
  default     = null
  description = "Reservation affinity consume type of the instances: NO_RESERVATION, ANY_RESERVATION or SPECIFIC_RESERVATION. Leave null to omit the reservation affinity, which keeps the GCP default of consuming any matching reservation."
}

variable "reservation_name" {
  type        = string
  default     = null
  description = "Name of the reservation the instances consume when reservation_consume_type is SPECIFIC_RESERVATION. A reservation owned by another project and shared with this one is named projects/<owner-project-id>/reservations/<reservation-name>. It only accepts instances whose machine type, min CPU platform, GPUs and local SSDs match it exactly. Leave null to give the instances no reservation affinity."
}

variable "ip_stack_type" {
  type        = string
  default     = "IPV4_ONLY"
  description = "IP stack of the WEKA subnets and instance NICs. IPV4_IPV6 is dual-stack with internal IPv6 only; WEKA itself still uses IPv4."
}

variable "module_version" {
  type        = string
  description = "Release of the terraform-gcp-weka module that created the instance, reported to WEKA Home."
  default     = ""
}
