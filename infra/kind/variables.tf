variable "clusters" {
  description = "Ordered list of kind cluster names. The first cluster uses the primary (k8s-labs) profile; remaining clusters use the peer profile."
  type        = list(string)
  default     = ["mgmt-01"]
}

variable "network_name" {
  description = "Docker bridge network shared by all kind clusters and the Zot OCI registry. Must match KIND_EXPERIMENTAL_DOCKER_NETWORK."
  type        = string
  default     = "k8s-labs"
}

variable "subnet" {
  description = "IPv4 CIDR of the shared Docker network."
  type        = string
  default     = "172.30.0.0/24"
}

variable "node_range" {
  description = "IPv4 range Docker hands out to node containers (lower half of subnet)."
  type        = string
  default     = "172.30.0.0/25"
}

variable "subnet_ipv6" {
  description = "IPv6 CIDR of the shared Docker network."
  type        = string
  default     = "fd00:172:30::/64"
}

variable "primary_lb_pool" {
  description = "Cilium LoadBalancer IP pool for the primary cluster."
  type        = string
  default     = "172.30.0.240/29"
}

variable "primary_ingress_ip" {
  description = "First LoadBalancer IP of the primary cluster's ingress Gateway."
  type        = string
  default     = "172.30.0.240"
}

variable "peer_lb_cidr" {
  description = "Supernet covering all peer cluster LoadBalancer pools."
  type        = string
  default     = "172.30.0.128/25"
}

variable "base_http_port" {
  description = "Host port mapped to the primary cluster's ingress Gateway (peers increment by 1)."
  type        = number
  default     = 8080
}

variable "registry_name" {
  description = "Container name of the shared Zot OCI registry and image cache."
  type        = string
  default     = "k8s-labs-registry"
}

variable "registry_port" {
  description = "Host port bound to the Zot OCI registry (5050 avoids macOS AirPlay on 5000)."
  type        = number
  default     = 5050
}

variable "zot_image" {
  description = "Container image for the shared Zot OCI registry."
  type        = string
  default     = "ghcr.io/project-zot/zot:latest"
}

variable "node_image" {
  description = "Optional kindest/node image override. Leave empty to use kind's default."
  type        = string
  default     = ""
}

variable "data_base_dir" {
  description = "Host directory where per-cluster persistent data directories are created."
  type        = string
  default     = "~/.local/share"
}
