output "clusters" {
  description = "Ordered list of provisioned clusters conforming to the Stage 0 -> Stage 1 bootstrap contract."
  value = [
    for name in var.clusters : {
      name               = name
      profile            = local.cluster_specs[name].profile
      network_name       = name
      context            = "kind-${name}"
      kubeconfig         = ""
      api_server         = local.cluster_specs[name].api_server
      lb_pool            = local.cluster_specs[name].lb_pool
      peer_lb_cidr       = var.peer_lb_cidr
      primary_ingress_ip = var.primary_ingress_ip
      ingress_domain     = "localhost"
      storage_class      = "local-path"
      cilium_values_file = ""
      sync = {
        kind     = "OCIRepository"
        url      = "oci://${var.registry_name}:5000/k8s-labs"
        ref      = "latest"
        insecure = true
      }
    }
  ]
  depends_on = [kind_cluster.this]
}

output "registry_artifact" {
  description = "Host-reachable OCI artifact URL for `flux push artifact`."
  value       = "oci://localhost:${var.registry_port}/k8s-labs:latest"
}
