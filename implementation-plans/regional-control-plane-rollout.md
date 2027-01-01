# Regional Progressive Control-Plane Upgrades Implementation Plan

## Purpose

Limit how many control-plane upgrades Gecko may have in progress at a time in a
region, based on the [regional progressive rollout proposal](https://docs.google.com/document/d/15mWG1MMRGU5UYnFiQn4zyo8YOLhfFBYr/edit).

This delivery covers the regional concurrency part of Milestone 2 in the
[Hosted Cluster Upgrade Controllers Implementation Plan](hosted-cluster-upgrade-controllers.md).

- Set the maximum number of simultaneous control-plane upgrades for each GCP region.
- Count automatic, customer-requested, and administrator-requested upgrades through
  Gecko toward the same regional maximum.
- Keep existing version selection, maintenance, health, and IAM checks.

Unchanged behavior: existing Gecko controllers resolve and apply the release
image. HyperShift and OpenShift's Cluster Version Operator (CVO) perform the
upgrade and report its progress.

A region may contain multiple management clusters. For example, a regional limit
of two allows two control-plane upgrades in total across those management
clusters.

Each region runs one control-plane upgrade controller deployment against one
private API that sees Clusters across all of the region's management clusters.
`ControlPlaneRolloutPolicy/regional-default` is the per-region singleton.
The initial limit is one concurrent control-plane upgrade per region; raise it
per region based on the number of Clusters and observed upgrade duration.
Revisit the singleton-status storage model before raising the limit materially.

With a limit of one, regional rollout time is about the number of Clusters ×
(upgrade duration + soak, if adopted). Confirm this cadence is acceptable
before production.

A **slot** is permission for one control-plane upgrade attempt to proceed.
A **reservation** is its durable record. Retries use the same reservation.

This delivery does not add a platform upgrade default, rollout waves, canaries,
cross-region promotion, automatic release-wide pause, or NodePool upgrades.
Initial cluster installation does not consume a slot. Direct HostedCluster
changes outside Gecko are outside the enforced request path; already-running
upgrades must still be counted.

## Controllers

### Existing control-plane upgrade controller

Responsible for:

- checking target eligibility and customer maintenance controls;
- requesting a regional slot before approving an upgrade;
- leaving eligible requests pending when capacity is full;
- observing progress, failure, and completion through existing feedback.

Extend its existing `WithAdmissionGate` integration. `AdmissionGate` currently
has signature `func(context.Context, *privatev1.Cluster, string) (bool, error)`
in `controllers/controlplaneupgrade/controlplaneupgrade_controller.go`.
Change the signature to return the reservation identity along with the
admission result and error. The gate reserves a slot and returns that identity;
the upgrade controller saves the reservation reference and approval on the
Cluster in a single conditional update.

### Regional capacity coordinator

Add a capacity package and policy reconciliation to the existing upgrade
controller process.

Responsible for:

- recovering reservations and counting upgrades already running;
- reserving slots through conditional API updates;
- selecting critical requests first, then by waiting time and Cluster UID;
- retaining reservations through retries, errors, and restarts;
- releasing reservations after verified completion or safe cancellation.

Use direct API reads for coordination. Cached counts, worker counts, and leader
election do not enforce a shared regional limit.

### Existing HC controller

Responsible for:

- checking the reservation before committing an upgrade for delivery;
- preserving the existing IAM authorization and dispatch boundary;
- applying the resolved image through the existing transport;
- reporting HostedCluster feedback.

The coordinator does not apply releases. HyperShift and CVO continue to perform
the rollout. Use the existing controller deployments.

## Existing components

The following paths are in the Gecko repository.

| Component | Location | Change |
| --- | --- | --- |
| Private platform API | `platform-api/api/private/v1` | Add the regional policy and private Cluster reservation reference |
| Upgrade approval | `controllers/controlplaneupgrade/controlplaneupgrade_controller.go` and `inline.go` | Change `AdmissionGate` to return reservation identity; save the Cluster reference and approval in one conditional update |
| Upgrade completion | `controllers/controlplaneupgrade/inline.go` | Reuse `upgradeReadyToComplete` and add attempt-specific evidence for slot release |
| HC dispatch | `controllers/hc/upgrade.go` | Extend `persistDispatchBoundary` to check and bind capacity |
| IAM dispatch checks | `controllers/util/catalog/dispatch.go` | Reuse `DispatchIntent`, `EvaluateDispatch`, and existing IAM authorization records |
| HostedCluster feedback | `controllers/hc/hc_controller.go` and `controllers/client/transport/firestore/status.go` | Carry the minimum evidence needed to match completion to the dispatched attempt |
| Controller wiring | `controllers/cmd/controlplaneupgrade/cmd.go` | Add coordinator wiring, direct reads, watches, and recovery |
| Deployment | `helm/charts/gecko-control-plane-upgrade/` | Add policy configuration and explicit enforcement settings |

Reuse existing storage revision checks, release validation, IAM authorization,
and upgrade observation. Add regional reservation checks through the existing
admission hook and use `WaitingForUpgradeCapacity` when the regional limit is full.

## 1. Regional policy and reservations

### 1.1 API changes

Add a private, cluster-scoped `ControlPlaneRolloutPolicy` named
`regional-default`. Keep this name for the deployment's single regional policy;
it does not introduce selectable policies per Cluster or channel. Reject other
names. The region comes from the deployment, not the resource name.

This policy controls regional concurrency. The existing Cluster
`spec.maintenance` still controls upgrade timing and critical-version pins;
the regional policy does not duplicate those controls.

| Field or record | Purpose | Owner |
| --- | --- | --- |
| `spec.maxConcurrentUpgrades` | Explicit nonnegative regional limit | Infra GitOps |
| Occupied-slot index in policy status | Conditional allocation point; rebuilt from Cluster records during recovery | Capacity coordinator |
| Private Cluster reservation reference | Durable held-slot record for the attempt, policy, and target | Upgrade controller, through the reviewed dispatch/recovery protocol |
| `capacityWaitStartTime` on each Cluster | Order eligible requests within the same priority | Upgrade controller |

The durable held-slot record is the private reservation reference in each
Cluster's status: policy UID, attempt ID, target, and `reservedTime`.
Follow the Kubernetes ResourceQuota pattern: these Cluster records are the
source for rebuilding policy usage. Policy status is the shared index
where conditional updates decide who gets the last slot. It is not the only
copy of held-slot information. Rebuild that index from Clusters during startup
or policy recreation, before admitting new work.

Gecko's API conventions require all status to be reconstructable. The protocol
review must also show how a missing Cluster reservation reference is recovered
from upgrade approval, dispatch records, and observed rollout state. If the
evidence is incomplete, block new admission until accounting is recovered;
missing status must never be treated as proof of a free slot.

API shape, following [Gecko API conventions](https://github.com/openshift-online/gecko/blob/main/platform-api/API-CONVENTIONS.md):

- `spec.maxConcurrentUpgrades`: `int32`, `+required`, no `omitempty`,
  `Minimum=0`, and an explicit `Maximum` agreed with the regional scale bounds.
- Reservation list: `+listType=map`, `+listMapKey=clusterUID`, one active
  attempt per Cluster, and bounded `MaxItems`. Allow accounting for adopted
  upgrades without truncating the index when usage exceeds the configured limit.
- Timestamps use `metav1.Time` and names ending in `Time`, including
  `reservedTime` and `capacityWaitStartTime`.
- Bound all new strings with `MaxLength`. Keep all new fields private, omit
  `+orlop:public`, and explain why in field comments with "Private API only."
- The Cluster waiting time is private and owned by the upgrade controller.
  Its exact original value cannot be rebuilt; losing it weakens fairness only,
  never slot accounting or safety.
- Add `+kubebuilder:subresource:status`; preserve status during spec updates.
- Public `WaitingForUpgradeCapacity` messages explain that the request is
  waiting without exposing queue position or other customers.

Zero capacity stops new reservations. Lowering the limit below current usage
retains every existing reservation and blocks new starts until usage falls below
the limit. Counting already-running upgrades may temporarily exceed the limit.

Each reservation records:

- Cluster namespace, name, and UID;
- a stable upgrade-attempt ID;
- source and target versions and channel identity;
- `reservedTime` and policy UID;
- a link to the existing exact payload and IAM dispatch identity.

For example, Cluster A requests version `4.23.8`:

- It reserves one regional upgrade slot.
- If delivery fails and retries, it keeps the same slot.
- If the upgrade is safely cancelled before dispatch, its slot is released.
- If `4.23.8` is requested again later, create a new upgrade attempt and reservation.

Give each attempt a unique ID so old requests or feedback cannot be confused
with the new upgrade.

Keep this resource and its reservation data out of public discovery, schemas,
routes, and customer authorization.

Record `capacityWaitStartTime` on each waiting Cluster. For example, if
non-critical Cluster A starts waiting at 10:00 and non-critical Cluster B at
10:05, prefer A when a slot becomes available, provided it is still eligible.
A critical request takes priority over both, as described in section 1.3.

Register the resource through the existing discovery and storage pattern.
Follow `platform-api/API-CONVENTIONS.md` for field bounds, optional fields,
list semantics, and ownership. Reject duplicate reservations and preserve
controller-owned status during main-resource updates.

For example, the regional limit is two and Clusters A and B are upgrading.
Their private Cluster reservation records survive loss of the policy's index.
If the policy is recreated, recount those records and rebuild the index before
admitting C or D. Include reservations referring to the previous policy UID;
do not ignore them because the new policy has a different UID. Resolve the safe
association with the recreated policy through the recovery protocol.

As additional protection, use Orlop's `ValidateDelete` hook to reject policy
deletion while any Cluster holds a reservation. Its validation reads only the
platform API's own storage. Deletion protection supports recovery; it is not
the only safeguard against resetting occupied slots.

When capacity checks are enabled, if the policy is missing, cannot be read, has
invalid settings, or is being deleted, leave new upgrade requests waiting.
Already-started upgrades continue, and controllers keep observing and retrying
them.

### 1.2 Reservation updates

For example, the regional limit is two. Cluster A is already upgrading. B is a
critical request waiting since 10:05; C is a non-critical request waiting since
10:00. One slot is available, and B has priority.

1. Before admitting new work, recover saved reservations and finish counting
   upgrades already running, including A.
2. Read waiting Clusters directly from the API and recheck their eligibility.
   Select B using the priority rules in section 1.3. A worker handling C must
   leave C waiting, even if that worker reaches the API first.
3. Two workers may both recover the selected request for B. Both read A's
   reservation and policy `metadata.resourceVersion=10` directly from the API.
4. The first adds B's reservation using version `10`; the saved policy now has
   a new resource version, shown here as `11`. The second worker's update using
   version `10` is rejected. It rereads the policy, finds B's reservation, and
   reuses it instead of reserving another slot.
5. Before approving B's target, for example `4.23.8`, read B again. Check that
   it is the same Cluster, still requests `4.23.8`, and is still eligible to
   upgrade. If it has changed, do not
   approve the old request; follow the cancellation rules for its reservation.
6. Return B's reservation identity through the changed `AdmissionGate` result.
   Save B's reservation reference and upgrade approval in one update using B's
   fetched resource version. If B changes during this update, the API rejects
   it; reread B and repeat the checks.
7. If the controller restarts after reserving B's slot but before saving its
   approval, find B's existing reservation and finish the checks and approval.
   Do not reserve another slot.

`metadata.resourceVersion` identifies the object revision that was read. Sending
it with an update means "save this only if nobody has changed the object since
I read it." Always use the nonempty value returned by the API.

On later retries, B continues using the same reservation. C remains waiting
until a slot is safely released.

The policy allocation and Cluster approval are separate writes. During recovery,
finish or safely revoke any allocation whose Cluster update was interrupted.
Rebuilding the policy index must also prevent a paused worker from approving
an old, discarded allocation after its slot has been reused. Finalize this
handoff with the state-transition and inventory-barrier decisions below.

Verify storage-level conditional updates through the actual private API and
`/status` path. A read-before-write check alone does not prevent two workers
from taking the last slot.

Before implementing release or reclamation, review a state diagram showing
reservation, approval, IAM authorization, dispatch, cancellation, and release.
Specify the version checks and owning writer for each transition.

### 1.3 Selecting the next request

When a slot is available, read waiting Clusters directly from the API, not from
cache. Recheck their eligibility and select in this order:

1. Critical requests.
2. Waiting time, oldest first within the same priority.
3. Cluster UID as the stable tie-breaker.

Only the selected Cluster may take the slot. Other workers leave their Cluster
waiting. Racing to update the policy without this selection must not allow a
different request to win. Recompute selection after an allocation conflict.

A request is critical when its candidate version equals a valid
`spec.maintenance.criticalUpgrade` pin. Reuse `overrideCondition` in
`controllers/controlplaneupgrade/maintenance.go` and `isValidCriticalPin` in
`target.go`: the pin must be a strictly newer z-stream release in the same
major/minor as the completed version. Existing target and health checks still
apply.

Priority follows the version, regardless of request source. Automatic and
customer-requested upgrades to a critical version receive the same priority.
Invalid, expired, or no-longer-applicable pins receive normal priority. The
current pin has no separate expiry timestamp; a pin that is no longer a valid
newer z-stream target has no critical priority.

## 2. Upgrade approval and dispatch

### 2.1 Upgrade sequence

```mermaid
sequenceDiagram
    autonumber
    participant Upgrade as Upgrade controller
    participant Capacity as Capacity coordinator
    participant Policy as Regional policy
    participant Cluster as Gecko Cluster
    participant HC as Existing HC controller
    participant HS as HyperShift / CVO

    Upgrade->>Upgrade: Check target, maintenance, health, and IAM eligibility
    Upgrade->>Capacity: Request slot for this attempt
    Capacity->>Capacity: Select eligible waiter by critical priority, age, and UID
    Capacity->>Policy: Recover or conditionally create reservation

    alt Capacity unavailable
        Capacity-->>Upgrade: Wait
        Upgrade-->>Cluster: Report waiting reason
    else Slot reserved
        Capacity-->>Upgrade: Return reservation identity
        Upgrade->>Cluster: Conditionally record reservation reference and approval
        Note over Cluster,HC: Existing resolution path supplies the release image
        HC->>HC: Verify reservation, payload, and IAM authorization
        HC->>Cluster: Conditionally commit dispatch
        HC->>HS: Deliver release through existing transport
        HS-->>HC: Report progress, health, and completed version
        HC-->>Cluster: Persist observed feedback
        Upgrade->>Capacity: Report matching healthy completion
        Capacity->>Policy: Conditionally release this attempt's slot
    end
```

### 2.2 Control-plane reconciliation

1. Recover the active attempt and its reservation before considering a new one.
2. Continue observing any active upgrade. Do not select another target.
3. For a new request, retain existing target, channel, health, IAM, and
   source-specific timing checks. IAM-blocked requests do not take fresh slots.
4. Request capacity through the changed `AdmissionGate`, which returns the
   reservation identity along with admission and error results. The coordinator
   selects the next eligible request using section 1.3. Customer intent may
   already be in spec; preserve that request while upgrade approval waits.
5. When full, report `WaitingForUpgradeCapacity` and requeue with bounded delay.
   Use distinct waiting reasons for an unavailable policy or incomplete startup
   inventory. Do not promise exact queue positions.
6. Once reserved, refetch the Cluster and save its returned reservation reference
   and approval in a single conditional update. Preserve automatic versus
   customer request ownership. The gate does not independently write approval.
7. Allow the existing version-resolution path to resolve the approved target.
8. Before first delivery, have the HC controller verify the matching policy UID,
   reservation, Cluster UID, attempt, target, and payload.
9. Extend `persistDispatchBoundary` so the Cluster update binds capacity,
   IAM authorization, and the submission marker together where applicable.
10. Deliver through the existing transport and observe until completion or safe
    pre-dispatch cancellation.

Reserve capacity before saving the IAM authorization that permits delivery.
Once saved, that authorization may already allow retrying the same target even
when an external write has not been confirmed.

Approved attempts keep their target and slot across retries. Preserve existing
`WIFConfigUpdateRequired` and `VersionIAMUnavailable` behavior, including the
configured IAM enforcement mode. Capacity activation does not enable IAM
enforcement as a side effect.

Critical maintenance overrides, whether automatic or customer-requested,
bypass customer timing and take priority for the next available slot, ahead
of non-critical waiters; ties are ordered by waiting time, then Cluster UID.
They never preempt an attempt that holds a slot and never exceed the regional
limit. Operators admit urgent work during an incident by temporarily raising
the limit.

The current `inline.go` checks maintenance overrides only for automatic sources.
Extend the critical-priority check and its customer-timing bypass to
customer-requested targets as well.

Ordinary maintenance of an already-completed release does not acquire a new
upgrade slot.

## 3. Completion, cancellation, and recovery

### 3.1 Completion

Reuse `upgradeReadyToComplete`. Release capacity only when feedback proves this
attempt completed successfully:

- the observed Cluster and HostedCluster identity match the attempt;
- desired and completed versions match the active target: the approved target
  for Gecko-initiated work, or the current adopted target for observed work;
- completion evidence matches the dispatched revision and, where available,
  the approved release image;
- required availability is True, degradation is False, and
  `ClusterVersionProgressing=False`;
- no recorded upgrade failure or uncertain delivery remains.

For example, Cluster A is upgrading to `4.23.8` and Cluster B is waiting:

1. While A is upgrading, keep its slot reserved.
2. When fresh feedback for A's current attempt reports `4.23.8` completed and
   the control plane healthy, release A's slot after any agreed soak.
3. B can then reserve the available slot and start its upgrade.

If A completed `4.23.8` during an older attempt, that old success does not release
the current slot. The feedback must belong to the upgrade being tracked now.

Historical success for the same version is insufficient. Missing, Unknown, or
stale required feedback retains the slot. A recent reconcile time,
`LastTransitionTime`, or rewritten Gecko generation does not establish freshness.

First determine whether existing transport desire/status revisions can supply
the needed evidence. Add only the minimum private feedback fields required.
NodePool completion does not control release of a control-plane slot.

A healthy observation period after completion, or **soak**, remains an open
decision. If required, persist its start and reset it on unhealthy, Unknown, or
stale feedback. Preserve it through restart only when continuity is proven.
Keep public completion and private slot ownership distinct if soak holds the
slot after `CompletedTime`. A later attempt must not inherit the old attempt's
capacity permission.

### 3.2 Cancellation and delivery errors

| Situation | Reservation behavior |
| --- | --- |
| Preparation cancelled and dispatch durably prevented | Release after intent cleanup finishes |
| Dispatch committed or delivery outcome uncertain | Retain and retry the same attempt |
| Explicit release rejection, stall, or degraded rollout | Retain and report the error |
| Missing or stale feedback | Retain and keep observing |
| Verified healthy completion, including soak if selected | Release exactly once |
| Cluster deleted or replaced | Retain until old execution and transport cleanup are proven |

A degraded, stalled, or rejected attempt holds its slot until it recovers or
an operator acts. Never release a slot automatically on degradation: the cause
may be the release itself. With a limit of one, this intentionally pauses new
starts in the region. Operator options, safest first:

1. Fix the Cluster so the attempt completes normally.
2. After confirming the failure is specific to that Cluster and not the release,
   temporarily raise the limit through GitOps so others can proceed. Keep the
   held reservation counted.
3. Retire the reservation only with evidence that no delivery is in flight or
   can restart. The recovery procedure in open decision 8 is required before
   production enablement.

For example, Cluster A has a slot but its upgrade has not been delivered yet:

1. One worker tries to cancel A while another tries to start delivery.
2. Both update the same Cluster using its resource version, so only one change
   can succeed.
3. If delivery wins, keep A's slot, even if transport confirmation is missing.
4. If cancellation wins, the dispatch commit fails and the HC controller must
   not call transport `Apply` for that request.
5. Only then can Cluster B use the released slot.

In `controllers/hc/upgrade.go`, `applyResources` calls `persistDispatchBoundary`
before transport `Apply`. A successful boundary write returns for another
reconcile before delivery; a conflict also returns without `Apply`, and other
write failures return an error without `Apply`. Cancellation must compete with
this conditional Cluster write, including its attempt state.

The remaining risks to close are a send path that runs before the boundary
commit, and a previously saved IAM authorization that already permits retrying
delivery. Account for both before treating cancellation as safe. Require
Firestore attempt/revision checks in `Apply`/`BulkWriter.Set` only if these
risks cannot be closed at the Cluster boundary.

Preserve the existing automatic catalog wait and cancellation behavior. A
catalog-wait timeout does not expire a reservation that may already be in use.
Failed customer intent remains available for customer correction.

Do not release slots on timeout, policy loss, an error condition, or Cluster
NotFound alone. Do not add automatic reservation expiry or unrestricted
reservation-deletion tooling.

### 3.3 Restart and existing upgrades

- Complete a coordinated inventory of active upgrades before allowing new
  reservations after enablement or restart.
- Recount held reservations from Cluster records and rebuild the policy's
  occupied-slot index during startup or recreation. Count surviving records
  for an old policy UID as well as the current UID before admitting new work.
- Recover missing Cluster reservation status from approval/dispatch evidence
  and observed rollout state. If the evidence is incomplete, retain the
  admission block and recover accounting before declaring slots free.
- Recover interrupted policy/Cluster updates without duplicating reservations.
  Revoke stale grants from a previous inventory before reusing their capacity;
  a delayed approval writer must not restore them.
- Reconcile reservations for deleting or missing Clusters independently of the
  Cluster reconciler's early-return path.
- Coordinate deletion with the existing finalizer and transport cleanup.
  A new Cluster with the same name does not own the old UID's reservation.
- Count externally started upgrades through existing adoption behavior.
  Preserve its observation-only lock and valid forward target changes without
  freeing the slot or granting new Gecko dispatch permission.
- Keep watching progress when capacity is zero, policy settings change, catalog
  data ages out, or no new request is eligible.
- Remove only the matching Cluster UID and attempt during release. Preserve
  other reservations and concurrent policy-spec changes.

Use policy and Cluster watches plus periodic reconciliation for recovery.
Keep `ValidateDelete` protection as an additional guard while Cluster records
allow policy status to be rebuilt.

## 4. Configure and enable per region

Use the existing Gecko chart and regional Argo application.

Add:

- explicit capacity-enforcement settings for both the upgrade controller and
  HC installer;
- an explicit regional limit and the singleton policy;
- coordinator policy read/status permissions and the HC installer's required
  policy-read and reservation-reference permissions;
- metrics for limit, occupied slots, eligible waiters, wait and upgrade duration,
  and stuck or uncertain reservations;
- alerts and a runbook for policy loss, zero or lowered limits, restart recovery,
  and orphaned resources.

Controllers do not need policy-spec write permissions. Customers must not see
other customers' reservation data. Keep customer and attempt IDs out of fleet
metric labels; use private structured logs for diagnosis.

Before the infra change lands, the platform operator responsible for development
enablement creates the singleton through the private API using an authorized
operator identity. Controllers do not create it or write its spec. Once the
regional GitOps configuration lands, that configuration owns the policy spec.

Protect controller-owned status from GitOps replacement and define pruning and
deletion behavior. Configure the existing infra application at
`gcp-hcp-infra/argocd/config/region/gecko-control-plane-upgrade/template.yaml`.
Follow that repository's guidance and run `uv run argocd/scripts/render.py`
for its configuration change.

Before production enablement, require alerts on slot-hold duration, with a
threshold of about twice the expected control-plane upgrade duration, and
immediate alerts when a reservation holder reports a degraded, rejected, or
stalled rollout. Require a runbook for temporary limit increases, including a
fast path for the infra change and Argo sync, and evidence-based reservation
retirement.

### Enablement sequence

1. Deploy compatible API and controller versions with capacity enforcement
   disabled.
2. Replace all older upgrade and installer writers before claiming enforcement.
3. Create the policy with `maxConcurrentUpgrades: 0`. This setting alone does
   not block starts while enforcement is disabled.
4. Enable capacity enforcement in both the HC installer and the upgrade
   controller. Capacity zero now blocks every new first delivery; already
   dispatched upgrades continue and are observed.
5. Take inventory of existing upgrades into durable Cluster reservation records,
   rebuild the policy index, and confirm every supported Gecko upgrade path
   performs capacity checks. Keep the startup inventory barrier closed until
   accounting is complete.
6. Set development capacity to one.
7. Start an automatic and a customer request on two eligible Clusters. Verify
   only one dispatches and the other waits.
8. Complete the active upgrade and verify exactly one slot is released before
   the next request starts.
9. Test recovery and operational controls before broader regional enablement.

Set production limits explicitly for each region. Setting capacity to zero
pauses new starts while observation and accounting continue. Do not remove the
policy or downgrade to unrestricted controllers as routine rollback.

## Delivery order

1. **Verify storage and agree the protocol.** Run existing backend concurrency
   tests and review the reservation-to-dispatch, cancellation, deletion, and
   completion rules.
2. **PR 1: Private regional policy API.** Add types, validation, storage
   registration, status ownership, deletion protection, and generated artifacts.
3. **PR 2: Capacity coordinator and recovery.** Add reservation allocation,
   private Cluster reservation references, request fairness, inventory, and recovery.
4. **PR 3: Upgrade and HC integration.** Wire approval and dispatch checks,
   required transport protection, completion evidence, and slot release.
5. **PR 4: Configure and enable per region.** Add chart values, permissions,
   metrics, runbooks, development validation, and a separate infra change.

The API may merge before enforcement. Keep enforcement disabled until both
controller paths and required delayed-write protection are complete.

## Validation

Test at least:

- private discovery, public absence, singleton validation, required limits,
  reservation bounds, duplicate identity, deletion protection, and field ownership;
- preservation of private reservation references during public Cluster updates;
- multiple workers competing for the last slot;
- a worker bypassing waiter selection cannot take the selected Cluster's slot;
- a critical request waiting behind older non-critical requests gets the next slot;
- a customer-requested upgrade to a critical version gets the same priority;
- a running attempt is never preempted by a critical request;
- an invalid or expired critical pin gets normal priority;
- automatic, customer, and administrative requests sharing capacity across
  management clusters, namespaces, channels, and target versions;
- zero capacity and a limit lowered below current usage;
- a degraded holder keeps its slot, and raising the limit admits the next waiter
  while the held reservation stays counted;
- enablement with capacity zero blocks new first deliveries while in-flight
  observation continues;
- restart after reservation, approval, saved IAM authorization, and uncertain delivery;
- cancellation competing with dispatch, delayed approval, and late transport writes;
- missing policies, policy recreation, and Cluster deletion/recreation;
- rebuilding policy status from Cluster reservations, including old policy UIDs,
  interrupted handoffs, and delayed approval writers;
- adopted upgrades and valid externally advanced targets;
- stale previous-attempt feedback, repeated target versions, missing health,
  release rejection, recovery, healthy completion, and optional soak;
- idempotent release, fairness, and admission of the next eligible request;
- initial installation and ordinary completed-release maintenance staying
  outside upgrade admission.

Use deterministic competing-worker tests against a version-enforcing store.
Run the existing memory and Spanner revision tests, private API/status conflict
tests, and `TestPostgresStore_UpdateRevisionCAS` against an isolated PostgreSQL
test database. A skipped database test or fake-client success does not prove
backend concurrency. Use injected time for freshness/soak tests and run the Go
race detector on affected concurrent packages as appropriate.

For API changes, run `make -C platform-api generate` twice and verify the second
pass is unchanged. Inspect private/public generated changes, preserve sibling
module directory replaces, and follow the README module publication process.
For chart changes, lint and render disabled, zero-limit, positive-limit, and
invalid configurations.

Before implementation handoff, run the applicable checks required by
[Gecko's AGENTS.md](https://github.com/openshift-online/gecko/blob/main/AGENTS.md).

Record skipped checks and reasons. In development, exercise restarts, conflicts,
uncertain delivery, policy changes, and delayed workers with real reconciler
paths. Record which cross-cluster combinations were tested live and which only
in integration tests.

## Open team decisions

Decided:

- The initial regional concurrency limit is one.
- Critical requests get priority without preemption or a regional-limit bypass.
- Priority follows the critical version regardless of request source.
- Degraded, stalled, or rejected attempts retain their slots until recovery or
  operator action.
- The operator lever for admitting urgent work is a temporary limit increase.

Still open:

1. With an initial limit of one, what per-region scale bounds, schema maximums,
   and policy-index storage limits support later increases?
2. What exact state transitions and ownership connect reservation, approval,
   IAM authorization, dispatch, cancellation, and recovery of the two-object
   handoff? How are missing Cluster reservation records reconstructed safely?
3. Can all send paths and previously saved IAM retry authorizations be protected
   at the Cluster boundary? If not, what transport checks are required before
   retiring attempts or deleting Clusters?
4. How is `ValidateDelete` protection wired safely, and how are surviving Cluster
   reservations associated with a recreated policy before reopening admission?
   Policy usage is rebuilt from those records rather than reset to zero.
5. What startup inventory barrier prevents workers from admitting new work
   before all existing upgrades are counted and invalidates stale allocation
   grants before their capacity can be reused?
6. What feedback proves that completion belongs to this attempt and payload?
7. Is healthy completion sufficient, or is a continuous healthy soak required?
   If required, what duration and reset behavior apply? At limit one, soak adds
   directly to the time needed to upgrade the region serially.
8. Required before production enablement: what recovery procedure and evidence
   allow an operator to retire a stuck or orphaned reservation safely?

Platform default promotion, rollout waves, automatic release-wide pause, and
Cincinnati emergency controls remain separate parts of the broader Milestone 2.
A concurrency limit bounds simultaneous upgrades; it does not by itself stop
cumulative exposure to an unhealthy release.
