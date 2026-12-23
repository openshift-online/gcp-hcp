# Hosted Cluster API Availability via Batched Synthetic Monitors

***Scope***: GCP-HCP

**Date**: 2026-11-13

**Jira**: [GCP-346](https://redhat.atlassian.net/browse/GCP-346) (Spike) under [GCP-335](https://redhat.atlassian.net/browse/GCP-335) (Epic)

## Decision

Monitor every hosted cluster's kube-apiserver `/livez` with **two Cloud Monitoring synthetic monitors per management cluster (MC)**:

- **Private prober (every hosted cluster):** probes each cluster's private-router internal load balancer from inside the MC's own VPC, in the same region.
- **Public prober (PublicAndPrivate clusters only):** probes each cluster's public API endpoint over the internet.

Both probers decide **what should be probed** from the MC's own `HostedCluster` objects (Kubernetes API), and find **what exists** from the MC's load balancer forwarding rules (Compute API). A cluster that should have a load balancer but doesn't is reported down, so a load balancer that never appears or disappears is an outage, not silence. Clusters that are still being created or are being deleted are skipped. Every probe sends the cluster's API hostname as SNI and fully verifies TLS.

That means **no per-cluster resources**: no PSC endpoints, no Service Directory entries, no Gecko or HyperShift changes. Results go to `custom.googleapis.com/hcp/api_up`, labelled `{cluster_id, path, management_cluster}`. PromQL alert policies, following the [integrated alerting framework](integrated-alerting-framework.md), page once per failing cluster and path.

## Context

- **Problem Statement**: We have no external, Red Hat-owned signal that a hosted cluster's API server is reachable. We need to learn that a cluster's API is unavailable before the customer does, and to report availability per cluster over time ("cluster X had Y% API availability this month"). Private clusters must be covered over the private network, using Google Cloud services.
- **Constraints**:
  - **Google Cloud native.** Cloud Monitoring synthetic monitors (Google's purpose-built service) and alerting. No in-cluster probing (blackbox exporter / Prometheus `probe_success`).
  - **Responsibility boundary.** The customer project is Red Hat's zero-responsibility line. Nothing in the probe path may depend on customer-project resources.
  - **Every region.** MCs will exist in every GCP region, so the design can't depend on region-specific behaviour.
  - **No globally reachable internal load balancers.** Enabling ILB global access on every hosted cluster's private router is expected to meet security pushback.
  - **Per-cluster signal.** Availability must be queryable per cluster ID, and alerts must be per cluster, never merged across clusters.
  - **Low noise.** Clusters change state often. Probing must not page during expected transitions (creation, deletion, silenced/limited-support clusters). Rolling restarts are **not** a suppressed transition: they are meant to be zero downtime, so an API that fails probes through one is a real defect and pages like any other outage.
  - **Cost.** Monitoring cost must stay small relative to the revenue of small clusters.
  - **Scale.** Up to 100 hosted clusters per MC (one GCP project and one GKE cluster per MC).
- **Assumptions**:
  - `/livez` answers anonymously with `200 ok`, on both the private ILB and the public endpoint. Verified on OCP 5.0.0-ec.6.
  - **Endpoint choice: `/livez`.** It reports whether the API server process is healthy, and it deliberately stays healthy during graceful shutdown, which `/readyz` doesn't. That avoids false outages when a probe hits a terminating replica during a rolling restart, without hiding a restart that really drops the API. An etcd outage crashes the kube-apiserver pods, so it surfaces as a failed probe.
  - Each hosted cluster is a `HostedCluster` in a `clusters-<clusterID>` namespace on its MC, with:
    - `spec.platform.gcp.endpointAccess`: `Private` or `PublicAndPrivate`;
    - `status.controlPlaneEndpoint.host`: the API hostname, `api.<clusterName>-<slug>.<baseDomain>`;
    - the annotation `hypershift.openshift.io/HasBeenAvailable`, which HyperShift sets when the cluster first becomes available and never removes;
    - a `deletionTimestamp` while it is being deleted.

    `spec.clusterID` is not populated until HyperShift reconciles the object, so the cluster ID is taken from the namespace name.
  - Each MC's GKE cluster has its DNS endpoint enabled with external traffic allowed (`dns_allow_external_traffic = true` in the MC config template). The endpoint is reachable from outside the VPC and authenticated by IAM (`container.clusters.connect`) and then Kubernetes RBAC. The probers, including the public one that has no VPC, read the HostedClusters through it.
  - GKE names each hosted cluster's load balancer forwarding rules with a description containing `networking.gke.io/service-name`:
    - `clusters-<clusterID>-<name>/private-router` for the internal LB, in both access modes;
    - `clusters-<clusterID>-<name>/router` for the external LB, PublicAndPrivate only.
  - When the cluster's API hostname is sent as SNI, the router serves the cluster's publicly trusted certificate (Let's Encrypt via cert-manager, 90-day duration, renewed at 30 days remaining).
  - HyperShift exports per-cluster metrics keyed by `_id` (= cluster ID), including `hypershift_cluster_limited_support_enabled` and `hypershift_cluster_silence_alerts`. The `hcp:cluster:suppressed` recording rule is built from them: it has a series, with a `reason` label, for each suppressed cluster. See [hosted-cluster-alert-suppression.md](hosted-cluster-alert-suppression.md).

## Alternatives Considered

1. **Per-cluster uptime check on the public endpoint**: one Cloud Monitoring uptime check per PublicAndPrivate cluster, from three Google regions. Works, alerting in about 3.5 minutes, but doesn't cover Private clusters. About $39 per check per month.
2. **Per-cluster private uptime check on the private-router ILB**: an uptime check with `checkerType: VPC_CHECKERS`, targeting each cluster's ILB through Service Directory.
   - Google's private checkers run from fixed regions, so outside the six regions where Google documents this as working without global access, every ILB would need global access. HyperShift doesn't enable it.
   - About $39 per cluster per month.
   - Config Connector can't express private uptime checks.
3. **Per-cluster private uptime check through a platform-owned PSC endpoint**: not viable. In testing from the three US checker regions, Cloud Monitoring private checkers couldn't reach PSC consumer endpoints, with or without PSC global access, although VMs in the same VPC reached them from any region.
4. **Per-cluster synthetic monitors**: one Cloud Run function and monitor per cluster. Works, but about $52 per cluster per month and one deployed function per cluster.
5. **Batched synthetic monitors through platform-owned PSC endpoints**: a separate monitoring VPC holds one PSC endpoint per hosted cluster, connected to the cluster's service attachment, and the prober probes through it.
   - **Coverage:** the only option that actively probes Red Hat's PSC data path (service attachment, PSC NAT). Tested: it caught a Red Hat-side PSC NAT failure that every other option missed.
   - **Costs:**
     - a PSC endpoint, Service Directory entries and Config Connector resources per cluster, shipped by Gecko;
     - a HyperShift change to accept the monitoring VPC on every attachment;
     - about **$8.50 per cluster per month**, dominated by the PSC endpoints.
6. **Batched synthetic monitors, load balancer direct (chosen)**: as described in the Decision. No per-cluster resources, no HyperShift or Gecko changes, about **$1.20 per cluster per month**. It does not probe Red Hat's PSC data path (see Consequences).
7. **In-cluster probing (e.g. blackbox exporter)**: excluded by the Google-native constraint.

## Architecture

### Network paths

```mermaid
flowchart LR
    subgraph CUST["Customer project (customer-owned; out of scope)"]
        direction TB
        NODES["Worker nodes / private clients"]
        CEP["Customer PSC endpoint"]
        NODES --> CEP
    end

    subgraph MC["Management cluster project (one per MC, in its region)"]
        direction TB
        subgraph MCVPC["MC VPC"]
            direction TB
            EGR["Prober egress subnet<br/>(Direct VPC egress)"]
            PRIVFN["Private prober<br/>Cloud Run function"]
            SA["PSC service attachment<br/>psc-&lt;clusterID&gt; + PSC NAT"]
            ILB["private-router<br/>internal LB (per cluster)"]
            ELB["router<br/>external LB (PublicAndPrivate only)"]
            RTR["HCP router"]
            KAS["kube-apiserver /livez"]
            PRIVFN --> EGR
            EGR -- "GET /livez, SNI = cluster hostname<br/>(same region, no global access)" --> ILB
            SA --> ILB --> RTR --> KAS
            ELB --> RTR
        end
        PUBFN["Public prober<br/>Cloud Run function (no VPC)"]
        FR[("Compute API<br/>forwarding rules")]
        K8S[("MC Kubernetes API<br/>HostedClusters")]
        CM["Cloud Monitoring<br/>2 synthetic monitors (60s)<br/>api_up, PromQL alerts"]
    end

    INTERNET(("Internet"))
    PD["PagerDuty + diagnose agent"]

    CEP -- "customer path (not probed)" --> SA
    PUBFN -- "GET /livez, TLS verified" --> INTERNET --> ELB
    CM -- "invoke every 60s" --> PRIVFN
    CM -- "invoke every 60s" --> PUBFN
    PRIVFN -. "list HostedClusters" .-> K8S
    PUBFN -. "list HostedClusters" .-> K8S
    PRIVFN -. "list INTERNAL */private-router" .-> FR
    PUBFN -. "list EXTERNAL */router" .-> FR
    PRIVFN -- "api_up{path=private}" --> CM
    PUBFN -- "api_up{path=public}" --> CM
    CM -- "per-cluster alert" --> PD
```

* **Private prober:** a Cloud Run function in the MC region with Direct VPC egress (`private-ranges-only`) into a small subnet in the **MC's own VPC**. It reaches each cluster's private-router ILB directly. ILB global access isn't needed, because the prober is in the same region.
* **Public prober:** a Cloud Run function with no VPC. It probes each PublicAndPrivate cluster's public hostname over the internet.
* **Not probed:** the PSC service attachment and PSC NAT, i.e. the customer's private path. See Consequences.

### One probe run (private prober)

```mermaid
sequenceDiagram
    autonumber
    participant CM as Cloud Monitoring<br/>(synthetic monitor)
    participant FN as Private prober<br/>(Cloud Run function)
    participant K8S as MC Kubernetes API
    participant CA as Compute API
    participant ILB as private-router ILB<br/>(→ router → kube-apiserver)

    CM->>FN: invoke (every 60s)
    FN->>K8S: list HostedClusters
    K8S-->>FN: cluster ID, access mode, hostname, HasBeenAvailable, deletionTimestamp
    Note over FN: skip clusters still creating or being deleted
    FN->>CA: list INTERNAL forwarding rules in the MC region
    CA-->>FN: rules named clusters-CLUSTERID-NAME/private-router → [cluster ID, ILB IP]
    Note over FN: expected cluster with no rule → api_up = 0 (NO_PRIVATE_LB)
    par for every expected cluster with a load balancer
        FN->>ILB: new connection, SNI = hostname, GET /livez (5s hard deadline)
        ILB-->>FN: trusted cert + 200 "ok", or error / timeout / cert problem
    end
    FN->>CM: write api_up{cluster_id, path="private"}
    FN-->>CM: run result (fails if discovery, the HostedCluster list or the write failed)
```

The public prober is the same, except:
- it only expects PublicAndPrivate clusters and lists EXTERNAL `*/router` forwarding rules;
- a missing load balancer is reported as `NO_PUBLIC_LB`;
- it calls `https://api.<name>-<slug>.<baseDomain>/livez` over the internet, resolving the hostname through public DNS like a customer would.

### Components

| Component | Owner / mechanism | Per |
|---|---|---|
| Prober egress subnet in the MC VPC, prober service accounts, custom role (`compute.forwardingRules.list`), `roles/container.clusterViewer`, two Cloud Run functions, two synthetic monitors | Terraform, `terraform/modules/management-cluster` (gcp-hcp-infra) | MC |
| Kubernetes RBAC: a ClusterRole with `get`/`list` on `hostedclusters.hypershift.openshift.io`, bound to the prober service account's email | ArgoCD/Helm in gcp-hcp-infra | MC |
| Prober source (one codebase, `MODE=private\|public`) | Node.js function source in gcp-hcp-infra (`functions/hc-api-prober`), unit-tested; `BASE_DOMAINS` is needed only for the certificate hostname fallback. Synthetic monitors require the Node.js runtime and functions built from source, not container images. | — |
| Alert policies (per-cluster, MC-wide, eligibility, prober health, monitor not running) | `MonitoringAlertPolicy` via Config Connector/ArgoCD in the alerting-policies chart, per the [integrated alerting framework](integrated-alerting-framework.md) | MC |

Nothing is created per hosted cluster. A new cluster is probed from the first run after HyperShift marks it available, and stops being probed when its deletion starts.

### Probe semantics

* **Expected clusters.** Each run lists the MC's HostedClusters:
  * A cluster without the `HasBeenAvailable` annotation is **creating** and is skipped. A cluster with a `deletionTimestamp` is **deleting** and is skipped, including its load balancers. Neither writes a sample or pages.
  * Because HyperShift never removes `HasBeenAvailable`, a cluster that later becomes unavailable is still expected, and pages.
  * The private prober expects every remaining cluster. The public prober expects the `PublicAndPrivate` ones. An unrecognised `endpointAccess` is reported down on the private path (`INVALID_ACCESS`).
* **Missing load balancer.** An expected cluster whose load balancer has no forwarding rule is **down** (`NO_PRIVATE_LB` / `NO_PUBLIC_LB`). A load balancer that belongs to no HostedCluster is still probed and logged (`LB_WITHOUT_EXPECTED_CLUSTER`), so a missing object never hides a running cluster.
* **Up** = full TLS verification (chain, expiry, hostname) with SNI = the cluster's API hostname, **and** HTTP 200 with body `ok` from `/livez`.
* **Hostname.** The hostname comes from `status.controlPlaneEndpoint.host`. Because the load balancer of a different cluster presents that cluster's certificate, hostname verification reports a mis-routed target as down instead of passing it. If a HostedCluster has no hostname yet, the prober learns it once from the certificate the load balancer presents without SNI, accepting only `api.<name>-<slug>.<baseDomain>` for that cluster's own `<name>` and a configured base domain.
* Each probe has a **hard 5s deadline** (not a socket-idle timeout) and opens a **fresh connection** with no keep-alive and no TLS session cache. A resumed TLS session returns an empty peer certificate, and reused connections can hide failures that only affect new connections.
* One result per cluster per path per run. The failure reason (`TIMEOUT`, `ECONNREFUSED`, `CERT_HAS_EXPIRED`, `HOSTNAME_MISMATCH`, `HTTP_503`, `NO_PRIVATE_LB`, …) is logged.
* **Complete lists only.** Both lists are read page by page, and a failure on any page fails the whole list, so a partial list never reaches a verdict.
  * If the **forwarding-rule list** fails, the run fails before anything is written. Load balancers that weren't seen are never reported as `NO_*_LB`; the prober-health alert pages instead.
  * If the **HostedCluster list** fails, the prober falls back as described next.
* **If the HostedCluster list fails**, the prober still probes every discovered load balancer, so customer-facing detection doesn't depend on the MC's Kubernetes API, and then fails the run so prober health pages. It can't declare a load balancer missing without the expected set, and clusters that are creating or deleting may be probed and page during that window.
* A run **fails** when discovery, the HostedCluster list or the metric write fails (prober health), never because a cluster is down.

### Signal and reporting

* **Metrics** (monitored resource `global`; labels `cluster_id` = HyperShift cluster ID, `path` = `private` | `public`, `management_cluster`). Custom metric label keys must start with a letter, so `_id` is rejected (tested: "label key '_id' contains invalid characters"). Queries map `cluster_id` → `_id` with `label_replace` to join HyperShift/GMP metrics:
  * `custom.googleapis.com/hcp/api_up`: gauge, 1/0.
  * Certificate expiry is not exported. The probe still verifies the certificate (an expired one is down, with reason `CERT_HAS_EXPIRED`), but expiry-ahead alerting is a separate alert built on cert-manager metrics, owned outside this design.
* Endpoint IPs are deliberately not labels, so a cluster's history never splits.
* **Per-cluster availability** (PromQL, usable from Grafana):
  ```promql
  avg by (cluster_id, path) (
    avg_over_time({"__name__"="custom.googleapis.com/hcp/api_up","monitored_resource"="global"}[30d]))
  ```
  `avg_over_time` skips gaps (minutes with no sample, which include creating and deleting periods), so reporting must treat missing data explicitly rather than read it as up.

### Alerting

All policies are PromQL (`conditionPrometheusQueryLanguage`), one set per MC project, routed to PagerDuty and the diagnose agent per the [integrated alerting framework](integrated-alerting-framework.md). In the queries below, `UP` stands for `{"__name__"="custom.googleapis.com/hcp/api_up","monitored_resource"="global"}`.

* **Lifecycle** is handled by the prober: creating and deleting clusters write no `api_up` sample, so nothing can alert on them. Silenced and limited-support clusters are handled in the alert, through the `hcp:cluster:suppressed` rule.
* **Eligible probes.** `ELIGIBLE` is the per-(cluster, path) `api_up` series for clusters that should page. It fails open: a cluster is dropped only when `hcp:cluster:suppressed` has a series for it, never because that metric is missing.
  ```promql
  ELIGIBLE =
    label_replace(min by (cluster_id, path) (UP), "_id", "$1", "cluster_id", "(.*)")
      unless on(_id) (hcp:cluster:suppressed > 0)
  ```
  `hcp:cluster:suppressed` has a series only for a suppressed cluster. During an outage of that telemetry, an `and on(_id)` join would drop every `api_up == 0` and a real outage would page nobody. With `unless`, clusters page as normal, and silenced clusters page too, which is the safer error. The `> 0` drops the rule's `or vector(0)` fallback point, which has no `_id`.
* **Per-cluster API down (page):** one alert per (`_id`, `path`), suppressed for silenced and limited-support clusters, and while the MC-wide condition holds:
  ```promql
  (ELIGIBLE == 0)
    unless on() (sum(ELIGIBLE == bool 0) / count(ELIGIBLE) > 0.5 and count(ELIGIBLE) >= 3)
  ```
  The condition duration is 60s, effectively two consecutive failed probes. A missing load balancer is an `api_up == 0` and pages through the same alert.
* **MC-wide probe failure (page, once):** `sum(ELIGIBLE == bool 0) / count(ELIGIBLE) > 0.5 and count(ELIGIBLE) >= 3`. This points at the prober, the egress path or the MC rather than individual clusters. Per-cluster pages are inhibited while it holds, so the diagnose agent and on-call get one alert, not up to 100 per path. The page and its inhibition use the same eligible set, so silenced clusters can't trigger it or dilute it. It counts (cluster, path) pairs, so a PublicAndPrivate cluster counts twice, and at least 3 monitored paths are needed.
* **Eligibility telemetry missing (ticket/warning):** a probed cluster that the HyperShift operator does not report (no `hcp:cluster:inventory` series), meaning the join data is stale or the recording rule stopped:
  ```promql
  label_replace(max by (cluster_id) (present_over_time(UP[10m])), "_id", "$1", "cluster_id", "(.*)")
    unless on(_id) (hcp:cluster:inventory > 0)
    unless on(_id) (hcp:cluster:suppressed > 0)
  ```
  While this fires, API-down alerts still page (fail open), so this is a ticket, not a page.
* **Prober unhealthy (page):** the synthetic monitor's own `uptime_check/check_passed` is failing. That covers failed discovery, a failed HostedCluster list and a failed metric write.
* **Monitor not running (page), one per monitor:** no `uptime_check/check_passed` result for that monitor in 5 minutes (about five missed 60s runs):
  ```promql
  absent_over_time(check_passed{check_id="<monitor ID>"}[5m])
  ```
  Evaluation interval 60s, duration 60s, with the ID rendered from the monitor Terraform creates. Expected paging time after the last result is about 6–8 minutes: the 5m window, up to 60s until the next evaluation, the 60s duration, and Cloud Monitoring ingestion. Anchoring on the configured ID lets it fire with no history, which a native metric-absence condition can't: that only fires after a first data point, so it would miss a monitor that never reports. This is separate from a reported failure: if the function, its invoker permission, the schedule or the monitor itself breaks, no result arrives, `api_up` stops, and the per-cluster and MC-wide alerts have nothing to evaluate. The monitor's executions are the heartbeat, not `api_up`, because the public prober legitimately writes no `api_up` when an MC has no PublicAndPrivate clusters.
  * **Rollout gate:** Cloud Monitoring rejects PromQL that references a metric type it has never ingested, so the monitors are created and must report once before their heartbeat policies are applied. The rollout runs a verification step after the monitors are applied that waits up to 10 minutes for each monitor's first result. If a monitor produces none, the step fails the rollout, which surfaces through the existing pipeline failure notifications (no new paging path), and the heartbeat policies are not applied. After the gate passes, the policy above covers a monitor that later goes silent.
* **No rolling-restart suppression:** nothing suppresses alerts during restarts of the kube-apiserver, router or private router. A restart that is truly zero downtime never fails two consecutive probes, so it doesn't page; one that drops the API for more than about a minute does, which is the signal we want.
* **Paging behaviour:** Cloud Monitoring opens one incident per (`_id`, `path`) label set, which maps to one PagerDuty incident per cluster and path. A PublicAndPrivate cluster fully down opens two. MC-wide inhibition is the fan-out control for the diagnose agent.
* **Alert latency ≈ 4–5.5 min:**
  * up to 60s until the next probe;
  * plus the 60s duration;
  * plus about 2 min of Cloud Monitoring ingestion and evaluation, which we can't tune;
  * plus up to ~1–2 min on full outages because `/livez` stays healthy during graceful shutdown.

  Measured: 5m32s for a full API outage, 5m25s for a router outage, about 4m10s for a removed public load balancer.
* SLO targets and burn-rate alerting are out of scope; they belong in a separate SLO decision that consumes `api_up`.

## Decision Rationale

* **Justification**:
  * Load balancer direct meets every constraint with the least moving parts:
    * Google synthetic monitors;
    * no customer-project dependency;
    * every region with no ILB global access;
    * per-cluster metrics and alerts;
    * about $1.20 per cluster per month.
  * The MC's HostedClusters already say which clusters exist, whether each is public, what its hostname is, and whether it is creating or deleting. Reading them means **nothing is created per hosted cluster** and nothing needs cleaning up: no PSC endpoints, no Service Directory entries, no Gecko manifests, no HyperShift change, no per-cluster Monitoring objects or quota. The objects live and die with the cluster.
  * The prober owns lifecycle suppression, so creation and deletion can't page.
  * The cost is not actively probing Red Hat's PSC data path. We accept that, rather than pay about $7.30 more per cluster per month and add a per-cluster PSC endpoint, a Config Connector chain and a HyperShift accept-list change.
* **Evidence** (GCP-346 spike, dev environment in northamerica-northeast2, 2026-11-12 to 2026-12-01):
  * **Load balancer direct, tested with ILB global access off on every cluster:** the private prober discovered the clusters from forwarding rules, fully verified their public certificates over SNI, and answered in 22–25 ms.

    | Injected failure (Private cluster) | Load balancer direct alert | PSC-endpoint prober (alt. 5) |
    |---|---|---|
    | kube-apiserver scaled to 0 | 5m32s | same instant |
    | private router scaled to 0 | 5m25s | same instant |
    | Red Hat-side PSC NAT path blocked | **missed** | 5m12s |

  * **Passive PSC producer metrics don't reveal that failure.** During the PSC NAT block, the per-attachment `dropped_received_packets_count` and `dropped_sent_packets_count` stayed 0, and new and open connections looked normal.
  * **Public path:** a public-only failure (public LB blocked) alerted `{cluster, public}` only, in 4m36s. A full API outage alerted `{cluster, private}` and `{cluster, public}` separately.
  * **Lifecycle and expected set** (the implementation prober, `functions/hc-api-prober`, reading HostedClusters through the GKE DNS endpoint with the narrow RBAC role):
    * **Creating:** a new PublicAndPrivate cluster was skipped for the 5 minutes until `HasBeenAvailable`, was `up` on both paths 29 seconds after HyperShift marked it available, and raised no alerts.
    * **Deleting:** the same cluster was skipped from the moment its deletion started, wrote no down samples, and raised no alerts during teardown.
    * **Missing load balancer:** deleting a PublicAndPrivate cluster's `router` Service reported `NO_PUBLIC_LB` within about a minute and alerted `{cluster, public}` after about 4 minutes. The private path stayed up.
    * **Missing at first probe:** unit tests cover an eligible PublicAndPrivate cluster whose public forwarding rule is absent from its very first probe: it reports `NO_PUBLIC_LB` and `api_up = 0` with no earlier sample. They also cover a failed later page of either list.
    * **Fail-open eligibility:** clusters with no gate series still alerted, about 4.5 minutes after their first down sample. (Measured against the earlier `hcp:cluster:alertable` rule; the `unless` structure is unchanged.)
    * **Silenced cluster:** with `hypershift.openshift.io/silence-cluster-alerts` set, the earlier `hcp:cluster:alertable` rule became 0 within about 70 seconds, `api_up` stayed 0 for 8 minutes, the condition above returned nothing, and no alert fired. The replacement `hcp:cluster:suppressed{reason="silenced"}` appeared in about 60 seconds on a dev management cluster (GCP-1585).
    * **HostedCluster list fails:** with the prober's RBAC removed, both probers logged the failed list, kept probing and writing `api_up`, and the synthetic monitor's `check_passed` turned false within 1–2 minutes.
    * **Identity:** an access token with only the `cloud-platform` scope reached GKE RBAC as the service account's numeric ID and was denied. The function also needs the `userinfo.email` scope for an email-based RBAC binding.
  * **Certificates:** SNI through the private ILB returns the cluster's trusted certificate and verifies. A wrong cluster returns the internal `kubernetes` certificate, so hostname verification catches mis-routed targets. A local test confirmed an expired certificate reports `CERT_HAS_EXPIRED` with negative expiry, and a byte-trickling server times out at the hard deadline.
  * **Fresh connections matter:** a prober reusing TLS sessions produced false `HOSTNAME_MISMATCH` failures, including a false alert on an untouched cluster during another cluster's router restart. With a fresh connection per probe, the same restart test showed no cross-cluster effect (28/28 healthy).
  * Per-cluster availability PromQL returned the expected values, and alerts carried the cluster ID and path labels. Cloud Monitoring rejects a policy that references a metric it has never ingested, so every metric in the policies above is one that is always present.
* **Comparison** (cost at 1,000 clusters, half of them PublicAndPrivate; see Cost):

  | | Private clusters | RH-side PSC failures | Every region w/o ILB global access | Per-cluster resources | Cost / HC / month |
  |---|---|---|---|---|---|
  | 1. Public uptime check | no | no | yes | uptime check | ~$39 per check |
  | 2. Private uptime check → ILB | yes | missed | **no** | uptime check + SD | ~$39 per check |
  | 3. Private uptime check → PSC | — | — | — | not viable | — |
  | 4. Per-cluster synthetic monitor | yes | depends on path | yes | function + monitor | ~$52 |
  | 5. Batched, PSC endpoints | yes | **detected** | yes | PSC endpoint + SD + Config Connector, HyperShift change | ~$8.50 |
  | **6. Batched, load balancer direct** | **yes** | missed | **yes** | **none** | **~$1.20** |
  | 7. In-cluster probing | — | no | yes | — | excluded |

## Consequences

### Positive

* Red Hat learns about API outages within about 4–5.5 minutes, per cluster and per path, including Private clusters probed over the private network.
* A load balancer that never appears or disappears is an outage, not silence.
* Creating and deleting clusters never page. Silenced and limited-support clusters are suppressed, and MC-wide failures are inhibited.
* An expired or untrusted API certificate counts as down on both paths, with the reason logged. Advance warning of expiry comes from a separate cert-manager based alert.
* No per-cluster resources, lifecycle, cleanup or quota, and no Gecko, Config Connector or HyperShift changes. Monitoring follows the cluster objects and GKE's load balancers automatically.
* No ILB global access, no monitoring VPC, no PSC endpoints.
* About $1.20 per hosted cluster per month (~$1,200 per 1,000 clusters).
* One metric gives per-cluster availability reporting, dashboards and alerting.

### Negative

* **Red Hat-side PSC data-path failures are not detected synthetically:** service attachment, PSC NAT, or firewall rules between them and the ILB. That is the path customer worker nodes use. The PSC producer metrics don't reveal such failures either (tested). **Scope of the guarantee:** `api_up` on the private path means "the kube-apiserver is reachable through the private load balancer from inside the MC's region". It does not mean customer-side reachability over PSC. We accept this gap as part of choosing load balancer direct, and no alert in this design detects it. A compensating signal (for example konnectivity or worker-node connectivity) is tracked as a follow-up in Open Questions, not as a rollout requirement. Teams that need PSC-path coverage should choose alternative 5, which closes it for ~$7.30 per cluster per month.
* The probers depend on the MC's Kubernetes API (through the GKE DNS endpoint) for the expected set. If it is unavailable they keep probing every load balancer and the prober-health alert pages, but creating and deleting clusters may page during that window.
* The probers depend on the MC's GKE DNS endpoint staying enabled for external traffic. If a production MC disables that, both probers would need to join the MC VPC and use the private endpoint instead (not tested).
* A cluster that never becomes available is never probed. Provisioning failures are a creation-time concern, outside this design.
* Probes come from a single location, the MC's region. A regional Google Cloud problem could look like an outage. This is accepted for simplicity; the MC-wide alert and prober-health alert help distinguish the two.
* Alert latency is about 4–5.5 minutes, roughly 1–2 minutes slower than uptime checks, partly because `/livez` stays healthy during graceful shutdown.
* We own prober code (discovery, TLS verification, metric writes), with its tests, releases and on-call runbook.
* Discovery depends on GKE's forwarding-rule description format and on the HostedCluster fields and `HasBeenAvailable` annotation described above. A change in either breaks discovery for affected clusters, and surfaces as `LB_WITHOUT_EXPECTED_CLUSTER`, `NO_*_LB` or skipped clusters in the prober logs.
* The availability metric is self-written. Missing data must be handled explicitly in reporting.

## Cross-Cutting Concerns

### Reliability:

* **Scalability**:
  * Per run: one paginated forwarding-rules list call and one paginated HostedCluster list call per prober, and one TLS connection per cluster (a second only if the hostname has to be learned from the certificate, cached per function instance).
  * Probes run in parallel, each bounded by the 5s hard deadline. Three clusters took about 25 ms each; 100 clusters stays well inside the 30s function timeout.
  * The prober egress subnet needs only a few IPs (a /26 suffices).
  * Limits: 1,000 simultaneously open alerts per policy (one policy set per MC); 30 labels per custom metric; 200k active series per custom metric on `global`.
* **Observability**:
  * Per-cluster `api_up` series.
  * Structured prober logs per target: cluster, target, hostname, reason, latency, plus skipped (creating/deleting) clusters and `LB_WITHOUT_EXPECTED_CLUSTER`.
  * The synthetic monitors' own pass/fail and run history.
  * MC-wide, eligibility, prober-health and monitor-not-running alerts.
* **Resiliency**:
  * Probers are stateless and re-read the expected set and the load balancers on every run.
  * A failed run never hides cluster health: it still writes `api_up` where it can, and fires the prober-health alert.
  * Synthetic monitors don't retry a failed run; the next run happens 60s later.

### Security:

* **Prober identity:**
  * Google Cloud, on the MC project: a custom role with only `compute.forwardingRules.list`, `roles/container.clusterViewer` (to connect to the cluster), `roles/monitoring.metricWriter`, `roles/logging.logWriter` and `roles/cloudtrace.agent`.
  * Kubernetes: a ClusterRole with only `get` and `list` on `hostedclusters`, bound to the service account's email. No access to Secrets or any other resource.
  * The function requests the `userinfo.email` scope so GKE authorises it by email.
* **Invocation:** probers are invoked only by the Monitoring service agent (`roles/run.invoker`); there is no unauthenticated access.
* **Builds:** function builds use a dedicated build service account, not the default compute account, which stays disabled.
* **Probe requests:** anonymous `GET /livez`, with no credentials needed or stored.
* **TLS:** fully verified on both paths, so expired, wrong or mis-routed certificates count as down.
* **Network:** the private prober reaches the load balancers only through a dedicated egress subnet in the MC VPC, and reaches the Kubernetes API through the GKE DNS endpoint, which is authenticated by IAM and RBAC (see Assumptions). No ILB global access is enabled, and nothing in the customer project is touched.
* **Data:** prober logs contain cluster API hostnames; they follow the MC project's normal log retention and access controls.

### Cost:

Estimates for **1,000 hosted clusters** (10 MCs × 100), half of them PublicAndPrivate, all checks every 60s:

| | Uptime checks (alt. 1/2) | PSC endpoints (alt. 5) | **Load balancer direct (chosen)** |
|---|---|---|---|
| Probing | 1,500 checks × 3 regions ≈ $55,300 | 2 synthetic monitors × 10 MCs = $1,037 | **$1,037** |
| Per-cluster PSC endpoints | — | 1,000 × ~$7.30 ≈ $7,300 ⚠️ | — |
| Cloud Run compute | — | ~$10 | ~$10 |
| Custom metrics (`api_up`, ~500 MiB/month) | — | ~$100–130 | ~$100–130 |
| Alerting (estimate) | small | ~$30 | ~$30 |
| **Total / month** | **≈ $55,300** | **≈ $8,500** | **≈ $1,200 (≈ $1.20/HC)** |

* **The $1.20 headline assumes full MCs (100 clusters).** The two monitors are a fixed ~$104 per MC per month; the rest is ~$0.15 per cluster. At 10 clusters on an MC that's ~$10.50 per cluster, at 50 it's ~$2.20, at 100 it's ~$1.20.
* Synthetic monitors cost $1.20 per 1,000 executions, billed per execution regardless of how many clusters are probed. Uptime checks cost $0.30 per 1,000 executions per region.
* Custom metrics are billed by ingested bytes (~8 bytes per point). The free ingestion tier is shared across the billing account, so it isn't counted on.
* ⚠️ The PSC endpoint price (~$0.01 per endpoint-hour) is not verified; it only affects alternative 5.
* Alternative 1/2's private-path checks also need ILB global access, so they are shown for comparison only.

### Operability:

* Adding or removing a hosted cluster requires no monitoring action.
* The prober source lives in gcp-hcp-infra with pinned dependencies (`package-lock.json`). Terraform builds and deploys it per MC (dedicated build service account), and changes roll out through the normal Terraform promotion pipeline. Unit tests (`make test-hc-api-prober`) need a Prow step to run in CI.
* **Runbook:** the per-(cluster, path) alert carries the cluster ID and path, and links to prober logs, which hold the failure reason.
  * `private` and `public` both down: API or router.
  * `public` only: public LB, DNS or certificate.
  * `NO_PRIVATE_LB` / `NO_PUBLIC_LB`: GKE has no forwarding rule for the cluster's `private-router` / `router` Service. Check the Service's events and status.
  * MC-wide alert: prober, egress subnet or MC.
  * Prober-health alert with `HOSTEDCLUSTER_LIST_FAILED` in the logs: the prober's Kubernetes access (RBAC binding, IAM role, DNS endpoint).
* **Planned maintenance:** setting `hypershift.openshift.io/silence-cluster-alerts` on a HostedCluster silences it, because `hcp:cluster:suppressed` turns the label into suppression. No approved on-call procedure for setting the label exists yet. See [hosted-cluster-alert-suppression](hosted-cluster-alert-suppression.md), "Manual controls: suppression labels and snoozes (not wired up)".

## Resolved

* **Prober runtime and packaging (2026-11-13):** synthetic monitors only support 2nd gen Cloud Run functions on the Node.js runtime, created from source (Google docs: the runtime "is restricted to" Node.js). We follow Google's generic "Custom synthetic monitor" template in Node.js, rather than a Go/Konflux image behind Cloud Scheduler, to stay on Google's purpose-built synthetic monitoring service.

## Open Questions

1. **Compensating signal for Red Hat-side PSC failures (follow-up, not a rollout blocker):** name and test an alert for the gap described under Consequences, or revisit alternative 5.
2. **Monitor heartbeat and rollout gate:** test two things separately (see Alerting): the rollout gate failing when a new monitor never reports its first result (for example a missing invoker role), and the `absent_over_time` page, with its 6–8 minute expectation, when a previously reporting monitor goes silent (for example by removing the invoker role or deleting the monitor).
3. **Rolling restarts:** run a rolling restart of the probed cluster's own kube-apiserver and router with the prober running (the spike only restarted a neighbouring cluster's router, 28/28 probes healthy) to confirm the no-suppression stance produces no pages.
4. **Scale:** exercise the paginated HostedCluster list and the probe fan-out at about 100 clusters on one MC, the MC-wide inhibition and the eligibility-missing alert (none exercised with the test environment's three clusters).

## References

* [Integrated Alerting Framework](integrated-alerting-framework.md)
* [Observability: Google Managed Prometheus](observability-google-managed-prometheus.md)
* [GCP Private Service Connect](../networking/gcp-private-service-connect.md)
* Jira: GCP-346 (spike), GCP-335 (epic)
* Cloud Monitoring: [synthetic monitors](https://cloud.google.com/monitoring/synthetic-monitors), [private uptime checks](https://cloud.google.com/monitoring/uptime-checks/private-checks), [quotas](https://cloud.google.com/monitoring/quotas)
