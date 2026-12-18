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
- Existing Gecko controllers resolve and apply the release image.
- HyperShift and OpenShift's Cluster Version Operator (CVO) perform the upgrade
  and report its progress.

A region may contain multiple management clusters. For example, a regional limit
of two allows two control-plane upgrades in total across those management
clusters.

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

Extend its existing `WithAdmissionGate` integration.

### Regional capacity coordinator

Add a capacity package and policy reconciliation to the existing upgrade
controller process.

Responsible for:

- recovering reservations and counting upgrades already running;
- reserving slots through conditional API updates;
- choosing the oldest currently eligible requests, with a stable tie-breaker;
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
| Upgrade approval | `controllers/controlplaneupgrade/inline.go` | Reserve capacity before `approveUpgrade` grants approval |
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
`regional-default`. Reject other names.

| Field or record | Purpose | Owner |
| --- | --- | --- |
| `spec.maxConcurrentUpgrades` | Explicit nonnegative regional limit | Infra GitOps |
| Active reservations in policy status | Durable accounting for occupied slots | Capacity coordinator |
| Private Cluster reservation reference | Connect an upgrade attempt to its policy and reservation | Controller protocol, with one writer per field |
| Persisted request waiting time | Prefer older eligible requests after restart | Upgrade controller |

Zero capacity stops new reservations. Lowering the limit below current usage
retains every existing reservation and blocks new starts until usage falls below
the limit. Counting already-running upgrades may temporarily exceed the limit.

Each reservation records:

- Cluster namespace, name, and UID;
- a stable upgrade-attempt ID;
- source and target versions and channel identity;
- reservation time and policy UID;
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

Record when each Cluster starts waiting for a slot on that Cluster. For example,
if Cluster A starts waiting at 10:00 and Cluster B at 10:05, prefer Cluster A
when a slot becomes available, provided it is still eligible to upgrade.

Register the resource through the existing discovery and storage pattern.
Follow `platform-api/API-CONVENTIONS.md` for field bounds, optional fields,
list semantics, and ownership. Reject duplicate reservations and preserve
controller-owned status during main-resource updates.

For example, the regional limit is two and Clusters A and B are upgrading.
Deleting and recreating the policy must not erase their reservations and let
Clusters C and D start as well. Prevent policy deletion from resetting occupied
slots.

When capacity checks are enabled, if the policy is missing, cannot be read, has
invalid settings, or is being deleted, leave new upgrade requests waiting.
Already-started upgrades continue, and controllers keep observing and retrying
them.

### 1.2 Reservation updates

For example, the regional limit is two. Cluster A is already upgrading, and
Clusters B and C are waiting to upgrade to `4.23.8`. One slot is available.

1. Before admitting new work, recover saved reservations and finish counting
   upgrades already running, including A.
2. Two controller workers read the policy directly from the API. Both see A's
   reservation and policy `metadata.resourceVersion=10`.
3. The first worker adds B's reservation, submitting version `10` with its
   update. The API saves it and advances the policy to version `11`.
4. The second worker tries to add C using version `10`. The API rejects this
   update because the policy has changed. The worker reads version `11`, sees
   that A and B occupy both slots, and leaves C waiting.
5. Before approving B, read B again. Check that it is the same Cluster, still
   requests `4.23.8`, and is still eligible to upgrade. If it has changed, do not
   approve the old request; follow the cancellation rules for its reservation.
6. Save B's reservation reference and upgrade approval on B, using B's fetched
   resource version. If B changes during this update, the API rejects it;
   reread B and repeat the checks.
7. If the controller restarts after reserving B's slot but before saving its
   approval, find B's existing reservation and finish the checks and approval.
   Do not reserve another slot.

`metadata.resourceVersion` identifies the object revision that was read. Sending
it with an update means "save this only if nobody has changed the object since
I read it." Always use the nonempty value returned by the API.

On later retries, B continues using the same reservation. C remains waiting
until a slot is safely released.

Verify storage-level conditional updates through the actual private API and
`/status` path. A read-before-write check alone does not prevent two workers
from taking the last slot.

Before implementing release or reclamation, review a state diagram showing
reservation, approval, IAM authorization, dispatch, cancellation, and release.
Specify the version checks and owning writer for each transition.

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
4. Request capacity before granting upgrade approval. Customer intent may
   already be in spec; preserve that request while upgrade approval waits.
5. When full, report `WaitingForUpgradeCapacity` and requeue with bounded delay.
   Use distinct waiting reasons for an unavailable policy or incomplete startup
   inventory. Do not promise exact queue positions.
6. Once reserved, refetch the Cluster and conditionally record its reservation reference and
   approval. Preserve automatic versus customer request ownership.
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

Critical maintenance overrides bypass customer timing only; they still require
capacity. Ordinary maintenance of an already-completed release does not acquire
a new upgrade slot.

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
   the control plane healthy, release A's slot.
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

For example, Cluster A has a slot but its upgrade has not been delivered yet:

1. One worker tries to cancel A while another tries to start delivery.
2. Both update the same Cluster using its resource version, so only one change
   can succeed.
3. If delivery wins, keep A's slot, even if transport confirmation is missing.
4. If cancellation wins, prevent the other worker from delivering A's old
   request before releasing A's slot.
5. Only then can Cluster B use the released slot.

Also prevent a write already queued in the transport from arriving after the
slot has been released. Check the Firestore `Apply`/`BulkWriter.Set` path and
add attempt or revision checks at the persisted transport write if needed.
Reading the Cluster again before sending is insufficient: the worker could
pause after that read. This protection must be settled before slot reuse ships.
An existing committed IAM authorization must also be accounted for because it
may already permit retrying delivery of the old request.

Preserve the existing automatic catalog wait and cancellation behavior. A
catalog-wait timeout does not expire a reservation that may already be in use.
Failed customer intent remains available for customer correction.

Do not release slots on timeout, policy loss, an error condition, or Cluster
NotFound alone. Do not add automatic reservation expiry or unrestricted
reservation-deletion tooling.

### 3.3 Restart and existing upgrades

- Complete a coordinated inventory of active upgrades before allowing new
  reservations after enablement or restart.
- Recover interrupted policy/Cluster updates without duplicating reservations.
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

Protect controller-owned status from GitOps replacement and define pruning and
deletion behavior. Configure the existing infra application at
`gcp-hcp-infra/argocd/config/region/gecko-control-plane-upgrade/template.yaml`.
Follow that repository's guidance and run `uv run argocd/scripts/render.py`
for its configuration change.

### Enablement sequence

1. Deploy compatible API and controller versions with capacity enforcement
   disabled.
2. Replace all older upgrade and installer writers before claiming enforcement.
3. Coordinate a pause in new dispatch, create the policy with capacity zero,
   and inventory existing upgrades.
4. Confirm every supported Gecko upgrade path uses capacity checks and existing
   upgrades have durable reservations.
5. Enable consistently and set development capacity to one.
6. Start an automatic and a customer request on two eligible Clusters. Verify
   only one dispatches and the other waits.
7. Complete the active upgrade and verify exactly one slot is released before
   the next request starts.
8. Test recovery and operational controls before broader regional enablement.

Set production limits explicitly for each region. Setting capacity to zero
pauses new starts while observation and accounting continue. Do not remove the
policy or downgrade to unrestricted
controllers as routine rollback.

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
- automatic, customer, and administrative requests sharing capacity across
  management clusters, namespaces, channels, and target versions;
- zero capacity and a limit lowered below current usage;
- restart after reservation, approval, saved IAM authorization, and uncertain delivery;
- cancellation competing with dispatch, delayed approval, and late transport writes;
- missing policies, policy recreation, and Cluster deletion/recreation;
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

Before implementation handoff, run:

```sh
make lint-fmt
make test
make lint
git diff HEAD --check
```

Record skipped checks and reasons. In development, exercise restarts, conflicts,
uncertain delivery, policy changes, and delayed workers with real reconciler
paths. Record which cross-cluster combinations were tested live and which only
in integration tests.

## Open team decisions

1. What are the supported regional inventory, policy-size bounds, and production
   concurrency limits?
2. What exact state transitions and ownership connect reservation, approval,
   IAM authorization, dispatch, and cancellation?
3. What durable transport checks prevent delayed writes after an attempt is
   retired or its Cluster is deleted?
4. How are policy deletion protection and recovery from policy loss enforced?
5. What startup inventory barrier prevents workers from admitting new work
   before all existing upgrades are counted?
6. What feedback proves that completion belongs to this attempt and payload?
7. Is healthy completion sufficient, or is a continuous healthy soak required?
   If required, what duration and reset behavior apply?
8. What recovery procedure and evidence allow an operator to retire a stuck or
   orphaned reservation?

Platform default promotion, rollout waves, automatic release-wide pause, and
Cincinnati emergency controls remain separate parts of the broader Milestone 2.
A concurrency limit bounds simultaneous upgrades; it does not by itself stop
cumulative exposure to an unhealthy release.
