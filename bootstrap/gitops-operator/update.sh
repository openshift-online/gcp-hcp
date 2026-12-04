#!/usr/bin/env bash
# Regenerate bootstrap/gitops-operator generated manifests from the pinned
# OpenShift GitOps Operator OLM bundle recorded in UPSTREAM.yaml.
#
# Mirrors bootstrap/external-secrets/update.sh: a maintainer-only script that
# turns the pinned upstream release into plain Config-Sync-ready YAML without
# an intermediate local Helm chart or .tgz packaging layer.
#
# Usage:
#   ./update.sh --bundle-dir <dir containing manifests/> [--shared-crds-out <file>]
#   ./update.sh --fetch [--authfile <file>] [--shared-crds-out <file>]
#   ./update.sh --mirror [--src-authfile <file>]
#
# Notes:
# - Never prints or persists registry credentials.
# - Verifies SHA-256 digests of every consumed bundle file against UPSTREAM.yaml
#   and rejects any CSV relatedImages entry outside UPSTREAM.yaml allowedImages.
# - --mirror copies each allowedImages ref to UPSTREAM.yaml mirror.prefix with
#   `skopeo copy --all --preserve-digests`, authenticating only the source
#   (--src-authfile) and using the destination's gcloud credential helper. It is
#   maintainer-only and never runs from check.sh or CI.
# - Use --shared-crds-out only when retiring bootstrap/argocd/install.yaml or
#   building an operator-only fresh-cluster parent (applications,
#   applicationsets, appprojects CRDs).
set -euo pipefail
export LC_ALL=C
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UPSTREAM_FILE="$SCRIPT_DIR/UPSTREAM.yaml"

die() { echo "update.sh: $*" >&2; exit 1; }
require_tool() { command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1"; }
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

BUNDLE_DIR=""
FETCH=0
MIRROR=0
AUTHFILE=""
SRC_AUTHFILE=""
SHARED_CRDS_OUT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bundle-dir) BUNDLE_DIR="${2:-}"; shift 2 ;;
    --fetch) FETCH=1; shift ;;
    --mirror) MIRROR=1; shift ;;
    --authfile) AUTHFILE="${2:-}"; shift 2 ;;
    --src-authfile) SRC_AUTHFILE="${2:-}"; shift 2 ;;
    --shared-crds-out) SHARED_CRDS_OUT="${2:-}"; shift 2 ;;
    -h|--help)
      sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
done

for t in yq jq python3; do require_tool "$t"; done
[[ -f "$UPSTREAM_FILE" ]] || die "missing $UPSTREAM_FILE"
if [[ $MIRROR -eq 1 ]]; then
  [[ $FETCH -eq 0 && -z "$BUNDLE_DIR" && -z "$SHARED_CRDS_OUT" && -z "$AUTHFILE" ]] \
    || die "--mirror cannot be combined with --fetch, --bundle-dir, --authfile or --shared-crds-out"
else
  [[ ($FETCH -eq 1 && -z "$BUNDLE_DIR") || ($FETCH -eq 0 && -n "$BUNDLE_DIR") ]] \
    || die "pass exactly one of --bundle-dir DIR or --fetch"
  [[ -z "$SRC_AUTHFILE" ]] || die "--src-authfile is only valid with --mirror"
fi

UPSTREAM_JSON="$(yq eval -o=json '.' "$UPSTREAM_FILE")"
MIRROR_PREFIX="$(jq -er '.mirror.prefix' <<<"$UPSTREAM_JSON")"
[[ "$MIRROR_PREFIX" == */ ]] || die "mirror.prefix must end with /"

# Digest of a remote manifest/index without pulling layers.
ref_digest() {
  local ref="$1" digest
  if command -v sha256sum >/dev/null 2>&1; then
    digest="$(skopeo inspect --raw "docker://$ref" | sha256sum | awk '{print $1}')"
  else
    digest="$(skopeo inspect --raw "docker://$ref" | shasum -a 256 | awk '{print $1}')"
  fi
  printf 'sha256:%s' "$digest"
}

# --mirror: maintainer-only digest-preserving copy of the allowlisted images.
# Source auth comes from --src-authfile; the destination uses the ambient
# gcloud credential helper. Copies land on a digest-derived tag and must
# resolve to the identical digest before the run continues.
if [[ $MIRROR -eq 1 ]]; then
  require_tool skopeo
  [[ -z "$SRC_AUTHFILE" || -f "$SRC_AUTHFILE" ]] || die "src authfile not found: $SRC_AUTHFILE"
  while IFS= read -r ref; do
    [[ "$ref" == registry.redhat.io/*@sha256:* ]] || die "allowlisted ref is not digest-pinned on registry.redhat.io: $ref"
    digest="${ref##*@}"
    path="${ref#registry.redhat.io/}"
    path="${path%@*}"
    dest="${MIRROR_PREFIX}${path}:sha256-${digest#sha256:}"
    COPY_ARGS=(copy --all --preserve-digests "docker://$ref" "docker://$dest")
    [[ -n "$SRC_AUTHFILE" ]] && COPY_ARGS=(copy --src-authfile "$SRC_AUTHFILE" --all --preserve-digests "docker://$ref" "docker://$dest")
    echo "mirror: $ref -> $dest"
    skopeo "${COPY_ARGS[@]}" >/dev/null
    actual="$(ref_digest "$dest")"
    [[ "$actual" == "$digest" ]] || die "mirror digest mismatch for $dest: got $actual, expected $digest"
  done < <(jq -r '.allowedImages[]' <<<"$UPSTREAM_JSON")
  exit 0
fi

# Reject aliases of generated outputs before regeneration or fetching starts.
if [[ -n "$SHARED_CRDS_OUT" ]]; then
  python3 - "$SCRIPT_DIR" "$SHARED_CRDS_OUT" <<'PY'
from pathlib import Path
import sys

root, output = Path(sys.argv[1]), Path(sys.argv[2]).resolve()
for name in ("base/crds.yaml", "base/operator.yaml",
             "components/promoter-controller-config-crd/crd.yaml"):
    generated = (root / name).resolve()
    if output == generated or (output.exists() and generated.exists()
                               and output.samefile(generated)):
        sys.exit(f"update.sh: --shared-crds-out must not overwrite {name}")
PY
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

if [[ $FETCH -eq 1 ]]; then
  require_tool skopeo
  require_tool tar
  BUNDLE_REF="$(jq -er '.bundle.reference' <<<"$UPSTREAM_JSON")"
  SKOPEO_ARGS=(copy "docker://$BUNDLE_REF" "dir:$TMP_DIR/bundle-img")
  if [[ -n "$AUTHFILE" ]]; then
    [[ -f "$AUTHFILE" ]] || die "authfile not found: $AUTHFILE"
    SKOPEO_ARGS=(copy --authfile "$AUTHFILE" "docker://$BUNDLE_REF" "dir:$TMP_DIR/bundle-img")
  fi
  skopeo "${SKOPEO_ARGS[@]}" >/dev/null
  mkdir -p "$TMP_DIR/extracted"
  for layer in $(jq -r '.layers[].digest | sub("^sha256:"; "")' "$TMP_DIR/bundle-img/manifest.json"); do
    tar -xf "$TMP_DIR/bundle-img/$layer" -C "$TMP_DIR/extracted"
  done
  BUNDLE_DIR="$TMP_DIR/extracted"
fi

[[ -d "$BUNDLE_DIR/manifests" ]] || die "--bundle-dir must contain manifests/"

# Verify consumed bundle files against UPSTREAM.yaml digests.
verify_file() {
  local rel="$1"
  local expected actual
  expected="$(jq -er --arg k "$rel" '.bundleFiles[$k]' <<<"$UPSTREAM_JSON")"
  [[ -f "$BUNDLE_DIR/$rel" ]] || die "missing bundle file: $rel"
  actual="$(sha256_of "$BUNDLE_DIR/$rel")"
  [[ "$actual" == "$expected" ]] || die "digest mismatch for $rel (got $actual, expected $expected)"
}

for rel in \
  manifests/argoproj.io_applications.yaml \
  manifests/argoproj.io_applicationsets.yaml \
  manifests/argoproj.io_appprojects.yaml \
  manifests/argoproj.io_rolloutmanagers.yaml \
  manifests/argoproj.io_namespacemanagements.yaml \
  manifests/argoproj.io_notificationsconfigurations.yaml \
  manifests/promoter.argoproj.io_controllerconfigurations.yaml \
  manifests/gitops-operator.clusterserviceversion.yaml; do
  verify_file "$rel"
done

# argocds CRD: accept either the verbatim upstream manifest (strip v1alpha1 and
# spec.conversion) or an already-stripped file matching argocdsV1beta1Sha256.
ARGOCDS_SRC="$BUNDLE_DIR/manifests/argoproj.io_argocds.yaml"
[[ -f "$ARGOCDS_SRC" ]] || die "missing manifests/argoproj.io_argocds.yaml"
ARGOCDS_RAW_SHA="$(jq -er '.bundleFiles["manifests/argoproj.io_argocds.yaml"]' <<<"$UPSTREAM_JSON")"
ARGOCDS_V1B1_SHA="$(jq -er '.argocdsV1beta1Sha256' <<<"$UPSTREAM_JSON")"
ARGOCDS_ACTUAL_SHA="$(sha256_of "$ARGOCDS_SRC")"
ARGOCDS_OUT="$TMP_DIR/argocds.argoproj.io.yaml"

if [[ "$ARGOCDS_ACTUAL_SHA" == "$ARGOCDS_RAW_SHA" ]]; then
  yq eval 'del(.spec.versions[] | select(.name == "v1alpha1")) | del(.spec.conversion)' \
    "$ARGOCDS_SRC" > "$ARGOCDS_OUT"
  [[ "$(sha256_of "$ARGOCDS_OUT")" == "$ARGOCDS_V1B1_SHA" ]] \
    || die "stripped argocds CRD digest did not match UPSTREAM.yaml argocdsV1beta1Sha256"
elif [[ "$ARGOCDS_ACTUAL_SHA" == "$ARGOCDS_V1B1_SHA" ]]; then
  cp "$ARGOCDS_SRC" "$ARGOCDS_OUT"
else
  die "manifests/argoproj.io_argocds.yaml digest $ARGOCDS_ACTUAL_SHA matches neither upstream nor argocdsV1beta1Sha256"
fi

# Verify CSV relatedImages match UPSTREAM.yaml allowedImages exactly.
CSV_JSON="$(yq eval -o=json -I=0 '.' "$BUNDLE_DIR/manifests/gitops-operator.clusterserviceversion.yaml")"
CSV_IMAGES="$(jq -r '[.spec.relatedImages[].image] | unique | sort | .[]' <<<"$CSV_JSON")"
PINNED_IMAGES="$(jq -r '.allowedImages | unique | sort | .[]' <<<"$UPSTREAM_JSON")"
[[ "$CSV_IMAGES" == "$PINNED_IMAGES" ]] \
  || die "CSV spec.relatedImages does not match UPSTREAM.yaml allowedImages"

# 1. Generate base/crds.yaml (4 core operator CRDs, deterministic order, status stripped).
{
  cat <<'EOF'
# GENERATED by bootstrap/gitops-operator/update.sh from UPSTREAM.yaml. Do not edit by hand.
# Four core operator CRDs: argocds (v1beta1-only, spec.conversion removed),
# namespacemanagements, notificationsconfigurations, rolloutmanagers.
EOF
  yq eval 'del(.status)' "$ARGOCDS_OUT"
  for f in \
    manifests/argoproj.io_namespacemanagements.yaml \
    manifests/argoproj.io_notificationsconfigurations.yaml \
    manifests/argoproj.io_rolloutmanagers.yaml; do
    printf '\n---\n'
    yq eval 'del(.status)' "$BUNDLE_DIR/$f"
  done
} > "$SCRIPT_DIR/base/crds.yaml"

# 2. Generate components/promoter-controller-config-crd/crd.yaml (status stripped).
{
  cat <<'EOF'
# GENERATED by bootstrap/gitops-operator/update.sh from UPSTREAM.yaml. Do not edit by hand.
EOF
  yq eval 'del(.status)' "$BUNDLE_DIR/manifests/promoter.argoproj.io_controllerconfigurations.yaml"
} > "$SCRIPT_DIR/components/promoter-controller-config-crd/crd.yaml"

# 3. Generate base/operator.yaml directly from the verified CSV (scoped RBAC,
#    ENABLE_CONVERSION_WEBHOOK="false", WATCH_NAMESPACE="", untuned resources).
printf '%s\n' "$CSV_JSON" > "$TMP_DIR/csv.json"
python3 -I - "$SCRIPT_DIR/base/operator.yaml" "$TMP_DIR/csv.json" "$MIRROR_PREFIX" <<'PY'
import json, subprocess, sys

out_path, csv_path, mirror_prefix = sys.argv[1:4]

def mirror(image):
    # Registry refs are published only through the digest-preserving mirror.
    if image.startswith("registry.redhat.io/"):
        return mirror_prefix + image.split("registry.redhat.io/", 1)[1]
    return image

with open(csv_path) as f:
    csv = json.load(f)
dep = csv["spec"]["install"]["spec"]["deployments"][0]
mgr = next(c for c in dep["spec"]["template"]["spec"]["containers"] if c["name"] == "manager")

cluster_rules = []
for r in csv["spec"]["install"]["spec"]["clusterPermissions"][0]["rules"]:
    # Operator-managed Promoter stays disabled (spec.promoter.enabled=false).
    # Narrow controllerconfigurations from wildcard CRUD (+ finalizers/status) to
    # read-only get/list/watch required by the cached Get/List informer in
    # argocd-operator@a213c171036a (ReconcilePromoterControllerConfiguration and
    # deleteClusterResources) so the manager cannot mutate/delete standalone
    # Promoter ControllerConfiguration objects.
    if r.get("apiGroups") == ["promoter.argoproj.io"] and "controllerconfigurations" in r.get("resources", []):
        cluster_rules.append({
            "apiGroups": ["promoter.argoproj.io"],
            "resources": ["controllerconfigurations"],
            "verbs": ["get", "list", "watch"],
        })
        continue
    # The pinned operator reads Namespace objects and updates tracking labels
    # (restoreTrackingLabelsForOrphanedNamespaces and the NamespaceManagement
    # reconciler in argocd-operator@a213c171036a) but never creates or deletes
    # them. Split namespaces out of the shared core CRUD rule so the manager
    # cannot delete arbitrary cluster namespaces; keep only the verbs actually
    # used for bookkeeping.
    if r.get("apiGroups") == [""] and "namespaces" in r.get("resources", []):
        remaining = [res for res in r["resources"] if res != "namespaces"]
        if remaining:
            nr = dict(r)
            nr["resources"] = remaining
            cluster_rules.append(nr)
        cluster_rules.append({
            "apiGroups": [""],
            "resources": ["namespaces"],
            "verbs": ["get", "list", "watch", "patch", "update"],
        })
        continue
    # The GKE target has no OpenShift OAuth API, and argocd-operator@a213c171036a
    # has no OAuthClient API call (the CSV grant comes from a kubebuilder marker).
    # Drop the unused write grant with the rest of the GKE scoping.
    if r.get("apiGroups") == ["oauth.openshift.io"] and "oauthclients" in r.get("resources", []):
        continue
    # This package targets GKE without OLM. At the pinned manager source the OLM
    # scheme is registered only when IsOLMAPIFound (cmd/main.go cf327714), and
    # the GitopsService controller that consumes Subscriptions/CSVs is set up
    # only on OpenShift. Drop the CSV grant for the explicit no-OLM scope; do
    # not reuse this scoped role where OLM is present.
    if r.get("apiGroups") == ["operators.coreos.com"]:
        continue
    # GitopsService reconciliation is OpenShift-only at cf327714 cmd/main.go;
    # this GKE package neither runs it nor ships its CRD.
    if r.get("apiGroups") == ["pipelines.openshift.io"]:
        continue
    # The OpenShift Apps wildcard grant comes from the kubebuilder marker on the
    # OpenShift-only GitopsService controller
    # (gitops-operator@cf327714 controllers/gitopsservice_controller.go); that
    # controller is set up only when IsOpenShiftCluster() (cmd/main.go:314-326),
    # and no non-test code uses the OpenShift Apps typed client. GKE does not
    # serve apps.openshift.io, so drop the unreachable write grant.
    if r.get("apiGroups") == ["apps.openshift.io"]:
        continue
    # The pinned manager never mints service account tokens: argocd-operator@
    # a213c171036a has no CreateToken/TokenRequest call (only deletion of
    # TokenRequest-created legacy secrets). Drop the unused create grant while
    # keeping pods/eviction create from the same CSV rule.
    resources = [res for res in r.get("resources", []) if res != "serviceaccounts/token"]
    verbs = [v for v in r.get("verbs", []) if v not in ("bind", "escalate")]
    # ClusterRoleBinding cleanup is a label-selected List followed by per-object
    # Delete (deleteClusterResources -> deleteClusterRoleBindings), never
    # DeleteAllOf/collection delete. Keep list/delete; drop deletecollection.
    # RBAC cannot restrict list/deletecollection by label, so ownership is
    # enforced by the selector in the operator, not by resourceNames here.
    if r.get("apiGroups") == ["rbac.authorization.k8s.io"] \
            and "clusterrolebindings" in resources \
            and "deletecollection" in verbs:
        verbs = [v for v in verbs if v != "deletecollection"]
    if verbs and (resources or r.get("nonResourceURLs")):
        nr = dict(r)
        if r.get("resources") is not None:
            nr["resources"] = resources
        nr["verbs"] = verbs
        cluster_rules.append(nr)
cluster_rules.append({
    "apiGroups": ["rbac.authorization.k8s.io"],
    "resources": ["clusterroles"],
    "verbs": ["bind"],
    "resourceNames": ["gitops-hcp-controller-local", "gitops-argocd-server"],
})

ns_rules = csv["spec"]["install"]["spec"]["permissions"][0]["rules"]

non_img_env = {}
img_env = {}
for e in mgr.get("env", []):
    name = e["name"]
    val = e.get("value", "")
    if "IMAGE" in name:
        img_env[name] = mirror(val)
    else:
        non_img_env[name] = val
non_img_env["ENABLE_CONVERSION_WEBHOOK"] = "false"
non_img_env["WATCH_NAMESPACE"] = ""
non_img_env["ARGOCD_CLUSTER_CONFIG_NAMESPACES"] = "argocd"

env_list = (
    [{"name": k, "value": non_img_env[k]} for k in sorted(non_img_env)]
    + [{"name": k, "value": img_env[k]} for k in sorted(img_env)]
    + [
        {"name": "CONTROLLER_CLUSTER_ROLE", "value": "gitops-hcp-controller-local"},
        {"name": "SERVER_CLUSTER_ROLE", "value": "gitops-argocd-server"},
    ]
)

docs = [
    {
        "apiVersion": "v1",
        "kind": "ServiceAccount",
        "metadata": {
            "name": "openshift-gitops-operator-controller-manager",
            "namespace": "gitops-operator",
        },
    },
    {
        "apiVersion": "rbac.authorization.k8s.io/v1",
        "kind": "ClusterRole",
        "metadata": {"name": "openshift-gitops-operator-controller-manager"},
        "rules": cluster_rules,
    },
    {
        "apiVersion": "rbac.authorization.k8s.io/v1",
        "kind": "ClusterRoleBinding",
        "metadata": {"name": "openshift-gitops-operator-controller-manager"},
        "roleRef": {
            "apiGroup": "rbac.authorization.k8s.io",
            "kind": "ClusterRole",
            "name": "openshift-gitops-operator-controller-manager",
        },
        "subjects": [{
            "kind": "ServiceAccount",
            "name": "openshift-gitops-operator-controller-manager",
            "namespace": "gitops-operator",
        }],
    },
    {
        "apiVersion": "rbac.authorization.k8s.io/v1",
        "kind": "Role",
        "metadata": {
            "name": "openshift-gitops-operator-leader-election",
            "namespace": "gitops-operator",
        },
        "rules": ns_rules,
    },
    {
        "apiVersion": "rbac.authorization.k8s.io/v1",
        "kind": "RoleBinding",
        "metadata": {
            "name": "openshift-gitops-operator-leader-election",
            "namespace": "gitops-operator",
        },
        "roleRef": {
            "apiGroup": "rbac.authorization.k8s.io",
            "kind": "Role",
            "name": "openshift-gitops-operator-leader-election",
        },
        "subjects": [{
            "kind": "ServiceAccount",
            "name": "openshift-gitops-operator-controller-manager",
            "namespace": "gitops-operator",
        }],
    },
    {
        "apiVersion": "apps/v1",
        "kind": "Deployment",
        "metadata": {
            "name": "openshift-gitops-operator-controller-manager",
            "namespace": "gitops-operator",
            "labels": {"control-plane": "gitops-operator"},
        },
        "spec": {
            "replicas": 1,
            "selector": {"matchLabels": {"control-plane": "gitops-operator"}},
            "template": {
                "metadata": {
                    "annotations": {"kubectl.kubernetes.io/default-container": "manager"},
                    "labels": {"control-plane": "gitops-operator"},
                },
                "spec": {
                    "securityContext": {"runAsNonRoot": True},
                    "serviceAccountName": "openshift-gitops-operator-controller-manager",
                    "terminationGracePeriodSeconds": 10,
                    "containers": [{
                        "name": "manager",
                        "image": mirror(mgr["image"]),
                        "command": mgr["command"],
                        "args": mgr["args"],
                        "env": env_list,
                        "livenessProbe": mgr["livenessProbe"],
                        "readinessProbe": mgr["readinessProbe"],
                        "ports": mgr["ports"],
                        # Untuned initial budget (official CSV ships resources: {}).
                        "resources": {
                            "requests": {"cpu": "100m", "memory": "256Mi"},
                            "limits": {"cpu": "1", "memory": "1Gi"},
                        },
                        "securityContext": mgr["securityContext"],
                        "volumeMounts": mgr["volumeMounts"],
                    }],
                    "volumes": dep["spec"]["template"]["spec"]["volumes"],
                },
            },
        },
    },
]

header = (
    "# GENERATED by bootstrap/gitops-operator/update.sh from UPSTREAM.yaml. Do not edit by hand.\n"
    "# Scoped GKE operator manifests: no unqualified bind/escalate, no cluster-wide Namespace\n"
    "# create/delete, no operators.coreos.com, pipelines.openshift.io, or\n"
    "# apps.openshift.io grant (GKE),\n"
    "# no unused serviceaccounts/token create, no RBAC collection deletes, ENABLE_CONVERSION_WEBHOOK=\"false\",\n"
    "# WATCH_NAMESPACE=\"\", ARGOCD_CLUSTER_CONFIG_NAMESPACES=\"argocd\", untuned initial\n"
    "# manager resources, no imagePullSecrets; image refs use the digest-preserving\n"
    "# mirror in UPSTREAM.yaml (node service account IAM, no pull secret).\n"
)
parts = []
for d in docs:
    y = subprocess.check_output(["yq", "eval", "-P", "."], input=json.dumps(d), text=True)
    parts.append(y.rstrip("\n"))
with open(out_path, "w") as f:
    f.write(header + "\n---\n".join(parts) + "\n")
PY

# 4. Optional shared Argo CD CRDs export for retiring legacy bootstrap/argocd/install.yaml.
if [[ -n "$SHARED_CRDS_OUT" ]]; then
  {
    cat <<'EOF'
# GENERATED by bootstrap/gitops-operator/update.sh --shared-crds-out from UPSTREAM.yaml.
# Three shared Argo CD CRDs (applications, applicationsets, appprojects) for parent ownership.
EOF
    yq eval 'del(.status)' "$BUNDLE_DIR/manifests/argoproj.io_applications.yaml"
    printf '\n---\n'
    yq eval 'del(.status)' "$BUNDLE_DIR/manifests/argoproj.io_applicationsets.yaml"
    printf '\n---\n'
    yq eval 'del(.status)' "$BUNDLE_DIR/manifests/argoproj.io_appprojects.yaml"
  } > "$SHARED_CRDS_OUT"
  echo "Generated shared CRDs at $SHARED_CRDS_OUT"
fi

echo "Updated bootstrap/gitops-operator generated manifests from UPSTREAM.yaml."
echo "Next: run bootstrap/gitops-operator/check.sh"
