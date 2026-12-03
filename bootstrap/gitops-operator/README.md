# OpenShift GitOps Operator Bootstrap (Opt-In)

> **Status: inactive / opt-in only.** Active `bootstrap/kustomization.yaml` does
> not reference this directory; existing active `bootstrap/` objects and renders
> are unchanged. Nothing here authorizes persistent cluster activation or claims
> vendor GKE support or certification (vendor support/certification targets 1.23
> under `GCP-1444`).

Direct Kustomize manifests for running **OpenShift GitOps Operator `1.22.2-7`**
on GKE without OLM, following the same repository pattern as
`bootstrap/external-secrets/` and `bootstrap/argocd/`.

## Layout

```text
bootstrap/gitops-operator/
├── UPSTREAM.yaml                            # Single pin/provenance source (bundle + 15 digest-pinned images)
├── update.sh                                # Maintainer updater (regenerates generated YAML from pinned bundle)
├── check.sh                                 # Offline Kustomize, digest-allowlist, RBAC, and DAG check
├── base/                                    # Operator Namespace, scoped RBAC, NetworkPolicy, ArgoCD seed, pull ExternalSecret,
│                                            # plus generated operator.yaml and 4 core CRDs (crds.yaml)
├── components/promoter-controller-config-crd/ # Optional controllerconfigurations.promoter.argoproj.io CRD (deletion: detach)
└── overlays/
    ├── mc-region/                           # Management-cluster & region targets (includes Promoter dependency CRD)
    ├── global/                              # Brownfield global targets (omits all promoter.argoproj.io objects)
    └── global-fresh/                        # Fresh global with no standalone Promoter (mutation:ignore + deletion:detach)
```

## Updating & Validating

```bash
# Regenerate generated manifests from an extracted or fetched 1.22.2-7 OLM bundle:
bootstrap/gitops-operator/update.sh --bundle-dir /path/to/bundle
# Or with authenticated skopeo:
bootstrap/gitops-operator/update.sh --fetch --authfile /path/to/pull-secret

# Run offline validation (kubectl kustomize, image allowlist, RBAC/GCP-1429, depends-on DAG):
bootstrap/gitops-operator/check.sh
```

## Required Activation-Side Inputs (Not in Public Repo)

None of the `overlays/*` directories are directly deployable on their own because
private environment project IDs and per-target controller policies stay out of
this public repository. Any activation overlay composing one of these overlays
must supply:

1. **`SecretStore/gitops-registry-bootstrap-gcpsm`** in `gitops-operator` (for
   MC/region: `spec.provider.gcpsm.projectID: <env-global-project-id>`; for
   global: local project auto-detection or explicit project ID). `base/registry.yaml`
   depends on this SecretStore so Config Sync fails closed if it is omitted.
2. **Reviewed per-target controller RBAC** (`ClusterRole/gitops-hcp-controller-local`,
   `ClusterRole/gitops-hcp-controller-cluster` + binding, and any namespace
   prerequisite `Role`/`RoleBinding`s from `GCP-1285`/`GCP-1433`), plus a patch
   appending them to `ArgoCD/argocd/gitops` `config.kubernetes.io/depends-on`.
3. **Day-two single-owner opt-in** in `gcp-hcp-infra` `argocd-config`
   (`operator.scopedControllerRoles: true`, `operator.controllerPermissions.owner: bootstrap`).
   Brownfield targets must source-declare the documented protect/release stages
   for each existing competing owner before operator reconciliation, following
   `docs/openshift-gitops-configuration-handoff.md`. The shipped handoff/release
   components patch both the ArgoCD seed and `argocd-cm`, and the documented
   selector check expects each to match exactly one seed. An OSS Argo CD
   installation may still own `argocd-cm` without an `ArgoCD` CR; in that case
   use a reviewed ConfigMap-only handoff copy. Fresh targets with neither object
   need no seed handoff; they still need the single-owner opt-in above.

### Pull-secret preflight (before the manager starts)

The operator can copy labeled source Secrets into any reconciled ArgoCD instance
namespace except `gitops-operator` itself, and attaches only copies it controls to
operand ServiceAccounts (`argocd-operator@a213c171036a`, `secret.go`).
`WATCH_NAMESPACE=""` watches cluster-wide; `ARGOCD_CLUSTER_CONFIG_NAMESPACES`
does not restrict copying. The intended single instance in `argocd` is a
deployment convention. Inventory checks do not enforce future destinations;
an `argocd`-only credential boundary remains an activation decision, not a
guarantee this package provides.

Two runtime conditions cannot be expressed here; check them under the existing
activation/handoff protocol:

1. **Source.** After the ExternalSecret reports ready, the resulting
   `gitops-operator/redhat-registry-pull-secret` Secret must carry
   `operator.argoproj.io/propagate-image-pull-secret: "true"` and be the only
   Secret in that namespace with that label. Two or more matches make the
   operator skip propagation and delete its own existing copy; rotate through
   the existing ESO/source owner in place, without an overlapping second source.
2. **Target.** `argocd/redhat-registry-pull-secret` must be absent, or
   recognizable as this instance's copy: label
   `operator.argoproj.io/image-pull-secret-source: redhat-registry-pull-secret`
   plus a `controller: true` owner reference to `ArgoCD/gitops` carrying the
   current CR UID. The name alone is not sufficient. An unmanaged Secret of that
   name blocks the copy and replaces operand `imagePullSecrets` with an empty
   list; STOP and resolve it with the current Secret owner under the reviewed
   handoff. Do not delete, relabel, adopt, or edit Secret metadata or finalizers
   automatically.

After the manager reconciles, confirm the copied Secret's ownership and that each
required operand ServiceAccount references it before starting or resuming those
operands. `depends-on` orders object creation only; it does not wait for
asynchronous ESO Secret readiness. Do not print Secret data.

## Operational Boundaries

- **Existing IAP trust boundary:** The seed mirrors the legacy authproxy
  connector, which trusts headers; the legacy server NetworkPolicy admits all
  ingress. This package adds neither signed-IAP assertion validation nor direct
  backend isolation. A successful IAP login does not prove direct access is
  denied. The inherited concern and evidence limits are recorded in
  [`GCP-1283's validation record`](../../docs/gitops-migration/gcp-1283/ARGOCD_IAP_VALIDATION.md).
  Existing target security requirements and owner disposition still apply;
  this package neither resolves nor waives them or selects a new network design.
- **Shared Argo CD CRDs (`applications`, `applicationsets`, `appprojects`):**
  During brownfield adoption, active `bootstrap/argocd/install.yaml` continues
  to own these three CRDs (as exercised in `GCP-1288`). When retiring legacy
  `install.yaml` or building an operator-only fresh-cluster parent, run
  `update.sh --bundle-dir /path/to/bundle --shared-crds-out <path>` (or
  `--fetch` with an authenticated `--authfile`) to emit the pinned 1.22.2-7
  schemas.
- **Standalone Promoter on Global:** `overlays/global/` emits zero
  `promoter.argoproj.io` objects and `base/gitops-instance.yaml` sets
  `spec.promoter.enabled: false` and `spec.sourceHydrator.enabled: false`,
  preserving the existing standalone upstream Promoter deployment and schema.
  `base/operator.yaml` narrows the manager ClusterRole on
  `promoter.argoproj.io/controllerconfigurations` to read-only `get/list/watch`
  (removing wildcard write/delete/subresource verbs) so the operator cannot
  modify or delete standalone `ControllerConfiguration` objects.
  `overlays/global-fresh/` protects existing schemas via `mutation: ignore` +
  `deletion: detach` and declares no `depends-on` edges targeting it.
  Before handoff, inspect `argocd/promoter-controller-configuration`. If its
  `app.kubernetes.io/managed-by` label equals `gitops` (the ArgoCD CR name), STOP
  for its existing source owner to resolve: the disabled Promoter path attempts
  deletion, which this read-only role denies. This is the pinned helper's label
  test, not proof of controlling ownership. Preserve standalone Promoter
  configuration; do not add delete access.
- **Upstream Promoter duration validation:** The pinned ControllerConfiguration
  schema permits strings that its typed reader cannot decode. Use Go durations
  such as `5m`, not `5min`: an invalid `requeueDuration` in
  `argocd/promoter-controller-configuration` can block operator reconciliation
  even with operator-managed Promoter disabled. Correct invalid values through
  the object's existing source owner; preserve standalone Promoter configuration.
  This package creates no ControllerConfiguration object and leaves the upstream
  schema unchanged; admission validation needs an upstream fix.
- **Namespace RBAC:** `base/operator.yaml` keeps `get/list/watch/patch/update` on
  `namespaces` for tracking-label bookkeeping but removes `create`/`delete`.
  `argocd-operator@a213c171036a` only reads namespace objects and updates tracking
  labels; it never creates or deletes `Namespace` objects.
- **Manager Token and Collection Delete RBAC (`GCP-1433`):** The generated
  manager ClusterRole no longer grants `create` on `serviceaccounts/token`.
  `argocd-operator@a213c171036a` has no `CreateToken`/`TokenRequest` call, so
  the grant was unused; `pods/eviction` create remains. The RBAC rule also
  drops `deletecollection`. Owned cleanup lists by the
  `argocd.argoproj.io/managed-by` selector and deletes each object
  (`deleteClusterResources`), which needs `list` and `delete`; RBAC cannot
  restrict `list` by label. The unused OpenShift `oauth.openshift.io`
  OAuthClient write grant is also removed: the pinned operator makes no
  OAuthClient API call, and the GKE target has no such API. The
  `apps.openshift.io` wildcard write grant is removed for the same reason: its
  only source is a kubebuilder marker on the OpenShift-only GitopsService
  controller, which this package never starts, and GKE does not serve that
  group.
- **Server Secret/ConfigMap and AppProject Scope (`GCP-1433`):**
  `gitops-argocd-server` keeps cluster-wide `get`/`patch`/`delete` on Secrets
  and ConfigMaps (via the retained wildcard rule under GCP-1429) but obtains
  `create`/`list`/`watch`/`update` only from the namespaced
  `gitops-argocd-server-local` Role/RoleBinding in `argocd`, matching the
  legacy bootstrap install. That same Role carries `create`/`update` on
  `appprojects` in `argocd`; those two verbs are namespaced. Existing
  cluster-wide reads and `patch`/`delete` access remain under `GCP-1429`.
- **Privileged Identity Disposition (`GCP-1429`):** Scoped operator RBAC removes
  unqualified `bind`/`escalate` in favor of a `resourceNames`-bounded `bind` on
  `gitops-hcp-controller-local` and `gitops-argocd-server` (ClusterRoles) and
  the five operator-managed component Roles in `argocd` for instance `gitops`.
  Because the manager runs with `WATCH_NAMESPACE=""`, cluster-wide Secret access
  remains — direct reduction is not full isolation. The operator-generated
  ApplicationSet ClusterRole
  (`gitops-argocd-argocd-applicationset-controller`) keeps the pinned
  cluster-wide read on Secrets/ConfigMaps; the pinned reconciler rewrites
  differing rules, so this package does not narrow it. `gitops-argocd-server`
  also preserves the pinned operator's broad cluster-wide `get`/`patch`/`delete`
  server rule. Selected writes are namespaced as described above; replacing the
  remaining broad rule with a finite list changes Argo CD server behavior and is
  a functionality and authority decision tracked under `GCP-1429`, not silently
  assumed here.
  Privileged identities remain governed by `GCP-1429` and checked against
  `docs/privileged-controller-allowlist.yaml` for the active bootstrap and the
  three public overlays. `check.sh` does not validate private target activation
  policy (inputs appended outside this repository); the synthetic activation
  composition is a composition check, not private target policy validation.
- **Durable Records (Unchanged):**
  - Rehearsal record: [`docs/gitops-migration/gcp-1288/GCP-1288_LIFECYCLE_REHEARSAL.md`](../../docs/gitops-migration/gcp-1288/GCP-1288_LIFECYCLE_REHEARSAL.md)
  - Release validation & RBAC review: [`docs/gitops-migration/gcp-1286/`](../../docs/gitops-migration/gcp-1286/)
  - Configuration ownership & handoff: [`design-decisions/automation/operator-managed-argocd-configuration.md`](../../design-decisions/automation/operator-managed-argocd-configuration.md), [`docs/openshift-gitops-configuration-handoff.md`](../../docs/openshift-gitops-configuration-handoff.md)
