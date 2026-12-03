variable "cluster_name" {
  description = "Name of the Talos Kubernetes cluster."
  type        = string
}

variable "cluster_endpoint" {
  description = "Kubernetes API server URL advertised to nodes and peer clusters (e.g. https://10.20.0.201:6443)."
  type        = string
}

variable "control_planes" {
  description = "Map of control-plane nodes: key is hostname, ip is node IP, optional endpoint overrides the Talos API address used by Terraform."
  type = map(object({
    ip       = string
    endpoint = optional(string)
  }))
}

variable "workers" {
  description = "Optional map of worker nodes. When empty, workloads are allowed to schedule on control-plane nodes."
  type = map(object({
    ip       = string
    endpoint = optional(string)
  }))
  default = {}
}

variable "talos_version" {
  description = "Talos Linux version for machine config generation and installer image."
  type        = string
  default     = "v1.14.7"
}

variable "installer_image" {
  description = "Talos metal-installer image from factory.talos.dev."
  type        = string
  default     = "factory.talos.dev/metal-installer/376567988ad370138ad8b2698212367b8edcb69b5fd68c80be1f2ec7d603b4ba:v1.14.7"
}

variable "install_disk" {
  description = "Disk device inside the VM where Talos installs itself."
  type        = string
  default     = "/dev/sda"
}

variable "cert_sans" {
  description = "Additional SANs added to the Kubernetes API server certificate."
  type        = list(string)
  default     = []
}

variable "kubeconfig_path" {
  description = "Local filesystem path where the cluster kubeconfig will be written."
  type        = string
}

variable "kubeconfig_server_override" {
  description = "Optional API server URL written into the local kubeconfig (useful when connecting via SSH tunnel)."
  type        = string
  default     = ""
}

variable "install_enabled" {
  description = "Emit UnattendedInstallConfig to install Talos onto install_disk (set false when booting a pre-baked disk image)."
  type        = bool
  default     = true
}

variable "registry_mirror_url" {
  description = "Optional pull-through OCI mirror URL (e.g. http://10.20.0.10:5000) configured via RegistryMirrorConfig."
  type        = string
  default     = ""
}

variable "registry_mirror_registries" {
  description = "Upstream registries routed through registry_mirror_url when set."
  type        = list(string)
  default     = ["docker.io", "ghcr.io", "quay.io", "registry.k8s.io"]
}
