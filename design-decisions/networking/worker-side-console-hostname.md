# Worker-Side Console Hostname: Migration-Stable `console.<cluster-domain>`

***Scope***: GCP-HCP

**Date**: 2026-11-30

**Jira**: [GCP-1540](https://redhat.atlassian.net/browse/GCP-1540) — Spike: decide the worker-side console hostname. Feeds [GCP-1539](https://redhat.atlassian.net/browse/GCP-1539) (console on worker nodes) and [GCP-314](https://redhat.atlassian.net/browse/GCP-314) (default ingress controller); must stay compatible with [GCP-1352](https://redhat.atlassian.net/browse/GCP-1352) (console on the control plane).

## Decision

Serve the private-preview, worker-side OpenShift console at the migration-stable
hostname **`console.<cluster-domain>`** (a sibling of `api.<cluster-domain>` in
the regional zone), configured through the guest cluster's
`ingresses.config.openshift.io` `spec.componentRoutes` and published with a
control-plane-side DNSEndpoint: a static CNAME, created at provisioning, to a
name covered by the customer-zone `*.apps` wildcard. Do **not** ship the default ingress hostname
`console-openshift-console.apps.<cluster-domain>`, because the planned
GCP-1352 move to a control-plane-side console would change the console URL and
force every customer to re-register the OIDC redirect URI in their IdP — the
exact value the day-2 external OIDC contract needs to freeze.

`<cluster-domain>` throughout this record means the per-cluster domain under
which `api.<cluster>` and `oauth.<cluster>` are published, e.g.
`demo-a1b2.us-c1-e5d4c3-1.dev.gcp-hcp.openshiftapps.com`. The worker-side
console keeps this hostname across the GCP-1352 migration; only the DNS record
target changes (guest ingress load balancer → control-plane public LB).

## Context

- **Problem Statement**: GCP HCP private preview runs the OpenShift console on
  worker nodes (GCP-1539), served by the default ingress controller (GCP-314).
  The strategic direction (GCP-1352) later moves the console to the control
  plane. If the console URL changes at that point, every customer must edit the
  OIDC redirect URI registered in their IdP. The redirect URI is part of the
  day-2 external OIDC configuration contract (ARO HCP ExternalAuth pattern), so
  the hostname choice blocks freezing that contract.
- **Constraints**:
  - The console is a guest workload served by the guest default
    IngressController on workers during private preview (GCP-1539/GCP-314).
  - The OIDC redirect URI must be an exact HTTPS match; wildcards are not
    allowed (Google forbids wildcard redirect URIs; ARO HCP registers an exact
    per-cluster callback).
  - DNS records in customer-project zones can only be written by components
    holding customer-project WIF credentials (control-plane-operator, guest
    ingress operator); external-dns on the management cluster can only write
    regional-project zones (`--google-project=<region-project>`).
  - The `*.apps` wildcard record and its certificate cover only names under the
    apps domain.
- **Assumptions**:
  - GCP-1352 remains committed and will serve the console at
    `console.<cluster-domain>` on the control plane, as validated by the
    GCP-1202 spike.
  - The guest console-operator and cluster-ingress-operator are deployed with
    the Console and Ingress capabilities enabled (GCP-1539).
  - The Let's Encrypt wildcard `*.<cluster-domain>` (the "external-api-cert"
    pattern covering `api.` and `oauth.`) continues to be issued by cert-manager
    on the management cluster.

## Investigation Findings (the five questions)

### 1. Which hostname

**Default (rejected)**: `console-openshift-console.apps.<cluster-domain>`. The
guest console-operator creates the `console` Route in `openshift-console`
([Console operator API](https://docs.redhat.com/en/documentation/openshift_container_platform/4.19/html/operator_apis/console-operator-openshift-io-v1));
route admission generates `<name>-<namespace>.<ingress-domain>`. HyperShift
derives the guest ingress domain as `apps.<BaseDomain(hcp)>` —
`hypershift/support/globalconfig/ingress.go` (`IngressDomain`, lines 30–56).
This is what ARO HCP ships today ("free"):
`backend/pkg/controllers/cluster/properties/cluster_properties_sync.go` in
[Azure/ARO-HCP](https://github.com/Azure/ARO-HCP) sets
`ServiceProviderProperties.Console.URL = "https://console-openshift-console.apps." + hostedCluster.Spec.DNS.BaseDomain`,
and ROSA HCP does the same
([ROSA HCP custom console route guide](https://cloud.redhat.com/experts/rosa/rosa-hcp-custom-console-route/)).

**Migration-stable (chosen)**: `console.<cluster-domain>`, next to
`api.<cluster-domain>`. This is exactly the hostname the GCP-1202 spike
validated for the control-plane-side console
(`experiments/gcp-1202-console-control-plane/architecture.md`: "carries
`api.DOMAIN`. Console and downloads are siblings of the API hostname"; PoC host
`console.console-demo-a1b2.us-c1-e5d4c3-1.dev.gcp-hcp.openshiftapps.com` in
`experiments/gcp-1202-console-control-plane/manifests/console/example-overlay/kustomization.yaml`).
Neither ARO HCP nor ROSA HCP has a committed console-hostname migration, so
their default hostnames carry no equivalent transition risk; GCP HCP does
(GCP-1352), which is the differentiator.

### 2. Which DNS zone hosts the record

Start from `design-decisions/networking/customer-dns-zone-management.md`: the
regional zone `{region}-{random6}-1.{env}.gcp-hcp.openshiftapps.com` (Red Hat
regional project) hosts `api.<cluster>` and `oauth.<cluster>`; the per-cluster
customer zone (public/private) is created in the customer project by the
control-plane-operator PSC controller at the delegated customer zone name, and
the apps records `*.apps.<cluster-domain>` live there.

- Default hostname: covered by the customer-zone `*.apps` wildcard. No
  console-specific record exists.
- **Migration-stable hostname: the regional zone** (where `api.<cluster>` and
  `oauth.<cluster>` already live), managed by external-dns on the management
  cluster, which authenticates to the regional project. GCP-1202 already
  publishes `console.DOMAIN` as an A record in this zone
  (`experiments/gcp-1202-console-control-plane/architecture.md`, "external-dns
  publishes an A record for `console.DOMAIN`").
- A dedicated console zone was rejected: one more zone per cluster for a single
  record, against economy of mechanism, and it would still need the same
  record-creation machinery.
- The customer `*.apps` zone was rejected for the stable hostname: external-dns
  on the management cluster cannot write customer-project zones, and the
  control-plane-side console (GCP-1352) will publish the record from the
  management cluster anyway.

### 3. How the record is managed

External-dns-operator on the management cluster is confirmed as the regional
DNS writer. Our deployment (gcp-hcp-infra
`argocd/config/management-cluster/hypershift/template.yaml`, external-dns patch)
runs external-dns with:
`--source=service --source=openshift-route --source=crd --source=gateway-httproute`,
`--provider=google --google-project=<region-project>`,
`--domain-filter=<hc_dns_parent_domain>`, and managed record types A, AAAA,
CNAME, NS. The DNSEndpoint CRD source is enabled for the Google provider in
HyperShift's own rendering too (`hypershift/cmd/install/assets/hypershift_operator.go`,
`UsesCRDSource`/GCP block, lines 462–490; RBAC for `dnsendpoints` in
`hypershift/cmd/install/install.go`, lines 1486–1501, GCP-386). The DNSEndpoint
CRD is in use today for NS delegation
(`gcp-hcp-ctl/dnsendpoint.yaml` in the main checkout).

**Default hostname (no console record needed)**: the guest
cluster-ingress-operator creates the `*.apps` wildcard record in the customer
public zone. Evidence: GCP-961 / [openshift/hypershift#9958](https://github.com/openshift/hypershift/pull/9958)
wired the guest `dns.config` at the GCP ingress zones "so the stock
cluster-ingress-operator manages the default IngressController's *.apps wildcard
records" (`hypershift/support/globalconfig/dns.go`, `applyGCPDNSConfig`), and
gives the guest ingress operator a WIF `cloud-credentials` secret scoped to the
customer project (`hypershift/control-plane-operator/hostedclusterconfigoperator/controllers/resources/gcp/gcp.go`,
`SetupOperandCredentials`, "guest cluster ingress credential"). The console
Route created by the console-operator needs no record of its own — it is covered
by the wildcard. External-dns is not involved in this path.

**Migration-stable hostname (new machinery required)**: no existing component
creates a record for a name outside the apps domain. The ingress operator only
creates wildcard records for IngressController domains, and there is no guest
`DNS` resource in HyperShift or OpenShift that would do it. The record is a
**DNSEndpoint created control-plane-side** (in the HCP namespace, like the AWS
NS-delegation precedent in
`hypershift/control-plane-operator/controllers/hostedcontrolplane/aws_ingress_dns.go`
`reconcileDNSEndpoint`, lines 251–290) with
`console.<cluster-domain>` **CNAME → a name covered by the customer-zone
`*.apps` wildcard** — in the production zone shape that wildcard is
`*.apps.in.<cluster-domain>`
(`design-decisions/networking/customer-dns-zone-management.md`), so for
example the default console route host
`console-openshift-console.apps.in.<cluster-domain>`, or a fixed label such
as `console.apps.in.<cluster-domain>` — both resolve through wildcard
matching). The CNAME
target is deterministic from the cluster name and domain, so the record can be
created upfront at provisioning and is static for the life of the worker-side
deployment: the guest ingress operator's `*.apps` wildcard record tracks the
router load balancer, and the CNAME follows it. No component needs to discover
or watch the load balancer address. At the GCP-1352 migration the record
moves through a sequenced handoff, not an in-place edit: the DNSEndpoint is
deleted first, so external-dns removes the CNAME and its TXT ownership
record, and only then does the control-plane Route (external-dns's
`openshift-route` source) publish the A record for the same name. A DNS name
cannot carry a CNAME alongside other record types, so exactly one source owns
`console.<cluster-domain>` at any time. External-dns materializes the record in
the regional zone via its `crd` source (CNAME is in its managed record types).
The natural owner is gecko, which already applies the
`external-api-cert` Certificate in the HCP namespace and sets
`spec.configuration.ingress` on the HostedCluster — DNS record, certificate and
hostname config then have one owner. Control-plane-operator / HCCO is the
alternative owner if the record ever needs to track a non-deterministic target
(HCCO already reads the guest IngressController status,
`EffectiveEndpointPublishingStrategy`); with the static CNAME this is not
required. An alternative traffic variant reuses the KubeVirt default-ingress
passthrough pattern
(`ReconcileDefaultIngressPassthroughService`/`ReconcileDefaultIngressPassthroughRoute`
in the same file): a Route on the management-cluster shared router with host
`console.<cluster-domain>` and backends at the guest routers, which external-dns
already watches via `--source=openshift-route` — but the shared router is
currently ARO-HCP-only (`hypershift-operator/controllers/sharedingress/sharedingress_controller.go`,
`UseSharedIngress()`), so this variant lands only with GCP-1352.

### 4. How the certificate is managed

The serving certificate is the guest router's route certificate; the flow is
ACME DNS-01 via cert-manager on the management cluster plus secret delivery to
the serving component, as for the `*.apps` wildcard
([openshift/hypershift#9958](https://github.com/openshift/hypershift/pull/9958)
and `gcp-hcp-infra/kustomize/hypershift/cert.yaml`: ClusterIssuer
`public-issuer`, Let's Encrypt, `dns01.cloudDNS` with `cnameStrategy: Follow`,
project = regional project; the challenge delegation CNAME into the customer
zone is reconciled opt-in by the PSC controller,
`hypershift/control-plane-operator/controllers/gcpprivateserviceconnect/dns.go`,
`acmeChallengeRecord`).

- **Default hostname**: covered by the existing `*.apps` wildcard. The guest
  default IngressController's `spec.defaultCertificate` points at a secret in
  `openshift-ingress` that HCCO copies from the control-plane namespace
  (`hypershift/control-plane-operator/hostedclusterconfigoperator/controllers/resources/resources.go`,
  `reconcileIngressController`); the source is either the CPO-generated
  self-signed wildcard (`hypershift/control-plane-operator/controllers/hostedcontrolplane/pki/ingress.go`,
  `*.<apps-domain>`) or a user-provided certificate synced by the HyperShift
  operator (`hypershift/hypershift-operator/controllers/hostedcluster/hostedcluster_controller.go`,
  `reconcileIngressDefaultCertSync`). GCP-314 owns making this a Let's Encrypt
  wildcard; either way the default console hostname needs no new cert flow.
- **Migration-stable hostname**: not covered by the `*.apps` wildcard, so it
  needs its own flow — but not a new issuance flow. The recommended shape is a
  **dedicated `console.<cluster-domain>` certificate**: one more Certificate
  CR under the existing `public-issuer` flow, no shared key material. The
  Let's Encrypt wildcard `*.<cluster-domain>` already issued for the API
  server
  (`experiments/gcp-1202-console-control-plane/manifests/hostedcluster/certificate.yaml`,
  the `external-api-cert` pattern) also covers `console.<cluster-domain>`,
  and GCP-1202 proved it serving the console — but its private key also backs
  `api.`/`oauth.`, and delivering it into guest `openshift-config` would hand
  that key to guest cluster-admins, a new trust boundary (see Security).
  Reusing it is therefore a trade-off, not the recommendation. What is new
  either way is the delivery path: the certificate secret must reach the guest
  `openshift-config` namespace as a
  `componentRoutes` `servingCertKeyPairSecret`. No generic sync mechanism
  exists today; both candidate delivery designs extend the proven
  ingress-default-certificate sync chain (HO → control-plane namespace →
  guest) — see Open Questions.
  Compared with `design-decisions/networking/google-managed-certificates.md`:
  Google-managed `ManagedCertificate` resources are not applicable here — they
  require a GCE ingress with HTTP-01 validation, while the console is served by
  the HAProxy router on worker nodes behind Cloud DNS records the customer
  controls.

### 5. Configuring a custom console hostname (if not the default)

Supported mechanisms, strongest first:

1. **`ingresses.config.openshift.io/cluster` `spec.componentRoutes`** (the
   supported "custom component routes" mechanism for `console` and `downloads`):
   set `hostname` and, when the hostname is outside the default routing suffix,
   a `servingCertKeyPairSecret` referencing a `kubernetes.io/tls` secret in
   `openshift-config`
   ([Ingress config API](https://docs.redhat.com/en/documentation/openshift_container_platform/4.19/html/config_apis/ingress-config-openshift-io-v1)).
   ROSA HCP exposes exactly this as a day-2 feature via OCM
   ([guide](https://cloud.redhat.com/experts/rosa/rosa-hcp-custom-console-route/),
   including a fully external domain with manually created DNS and a Let's
   Encrypt cert — proving the guest router serves routes with hosts outside the
   ingress domain). HyperShift already exposes this path:
   `HostedCluster.spec.configuration.ingress` is a `configv1.IngressSpec`
   including `componentRoutes`
   (`hypershift/api/hypershift/v1beta1/hostedcluster_types.go`, lines 2989–2991),
   and HCCO continuously reconciles it into the guest `ingress.config`
   (`hypershift/control-plane-operator/hostedclusterconfigoperator/controllers/resources/configuration/global.go`,
   lines 60–66; `hypershift/support/globalconfig/ingress.go`
   `ReconcileIngressConfig` copies the spec wholesale). The participating
   operators (console-operator) then create the console Route with the custom
   host and certificate; the default console route is kept and redirects to the
   custom host, as observed on ROSA HCP.
2. **`consoles.operator.openshift.io` `spec.route.hostname` + `spec.route.secret`**
   (older, deprecated in favour of componentRoutes): visible in the vendored API
   (`hypershift/vendor/github.com/openshift/api/operator/v1/types_console.go`,
   `ConsoleConfigRoute`, lines 156–170).
3. **Route `spec.host` directly / IngressController `spec.domain`**: changing the
   IngressController domain is effectively fixed at creation and claims the
   whole apps namespace; per-route hosts outside the domain work (see 1) but
   leave DNS and certificate entirely manual, so they are not a service-managed
   option.

## Alternatives Considered

1. **Default ingress hostname** (`console-openshift-console.apps.<cluster-domain>`):
   zero new machinery; DNS via the guest ingress operator's `*.apps` wildcard,
   certificate via the GCP-314 wildcard, route via the console-operator. Rejected
   because the GCP-1352 migration changes the console URL and the OIDC redirect
   URI for every existing cluster.
2. **Migration-stable hostname `console.<cluster-domain>`** (chosen): component
   routes + a console certificate (dedicated, or wildcard reuse under the
   documented key-exposure trade-off) + one static DNSEndpoint (CNAME to the
   apps wildcard, applied at provisioning) and one new secret sync.
3. **Defer the choice** (ship the default hostname, do not freeze the redirect
   URI yet): keeps options open but blocks the day-2 external OIDC contract and
   embeds a known-breaking change into private preview.

## Decision Rationale

* **Justification**: The console URL is a customer-visible contract whose OIDC
  redirect URI is registered exactly, without wildcards, in the customer's IdP
  (`experiments/gcp-1202-console-control-plane/reference/console-auth-options.md`:
  "A redirect URI: `https://console.<domain>/auth/callback`", "No wildcard
  redirect URIs — each redirect URI must be an exact HTTPS match", and ARO HCP
  "registers an exact per-cluster callback derived from the created cluster's
  console URL"). A hostname that is known to change under GCP-1352 cannot back a
  frozen contract. The stable hostname costs one static DNSEndpoint (a CNAME
  to a deterministic name, no reconciler) and one cert-secret sync — both with
  in-tree precedents — and every piece of it
  (hostname, zone, certificate name)
  survives the GCP-1352 migration unchanged, where only the DNS record target
  moves; the certificate delivery path and the componentRoutes configuration
  are rebuilt behind the same customer-visible surface.
* **Evidence**: GCP-1202 proved `console.<cluster-domain>` end to end on the
  control-plane side, including the wildcard certificate covering
  `api.`/`oauth.`/`console.` and external-dns publishing the record in the
  regional zone. ROSA HCP proves componentRoutes with an external hostname works
  on a HyperShift-hosted guest cluster, and HyperShift's
  `spec.configuration.ingress` plumbing reaches it today. ARO HCP shows the
  "free" alternative's shape — and its console URL is not scheduled to migrate.
* **Comparison**: The default hostname wins only on implementation cost for a
  deployment that is temporary anyway; it loses on the one axis that cannot be
  repaired later without customer action. Deferring keeps flexibility but leaves
  the blocking contract unfrozen, which is the stated reason this spike exists.

## Consequences

### Positive

* The console URL — and therefore the OIDC redirect URI
  `https://console.<cluster-domain>/auth/callback` — is identical before and
  after the GCP-1352 migration; the day-2 external OIDC configuration contract
  can be frozen now with this value.
* Private-preview customers register their IdP client once; no re-registration,
  no broken bookmarks, no support burden at migration time.
* The hostname, DNS zone and certificate are all shared with the
  control-plane-side console (GCP-1202 artifacts), so the customer-visible
  surface is unchanged by the GCP-1352 migration: only the DNS record target
  moves, via the sequenced handoff above. The migration itself still requires
  the console-operator port to the control plane, scoped in
  `experiments/gcp-1202-console-control-plane/operator-migration.md`; that
  work is a prerequisite, not a customer-visible change.
* The default console route is still created and reserved (componentRoutes
  keeps it, redirecting to the custom host), so nothing that expects the default
  hostname breaks.
* ROSA-HCP parity: the same day-2 customization surface (`componentRoutes`)
  exists on both services. Migration caveat: `componentRoutes` is a
  worker-side mechanism; the control-plane-side console replaces it with
  pod-level TLS, and its SNI-passthrough router cannot terminate a custom
  certificate — the certificate must reach the console pod and the bridge must
  select it by SNI, which GCP-1202 marks as needing new work (findings.md,
  "Custom domain" row). The hostname and DNS record survive the migration;
  the certificate delivery path is rebuilt.

### Negative

* One new control-plane code path on a temporary deployment: the sync of the
  console certificate secret into guest `openshift-config` — a
  small extension of the existing ingress default-cert sync chain (see Open
  Questions). (The DNS record needs no reconciler — see below.) The cert sync
  survives the GCP-1352 migration in purpose (the certificate still reaches
  the serving component), though its destination changes with the
  componentRoutes rebuild noted above.
* The console record in the regional zone resolves through the customer-zone
  `*.apps` wildcard, coupling a Red Hat-zone record to customer-plane
  infrastructure during private preview; the record is re-pointed at
  migration. The record is static (a CNAME to a deterministic name), so no
  component watches the load balancer, but it is also dangling until the guest
  ingress operator creates the `*.apps` record.
* Private clusters depend on a dated Cloud DNS behavior change: until
  January 5, 2027, CNAME chasing from a public zone ignores private zones
  entirely, so the public regional-zone CNAME does not resolve to the private
  `*.apps` record inside the customer VPC. From that date the chain resolves
  by design (see Open Questions). Sequencing private-cluster console support
  after January 5, 2027, avoids extra machinery; an earlier ship needs its own
  design — GCP-1202's `-private` Route cannot be reused as-is, because its
  backends point at the console Service in the HostedControlPlane namespace,
  which does not exist in the worker-side deployment (porting it means a Route
  over a passthrough Service aimed at the guest routers).
* The console route's certificate no longer rides the GCP-314 `*.apps` wildcard
  story; a console-specific certificate (or the `*.<cluster-domain>` wildcard,
  if the key-exposure trade-off below is accepted) becomes a serving
  dependency of the console.

## Cross-Cutting Concerns

### Reliability:

* **Resiliency**: the console record is one CNAME record managed by
  external-dns with its existing TXT-registry ownership (`--txt-owner-id`), so
  record conflicts and cleanup follow the established external-dns semantics.
  The record is static — created upfront at provisioning, resolved through the
  guest ingress operator's `*.apps` wildcard, which tracks the router load
  balancer — so there is no reconciliation loop to fail; a provisioning failure
  surfaces in the gecko/cluster status. Console availability itself remains
  bounded by the guest ingress (as in GCP-1539), not made worse by this
  decision.
* **Observability**: external-dns logs and the DNSEndpoint CR make the console
  record inspectable on the management cluster; componentRoutes status is
  reported in `ingress.config` `status.componentRoutes`.

### Security:

* Least privilege is preserved: no new credentials. The record is written by
  external-dns into the regional zone (regional-project WIF, unchanged); the
  certificate is issued by the existing cert-manager ClusterIssuer with the
  existing DNS-01 solver. The guest router serves TLS with a public CA cert
  instead of the platform wildcard for `*.apps`, which is a customer-visible
  improvement.
* Do not ship the `api.`/`oauth.` wildcard private key into the guest: a secret
  in guest `openshift-config` is readable by guest cluster-admins, and
  possession of that key would allow impersonating the API server and OAuth
  endpoints if traffic can be redirected. The dedicated console certificate
  avoids this trust-boundary crossing entirely; reusing the shared wildcard
  must be an explicit, accepted risk decision if chosen.

### Performance:

* One DNS lookup and one TLS handshake, identical in shape to the default
  hostname path; no extra network hops beyond the guest ingress LB.

### Cost:

* One additional DNS record per cluster in the regional zone; no new zones, no
  new certificates, no new infrastructure components.

### Operability:

* Day-1 configuration is declarative: gecko applies the componentRoutes on the
  HostedCluster (`spec.configuration.ingress`), the DNSEndpoint in the HCP
  namespace, and the `external-api-cert` Certificate — one owner for the whole
  console exposure configuration.
* Debugging the console URL now involves three places (componentRoutes config,
  DNSEndpoint/external-dns, cert sync) instead of one (route admission) — the
  main operational cost of this decision, accepted for URL stability.

## Open Questions / Future Work

1. **Private clusters — resolved by a dated Cloud DNS change, verify on
   rollout**: until **January 5, 2027**, CNAME chasing from a Cloud DNS public
   zone searches only public zones and internal DNS — private zones,
   forwarding zones and response policies are ignored — so the public
   `console.<cluster-domain>` CNAME does not resolve to the private customer
   zone's `*.apps` record inside the VPC. Starting **January 5, 2027**, Cloud
   DNS follows CNAME chains between public and private zones: each hop applies
   the complete VPC name resolution order, so the public CNAME will resolve
   against the private `*.apps` record (internal LB) with no extra machinery
   ([Cloud DNS CNAME chasing](https://docs.cloud.google.com/dns/docs/cnamechasing);
   [Cloud DNS release notes](https://docs.cloud.google.com/dns/docs/release-notes);
   [VPC name resolution order](https://docs.cloud.google.com/dns/docs/vpc-name-res-order)).
   Actions: sequence private-cluster console support after that date, set
   matching TTLs across the CNAME chain (Google's stated best practice), and
   note that the customer VPC's resolution order applies at the hop — a
   customer-managed response policy or forwarding zone takes precedence at the
   `*.apps` name. Resolution further requires the customer VPC to use Cloud
   DNS name resolution: an outbound server policy with public-only
   alternative name servers forwards the query away and bypasses private-zone
   lookup entirely, so such customers need forwarding to a resolver with
   private-zone access, and the private customer zone must be authorized for
   the VPC. An earlier ship needs its own private-record design; GCP-1202's
   `-private` Route is not directly portable, because its backends point at
   the control-plane-side console Service, not the guest router.
2. **Downloads route**: apply the same componentRoutes treatment to
   `downloads-<cluster>` for consistency (ROSA HCP customizes both).
3. **Cert secret sync — investigated (GCP-1540 sub-spike)**: no generic
   MC→guest secret sync exists in HyperShift; all eleven existing sync paths
   are purpose-built (ingress default cert, pull secret, user CA bundle,
   proxy/OIDC/konnectivity CAs, OIDC client secrets, cloud credentials, …),
   and nothing today lands an MC-side secret in guest `openshift-config` for a
   guest operator to consume. The two-hop architecture is proven — HO copies
   HC-namespace → HCP-namespace
   (`reconcileIngressDefaultCertSync`), HCCO copies HCP-namespace → guest
   (it holds both clients and is cluster-admin in the guest as
   `system:hosted-cluster-config`, and already writes guest
   `openshift-config` for OIDC client secrets). No new RBAC is needed on
   either side. A generic `spec`-level sync list (source secret/configmap →
   guest namespace/name) was considered and rejected: it requires a
   destination-namespace allowlist and name-derivation rules to prevent
   privilege escalation and clobbering of HyperShift-managed guest secrets,
   and the need does not justify that surface. Two purpose-built designs
   remain, both acceptable and to be debated:

   **(a) Reuse `defaultCertificate` as the single source.** HCCO additionally
   writes the already-synced ingress default certificate secret into guest
   `openshift-config` under the name referenced by
   `spec.configuration.ingress.componentRoutes[].servingCertKeyPairSecret`
   whenever componentRoutes references one. Zero new spec fields; the
   destination is driven entirely by the existing componentRoutes reference,
   which already expresses "custom hostname + which guest secret it lands in".
   Trade-off: one secret then serves both the IngressController default
   certificate and the custom-hostname route, so the certificate must carry
   both `*.apps.<domain>` and `console.<cluster-domain>` SANs — coupling the
   GCP-314 apps-wildcard certificate story to the console-hostname story
   (single issuance, single renewal, shared blast radius), and the shared
   private key then backs every apps-domain route as well as the console
   hostname — a dedicated console certificate is only expressible under (b).

   **(b) Duplicate the chain with a sibling field.** A new purpose-built
   reference next to `defaultCertificate` (e.g.
   `spec.operatorConfiguration.ingressOperator.componentRoutesCertificate.name`,
   an `IngressDefaultCertificateReference`-shaped field): same
   HO→HCP→guest sync shape, fixed destination name in guest
   `openshift-config` (gecko sets the componentRoutes
   `servingCertKeyPairSecret` name to match), and its own condition (e.g.
   `IngressComponentRoutesCertificateSynced`, mirroring
   `IngressDefaultCertificateSynced`). Keeps the two certificates independent —
   `*.apps` (GCP-314) and `*.<cluster-domain>` (external-api-cert) keep their
   own SAN sets, issuers and renewal owners today. Cost: one new spec field
   and a mechanical duplication of the proven sync chain (HO reconcile +
   condition; a few lines in HCCO's `reconcileIngressController`; CRD regen).

   In both designs the sync owner is HCCO (it already performs the second hop)
   with HO performing the first; CPO remains an alternative owner. Decision
   between (a) and (b) is deferred to implementation review.

## References

- Jira: [GCP-1540](https://redhat.atlassian.net/browse/GCP-1540) (spike),
  [GCP-1539](https://redhat.atlassian.net/browse/GCP-1539),
  [GCP-314](https://redhat.atlassian.net/browse/GCP-314),
  [GCP-1352](https://redhat.atlassian.net/browse/GCP-1352)
- Prior spike: `experiments/gcp-1202-console-control-plane/` (findings.md,
  architecture.md, reference/console-auth-options.md,
  manifests/hostedcluster/certificate.yaml)
- DNS architecture: `design-decisions/networking/customer-dns-zone-management.md`
- External DNS: `design-decisions/networking/ci-externaldns-configuration.md`;
  gcp-hcp-infra `argocd/config/management-cluster/hypershift/template.yaml`
- Certificates: `design-decisions/networking/google-managed-certificates.md`;
  gcp-hcp-infra `kustomize/hypershift/cert.yaml`
- Upstream: [openshift/hypershift#9958](https://github.com/openshift/hypershift/pull/9958)
  (GCP-961 default ingress DNS + ingress-operator WIF),
  [Azure/ARO-HCP `cluster_properties_sync.go`](https://github.com/Azure/ARO-HCP),
  [ROSA HCP custom console route](https://cloud.redhat.com/experts/rosa/rosa-hcp-custom-console-route/),
  [OCP Ingress config API](https://docs.redhat.com/en/documentation/openshift_container_platform/4.19/html/config_apis/ingress-config-openshift-io-v1),
  [OCP Console operator API](https://docs.redhat.com/en/documentation/openshift_container_platform/4.19/html/operator_apis/console-operator-openshift-io-v1),
  [Cloud DNS CNAME chasing](https://docs.cloud.google.com/dns/docs/cnamechasing),
  [Cloud DNS release notes](https://docs.cloud.google.com/dns/docs/release-notes),
  [Cloud DNS VPC name resolution order](https://docs.cloud.google.com/dns/docs/vpc-name-res-order)
- Template: [Design Decision Template](../TEMPLATE.md)
