locals {
  cp_names     = sort(keys(var.control_planes))
  bootstrap_cp = var.control_planes[local.cp_names[0]]
  node_count   = length(var.control_planes) + length(var.workers)

  # Native Talos v1.14+ multi-document strategic merge patches.
  common_patches = concat(
    var.install_enabled ? [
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
    ] : [],
    [
      # Talos v1.14 defaults to sandboxed PID/mount namespaces (workloadIsolation: true),
      # which breaks node-exporter and otel-agent host mounts.
      yamlencode({
        apiVersion        = "v1alpha1"
        kind              = "SecurityProfileConfig"
        workloadIsolation = false
      }),
      # Required for Spegel P2P OCI mirror (keep unpacked layers) and non-root device ownership.
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "CRICustomizationConfig"
        name       = "containerd"
        content    = <<-EOT
          [plugins."io.containerd.cri.v1.images"]
            discard_unpacked_layers = false
          [plugins."io.containerd.cri.v1.runtime"]
            device_ownership_from_security_context = true
        EOT
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeletConfig"
        config = {
          crashLoopBackOff = {
            maxContainerRestartPeriod = "60s"
          }
          imageMaximumGCAge               = "168h"
          maxParallelImagePulls           = 8
          serializeImagePulls             = false
          shutdownGracePeriod             = "90s"
          shutdownGracePeriodCriticalPods = "60s"
        }
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "SysctlConfig"
        params = {
          "fs.inotify.max_user_watches"        = "1048576"
          "fs.inotify.max_user_instances"      = "8192"
          "net.core.rmem_max"                  = "7500000"
          "net.core.wmem_max"                  = "7500000"
          "net.ipv4.neigh.default.gc_thresh1"  = "4096"
          "net.ipv4.neigh.default.gc_thresh2"  = "8192"
          "net.ipv4.neigh.default.gc_thresh3"  = "16384"
          "net.ipv4.tcp_slow_start_after_idle" = "0"
          "user.max_user_namespaces"           = "11255"
        }
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "FilesystemTrimConfig"
        interval   = "168h0m0s"
      }),
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "FilesystemScrubConfig"
        interval   = "168h0m0s"
      }),
    ],
    local.node_count > 1 ? [
      # Spegel's libp2p DHT requires >= 2 nodes in the cluster to bootstrap its
      # routing table, so only label multi-node Talos clusters for Spegel.
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeNodeConfig"
        labels = {
          "k8s-labs.io/spegel" = "true"
        }
      }),
    ] : [],
    var.registry_mirror_url != "" ? [
      for registry in var.registry_mirror_registries : yamlencode({
        apiVersion   = "v1alpha1"
        kind         = "RegistryMirrorConfig"
        name         = registry
        skipFallback = false
        endpoints = [
          {
            url          = var.registry_mirror_url
            overridePath = false
          },
        ]
      })
    ] : [],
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
      # Expose etcd metrics on all interfaces so Prometheus can scrape etcd on Talos just like on kind.
      yamlencode({
        cluster = {
          etcd = {
            extraArgs = {
              listen-metrics-urls = "http://0.0.0.0:2381"
            }
          }
        }
      }),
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
      yamlencode(merge(
        {
          apiVersion = "v1alpha1"
          kind       = "KubeAPIServerConfig"
          extraArgs = {
            "enable-aggregator-routing" = "true"
          }
        },
        length(var.cert_sans) > 0 ? {
          certExtraSANs = var.cert_sans
        } : {},
      )),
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
        config = {
          profiles = [
            {
              schedulerName = "default-scheduler"
              pluginConfig = [
                {
                  name = "PodTopologySpread"
                  args = {
                    defaultingType = "List"
                    defaultConstraints = [
                      {
                        maxSkew           = 1
                        topologyKey       = "kubernetes.io/hostname"
                        whenUnsatisfiable = "ScheduleAnyway"
                      },
                    ]
                  }
                },
              ]
            },
          ]
        }
      }),
    ],
    length(var.workers) == 0 ? [
      yamlencode({
        apiVersion = "v1alpha1"
        kind       = "KubeNodeConfig"
        labels = {
          "node.kubernetes.io/exclude-from-external-load-balancers" = {
            "$patch" = "delete"
          }
        }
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
