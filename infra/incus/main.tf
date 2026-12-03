locals {
  default_schematic = "376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba"
  installer_image   = "factory.talos.dev/metal-installer/${var.talos_schematic != "" ? var.talos_schematic : local.default_schematic}:${var.talos_version}"

  # Flatten all control-plane and worker VMs across all configured clusters.
  all_vms = merge([
    for cluster_name, cfg in var.clusters : merge(
      {
        for node_name, node in cfg.control_planes : node_name => {
          cluster = cluster_name
          role    = "controlplane"
          ip      = node.ip
        }
      },
      {
        for node_name, node in cfg.workers : node_name => {
          cluster = cluster_name
          role    = "worker"
          ip      = node.ip
        }
      }
    )
  ]...)
}

resource "incus_instance" "vm" {
  for_each = local.all_vms

  name  = each.key
  type  = "virtual-machine"
  image = var.talos_vm_image != "" ? var.talos_vm_image : null

  config = {
    "limits.cpu"          = tostring(var.vm_cpu)
    "limits.memory"       = var.vm_memory
    "security.secureboot" = "false"
    "boot.autostart"      = "true"
  }

  # Boot priority 10 on the root disk + 5 on the ISO ensures the VM boots the
  # Talos ISO while the root disk is empty, then boots from the installed disk
  # automatically after Talos writes itself to /dev/sda and reboots.
  # When talos_vm_image is set, the root disk already contains Talos and the
  # ISO device is omitted.
  device {
    name = "root"
    type = "disk"
    properties = {
      path            = "/"
      pool            = var.incus_storage_pool
      size            = var.vm_disk
      "boot.priority" = "10"
    }
  }

  dynamic "device" {
    for_each = var.talos_vm_image == "" ? [1] : []
    content {
      name = "talos-iso"
      type = "disk"
      properties = {
        pool            = var.incus_storage_pool
        source          = var.talos_iso_volume
        "boot.priority" = "5"
      }
    }
  }

  device {
    name = "eth0"
    type = "nic"
    properties = {
      network        = var.incus_network
      "ipv4.address" = each.value.ip
    }
  }
}

module "talos_cluster" {
  for_each = var.clusters
  source   = "../modules/talos-cluster"

  cluster_name               = each.key
  cluster_endpoint           = "https://${each.value.control_planes[sort(keys(each.value.control_planes))[0]].ip}:6443"
  control_planes             = each.value.control_planes
  workers                    = each.value.workers
  talos_version              = var.talos_version
  installer_image            = local.installer_image
  install_disk               = "/dev/sda"
  install_enabled            = var.talos_vm_image == ""
  registry_mirror_url        = var.registry_mirror_url
  cert_sans                  = each.value.cert_sans
  kubeconfig_path            = abspath("${path.module}/kubeconfig-${each.key}.yaml")
  kubeconfig_server_override = each.value.kubeconfig_server_override

  depends_on = [incus_instance.vm]
}
