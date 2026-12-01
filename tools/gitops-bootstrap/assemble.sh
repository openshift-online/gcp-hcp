#!/usr/bin/env bash
# Assemble an INACTIVE, offline MC, region or global workload bundle
# (GCP-1280 Step 2; global operator adoption in GCP-1186) from render.sh output
# plus the templates in bundle-templates/.
#
# Never contacts a network or a cluster. Takes synthetic or real GCP global
# project IDs as plain input and writes nothing outside the new output
# directory (and the optional shared-CRD artifact file). `global` is the Argo CD
# operator workload only: it declares no promoter.argoproj.io CRD or CR by
# default so the existing standalone upstream Promoter v0.49 owner keeps the
# shared schema and its CRs. Any other value is rejected before any work
# happens.
#
# See ../../bootstrap-gitops/README.md for the ownership model and
# README.md in this directory for the renderer contract it builds on.
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage: assemble.sh --type mc|region|global --global-project-id <project-id> \
         --output-dir <new-dir> [--shared-crds-output <new-file>] \
         [--pins FILE] [--image-allowlist FILE] [--template-dir DIR] \
         [--namespace NAME] [--instance-name NAME] [--instance-namespace NAME] \
         [--scoped-rbac --controller-cluster-role NAME --server-cluster-role NAME] \
         [--controller-policy FILE] \
         [--promoter-controller-configuration absent|create-if-absent]

  --type                 mc, region or global. Anything else is rejected.
                          global is the Argo CD operator workload only: no
                          Promoter deployment and no promoter.argoproj.io
                          CRD/CR by default.
  --global-project-id    Global GCP project ID holding the registry pull secret
                          (ESO controller identity reads it; no cluster IDs/keys).
  --output-dir           New directory for the self-contained bundle (must not exist).
  --shared-crds-output   Optional new file: the three shared Application/
                          ApplicationSet/AppProject CRDs for the later parent.
  --pins                 Default: pins.yaml next to this script.
  --image-allowlist      Default: allowed-images.txt next to this script.
  --template-dir         Default: bundle-templates next to this script (used by
                          the tests to prove the fail-closed checks).
  --namespace            Operator namespace. Default: gitops-operator.
  --instance-name        ArgoCD instance name. Default: gitops. Must not be
                          `argocd` (the operator would create an `argocd-cluster`
                          admin Secret colliding with the ESO metadata Secret).
  --instance-namespace   Argo CD instance namespace. Default: argocd.
  --controller-cluster-role  Reviewed controller ClusterRole. Required with
                          --scoped-rbac.
  --server-cluster-role  Reviewed Argo CD server ClusterRole. Requires
                          --scoped-rbac.
  --scoped-rbac          GCP-1286 scoped identity: pre-create both cluster
                          roles, set defaultClusterScopedRoleDisabled, and
                          narrow the manager ClusterRole to a resourceNames bind.
  --controller-policy    Reviewed controller policy artifact (plain YAML, see
                          testdata/controller-policy/README.md and README.md).
                          Requires --scoped-rbac. Replaces the interim-parity
                          wildcard role with the artifact's local ClusterRole
                          and a bundle-owned cluster read/write ClusterRole, and
                          declares the artifact's namespace prerequisites in the
                          same bundle, ordered before the ArgoCD seed.
  --promoter-controller-configuration
                         global only. `absent` (default) declares no
                          promoter.argoproj.io object: the existing standalone
                          upstream Promoter owner keeps the shared newer schema
                          and its CRs. `create-if-absent` declares only the
                          pinned 1.22 controllerconfigurations CRD with
                          mutation: ignore + deletion: detach, for a global
                          target with no existing Promoter owner (fresh
                          install); it is never a depends-on target. Not valid
                          for mc or region, and not an approval to overwrite an
                          existing newer schema.
EOF
}

die() { echo "assemble.sh: $*" >&2; exit 1; }
require_tool() { command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1"; }

valid_dns_label() { [[ "$1" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ && ${#1} -le 63 ]]; }
# DNS-1123 subdomain (max 253), the rule Kubernetes applies to most object names.
valid_dns_subdomain() { [[ "$1" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$ && ${#1} -le 253 ]]; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TYPE=""
GLOBAL_PROJECT_ID=""
OUTPUT_DIR=""
SHARED_CRDS_OUTPUT=""
PINS_FILE="$SCRIPT_DIR/pins.yaml"
ALLOWLIST_FILE="$SCRIPT_DIR/allowed-images.txt"
TEMPLATE_DIR="$SCRIPT_DIR/bundle-templates"
NAMESPACE="gitops-operator"
INSTANCE_NAME="gitops"
INSTANCE_NAMESPACE="argocd"
CONTROLLER_CLUSTER_ROLE=""
SERVER_CLUSTER_ROLE=""
SCOPED_RBAC="false"
CONTROLLER_POLICY_FILE=""
PROMOTER_CC_MODE="absent"
PROMOTER_CC_MODE_SET="false"
GLOBAL_PROMOTER_NAMESPACE="promoter-system"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --type) TYPE="$2"; shift 2 ;;
    --global-project-id) GLOBAL_PROJECT_ID="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --shared-crds-output) SHARED_CRDS_OUTPUT="$2"; shift 2 ;;
    --pins) PINS_FILE="$2"; shift 2 ;;
    --image-allowlist) ALLOWLIST_FILE="$2"; shift 2 ;;
    --template-dir) TEMPLATE_DIR="$2"; shift 2 ;;
    --namespace) NAMESPACE="$2"; shift 2 ;;
    --instance-name) INSTANCE_NAME="$2"; shift 2 ;;
    --instance-namespace) INSTANCE_NAMESPACE="$2"; shift 2 ;;
    --controller-cluster-role) CONTROLLER_CLUSTER_ROLE="$2"; shift 2 ;;
    --server-cluster-role) SERVER_CLUSTER_ROLE="$2"; shift 2 ;;
    --scoped-rbac) SCOPED_RBAC="true"; shift ;;
    --controller-policy) CONTROLLER_POLICY_FILE="$2"; shift 2 ;;
    --promoter-controller-configuration)
      PROMOTER_CC_MODE="$2"; PROMOTER_CC_MODE_SET="true"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
  esac
done

# Target type is the very first decision. global exists only as the Argo CD
# operator workload: it never installs Promoter and never declares the shared
# newer promoter schema unless the caller explicitly asks for the fresh-install
# create-if-absent mode below.
case "$TYPE" in
  mc|region|global) ;;
  "") usage; die "missing required argument --type (mc, region or global)" ;;
  *) die "unsupported --type '$TYPE' (only mc, region or global)" ;;
esac
case "$PROMOTER_CC_MODE" in
  absent|create-if-absent) ;;
  *) die "--promoter-controller-configuration must be absent or create-if-absent, not '$PROMOTER_CC_MODE'" ;;
esac
if [[ "$TYPE" != "global" ]]; then
  [[ "$PROMOTER_CC_MODE_SET" == "false" ]] \
    || die "--promoter-controller-configuration is global only (mc and region keep their reviewed ControllerConfiguration CRD)"
fi
[[ -n "$GLOBAL_PROJECT_ID" ]] || { usage; die "missing required argument --global-project-id"; }
[[ -n "$OUTPUT_DIR" ]] || { usage; die "missing required argument --output-dir"; }

require_tool yq
require_tool jq
require_tool kubectl
require_tool python3

# GCP project ID grammar: 6-30 chars, lowercase letters/digits/hyphens,
# starting with a letter and not ending with a hyphen.
[[ "$GLOBAL_PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] \
  || die "--global-project-id is not a valid GCP project ID: $GLOBAL_PROJECT_ID"
for n in "$NAMESPACE" "$INSTANCE_NAMESPACE" "$INSTANCE_NAME"; do
  valid_dns_label "$n" || die "not a valid DNS-1123 label: $n"
done
# The operator abbreviates/hashes derived names above 29 characters.
[[ ${#INSTANCE_NAME} -le 29 ]] || die "--instance-name must be at most 29 characters"
[[ "$NAMESPACE" != "$INSTANCE_NAMESPACE" ]] || die "operator namespace and instance namespace must differ"

readonly SERVICE_ACCOUNT="openshift-gitops-operator-controller-manager"
readonly PULL_SECRET_NAME="redhat-registry-pull-secret"
readonly REGISTRY_STORE_NAME="gitops-registry-bootstrap-gcpsm"
readonly MANAGER_DEPLOYMENT="openshift-gitops-operator-controller-manager"

# Identities owned by the parent or by the day-two configuration; the child
# must never produce or shadow them. The operator creates "<instance>-cluster"
# (admin Secret), which would collide with the ESO-owned argocd-cluster.
RESERVED_NAMES=(argocd argocd-cluster argocd-local-gcpsm argocd-secrets argocd-global-secret-store
  argocd-oauth-secret-accessor argocd-git-credentials root-app)
for r in "${RESERVED_NAMES[@]}"; do
  [[ "$INSTANCE_NAME" != "$r" ]] || die "--instance-name '$INSTANCE_NAME' collides with a parent/day-two identity (the operator's ${INSTANCE_NAME}-cluster Secret would collide with the ESO argocd-cluster Secret)"
  [[ "$REGISTRY_STORE_NAME" != "$r" && "$PULL_SECRET_NAME" != "$r" ]] || die "child registry identity collides with a parent/day-two identity: $r"
done
# The bundle declares the operator Namespace and an ingress-deny NetworkPolicy
# selecting every pod in it. Sharing a built-in namespace would claim that
# namespace and cut ingress to unrelated workloads, so only a dedicated
# namespace is accepted for either role.
BUILTIN_NAMESPACES=(default kube-system kube-public kube-node-lease)
for n in "$NAMESPACE" "$INSTANCE_NAMESPACE"; do
  for r in "${BUILTIN_NAMESPACES[@]}"; do
    [[ "$n" != "$r" ]] \
      || die "namespace '$n' is a shared built-in namespace; use a dedicated operator/instance namespace"
  done
done
[[ "$NAMESPACE" != "argocd" ]] || die "operator namespace must not be argocd (parent-owned)"
if [[ "$TYPE" == "global" ]]; then
  # The standalone upstream Promoter v0.49 owns promoter-system, its CRs, its
  # credentials and its aggregated API. The operator bundle must never place an
  # object there or become a second writer.
  [[ "$NAMESPACE" != "$GLOBAL_PROMOTER_NAMESPACE" && "$INSTANCE_NAMESPACE" != "$GLOBAL_PROMOTER_NAMESPACE" ]] \
    || die "global bundle must not use the standalone Promoter namespace $GLOBAL_PROMOTER_NAMESPACE"
fi

# Scoped RBAC (GCP-1286). Both cluster roles are declared by the bundle
# templates from --instance-name, so a caller-supplied name can only confirm
# that, never diverge from it. The manager keeps bind on exactly these names.
SCOPED_CONTROLLER_ROLE="$INSTANCE_NAME-application-controller-interim-parity"
SCOPED_SERVER_ROLE="$INSTANCE_NAME-argocd-server"
# The operator derives this subject (rolebinding.go, a213c171036a). It is
# validated, never substituted: an inert override would only hide drift.
CONTROLLER_SUBJECT="$INSTANCE_NAME-argocd-application-controller"

# GCP-1433 reviewed-policy mode. The cache-read rules are the pinned operator's
# policyRuleForApplicationControllerView() (a213c171036a), which the operator
# stops creating under defaultClusterScopedRoleDisabled. They are the only
# wildcard rules this bundle may emit for the controller, and they are not an
# input: a caller cannot introduce one.
CACHE_READ_RULES_JSON='[{"apiGroups":["*"],"resources":["*"],"verbs":["get","list","watch"]},{"nonResourceURLs":["*"],"verbs":["get","list"]}]'

CONTROLLER_POLICY="false"
LOCAL_ROLE_NAME=""
CLUSTER_ROLE_NAME=""
PREREQ_BINDINGS_JSON='[]'
PREREQ_IDS=""
POLICY_JSON=""
POLICY_DIGEST=""
POLICY_SOURCE=""

# Private work area. A reviewed policy artifact is copied here once and both
# parsed and hashed from that snapshot, so a concurrent edit cannot make the
# emitted rules disagree with the recorded digest.
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gcp-1280-assemble.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

# validate_controller_policy <file>: fail closed on anything the review did not
# cover. Every message starts with "controller policy:" so the offline suite can
# assert the exact failure class.
validate_controller_policy() {
  local file="$1" json keys name cluster_name subject ns
  [[ -f "$file" ]] || die "controller policy not found: $file"
  json="$(yq eval -o=json '.' "$file" 2>/dev/null)" \
    || die "controller policy: not valid YAML: $file"

  jq -e 'type == "object"' <<<"$json" >/dev/null \
    || die "controller policy: top level must be a mapping"
  keys="$(jq -r 'keys_unsorted | sort | join(",")' <<<"$json")"
  jq -e '
    ((["target","name","localRules","clusterRules","provenance"] - keys) | length == 0)
    and ((keys_unsorted
          - ["target","name","clusterName","subject","localRules","clusterRules",
             "namespacePrerequisites","provenance"]) | length == 0)' <<<"$json" >/dev/null \
    || die "controller policy: top-level keys are not the reviewed set: $keys"

  [[ "$(jq -r '.target' <<<"$json")" == "$TYPE" ]] \
    || die "controller policy: target is $(jq -r '.target' <<<"$json"), not --type $TYPE"

  name="$(jq -r '.name' <<<"$json")"
  cluster_name="$(jq -r --arg d "$INSTANCE_NAME-hcp-controller-cluster" '.clusterName // $d' <<<"$json")"
  subject="$(jq -r --arg d "$CONTROLLER_SUBJECT" '.subject // $d' <<<"$json")"

  valid_dns_subdomain "$name" || die "controller policy: name is not a DNS-1123 subdomain: $name"
  valid_dns_subdomain "$cluster_name" || die "controller policy: clusterName is not a DNS-1123 subdomain: $cluster_name"
  valid_dns_subdomain "$subject" || die "controller policy: subject is not a DNS-1123 subdomain: $subject"
  [[ "$name" == "$INSTANCE_NAME-"* ]] \
    || die "controller policy: name must be derived from --instance-name ($INSTANCE_NAME-...): $name"
  [[ "$cluster_name" == "$INSTANCE_NAME-"* ]] \
    || die "controller policy: clusterName must be derived from --instance-name ($INSTANCE_NAME-...): $cluster_name"
  [[ "$cluster_name" != "$name" ]] \
    || die "controller policy: clusterName and name must differ"
  [[ -z "$CONTROLLER_CLUSTER_ROLE" || "$CONTROLLER_CLUSTER_ROLE" == "$name" ]] \
    || die "controller policy: --controller-cluster-role must be $name (the reviewed artifact declares it)"
  jq -e --arg s "$CONTROLLER_SUBJECT" '.subject == null or .subject == $s' <<<"$json" >/dev/null \
    || die "controller policy: subject must be $CONTROLLER_SUBJECT, the name the pinned operator derives; other subjects are inert"

  local implied=(
    "$INSTANCE_NAME-$INSTANCE_NAMESPACE-argocd-application-controller"
    "$INSTANCE_NAME-$INSTANCE_NAMESPACE-argocd-application-controller-view"
    "$INSTANCE_NAME-$INSTANCE_NAMESPACE-argocd-application-controller-admin"
    "$INSTANCE_NAME-$INSTANCE_NAMESPACE-argocd-applicationset-controller"
    "$SCOPED_SERVER_ROLE" "$SCOPED_CONTROLLER_ROLE"
  )
  local n r
  for n in "$name" "$cluster_name"; do
    for r in "${implied[@]}" "${RESERVED_NAMES[@]}"; do
      [[ "$n" != "$r" ]] \
        || die "controller policy: '$n' collides with an operator-derived or parent/day-two identity"
    done
  done

  jq -e '(.localRules | type == "array" and length > 0)
         and (.clusterRules | type == "array" and length > 0)' <<<"$json" >/dev/null \
    || die "controller policy: localRules and clusterRules must both be non-empty arrays"
  jq -e '(.provenance | type == "object" and length > 0)
         and (.provenance.operatorSource | type == "string" and length > 0)
         and (.provenance.valuesPath | type == "string" and length > 0)' <<<"$json" >/dev/null \
    || die "controller policy: provenance must record operatorSource and valuesPath"

  # Every rule the caller supplies must be explicit. Wildcards belong only to
  # the bundle's own pinned cache-read constant.
  jq -e '
    def string_list: type == "array" and all(.[]; type == "string");
    def bad: ((has("nonResourceURLs"))
              or (((keys_unsorted - ["apiGroups","resources","verbs","resourceNames"]) | length) > 0)
              or ((.apiGroups | string_list) | not)
              or (((.apiGroups // []) | length) == 0)
              or ((.resources | string_list) | not)
              or (((.resources // []) | length) == 0)
              or ((.verbs | string_list) | not)
              or (((.verbs // []) | length) == 0)
              or ((has("resourceNames")) and ((.resourceNames | string_list) | not))
              or (([(.apiGroups // []), (.resources // []), (.verbs // []),
                    (.resourceNames // [])] | add // []) | map(tostring) | any(contains("*"))));
    [ .localRules[], .clusterRules[], (.namespacePrerequisites // [])[].rules[] ]
    | map(select(bad)) | length == 0' <<<"$json" >/dev/null \
    || die "controller policy: a rule carries a wildcard, an invalid or missing apiGroups/resources/verbs field, no resources, no verbs, or a nonResourceURLs entry"

  jq -e '
    def named_rbac: ((.apiGroups // []) == ["rbac.authorization.k8s.io"])
                    and ((((.resources // []) - ["roles","clusterroles"]) | length) == 0)
                    and (((.resourceNames // []) | length) > 0);
    [ .localRules[], .clusterRules[], (.namespacePrerequisites // [])[].rules[] ]
    | map(select(((.verbs // []) | any(. == "bind" or . == "escalate")) and (named_rbac | not)))
    | length == 0' <<<"$json" >/dev/null \
    || die "controller policy: bind/escalate must be on rbac roles or clusterroles with explicit resourceNames"

  jq -e '
    (.localRules | map(tojson) | length == (unique | length))
    and (.clusterRules | map(tojson) | length == (unique | length))
    and ([ (.namespacePrerequisites // [])[] | (.rules | map(tojson) | length == (unique | length)) ] | all)' \
    <<<"$json" >/dev/null \
    || die "controller policy: a duplicate rule appears in one scope"

  jq -e '
    [ .clusterRules[] | select(((.verbs // []) | any(. == "bind" or . == "escalate"))
                               and (((.resources // []) | any(. == "roles" or . == "rolebindings")))) ]
    | length == 0' <<<"$json" >/dev/null \
    || die "controller policy: clusterRules must not bind or escalate namespaced roles (keep that in the namespace prerequisites)"

  if jq -e 'has("namespacePrerequisites")' <<<"$json" >/dev/null; then
    jq -e '(.namespacePrerequisites | type == "array")
           and ([ .namespacePrerequisites[] | type == "object"
                  and (((keys_unsorted - ["namespace","lifecycle","rules"]) | length) == 0)
                  and has("namespace") and has("rules")
                  and (.rules | type == "array" and length > 0) ] | all)
           and ([ .namespacePrerequisites[]
                  | (has("lifecycle") | not) or .lifecycle == "ensure" or .lifecycle == "existing" ] | all)
           and (([ .namespacePrerequisites[].namespace ] | length)
                == ([ .namespacePrerequisites[].namespace ] | unique | length))' <<<"$json" >/dev/null \
      || die "controller policy: namespacePrerequisites must be a unique, non-empty list of {namespace, lifecycle?, rules}"
    while IFS= read -r ns; do
      valid_dns_label "$ns" || die "controller policy: prerequisite namespace is not a DNS-1123 label: $ns"
      [[ "$ns" != "$INSTANCE_NAMESPACE" ]] \
        || die "controller policy: prerequisite namespace $ns is the instance namespace (covered by the local role)"
      [[ "$ns" != "$NAMESPACE" ]] \
        || die "controller policy: prerequisite namespace $ns is the operator namespace"
      if [[ "$TYPE" == "global" && "$ns" == "$GLOBAL_PROMOTER_NAMESPACE" ]]; then
        jq -e --arg ns "$ns" '.namespacePrerequisites[] | select(.namespace == $ns)
          | .lifecycle == "existing"' <<<"$json" >/dev/null \
          || die "controller policy: promoter-system requires lifecycle: existing (namespace ownership stays with Promoter)"
      fi
    done < <(jq -r '.namespacePrerequisites[].namespace' <<<"$json")
    # An `existing` namespace is never declared by this bundle: the claim is
    # that it is always present (for example `default` or `kube-system`), so no
    # Namespace object, no ownership and no dependency edge are emitted for it.
    PREREQ_BINDINGS_JSON="$(jq -c '[.namespacePrerequisites[].namespace]' <<<"$json")"
  else
    PREREQ_ENSURE_COUNT=0
    PREREQ_BINDINGS_JSON='[]'
  fi

  POLICY_JSON="$json"
  POLICY_DIGEST="$(sha256_file "$file")"
  POLICY_SOURCE="$(jq -r '.provenance.operatorSource' <<<"$json")"
  LOCAL_ROLE_NAME="$name"
  CLUSTER_ROLE_NAME="$cluster_name"
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# RoleBinding refs the ArgoCD seed waits for: seed -> binding -> role -> namespace.
prereq_binding_refs() {
  jq -r --arg inst "$INSTANCE_NAME" '
    .namespacePrerequisites[]?
    | "rbac.authorization.k8s.io/namespaces/" + .namespace + "/RoleBinding/" + $inst + "-hcp-controller"' \
    <<<"$POLICY_JSON" | paste -sd, -
}

prereq_identity_ids() {
  jq -r --arg inst "$INSTANCE_NAME" '
    .namespacePrerequisites[]?
    | (if ((.lifecycle // "ensure") == "ensure") then "Namespace/-/" + .namespace else empty end),
      "Role/" + .namespace + "/" + $inst + "-hcp-controller",
      "RoleBinding/" + .namespace + "/" + $inst + "-hcp-controller"' \
    <<<"$POLICY_JSON"
}


if [[ "$SCOPED_RBAC" == "true" ]]; then
  if [[ -n "$CONTROLLER_POLICY_FILE" ]]; then
    CONTROLLER_POLICY="true"
    [[ -f "$CONTROLLER_POLICY_FILE" ]] || die "controller policy not found: $CONTROLLER_POLICY_FILE"
    # Parse and hash the same private snapshot (see WORK_DIR above).
    CONTROLLER_POLICY_SNAPSHOT="$WORK_DIR/controller-policy.yaml"
    cp -- "$CONTROLLER_POLICY_FILE" "$CONTROLLER_POLICY_SNAPSHOT" \
      || die "controller policy could not be read: $CONTROLLER_POLICY_FILE"
    validate_controller_policy "$CONTROLLER_POLICY_SNAPSHOT"
    CONTROLLER_CLUSTER_ROLE="$LOCAL_ROLE_NAME"
  else
    [[ -z "$CONTROLLER_CLUSTER_ROLE" || "$CONTROLLER_CLUSTER_ROLE" == "$SCOPED_CONTROLLER_ROLE" ]] \
      || die "--controller-cluster-role must be $SCOPED_CONTROLLER_ROLE in scoped mode (the name is derived from --instance-name)"
    CONTROLLER_CLUSTER_ROLE="$SCOPED_CONTROLLER_ROLE"
  fi
  [[ -z "$SERVER_CLUSTER_ROLE" || "$SERVER_CLUSTER_ROLE" == "$SCOPED_SERVER_ROLE" ]] \
    || die "--server-cluster-role must be $SCOPED_SERVER_ROLE in scoped mode (the name is derived from --instance-name)"
  SERVER_CLUSTER_ROLE="$SCOPED_SERVER_ROLE"
else
  [[ -z "$SERVER_CLUSTER_ROLE" ]] \
    || die "--server-cluster-role requires --scoped-rbac"
  [[ -z "$CONTROLLER_POLICY_FILE" ]] \
    || die "--controller-policy requires --scoped-rbac (vendor mode keeps the operator default roles)"
fi

[[ "$OUTPUT_DIR" != "/" ]] || die "refusing to use / as --output-dir"
[[ ! -e "$OUTPUT_DIR" ]] || die "output directory already exists, refusing to overwrite: $OUTPUT_DIR"
[[ -d "$(dirname -- "$OUTPUT_DIR")" ]] || die "parent of --output-dir does not exist"
if [[ -n "$SHARED_CRDS_OUTPUT" ]]; then
  [[ ! -e "$SHARED_CRDS_OUTPUT" ]] || die "shared CRD output already exists, refusing to overwrite: $SHARED_CRDS_OUTPUT"
  [[ -d "$(dirname -- "$SHARED_CRDS_OUTPUT")" ]] || die "parent of --shared-crds-output does not exist"
  python3 -I -c 'import os, sys; sys.exit(0 if os.path.realpath(sys.argv[1]) != os.path.realpath(sys.argv[2]) else 1)' \
    "$OUTPUT_DIR" "$SHARED_CRDS_OUTPUT" \
    || die "--output-dir and --shared-crds-output resolve to the same path: $OUTPUT_DIR"
fi
[[ -f "$PINS_FILE" ]] || die "pins file not found: $PINS_FILE"
[[ -f "$ALLOWLIST_FILE" ]] || die "image allowlist not found: $ALLOWLIST_FILE"
[[ -d "$TEMPLATE_DIR" ]] || die "template directory not found: $TEMPLATE_DIR"

declare -a SCOPED_ARGS=()
if [[ "$SCOPED_RBAC" == "true" ]]; then
  SCOPED_ARGS=(--scoped-rbac)
fi

"$SCRIPT_DIR/render.sh" \
  --pins "$PINS_FILE" \
  --output-dir "$WORK_DIR/rendered" \
  --namespace "$NAMESPACE" \
  --instance-namespace "$INSTANCE_NAMESPACE" \
  --controller-cluster-role "$CONTROLLER_CLUSTER_ROLE" \
  --server-cluster-role "$SERVER_CLUSTER_ROLE" \
  ${SCOPED_ARGS[@]+"${SCOPED_ARGS[@]}"} \
  --service-account "$SERVICE_ACCOUNT" \
  --image-pull-secret-name "$PULL_SECRET_NAME" \
  --image-allowlist "$ALLOWLIST_FILE" >/dev/null

# CRD ownership split. Exact sets, both directions: a chart that adds or drops
# a CRD fails here rather than silently changing ownership.
#
# global is different on purpose. The standalone upstream Promoter v0.49 owns a
# newer controllerconfigurations.promoter.argoproj.io schema on integration
# global. A 1.22 bundle must never stamp the older schema over it, so the
# default global set omits that CRD entirely. The global/fresh-install opt-in
# (`create-if-absent`) declares it with mutation:ignore instead of the MC/region
# mutation-managed form, and nothing is allowed to depend on it.
CHILD_CRDS=(argocds.argoproj.io controllerconfigurations.promoter.argoproj.io
  namespacemanagements.argoproj.io notificationsconfigurations.argoproj.io rolloutmanagers.argoproj.io)
if [[ "$TYPE" == "global" ]]; then
  CHILD_CRDS=(argocds.argoproj.io namespacemanagements.argoproj.io
    notificationsconfigurations.argoproj.io rolloutmanagers.argoproj.io)
  if [[ "$PROMOTER_CC_MODE" == "create-if-absent" ]]; then
    CHILD_CRDS+=(controllerconfigurations.promoter.argoproj.io)
  fi
fi
SHARED_CRDS=(applications.argoproj.io applicationsets.argoproj.io appprojects.argoproj.io)
# The chart is always the full reviewed set. Global then deliberately selects a
# subset (it omits the shared newer promoter schema by default), so this check
# stays independent of the per-type selection.
ALL_RENDERED_CRDS=(argocds.argoproj.io controllerconfigurations.promoter.argoproj.io
  namespacemanagements.argoproj.io notificationsconfigurations.argoproj.io rolloutmanagers.argoproj.io)

rendered_crds="$(yq eval '.metadata.name' "$WORK_DIR/rendered/crds.yaml" | grep -v '^---$' | LC_ALL=C sort | tr '\n' ' ')"
expected_crds="$(printf '%s\n' "${ALL_RENDERED_CRDS[@]}" "${SHARED_CRDS[@]}" | LC_ALL=C sort | tr '\n' ' ')"
[[ "$rendered_crds" == "$expected_crds" ]] || die "rendered CRD set is not exactly the expected reviewed chart set: $rendered_crds"

select_crds() {
  local expr="" n
  for n in "$@"; do expr+="${expr:+ or }.metadata.name == \"$n\""; done
  yq eval "select($expr)" "$WORK_DIR/rendered/crds.yaml"
}
select_crds "${CHILD_CRDS[@]}" > "$WORK_DIR/crds.yaml"
select_crds "${SHARED_CRDS[@]}" > "$WORK_DIR/shared-crds.yaml"
selected_crds="$(yq eval '.metadata.name' "$WORK_DIR/crds.yaml" | grep -v '^---$' | LC_ALL=C sort | tr '\n' ' ')"
expected_child_crds="$(printf '%s\n' "${CHILD_CRDS[@]}" | LC_ALL=C sort | tr '\n' ' ')"
[[ "$selected_crds" == "$expected_child_crds" ]] || die "selected child CRD set is not exactly the reviewed per-type set: $selected_crds"
cp "$WORK_DIR/rendered/operator.yaml" "$WORK_DIR/operator.yaml"

crd_ref() { printf 'apiextensions.k8s.io/CustomResourceDefinition/%s' "$1"; }
# A mutation:ignore object may never be a depends-on target. On global the
# ControllerConfiguration CRD is either absent or mutation-ignore (fresh
# install), so the manager never waits on it. MC/region keep the existing
# mutation-managed dependency exactly as before.
DEPENDENCY_CRDS=("${CHILD_CRDS[@]}")
if [[ "$TYPE" == "global" ]]; then
  DEPENDENCY_CRDS=()
  for n in "${CHILD_CRDS[@]}"; do
    [[ "$n" == "controllerconfigurations.promoter.argoproj.io" ]] || DEPENDENCY_CRDS+=("$n")
  done
fi
CRD_REFS=""
for n in "${DEPENDENCY_CRDS[@]}"; do CRD_REFS+="${CRD_REFS:+,}$(crd_ref "$n")"; done
ES_REF="external-secrets.io/namespaces/$NAMESPACE/ExternalSecret/$PULL_SECRET_NAME"
MANAGER_DEPENDS_ON="$CRD_REFS,$ES_REF"
if [[ "$TYPE" == "global" ]]; then
  # The global bundle default declares no ControllerConfiguration CRD, and the
  # fresh-install opt-in declares it mutation:ignore. A mutation:ignore target
  # may never be a depends-on target: Config Sync skips its dependents on every
  # later sync. The operator retries the ArgoCD reconcile until that externally
  # owned API exists, so the seed waits only on the ArgoCD CRD and the manager.
  INSTANCE_DEPENDS_ON="$(crd_ref argocds.argoproj.io),apps/namespaces/$NAMESPACE/Deployment/$MANAGER_DEPLOYMENT"
else
  INSTANCE_DEPENDS_ON="$(crd_ref argocds.argoproj.io),$(crd_ref controllerconfigurations.promoter.argoproj.io),apps/namespaces/$NAMESPACE/Deployment/$MANAGER_DEPLOYMENT"
fi
if [[ "$CONTROLLER_POLICY" == "true" ]]; then
  # The seed must not be reconciled before the controller policy it will bind
  # exists. All three targets are ordinary managed objects, so the dependency
  # graph stays valid for Config Sync.
  INSTANCE_DEPENDS_ON="$INSTANCE_DEPENDS_ON,rbac.authorization.k8s.io/ClusterRole/$LOCAL_ROLE_NAME,rbac.authorization.k8s.io/ClusterRole/$CLUSTER_ROLE_NAME,rbac.authorization.k8s.io/ClusterRoleBinding/$CLUSTER_ROLE_NAME"
  # Namespaces -> finite Roles/RoleBindings -> seed. The seed waits for every
  # prerequisite binding, which in turn waits for its Role, which waits for the
  # Namespace it lives in.
  prereq_refs="$(prereq_binding_refs)"
  [[ -z "$prereq_refs" ]] || INSTANCE_DEPENDS_ON="$INSTANCE_DEPENDS_ON,$prereq_refs"
fi

render_template() {
  sed \
    -e "s|__OPERATOR_NAMESPACE__|$NAMESPACE|g" \
    -e "s|__INSTANCE_NAME__|$INSTANCE_NAME|g" \
    -e "s|__INSTANCE_NAMESPACE__|$INSTANCE_NAMESPACE|g" \
    -e "s|__GLOBAL_PROJECT_ID__|$GLOBAL_PROJECT_ID|g" \
    -e "s|__TARGET_TYPE__|$TYPE|g" \
    -e "s|__REGISTRY_STORE_NAME__|$REGISTRY_STORE_NAME|g" \
    -e "s|__PULL_SECRET_NAME__|$PULL_SECRET_NAME|g" \
    -e "s|__SERVICE_ACCOUNT__|$SERVICE_ACCOUNT|g" \
    -e "s|__MANAGER_DEPENDS_ON__|$MANAGER_DEPENDS_ON|g" \
    -e "s|__INSTANCE_DEPENDS_ON__|$INSTANCE_DEPENDS_ON|g" \
    "$TEMPLATE_DIR/$1.tmpl"
}

policy_header() {
  cat <<EOF
# GENERATED by assemble.sh from --controller-policy (GCP-1433).
# Artifact SHA256: $POLICY_DIGEST
# Rules diffed against pinned source: $POLICY_SOURCE
# Do not edit: re-derive from the reviewed artifact and re-review it.
EOF
}

emit_controller_policy_objects() {
  local local_rules cluster_rules
  local_rules="$(jq -c '.localRules' <<<"$POLICY_JSON")"
  cluster_rules="$(jq -c --argjson cache "$CACHE_READ_RULES_JSON" '$cache + .clusterRules' <<<"$POLICY_JSON")"

  # The operator binds this ClusterRole with a RoleBinding in each managed
  # namespace (CONTROLLER_CLUSTER_ROLE). It must stay namespaced: localRules
  # granted cluster-wide would widen authority that GCP-1285 reviewed as
  # namespace-scoped.
  {
    policy_header
    jq -n --arg n "$LOCAL_ROLE_NAME" --arg t "$TYPE" --arg d "$POLICY_DIGEST" --arg s "$POLICY_SOURCE" \
      --argjson rules "$local_rules" '
      {apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole",
       metadata: {name: $n,
                  labels: {"app.kubernetes.io/part-of": "gke-bootstrap",
                           "gke-bootstrap/target-type": $t},
                  annotations: {"gke-bootstrap/controller-policy-sha256": $d,
                                "gke-bootstrap/controller-policy-source": $s}},
       rules: $rules}' | yq eval -P '.' -
  } > "$WORK_DIR/controller-policy.yaml"

  # Cache reads plus the finite cluster writes. The cache-read rules are the
  # pinned operator's view policy, which scoped mode stops the operator from
  # creating; the cluster writes come from the artifact.
  {
    policy_header
    jq -n --arg n "$CLUSTER_ROLE_NAME" --arg t "$TYPE" --arg d "$POLICY_DIGEST" --arg s "$POLICY_SOURCE" \
      --argjson rules "$cluster_rules" '
      {apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole",
       metadata: {name: $n,
                  labels: {"app.kubernetes.io/part-of": "gke-bootstrap",
                           "gke-bootstrap/target-type": $t},
                  annotations: {"gke-bootstrap/controller-policy-sha256": $d,
                                "gke-bootstrap/controller-policy-source": $s}},
       rules: $rules}' | yq eval -P '.' -
    echo "---"
    jq -n --arg n "$CLUSTER_ROLE_NAME" --arg t "$TYPE" --arg sa "$CONTROLLER_SUBJECT" --arg ns "$INSTANCE_NAMESPACE" '
      {apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding",
       metadata: {name: $n,
                  labels: {"app.kubernetes.io/part-of": "gke-bootstrap",
                           "gke-bootstrap/target-type": $t}},
       roleRef: {apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $n},
       subjects: [{kind: "ServiceAccount", name: $sa, namespace: $ns}]}' | yq eval -P '.' -
  } > "$WORK_DIR/controller-cluster-policy.yaml"
}

# Bootstrap-owned finite namespace grants emitted into the child bundle when
# namespacePrerequisites is non-empty. Each `ensure` entry declares the
# Namespace (deletion: detach) ahead of its Role/RoleBinding; `existing`
# entries emit only the Role/RoleBinding. The ArgoCD seed waits on every
# prerequisite RoleBinding so grants exist before the first workload sync.
emit_namespace_prerequisites() {
  local entries first=1 obj
  entries="$(jq -c '.namespacePrerequisites // []' <<<"$POLICY_JSON")"
  [[ "$(jq 'length' <<<"$entries")" -gt 0 ]] || return 0
  {
    policy_header
    while IFS= read -r obj; do
      [[ "$first" -eq 1 ]] || echo "---"
      printf '%s\n' "$obj" | yq eval -P '.' -
      first=0
    done < <(
      jq -cn --arg t "$TYPE" --arg inst "$INSTANCE_NAME" --arg sa "$CONTROLLER_SUBJECT" \
        --arg ns "$INSTANCE_NAMESPACE" --arg d "$POLICY_DIGEST" --argjson entries "$entries" '
        $entries[] as $e
        | (if (($e.lifecycle // "ensure") == "ensure") then
             ({apiVersion: "v1", kind: "Namespace",
               metadata: {name: $e.namespace,
                          labels: {"gke-bootstrap/namespace-prerequisite": "true",
                                   "gke-bootstrap/target-type": $t},
                          annotations: {"client.lifecycle.config.k8s.io/deletion": "detach"}}})
           else empty end),
          ({apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role",
            metadata: {name: ($inst + "-hcp-controller"), namespace: $e.namespace,
                       labels: {"app.kubernetes.io/part-of": "gke-bootstrap",
                                "gke-bootstrap/target-type": $t},
                       annotations: ({"gke-bootstrap/controller-policy-sha256": $d}
                         + (if (($e.lifecycle // "ensure") == "ensure")
                            then {"config.kubernetes.io/depends-on": ("/Namespace/" + $e.namespace)}
                            else {} end))},
            rules: $e.rules}),
          ({apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding",
            metadata: {name: ($inst + "-hcp-controller"), namespace: $e.namespace,
                       labels: {"app.kubernetes.io/part-of": "gke-bootstrap",
                                "gke-bootstrap/target-type": $t},
                       annotations: {"gke-bootstrap/controller-policy-sha256": $d,
                         "config.kubernetes.io/depends-on":
                           ((if (($e.lifecycle // "ensure") == "ensure")
                             then "/Namespace/" + $e.namespace + ","
                             else "" end)
                            + "rbac.authorization.k8s.io/namespaces/" + $e.namespace
                            + "/Role/" + $inst + "-hcp-controller")}},
            roleRef: {apiGroup: "rbac.authorization.k8s.io", kind: "Role",
                      name: ($inst + "-hcp-controller")},
            subjects: [{kind: "ServiceAccount", name: $sa, namespace: $ns}]})'
    )
  } > "$WORK_DIR/namespace-prerequisites.yaml"
}

for t in registry networkpolicy gitops-instance; do
  render_template "$t.yaml" > "$WORK_DIR/$t.yaml"
done
declare -a PLACEHOLDER_FILES=("$WORK_DIR"/registry.yaml "$WORK_DIR"/networkpolicy.yaml
  "$WORK_DIR"/gitops-instance.yaml)
CONTROLLER_RBAC_RESOURCES='  - controller-rbac.yaml'
if [[ "$CONTROLLER_POLICY" == "true" ]]; then
  emit_controller_policy_objects
  emit_namespace_prerequisites
  PLACEHOLDER_FILES+=("$WORK_DIR"/controller-policy.yaml "$WORK_DIR"/controller-cluster-policy.yaml)
  # The policy variant carries the reviewed local role and the cluster
  # read/write pair instead of the interim-parity wildcard. Include
  # namespace-prerequisites.yaml only when prerequisites were emitted.
  CONTROLLER_RBAC_RESOURCES=$'  - controller-policy.yaml\n  - controller-cluster-policy.yaml'
  if [[ -f "$WORK_DIR/namespace-prerequisites.yaml" ]]; then
    PLACEHOLDER_FILES+=("$WORK_DIR"/namespace-prerequisites.yaml)
    CONTROLLER_RBAC_RESOURCES+=$'\n  - namespace-prerequisites.yaml'
  fi
else
  render_template controller-rbac.yaml > "$WORK_DIR/controller-rbac.yaml"
  PLACEHOLDER_FILES+=("$WORK_DIR"/controller-rbac.yaml)
fi
if [[ "$SCOPED_RBAC" == "true" ]]; then
  render_template scoped-rbac.yaml > "$WORK_DIR/scoped-rbac.yaml"
  PLACEHOLDER_FILES+=("$WORK_DIR"/scoped-rbac.yaml)
  if [[ "$TYPE" == "global" ]]; then
    CONTROLLER_RBAC_RESOURCES+=$'\n  - scoped-rbac.yaml'
  fi
fi

# Global-only kustomizations. The global template always states that
# operator-managed Promoter and the Source Hydrator are off. The two optional
# blocks are the scoped ArgoCD switch and the fresh-install
# ControllerConfiguration CRD declaration; MC/region templates are untouched.
emit_global_promoter_crd_patch() {
  [[ "$PROMOTER_CC_MODE" == "create-if-absent" ]] || return 0
  cat <<'EOF'
  # Fresh-install dependency API only. The pinned 1.22 operator's ArgoCD
  # reconcile reads a ControllerConfiguration before it checks whether Promoter
  # is enabled, so a cluster with no existing owner needs the API to exist.
  # mutation: ignore means Config Sync skips the apply when the object already
  # exists, so an existing newer v0.49 schema is never overwritten or
  # downgraded. deletion: detach means dropping this declaration never deletes
  # the schema. Nothing may depend on this target (a mutation:ignore target
  # would skip its dependents on every later sync).
  - target:
      group: apiextensions.k8s.io
      version: v1
      kind: CustomResourceDefinition
      name: controllerconfigurations.promoter.argoproj.io
    patch: |-
      apiVersion: apiextensions.k8s.io/v1
      kind: CustomResourceDefinition
      metadata:
        name: controllerconfigurations.promoter.argoproj.io
        annotations:
          client.lifecycle.config.k8s.io/mutation: ignore
          client.lifecycle.config.k8s.io/deletion: detach
EOF
}

emit_global_scoped_patch() {
  [[ "$SCOPED_RBAC" == "true" ]] || return 0
  cat <<'EOF'
  # Scoped identity switch. With the instance namespace in
  # ARGOCD_CLUSTER_CONFIG_NAMESPACES, true makes the operator skip its default
  # controller and server ClusterRoles/ClusterRoleBindings and use the roles
  # this bundle owns instead.
  - target:
      group: argoproj.io
      version: v1beta1
      kind: ArgoCD
      name: __INSTANCE_NAME__
      namespace: __INSTANCE_NAMESPACE__
    patch: |-
      apiVersion: argoproj.io/v1beta1
      kind: ArgoCD
      metadata:
        name: __INSTANCE_NAME__
        namespace: __INSTANCE_NAMESPACE__
      spec:
        defaultClusterScopedRoleDisabled: true
EOF
}

render_global_kustomization() {
  local scalars="$WORK_DIR/.kustomization.global.scalars"
  render_template kustomization.global.yaml > "$scalars"
  emit_global_promoter_crd_patch > "$WORK_DIR/.global-promoter-crd-patch"
  emit_global_scoped_patch | sed \
    -e "s|__INSTANCE_NAME__|$INSTANCE_NAME|g" \
    -e "s|__INSTANCE_NAMESPACE__|$INSTANCE_NAMESPACE|g" \
    > "$WORK_DIR/.global-scoped-patch"
  while IFS= read -r line; do
    case "$line" in
      "__CONTROLLER_RBAC_RESOURCES__")
        printf '%s\n' "$CONTROLLER_RBAC_RESOURCES" ;;
      "__PROMOTER_CRD_PATCH__")
        cat "$WORK_DIR/.global-promoter-crd-patch" ;;
      "__SCOPED_PATCH__")
        cat "$WORK_DIR/.global-scoped-patch" ;;
      *)
        printf '%s\n' "$line" ;;
    esac
  done < "$scalars" > "$WORK_DIR/kustomization.yaml"
  rm -f "$scalars" "$WORK_DIR/.global-promoter-crd-patch" "$WORK_DIR/.global-scoped-patch"
}

if [[ "$TYPE" == "global" ]]; then
  render_global_kustomization
elif [[ "$SCOPED_RBAC" == "true" ]]; then
  # Scoped mode swaps in a kustomization that adds the bundle-owned roles and
  # the ArgoCD switch. Vendor mode keeps the original template untouched.
  render_template kustomization.scoped.yaml | while IFS= read -r line; do
    if [[ "$line" == "__CONTROLLER_RBAC_RESOURCES__" ]]; then
      printf '%s\n' "$CONTROLLER_RBAC_RESOURCES"
    else
      printf '%s\n' "$line"
    fi
  done > "$WORK_DIR/kustomization.yaml"
  PLACEHOLDER_FILES+=("$WORK_DIR"/scoped-rbac.yaml)
else
  render_template kustomization.yaml > "$WORK_DIR/kustomization.yaml"
fi
PLACEHOLDER_FILES+=("$WORK_DIR"/kustomization.yaml)
rm -rf "$WORK_DIR/rendered"
! grep -q '__[A-Z_]*__' "${PLACEHOLDER_FILES[@]}" \
  || die "unreplaced template placeholder remains"

kubectl kustomize "$WORK_DIR" > "$WORK_DIR/.preview.yaml"
PREVIEW_JSON="$(yq eval -o=json -I=0 '.' "$WORK_DIR/.preview.yaml" | jq -s '.')"
rm -f "$WORK_DIR/.preview.yaml"

# ---- Semantic validation of the final, kustomized bundle ----

# Exact identity set (kind/namespace/name).
actual_ids="$(jq -r '.[] | [.kind, (.metadata.namespace // "-"), .metadata.name] | join("/")' <<<"$PREVIEW_JSON" | LC_ALL=C sort)"
expected_ids="$(
  {
    printf 'Namespace/-/%s\n' "$NAMESPACE"
    printf 'ServiceAccount/%s/%s\n' "$NAMESPACE" "$SERVICE_ACCOUNT"
    printf 'Deployment/%s/%s\n' "$NAMESPACE" "$MANAGER_DEPLOYMENT"
    printf 'Role/%s/openshift-gitops-operator-leader-election\n' "$NAMESPACE"
    printf 'RoleBinding/%s/openshift-gitops-operator-leader-election\n' "$NAMESPACE"
    printf 'ClusterRole/-/openshift-gitops-operator-controller-manager\n'
    printf 'ClusterRoleBinding/-/openshift-gitops-operator-controller-manager\n'
    for n in "${CHILD_CRDS[@]}"; do printf 'CustomResourceDefinition/-/%s\n' "$n"; done
    printf 'SecretStore/%s/%s\n' "$NAMESPACE" "$REGISTRY_STORE_NAME"
    printf 'ExternalSecret/%s/%s\n' "$NAMESPACE" "$PULL_SECRET_NAME"
    printf 'NetworkPolicy/%s/operator-default-deny-ingress\n' "$NAMESPACE"
    printf 'ArgoCD/%s/%s\n' "$INSTANCE_NAMESPACE" "$INSTANCE_NAME"
    if [[ "$CONTROLLER_POLICY" == "true" ]]; then
      printf 'ClusterRole/-/%s\n' "$LOCAL_ROLE_NAME"
      printf 'ClusterRole/-/%s\n' "$CLUSTER_ROLE_NAME"
      printf 'ClusterRoleBinding/-/%s\n' "$CLUSTER_ROLE_NAME"
      prereq_identity_ids
    else
      printf 'ClusterRole/-/%s-application-controller-interim-parity\n' "$INSTANCE_NAME"
      printf 'ClusterRoleBinding/-/%s-application-controller-interim-parity\n' "$INSTANCE_NAME"
    fi
    if [[ "$SCOPED_RBAC" == "true" ]]; then
      printf 'ClusterRole/-/%s-argocd-server\n' "$INSTANCE_NAME"
      printf 'ClusterRoleBinding/-/%s-argocd-server\n' "$INSTANCE_NAME"
      printf 'Role/%s/openshift-gitops-operator-namespaced-bind\n' "$INSTANCE_NAMESPACE"
      printf 'RoleBinding/%s/openshift-gitops-operator-namespaced-bind\n' "$INSTANCE_NAMESPACE"
      printf 'Role/%s/openshift-gitops-operator-applicationset-grant\n' "$INSTANCE_NAMESPACE"
      printf 'RoleBinding/%s/openshift-gitops-operator-applicationset-grant\n' "$INSTANCE_NAMESPACE"
      printf 'ClusterRole/-/%s-%s-argocd-applicationset-controller\n' "$INSTANCE_NAME" "$INSTANCE_NAMESPACE"
      printf 'ClusterRoleBinding/-/%s-%s-argocd-applicationset-controller\n' "$INSTANCE_NAME" "$INSTANCE_NAMESPACE"
    fi
  } | LC_ALL=C sort
)"
[[ "$actual_ids" == "$expected_ids" ]] || die "bundle identity set differs from the reviewed child inventory"

# The single NetworkPolicy is exactly the ingress-only default deny: no Egress
# isolation, no allow rules, no extra fields.
jq -e --arg ns "$NAMESPACE" '
  [.[] | select(.kind == "NetworkPolicy")]
  | length == 1 and (.[0].metadata.name == "operator-default-deny-ingress") and (.[0].metadata.namespace == $ns)
    and (.[0].spec == {podSelector: {}, policyTypes: ["Ingress"], ingress: []})' <<<"$PREVIEW_JSON" >/dev/null \
  || die "the NetworkPolicy is not exactly the ingress-only default deny"

# No credential-bearing or parent-owned object. The child declares no Secret
# of any kind (the pull secret is created by ESO at runtime).
jq -e 'all(.[]; .kind != "Secret")' <<<"$PREVIEW_JSON" >/dev/null || die "bundle declares a Secret"
jq -e 'all(.[]; (has("data") or has("stringData")) | not)' <<<"$PREVIEW_JSON" >/dev/null || die "bundle declares object data/stringData"

# Recheck on the final composed bundle: every env whose name contains the
# uppercase string IMAGE on every container, and every container image, must be
# an allowlisted reference (render.sh applies the same rule to its own output).
declare -a ALLOWED=()
while IFS= read -r line; do
  [[ -z "$line" || "$line" == \#* ]] && continue
  ALLOWED+=("$line")
done < "$ALLOWLIST_FILE"
allowed_json="$(printf '%s\n' "${ALLOWED[@]}" | jq -R . | jq -s .)"
jq -e --argjson allowed "$allowed_json" '
  ([ .[] | select(.kind == "Deployment") | .spec.template.spec
     | ((.containers // []) + (.initContainers // []))[] ] as $ctrs
   | all($ctrs[]; ((.envFrom // []) | type == "array" and length == 0))
     and ([ $ctrs[] | .image, ((.env // [])[] | select(.name | test("IMAGE")) | .value) ]
          | length > 0 and all(. as $v | $allowed | index($v) != null)))' <<<"$PREVIEW_JSON" >/dev/null \
  || die "a container image, *IMAGE* env value, or envFrom source is not verifiable against the reviewed allowlist"

# Lifecycle annotations: the reviewed seed, the mutation-managed
# ControllerConfiguration CRD (MC/region) or its fresh-install
# mutation-ignored global form, and (policy mode only) the prerequisite
# namespaces, which are deletion:detach so dropping the declaration never
# deletes a namespace and its contents. Nothing else is protected: retiring the
# child stays destructive and needs a separately reviewed sequence.
lifecycle="$(jq -r '.[] | select(.metadata.annotations["client.lifecycle.config.k8s.io/mutation"] != null or .metadata.annotations["client.lifecycle.config.k8s.io/deletion"] != null)
  | .kind + "/" + .metadata.name + "=" + ((.metadata.annotations["client.lifecycle.config.k8s.io/mutation"] // "-") + "," + (.metadata.annotations["client.lifecycle.config.k8s.io/deletion"] // "-"))' <<<"$PREVIEW_JSON" | LC_ALL=C sort | tr '\n' ' ')"
expected_lifecycle="$(
  {
    printf 'ArgoCD/%s=ignore,detach\n' "$INSTANCE_NAME"
    if [[ "$TYPE" == "global" ]]; then
      # No promoter schema is declared by default; the fresh-install opt-in is
      # mutation:ignore so it can never overwrite an existing newer owner.
      if [[ "$PROMOTER_CC_MODE" == "create-if-absent" ]]; then
        printf 'CustomResourceDefinition/controllerconfigurations.promoter.argoproj.io=ignore,detach\n'
      fi
    else
      printf 'CustomResourceDefinition/controllerconfigurations.promoter.argoproj.io=-,detach\n'
    fi
    if [[ "$CONTROLLER_POLICY" == "true" ]]; then
      jq -r '.namespacePrerequisites[]?
             | select((.lifecycle // "ensure") == "ensure")
             | "Namespace/" + .namespace + "=-,detach"' <<<"$POLICY_JSON"
    fi
  } | LC_ALL=C sort | tr '\n' ' '
)"
[[ "$lifecycle" == "$expected_lifecycle" ]] \
  || die "lifecycle annotations are not exactly the reviewed sets: $lifecycle"

# The depends-on graph: at least one edge, every token well-formed and
# resolving inside this bundle, no target with mutation:ignore (its dependents
# would be skipped on every sync after the first), and no directed cycle.
printf '%s' "$PREVIEW_JSON" > "$WORK_DIR/.graph.json"
python3 -I "$SCRIPT_DIR/check-depends-on.py" "$WORK_DIR/.graph.json" || die "invalid depends-on graph"
rm -f "$WORK_DIR/.graph.json"

# The generic graph check above only proves that the remaining edges are valid.
# A template override that drops the seed's edge to its prerequisites would
# still leave a non-empty acyclic graph, so pin the seed to the exact reviewed
# set as well.
jq -e --arg expected "$INSTANCE_DEPENDS_ON" '
  [ .[] | select(.kind == "ArgoCD") ]
  | length == 1
    and .[0].metadata.annotations["config.kubernetes.io/depends-on"] == $expected' \
  <<<"$PREVIEW_JSON" >/dev/null \
  || die "the ArgoCD seed must depend on exactly the reviewed set: $INSTANCE_DEPENDS_ON"

# Every seed setting is exactly the reviewed one (also checked against the
# CRD schema by the test suite).
SCOPED_CR_VALUE="false"
[[ "$SCOPED_RBAC" == "true" ]] && SCOPED_CR_VALUE="true"
jq -e --arg ns "$INSTANCE_NAMESPACE" --argjson scoped "$SCOPED_CR_VALUE" '
  .[] | select(.kind == "ArgoCD")
  | .metadata.namespace == $ns and .spec.disableAdmin == true and .spec.usersAnonymousEnabled == false
    and .spec.resourceTrackingMethod == "annotation" and .spec.applicationSet.enabled == true
    and .spec.notifications.enabled == true and .spec.sso.provider == "dex"
    and ((.spec.defaultClusterScopedRoleDisabled // false) == $scoped)
    and ((.spec.aggregatedClusterRoles // false) == false)' <<<"$PREVIEW_JSON" >/dev/null \
  || die "ArgoCD seed settings differ from the reviewed seed (aggregatedClusterRoles must stay false: the operator rejects it together with defaultClusterScopedRoleDisabled)"

# Global adoption: the bundle is Argo CD only. It preserves the standalone
# upstream Promoter v0.49 owner (schema, CRs, namespace, credentials, APIs,
# dashboard, TLS and topology) by declaring none of it, and it must not become
# a second writer or install a second Promoter.
if [[ "$TYPE" == "global" ]]; then
  jq -e '[.[] | select((.apiVersion // "") | test("^promoter\\.argoproj\\.io/"))] | length == 0' \
    <<<"$PREVIEW_JSON" >/dev/null \
    || die "global bundle declares a promoter.argoproj.io custom resource"
  if [[ "$PROMOTER_CC_MODE" == "absent" ]]; then
    jq -e '[.[] | select(.kind == "CustomResourceDefinition" and (.metadata.name | endswith(".promoter.argoproj.io")))] | length == 0' \
      <<<"$PREVIEW_JSON" >/dev/null \
      || die "global bundle declares a promoter.argoproj.io CRD in absent mode"
  else
    jq -e '
      [ .[] | select(.kind == "CustomResourceDefinition"
                     and .metadata.name == "controllerconfigurations.promoter.argoproj.io") ] as $c
      | ($c | length) == 1
        and (($c[0].metadata.annotations // {})["client.lifecycle.config.k8s.io/mutation"] == "ignore")
        and (($c[0].metadata.annotations // {})["client.lifecycle.config.k8s.io/deletion"] == "detach")' \
      <<<"$PREVIEW_JSON" >/dev/null \
      || die "the global fresh-install ControllerConfiguration CRD is not exactly one mutation:ignore/deletion:detach declaration"
  fi
  # Preserve namespace/workload ownership. The reviewed controller policy may
  # grant the replacement ArgoCD controller finite access to existing workloads
  # there, using only the generated Role/RoleBinding pair.
  jq -e --arg ns "$GLOBAL_PROMOTER_NAMESPACE" --arg grant "$INSTANCE_NAME-hcp-controller" '
    all(.[]; (.metadata.namespace // "") != $ns
      or (.apiVersion == "rbac.authorization.k8s.io/v1"
          and (.kind == "Role" or .kind == "RoleBinding")
          and .metadata.name == $grant))
    and all(.[]; .kind != "Namespace" or .metadata.name != $ns)
    and ([ .[] | select(.kind == "Deployment") ] | length == 1)
    and ([ .[] | select(.kind == "APIService" or .kind == "StatefulSet"
                          or .kind == "DaemonSet" or .kind == "CronJob") ] | length == 0)
    and all(.[]; .kind != "Secret")' \
    <<<"$PREVIEW_JSON" >/dev/null \
    || die "global bundle declares a Promoter workload/API/credential object or an object other than the controller RBAC pair in promoter-system"
  # Explicit off, not merely absent: the pinned operator defaults to disabled,
  # but the global seed must say so or a later edit could enable a second writer.
  jq -e --arg ns "$INSTANCE_NAMESPACE" '
    .[] | select(.kind == "ArgoCD")
    | .metadata.namespace == $ns
      and .spec.promoter.enabled == false
      and .spec.sourceHydrator.enabled == false' <<<"$PREVIEW_JSON" >/dev/null \
    || die "global ArgoCD seed does not explicitly disable Promoter and the Source Hydrator"
  jq -e '[ .[] | select(.metadata.annotations["config.kubernetes.io/depends-on"] != null)
           | .metadata.annotations["config.kubernetes.io/depends-on"] | split(",")[]
           | select(test("promoter\\.argoproj\\.io")) ] | length == 0' \
    <<<"$PREVIEW_JSON" >/dev/null \
    || die "a global bundle object depends on a promoter.argoproj.io object it does not own"
fi

# Scoped mode: the namespaced bind Role is bind-on-roles only, and the manager
# ClusterRole keeps exactly one bind, limited to the two roles this bundle owns.
if [[ "$SCOPED_RBAC" == "true" ]]; then
  jq -e --arg ns "$INSTANCE_NAMESPACE" --arg sa "$SERVICE_ACCOUNT" --arg opns "$NAMESPACE" '
    [ .[] | select(.kind == "Role" and .metadata.name == "openshift-gitops-operator-namespaced-bind") ] as $roles
    | [ .[] | select(.kind == "RoleBinding" and .metadata.name == "openshift-gitops-operator-namespaced-bind") ] as $rbs
    | ($roles | length) == 1 and ($rbs | length) == 1
      and $roles[0].metadata.namespace == $ns
      and $roles[0].rules == [{apiGroups: ["rbac.authorization.k8s.io"], resources: ["roles"], verbs: ["bind"]}]
      and $rbs[0].metadata.namespace == $ns
      and $rbs[0].roleRef == {apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: "openshift-gitops-operator-namespaced-bind"}
      and $rbs[0].subjects == [{kind: "ServiceAccount", name: $sa, namespace: $opns}]' <<<"$PREVIEW_JSON" >/dev/null \
    || die "the namespaced bind Role/RoleBinding is not the reviewed bind-on-roles grant"

  # The ApplicationSet controller RBAC the operator creates outside the two
  # role switches. The namespaced grant is what lets the operator's own Role
  # create/update pass the escalation check; the cluster-scoped pair is declared
  # so the operator's Get matches and it creates nothing.
  jq -e --arg ns "$INSTANCE_NAMESPACE" --arg sa "$SERVICE_ACCOUNT" --arg opns "$NAMESPACE" '
    [ .[] | select(.kind == "Role" and .metadata.name == "openshift-gitops-operator-applicationset-grant") ] as $g
    | [ .[] | select(.kind == "RoleBinding" and .metadata.name == "openshift-gitops-operator-applicationset-grant") ] as $gb
    | ($g | length) == 1 and ($gb | length) == 1
      and $g[0].metadata.namespace == $ns
      and $g[0].rules == [
        {apiGroups: ["argoproj.io"], resources: ["applications", "applicationsets", "applicationsets/finalizers"], verbs: ["create", "delete", "get", "list", "patch", "update", "watch"]},
        {apiGroups: ["argoproj.io"], resources: ["applicationsets/status"], verbs: ["get", "patch", "update"]},
        {apiGroups: ["argoproj.io"], resources: ["appprojects"], verbs: ["get", "list", "watch"]},
        {apiGroups: [""], resources: ["events"], verbs: ["create", "get", "list", "patch", "watch"]},
        {apiGroups: [""], resources: ["configmaps"], verbs: ["create", "update", "delete", "get", "list", "patch", "watch"]},
        {apiGroups: [""], resources: ["secrets"], verbs: ["get", "list", "watch"]},
        {apiGroups: ["apps", "extensions"], resources: ["deployments"], verbs: ["get", "list", "watch"]},
        {apiGroups: ["coordination.k8s.io"], resources: ["leases"], verbs: ["create", "delete", "get", "list", "patch", "update", "watch"]}
      ]
      and $gb[0].metadata.namespace == $ns
      and $gb[0].roleRef == {apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: "openshift-gitops-operator-applicationset-grant"}
      and $gb[0].subjects == [{kind: "ServiceAccount", name: $sa, namespace: $opns}]' <<<"$PREVIEW_JSON" >/dev/null \
    || die "the ApplicationSet operator grant is not the reviewed namespaced rule set"

  appset_cluster="$(printf '%s-%s-argocd-applicationset-controller' "$INSTANCE_NAME" "$INSTANCE_NAMESPACE")"
  jq -e --arg n "$appset_cluster" --arg sa "$INSTANCE_NAME-applicationset-controller" --arg ns "$INSTANCE_NAMESPACE" '
    [ .[] | select(.kind == "ClusterRole" and .metadata.name == $n) ] as $cr
    | [ .[] | select(.kind == "ClusterRoleBinding" and .metadata.name == $n) ] as $crb
    | ($cr | length) == 1 and ($crb | length) == 1
      and $cr[0].rules == [
        {apiGroups: ["argoproj.io"], resources: ["applications", "applicationsets", "applicationsets/finalizers"], verbs: ["create", "delete", "get", "list", "patch", "update", "watch"]},
        {apiGroups: ["argoproj.io"], resources: ["appprojects"], verbs: ["get", "list", "watch"]},
        {apiGroups: ["argoproj.io"], resources: ["applicationsets/status"], verbs: ["get", "patch", "update"]},
        {apiGroups: [""], resources: ["events"], verbs: ["create", "get", "list", "patch", "watch"]},
        {apiGroups: [""], resources: ["secrets", "configmaps"], verbs: ["get", "list", "watch"]},
        {apiGroups: ["coordination.k8s.io"], resources: ["leases"], verbs: ["create"]},
        {apiGroups: ["coordination.k8s.io"], resources: ["leases"], resourceNames: ["58ac56fa.applicationsets.argoproj.io"], verbs: ["get", "update", "create"]}
      ]
      and $crb[0].roleRef == {apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $n}
      and $crb[0].subjects == [{kind: "ServiceAccount", name: $sa, namespace: $ns}]' <<<"$PREVIEW_JSON" >/dev/null \
    || die "the cluster-scoped ApplicationSet controller pair is not the reviewed operator rule set"

  jq -e --arg c "$CONTROLLER_CLUSTER_ROLE" --arg s "$SERVER_CLUSTER_ROLE" '
    [ .[] | select(.kind == "ClusterRole" and .metadata.name == "openshift-gitops-operator-controller-manager") ] as $cr
    | [ ($cr[0].rules // [])[] | select((.verbs // []) | index("bind")) ] as $b
    | ($cr | length) == 1
      and ([ ($cr[0].rules // [])[]
             | select(((.verbs // []) | index("escalate")) != null
                      or (((.verbs // []) | index("*")) != null
                          and ((.apiGroups // []) | any(. == "*" or . == "rbac.authorization.k8s.io"))
                          and ((.resources // []) | any(. == "*" or . == "roles" or . == "clusterroles")))) ] | length) == 0
      and ($b | length) == 1
      and (($b[0] | keys_unsorted | sort) == ["apiGroups", "resourceNames", "resources", "verbs"])
      and ($b[0].apiGroups == ["rbac.authorization.k8s.io"])
      and ($b[0].resourceNames | sort) == ([$c, $s] | sort)
      and ($b[0].verbs == ["bind"])
      and ($b[0].resources == ["clusterroles"])' <<<"$PREVIEW_JSON" >/dev/null \
    || die "the manager ClusterRole is not the reviewed scoped rule set"
fi

# GCP-1433 reviewed-policy mode: no interim wildcard grant, and the controller's
# effective policy is exactly the artifact plus the pinned cache-read rules.
if [[ "$CONTROLLER_POLICY" == "true" ]]; then
  jq -e --arg p "$INSTANCE_NAME-application-controller-interim-parity" '
    ([ .[] | select((.kind == "ClusterRole" or .kind == "ClusterRoleBinding") and .metadata.name == $p) ] | length) == 0' \
    <<<"$PREVIEW_JSON" >/dev/null \
    || die "policy mode still emits the interim-parity wildcard role"

  jq -e --arg n "$LOCAL_ROLE_NAME" --argjson rules "$(jq -c '.localRules' <<<"$POLICY_JSON")" '
    ([ .[] | select(.kind == "ClusterRole" and .metadata.name == $n) ] | length) == 1
    and ([ .[] | select(.kind == "ClusterRole" and .metadata.name == $n) ][0].rules == $rules)
    and ([ .[] | select(.kind == "ClusterRoleBinding" and .roleRef.name == $n) ] | length) == 0' \
    <<<"$PREVIEW_JSON" >/dev/null \
    || die "the local controller ClusterRole does not match the reviewed artifact, or the bundle bound it cluster-wide"

  jq -e --arg n "$CLUSTER_ROLE_NAME" --arg sa "$CONTROLLER_SUBJECT" --arg ns "$INSTANCE_NAMESPACE" \
     --argjson rules "$(jq -c --argjson cache "$CACHE_READ_RULES_JSON" '$cache + .clusterRules' <<<"$POLICY_JSON")" '
    ([ .[] | select(.kind == "ClusterRole" and .metadata.name == $n) ] | length) == 1
    and ([ .[] | select(.kind == "ClusterRole" and .metadata.name == $n) ][0].rules == $rules)
    and (([ .[] | select(.kind == "ClusterRoleBinding" and .metadata.name == $n) ][0])
         | .roleRef == {apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $n}
           and .subjects == [{kind: "ServiceAccount", name: $sa, namespace: $ns}])' \
    <<<"$PREVIEW_JSON" >/dev/null \
    || die "the cluster controller ClusterRole/ClusterRoleBinding is not the pinned cache-read set plus the reviewed cluster rules for the derived subject"

  jq -e --arg inst "$INSTANCE_NAME" --arg sa "$CONTROLLER_SUBJECT" --arg ns "$INSTANCE_NAMESPACE" \
     --argjson prereqs "$(jq -c '.namespacePrerequisites // []' <<<"$POLICY_JSON")" '
    . as $objs
    | ($inst + "-hcp-controller") as $grant
    | all($prereqs[];
        . as $e
        | ([ $objs[] | select(.kind == "Role" and .metadata.namespace == $e.namespace and .metadata.name == $grant) ] as $r
           | [ $objs[] | select(.kind == "RoleBinding" and .metadata.namespace == $e.namespace and .metadata.name == $grant) ] as $rb
           | ($r | length) == 1 and $r[0].rules == $e.rules
             and ($rb | length) == 1
             and $rb[0].roleRef == {apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: $grant}
             and $rb[0].subjects == [{kind: "ServiceAccount", name: $sa, namespace: $ns}]))' \
    <<<"$PREVIEW_JSON" >/dev/null \
    || die "a prerequisite Role/RoleBinding does not match the reviewed controller policy"
fi

[[ ! -e "$OUTPUT_DIR" ]] || die "output directory appeared during assembly: $OUTPUT_DIR"
if [[ -n "$SHARED_CRDS_OUTPUT" ]]; then
  [[ ! -e "$SHARED_CRDS_OUTPUT" ]] || die "shared CRD output appeared during assembly"
  cp "$WORK_DIR/shared-crds.yaml" "$SHARED_CRDS_OUTPUT"
fi
rm -f "$WORK_DIR/shared-crds.yaml"
chmod 755 "$WORK_DIR"
mv "$WORK_DIR" "$OUTPUT_DIR"
trap - EXIT
echo "Assembled inactive $TYPE bundle at $OUTPUT_DIR (not applied, not referenced)"
