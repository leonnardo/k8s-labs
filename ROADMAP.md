# Internal Developer Platform (IDP) Roadmap

This roadmap tracks the evolution of `k8s-labs` from a multi-cluster GitOps and service mesh playground into a complete Internal Developer Platform (IDP). It is structured into two phases: experiments using only the existing stack, followed by new platform components ordered by ROI.

---

## Phase 1 — Zero-New-Component IDP Experiments

Experiments built on the existing stack: **Cilium**, **Flux Operator 2.10**, **Istio Ambient (multi-primary / multi-network)**, **Flagger**, **OTel / Prometheus / Loki / Tempo / Grafana**, **cert-manager**, and **vCluster**.

### 1.1 Self-Service Tenant Onboarding Golden Path with Flux Operator `ResourceSet`

- **Status:** In progress / implemented (see `apps/vclusters/tenants/`)
- **Goal:** Provide a single declarative tenant onboarding primitive using Flux Operator `ResourceSet` (and `ResourceSetInputProvider`) that provisions isolated namespaces, RBAC, network policies, quotas, and child vClusters from a minimal tenant spec.

### 1.2 Multi-Cluster Flagger Progressive Delivery & Metric Isolation

- **Status:** In progress / fixed (see `apps/flagger-system/flagger/metrics/istio.yaml`, `apps/flagger-system/flagger/ks.yaml`, and `apps/podinfo/policies/app/network.yaml`)
- **Goal:** Ensure Flagger canary analysis queries cluster-scoped Istio/Prometheus metrics without cross-cluster metric contamination or policy blocks.
- **Remaining live drill steps:**
  - Staged peer-first rollout across clusters
  - A/B header match traffic shifting
  - Manual `confirm-promotion` gate verification

### 1.3 Multi-Tenant vCluster Mesh & Tenant-Isolation Pentest

- **Status:** Planned
- **Goal:** Integrate child vCluster workloads into the host Istio Ambient mesh and validate multi-tenant isolation boundaries.
- **Key tasks:**
  - Expose child vCluster services via the host Gateway API ingress
  - Configure cross-cluster tenant failover with `istio.io/global: "true"`
  - Run a `team-a` vs `team-b` lateral movement red-team exercise and verify drops/flows in Hubble UI

### 1.4 Production-Grade TLS & Zero-Downtime CA Rotation

- **Status:** Planned
- **Goal:** Harden ingress, cross-cluster telemetry, and mesh PKI lifecycle under live traffic.
- **Key tasks:**
  - Configure `cert-manager` HTTPS (`443`) Gateway listener with HTTP → HTTPS redirect
  - Enforce mTLS on cross-cluster observability ports (`9090`, `3100`, `4318`)
  - Perform a live Istio Intermediate CA rotation under load without dropped requests

### 1.5 Locality-Aware Failover, Control-Plane & Observability Failure Drills

- **Status:** Planned
- **Goal:** Validate resilience against zone/cluster failures, control-plane outages, and telemetry pipeline disruptions.
- **Key tasks:**
  - Configure Istio `DestinationRule` outlier detection and locality-aware failover
  - Scale `istiod` to `0` and verify data-plane survivability for existing workloads and HBONE tunnels
  - Simulate a primary telemetry outage and verify OTel Collector buffering and recovery

### 1.6 Platform SLOs, Burn-Rate Alerts & Flux Multi-Tenant RBAC

- **Status:** Planned
- **Goal:** Establish multi-window SLO alerting and enforce strict GitOps reconciliation boundaries per tenant.
- **Key tasks:**
  - Define `PrometheusRule` multi-window burn-rate alerts for platform services and tenant workloads
  - Build a tenant-scoped Grafana dashboard (golden signals, error budgets, canary status)
  - Enforce `spec.serviceAccountName` isolation on tenant `Kustomization`s and enable `HelmRelease` drift detection

---

## Phase 2 — Components for a Complete Production-Grade IDP

New platform capabilities ordered by return on investment (ROI).

### 2.1 Policy & Guardrails — **Kyverno**

- Enforce Pod Security Standards (PSS), required resource requests/limits, and namespace auto-wiring on tenant creation.
- Verify container image signatures with Cosign before admission.

### 2.2 Secrets & Live PKI Lifecycle — **External Secrets Operator (ESO)** + **OpenBao**

- Replace static/in-repo secrets with **ESO** backed by **OpenBao** (or **SOPS + age** in Flux for Git-encrypted workflows).
- Wire OpenBao as a live PKI backend for `cert-manager` to automate short-lived leaf and intermediate CA issuance.

### 2.3 Developer Self-Service API & UI — **KRO** or **Crossplane** + **Headlamp** / **Backstage**

- Expose curated platform APIs (app + DB + ingress + DNS) using **KRO** (Kube Resource Orchestrator) or **Crossplane**.
- Provide a developer portal UI via **Headlamp** (with Flux and Istio plugins) or **Backstage**.

### 2.4 Stateful Services & DR — **CloudNativePG (CNPG)** + **Velero** (+ **Longhorn** / **Rook-Ceph**)

- Offer self-service PostgreSQL clusters with automated backups and failover via **CloudNativePG**.
- Implement cluster and namespace backup/restore drills with **Velero**, backed by **Longhorn** or **Rook-Ceph** storage on Talos Proxmox/Incus clusters.

### 2.5 Runtime Security & Supply Chain — **Tetragon** + **Trivy Operator**

- Deploy **Tetragon** alongside Cilium for eBPF-based runtime syscall enforcement and process observability.
- Run **Trivy Operator** to continuously scan workloads and export CVE/SBOM metrics to Prometheus and Grafana.

### 2.6 Global Ingress, Autoscaling, FinOps & Chaos — **ExternalDNS + k8gb**, **KEDA**, **OpenCost**, **Chaos Mesh**

- **ExternalDNS + k8gb:** DNS-level Global Server Load Balancing (GSLB) above per-cluster Gateways.
- **KEDA** (+ **VPA / Goldilocks**): Event-driven autoscaling and workload right-sizing recommendations.
- **OpenCost:** Per-namespace/tenant cost allocation and FinOps visibility.
- **Chaos Mesh:** Automated fault injection for continuous resilience testing.

---

## Suggested Execution Order

1. **Finish in-flight Phase 1 foundations (`1.1`, `1.2`):** Complete the `ResourceSet` tenant Golden Path and run the remaining Flagger live drills (peer-first rollout, A/B header match, manual `confirm-promotion`).
2. **Harden isolation, TLS, and resilience (`1.3` → `1.4` → `1.5`):** Prove vCluster tenant boundaries with the Hubble red-team pentest, lock down HTTPS/observability mTLS and CA rotation, then run failover and `istiod` outage drills.
3. **Operationalize SLOs & GitOps RBAC (`1.6`):** Add burn-rate alerts, tenant dashboards, and `serviceAccountName` / drift enforcement before onboarding more tenants.
4. **Adopt Phase 2 incrementally by ROI (`2.1` → `2.2` → `2.3` → `2.4` → `2.5` → `2.6`):** Start with Kyverno guardrails and ESO/OpenBao secrets/PKI, layer on the self-service API/UI and stateful DR (CNPG + Velero), and finish with runtime security (Tetragon/Trivy) and global traffic/FinOps/chaos tooling.
