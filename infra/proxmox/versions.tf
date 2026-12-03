terraform {
  required_version = ">= 1.9"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.115.0"
    }
    talos = {
      source  = "siderolabs/talos"
      version = ">= 0.7.0"
    }
    local = {
      source  = "hashicorp/local"
      version = ">= 2.5.0"
    }
  }
}

# Token comes from the environment:
#   PROXMOX_VE_API_TOKEN="<token id>=<secret>"
provider "proxmox" {
  endpoint = var.pve_endpoint
  insecure = var.pve_insecure
}
