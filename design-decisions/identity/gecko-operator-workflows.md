# Separate Gecko Operator Workflows by Domain and Invocation Audience

***Scope***: GCP-HCP

**Date**: 2026-12-07

**Status**: Proposed — for discussion, not approved production architecture.

## Decision

Propose a regional Gecko operator workflow family, initially `gecko-get` and `gecko-delete`, separate from native Kubernetes/platform workflows, with a dedicated Gecko-domain executor and a separately scoped PAM invocation path. One time-bounded approval may cover multiple related incident operations; production policy details and acceptance remain open below.

This proposal does not authorize deployment. `gecko-create` and `gecko-update` are possible future extensions, not agreed or implemented capabilities. The temporary dev experiment demonstrates a subset of the proposal, not its production controls.

## Context

- **Problem Statement**: Operators need to inspect and correct Gecko resources without routine direct cluster access. Sign-up grant correction is one example, but support operations outlive the interim sign-up service. Creating a workflow for every resource/verb combination creates unnecessary sprawl; exposing an arbitrary private API proxy creates excessive authority.
- **Constraints**: Keep native/platform operations and self-service `activate-project` distinct. Use reviewed Cloud Workflows and Gecko's private aggregated API. Separate invocation authority from executor authority and workflow routing. Do not assume CLI checks or narrow Kubernetes RBAC cancel broader IAM grants. Preserve native namespace-prefix protections without applying them to Gecko logical namespaces.
- **Assumptions**: Domain-level workflow families and an incident-length approval window are operationally useful. CE may need Gecko-only operations while engineering may need Gecko and platform operations; exact memberships, resource visibility and approvals are not settled. Replicated resources require the configured write/leader region.

The earlier [GCP-1503](https://redhat.atlassian.net/browse/GCP-1503) proposal used `delete-gecko-rolebinding` with `project_namespace` and `binding_name` on the shared executor. This document proposes a different contract and identity boundary; it does not silently rename that implementation.

## Alternatives Considered

1. **Gecko-domain family and dedicated domain executor (proposed)**: A small family with explicit per-workflow resource allow-lists, isolated from platform execution and invocation audiences. Share one Gecko executor initially, rather than one identity per verb.
2. **One workflow per resource/verb**: Very narrow contracts, but proliferation of workflows and policy configuration. Narrow workflows sharing a broad executor do not independently provide execution isolation.
3. **Reuse generic platform workflows and executor**: Less infrastructure, but conflates resource semantics and audiences, and retains unnecessary platform permissions for Gecko operations.
4. **Arbitrary API proxy workflow**: Flexible but exposes unintended resources, paths and methods; reject in favor of static reviewed routing.
5. **Separate reader and writer executors**: Stronger execution isolation but more identities and deployment complexity. Retain as an option if data sensitivity, audiences or blast radius justify it; separate audiences alone do not necessarily require one identity per verb.

## Decision Rationale

* **Justification**: Domain separation supports distinct audiences and least-privilege execution without multiplying workflows for each resource. Workflow granularity, executor granularity and PAM granularity are independent decisions; each needs an explicit boundary.
* **Evidence**: The December 7 dev experiment used an isolated executor for real get/list/delete operations on disposable Gecko Roles and RoleBindings. It demonstrated fixed API routing and explicit RBAC with discovery/connectivity IAM, without the platform executor's broad roles. See Experimental Evidence for limits.
* **Comparison**: The proposed family consolidates common routing/validation while preserving a closed operation set. It is narrower than a proxy, more reusable than binding-specific workflows, and better isolated than a shared platform executor. Read/write identity separation remains available rather than assumed unnecessary.

## Proposed Workflow Contract

### Resources and routing

Every workflow owns its own allow-list and static mapping of resource type to API group, version and scope. Discovery informs design review; it must not dynamically expand runtime authority. Caller-supplied URLs, API groups, versions, verbs or arbitrary query parameters are not accepted.

The observed private API group/version is `gcp.managed.openshift.io/v1`:

| Resource type | API scope | Initial experimental support |
|---------------|-----------|------------------------------|
| `roles`, `rolebindings` | Logical-project namespaced | Get/list and named delete |
| `clusters`, `nodepools` | Logical-project namespaced | None |
| `platformroles`, `channels`, `versions`, `wifconfigtemplates` | Cluster-scoped | None |

Live discovery reported get/list for all eight types. This is not approval to expose all eight to operators or to delete them. Initial proposed implementation scope is Roles and RoleBindings; each addition requires a use case, audience/data review, API semantics review, explicit route, tests and matching executor permission. Expanding read support must not silently expand delete support.

For namespaced types, paths are fixed as `/apis/gcp.managed.openshift.io/v1/namespaces/<project_namespace>/<resource_type>[/<name>]`. `project_namespace` is a Gecko logical namespace, normally a customer GCP project ID, not the regional infrastructure project. It need not correspond to a Kubernetes Namespace object. Valid `kube-`, `gke-` and `gmp-` logical namespace prefixes are supported; native `delete` protections and `activate-project` validation remain unchanged.

Future cluster-scoped routing must explicitly forbid `project_namespace` and omit the namespace path component. Namespaced routing must require it, including list requests; omission must never enable accidental all-project listing. Cluster-scoped support is not present in the experiment.

### Inputs, validation and results

- `gecko-get`: required `resource_type` and, for namespaced types, `project_namespace`; optional `name`. Omitted name means list; a nonempty name means get. Explicit empty/null name is rejected, not interpreted as list.
- `gecko-delete`: same routing inputs, with a required nonempty `name`; delete exactly one named object, never `deletecollection`.
- Reject malformed envelopes, missing required values, wrong types, empty strings, unsupported types, dot segments, path delimiters, encoded path escapes and control characters before any connector request. Treat namespace/name as safe single path segments, not URL fragments. Do not impose bootstrap-only reserved names on generic Gecko operations.
- If create/update are later approved, workflows validate the envelope, safe routing and basic operation contract. Gecko remains authoritative for evolving schema and business validation; avoid duplicating it in workflow YAML. Validation is not authorization: IAM and API authorization apply independently.
- Return an explicit application `status`, operation/target identifiers and sanitized API error code. Reads may return approved object data. API errors, including missing targets, must not become application success. Callers inspect execution state **and** application result: an execution can be `SUCCEEDED` while its returned `status` is `error`; shell exit alone is insufficient.
- Bound list pagination, response sizes and execution duration. The experiment returns one API list response as-is and does not follow continuation tokens; production continuation handling and limits require definition.

## Consequences

### Positive

* General operations are independent of the interim sign-up service's lifetime.
* CE-facing Gecko invocation can be separated from platform capabilities.
* A dedicated executor avoids automatically inheriting platform workload-management authority.
* A reviewed family avoids per-resource workflow proliferation while keeping paths and operations closed.
* One approved incident window can support diagnosis and remediation without per-verb approval interruptions.

### Negative

* One domain executor holds the union of its workflows' permissions: a reader workflow is not backed by a read-only identity.
* Multi-operation approval is broader than approval of one execution or target; customer scope is not enforced by workflow invocation IAM alone.
* More identity, entitlement, deployment and auditing configuration must be maintained.
* Private reads can reveal sensitive internal details and subjects, requiring deliberate audiences and result handling.
* Deletion by name has inspect/delete race risks and does not implement safe ownership transfer or immediate global revocation.

## Cross-Cutting Concerns

### Security

**Executor authorization:** Use a dedicated regional Gecko executor GSA, distinct from platform executors. Propose minimal GKE discovery/connectivity IAM plus explicit Kubernetes RBAC on the private aggregated Gecko API. The experiment's only direct project role was `roles/container.clusterViewer`; this is a demonstrated sufficient configuration for tested calls, not proof of the absolute minimum effective permissions. Audit inherited, cross-project and group-derived access. Kubernetes RBAC is additive with applicable GKE IAM, not a ceiling on IAM authority; do not add `roles/container.developer` by default.

Initially grant only `get`, `list` and `delete` on Gecko `roles` and `rolebindings`, scoped as operationally approved. Cross-logical-namespace ClusterRoleBindings intentionally permit arbitrary valid names; this is not native Kubernetes Role/RoleBinding authority. Private API authorization delegates to Kubernetes; no Cedar binding is required for the executor's private call. Restrict workflow deployment/editing, executor impersonation and service-account attachment to trusted deployment paths.

Do not automatically give the new executor workflow invocation/chaining permissions. The existing shared executor self-invoker issue remains deferred and unchanged; avoid reproducing an invocation path from Gecko-only access into platform operations. A new identity alone does not prove isolation from existing paths.

**Invocation and PAM:** Propose a separate Gecko entitlement/path, with CE eligible for designated Gecko operations and engineering potentially eligible for both domains. An approval covers a defined operation set for a justified, time-limited incident window, not one approval per verb. Exact duration, audiences, approvers and read gating remain open. The current unconditional project-level elevated `roles/workflows.invoker` grant does not establish domain separation.

Enforce domain selection through tested IAM conditions/resource classification, not entitlement names, labels or CLI conventions. Candidate Resource Tags must be evaluated for inheritance, tag mutation, missing-tag behavior and propagation. Invocation IAM selects workflows, not arbitrary JSON arguments: customer/namespace restrictions require an additional enforceable mechanism if they are part of the approval policy. The same invocation audience must be appropriate for every resource/action the workflow exposes; otherwise split the capability or enforce the distinction server-side.

Audit standing/inherited invoker access, workflow chaining and service-account impersonation. Ensure existing automation and the non-PAM activation backend do not unintentionally gain Gecko invocation through standing grants to untagged workflows. Restrict tag administration. Preserve bootstrap activation as a distinct authorization contract even if future creation code is reusable.

**Read data:** Private objects may expose placement, IAM dispatch details, Role permissions and RoleBinding subjects. Define audience, result filtering, execution-view permissions and retention before expanding read types. `LOG_NONE` suppresses call logging, not execution arguments/results or their disclosure to execution viewers. Avoid raw connector error dumps and credentials in results; retain useful sanitized audit identifiers.

### Reliability

* Mutations of replicated resources use the configured write/leader region; read consistency expectations must be explicit. Followers and authorization caches may lag. Verify object state and effective access where relevant; successful deletion is not immediate global revocation.
* Deleting a binding removes one grant, not other bindings. Deleting bootstrap `service-admin-rb` can reopen first-subject-wins activation. No per-project activation lock or guaranteed ownership transfer is supplied; coordination alone does not prevent competing activation.
* Bound-Role deletion/cascade behavior, finalizers, retry policy and UID/resourceVersion preconditions require review. Only unbound custom Role deletion was tested. Do not infer that a successful API response always means final disappearance for every future resource type.

### Operability

**CLI:** A possible `gcphcpctl ops gecko` family can select workflows/entitlements, reuse active incident grants, handle pagination and map application errors to nonzero exit codes. This is optional UX, not an enforcement boundary. Security must hold for API, `gcloud` and Console invocation without CLI preflight. Final command spelling and compatibility are open.

**Audit:** Correlate requester, approver, justification, grant lifetime, workflow revision/execution and target identifiers. Record individual operations under the incident window without implying that an approval validated every argument. Bound returned data and execution retention; validate what execution viewers can see.

**Rollout acceptance (before production adoption):**

1. Agree resource/audience matrices, initial contracts and unresolved policy choices; implement reviewed metadata, routing, executor IAM/RBAC and entitlement configuration through normal Terraform/GitOps paths.
2. Verify rendered identities/permissions and effective executor authorization using actual workflow requests: intended operations succeed, native/platform and other unapproved operations fail. Validate malformed inputs before mutation and independent object state after named deletion.
3. Verify live pre-elevation denial, approved Gecko-window operations and expiry/revocation. Exercise multiple related operations within one grant; demonstrate CE cannot invoke platform workflows or exploit alternate grants/chaining. Test API/Console paths as well as CLI, and do not mistake existing Owner access for a successful negative test.
4. Validate read data exposure, result/error handling, pagination/size bounds, audit correlation, tag/IAM propagation, regional routing and applicable convergence behavior. Use disposable fixtures; no customer mutation for acceptance.
5. Reconcile old workflow names, CLI contracts and existing grants explicitly. Document migration/compatibility rather than silently substituting `gecko-delete` for `delete-gecko-rolebinding`.

Rollback disables/removes newly introduced entry points and permissions through their normal deployment paths, preserving unrelated existing resources. It does not automatically recreate deliberately revoked grants or deleted objects. Restoration requires a separately authorized recovery decision.

### Cost

Additional workflows, identities and policies introduce maintenance and review cost. Get/list execution frequency and returned data can increase execution/storage costs; no cost benchmark or production volume estimate was established in the experiment.

## Experimental Evidence and Limits

The dated December 7 evidence is external to this repository; no production enforcement is implied:

* Regional dev project `dev-reg-na-ne2-gbarabasg163`, location `northamerica-northeast2`: `gecko-delete` revision `000004-f63` and `gecko-get` revision `000001-194` share `gecko-delete-experiment@dev-reg-na-ne2-gbarabasg163.iam.gserviceaccount.com`.
* Both workflows are deliberately **not PAM-gated**, an explicitly requested temporary dev exception, not the production recommendation. The GSA's only direct project IAM grant is `roles/container.clusterViewer`; separate experimental ClusterRole/ClusterRoleBinding now grants `get/list/delete` only for Gecko Roles and RoleBindings. Earlier denied Gecko reads predate that deliberate RBAC expansion.
* Actual named RoleBinding deletion and unbound custom Role deletion passed, with independent absence checks and complete control objects unchanged. All four Role/RoleBinding get/list combinations matched independent reads. Invalid inputs failed before connector invocation; missing objects returned application errors. Logical namespaces exercised `kube-`, `gke-` and `gmp-` prefixes without native Namespace creation.
* Disposable fixtures were cleaned up; experimental workflows/GSA/RBAC were retained. Read and Role extensions did not change project IAM. Neither repository sources nor infra PR #3134 were modified by these experiments.
* An initial fixture used obsolete singular `spec.condition` from a stale checkout; the API warned and dropped it, the safety check stopped, and it was immediately cleaned up. Deployed image `c1d4036` supports structured `spec.conditions` (key/operator/values), not the obsolete Cedar-text field. Later successful fixtures used read-only Roles and reserved `example.invalid` subjects.
* Evidence demonstrates feasibility, not PAM enforcement, absolute minimum effective IAM, public effective-access revocation, cross-region convergence, bound-Role cascades, multipage behavior or production readiness.

## Open Decisions

1. Final initial resource/verb matrix and whether sensitive reads need distinct audiences, filtering or workflows.
2. Exact enforceable domain IAM/tag conditions, read gating, eligibility/approvers, grant duration and handling of existing broad invoker grants; whether incident customer scope is a policy convention or enforced boundary.
3. Effective minimal IAM, regional/namespace permission scope, chaining prohibition/allow-list and whether future risk warrants separate read/write executors.
4. Production pagination, size limits, error schema, execution access/retention and audit integration.
5. Deletion semantics for bound Roles/finalizers, preconditions/retries and explicit recovery strategy for competing activation.
6. Adoption timing and migration of the earlier GCP-1503 proposal; final CLI contracts. Create/update remain contingent on concrete use cases and separately reviewed safety/concurrency semantics.

## References and Reconciliation

* [Zero Operator Access](zero-operator-access.md), [PAM workflow gating](pam-workflow-gating.md), [Gecko API aggregation](gecko-api-aggregation.md), [Cloud Workflows automation platform](../automation/cloud-workflows-automation-platform.md) and [cross-region replication](../infrastructure/cross-region-resource-replication.md) supply the existing foundations. Domain-scoped PAM would refine the current project-wide elevation model, not claim it already exists.
* [Interim sign-up decision](marketplace-signup-interim-bootstrap.md): keep sign-up consequences and reactivation risk there; link general operations here after agreement. This proposed architecture outlives sign-up retirement.
* [Documentation PR #187](https://github.com/openshift-online/gcp-hcp/pull/187) is parked as draft; [infra PR #3134](https://github.com/openshift-online/gcp-hcp-infra/pull/3134) contains the earlier binding-specific approach. Neither is replaced or changed by this proposal. Reconcile their contracts and scope only after design agreement.
* [Prior workflow development proposal #1978](https://github.com/openshift-online/gcp-hcp-infra/pull/1978): closed, unmerged design input, not an adopted standard.
