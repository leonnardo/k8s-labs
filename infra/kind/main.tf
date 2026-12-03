locals {
  repo_root     = abspath("${path.module}/../..")
  certs_dir     = "${local.repo_root}/bootstrap/certs.d"
  zot_config    = "${local.repo_root}/bootstrap/zot-config.json"
  data_base_dir = pathexpand(var.data_base_dir)

  # Derive per-cluster topology (profile, host port, non-overlapping /29 LB pool)
  # from the ordered var.clusters list.
  cluster_specs = {
    for idx, name in var.clusters : name => {
      index      = idx
      name       = name
      profile    = idx == 0 ? "primary" : "peer"
      http_port  = var.base_http_port + idx
      lb_pool    = idx == 0 ? var.primary_lb_pool : cidrsubnet(var.peer_lb_cidr, 4, idx - 1)
      data_dir   = "${local.data_base_dir}/${name}"
      api_server = "https://${name}-control-plane:6443"
    }
  }
}

resource "docker_network" "lab" {
  name = var.network_name
  ipv6 = true

  ipam_config {
    subnet   = var.subnet
    ip_range = var.node_range
  }

  ipam_config {
    subnet = var.subnet_ipv6
  }

  options = {
    "com.docker.network.bridge.enable_ip_masquerade" = "true"
  }
}

resource "docker_volume" "registry" {
  name = "${var.registry_name}-zot"
}

resource "docker_image" "zot" {
  name         = var.zot_image
  keep_locally = true
}

resource "docker_container" "registry" {
  name    = var.registry_name
  image   = docker_image.zot.image_id
  restart = "always"

  networks_advanced {
    name = docker_network.lab.name
  }

  ports {
    internal = 5000
    external = var.registry_port
    ip       = "127.0.0.1"
  }

  volumes {
    host_path      = local.zot_config
    container_path = "/etc/zot/config.json"
    read_only      = true
  }

  volumes {
    volume_name    = docker_volume.registry.name
    container_path = "/var/lib/registry"
  }
}

resource "terraform_data" "data_dirs" {
  for_each = local.cluster_specs

  input = each.value.data_dir

  provisioner "local-exec" {
    command = "mkdir -p '${each.value.data_dir}/prometheus' '${each.value.data_dir}/loki' '${each.value.data_dir}/tempo'"
  }
}

# Note: kind attaches nodes to the network named by the
# KIND_EXPERIMENTAL_DOCKER_NETWORK environment variable (set by the Makefile).
resource "kind_cluster" "this" {
  for_each = local.cluster_specs

  name           = each.value.name
  node_image     = var.node_image != "" ? var.node_image : null
  wait_for_ready = false

  kind_config {
    kind        = "Cluster"
    api_version = "kind.x-k8s.io/v1alpha4"

    networking {
      disable_default_cni = true
      kube_proxy_mode     = "none"
    }

    containerd_config_patches = [
      <<-EOT
        [plugins."io.containerd.grpc.v1.cri".registry]
          config_path = "/etc/containerd/certs.d"
      EOT
    ]

    node {
      role = "control-plane"

      extra_port_mappings {
        container_port = 30080
        host_port      = each.value.http_port
        listen_address = "127.0.0.1"
      }

      extra_mounts {
        host_path      = each.value.data_dir
        container_path = "/var/lib/kubelet/local-path-provisioner"
      }

      extra_mounts {
        host_path      = local.certs_dir
        container_path = "/etc/containerd/certs.d"
        read_only      = true
      }

      kubeadm_config_patches = [
        <<-EOT
          apiVersion: kubeadm.k8s.io/v1beta4
          kind: ClusterConfiguration
          controllerManager:
            extraArgs:
              - name: bind-address
                value: 0.0.0.0
          scheduler:
            extraArgs:
              - name: bind-address
                value: 0.0.0.0
          etcd:
            local:
              extraArgs:
                - name: listen-metrics-urls
                  value: http://0.0.0.0:2381
        EOT
      ]
    }
  }

  depends_on = [
    docker_network.lab,
    docker_container.registry,
    terraform_data.data_dirs,
  ]
}
