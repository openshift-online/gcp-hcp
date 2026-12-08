# Gecko operator workflow experiment

**Recorded date:** 2026-12-07

**Status:** Historical dev feasibility evidence, not a production implementation or deployment guide.

Design proposal: [Separate Gecko Operator Workflows by Domain and Invocation Audience](../../design-decisions/identity/gecko-operator-workflows.md). Related implementation card: [GCP-1503](https://redhat.atlassian.net/browse/GCP-1503).

## Scope and safety

A user-requested temporary experiment exercised Gecko's private aggregated API using
Cloud Workflows and an isolated executor in a disposable regional dev environment.
Both workflows were deliberately **not PAM-gated**. That exception is not the
production recommendation. Sources here are inert historical snapshots: they are
not registered with Terraform, Helm or GitOps and must not be deployed as-is.
Do not run customer mutations or deploy these permissive dev entry points from
this archive. No commands or deployments were executed while importing it.

Only disposable Roles/RoleBindings were created for the tests. Roles contained
`cluster.get` only; binding subjects used reserved `example.invalid` addresses.
Recorded fixture cleanup passed. Experimental workflows/GSA/RBAC were retained
at the end of the recorded run; this archive makes no claim about their current
existence and does not tear them down.

## Recorded evidence

The following evidence was recorded on 2026-12-07. It is historical, not a current live-state check; no production enforcement is implied:

* Regional dev project `dev-reg-na-ne2-gbarabasg163`, location `northamerica-northeast2`: `gecko-delete` revision `000004-f63` and `gecko-get` revision `000001-194` share `gecko-delete-experiment@dev-reg-na-ne2-gbarabasg163.iam.gserviceaccount.com`.
* Both workflows are deliberately **not PAM-gated**, an explicitly requested temporary dev exception, not the production recommendation. The GSA's only direct project IAM grant is `roles/container.clusterViewer`; separate experimental ClusterRole/ClusterRoleBinding now grants `get/list/delete` only for Gecko Roles and RoleBindings. Earlier denied Gecko reads predate that deliberate RBAC expansion.
* Actual named RoleBinding deletion and unbound custom Role deletion passed, with independent absence checks and complete control objects unchanged. All four Role/RoleBinding get/list combinations matched independent reads. Invalid inputs failed before connector invocation; missing objects returned application errors. Logical namespaces exercised `kube-`, `gke-` and `gmp-` prefixes without native Namespace creation.
* Disposable fixtures were cleaned up; experimental workflows/GSA/RBAC were retained. Read and Role extensions did not change project IAM. Neither repository sources nor infra PR #3134 were modified by these experiments.
* An initial fixture used obsolete singular `spec.condition` from a stale checkout; the API warned and dropped it, the safety check stopped, and it was immediately cleaned up. Deployed image `c1d4036` supports structured `spec.conditions` (key/operator/values), not the obsolete Cedar-text field. Later successful fixtures used read-only Roles and reserved `example.invalid` subjects.
* Evidence demonstrates feasibility, not PAM enforcement, absolute minimum effective IAM, public effective-access revocation, cross-region convergence, bound-Role cascades, multipage behavior or production readiness.

## Sequence and interpretation

### 1. Isolated executor and RoleBinding deletion

The dedicated GSA received `roles/container.clusterViewer` as its only direct
project role. The [IAM comparison](results/iam-verification.json) records that
other project bindings and audit settings were unchanged; it is not a complete
inherited/group/cross-project authorization audit.

Before explicit Gecko RBAC, the connector returned 403. After delete-only RBAC
was applied, an immediate request still returned 403, followed by a later
missing-target 404 roughly 30 seconds later. Cache/authorization propagation is
consistent with that observation, but the responsible layer was not isolated.
A temporary same-executor probe also denied sampled Gecko RoleBinding GET,
native Pod GET and native Secret GET. The probe was removed. The Gecko GET denial
belongs to this earlier stage and must not be presented as the final policy.

The initial obsolete `spec.condition` fixture was rejected by the safety check
when the API warned and dropped that field, then cleaned up. The running
`c1d4036` API supports structured `spec.conditions` with key/operator/values, not
the obsolete singular Cedar-text field. See the
[pinned API type](https://github.com/openshift-online/gecko/blob/c1d4036/platform-api/api/private/v1/rolebinding_types.go).
Do not interpret that failed fixture attempt as missing conditions support.

The successful RoleBinding test used a read-only fixture Role and two disposable
bindings in a `kube-` logical namespace. Revision `000003-a08` deleted only
`delete-me`. Independent reads confirmed its absence and the complete unchanged
`keep-me` control object. The remaining fixtures were cleaned up. The
[result](results/rolebinding-delete.json), [fixtures](fixtures/rolebinding-delete/)
and [historical workflow](historical/gecko-delete-rolebindings-only.yaml) preserve
that stage. [Validation failures](results/delete-input-validation.json) record
six rejected inputs before any connector request: empty name, percent encoding,
NUL, null namespace, path traversal and unsupported resource type.

### 2. Unbound Role deletion

Revision `000004-f63` extended the allow-list to `roles` as well as `rolebindings`.
Its intermediate [RBAC snapshot](historical/rbac-delete-roles-and-rolebindings.yaml)
remained delete-only. The same GSA and project IAM were used.
Two unbound read-only custom Roles were created in a `gke-` logical namespace.
The workflow deleted `delete-custom-role`; an independent read returned NotFound
and the complete `keep-custom-role` control remained unchanged. Repeated deletion
returned application error/404, and unsupported resource inputs failed before
connector invocation. Cleanup removed the control. See the
[result](results/role-delete.json) and [fixtures](fixtures/role-delete/).
No bound-Role cascade or finalizer behavior was demonstrated.

### 3. Get/list extension

`gecko-get` revision `000001-194` used the same Gecko-domain executor, not a
separate reader identity. Its [final RBAC](rbac.yaml) added `get` and `list` only
on Gecko Roles and RoleBindings; project IAM was unchanged.
In a `gmp-` logical namespace, all four combinations (Role get/list and
RoleBinding get/list) matched independent operator reads and left complete
fixture objects unchanged. Missing-object reads returned application error/404.
Unsupported type, empty/null name, traversal name, missing namespace and encoded
namespace cases failed before the connector. Fixtures were cleaned up and the
existing delete workflow was unchanged. See the [result](results/read.json) and
[fixtures](fixtures/read/). Lists used single-item fixtures with no continuation
token; these tests do not establish pagination or a production list-size limit.

## Differences from the production proposal

- **No PAM:** the experiment cannot establish approval, domain-isolated invocation,
  grant expiry or stored-result access policy. Its untagged entry points could be
  covered by existing standing invoker grants.
- **Results:** API errors are caught and returned as `status: error` even when the
  execution state is `SUCCEEDED`. Validation errors fail the execution. Check both
  execution state and application status; gcloud shell exit alone is insufficient.
  The ADR proposes stricter failed-execution semantics for API errors.
- **Reads:** the workflow returns API data under `data`, including subjects and Role
  permissions, not the ADR's CLI-compatible `resource`/`items` envelope. It returns
  one API response as-is, without `limit=20` or automatic continuation handling.
- **Logging:** `LOG_NONE` was used for the experimental workflow deployments, but
  call-log configuration is not encoded in the workflow source YAML. Execution
  arguments/results remain visible subject to effective permissions and retention;
  `LOG_NONE` does not redact them.
- **Safety/effective access:** fixture identity checks and independent reads were
  performed by the test operator. No global revocation, replication convergence,
  bound-Role cascade, finalizer, absolute-minimum IAM or production-readiness
  guarantees follow from those tests.

## Archived artifacts

These selected sources, fixture inputs and machine-readable outcome summaries were
copied byte-for-byte from the recorded experiment. They contain disposable fixture
subjects and dev resource identifiers, not customer objects or credentials.
[artifact-manifest.json](artifact-manifest.json) maps original relative artifact
names to archived paths and records SHA-256 checksums. This is a curated archive,
not the full raw terminal/IAM-policy dump or an automated reproduction package.
Historical test scripts, raw command logs, credentials and workstation-specific
paths are not included. The source notes above consolidate the chronology and
its later corrections; earlier "not yet tested" observations must not override
the completed results.

- Final sources: [gecko-delete](workflows/gecko-delete.yaml),
  [gecko-get](workflows/gecko-get.yaml), [RBAC](rbac.yaml).
- Historical RoleBinding-only stage: [workflow](historical/gecko-delete-rolebindings-only.yaml)
  and [RBAC](historical/rbac-delete-rolebindings-only.yaml).
- Intermediate Roles/RoleBindings delete-only [RBAC](historical/rbac-delete-roles-and-rolebindings.yaml).
- Fixture inputs: [RoleBinding deletion](fixtures/rolebinding-delete/),
  [Role deletion](fixtures/role-delete/), [reads](fixtures/read/).
- Recorded outcomes: [RoleBinding deletion](results/rolebinding-delete.json),
  [Role deletion](results/role-delete.json), [reads](results/read.json),
  [initial project IAM comparison](results/iam-verification.json),
  [initial delete-input validation](results/delete-input-validation.json).
