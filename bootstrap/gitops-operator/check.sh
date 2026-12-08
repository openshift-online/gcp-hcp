#!/usr/bin/env bash
# Offline invariant verifier for bootstrap/gitops-operator/.
# Requires only kubectl, yq, and python3 (stdlib only). No cluster or network access.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

die() { echo "check.sh: $*" >&2; exit 1; }
for t in kubectl yq python3; do
  command -v "$t" >/dev/null 2>&1 || die "missing required tool: $t"
done

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# 1. Render active bootstrap/, all three opt-in overlays, and the four staged
#    activation directories.
kubectl kustomize "$REPO_ROOT/bootstrap" > "$TMP_DIR/bootstrap-active.yaml"
for ov in mc-region global global-fresh; do
  kubectl kustomize "$SCRIPT_DIR/overlays/$ov" > "$TMP_DIR/$ov.yaml"
done
ACTIVATIONS="mc-region-handoff-quiesce mc-region-release mc-region global-handoff-quiesce global-release global"
for act in $ACTIVATIONS; do
  kubectl kustomize "$SCRIPT_DIR/activation/$act" > "$TMP_DIR/activation-$act.yaml"
done

# 2. Validate all rendered manifests, allowlists, RBAC, depends-on DAG, and hygiene.
python3 -I - "$REPO_ROOT" "$SCRIPT_DIR" "$TMP_DIR" <<'PY'
import json, os, re, subprocess, sys

repo_root, op_dir, tmp_dir = sys.argv[1:4]
errors = []

def fail(msg):
    errors.append(msg)

def load_docs(path):
    raw = subprocess.check_output(["yq", "eval", "-o=json", "-I=0", ".", path], text=True)
    return [json.loads(line) for line in raw.splitlines() if line.strip() and line.strip() != "null"]

def load_one(path):
    docs = load_docs(path)
    assert len(docs) == 1, f"expected 1 YAML doc in {path}"
    return docs[0]

def obj_id(d):
    api = d.get("apiVersion", "")
    group = api.split("/")[0] if "/" in api else ""
    kind = d.get("kind", "")
    md = d.get("metadata", {})
    ns = md.get("namespace")
    name = md.get("name", "")
    return f"{group}/namespaces/{ns}/{kind}/{name}" if ns else f"{group}/{kind}/{name}"

upstream = load_one(os.path.join(op_dir, "UPSTREAM.yaml"))
allowlist_doc = load_one(os.path.join(repo_root, "docs", "privileged-controller-allowlist.yaml"))
allowed_images = set(upstream["allowedImages"])
MIRROR_PREFIX = upstream["mirror"]["prefix"]
assert MIRROR_PREFIX.endswith("/")
# Mirror refs keep the upstream digest; only the registry prefix changes.
allowed_manifest_images = {
    MIRROR_PREFIX + ref.split("registry.redhat.io/", 1)[1]
    for ref in allowed_images
}
allowed_priv = {(e["kind"], e["identity"]) for e in allowlist_doc["entries"]}
observed_priv = set()

# A. Active bootstrap/ remains opt-in and unaffected.
root_k = load_one(os.path.join(repo_root, "bootstrap", "kustomization.yaml"))
if any("gitops-operator" in r for r in root_k.get("resources", [])):
    fail("bootstrap/kustomization.yaml must not reference gitops-operator")

active_docs = load_docs(os.path.join(tmp_dir, "bootstrap-active.yaml"))
active_ids = {obj_id(d) for d in active_docs}
for d in active_docs:
    md = d.get("metadata", {})
    if md.get("namespace") == "gitops-operator" or (d.get("kind") == "Namespace" and md.get("name") == "gitops-operator"):
        fail(f"active bootstrap unexpectedly emits gitops-operator object: {obj_id(d)}")
    if d.get("kind") == "CustomResourceDefinition" and md.get("name") == "argocds.argoproj.io":
        fail("active bootstrap unexpectedly emits argocds.argoproj.io CRD")

# Helper: privileged role & binding check (GCP-1429).
def is_privileged_rule(rule):
    verbs = set(rule.get("verbs") or [])
    groups = set(rule.get("apiGroups") or [])
    resources = set(rule.get("resources") or [])
    if "escalate" in verbs or "bind" in verbs:
        return True
    # A wildcard verb on RBAC roles/clusterroles includes bind and escalate.
    # Kubernetes treats "*" as matching every API group and resource, so an
    # explicit or wildcard target must be classified here. Read-only rules stay
    # outside this classification.
    return (
        "*" in verbs
        and bool(groups & {"rbac.authorization.k8s.io", "*"})
        and bool(resources & {"roles", "clusterroles", "*"})
    )

def check_privileged_bindings(label, docs):
    priv_roles = {"cluster-admin"}
    for d in docs:
        # The aggregation controller fills these rules after deployment;
        # reject unsupported inputs rather than trusting an empty rules list.
        if d.get("kind") == "ClusterRole" and "aggregationRule" in d:
            fail(f"{label}: aggregated ClusterRole {d['metadata'].get('name')} is unsupported")
            continue
        if d.get("kind") in ("ClusterRole", "Role"):
            for r in d.get("rules") or []:
                if is_privileged_rule(r):
                    priv_roles.add((d["kind"], d["metadata"].get("namespace"), d["metadata"]["name"]))
                    if d["kind"] == "ClusterRole":
                        priv_roles.add(d["metadata"]["name"])
                    break
    for d in docs:
        if d.get("kind") not in ("ClusterRoleBinding", "RoleBinding"):
            continue
        rr = d.get("roleRef", {})
        rk = rr.get("kind")
        rn = rr.get("name")
        is_priv = (
            (rk == "ClusterRole" and rn in priv_roles)
            or (rk, d["metadata"].get("namespace"), rn) in priv_roles
        )
        if is_priv:
            for s in d.get("subjects") or []:
                ident = f"{s.get('namespace', '')}/{s.get('name', '')}"
                key = (s.get("kind", ""), ident)
                observed_priv.add(key)
                if key not in allowed_priv:
                    fail(f"{label}: unregistered privileged identity {s.get('kind', '')}:{ident} via {obj_id(d)} -> {rk}/{rn}")

check_privileged_bindings("bootstrap-active", active_docs)

# Helpers for focused effective-permission checks (GCP-1433).
def rule_matches(rule, group, resource):
    groups = set(rule.get("apiGroups") or [])
    resources = set(rule.get("resources") or [])
    subresource = resource.partition("/")[2]
    return ("*" in groups or group in groups) and (
        "*" in resources or resource in resources
        or bool(subresource and f"*/{subresource}" in resources)
    )

def rule_verbs(rule):
    return set(rule.get("verbs") or [])

def binding_has_subject(binding, namespace, name):
    # Kubernetes authorizes a ServiceAccount under its canonical User name and
    # the system:serviceaccounts[:<ns>] / system:authenticated groups. Match
    # those inherited subjects so a separate binding cannot grant the SA verbs
    # that the focused Secret/ConfigMap check below is meant to reject. This is
    # deliberately limited to ServiceAccount-inherited identities, not a
    # general RBAC aggregation simulator.
    canonical_user = f"system:serviceaccount:{namespace}:{name}"
    sa_groups = {
        "system:serviceaccounts",
        f"system:serviceaccounts:{namespace}",
        "system:authenticated",
    }
    for s in binding.get("subjects") or []:
        kind = s.get("kind")
        if kind == "ServiceAccount" and s.get("namespace") == namespace and s.get("name") == name:
            return True
        if kind == "User" and s.get("name") == canonical_user:
            return True
        if kind == "Group" and s.get("name") in sa_groups:
            return True
    return False

def resolve_role(docs, binding):
    ref = binding.get("roleRef") or {}
    if ref.get("kind") == "ClusterRole":
        role = next((d for d in docs if d.get("kind") == "ClusterRole" and d["metadata"]["name"] == ref.get("name")), None)
    else:
        role = next((d for d in docs if d.get("kind") == "Role" and d["metadata"].get("namespace") == binding["metadata"].get("namespace") and d["metadata"]["name"] == ref.get("name")), None)
    return role

# B. Check all 3 public overlays.
digest_re = re.compile(r"^[a-z0-9.-]+(?::[0-9]+)?/[a-z0-9._/-]+@sha256:[0-9a-f]{64}$")
PROMOTER_CRD_ID = "apiextensions.k8s.io/CustomResourceDefinition/controllerconfigurations.promoter.argoproj.io"

def check_image(label, image):
    # Upstream refs must never reach a rendered manifest: the bootstrap has no
    # pull secret and pulls only from the digest-preserving AR mirror.
    if image.startswith("registry.redhat.io/"):
        fail(f"{label}: unmirrored upstream image {image}")
    if not digest_re.match(image) or image not in allowed_manifest_images:
        fail(f"{label}: unapproved container image {image}")

for ov in ("mc-region", "global", "global-fresh"):
    docs = load_docs(os.path.join(tmp_dir, f"{ov}.yaml"))
    ids = {obj_id(d) for d in docs}

    # Disjoint from active bootstrap.
    overlap = ids & active_ids
    if overlap:
        fail(f"{ov}: overlaps with active bootstrap objects: {sorted(overlap)}")

    # No fake SecretStore in public overlays.
    for d in docs:
        if d.get("kind") == "SecretStore":
            fail(f"{ov}: public overlay must not declare SecretStore ({obj_id(d)})")

    # Image digest + allowlist + operator Deployment checks.
    deps = [d for d in docs if d.get("kind") == "Deployment"]
    if len(deps) != 1:
        fail(f"{ov}: expected 1 Deployment, found {len(deps)}")
    else:
        dep = deps[0]
        pod = dep["spec"]["template"]["spec"]
        if pod.get("imagePullSecrets"):
            fail(f"{ov}: Deployment must not set imagePullSecrets (AR mirror uses node service account IAM)")
        pod_sc = pod.get("securityContext") or {}
        if pod_sc.get("runAsNonRoot") is not True:
            fail(f"{ov}: Deployment pod must set runAsNonRoot: true")
        for field in ("hostNetwork", "hostPID", "hostIPC"):
            if pod.get(field) is True:
                fail(f"{ov}: Deployment must not set {field}")
        for c in pod.get("containers", []) + pod.get("initContainers", []):
            if c.get("envFrom"):
                fail(f"{ov}: container {c['name']} uses envFrom (cannot statically verify images)")
            img = c.get("image", "")
            check_image(f"{ov}", img)
            env_map = {}
            for e in c.get("env", []):
                env_map[e["name"]] = e
                if "IMAGE" in e["name"]:
                    if "valueFrom" in e or "value" not in e:
                        fail(f"{ov}: image env {e['name']} must be literal value")
                    else:
                        check_image(f"{ov}: image env {e['name']}", e["value"])
            for k, expected in (
                ("ENABLE_CONVERSION_WEBHOOK", "false"),
                ("WATCH_NAMESPACE", ""),
                ("ARGOCD_CLUSTER_CONFIG_NAMESPACES", "argocd"),
                ("CONTROLLER_CLUSTER_ROLE", "gitops-hcp-controller-local"),
                ("SERVER_CLUSTER_ROLE", "gitops-argocd-server"),
            ):
                if env_map.get(k, {}).get("value") != expected:
                    fail(f"{ov}: manager env {k} != {expected!r}")
            sc = c.get("securityContext") or {}
            if sc.get("allowPrivilegeEscalation") is not False:
                fail(f"{ov}: container {c['name']} must set allowPrivilegeEscalation: false")
            if sc.get("readOnlyRootFilesystem") is not True:
                fail(f"{ov}: container {c['name']} must set readOnlyRootFilesystem: true")
            if sc.get("runAsNonRoot") is not True:
                fail(f"{ov}: container {c['name']} must set runAsNonRoot: true")
            if sc.get("privileged") is True:
                fail(f"{ov}: container {c['name']} must not run privileged")
            if (sc.get("capabilities") or {}).get("drop") != ["ALL"]:
                fail(f"{ov}: container {c['name']} must drop ALL capabilities")

    # Manager ClusterRole scoped bind invariant.
    mgr_cr = next((d for d in docs if d.get("kind") == "ClusterRole" and d["metadata"]["name"] == "openshift-gitops-operator-controller-manager"), None)
    if not mgr_cr:
        fail(f"{ov}: missing manager ClusterRole")
    else:
        bind_rules = []
        for r in mgr_cr.get("rules", []):
            verbs = set(r.get("verbs") or [])
            groups = set(r.get("apiGroups") or [])
            res = set(r.get("resources") or [])
            if "escalate" in verbs:
                fail(f"{ov}: manager ClusterRole must not grant escalate")
            if "*" in verbs and (groups & {"rbac.authorization.k8s.io", "*"}) and (res & {"roles", "clusterroles", "*"}):
                fail(f"{ov}: manager ClusterRole grants wildcard verb on RBAC roles/clusterroles")
            if "bind" in verbs:
                bind_rules.append(r)
        expected_bind = [{
            "apiGroups": ["rbac.authorization.k8s.io"],
            "resources": ["clusterroles"],
            "verbs": ["bind"],
            "resourceNames": ["gitops-hcp-controller-local", "gitops-argocd-server"],
        }]
        if bind_rules != expected_bind:
            fail(f"{ov}: manager ClusterRole bind rules mismatch: {bind_rules}")
        promoter_write_verbs = {"create", "update", "patch", "delete", "deletecollection", "*"}
        # The pinned CRD serves /status; finalizer updates use the root object.
        # rule_matches resolves "*" and "*/<subresource>" patterns as well as
        # literal names, so effective selection must use it here too.
        cc_targets = (
            "controllerconfigurations",
            "controllerconfigurations/status",
            "controllerconfigurations/finalizers",
        )
        cc_rules = []
        for r in mgr_cr.get("rules", []):
            resources = r.get("resources") or []
            effective = [t for t in cc_targets if rule_matches(r, "promoter.argoproj.io", t)]
            literal_cc = bool(set(r.get("apiGroups") or []) & {"promoter.argoproj.io", "*"}) and any(
                res == "controllerconfigurations" or res.startswith("controllerconfigurations/")
                for res in resources
            )
            if not effective and not literal_cc:
                continue
            bad_v = set(r.get("verbs") or []) & promoter_write_verbs
            if bad_v:
                fail(f"{ov}: manager ClusterRole must not grant write verbs {sorted(bad_v)} on controllerconfigurations via {effective}")
            # The exact-shape comparison stays limited to rules that name the
            # ControllerConfiguration resources literally. The shipped
            # read-only resources:["*"] rule is broad but grants no writes.
            if literal_cc:
                cc_rules.append(r)
        expected_cc = [{
            "apiGroups": ["promoter.argoproj.io"],
            "resources": ["controllerconfigurations"],
            "verbs": ["get", "list", "watch"],
        }]
        if cc_rules != expected_cc:
            fail(f"{ov}: manager ClusterRole controllerconfigurations rule mismatch: {cc_rules}")

        # The pinned operator only reads Namespace objects and updates tracking
        # labels; it never creates or deletes them (argocd-operator@a213c171036a).
        # Fail closed if the generated role regains cluster-wide namespace mutation.
        for r in mgr_cr.get("rules", []):
            groups = set(r.get("apiGroups") or [])
            resources = set(r.get("resources") or [])
            if not (groups & {"", "*"}) or not (resources & {"namespaces", "*"}):
                continue
            bad_v = set(r.get("verbs") or []) & {"create", "delete", "deletecollection", "*"}
            if bad_v:
                fail(f"{ov}: manager ClusterRole must not grant {sorted(bad_v)} on namespaces")

        # GCP-1433: the pinned manager has no TokenRequest path, so no rule may
        # mint service account tokens; pods/eviction create from the same CSV
        # rule must remain.
        for r in mgr_cr.get("rules", []):
            if rule_matches(r, "", "serviceaccounts/token") and (rule_verbs(r) & {"create", "*"}):
                fail(f"{ov}: manager ClusterRole must not grant token creation on serviceaccounts/token")
        if not any(rule_matches(r, "", "pods/eviction") and "create" in rule_verbs(r) for r in mgr_cr.get("rules", [])):
            fail(f"{ov}: manager ClusterRole must retain create on pods/eviction")

        # No-OLM package: the pinned manager registers the OLM scheme only when
        # the API exists and enables the GitopsService controller only on
        # OpenShift (gitops-operator@cf327714 cmd/main.go). The OpenShift Apps
        # grant exists only because of a marker on that OpenShift-only
        # controller, so update.sh drops it too. Wildcard groups include those
        # APIs.
        for r in mgr_cr.get("rules", []):
            if set(r.get("apiGroups") or []) & {"operators.coreos.com", "pipelines.openshift.io", "apps.openshift.io", "*"}:
                fail(f"{ov}: manager ClusterRole must not grant OLM/GitopsService/OpenShift Apps API groups (GKE package)")

        # GCP-1433: cleanup lists by selector and deletes each owned object; it
        # never uses collection delete. RBAC cannot label-scope list.
        for r in mgr_cr.get("rules", []):
            if rule_matches(r, "rbac.authorization.k8s.io", "clusterrolebindings") \
                    and (rule_verbs(r) & {"deletecollection", "*"}):
                fail(f"{ov}: manager ClusterRole must not grant deletecollection on RBAC collections")
        if not any(
            r.get("apiGroups") == ["rbac.authorization.k8s.io"]
            and "clusterrolebindings" in (r.get("resources") or [])
            and {"list", "delete"} <= rule_verbs(r)
            # A resourceNames-restricted rule cannot authorize the
            # label-selector List used by owned cleanup.
            and not r.get("resourceNames")
            for r in mgr_cr.get("rules", [])
        ):
            fail(f"{ov}: manager ClusterRole must retain list/delete on clusterrolebindings for owned cleanup")

    # GCP-1433: argocd-server Secret/ConfigMap create/list/watch/update and
    # AppProject create/update must be namespaced to argocd; only cluster-wide
    # get/patch/delete may remain. Both live on the bootstrap-owned
    # gitops-argocd-server-local Role/Binding.
    server_cr = next((d for d in docs if d.get("kind") == "ClusterRole" and d["metadata"]["name"] == "gitops-argocd-server"), None)
    if not server_cr:
        fail(f"{ov}: missing gitops-argocd-server ClusterRole")
    else:
        for r in server_cr.get("rules") or []:
            if rule_matches(r, "", "secrets") or rule_matches(r, "", "configmaps"):
                bad_v = rule_verbs(r) & {"create", "list", "watch", "update", "*"}
                if bad_v:
                    fail(f"{ov}: server ClusterRole must not grant {sorted(bad_v)} on Secrets/ConfigMaps")
    server_sa = ("argocd", "gitops-argocd-server")
    effective = []
    for b in docs:
        if b.get("kind") not in ("ClusterRoleBinding", "RoleBinding") or not binding_has_subject(b, *server_sa):
            continue
        role = resolve_role(docs, b)
        if role is None:
            fail(f"{ov}: {obj_id(b)} references missing {b['roleRef'].get('kind')}/{b['roleRef'].get('name')}")
            continue
        cluster_scope = b["kind"] == "ClusterRoleBinding" and role["kind"] == "ClusterRole"
        scope = "cluster" if cluster_scope else b["metadata"].get("namespace")
        for r in role.get("rules") or []:
            # A resourceNames-restricted rule never authorizes create and only
            # authorizes list/watch/update for the named objects. It still
            # counts for the outside-argocd guard, but it cannot satisfy an
            # unrestricted required verb.
            restricted = bool(r.get("resourceNames"))
            for resource in ("secrets", "configmaps"):
                if rule_matches(r, "", resource):
                    for v in rule_verbs(r) & {"create", "list", "watch", "update", "*"}:
                        effective.append((scope, resource, v, restricted))
            if rule_matches(r, "argoproj.io", "appprojects"):
                for v in rule_verbs(r) & {"create", "update", "*"}:
                    effective.append((scope, "appprojects", v, restricted))
    outside = sorted({
        (scope, resource, v) for scope, resource, v, _ in effective
        if resource in ("secrets", "configmaps") and scope != "argocd"
    })
    if outside:
        fail(f"{ov}: server SA obtains Secret/ConfigMap verbs outside argocd: {outside}")
    missing = {
        resource: sorted({"create", "list", "watch", "update"} - {
            v for scope, target, v, restricted in effective
            if scope == "argocd" and target == resource and not restricted
        })
        for resource in ("secrets", "configmaps")
    }
    missing = {resource: verbs for resource, verbs in missing.items() if verbs}
    if missing:
        fail(f"{ov}: server SA missing namespaced argocd Secret/ConfigMap verbs: {missing}")
    appprojects_outside = sorted({
        (scope, v) for scope, resource, v, _ in effective
        if resource == "appprojects" and scope != "argocd"
    })
    if appprojects_outside:
        fail(f"{ov}: server SA obtains AppProject create/update outside argocd: {appprojects_outside}")
    appprojects_missing = sorted({"create", "update"} - {
        v for scope, resource, v, restricted in effective
        if resource == "appprojects" and scope == "argocd" and not restricted
    })
    if appprojects_missing:
        fail(f"{ov}: server SA missing namespaced argocd AppProject verbs: {appprojects_missing}")
    if any(d.get("kind") == "Role" and d["metadata"].get("namespace") == "argocd" and d["metadata"]["name"] == "gitops-argocd-server" for d in docs):
        fail(f"{ov}: namespaced server Role must not use the operator-managed name gitops-argocd-server")

    # Namespaced bind Role in argocd must be restricted by exact component resourceNames.
    ns_bind = next((d for d in docs if d.get("kind") == "Role" and d["metadata"].get("namespace") == "argocd" and d["metadata"]["name"] == "openshift-gitops-operator-namespaced-bind"), None)
    expected_ns_bind_rules = [{
        "apiGroups": ["rbac.authorization.k8s.io"],
        "resources": ["roles"],
        "verbs": ["bind"],
        "resourceNames": [
            "gitops-argocd-dex-server",
            "gitops-argocd-notifications-controller",
            "gitops-argocd-redis",
            "gitops-argocd-redis-ha",
            "gitops-applicationset-controller",
        ],
    }]
    if not ns_bind or ns_bind.get("rules") != expected_ns_bind_rules:
        fail(f"{ov}: openshift-gitops-operator-namespaced-bind Role rules mismatch: {ns_bind.get('rules') if ns_bind else None}")

    # CRDs: argocds v1beta1-only, all CRDs deletion:detach, Promoter CRD per-overlay semantics.
    crds = {d["metadata"]["name"]: d for d in docs if d.get("kind") == "CustomResourceDefinition"}
    if "argocds.argoproj.io" not in crds:
        fail(f"{ov}: missing argocds.argoproj.io CRD")
    else:
        ac = crds["argocds.argoproj.io"]
        vers = [v["name"] for v in ac["spec"]["versions"]]
        if vers != ["v1beta1"] or "conversion" in ac["spec"]:
            fail(f"{ov}: argocds CRD must be v1beta1-only without spec.conversion (got {vers})")
    for name, c in crds.items():
        if c["metadata"].get("annotations", {}).get("client.lifecycle.config.k8s.io/deletion") != "detach":
            fail(f"{ov}: CRD {name} missing deletion:detach")

    promoter_objs = [d for d in docs if "promoter.argoproj.io" in d.get("apiVersion", "") or d["metadata"].get("name", "").endswith(".promoter.argoproj.io")]
    if ov == "global":
        if promoter_objs:
            fail(f"global: must declare zero promoter.argoproj.io objects (found {[obj_id(d) for d in promoter_objs]})")
    elif ov == "global-fresh":
        if list(c["metadata"]["name"] for c in promoter_objs) != ["controllerconfigurations.promoter.argoproj.io"]:
            fail("global-fresh: must declare only controllerconfigurations.promoter.argoproj.io CRD")
        pcrd = crds.get("controllerconfigurations.promoter.argoproj.io", {})
        ann = pcrd.get("metadata", {}).get("annotations", {})
        if ann.get("client.lifecycle.config.k8s.io/mutation") != "ignore" or ann.get("client.lifecycle.config.k8s.io/deletion") != "detach":
            fail("global-fresh: controllerconfigurations CRD must have both mutation:ignore and deletion:detach")
    elif ov == "mc-region":
        pcrd = crds.get("controllerconfigurations.promoter.argoproj.io")
        if not pcrd:
            fail("mc-region: missing controllerconfigurations.promoter.argoproj.io CRD")
        elif pcrd.get("metadata", {}).get("annotations", {}).get("client.lifecycle.config.k8s.io/mutation") == "ignore":
            fail("mc-region: controllerconfigurations CRD must not set mutation:ignore")

    # ArgoCD seed invariants.
    seed = next((d for d in docs if d.get("kind") == "ArgoCD" and d["metadata"]["name"] == "gitops"), None)
    if not seed:
        fail(f"{ov}: missing ArgoCD/argocd/gitops seed")
    else:
        sann = seed["metadata"].get("annotations", {})
        if sann.get("client.lifecycle.config.k8s.io/mutation") != "ignore" or sann.get("client.lifecycle.config.k8s.io/deletion") != "detach":
            fail(f"{ov}: ArgoCD seed missing mutation:ignore + deletion:detach")
        ss = seed.get("spec", {})
        if not (ss.get("defaultClusterScopedRoleDisabled") is True and ss.get("disableAdmin") is True and ss.get("usersAnonymousEnabled") is False):
            fail(f"{ov}: ArgoCD seed missing required scoped/auth defaults")
        if ss.get("promoter", {}).get("enabled") is not False or ss.get("sourceHydrator", {}).get("enabled") is not False:
            fail(f"{ov}: ArgoCD seed must explicitly disable promoter and sourceHydrator")

    # NetworkPolicy ingress-only default deny.
    np = next((d for d in docs if d.get("kind") == "NetworkPolicy" and d["metadata"]["name"] == "operator-default-deny-ingress"), None)
    if not np or np.get("spec") != {"podSelector": {}, "policyTypes": ["Ingress"], "ingress": []}:
        fail(f"{ov}: NetworkPolicy must be ingress-only default deny")

    # depends-on graph validation (resolution + acyclicity + global-fresh no-dep on mutation:ignore CRD).
    graph = {}
    for d in docs:
        src = obj_id(d)
        raw_dep = d.get("metadata", {}).get("annotations", {}).get("config.kubernetes.io/depends-on", "")
        targets = [t.strip() for t in raw_dep.split(",") if t.strip()]
        graph[src] = targets
        for t in targets:
            if t not in ids:
                fail(f"{ov}: {src} depends-on unresolved target {t}")
            if ov == "global-fresh" and t == PROMOTER_CRD_ID:
                fail(f"global-fresh: {src} must not depend on mutation:ignore target {PROMOTER_CRD_ID}")
    if ov == "mc-region":
        for req_src in (
            "apps/namespaces/gitops-operator/Deployment/openshift-gitops-operator-controller-manager",
            "argoproj.io/namespaces/argocd/ArgoCD/gitops",
        ):
            if PROMOTER_CRD_ID not in graph.get(req_src, []):
                fail(f"mc-region: {req_src} must depend on {PROMOTER_CRD_ID}")
    # Cycle check (DFS).
    state = {}
    def dfs(u):
        state[u] = 1
        for v in graph.get(u, []):
            if state.get(v) == 1:
                fail(f"{ov}: depends-on cycle involving {u} -> {v}")
            elif state.get(v, 0) == 0:
                dfs(v)
        state[u] = 2
    for node in list(graph):
        if state.get(node, 0) == 0:
            dfs(node)

    check_privileged_bindings(ov, docs)

# B2. Staged activation dirs: no-prune guarantee, no unmirrored images, and the
# reviewed interim-parity controller binding.
legacy_ids = {obj_id(d) for d in active_docs}
HANDOFF = {"mc-region-handoff-quiesce", "global-handoff-quiesce"}
RELEASE = {"mc-region-release", "global-release"}
FINAL = {"mc-region", "global"}
PROMOTER_ID = "apiextensions.k8s.io/CustomResourceDefinition/controllerconfigurations.promoter.argoproj.io"
for act in ("mc-region-handoff-quiesce", "mc-region-release", "mc-region", "global-handoff-quiesce", "global-release", "global"):
    docs = load_docs(os.path.join(tmp_dir, f"activation-{act}.yaml"))
    ids = {obj_id(d) for d in docs}

    # Switching Config Sync's dir must not prune anything legacy bootstrap/ owns.
    missing = legacy_ids - ids
    if missing:
        fail(f"activation/{act}: would prune legacy objects: {sorted(missing)}")

    if act.startswith("global") and (PROMOTER_ID in ids or any("promoter.argoproj.io" in d.get("apiVersion", "") for d in docs)):
        fail(f"activation/{act}: global activation must emit zero promoter.argoproj.io objects")
    if act.startswith("mc-region") and PROMOTER_ID not in ids:
        fail(f"activation/{act}: missing controllerconfigurations.promoter.argoproj.io CRD")

    for d in docs:
        kind = d.get("kind")
        # Legacy ESO objects are retained; only the removed operator pull-secret
        # path must not return.
        if kind in ("SecretStore", "ClusterSecretStore") and d["metadata"]["name"] == "gitops-registry-bootstrap-gcpsm":
            fail(f"activation/{act}: must not declare the operator registry SecretStore")
        if kind == "ExternalSecret" and d["metadata"]["name"] == "redhat-registry-pull-secret":
            fail(f"activation/{act}: must not declare the operator pull ExternalSecret")
        if kind == "Deployment":
            pod = d["spec"]["template"]["spec"]
            for c in pod.get("containers", []) + pod.get("initContainers", []):
                if c.get("image", "").startswith("registry.redhat.io/"):
                    fail(f"activation/{act}: unmirrored image {c['image']}")
                for e in c.get("env", []):
                    if "IMAGE" in e.get("name", "") and e.get("value", "").startswith("registry.redhat.io/"):
                        fail(f"activation/{act}: unmirrored image env {e['name']}")
        for t in [x.strip() for x in d.get("metadata", {}).get("annotations", {}).get("config.kubernetes.io/depends-on", "").split(",") if x.strip()]:
            if t not in ids:
                fail(f"activation/{act}: unresolved depends-on target {t}")

    mgr = next(d for d in docs if d.get("kind") == "Deployment" and d["metadata"]["name"] == "openshift-gitops-operator-controller-manager")
    expected_replicas = 1 if act in FINAL else 0
    if mgr["spec"].get("replicas") != expected_replicas:
        fail(f"activation/{act}: manager replicas must be {expected_replicas}, got {mgr['spec'].get('replicas')}")
    if act not in FINAL and "config.kubernetes.io/depends-on" in mgr["metadata"].get("annotations", {}):
        fail(f"activation/{act}: non-final manager must not keep depends-on")

    legacy_workloads = [d for d in docs if d.get("kind") in ("Deployment", "StatefulSet") and d["metadata"].get("namespace") == "argocd"]
    if not legacy_workloads or not all(d["spec"].get("replicas") == 0 for d in legacy_workloads):
        fail(f"activation/{act}: legacy Argo CD workloads must be quiesced to 0")

    seeds = [d for d in docs if (d["kind"] == "ArgoCD" and d["metadata"]["name"] == "gitops")
             or (d["kind"] == "ConfigMap" and d["metadata"]["name"] == "argocd-cm")]
    if len(seeds) != 2:
        fail(f"activation/{act}: expected ArgoCD/gitops and ConfigMap/argocd-cm seeds, got {len(seeds)}")
    else:
        ann = [s["metadata"].get("annotations", {}) for s in seeds]
        if not all(a.get("client.lifecycle.config.k8s.io/deletion") == "detach" for a in ann):
            fail(f"activation/{act}: seeds must carry deletion:detach")
        disabled = [a.get("configmanagement.gke.io/managed") == "disabled" for a in ann]
        if act in HANDOFF:
            if any(disabled):
                fail(f"activation/{act}: handoff must not release either seed (managed:disabled)")
        elif not all(disabled):
            fail(f"activation/{act}: release/final must release every seed (managed:disabled)")

    role = next((d for d in docs if d.get("kind") == "ClusterRole" and d["metadata"]["name"] == "gitops-application-controller-interim-parity"), None)
    binding = next((d for d in docs if d.get("kind") == "ClusterRoleBinding" and d["metadata"]["name"] == "gitops-application-controller-interim-parity"), None)
    if not role or not binding:
        fail(f"activation/{act}: missing interim-parity controller ClusterRole/Binding")
    elif binding.get("roleRef", {}).get("name") != role["metadata"]["name"] or binding.get("subjects") != [
        {"kind": "ServiceAccount", "name": "gitops-argocd-application-controller", "namespace": "argocd"}
    ]:
        fail(f"activation/{act}: interim-parity binding must target argocd/gitops-argocd-application-controller")
    check_privileged_bindings(f"activation/{act}", docs)

# Every allowlisted identity must match its inRepo classification: an in-repo
# identity must be bound in a checked render, and an identity managed outside
# this repository must not appear in one. Runs after every activation render.
for entry in allowlist_doc["entries"]:
    seen = (entry["kind"], entry["identity"]) in observed_priv
    if entry["inRepo"] and not seen:
        fail(f"allowlist: inRepo entry {entry['identity']} is not bound in any checked render")
    if not entry["inRepo"] and seen:
        fail(f"allowlist: non-inRepo entry {entry['identity']} is bound in a checked render")

# D. Public repo hygiene: no real project IDs or personal identifiers. The
# single reviewed exception is the digest-preserving image mirror prefix.
forbidden = re.compile(r"gcp-hcp-commons|gcp-hcp-(int|stg|prd)-|rflores|dev-mgt|dev-reg", re.IGNORECASE)
ALLOWED_MIRROR_PREFIX = "us-docker.pkg.dev/gcp-hcp-commons/gcp-hcp-images/"
for root, _, files in os.walk(op_dir):
    for fn in files:
        p = os.path.join(root, fn)
        if fn == "check.sh":
            continue
        with open(p, "r", errors="ignore") as f:
            txt = f.read()
        m = forbidden.search(txt.replace(ALLOWED_MIRROR_PREFIX, ""))
        if m:
            fail(f"public hygiene: forbidden identifier {m.group(0)!r} in {os.path.relpath(p, repo_root)}")

if errors:
    for e in errors:
        print(f"FAIL: {e}", file=sys.stderr)
    sys.exit(1)

print("OK: bootstrap/gitops-operator checks passed (active bootstrap untouched; mc-region, global, global-fresh, activation/release/quiesce, image allowlist, RBAC/GCP-1429, depends-on DAG, hygiene).")
PY
