# Design Decisions Index

Decision records organized by topic. Use [TEMPLATE.md](TEMPLATE.md) when adding a new one, and update this index and the [architecture skill](../claude-plugin/gcp-hcp/skills/gcp-hcp-architecture/SKILL.md) accordingly.

## Infrastructure

| Decision | Summary |
|----------|---------|
| [gke-container-platform](infrastructure/gke-container-platform.md) | GKE as the container platform (not OpenShift) |
| [gcp-folder-project-hierarchy](infrastructure/gcp-folder-project-hierarchy.md) | Environment-first GCP folder and project hierarchy |
| [regional-independence-architecture](infrastructure/regional-independence-architecture.md) | Regions operate independently with minimal cross-region dependencies |
| [zero-egress-worker-nodes](infrastructure/zero-egress-worker-nodes.md) | Proposed: zero-egress worker nodes using GAR, VM identity and credential helpers |
| [gke-fleet-management](infrastructure/gke-fleet-management.md) | GKE Fleet for cluster bootstrap without external network access |
| [shared-node-pools](infrastructure/shared-node-pools.md) | Shared node pool architecture for management cluster control plane components |
| [hosted-cluster-upgrade-policy](infrastructure/hosted-cluster-upgrade-policy.md) | Mandatory platform-managed control plane upgrades with customer timing controls |
| [cross-region-resource-replication](infrastructure/cross-region-resource-replication.md) | Single-leader Pub/Sub replication using API resource versions and periodic reconciliation of read-only mirrors |

## Networking

| Decision | Summary |
|----------|---------|
| [private-service-connect-networking](networking/private-service-connect-networking.md) | PSC for worker-to-control-plane connectivity |
| [gcp-private-service-connect](networking/gcp-private-service-connect.md) | PSC design decisions and architectural patterns for HyperShift integration |
| [no-direct-cross-cluster-connectivity](networking/no-direct-cross-cluster-connectivity.md) | No direct cross-cluster network connectivity |
| [gke-dataplane-v2-networking](networking/gke-dataplane-v2-networking.md) | GKE Dataplane V2 with eBPF/Cilium for enhanced security and observability |
| [gke-ingress-controller](networking/gke-ingress-controller.md) | GKE Ingress (GCE) as standard ingress for infrastructure tooling services |
| [google-managed-certificates](networking/google-managed-certificates.md) | Google-managed SSL/TLS certificates for automatic certificate lifecycle |
| [gcp-api-gateway-frontend](networking/gcp-api-gateway-frontend.md) | ~~GCP API Gateway for customer-facing API~~ *(superseded by espv2-api-frontend)* |
| [espv2-api-frontend](networking/espv2-api-frontend.md) | ESPv2 sidecar with Cloud Endpoints for API frontend and Marketplace integration |
| [customer-dns-zone-management](networking/customer-dns-zone-management.md) | Customer DNS zones created by control-plane-operator with WIF authentication |
| [endpoint-discovery](networking/endpoint-discovery.md) | Per-environment static discovery manifest (CDN/GCS) for regional endpoints and the stable global authorization URL |
| [ci-externaldns-configuration](networking/ci-externaldns-configuration.md) | Dedicated public Cloud DNS zone with WIF for CI E2E ExternalDNS |
| [oidc-cdn-public-serving](networking/oidc-cdn-public-serving.md) | Cloud CDN for public OIDC document serving |
| [datastore-transport](networking/datastore-transport.md) | Firestore as transport layer for regional-management cluster communication |
| [rc-mc-transport-layer](networking/rc-mc-transport-layer.md) | ~~Maestro for RC-MC communication~~ *(superseded by datastore-transport)* |

## Identity & Security

| Decision | Summary |
|----------|---------|
| [workload-identity-implementation](identity/workload-identity-implementation.md) | Workload Identity from day one for all operators in the control plane |
| [prow-ci-workload-identity-federation](identity/prow-ci-workload-identity-federation.md) | Prow CI must use WIF exclusively — no static JSON keys |
| [iap-authentication](identity/iap-authentication.md) | Identity-Aware Proxy for internal tooling authentication |
| [pam-workflow-gating](identity/pam-workflow-gating.md) | GCP PAM with resource tags to gate sensitive Cloud Workflows behind approval |
| [zero-operator-access](identity/zero-operator-access.md) | Layered model restricting human and AI agent access to production resources |
| [gecko-operator-workflows](identity/gecko-operator-workflows.md) | Proposed: Gecko-domain operator workflows, dedicated executor and scoped PAM invocation |
| [gecko-api-aggregation](identity/gecko-api-aggregation.md) | Delegate gecko internal API authn/authz to GKE kube-apiserver via API aggregation |
| [secret-management-strategy](identity/secret-management-strategy.md) | Platform secret management: store directly in target system per the secret inventory, Bitwarden reserved for TOTP-only secrets |
| [cedar-public-api-authorization](identity/cedar-public-api-authorization.md) | Cedar-based authorization for gecko public API with Helm-seeded PlatformRoles and in-process evaluation |
| [authenticated-catalog-reads](identity/authenticated-catalog-reads.md) | ~~Authenticated Version, Channel, and PlatformRole reads outside namespace-scoped Cedar authorization~~ *(superseded by platform-scoped-cedar-authorization)* |
| [platform-scoped-cedar-authorization](identity/platform-scoped-cedar-authorization.md) | Platform-scope authorization through role bindings, replacing exempt catalog reads |
| [egw-service-identity](identity/egw-service-identity.md) | Gecko authenticates to the Entitlement Gateway with OAuth2 client credentials and Google-managed signing keys |
| [wif-iam-contract-catalog](identity/wif-iam-contract-catalog.md) | Per-release installation IAM contracts published as digest-pinned, immutable WIFConfigTemplate resources with customer-owned application |
| [marketplace-signup-interim-bootstrap](identity/marketplace-signup-interim-bootstrap.md) | Interim sign-up service: Red Hat Google identity gate on `activate-project` until marketplace supplies the customer identity |

## Observability

| Decision | Summary |
|----------|---------|
| [observability-google-managed-prometheus](observability/observability-google-managed-prometheus.md) | Hybrid GMP architecture for HCP component metrics with regional data isolation |
| [hypershift-gmp-native-monitoring](observability/hypershift-gmp-native-monitoring.md) | GMP-native monitoring resources in HyperShift via the `--enable-gmp-monitoring` flag with a CPO image compatibility gate (evolves the hybrid approach) |
| [integrated-alerting-framework](observability/integrated-alerting-framework.md) | Cloud Monitoring routing to PagerDuty and Cloud Run diagnosis agent |
| [data-lake-for-diagnostics-and-compliance](observability/data-lake-for-diagnostics-and-compliance.md) | Two-tier data lake: BigQuery for real-time data, Log Analytics for compliance |
| [hosted-cluster-api-synthetic-monitoring](observability/hosted-cluster-api-synthetic-monitoring.md) | Batched Cloud Monitoring synthetic monitors probe every hosted cluster's /livez via its private load balancer (and public endpoint), per-cluster api_up alerts |
| [hosted-cluster-alert-suppression](observability/hosted-cluster-alert-suppression.md) | Suppress alerts for installing, deleting, silenced and limited-support hosted clusters with one fail-open `hcp:cluster:suppressed` list, plus install and delete timeout alerts |

## Automation & CI/CD

| Decision | Summary |
|----------|---------|
| [automation-first-philosophy](automation/automation-first-philosophy.md) | Automation-first "allergic to toil" approach |
| [terraform-infrastructure-as-code](automation/terraform-infrastructure-as-code.md) | Terraform as primary IaC scoped to region bootstrapping and foundational infra |
| [terraform-code-structure](automation/terraform-code-structure.md) | Hierarchical Terraform directory structure separating global and regional resources |
| [terraform-automation-tooling](automation/terraform-automation-tooling.md) | HCP Terraform with GitOps Promoter progressive delivery; Atlantis is historical |
| [hcp-terraform-workload-identity-federation](automation/hcp-terraform-workload-identity-federation.md) | HCP Terraform WIF with dedicated access projects per environment |
| [argocd-sync-wave-standardization](automation/argocd-sync-wave-standardization.md) | Standardized ArgoCD sync wave annotations using minimal 3-wave system |
| [deployment-tooling-swim-lanes](automation/deployment-tooling-swim-lanes.md) | Configuration management swim lanes defining tool-specific resource lifecycle |
| [operator-managed-argocd-configuration](automation/operator-managed-argocd-configuration.md) | Proposed CR-owned HCP settings and drop-in Argo replacement after old-runtime scale-down; opt-in only |
| [openfeature-feature-flag-management](automation/openfeature-feature-flag-management.md) | OpenFeature with GitOps-managed flagd initially; ALM deferred as a future provider |
| [pipeline-automation-tooling](automation/pipeline-automation-tooling.md) | Tekton as general-purpose pipeline automation for scheduled/event-driven workflows |
| [cloud-workflows-automation-platform](automation/cloud-workflows-automation-platform.md) | Google Cloud Workflows for Zero Operator remediation with Vertex AI and PAM gates |
| [cloud-workflows-common-tools-image](automation/cloud-workflows-common-tools-image.md) | Shared workflow tools image with domain-prefixed MODE dispatcher |
| [container-image-build-and-distribution](automation/container-image-build-and-distribution.md) | Dedicated repo for team-maintained utility container images |
| [container-image-build-and-distribution-pipeline](automation/container-image-build-and-distribution-pipeline.md) | Konflux for builds, Artifact Registry for publishing, regional pull-through caches |
| [ai-centric-sdlc](automation/ai-centric-sdlc.md) | AI-centric SDLC with multi-tool support and required human review |
| [agent-autonomy-levels](automation/agent-autonomy-levels.md) | Three-stage approach for agent-driven remediation with increasing autonomy levels |
| [gcp-agent-platform](automation/gcp-agent-platform.md) | Gemini Enterprise Agent Platform for production-hosted agent workloads |
| [go-controllers-runtime](automation/go-controllers-runtime.md) | Go controllers replacing config-based adapters for cluster lifecycle management |
| [e2e-terraform-config-approach-with-tfc](automation/e2e-terraform-config-approach-with-tfc.md) | E2E infrastructure testing with TFC ephemeral workspaces |

## Governance

| Decision | Summary |
|----------|---------|
| [naming-conventions](governance/naming-conventions.md) | Standardized naming pattern `{env}-{type}-{region_code}-{identifier}` |
| [repository-organization-policy](governance/repository-organization-policy.md) | Three-tier repository structure with graduation criteria |
| [gcphcpctl-graduation](governance/gcphcpctl-graduation.md) | Graduate GCP HCP CLI to dedicated repository |
| [adopt-cincinnati-for-version-resolution](governance/adopt-cincinnati-for-version-resolution.md) | Replace hardcoded release image with Cincinnati update service for version resolution |
| [platform-api](governance/platform-api.md) | Platform API server as single source of truth for CLM API definition |
| [gecko-graduation](governance/gecko-graduation.md) | Graduate Platform API experiment to dedicated gecko repository |
| [kube-applier-gcp-graduation](governance/kube-applier-gcp-graduation.md) | Graduate kube-applier-gcp experiment to dedicated repository |
| [public-api-quota](governance/public-api-quota.md) | Namespace-scoped resource quota with adaptive scaling and self-service QuotaRequest workflow |
