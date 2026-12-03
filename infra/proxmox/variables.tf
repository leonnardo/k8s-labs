variable "pve_endpoint" {
  description = "Proxmox VE API URL."
  type        = string
  default     = "https://10.0.10.4:8006/"
}

variable "pve_insecure" {
  description = "Skip TLS verification for the Proxmox VE API endpoint."
  type        = bool
  default     = true
}

variable "pve_node" {
  description = "Target Proxmox node name."
  type        = string
  default     = "one"
}

variable "pve_image_datastore" {
  description = "Proxmox datastore for downloaded Talos images (must support 'import' content type)."
  type        = string
  default     = "local"
}

variable "pve_vm_datastore" {
  description = "Proxmox datastore for VM disks and cloud-init drives."
  type        = string
  default     = "local-lvm"
}

variable "network" {
  description = "LAN bridge and static IPv4 settings for Talos VMs."
  type = object({
    bridge  = string
    prefix  = number
    gateway = string
    dns     = list(string)
  })
  default = {
    bridge  = "vmbr0"
    prefix  = 24
    gateway = "10.0.10.1"
    dns     = ["10.0.10.1"]
  }
}

variable "talos_version" {
  description = "Talos Linux version."
  type        = string
  default     = "v1.14.7"
}

variable "talos_schematic" {
  description = "Optional Talos Image Factory schematic ID."
  type        = string
  default     = ""
}

variable "vm_cpu" {
  description = "vCPU cores per Talos VM (cpu=host)."
  type        = number
  default     = 6
}

variable "vm_memory" {
  description = "Fixed RAM in MiB per Talos VM (no ballooning)."
  type        = number
  default     = 8192
}

variable "vm_disk" {
  description = "Root disk size in GiB per Talos VM."
  type        = number
  default     = 30
}

variable "clusters" {
  description = "Map of clusters to provision on Proxmox."
  type = map(object({
    profile                    = optional(string, "peer")
    lb_pool                    = string
    ingress_domain             = optional(string)
    cert_sans                  = optional(list(string), [])
    kubeconfig_server_override = optional(string, "")
    control_planes = map(object({
      ip       = string
      endpoint = optional(string)
      vmid     = optional(number)
    }))
    workers = optional(map(object({
      ip       = string
      endpoint = optional(string)
      vmid     = optional(number)
    })), {})
  }))
  default = {
    pve-mgmt-01 = {
      profile = "peer"
      lb_pool = "10.0.10.80/29"
      control_planes = {
        pve-mgmt-01 = { ip = "10.0.10.50" }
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
  default     = "10.0.0.0/11"
}

variable "registry_mirror_url" {
  description = "Optional pull-through OCI mirror URL (e.g. http://10.20.0.10:5000)."
  type        = string
  default     = ""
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
