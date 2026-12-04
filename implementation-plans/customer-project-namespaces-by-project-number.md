# Customer Project Namespaces by Project Number

## Overview

Switch the Gecko customer-project namespace from the GCP project ID to the GCP
project number, and adapt every consumer of that convention. The namespace
becomes the project number (a pure digit string, e.g. `123456789012`); the
project ID remains a Cluster spec field used for provisioning and
service-account email validation. The customer CLI keeps accepting
`--project=<project-id>` and resolves the number client-side with the
customer's own credentials.

**Why the number:** the Google Cloud Marketplace SaaS billing integration can
only deliver the customer's project as the project number. The Cloud Commerce
Partner Procurement API entitlement resource carries the consumer project as
`consumers[].project` with format `projects/<project number>`; the frontend
activation JWT (`x-gcp-marketplace-token`) carries user identity and no
project at all; Pub/Sub entitlement events carry only the entitlement ID.
Resolving number → ID server-side requires `resourcemanager.projects.get` on
the *customer's* project, which platform service accounts do not have. The
first authorized user must therefore live in a namespace named after the
number. Resolving ID → number client-side works, because customers run the
CLI with their own credentials in their own project (the `iam create` flow
already does this).

**Delivery stage:** preparation for the GCP Marketplace Integration via the
Entitlement Gateway. Pre-GA: existing environments are cleaned and tenants
recreated; there is no live-tenant migration.

**Out of scope and deferred:** the marketplace activation handler itself
(Pub/Sub entitlement listener, frontend JWT handling, entitlement
approve/reject) is delivered later with an external team. This plan changes
the namespace convention and its consumers so that integration can create
number-named namespaces directly from the entitlement payload.

**Repositories:** Gecko, gcp-hcp-ctl, gcp-hcp-infra.

### Delivery status and tracking

Integration status recorded **2026-12-02**. Owning stories are not yet
assigned; the table is completed when this plan is picked up.

| Area | Repositories | Status / evidence |
|---|---|---|
| Namespace invariant, sign-up, API docs | Gecko | Planned; spike findings in this plan (source anchors per section) |
| `activate-project` workflow | gcp-hcp-infra | Planned; lockstep with Gecko sign-up changes |
| CLI namespace resolution | gcp-hcp-ctl | Planned; interactions with the in-flight catalog-driven IAM lifecycle (gcp-hcp-ctl#115) reviewed 2026-12-02 |
| Marketplace activation handler | Entitlement Gateway integration | Deferred to that work; this plan is its namespace prerequisite |

### Reading guide

- **Requirements:** scope, design constraints and implementation details below.
- **Delivery and acceptance:** work packages, validation and completion criteria.
- **Open decisions:** the risks table identifies dispositions required before use.

### Design references

- [Interim sign-up service bootstrap](../design-decisions/identity/marketplace-signup-interim-bootstrap.md)
  is the interim activation flow this plan modifies. Its assumption that the
  marketplace will eventually supply the "target GCP project ID" is corrected
  by this plan: the procurement integration supplies the project **number**;
  no field in that flow carries the project ID.
- [Platform-scoped Cedar authorization](../design-decisions/identity/platform-scoped-cedar-authorization.md)
  — namespace-keyed policy entities are structurally unchanged by the rename.
- [WIF IAM contract catalog and IAM lifecycle](wifconfigtemplate-catalog-and-iam-lifecycle.md)
  — the CLI receipt that plan introduces is this plan's create-time source of
  the project number; the identifier split rules in §5 keep its planner
  unchanged.
- [Workload Identity](../design-decisions/identity/workload-identity-implementation.md)
  — the per-cluster `projectNumber` field this plan promotes to the namespace
  invariant originates here.
- [Definition of Done](../docs/definition-of-done.md).

## Scope and non-goals

In scope: the namespace equals the project number across Gecko API objects,
URL paths, authorization entities, controller queue keys and Firestore group
keys; the garaccess invariant flip; the interim sign-up service accepting the
number; the `activate-project` workflow accepting numeric namespaces; CLI
namespace resolution from project ID (CRM-backed, cached) with the receipt as
the create-time source; environment cleanup and tenant recreation; a
support-facing project-id label on Cluster and NodePool objects.

Out of scope:

- The marketplace activation handler and Entitlement Gateway integration
  (external team, later delivery). This plan must not design its JWT ↔
  entitlement correlation or entitlement state storage.
- Migration of existing tenants. Pre-GA environments are cleaned; ID-named
  namespaces, their objects and their Firestore desire documents are deleted,
  and tenants are recreated under numbers. No dual-read logic, group-key
  rewriting job or workflow transition version.
- Changing `spec.platform.gcp.projectID` semantics, the IAM planner's
  identifier split, or any cloud resource naming (custom roles, WIF pools,
  service accounts). These stay exactly as today; see §5.
- Any change to hosted-cluster namespaces (`clusters-{UID}`) or
  management-cluster addressing, which are not project-derived.

## Design constraints

| Concern | Contract |
|---|---|
| Namespace identity | Customer-project namespace == GCP project number; digit-only, validated `^[1-9][0-9]{0,24}$`; a valid DNS-1123 label that the gateway route regex already matches; Orlop stores namespaces opaquely |
| Project ID | Stays on `spec.platform.gcp.projectID`: client-supplied, immutable, required for service-account email validation and HostedCluster `spec.platform.gcp.project` provisioning |
| Invariant enforcement | `controllers/garaccess` checks `spec.platform.gcp.workloadIdentity.projectNumber == cluster.Namespace`; clusters in one namespace disagreeing on the number is the primary enforcement |
| Marketplace boundary | Server-side components never resolve number → ID (no `resourcemanager.projects.get` on customer projects); activation consumes the number directly |
| CLI boundary | `--project` accepts the project ID or a bare number; ID → number resolution uses the customer's credentials (CRM `projects.get`), is cached locally, and fails with an actionable message; the `iam` subtree keeps requiring the ID |
| Create-time source | `cluster create` derives the namespace from the receipt's `projectNumber` (already a required, validated field); no CRM call in the standard flow |
| Migration | Clean cut: delete, do not migrate. Environments are recreated after cutover |
| Identifier split | Component SA emails, custom-role and WIF pool parents stay ID-based; the default Compute worker SA, federation principals and the WIF audience stay number-based (unchanged) |
| Support lookup | `gcp.managed.openshift.io/project-id` label on Cluster (from spec) and NodePool (from parent Cluster), stamped server-side, queried by cross-namespace label selector under admin authorization |

## Architecture and implementation details

### 1. Namespace identity and the garaccess invariant

The namespace-equals-project-ID convention is enforced in exactly one Go
location today; the flip is correspondingly narrow:

- `controllers/garaccess/identity.go` replaces the
  `gcp.ProjectID != cluster.Namespace` rejection with
  `gcp.WorkloadIdentity.ProjectNumber != cluster.Namespace`, validating the
  namespace with the existing `projectNumberPattern`
  (`^[1-9][0-9]{0,24}$`). The existing
  "clusters in customer project disagree on the project number" check in
  `controller.go` becomes the primary consistency enforcement.
- The `gcp.managed.openshift.io/gar-customer-project` label value
  (`policy.go`) becomes the number; `PolicyMemberToProject` is mechanically
  unchanged. Retention already matches grants by canonical project number
  across namespaces and needs no change.
- Firestore group keys (`controllers/client/transport/groupkey.go`,
  `projects/{ns}/clusters/{name}`) treat the namespace opaquely — no code
  change; the clean cut (§7) handles existing documents.
- Cedar authorization entities, API URL paths, routing and the API gateway
  route regex are structurally unchanged; digit namespaces already pass.

Unaffected by construction: hosted-cluster namespaces (`clusters-{UID}`),
placement and Secret Manager addressing, and management-cluster GCP
addressing (GCP APIs accept either identifier).

### 2. API types and validation

- `spec.platform.gcp.projectID` (private and generated public types,
  OpenAPI schemas) keeps its markers and CEL validation — it remains the
  provisioning and email-validation identifier. Doc comments are updated:
  the namespace is the project **number**.
- `spec.platform.gcp.workloadIdentity.projectNumber` doc comment notes it
  must equal the containing namespace. Regenerate public types/schemas.
- Optional defense in depth: admission validation that Gecko object
  namespaces match `^[1-9][0-9]{0,24}$`. Not required for function; Orlop
  and the gateway accept digit namespaces today.

### 3. Interim sign-up service

- `marketplace-signup/internal/httpapi/handler.go` replaces the project-ID
  pattern (`^[a-z][a-z0-9-]{4,28}[a-z0-9]$`) with the numeric project-number
  pattern. The request field semantics change from project ID to project
  number. The explicit leading-digit rejection test flips to acceptance.
- The `project_namespace` argument sent to `activate-project`
  (`internal/workflow/client.go`) becomes the number.
- The notification contract (`Activation.Project`) changes value semantics
  from ID to number — a cross-repo contract; the integration definition is
  updated first, per the sign-up service's AGENTS.md invariants.
- Frontend copy and validation (`index.html`, `app.js`) ask for the project
  number ("Project settings → Project number" in the GCP console), dropping
  the current "the project ID, not the project number" wording. Success copy
  and CLI examples show the number.
- Reserved-name rejection becomes unnecessary: digit namespaces cannot
  collide with reserved Kubernetes namespaces.

### 4. `activate-project` workflow (gcp-hcp-infra)

The workflow owns namespace creation and the initial `service-admin-rb`, and
currently validates the namespace as a GCP project ID. It switches directly
to numeric-only namespaces (clean cut — no both-formats transition version)
and drops reserved-name rejection. Gecko sign-up changes land in lockstep;
the workflow's invalid-format expectations in Gecko's
`internal/workflow/client_test.go` are updated together.

### 5. Identifier split rules (unchanged, restated as contract)

The catalog-driven IAM lifecycle (gcp-hcp-ctl) already splits identifiers
along the line GCP itself draws, and this plan keeps it exactly:

| Consumer | Identifier | Anchor |
|---|---|---|
| Component service-account emails | project ID (GSA email domains are ID-based by nature) | CLI `plan.go` email construction; planner rejects a number as `ProjectID` |
| Custom-role and WIF pool/provider parents | project ID (GCP accepts either; the ID is pinned and validated) | CLI `apply.go` |
| Default Compute worker SA email | project number (`{number}-compute@developer.gserviceaccount.com`), wildcard lookup | CLI `discover.go`/`preview.go`/`verify.go` |
| Federation principals and WIF audience | project number | CLI `plan.go`, receipt audience |
| Platform API namespace | project number (this plan) | Gecko objects' `metadata.namespace` |
| Cluster `spec.platform.gcp.projectID` | project ID (CLI-supplied at create) | Gecko cluster types |

Consequence: `iam` commands effectively require the project ID as `--project`
after this change (the planner validates the ID pattern), while platform-API
commands accept either form. The CLI README documents this.

### 6. CLI namespace resolution

`pkg/platformapi.NamespaceForProject` is today an identity function and the
single namespace choke point. It becomes a resolver:

- A bare-digit value is used as the namespace directly; anything else is
  resolved ID → number via the existing CRM `GetProjectNumber`
  (`pkg/gcp/iam/client.go`), using the customer's credentials.
- `cluster create` takes the namespace from the receipt's `projectNumber` —
  a required, validated field on every receipt status (the number resolves
  in the preview phase before any blocking finding) — so the standard flow
  makes no CRM call. The receipt also seeds a local ID→number cache
  (e.g. `~/.gcphcpctl/projects.json`), written by `iam create`.
- Resolution failure produces an actionable error (pass
  `--project=<number>`, find it with `gcloud projects describe`, or check
  CRM permissions) — never a bare 404.
- Display keeps showing the ID: `cluster list` prints
  `spec.platform.gcp.projectId`, not the namespace; error messages and
  confirmations show the ID.
- Catalog reads (`wifconfigtemplate`, `versions`) stay project-free: they
  use a cluster-scoped client, ignore `--project`, and must never trigger
  CRM resolution.

**PR #115 interactions (reviewed 2026-12-02):** the catalog-driven IAM
lifecycle adds two direct `NamespaceForProject` call sites
(`pkg/infra/iam/verify.go` `readInstallation`, `pkg/infra/iam/update.go`
`AppendTemplateApplication`). The review asks for them to route through the
client or an interface-backed accessor; if not applied, this plan's CLI work
reworks both call sites. The `ops` subtree needs no change (GCP-native APIs
accept either identifier; control-plane namespaces are unrelated).

### 7. Cutover (clean cut)

1. Delete tenant objects in ID-named namespaces and the Firestore desire
   documents keyed `projects/{ns}/clusters/{name}`.
2. Deploy the workflow, Gecko and CLI changes together — with a clean cut
   there is no transition period, no dual-format fallback in the resolver,
   and no staged CLI-before-server deployment.
3. Recreate tenants under numbers through the updated sign-up flow.
4. Garaccess `IAMPolicyMember` label values from old tenants disappear with
   the cleanup.

### 8. Support lookup labels (independently deliverable)

Customers report issues by project ID; namespaces are numbers. Add the label
`gcp.managed.openshift.io/project-id: <project-id>` to Cluster objects
(derived from `spec.platform.gcp.projectId`) and NodePool objects (derived
from the parent Cluster; the nodepool controller already resolves it),
stamped server-side, stamp-if-missing and idempotent; a label/spec mismatch
surfaces as a condition or log rather than a silent overwrite. Support
tooling finds the namespace via the cross-namespace list with a label
selector (Orlop pushes label selectors into Postgres/Spanner queries), under
admin/support Cedar authorization — cross-namespace list is not
tenant-visible. A `gcphcpctl ops lookup --project-id=<id>` convenience
command wraps it.

Accepted limitation: no project ID is known anywhere until the first
`cluster create` (activation only receives the number); before that,
support searches by entitlement ID or the customer reads the number from
the console.

## Delivery work packages

| WP | Repository / source anchors | Deliverable and acceptance |
|---|---|---|
| 1 — Workflow | gcp-hcp-infra `activate-project` | Numeric-only `project_namespace` validation, reserved-name rejection removed. Lockstep with WP3; invalid-format expectations updated together. |
| 2 — garaccess invariant | Gecko `controllers/garaccess/{identity,controller,policy,reconcile}.go` | Number==namespace check, numeric namespace validation, label semantics; mismatch and disagreement fixtures rewritten; retention verified number-keyed. |
| 3 — Sign-up service | Gecko `marketplace-signup/{internal,frontend}` | Numeric pattern in handler/config/frontend, `project_namespace` number, notification contract defined then updated, reserved-name handling dropped, copy and tests (leading-digit rejection flips to acceptance). |
| 4 — API types and docs | Gecko `platform-api/api/private/v1/cluster_types.go`, generated public files, `docs/` | Doc comments state the number-namespace invariant; optional namespace-format admission validation; `generate` twice with a stable second pass; server tests moved to numeric namespace paths. |
| 5 — CLI resolver | gcp-hcp-ctl `pkg/platformapi`, `pkg/cluster/create.go`, client construction sites | Resolver with bare-digit passthrough and CRM fallback; receipt-sourced namespace for create; local cache seeded by `iam create`; actionable failure UX; ID display preserved; injectable resolver in `NewClientForTest`; README (ID or number; `iam` requires ID). Covers the PR #115 direct call sites if not centralized upstream. |
| 6 — Cutover | Environments | ID-named tenants and Firestore desires deleted; workflow/Gecko/CLI deployed together; tenants recreated; fresh signup → create → day-2 verification. |
| 7 — Support labels (separate) | Gecko controllers; gcp-hcp-ctl `ops` | project-id label on Cluster/NodePool stamped server-side; cross-namespace label-selector lookup under admin authz; `ops lookup` command. Deliverable independently, before or after WP1–6. |

Dependencies: WP1 and WP3 are lockstep; WP2 and WP4 precede cutover; WP5
depends on the published receipt shape (already in review); WP6 is the
single cutover gate; WP7 is independent.

## Validation and acceptance

- **Invariant:** garaccess rejects a cluster whose `projectNumber` disagrees
  with its namespace; clusters in one namespace disagreeing on the number is
  an error; digit namespaces pass validation.
- **Sign-up:** numeric project numbers accepted; the former leading-digit
  rejection case now accepted; workflow receives the number; notification
  carries the number per the updated integration definition.
- **CLI:** `NamespaceForProject` resolves ID → number (injectable resolver
  in tests); bare digits pass through; `cluster create` sources the
  namespace from the receipt without a CRM call; resolution failure message
  is actionable; `cluster list` shows the project ID; catalog commands make
  no CRM call and send no `/namespaces/` path.
- **End to end (post-cutover):** sign up with a project number → `iam
  create` → `cluster create` from the receipt → list/verify/update against
  the number-named namespace; `kubectl get clusters -n <number>` examples in
  docs updated.
- **Storage:** Firestore group keys and desire apply/delete/cleanup operate
  under numeric namespaces; old ID-keyed documents are gone after cutover.
- Repository-wide gates per owning AGENTS.md (`make lint-fmt`, `make test`,
  `make lint`, `git diff HEAD --check` for Gecko; module tests for
  gcp-hcp-ctl).

## Risks, decisions and completion criteria

| Item | Required disposition before corresponding production use |
|---|---|
| CRM permission for CLI resolution | Users without `resourcemanager.projects.get` on their own project fail resolution on non-create commands; mitigated by the cache, the bare-number passthrough and the actionable error. Rare in practice (`iam create` already requires the lookup). |
| Notification contract | `Activation.Project` value semantics change; integration definition updated first per the sign-up service's cross-repo invariants. |
| Unvalidated project ID | After the flip nothing server-side validates `spec.platform.gcp.projectID` against GCP truth; a typo fails loudly in provisioning (CAPG), and the support label inherits the same trust level. Accepted. |
| Marketplace payload assumptions | `consumers[].project` population semantics (empty or multiple entries), JWT ↔ entitlement correlation and multiple entitlements belong to the deferred activation-handler work; that team verifies against a Producer Portal sandbox entitlement before relying on them. |
| Interim-bootstrap assumption correction | The interim sign-up decision assumes the marketplace will supply the project ID; the procurement API supplies the number. This plan supersedes that assumption; the design decision is annotated when this plan merges. |
| PR #115 call sites | If the requested centralization is not applied, WP5 scope grows by the two direct call sites; tracked in the review thread. |

Completion means reviewed and merged owning-repository changes (Gecko,
gcp-hcp-ctl, gcp-hcp-infra), environments cleaned and tenants recreated
under numbers, the fresh-tenant flow verified end to end, the CLI published
with resolver and documentation, and the support label plus lookup available
to operations. Jira/story status, stage deployment and human approvals
follow the team's Definition of Done.
