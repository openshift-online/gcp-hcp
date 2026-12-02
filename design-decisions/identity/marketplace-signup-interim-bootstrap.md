# Interim Sign-Up Service to Bootstrap Customer Project Activation

***Scope***: GCP-HCP

**Date**: 2026-11-17

## Decision

Provide an interim, minimal sign-up service intended for selected internal Red Hat teams participating in the Private Preview. A participant signs in with a Red Hat Google Workspace identity and submits a GCP project ID to trigger the existing `activate-project` Cloud Workflow. The service validates identity but does not verify project ownership. It is retired when the GCP Marketplace Integration via the Entitlement Gateway provides the customer's identity and target GCP project ID.

## Context

- **Problem Statement**: Private Preview participants need the initial `service-admin` RoleBinding in their project's namespace. The GCP Marketplace Integration via the Entitlement Gateway does not yet provide the customer's Google email or target GCP project ID to the activation flow. Without both values, the platform cannot establish the first administrator.
- **Constraints**:
  - Only Red Hat Google Workspace identities (`@redhat.com`, verified via the signed `hd` claim together with email-domain agreement) may pass the gate — not arbitrary Google credentials
  - The service must be reachable from the public internet but is not advertised; the URL is shared directly with Private Preview participants
  - No new workflow or platform code may be introduced — provisioning must reuse `activate-project` unchanged
  - The service is stateless: the sign-in ID token is sent with the single sign-up request and never persisted — there is no session store and no database
  - Every successful activation must attempt a team notification containing the signer, project, and outcome, without adding mail credentials or an external mail provider
- **Assumptions**:
  - Private Preview participants are selected internal Red Hat teams
  - The GCP Marketplace Integration via the Entitlement Gateway will eventually provide the customer's identity and target GCP project ID, making this service redundant

## Alternatives Considered

1. **Operator-assisted activation**: A GCP HCP operator invokes `activate-project` on behalf of each participant. This works but adds onboarding toil and makes the team the queue for every activation.
2. **Interim sign-up service (chosen)**: A small SPA + API that authenticates a Red Hat Google identity and invokes `activate-project` with the submitted project ID and authenticated email.

## Decision Rationale

* **Justification**: The service removes per-participant operator toil while reusing the existing activation workflow unchanged, adding no data store, and gating activation on a cryptographically verified Red Hat identity. First-subject-wins in `activate-project` prevents a second identity from claiming the same namespace.

* **Evidence**: The service is implemented and live in the `cveiga` dev environment, with successful end-to-end activations (new activations and already-active outcomes) performed with real Red Hat identities. Backend behavior — ID token validation (JWKS signature, issuer, audience, expiry, `email_verified`), `hd` policy enforcement, NFC email normalization, workflow invocation with outcome mapping, and structured audit logging — is covered by tests. See the experiment and OpenSpec change linked under References.

* **Comparison**: Operator-assisted activation works but makes every onboarding dependent on the GCP HCP team. The interim service keeps the same activation semantics while allowing participants to initiate activation directly.

## Consequences

### Positive

* Participating teams can initiate the initial `service-admin` grant without GCP HCP operator toil.
* The submitting team member becomes the initial `service-admin`; subsequent delegation uses normal role management.
* The service reuses `activate-project`, is stateless, and holds no application credentials.
* Each successful activation attempts a best-effort team notification.

### Negative

* Project ownership is not verified; first-subject-wins means a mistaken claim requires the operator-run revocation path tracked by [GCP-1503](https://redhat.atlassian.net/browse/GCP-1503).
* Selected-team access is not technically enforced: any verified `@redhat.com` identity that knows the URL can submit a project ID. This broader internal audience is an explicitly accepted risk for the interim Private Preview.
* The authenticated email and project ID appear in IAM-scoped Workflow execution records and backend audit logs; raw tokens are never logged.

## Cross-Cutting Concerns

### Security

* Google ID tokens are fully validated; the signed `hd` claim and email domain must both be `redhat.com`.
* The public surface is the SPA plus `POST /api/v1/signup`. The backend has no secrets; Workload Identity provides access.
* The backend can invoke all non-PAM-gated regional workflows through the platform's shared conditional `roles/workflows.invoker` binding, although it only needs `activate-project`. It also has `roles/integrations.integrationInvoker` for notifications.
* Cloud Armor and application rate limiting are omitted for the small internal preview; audit logs are monitored for anomalous per-subject activity. Both controls are required before expanding the audience.

### Operability

* ArgoCD deploys the service behind the shared regional Gateway.
* `signup-notify` sends best-effort email after activation. Failure is logged, not retried, and does not affect sign-up.

### General operator deletion of Gecko RoleBindings

`delete-gecko-rolebinding` is a general-purpose operator process for deleting a specified Gecko RoleBinding, regardless of whether it was created by sign-up, delegation or another authorized path. Correcting a sign-up grant is one use case, not a restriction on its scope.

**Implementation status:** The new regional, PAM-gated `delete-gecko-rolebinding` workflow and executor RBAC changes for [GCP-1503](https://redhat.atlassian.net/browse/GCP-1503) are being implemented separately in `gcp-hcp-infra`. The following is the intended recovery path, not a claim that it is deployed or live-verified. Confirm deployment of the dedicated workflow, executor RBAC and PAM gating in the target region before use. The existing generic `delete` and `activate-project` workflows remain unchanged.

1. Identify the exact Gecko RoleBinding, its subject and role, and the Gecko logical project ID. Select the regional infrastructure project and workflow location that serve it; these are distinct from the customer's project ID. Where RoleBinding replication is enabled, use the configured write/leader region rather than a read-only follower.
2. Request a justified, time-bounded grant from that regional project's `workflows-invoker` PAM entitlement and wait for approval by another eligible approver. Follow the [PAM workflow-gating decision](pam-workflow-gating.md); verify the deployed tag, entitlement and effective IAM rather than assuming other IAM grants cannot bypass the gate.
3. Once deployed and verified, invoke the regional PAM-gated `delete-gecko-rolebinding` Cloud Workflow with the following JSON input, replacing both placeholders with the confirmed target:

   ```json
   {
     "project_namespace": "<gecko-logical-project-id>",
     "binding_name": "<exact-gecko-rolebinding-name>"
   }
   ```

   This targets Gecko RoleBindings in `gcp.managed.openshift.io`, not native Kubernetes RoleBindings in `rbac.authorization.k8s.io`. `project_namespace` is the Gecko logical project ID, not the regional infrastructure project or a Kubernetes system namespace. `binding_name` identifies one exact Gecko RoleBinding; no `resource_type` selector is used. Both inputs must be non-empty, valid strings representing safe single URL path segments. The intended workflow rejects invalid inputs before making an API request.
4. Inspect the returned workflow **result**, requiring `status: success`; a completed Cloud Workflow execution alone does not prove deletion, because the intended contract returns API failures (including a missing binding) as `status: error`. Investigate errors before retrying. Independently confirm the target is absent and inspect remaining grants and effective access; retain the execution and PAM audit references.

**Any-name scope tradeoff:** Recovery must support any valid Gecko RoleBinding name, not just the activation-created `service-admin-rb`, in any Gecko logical namespace. Mistaken, stale or abusive grants can have arbitrary names. The intended executor ClusterRole grants only `delete` on `rolebindings` in `gcp.managed.openshift.io`, without a `resourceNames` restriction, and its ClusterRoleBinding applies across logical namespaces. It does not grant `deletecollection`. This broad scope increases the impact of an operator selecting the wrong target and is shared by workflows using the executor identity; PAM approval, the dedicated Gecko-only target contract, explicit target review and audit records remain important controls.

The `kube-`, `gke-` and `gmp-` namespace-prefix protections remain in place for native Kubernetes resources supported by `delete` (pods, jobs and deployments). They do **not** apply to Gecko RoleBindings: Gecko logical project IDs may legitimately begin with those prefixes and need not correspond to Kubernetes Namespace objects. The dedicated workflow does not inherit these Kubernetes prefix restrictions or `activate-project`'s own validation rules; neither existing workflow is modified.

A single deletion removes only the specified binding. Other RoleBindings and grants remain unchanged and may still authorize the subject. Deletion does not block a fresh activation or establish project ownership. In particular, deleting the bootstrap `service-admin-rb` can reopen the first-subject-wins race: another verified Red Hat user who knows the sign-up URL can claim the project before the intended subject. Coordination alone does not prevent this. No supported per-project activation lock or restriction has been established here; this workflow revokes one binding, not a guaranteed ownership-transfer procedure. Operators must account for this residual risk when planning a correction rather than assume activation is suspended or promise a protected handover. Where [cross-region replication](../infrastructure/cross-region-resource-replication.md) is enabled, deletion propagation and regional authorization-cache convergence are asynchronous. Do not promise immediate global revocation; verify the relevant regions and effective access after convergence.

## Sunset Condition

Retire the service when the GCP Marketplace Integration via the Entitlement Gateway provides the customer's identity and target GCP project ID. Remove the ArgoCD application, OAuth client, Terraform identity resources, DNS, and `signup-notify` integration together.

Track and reassess this interim decision through [GCP-1509](https://redhat.atlassian.net/browse/GCP-1509) under [GCP-1032](https://redhat.atlassian.net/browse/GCP-1032) at each Private Preview milestone.

## References

* Experiment: [`experiments/marketplace-signup-service/`](../../experiments/marketplace-signup-service/) (README, backend, frontend)
* OpenSpec change: `add-marketplace-signup-service` (spec deltas and design notes D1–D8, including the ownership-verification exit options)
* Marketplace identity study: `studies/marketplace/gcp-marketplace-pubsub-and-customer-identity.md` (branch `GCP-1377-marketplace-identity-study`)
* Related decisions: [pam-workflow-gating](pam-workflow-gating.md), [zero-operator-access](zero-operator-access.md), [iap-authentication](iap-authentication.md)
