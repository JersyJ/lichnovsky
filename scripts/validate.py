#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml>=6"]
# ///
"""Offline check of the repo before pushing.

1. Render every Helm-based Application in argocd/ (including argocd/later/) with its pinned chart
   version and values.
2. Extract OpenAPI v3 JSON schemas from every CRD in the rendered charts and run kubeconform over
   the rendered output and all plain manifests (falling back to Datree only for k3s-internal CRDs).
   Folders with a kustomization.yaml are rendered with `kubectl kustomize` first, as Argo CD does.
3. Stage check: every custom resource in an enabled app (argocd/*.yaml) needs its CRD from an
   enabled chart or from k3s, otherwise the sync fails.
4. Backup check: a namespace with a k8up Schedule must not enforce `restricted` Pod Security,
   because the restic pods run as root and would never start.
5. Backup integrity check: every namespace with a k8up-annotated PVC must have a Schedule, a
   SealedSecret/k8up-repo, and access in backups/rest-server's NetworkPolicy.
6. Workload policy checks: resource requests and memory limits, container hardening in apps/, and
   pinned container images across apps/ and platform/.

Charts and schemas are cached in ~/.cache/lichnovsky, so repeat runs are fast.
Needs helm, kubectl and kubeconform. Run it with `prek run validate-manifests --hook-stage pre-push`.
"""
import argparse
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
CACHE = pathlib.Path(os.environ.get("XDG_CACHE_HOME", pathlib.Path.home() / ".cache")) / "lichnovsky"
DATREE_SCHEMA = (
    "https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/"
    "{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
)
BUILTIN_GROUPS = {
    "", "apps", "batch", "policy", "networking.k8s.io", "rbac.authorization.k8s.io",
    "storage.k8s.io", "apiextensions.k8s.io", "admissionregistration.k8s.io", "autoscaling",
    "scheduling.k8s.io", "coordination.k8s.io", "discovery.k8s.io",
    # installed by k3s itself
    "helm.cattle.io", "k3s.cattle.io", "traefik.io", "traefik.containo.us",
}
WORKLOAD_KINDS = {"Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob"}
# Deliberate exceptions to apps/ hardening rules: (namespace, kind, name, check_name)
HARDENING_ALLOWLIST = {
    # Herdr workstation runs read-only kubectl via ServiceAccount herdr/agent (platform/cluster/herdr-rbac.yaml).
    ("herdr", "Deployment", "herdr", "automount"),
}
# App namespaces exempt from Ingress NetworkPolicy enforcement (hostNetwork pods ignore NetworkPolicy)
NETPOL_EXEMPT_NAMESPACES = {"dns"}

Loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)  # libyaml: much faster on the big CRDs
# The Prometheus Operator CRDs contain a bare `=`, which PyYAML reads as the YAML "value" tag.
Loader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: loader.construct_scalar(node))


def default_k8s_version():
    text = (ROOT / "host/03-install-k3s.sh").read_text()
    m = re.search(r'^K3S_VERSION="?v(\d+\.\d+\.\d+)', text, re.M)
    if not m:
        raise RuntimeError("K3S_VERSION not found in host/03-install-k3s.sh")
    return m.group(1)


def run(cmd):
    return subprocess.run(cmd, check=True, text=True, capture_output=True).stdout


def docs(path):
    return [d for d in yaml.load_all(pathlib.Path(path).read_text(), Loader) if isinstance(d, dict)]


def _to_json_schema(node):
    """Convert Kubernetes CRD openAPIV3Schema into strict JSON Schema for kubeconform."""
    if isinstance(node, list):
        return [_to_json_schema(item) for item in node]
    if not isinstance(node, dict):
        return node
    out = {k: _to_json_schema(v) for k, v in node.items() if k != "nullable"}
    nullable = node.get("nullable") is True
    if out.get("x-kubernetes-int-or-string"):
        out.pop("type", None)
        out["oneOf"] = [{"type": "string"}, {"type": "integer"}]
        if nullable:
            out["oneOf"].append({"type": "null"})
    elif nullable:
        t = out.get("type")
        if isinstance(t, str):
            out["type"] = [t, "null"]
        elif isinstance(t, list) and "null" not in t:
            out["type"] = t + ["null"]
        elif "oneOf" in out:
            out["oneOf"] = out["oneOf"] + [{"type": "null"}]
        elif "anyOf" in out:
            out["anyOf"] = out["anyOf"] + [{"type": "null"}]
    t = out.get("type")
    is_obj = t == "object" or (isinstance(t, list) and "object" in t)
    if (is_obj and "properties" in out and "additionalProperties" not in out
            and not out.get("x-kubernetes-preserve-unknown-fields")):
        out["additionalProperties"] = False
    return out


def extract_crd_schemas(rendered, crd_dir):
    """Write <group>/<kind>_<version>.json schemas from every rendered CRD."""
    for f in rendered:
        for d in docs(f):
            if d.get("kind") != "CustomResourceDefinition":
                continue
            spec = d.get("spec") or {}
            group = spec.get("group")
            kind = (spec.get("names") or {}).get("kind", "").lower()
            if not group or not kind:
                continue
            for ver in spec.get("versions") or []:
                raw = (ver.get("schema") or {}).get("openAPIV3Schema")
                if not raw:
                    continue
                dest = crd_dir / group / f"{kind}_{ver['name']}.json"
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_text(json.dumps(_to_json_schema(raw)))


def chart(src):
    """Local .tgz of the chart, downloaded once."""
    dest = CACHE / "charts" / f"{src['chart']}-{src['targetRevision']}"
    if not any(dest.glob("*.tgz")):
        dest.mkdir(parents=True, exist_ok=True)
        run(["helm", "pull", src["chart"], "--repo", src["repoURL"], "--version", src["targetRevision"],
             "-d", str(dest)])
    return next(dest.glob("*.tgz"))


def render(job, workdir):
    f, app, src = job
    name = app["metadata"]["name"]
    helm = src.get("helm", {})
    args = ["helm", "template", helm.get("releaseName", name), str(chart(src)),
            "--namespace", app["spec"]["destination"]["namespace"], "--include-crds"]
    for vf in helm.get("valueFiles", []):
        args += ["-f", str(ROOT / vf.replace("$values/", ""))]
    if "valuesObject" in helm:
        vals = workdir / f"{name}-values.yaml"
        vals.write_text(yaml.safe_dump(helm["valuesObject"]))
        args += ["-f", str(vals)]
    out = workdir / f"{name}.rendered.yaml"
    out.write_text(run(args))
    return out


def kustomize(workdir):
    """{folder: rendered file} for every Kustomize Kustomization folder (excluding Components)."""
    out = {}
    for k in sorted(ROOT.glob("*/**/kustomization.yaml")):
        if (yaml.safe_load(k.read_text()) or {}).get("kind") == "Component":
            continue
        dest = workdir / f"kustomize-{k.parent.relative_to(ROOT).as_posix().replace('/', '-')}.yaml"
        dest.write_text(run(["kubectl", "kustomize", str(k.parent)]))
        out[k.parent] = dest
    return out


def local_charts(workdir):
    """{folder: rendered file} for every local Helm chart (*/**/Chart.yaml)."""
    out = {}
    for c in sorted(ROOT.glob("*/**/Chart.yaml")):
        meta = yaml.safe_load(c.read_text()) or {}
        name = meta.get("name", c.parent.name)
        dest = workdir / f"localchart-{c.parent.relative_to(ROOT).as_posix().replace('/', '-')}.yaml"
        dest.write_text(run(["helm", "template", name, str(c.parent), "--namespace", name]))
        out[c.parent] = dest
    return out


def _enabled_git_sources():
    """Yield (path, recurse) for every enabled Git-path Application and ApplicationSet element."""
    for f in sorted((ROOT / "argocd").glob("*.yaml")):
        for d in docs(f):
            kind = d.get("kind")
            spec = d.get("spec") or {}
            if kind == "Application":
                src = spec.get("source") or {}
                if src.get("path"):
                    yield src["path"], bool((src.get("directory") or {}).get("recurse"))
            elif kind == "ApplicationSet":
                recurse = bool((((spec.get("template") or {}).get("spec") or {}).get("source") or {})
                               .get("directory", {}).get("recurse"))
                for gen in spec.get("generators") or []:
                    for elem in (gen.get("list") or {}).get("elements") or []:
                        if elem.get("path"):
                            yield elem["path"], recurse


def stage_check(rendered_enabled, kustomized, local_helm):
    provided = {(d["spec"]["group"], d["spec"]["names"]["kind"])
                for f in rendered_enabled for d in docs(f) if d.get("kind") == "CustomResourceDefinition"}
    problems = []
    for path_str, recurse in _enabled_git_sources():
        base = ROOT / path_str
        if base in kustomized:
            files = [kustomized[base]]
        elif base in local_helm:
            files = [local_helm[base]]
        else:
            files = base.rglob("*.yaml") if recurse else base.glob("*.yaml")
        for m in sorted(files):
            for d in docs(m):
                group = d.get("apiVersion", "").rpartition("/")[0]
                if group not in BUILTIN_GROUPS and (group, d.get("kind")) not in provided:
                    problems.append(f"{path_str}: {d.get('kind')} ({group}) needs a CRD "
                                    f"that no enabled app installs")
    return problems


def backup_check(manifests):
    enforce, scheduled = {}, set()
    for m in manifests:
        for d in docs(m):
            meta = d.get("metadata", {})
            if d.get("kind") == "Namespace":
                enforce[meta["name"]] = (meta.get("labels") or {}).get("pod-security.kubernetes.io/enforce")
            elif d.get("kind") == "Schedule" and d.get("apiVersion", "").startswith("k8up.io/"):
                scheduled.add(meta.get("namespace"))
    return [f"namespace {ns} has a k8up Schedule but enforces restricted Pod Security; use baseline"
            for ns in sorted(scheduled) if enforce.get(ns) == "restricted"]


def backup_integrity_check(manifests):
    backed_up, scheduled, secrets, rest_netpol_ns = set(), set(), set(), set()
    for m in manifests:
        for d in docs(m):
            kind = d.get("kind")
            meta = d.get("metadata") or {}
            ns = meta.get("namespace")
            if kind == "PersistentVolumeClaim" and (meta.get("annotations") or {}).get("k8up.io/backup") == "true":
                backed_up.add(ns)
            elif kind == "Schedule" and d.get("apiVersion", "").startswith("k8up.io/"):
                scheduled.add(ns)
            elif kind == "SealedSecret" and meta.get("name") == "k8up-repo":
                secrets.add(ns)
            elif kind == "NetworkPolicy" and ns == "backups" and meta.get("name") == "rest-server":
                for rule in (d.get("spec") or {}).get("ingress") or []:
                    for peer in rule.get("from") or []:
                        sel = peer.get("namespaceSelector") or {}
                        name = (sel.get("matchLabels") or {}).get("kubernetes.io/metadata.name")
                        if name:
                            rest_netpol_ns.add(name)
                        for expr in sel.get("matchExpressions") or []:
                            if expr.get("key") == "kubernetes.io/metadata.name" and expr.get("operator") == "In":
                                rest_netpol_ns.update(expr.get("values") or [])
    problems = []
    for ns in sorted(backed_up):
        if ns not in scheduled:
            problems.append(f"namespace {ns} has a k8up-annotated PVC but no k8up.io/v1 Schedule")
        if ns not in secrets:
            problems.append(f"namespace {ns} has a k8up-annotated PVC but no SealedSecret/k8up-repo")
        if ns not in rest_netpol_ns:
            problems.append(f"namespace {ns} has a k8up-annotated PVC but is missing from backups/rest-server NetworkPolicy")
    return problems


def _pod_spec(d):
    kind = d.get("kind")
    spec = d.get("spec") or {}
    if kind in {"Deployment", "StatefulSet", "DaemonSet", "Job"}:
        return (spec.get("template") or {}).get("spec") or {}
    if kind == "CronJob":
        return (((spec.get("jobTemplate") or {}).get("spec") or {}).get("template") or {}).get("spec") or {}
    return None


def resources_check(entries):
    problems = []
    for label, path, scope in entries:
        if scope not in {"apps", "platform"}:
            continue
        for d in docs(path):
            ps = _pod_spec(d)
            if ps is None:
                continue
            ref = f"{label} ({d['kind']}/{d.get('metadata', {}).get('name')})"
            for ctype in ("initContainers", "containers"):
                for c in ps.get(ctype) or []:
                    res = c.get("resources") or {}
                    req = res.get("requests") or {}
                    lim = res.get("limits") or {}
                    if not req or "memory" not in lim:
                        problems.append(f"{ref} {ctype}[{c.get('name')}]: missing resources.requests or limits.memory")
    return problems


def hardening_check(entries):
    problems = []
    for label, path, scope in entries:
        if scope != "apps":
            continue
        for d in docs(path):
            ps = _pod_spec(d)
            if ps is None:
                continue
            meta = d.get("metadata") or {}
            ns, kind, name = meta.get("namespace"), d["kind"], meta.get("name")
            ref = f"{label} ({kind}/{name})"
            if ps.get("automountServiceAccountToken") is not False:
                if (ns, kind, name, "automount") not in HARDENING_ALLOWLIST:
                    problems.append(f"{ref}: must set automountServiceAccountToken: false")
            for ctype in ("initContainers", "containers"):
                for c in ps.get(ctype) or []:
                    sc = c.get("securityContext") or {}
                    if sc.get("allowPrivilegeEscalation") is not False:
                        if (ns, kind, name, f"allowPrivilegeEscalation:{c.get('name')}") not in HARDENING_ALLOWLIST:
                            problems.append(f"{ref} {ctype}[{c.get('name')}]: must set allowPrivilegeEscalation: false")
    return problems


def _is_pinned(image):
    if "@sha256:" in image:
        return True
    last = image.rsplit("/", 1)[-1]
    if ":" not in last:
        return False
    tag = last.rsplit(":", 1)[1]
    return bool(tag) and tag != "latest"


def pinned_images_check(entries):
    problems = []
    for label, path, scope in entries:
        if scope not in {"apps", "platform"}:
            continue
        for d in docs(path):
            kind = d.get("kind")
            name = (d.get("metadata") or {}).get("name")
            if kind == "Cluster" and d.get("apiVersion", "").startswith("postgresql.cnpg.io/"):
                img = (d.get("spec") or {}).get("imageName", "")
                if img and not _is_pinned(img):
                    problems.append(f"{label} (Cluster/{name}): unpinned imageName '{img}'")
                continue
            ps = _pod_spec(d)
            if ps is None:
                continue
            for ctype in ("initContainers", "containers"):
                for c in ps.get(ctype) or []:
                    img = c.get("image", "")
                    if not _is_pinned(img):
                        problems.append(f"{label} ({kind}/{name}) {ctype}[{c.get('name')}]: unpinned image '{img}'")
    return problems


def networkpolicy_check(entries):
    app_namespaces, ingress_pol_ns = set(), set()
    for _, path, scope in entries:
        if scope != "apps":
            continue
        for d in docs(path):
            kind = d.get("kind")
            ns = (d.get("metadata") or {}).get("namespace")
            if not ns:
                continue
            if kind in WORKLOAD_KINDS:
                app_namespaces.add(ns)
            elif kind == "NetworkPolicy":
                ptypes = (d.get("spec") or {}).get("policyTypes")
                if ptypes is None or "Ingress" in ptypes:
                    ingress_pol_ns.add(ns)
    return [f"app namespace {ns} defines no Ingress NetworkPolicy"
            for ns in sorted(app_namespaces - NETPOL_EXEMPT_NAMESPACES - ingress_pol_ns)]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--k8s-version", default=default_k8s_version())
    opts = ap.parse_args()

    jobs = []
    for f in sorted((ROOT / "argocd").rglob("*.yaml")):
        for app in docs(f):
            if app.get("kind") != "Application":
                continue
            spec = app.get("spec") or {}
            jobs += [(f, app, s) for s in spec.get("sources") or [spec.get("source")] if s and s.get("chart")]

    failed = False
    with tempfile.TemporaryDirectory() as tmp, ThreadPoolExecutor() as pool:
        workdir = pathlib.Path(tmp)
        rendered, rendered_enabled = [], []
        futures = [pool.submit(render, job, workdir) for job in jobs]
        for (f, _, src), fut in zip(jobs, futures):
            label = f"{f.relative_to(ROOT)} ({src['chart']} {src['targetRevision']})"
            try:
                out = fut.result()
            except subprocess.CalledProcessError as e:
                failed = True
                print(f"helm FAIL  {label}\n{e.stderr}")
                continue
            print(f"helm ok    {label}")
            rendered.append(out)
            if f.parent == ROOT / "argocd":
                rendered_enabled.append(out)

        crd_dir = workdir / "crd-schemas"
        extract_crd_schemas(rendered, crd_dir)

        kustomized = kustomize(workdir)
        local_helm = local_charts(workdir)
        skip_dirs = [ROOT / "platform/values", *kustomized.keys(), *local_helm.keys()]
        entries = []
        for scope in ("apps", "platform", "argocd", "bootstrap"):
            for p in sorted((ROOT / scope).rglob("*.yaml")):
                if any(d in p.parents for d in skip_dirs):
                    continue
                entries.append((p.relative_to(ROOT).as_posix(), p, scope))
        for folder, out in sorted({**kustomized, **local_helm}.items()):
            rel = folder.relative_to(ROOT)
            entries.append((rel.as_posix(), out, rel.parts[0]))
        plain = [str(p) for _, p, _ in entries]

        schema_cache = CACHE / "kubeconform"
        schema_cache.mkdir(parents=True, exist_ok=True)
        schemas = [
            "default",
            f"{crd_dir}/{{{{.Group}}}}/{{{{.ResourceKind}}}}_{{{{.ResourceAPIVersion}}}}.json",
            DATREE_SCHEMA,
        ]
        cmd = ["kubeconform", "-strict", "-summary", "-output", "text", "-n", str(os.cpu_count() or 4),
               "-cache", str(schema_cache), "-kubernetes-version", opts.k8s_version,
               "-skip", "CustomResourceDefinition"]
        for s in schemas:
            cmd += ["-schema-location", s]
        res = subprocess.run(cmd + plain + [str(r) for r in rendered], text=True, capture_output=True)
        print(res.stdout.strip())
        if res.returncode:
            failed = True
            print(res.stderr.strip())

        checks = [
            ("stage", stage_check(rendered_enabled, kustomized, local_helm),
             "every custom resource in enabled apps has its CRD installed"),
            ("backup", backup_check(plain),
             "restic pods can start in every backed-up namespace"),
            ("backup-int", backup_integrity_check(plain),
             "every k8up-annotated PVC has a Schedule, SealedSecret, and rest-server NetworkPolicy"),
            ("resources", resources_check(entries),
             "every container in apps/ and platform/ defines requests and memory limits"),
            ("hardening", hardening_check(entries),
             "every apps/ workload sets automountServiceAccountToken: false and allowPrivilegeEscalation: false"),
            ("images", pinned_images_check(entries),
             "every container image in apps/ and platform/ is pinned"),
            ("netpol", networkpolicy_check(entries),
             "every non-hostNetwork app namespace defines an Ingress NetworkPolicy"),
        ]
        for name, problems, ok_msg in checks:
            for p in problems:
                print(f"{name} FAIL {p}")
            failed |= bool(problems)
            if not problems:
                print(f"{name} ok   {ok_msg}")

    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
