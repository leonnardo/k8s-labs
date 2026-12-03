locals {
  default_schematic = "376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba"
  schematic         = var.talos_schematic != "" ? var.talos_schematic : local.default_schematic
  installer_image   = "factory.talos.dev/nocloud-installer/${local.schematic}:${var.talos_version}"
  nocloud_image_url = "https://factory.talos.dev/image/${local.schematic}/${var.talos_version}/nocloud-amd64.qcow2"

  # Flatten all control-plane and worker VMs across all configured clusters.
  all_vms = merge([
    for cluster_name, cfg in var.clusters : merge(
      {
        for node_name, node in cfg.control_planes : node_name => {
          cluster = cluster_name
          role    = "controlplane"
          ip      = node.ip
          vmid    = node.vmid
        }
      },
      {
        for node_name, node in cfg.workers : node_name => {
          cluster = cluster_name
          role    = "worker"
          ip      = node.ip
          vmid    = node.vmid
        }
      }
    )
  ]...)
}

data "proxmox_virtual_environment_vms" "all" {}
data "proxmox_virtual_environment_containers" "all" {}

locals {
  taken_vmids = merge(
    { for c in data.proxmox_virtual_environment_containers.all.containers : tostring(c.vm_id) => "lxc ${c.name}" },
    { for v in data.proxmox_virtual_environment_vms.all.vms : tostring(v.vm_id) => v.name },
  )
}

resource "proxmox_download_file" "talos" {
  node_name           = var.pve_node
  datastore_id        = var.pve_image_datastore
  content_type        = "import"
  url                 = local.nocloud_image_url
  file_name           = "talos-${var.talos_version}-nocloud-amd64.qcow2"
  overwrite_unmanaged = true
}

resource "proxmox_virtual_environment_vm" "vm" {
  for_each = local.all_vms

  node_name       = var.pve_node
  vm_id           = each.value.vmid
  name            = each.key
  tags            = ["k8s-labs", "talos"]
  description     = "Talos Linux Kubernetes lab node (k8s-labs)"
  on_boot         = true
  machine         = "q35"
  scsi_hardware   = "virtio-scsi-single"
  stop_on_destroy = true

  agent {
    enabled = false
  }

  cpu {
    type  = "host"
    cores = var.vm_cpu
  }

  # Fixed memory without ballooning so kubelet sees full RAM capacity on boot.
  memory {
    dedicated = var.vm_memory
    floating  = var.vm_memory
  }

  disk {
    datastore_id = var.pve_vm_datastore
    import_from  = proxmox_download_file.talos.id
    interface    = "scsi0"
    size         = var.vm_disk
    iothread     = true
    discard      = "on"
    ssd          = true
  }

  network_device {
    bridge = var.network.bridge
  }

  serial_device {}

  vga {
    type = "serial0"
  }

  operating_system {
    type = "l26"
  }

  # Static IP via Proxmox NoCloud drive so Talos boots straight into
  # maintenance mode on the target IP without user-data cloud-config.
  initialization {
    datastore_id = var.pve_vm_datastore

    ip_config {
      ipv4 {
        address = "${each.value.ip}/${var.network.prefix}"
        gateway = var.network.gateway
      }
    }

    dns {
      servers = var.network.dns
    }
  }

  lifecycle {
    ignore_changes = [disk[0].import_from]

    precondition {
      condition     = each.value.vmid == null || try(local.taken_vmids[tostring(each.value.vmid)], each.key) == each.key
      error_message = "vmid ${coalesce(each.value.vmid, 0)} is already used by ${try(local.taken_vmids[tostring(each.value.vmid)], "")}."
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
  install_enabled            = false
  registry_mirror_url        = var.registry_mirror_url
  cert_sans                  = each.value.cert_sans
  kubeconfig_path            = abspath("${path.module}/kubeconfig-${each.key}.yaml")
  kubeconfig_server_override = each.value.kubeconfig_server_override

  depends_on = [proxmox_virtual_environment_vm.vm]
}
