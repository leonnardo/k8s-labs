output "clusters" {
  description = "Ordered list of provisioned Talos-on-Proxmox clusters conforming to the Stage 0 -> Stage 1 bootstrap contract."
  value = [
    for name in sort(keys(var.clusters)) : {
      name               = name
      profile            = var.clusters[name].profile
      network_name       = name
      context            = module.talos_cluster[name].context
      kubeconfig         = module.talos_cluster[name].kubeconfig_path
      api_server         = module.talos_cluster[name].api_server
      lb_pool            = var.clusters[name].lb_pool
      peer_lb_cidr       = var.peer_lb_cidr
      primary_ingress_ip = var.primary_ingress_ip
      ingress_domain     = coalesce(var.clusters[name].ingress_domain, "${cidrhost(var.clusters[name].lb_pool, 0)}.nip.io")
      storage_class      = "local-path"
      cilium_values_file = "bootstrap/cilium-talos.yaml"
      sync = {
        kind     = var.sync_kind
        url      = var.sync_url
        ref      = var.sync_ref
        insecure = var.sync_insecure
      }
    }
  ]
}
