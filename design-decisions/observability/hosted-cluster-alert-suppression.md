# Suppress Alerts for Hosted Clusters That Are Installing, Deleting, Silenced or in Limited Support

***Scope***: GCP-HCP

**Date**: 2026-12-23

**Jira**: [GCP-1461](https://redhat.atlassian.net/browse/GCP-1461) (Spike) under [GCP-1669](https://redhat.atlassian.net/browse/GCP-1669) (Epic). Implementation: [GCP-1585](https://redhat.atlassian.net/browse/GCP-1585) (gate, done) and [GCP-1586](https://redhat.atlassian.net/browse/GCP-1586) (installing and deleting, not started).

## Decision

Hosted cluster alerts are temporarily suppressed during transitional states to reduce false positives and on-call noise. Each transitional state has a dedicated timeout alert that its own transitional state does not suppress, ensuring that clusters stuck in a transitional state still trigger alerts, as long as the HyperShift metrics that feed those alerts are being collected (see Residual risks). A cluster an engineer has silenced or put in limited support stays muted, timeout alerts included.

* **Which clusters.** A cluster is suppressed while it is installing or deleting. It is also suppressed while an engineer has marked it silenced or in limited support (the Suppression labels in Terms).
* **How.** One shared list of suppressed clusters, the recording rule `hcp:cluster:suppressed`, holds every suppressed cluster. Each per-cluster alert adds `unless on(_id) (hcp:cluster:suppressed > 0)` to its query, which drops every series whose cluster `_id` is on the list.
* **Bounded.** Suppression lasts as long as the state holds, and the timeout alert pages when the state outlasts its expected duration: 15 minutes for an install, 1 hour for a delete.
* **Fail-open.** A cluster that is not on the list pages as normal. If the list's data source fails, nothing is suppressed (see Terms).
* **Silenced and limited-support clusters stay muted.** Their timeout alerts are hidden too. An engineer muted the cluster on purpose, and the label has no expiry, so it must be removed to restore paging.
* **Updating is not suppressed.** An alert that fires during a normal upgrade is a bug in that alert.

## Context

- **Terms**:
  * **Suppression labels**: two Kubernetes labels on the HostedCluster resource that HyperShift turns into metrics. `api.openshift.com/limited-support` marks a cluster as in limited support, and only the value `"true"` counts. `hypershift.openshift.io/silence-cluster-alerts` silences a cluster's alerts, and it takes effect with any value, including `"false"`.
  * **Fail-open**: when the data the gate depends on is missing or broken, the gate lets alerts through instead of blocking them. The opposite, *fail-closed*, would mute alerts when the data is missing. Here, a failed scrape leaves the suppressed list empty, so every cluster pages as normal.
  * **Snooze**: a Cloud Monitoring feature that temporarily stops notifications from alert policies. A snooze can also filter on a label of the alerting time series (for example the cluster `_id`). Those labels are metric labels, not the Kubernetes suppression labels above.
- **Problem Statement**: Routine lifecycle events (a cluster installing or deleting), a cluster in limited support and a cluster an engineer has silenced must not page. A cluster stuck in one of those states still has to be caught. Cloud Monitoring cannot do this centrally. A snooze that filters on a metric label, such as one cluster's `_id`, can target only one alert policy. Muting one cluster would therefore take one snooze per policy, and the count grows with every alert added.
- **Constraints**:
  * Alert policies are PromQL conditions evaluated by Cloud Monitoring against GMP. Cloud Monitoring rejects a policy that references a metric name with no data (400 "PromQL metric(s) are invalid"), so every policy must be creatable on a management cluster that has no hosted cluster yet.
  * All lifecycle and suppression inputs come from one HyperShift operator collector (`hypershift_cluster_*`), so one failed scrape can remove all of them at once.
- **Assumptions**:
  * Every hosted cluster on GCP uses Spanner-backed etcd, so there are no etcd or PVC alerts to gate (GCP-1587).
  * Gecko and kube-applier do not write the two suppression labels (`api.openshift.com/limited-support` and `hypershift.openshift.io/silence-cluster-alerts`). This is predicted from their code and not yet tested (see Implementation status).

## Alternatives Considered

1. **List of alertable clusters, joined with `and on(_id)`** (the original `hcp:cluster:alertable`): fails closed. A failed operator scrape leaves the list empty and mutes every alert on the management cluster. The `hcp:cluster:alertable` rule is also deprecated and still deployed for one rollout step; it is deleted in a later change.
2. **Cloud Monitoring snoozes**: a snooze that filters on a metric label (such as the cluster `_id`) can target only one policy, so one cluster needs one snooze per policy. There is also no provisioned way to apply one today. Nothing in `gcp-hcp-infra` creates snoozes, and the repository grants no role with `monitoring.snoozes.create`. The runbooks tell on-call to create one by hand in the console. That `cluster_id` filters match our policies is not yet verified, and a snooze stops the incident from being created, so the outage is not recorded. GCP-1626 tracks the approved way to snooze.
3. **A reconciler that writes silences from cluster status** (ROSA's newer approach): ROSA writes Alertmanager silences. On Cloud Monitoring the equivalent is a snooze, so the same one-policy limit applies.
4. **A filter written into each rule** (ARO HCP): every new alert has to remember it, and `make test-alert-contract` cannot enforce it.
5. **Fail-open suppressed list** (chosen): one recording rule lists only the suppressed clusters; every per-cluster policy joins it with `unless`.

## Decision Rationale

* **Justification**:
  * `unless on(_id) (hcp:cluster:suppressed > 0)` drops a cluster only when a suppression series exists for it. No series means the cluster pages, so a failed scrape or export cannot mute real alerts through suppression. The same failure can still stop a lifecycle timeout alert from firing, because that alert reads a metric from the same collector (see Constraints and Residual risks).
  * Each reason is an independent `or` branch. A cluster suppressed for two reasons has two series and the join does not change. A new reason is a new branch and needs no change to any alert query. Multiplying per-reason 0/1 gates cannot do this, because installing and deleting exist only while the state holds, and a missing factor would drop the cluster.
  * The `> 0` is required. The rule ends in `or vector(0)` so the metric always has a data point (see Constraints). That fallback has no `_id` and value `0`; `> 0` drops it so it cannot suppress an alert series that also lacks `_id`.
  * `make test-alert-contract` fails any rendered policy without the join unless it is listed in `SUPPRESSION_EXEMPT` with a reason. Valid reasons: the alert is not about one hosted cluster, it watches the suppression data itself, or it must fire in one suppressed state (a reason-filtered join).
* **Evidence**:
  * **ROSA** (`openshift-online/rosa-rhobs-rules`, `resources/tenant-rules/hcp/observability.yaml`, checked 2026-12-21; the install-timeout alert name and the upgrade behaviour are from the same research and were not re-verified when this doc was written): `sre:hcp:alerts_suppressed = hypershift_cluster_waiting_initial_availability_duration_seconds or hypershift_cluster_alerts_disabled or hypershift_cluster_deleting_duration_seconds`, and alerts end in `unless on (_id) sre:hcp:alerts_suppressed`. Install timeout alert: `HCPInstallTimeout15m`. Upgrades are not suppressed. `hypershift_cluster_alerts_disabled` is not emitted by HyperShift; ROSA produces it on its side.
  * **ARO HCP** (`Azure/ARO-HCP`): deletion only, written into each rule with `unless on (...) (hostedClusterAPI_deletion_timestamp_seconds > 0)`. No install, limited-support or silence suppression. A stuck delete fires `userJourneyClusterDeletionStuck` (older than 48 hours, severity 4). Upgrades are not suppressed.
  * **Gate on a dev management cluster** (GCP-1585, 2026-12-04): the `silence-cluster-alerts` label produced `hcp:cluster:suppressed{reason="silenced"}` in about 60 seconds, and the series cleared after the label was removed.
  * **State-change latency**, preliminary, from a throwaway cluster on an earlier implementation of the same mechanism (2026-12-02): the series appeared 19 to 49 seconds after a state change (install 19, limited support 46, silence 49, delete 35). It lingered about 5 minutes after a label was removed and about 9 minutes after install completed, which that implementation explained by two 5-minute lookbacks. The merged rule differs from that implementation, so these are indicative only. The end-of-delete tail was not measured. GCP-1586 records the final values.
* **Comparison**: alternatives 2 and 3 do not scale with alert count. Alternative 4 is ARO's approach and is not enforceable here. Alternative 1 fails closed.

### Lifecycle states

| State | Suppressed? | Signal | Timeout alert |
| --- | --- | --- | --- |
| Installing | Yes, reason `installing` | `hypershift_cluster_waiting_initial_availability_duration_seconds` | P2 after 15 minutes (ROSA's `HCPInstallTimeout15m`) |
| Deleting | Yes, reason `deleting` | `hypershift_cluster_deleting_duration_seconds` | P2 after 1 hour. This number is a guess with no ROSA or ARO precedent; revisit it once real GCP delete times are known |
| Updating | No | none | none |
| Limited support | Yes, reason `limited_support` | label `api.openshift.com/limited-support`, value must be `"true"` | none |
| Silenced | Yes, reason `silenced` | label `hypershift.openshift.io/silence-cluster-alerts`, any value, including `"false"` | none |

* **Timeout alerts are not hidden by their own reason.** The install timeout joins `hcp:cluster:suppressed{reason!="installing"}` and the delete timeout joins `{reason!~"installing|deleting"}`. HyperShift emits `waiting_initial_availability` with no deletion check, so a cluster deleted before it was ever available carries both reasons; a delete timeout that excluded only `deleting` would stay hidden by `installing`. These joins exclude only lifecycle reasons, so a `silenced` or `limited_support` series still hides a timeout alert. The regex form is a new case for the contract test and `alerts/README.md`, which document only a single `reason!="<reason>"` exemption.
* **Updating is not suppressed.** Neither ROSA nor ARO suppresses upgrades. An alert that fires during a normal upgrade is a bug in that alert, to be fixed in the alert. This is the design intent. A dev test with one z-stream upgrade is planned to confirm it and has not run (see Implementation status).
* **Already handled outside the gate.** The hosted cluster API prober (`hc-api-availability`) skips a cluster without the `hypershift.openshift.io/HasBeenAvailable` annotation and a cluster with a `deletionTimestamp`, so it writes no `api_up` sample for them.

### Alerts and lifecycle states

Every alert about one hosted cluster applies the join, and `make test-alert-contract` fails a policy that lacks it unless the policy is listed in `SUPPRESSION_EXEMPT` with a valid reason. New alerts therefore inherit suppression without per-alert design work. Because the suppressed list is the one place a state is defined, a new state is a new reason in the recording rule and needs no change to any alert query.

An alert may also avoid a lifecycle state on its own. The hosted cluster API prober, for example, writes no sample for a cluster that has not yet been available or that has a deletion timestamp. That is an optimization for that alert, not a replacement for the join.

If an alert pages during a normal lifecycle state, treat it as a bug in that alert. Fix the alert's query, or give it a reason-filtered join when it must fire in one suppressed state. Do not widen the gate.

### Residual risks

* **The skip-deletion annotation.** HyperShift removes the HostedCluster finalizer only after the control-plane namespace is gone, unless `hypershift.openshift.io/skip-delete-hosted-controlplane-namespace` is `"true"`. The `deleting` series therefore outlives every control-plane pod. Nothing on GCP sets the key (searched 2026-12-22: HyperShift upstream and the deployed pin, gecko, gcp-hcp-ctl, gcp-hcp, gcp-hcp-infra, kube-applier-gcp; the one `openshift/release` hit is an MCE test script). Someone with cluster-admin could set it by hand; the namespace is then retained and nothing is shutting down. No second signal is needed.
* **Loss of the HyperShift metrics blinds the timeout alerts.** The suppression series and the lifecycle metrics the timeout alerts read all come from the HyperShift operator collector. If its scrape fails, the join stops suppressing (fail-open) but the install and delete timeout alerts have no input series and cannot fire. As of 2026-12-23 no alert watches that scrape: the operator's job is not in `collectionLoss.expectedJobs` (`helm/charts/alerting-policies/values.yaml`), so `ScrapeTargetDown` and `ScrapeTargetVanished` do not cover it. Closing that gap is separate work from this decision.
* **Silence on presence.** `hypershift.openshift.io/silence-cluster-alerts` takes effect on any value. Runbooks must say so.
* **Who sets the suppression labels, and when, is not decided.** Installing and deleting need no label; HyperShift derives them. The two labels are for planned maintenance (`silence-cluster-alerts`) and limited support (`limited-support`).
  * Today only an identity with `roles/container.admin` (cluster-admin, per `docs/K8S_IAM.md`) can set them. No Cloud Workflow labels, annotates or patches a HostedCluster, so under zero operator access on-call has no sanctioned way to do it.
  * The runbooks that mention silencing carry `TODO(owner): how on-call applies a label without kubectl access`.
  * No process says when a cluster should be silenced or put in limited support. The option for who is a PAM-gated label workflow; there is no automated toggle until gecko has a limited-support concept.

### Manual controls: suppression labels and snoozes (not wired up)

Neither control has an approved, working path for on-call today (see Residual risks and alternative 2). This section records how each would affect alerts if we wire them up, so the decision is made against the same facts. The label column rests on the recording rule and the dev measurements cited above. The snooze column is Cloud Monitoring's documented behaviour as described in our runbooks; no snooze has been tested against our policies, and neither column has been tested for an open incident.

| | Suppression label on the HostedCluster | Cloud Monitoring snooze |
| --- | --- | --- |
| Scope | One cluster, across every per-cluster alert at once | One alert policy. Filtered on `cluster_id` it covers one cluster (not yet verified for our policies); unfiltered it covers every cluster on that management cluster |
| How it works | HyperShift exports the label as a metric, the recording rule lists the cluster, and each alert's `unless` join drops its series | Cloud Monitoring creates no alerts or notifications for the policy while the snooze is active and closes any that are open |
| Delay | About 60 seconds to take effect (measured on dev). It may linger for minutes after removal (preliminary) | Immediate, from the snooze start time |
| End | None. The cluster stays silenced until someone removes the label | Ends at the snooze end time |
| Depends on | The HyperShift metric pipeline. If it fails, the list is empty and the cluster pages (fail-open) | Nothing in our pipeline |
| Exceptions | A reason-filtered join lets an alert fire only through the reasons it excludes, so a lifecycle timeout ignores its own lifecycle reason. The label does hide a lifecycle timeout, because the join does not exclude `silenced` or `limited_support`. `limited-support` needs the value `"true"`; `silence-cluster-alerts` works with any value | None; it silences whatever the policy covers |
| Record of the outage | The alert series is excluded, so no incident is created | The incident is not created, so the outage is not recorded |

* A label that nobody removes silences a cluster indefinitely. If we wire the label up, the process needs an owner, a reason and a review date. A snooze expires by itself.
* A snooze is the better fit for a time-boxed window on one policy. The label is the better fit for one cluster across every alert.

## Implementation status

Updated as the work lands. Last updated 2026-12-23.

* **Done (GCP-1585):** the `hcp:cluster:suppressed` rule with the `limited_support` and `silenced` reasons, the join in every per-cluster policy, and the contract test.
* **Planned (GCP-1586):** the `installing` and `deleting` reasons, the 15 minute and 1 hour timeout alerts, and a dev lifecycle run (create, label survival, z-stream upgrade, delete) whose measurements replace the preliminary latency numbers above.
* **Open, answered by that dev run:**
  * Does a manually applied label survive reconciliation by gecko and kube-applier? Predicted yes: kube-applier applies with server-side apply, `Force=true`, field manager `gcp-hcp-kube-applier`, which does not remove fields owned by another manager, and gecko sets three labels, all under `gcp.managed.openshift.io/`. Not yet tested.
  * Does a z-stream upgrade page any hosted cluster alert?
* **Open decision:** whether on-call may remediate a stuck timeout. The `release-finalizers` workflow (PAM-gated, never starts a deletion, age-guarded, dry-run by default) is the only existing candidate, and only for a stuck delete. See GCP-1461.

## Consequences

### Positive

* Routine installs, deletes, silences and limited-support clusters do not page, with one rule to maintain.
* A failed HyperShift scrape cannot mute real alerts through suppression (fail-open). It can still stop lifecycle timeout alerts from firing, because they read the same metrics.
* A new suppression reason is one new `or` branch. A new alert gets the join from `make test-alert-contract` failing without it.
* A cluster stuck installing or deleting still pages through its P2 timeout alert, unless an engineer has also silenced it or put it in limited support.

### Negative

* Suppression lags a state change by up to a minute and may linger for minutes afterwards (preliminary: about 5 minutes after a label is removed; GCP-1586 measures the final values). A real fault in that window is hidden.
* An alert on a cluster that is genuinely failing while labelled `silenced` or `limited_support` is hidden by design.
* Failing open means a failed scrape lets a silenced cluster page. That is the intended trade.
* The 1 hour delete timeout is unvalidated.
* Nobody is yet designated to set the two labels, and there is no sanctioned production path to do it.

## Cross-Cutting Concerns

### Reliability:

* **Resiliency**: fail-open by construction. A cluster with no series on the list pages; missing data never suppresses an alert. Missing data can still stop an alert from firing, including a lifecycle timeout alert.
* **Observability**: an alert that needs to know a cluster exists, whatever its state, joins `hcp:cluster:inventory` (every cluster the operator reports). The suppression rule lists only suppressed clusters and cannot serve as an inventory.

### Security:

* The suppression labels are an alert-muting control. Only cluster-admin can apply them, and `silence-cluster-alerts` silences on any value.

### Operability:

* Runbooks state the label value rules. `alerts/README.md`, "Suppression" in `gcp-hcp-infra` is the authoring guide.

## Related Documentation

* [integrated-alerting-framework.md](integrated-alerting-framework.md)
* [hosted-cluster-api-synthetic-monitoring.md](hosted-cluster-api-synthetic-monitoring.md)
* `gcp-hcp-infra`: `helm/charts/alerting-policies/templates/recording-rule-suppressed.yaml`, `alerts/README.md`
* [GCP-1585](https://redhat.atlassian.net/browse/GCP-1585), [GCP-1586](https://redhat.atlassian.net/browse/GCP-1586), [GCP-1676](https://redhat.atlassian.net/browse/GCP-1676) (PagerDuty alert contract)
