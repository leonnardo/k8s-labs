variable "incus_remote_address" {
  description = "Incus API endpoint: empty for local default socket, unix path (e.g. /tmp/beach-incus.sock), or https://<host>:8443."
  type        = string
  default     = ""
}

variable "incus_network" {
  description = "Managed Incus bridge network to attach VMs to."
  type        = string
  default     = "incusbr0"
}

variable "incus_storage_pool" {
  description = "Incus storage pool for VM root disks and the Talos ISO volume."
  type        = string
  default     = "default"
}

variable "talos_version" {
  description = "Talos Linux version."
  type        = string
  default     = "v1.14.7"
}

variable "talos_schematic" {
  description = "Optional Talos Image Factory schematic ID. Leave empty to use ghcr.io/siderolabs/installer directly."
  type        = string
  default     = ""
}

variable "talos_iso_volume" {
  description = "Name of the custom ISO volume in incus_storage_pool containing the Talos metal-amd64.iso."
  type        = string
  default     = "talos-v1-14-7"
}

variable "talos_vm_image" {
  description = "Optional pre-imported Incus VM image alias/fingerprint containing a pre-installed Talos disk image (skips ISO boot, installer pull, and reboot)."
  type        = string
  default     = ""
}

variable "registry_mirror_url" {
  description = "Optional pull-through OCI mirror URL on the Incus/LAN network (e.g. http://10.20.0.10:5000)."
  type        = string
  default     = ""
}

variable "vm_cpu" {
  description = "vCPUs per Talos VM (6 recommended for primary cluster running Istio + observability)."
  type        = number
  default     = 6
}

variable "vm_memory" {
  description = "RAM per Talos VM."
  type        = string
  default     = "8GiB"
}

variable "vm_disk" {
  description = "Root disk size per Talos VM."
  type        = string
  default     = "30GiB"
}

variable "clusters" {
  description = "Map of clusters to provision on Incus."
  type = map(object({
    profile                    = optional(string, "primary")
    lb_pool                    = string
    ingress_domain             = optional(string)
    cert_sans                  = optional(list(string), [])
    kubeconfig_server_override = optional(string, "")
    control_planes = map(object({
      ip       = string
      endpoint = optional(string)
    }))
    workers = optional(map(object({
      ip       = string
      endpoint = optional(string)
    })), {})
  }))
  default = {
    beach-mgmt-01 = {
      profile = "primary"
      lb_pool = "10.20.0.240/29"
      control_planes = {
        beach-mgmt-01 = { ip = "10.20.0.201" }
      }
    }
    beach-mgmt-02 = {
      profile = "peer"
      lb_pool = "10.20.0.192/29"
      control_planes = {
        beach-mgmt-02 = { ip = "10.20.0.202" }
      }
    }
  }
}

variable "primary_ingress_ip" {
  description = "First LoadBalancer IP of the primary cluster's ingress Gateway."
  type        = string
  default     = "10.20.0.240"
}

variable "peer_lb_cidr" {
  description = "Supernet covering LoadBalancer pools across peered clusters."
  type        = string
  default     = "10.20.0.192/26"
}

variable "sync_kind" {
  description = "Flux sync source kind (GitRepository or OCIRepository)."
  type        = string
  default     = "GitRepository"
}

variable "sync_url" {
  description = "Git or OCI repository URL Flux syncs from."
  type        = string
  default     = "https://github.com/leonnardo/k8s-labs.git"
}

variable "sync_ref" {
  description = "Git ref (e.g. refs/heads/main) or OCI tag Flux tracks."
  type        = string
  default     = "refs/heads/main"
}

variable "sync_insecure" {
  description = "Allow plain HTTP for OCIRepository sync."
  type        = bool
  default     = false
}
