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
4. **Per-target Argo CD server ingress boundary.** Before the seed reconciles,
   restrict ingress to `argocd-server` pods to the trusted IAP proxy path, or
   validate the IAP assertion before requests reach Dex. `base/gitops-instance.yaml`
   mirrors the existing `bootstrap/argocd/argocd-cm-patch.yaml` authproxy
   connector, and the legacy `argocd-server-network-policy` admits all ingress.
   A successful IAP login does not prove that direct in-cluster access is denied.
   The pre-existing signed-IAP/direct-backend hardening criterion recorded in
   [`docs/gitops-migration/gcp-1283/ARGOCD_IAP_VALIDATION.md`](../../docs/gitops-migration/gcp-1283/ARGOCD_IAP_VALIDATION.md)
   remains open and is not resolved by this package.

## Operational Boundaries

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
- **Namespace RBAC:** `base/operator.yaml` keeps `get/list/watch/patch/update` on
  `namespaces` for tracking-label bookkeeping but removes `create`/`delete`.
  `argocd-operator@a213c171036a` only reads namespace objects and updates tracking
  labels; it never creates or deletes `Namespace` objects.
- **Privileged Identity Disposition (`GCP-1429`):** Scoped operator RBAC removes
  unqualified `bind`/`escalate` in favor of a `resourceNames`-bounded `bind` on
  `gitops-hcp-controller-local` and `gitops-argocd-server` (ClusterRoles) and
  the five operator-managed component Roles in `argocd` for instance `gitops`.
  Because the manager runs with `WATCH_NAMESPACE=""`, cluster-wide Secret access
  remains — direct reduction is not full isolation. `gitops-argocd-server` also
  preserves the pinned operator's server-component rules, including
  cluster-wide `get`/`patch`/`delete` on all resources. Replacing that set with
  a finite list changes Argo CD server behavior and is a functionality and
  authority decision tracked under `GCP-1429`, not silently assumed here.
  Privileged identities remain governed by `GCP-1429` and checked against
  `docs/privileged-controller-allowlist.yaml`.
- **Durable Records (Unchanged):**
  - Rehearsal record: [`docs/gitops-migration/gcp-1288/GCP-1288_LIFECYCLE_REHEARSAL.md`](../../docs/gitops-migration/gcp-1288/GCP-1288_LIFECYCLE_REHEARSAL.md)
  - Release validation & RBAC review: [`docs/gitops-migration/gcp-1286/`](../../docs/gitops-migration/gcp-1286/)
  - Configuration ownership & handoff: [`design-decisions/automation/operator-managed-argocd-configuration.md`](../../design-decisions/automation/operator-managed-argocd-configuration.md), [`docs/openshift-gitops-configuration-handoff.md`](../../docs/openshift-gitops-configuration-handoff.md)
