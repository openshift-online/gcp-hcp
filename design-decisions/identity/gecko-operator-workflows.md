# Separate Gecko Operator Workflows by Domain and Invocation Audience

***Scope***: GCP-HCP

**Date**: 2026-12-07

**Status**: Proposed — for discussion, not approved production architecture.

**Implementation card**: [GCP-1503](https://redhat.atlassian.net/browse/GCP-1503)

## Decision

Propose a regional Gecko operator workflow family, initially `gecko-get` and `gecko-delete`, separate from native Kubernetes/platform workflows, with a dedicated Gecko-domain executor and a separately scoped PAM invocation path. All `gecko-*` operator workflows, including reads and any future approved extensions, require PAM approval-based, time-bounded invocation access. One approval may cover multiple related incident operations; detailed entitlement configuration and acceptance remain open below.

This proposal does not authorize deployment. `gecko-create` and `gecko-update` are possible future extensions, not agreed or implemented capabilities. The temporary dev experiment demonstrates a subset of the proposal, not its production controls.

## Context

- **Problem Statement**: Operators need to inspect and correct Gecko resources without routine direct cluster access. Sign-up grant correction is one example, but support operations outlive the interim sign-up service. Creating a workflow for every resource/verb combination creates unnecessary sprawl; exposing an arbitrary private API proxy creates excessive authority.
- **Constraints**: Keep native/platform operations and self-service `activate-project` distinct. Use reviewed Cloud Workflows and Gecko's private aggregated API. Separate invocation authority from executor authority and workflow routing. Do not assume CLI checks or narrow Kubernetes RBAC cancel broader IAM grants. Preserve native namespace-prefix protections without applying them to Gecko logical namespaces.
- **Assumptions**: Domain-level workflow families and an incident-length approval window are operationally useful. CE may need Gecko-only operations while engineering may need Gecko and platform operations. Initial requester and approver defaults follow platform PAM; any additional support eligibility must be explicitly configured. Replicated resources require the configured write/leader region.

## Alternatives Considered

1. **Gecko-domain family and dedicated domain executor (proposed)**: A small family with explicit per-workflow resource allow-lists, isolated from platform execution and invocation audiences. Share one Gecko executor initially, rather than one identity per verb.
2. **One workflow per resource/verb**: Very narrow contracts, but proliferation of workflows and policy configuration. Narrow workflows sharing a broad executor do not independently provide execution isolation.
3. **Reuse generic platform workflows and executor**: Less infrastructure, but conflates resource semantics and audiences, and retains unnecessary platform permissions for Gecko operations.
4. **Arbitrary API proxy workflow**: Flexible but exposes unintended resources, paths and methods; reject in favor of static reviewed routing.
5. **Separate reader and writer executors**: Stronger execution isolation but more identities and deployment complexity. Retain as an option if data sensitivity, audiences or blast radius justify it; separate audiences alone do not necessarily require one identity per verb.

## Decision Rationale

* **Justification**: Domain separation supports distinct audiences and least-privilege execution without multiplying workflows for each resource. Workflow granularity, executor granularity and PAM granularity are independent decisions; each needs an explicit boundary.
* **Evidence**: The dev experiment used an isolated executor for real get/list/delete operations on disposable Gecko Roles and RoleBindings. It demonstrated fixed API routing and explicit RBAC with discovery/connectivity IAM, without the platform executor's broad roles. See [Experimental Evidence and Limits](#experimental-evidence-and-limits).
* **Comparison**: The proposed family consolidates common routing/validation while preserving a closed operation set. It is narrower than a proxy, more reusable than binding-specific workflows, and better isolated than a shared platform executor. Read/write identity separation remains available rather than assumed unnecessary.

## Proposed Workflow Contract

### Resources and routing

Every workflow owns its own allow-list and static mapping of resource type to API group, version and scope. Discovery informs design review; it must not dynamically expand runtime authority. Caller-supplied URLs, API groups, versions, verbs or arbitrary query parameters are not accepted.

The initial capability boundary uses private API group/version `gcp.managed.openshift.io/v1`:

| Resource type | API scope | `gecko-get` | `gecko-delete` |
|---------------|-----------|-------------|----------------|
| `roles`, `rolebindings` | Logical-project namespaced | Get/list within one explicitly supplied namespace | Delete one named object |
| `clusters`, `nodepools` | Logical-project namespaced | Excluded initially | Excluded initially |
| `platformroles`, `channels`, `versions`, `wifconfigtemplates` | Cluster-scoped | Excluded initially | Excluded initially |

Live discovery reported get/list for all eight types. This is not approval to expose all eight to operators or to delete them. Initial proposed implementation scope is Roles and RoleBindings; each addition requires a use case, audience/data review, API semantics review, explicit route, tests and matching executor permission. Expanding read support must not silently expand delete support.

For namespaced types, paths are fixed as `/apis/gcp.managed.openshift.io/v1/namespaces/<project_namespace>/<resource_type>[/<name>]`. `project_namespace` is a Gecko logical namespace, normally a customer GCP project ID, not the regional infrastructure project. It need not correspond to a Kubernetes Namespace object. Valid `kube-`, `gke-` and `gmp-` logical namespace prefixes are supported; native `delete` protections and `activate-project` validation remain unchanged.

Future cluster-scoped routing must explicitly forbid `project_namespace` and omit the namespace path component. Namespaced routing must require it, including list requests; omission must never enable accidental all-project listing. Cluster-scoped support is not present in the experiment.

### Inputs, validation and results

- `gecko-get`: required `resource_type` and, for namespaced types, `project_namespace`; optional `name`. Omitted name means list; a nonempty name means get. Explicit empty/null name is rejected, not interpreted as list.
- `gecko-delete`: same routing inputs, with required nonempty `name`, `expected_uid` and `expected_resource_version`. The caller supplies the expected values from the object previously inspected through `gecko-get`; pass them unchanged as API-side delete preconditions. Missing or malformed preconditions fail before any connector request. An internal fresh read must not substitute new values for the caller's inspected identity/version. Delete exactly one named object, never `deletecollection`.
- Reject malformed envelopes, missing required values, wrong types, empty strings, unsupported types, dot segments, path delimiters, encoded path escapes and control characters before any connector request. Treat namespace/name as safe single path segments, not URL fragments. In addition to path safety, validate their syntax and length against the supported Gecko API field contract; define the exact validators and boundary tests during implementation. Reject noncanonical inputs rather than silently trimming or changing case. Do not impose bootstrap-only reserved names, native namespace-prefix restrictions or a new prefix allow-list on generic Gecko operations.
- If create/update are later approved, workflows validate the envelope, safe routing and basic operation contract. Gecko remains authoritative for evolving schema and business validation; avoid duplicating it in workflow YAML. Validation is not authorization: IAM and API authorization apply independently.
- Successful operations return structured results with `status: success`, `resource_type` and operation/target identifiers. For reads, use `resource` for a single object and `items` for a list, preserving the approved metadata needed by the existing CLI resource formatter. Include `metadata.uid` and `metadata.resourceVersion` in get/list results so callers can bind a later deletion to the inspected object; treat resource versions as opaque strings. Reuse the existing workflow client and output formatters rather than introducing a separate transport/result convention.
- Reads may return operationally necessary customer data, including RoleBinding subject emails and Role permissions, to authorized PAM-approved callers. Define and review the returned fields during implementation; exclude credentials, tokens and unrelated internal data. Blanket email masking is not required for this gated support capability.
- Validation, authorization, API and unexpected operational errors must fail the Gecko workflow execution (`FAILED`), with sanitized error codes and target identifiers rather than raw connector dumps. Missing targets, including already-absent deletion targets, return a sanitized `not_found` failure rather than silent or idempotent success. A failed execution carries error details, not a successful result envelope.
- CLI callers check both terminal execution state and any returned application `status` before formatting output. A failed or otherwise unsuccessful terminal execution, or a returned `status: error`, produces a nonzero exit in every output mode, including text, JSON and YAML. This defensive check supports existing platform/experimental result behavior as well as the stricter Gecko contract; an execution marked `SUCCEEDED` alone is insufficient evidence of application success. Do not change existing platform workflows as part of this proposal.
- Initially follow platform `get`: request at most 20 items for a list and return one bounded page/sample per execution, with `items`, `count` and an explicit truncation/more-results note when the API indicates additional results. Do not follow or expose continuation tokens initially; the CLI invokes the workflow once and must surface the truncation note in text, JSON and YAML rather than presenting a sample as a complete list. Continuation-token support and bounded multi-page CLI retrieval are possible future extensions, not initial requirements. Verify that the Gecko API honors the requested list limit, and bound response sizes and execution duration during implementation. The experiment returns one API list response as-is; it does not demonstrate the production 20-item limit or pagination.

## Consequences

### Positive

* General operations are independent of the interim sign-up service's lifetime.
* CE-facing Gecko invocation can be separated from platform capabilities.
* A dedicated executor avoids automatically inheriting platform workload-management authority.
* A reviewed family avoids per-resource workflow proliferation while keeping paths and operations closed.
* One approved incident window can support diagnosis and remediation without per-verb approval interruptions.
* PAM-gated reads and mutations, restricted result visibility and correlated audit records provide approved, auditable customer-data access for operators/support personnel when their invocation access is limited to the scoped PAM path. Broad standing grants can bypass that path, as noted below.

### Negative

* One domain executor holds the union of its workflows' permissions: a reader workflow is not backed by a read-only identity.
* Multi-operation approval is broader than approval of one execution or target; customer scope is not enforced by workflow invocation IAM alone.
* More identity, entitlement, deployment and auditing configuration must be maintained.
* Read-only diagnosis also requires elevation; approval latency can delay incident investigation.
* Private reads can reveal sensitive internal details and subjects, requiring deliberate audiences and result handling.
* Standing Owner/Editor or other roles granting workflow invocation can bypass the PAM gate; a workflow-execution audit record does not establish that PAM approval occurred.
* A 20-item list sample may omit the Role or RoleBinding an operator needs to identify for deletion. Without its exact name, the initial workflow family cannot guarantee discovery of that target; pagination and filters are not initial capabilities.
* Deletion by name has inspect/delete race risks and does not implement safe ownership transfer or immediate global revocation.

## Cross-Cutting Concerns

### Security

**Executor authorization:** Use a dedicated regional Gecko executor GSA, distinct from platform executors. Propose minimal GKE discovery/connectivity IAM plus explicit Kubernetes RBAC on the private aggregated Gecko API. Use `roles/container.clusterViewer`, the experiment's only direct project role, as the initial discovery/connectivity IAM candidate. This was sufficient for the tested calls, not proof of the absolute minimum effective permissions; verify the final effective permissions during implementation. Audit inherited, cross-project and group-derived access. Kubernetes RBAC is additive with applicable GKE IAM, not a ceiling on IAM authority; do not add `roles/container.developer` by default.

Use one shared read/delete Gecko executor per region, restricted to its configured regional infrastructure project and cluster. Grant only `get`, `list` and `delete` on Gecko `roles` and `rolebindings`; workflows permit only single named deletions, never `deletecollection`. Permit these operations across logical customer namespaces in that region, consistent with operational customer scope. Cross-logical-namespace ClusterRoleBindings intentionally permit arbitrary valid names; this is not native Kubernetes Role/RoleBinding authority. Do not grant native Kubernetes workload-management permissions or access to other regional projects/clusters. Private API authorization delegates to Kubernetes; no Cedar binding is required for the executor's private call. The executor's cross-namespace authority makes the workflow's mandatory-namespace routing a security-critical control against accidental all-project listing. It limits each request to one explicitly named logical namespace; it does not restrict which customer namespace an approved operator can select. Restrict workflow deployment/editing, executor impersonation and service-account attachment to trusted deployment paths.

Prohibit workflow chaining by the Gecko executor: it calls the private Gecko API directly and receives no workflow-invocation permissions, including self-invocation. Verify that inherited or indirect grants do not enable invocation of Gecko or platform workflows. The existing shared platform executor self-invoker issue remains deferred and unchanged; do not reproduce that path on the Gecko executor. A new identity alone does not prove isolation from existing paths.

**Invocation and PAM:** Require PAM gating for every `gecko-*` operator workflow, including `gecko-get`, `gecko-delete` and any future approved create/update workflows. Do not provide a standing, ungated read path in this design. Keep `gecko-get` and `gecko-delete` separately grantable, while sharing one Gecko-domain executor initially. An incident approval may include both capabilities when authorized; it is not required for every verb or execution.

Follow the platform workflow PAM approval policy:

* Default eligible requesters and approvers to `group:gcp-hcp-eng@redhat.com`, with membership configured through the normal infrastructure configuration. A different eligible engineer approves the request; self-approval is prohibited.
* Allow requests up to four hours, matching the standard platform regional and management-cluster configuration. Requesters choose the duration needed within that maximum; continued access after expiry requires a new approval.
* Require free-text requester justification. Approver justification is optional. Do not introduce a separate structured incident-reference field or an extra approval tier for longer requests within the maximum.
* Permit additional support/CE requester groups only through explicit configuration, without automatically granting platform workflow access. Changes to approver groups are also explicit configuration changes.

Reuse that approval process, not the platform entitlement's unconditional project-wide invocation grant. Use a separately scoped Gecko entitlement/path; neither eligibility nor an approved Gecko grant confers platform invocation authority. The current unconditional project-level elevated `roles/workflows.invoker` grant does not establish domain separation. Detailed IAM conditions and reconciliation of existing broad grants remain implementation/acceptance work.

**Standing-access residual risk:** IAM grants are additive. Owner/Editor or custom roles that grant workflow invocation independently of the conditioned binding can bypass PAM, including for sensitive reads. The approval-gating claim holds only for callers whose effective invocation access is limited to the scoped PAM path. Before adoption, inventory direct, inherited and group-derived invocation grants, remove or narrow routine bypasses, and minimize privileged administrative access. Any retained administrative bypass must have an explicit owner, justification and audit/monitoring controls; it is not an approved Gecko incident grant. Invocation may still produce workflow audit records without a corresponding PAM approval record.

Enforce domain selection through tested IAM conditions/resource classification, not entitlement names, labels or CLI conventions. Candidate Resource Tags must be evaluated for inheritance, tag mutation, missing-tag behavior and propagation. Invocation IAM selects workflows, not arbitrary JSON arguments.

**Customer scope:** Use operational customer scope initially: the grant is scoped to one infrastructure GCP project's Gecko workflows, not to one customer logical namespace. Requesters identify the incident and intended customer scope in the required free-text justification; operators must stay within that scope. Each execution records its logical namespace, resource type and target name (or list operation), correlated with the requester and approval. This is an operational policy with an audit trail, not a technical customer-isolation boundary. Technically enforced per-customer approval scope is deferred to a separate enhancement requiring an additional authorization mechanism. The same invocation audience must be appropriate for every resource/action the workflow exposes; otherwise split the capability or enforce the distinction server-side.

Audit standing/inherited invoker access, workflow chaining and service-account impersonation. Ensure existing automation and the non-PAM activation backend do not unintentionally gain Gecko invocation through standing grants to untagged workflows. Restrict tag administration. Preserve bootstrap activation as a distinct authorization contract even if future creation code is reusable.

**Read data:** Customer data returned through this operator workflow family is intended only for authorized operators and support personnel with an approved operational need. For callers restricted to the scoped PAM path, PAM approval gates access to the read capability and bounds its invocation window; operationally necessary subject emails and Role permissions need not be masked for that audience. This does not authorize unrestricted disclosure of private objects. Define and review returned fields, invocation audiences, execution-view permissions and retention before initial production adoption and whenever expanding read types. PAM invocation gating alone does not define subsequent access to stored results; the execution-result policy below applies, and any retained/exported copies must also be restricted to authorized personnel. Correlate read executions with requester, approval, incident justification and target identifiers so customer-data access through these workflows is auditable. `LOG_NONE` suppresses call logging, not execution arguments/results or their disclosure to execution viewers. Avoid raw connector error dumps and credentials in results; retain useful sanitized audit identifiers.

**Stored execution results:** During an active Gecko PAM grant, an operator may poll their own executions and list/read retained executions and results created by other operators, including executions that predate the grant, within the workflows authorized by that grant in the same infrastructure project. This is a shared operational audience, not creator-only or customer-bound result isolation; a grant does not authorize results from other workflow capabilities or projects. After expiry or revocation, the grant must no longer authorize execution listing, polling or result retrieval. Audit independent standing execution-viewer/admin permissions separately, since those may continue to permit access. Expiry does not delete stored results or retract previously downloaded copies; retention and handling of exported data require separate controls. The [Workflows Invoker role](https://docs.cloud.google.com/iam/docs/roles-permissions/workflows) includes execution get/list permissions, so result visibility must be included when implementing and testing the scoped entitlement, not inferred from the role's name.

### Reliability

* Mutations of replicated resources use the configured write/leader region; read consistency expectations must be explicit. Followers and authorization caches may lag. Verify object state and effective access where relevant; successful deletion is not immediate global revocation.
* Deleting a binding removes one grant, not other bindings. Deleting bootstrap `service-admin-rb` can reopen first-subject-wins activation. No per-project activation lock or guaranteed ownership transfer is supplied; coordination alone does not prevent competing activation.
* Bind deletion to the inspected object using the caller-supplied `expected_uid` and `expected_resource_version` as API-side UID/resourceVersion preconditions, rejecting a changed or recreated object rather than deleting whatever currently has the same name. Verify that the private API supports and enforces these preconditions during implementation; do not fall back to an unconditional delete if they are unsupported. No blind retries of deletion by name: after a conflict or ambiguous outcome, inspect the current state before another explicit operator attempt.
* A missing deletion target returns `not_found` and fails the execution. Do not turn a repeated request against an absent object into silent success.
* Respect finalizers; do not force-remove or bypass them. Distinguish deletion accepted/pending from confirmed disappearance in results. A successful API response is not by itself proof that deletion completed or access was globally revoked.
* Validate bound-Role deletion and any binding/cascade effects before enabling production Role deletion. Only unbound custom Role deletion was tested; the experiment establishes neither bound-Role behavior nor precondition enforcement. Do not automatically recreate deleted grants or treat deletion as ownership transfer; recovery is a separately authorized operator action. Competing activation remains a known risk, not a guarantee supplied by the workflow.

### Operability

**CLI:** Propose `gcphcpctl ops gecko-get` and `gcphcpctl ops gecko-delete`, mapping directly to the workflow names without another command nesting level. These commands reuse the existing workflow client and output formatters, select workflows/entitlements, reuse active incident grants and surface list truncation. Initial list commands perform one execution without automatic pagination; continuation support may be added later. Check execution state and application status before output formatting, and map failures to nonzero exit codes consistently across text, JSON and YAML. This is optional UX, not an enforcement boundary. Security must hold for API, `gcloud` and Console invocation without CLI preflight. When a list is truncated, direct get by an independently known exact name remains available; do not imply it can discover an unknown name beyond the sample. Continuation and server-side filtering need separate design/validation before being added. Exact flags and compatibility remain open.

**Audit:** Correlate requester, approver, justification, grant lifetime, workflow revision/execution and target identifiers. Record individual operations under the incident window without implying that an approval validated every argument. Bound returned data and execution retention; validate what execution viewers can see.

**Rollout acceptance (before production adoption):**

1. Agree resource/audience matrices, initial contracts and unresolved policy choices; implement reviewed metadata, routing, executor IAM/RBAC and entitlement configuration through normal Terraform/GitOps paths.
2. Verify rendered identities/permissions and effective executor authorization using actual workflow requests: intended operations succeed, native/platform and other unapproved operations fail. Explicitly test that a list with omitted, null or empty `project_namespace` is rejected before any connector request, never converted into an all-project list. Test namespace/name format and length boundaries, preserving valid `kube-`, `gke-` and `gmp-` logical namespaces. Verify that missing delete preconditions fail before requests and that stale UID/resourceVersion values are rejected by the API without deleting a changed/recreated object. Validate independent object state after named deletion.
3. Verify live pre-elevation denial for both reads and mutations, approved Gecko-window operations and expiry/revocation using principals without independent broad invocation grants. Separately inventory and test standing Owner/Editor/custom-role bypasses using controlled test principals; remove/narrow routine bypasses and document any retained administrative exception and its audit controls. Do not report PAM denial/expiry as effective for principals with those bypasses. Exercise multiple related operations within one grant; demonstrate CE cannot invoke platform workflows or exploit alternate grants/chaining. Test API/Console paths as well as CLI.
4. Validate read data exposure, result/error handling, pagination/size bounds, audit correlation, tag/IAM propagation, regional routing and applicable convergence behavior. Use disposable fixtures; no customer mutation for acceptance. Explicitly verify normal CLI polling and result retrieval during elevation. Using two test operators, verify that a new active grant permits reading the other operator's earlier retained results within its authorized workflow scope, denies results outside that scope, and no longer permits execution list/get after expiry or revocation when no independent viewing grant exists. Inventory standing viewer/admin paths and verify audit coverage for result access.
5. Reconcile old workflow names, CLI contracts and existing grants explicitly. Document migration/compatibility rather than silently substituting `gecko-delete` for `delete-gecko-rolebinding`.
6. Upon adoption, qualify the routine-read statements in [PAM workflow gating](pam-workflow-gating.md) and [Zero Operator Access](zero-operator-access.md), adding forward-links to this decision for the sensitive Gecko-read exception. Those existing decisions remain unchanged while this proposal is under review.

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

1. Exact operationally necessary read fields for Roles and RoleBindings, and any support/CE audience additions beyond the engineering defaults for the separately grantable, PAM-gated read and delete capabilities. The initial resource/verb matrix is defined above; additional types and create/update are deferred.
2. Exact enforceable domain IAM/tag conditions and handling of existing broad invoker grants. Customer scope is operational as defined above; technically customer-bound approvals are deferred.
3. Exact minimal discovery/connectivity IAM, rendered RBAC and API-compatible namespace/name syntax and length validators, with positive and negative effective-authorization tests. Regional scope, cross-customer logical namespace access and no chaining are defined above; separate read/write executors are deferred unless future risk justifies them.
4. Response-size and execution-duration bounds, exact sanitized error fields, retention periods/exported-data handling, effective execution-access IAM and audit integration. The shared historical-result visibility policy during an active grant is defined above. Initial lists use the 20-item bounded sample above; continuation-token support and bounded multi-page CLI retrieval are deferred future extensions. Result envelopes and CLI failure handling are defined above.
5. Verification of private API UID/resourceVersion precondition enforcement, finalizer/completion behavior and bound-Role cascade semantics before production enablement. The deletion policy above is decided; detailed recovery procedures for competing activation remain to be defined.
6. Adoption timing and migration of the earlier GCP-1503 proposal; final CLI contracts. Create/update remain contingent on concrete use cases and separately reviewed safety/concurrency semantics.

## References and Reconciliation

* Initial list behavior follows the platform [get workflow](https://github.com/openshift-online/gcp-hcp-infra/blob/main/terraform/workflows/get.yaml): a 20-item bounded sample rather than automatic pagination. Gecko CLI output must also make any truncation note visible.
* CLI integration: [workflow client](https://github.com/openshift-online/gcp-hcp-ctl/blob/main/pkg/gcp/workflows/client.go) and [resource/result formatters](https://github.com/openshift-online/gcp-hcp-ctl/blob/main/pkg/output/formatter.go). Reuse these interfaces; Gecko commands must check execution state and application status before formatting, without copying inconsistent failure handling from existing commands.
* Platform PAM implementation: [workflow entitlement](https://github.com/openshift-online/gcp-hcp-infra/blob/main/terraform/modules/workflows/pam.tf), [engineering requester/approver defaults](https://github.com/openshift-online/gcp-hcp-infra/blob/main/terraform/modules/region/variables.tf) and [standard four-hour maximum](https://github.com/openshift-online/gcp-hcp-infra/blob/main/terraform/config/region/generic/variables.tf). Reuse the approval policy while narrowing invocation authority to the Gecko domain.
* [Zero Operator Access](zero-operator-access.md), [PAM workflow gating](pam-workflow-gating.md), [Gecko API aggregation](gecko-api-aggregation.md), [Cloud Workflows automation platform](../automation/cloud-workflows-automation-platform.md) and [cross-region replication](../infrastructure/cross-region-resource-replication.md) supply the existing foundations. Domain-scoped PAM would refine the current project-wide elevation model, not claim it already exists. This proposal also qualifies the existing permanently accessible read-only workflow model: Gecko reads expose customer identity and authorization data and are classified here as sensitive reads requiring PAM, unlike routine platform reads. Adoption requires reconciling that distinction in the PAM gating and Zero Operator Access decisions; this does not change existing platform read access.
* [Interim sign-up decision](marketplace-signup-interim-bootstrap.md): keep sign-up consequences and reactivation risk there; link general operations here after agreement. This proposed architecture outlives sign-up retirement.
* [Documentation PR #187](https://github.com/openshift-online/gcp-hcp/pull/187) is parked as draft; [infra PR #3134](https://github.com/openshift-online/gcp-hcp-infra/pull/3134) contains the earlier binding-specific approach. Neither is replaced or changed by this proposal. Reconcile their contracts and scope only after design agreement.
* [Prior workflow development proposal #1978](https://github.com/openshift-online/gcp-hcp-infra/pull/1978): closed, unmerged design input, not an adopted standard.
