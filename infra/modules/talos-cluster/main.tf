locals {
  cp_names     = sort(keys(var.control_planes))
  bootstrap_cp = var.control_planes[local.cp_names[0]]

  # Native Talos v1.14+ multi-document strategic merge patches.
  common_patches = concat(
    [
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "UnattendedInstallConfig"
        installer = {
          image = var.installer_image
        }
        provisioning = {
          diskSelector = {
            match = "disk.dev_path == \"${var.install_disk}\""
          }
        }
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeletConfig"
        extraArgs = {
          rotate-server-certificates = "true"
        }
      }),
    ],
    length(var.cert_sans) > 0 ? [
      yamlencode({
        machine = {
          certSANs = var.cert_sans
        }
      }),
    ] : [],
  )

  controlplane_patches = concat(
    local.common_patches,
    [
      # Disable Flannel CNI and kube-proxy so Cilium owns both.
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeFlannelCNIConfig"
        "$patch"   = "delete"
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeProxyConfig"
        enabled    = false
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeControllerManagerConfig"
        extraArgs = {
          bind-address = "0.0.0.0"
        }
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeSchedulerConfig"
        extraArgs = {
          bind-address = "0.0.0.0"
        }
      }),
    ],
    length(var.cert_sans) > 0 ? [
      yamlencode({
        apiVersion    = "v1alpha1"
        kind          = "KubeAPIServerConfig"
        certExtraSANs = var.cert_sans
      }),
    ] : [],
    length(var.workers) == 0 ? [
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeNodeConfig"
        taints = {
          "node-role.kubernetes.io/control-plane" = {
            "$patch" = "delete"
          }
        }
      }),
    ] : [],
  )
}

resource "talos_machine_secrets" "this" {
  talos_version = var.talos_version
}

data "talos_machine_configuration" "controlplane" {
  for_each = var.control_planes

  cluster_name     = var.cluster_name
  cluster_endpoint = var.cluster_endpoint
  machine_type     = "controlplane"
  machine_secrets  = talos_machine_secrets.this.machine_secrets
  talos_version    = var.talos_version

  config_patches = concat(
    local.controlplane_patches,
    [
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "HostnameConfig"
        auto       = "off"
        hostname   = each.key
      }),
    ],
  )
}

data "talos_machine_configuration" "worker" {
  for_each = var.workers

  cluster_name     = var.cluster_name
  cluster_endpoint = var.cluster_endpoint
  machine_type     = "worker"
  machine_secrets  = talos_machine_secrets.this.machine_secrets
  talos_version    = var.talos_version

  config_patches = concat(
    local.common_patches,
    [
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "HostnameConfig"
        auto       = "off"
        hostname   = each.key
      }),
    ],
  )
}

resource "talos_machine_configuration_apply" "controlplane" {
  for_each = var.control_planes

  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = data.talos_machine_configuration.controlplane[each.key].machine_configuration
  node                        = each.value.ip
  endpoint                    = coalesce(each.value.endpoint, each.value.ip)
}

resource "talos_machine_configuration_apply" "worker" {
  for_each = var.workers

  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = data.talos_machine_configuration.worker[each.key].machine_configuration
  node                        = each.value.ip
  endpoint                    = coalesce(each.value.endpoint, each.value.ip)
}

resource "talos_machine_bootstrap" "this" {
  client_configuration = talos_machine_secrets.this.client_configuration
  node                 = local.bootstrap_cp.ip
  endpoint             = coalesce(local.bootstrap_cp.endpoint, local.bootstrap_cp.ip)

  depends_on = [talos_machine_configuration_apply.controlplane]
}

resource "talos_cluster_kubeconfig" "this" {
  client_configuration = talos_machine_secrets.this.client_configuration
  node                 = local.bootstrap_cp.ip
  endpoint             = coalesce(local.bootstrap_cp.endpoint, local.bootstrap_cp.ip)

  depends_on = [talos_machine_bootstrap.this]
}

locals {
  rendered_kubeconfig = (
    var.kubeconfig_server_override != ""
    ? replace(talos_cluster_kubeconfig.this.kubeconfig_raw, var.cluster_endpoint, var.kubeconfig_server_override)
    : talos_cluster_kubeconfig.this.kubeconfig_raw
  )
}

resource "local_sensitive_file" "kubeconfig" {
  filename        = var.kubeconfig_path
  content         = local.rendered_kubeconfig
  file_permission = "0600"
}
