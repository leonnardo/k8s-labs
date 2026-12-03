terraform {
  required_version = ">= 1.6.0"

  required_providers {
    incus = {
      source  = "lxc/incus"
      version = "~> 1.0"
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

provider "incus" {
  default_remote            = var.incus_remote_address != "" ? "target" : null
  accept_remote_certificate = true

  dynamic "remote" {
    for_each = var.incus_remote_address != "" ? [1] : []
    content {
      name    = "target"
      address = var.incus_remote_address
    }
  }
}
