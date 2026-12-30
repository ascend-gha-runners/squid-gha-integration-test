#!/usr/bin/env python3
"""Local extractor: render ascend-ci-deployment and emit normalized semantic facts.

Single source of truth for test-squid/fallback-model/facts/snapshot.json.
Requires helm (v3) + PyYAML + /bin/sh locally.  CI check.py uses only stdlib and
the committed facts (no helm, no network).
"""
from __future__ import annotations

import argparse
import copy
import datetime
import difflib
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent))

from fbmodel import corpus  # noqa: E402
from fbmodel.nginx import UnknownElement, parse_nginx  # noqa: E402
from fbmodel.squid import parse_squid  # noqa: E402

EXPECTED_DISCOVERED = 16
CLUSTER_LABELS = {
    "values-006.yaml": "gy-006",
    "values-aiframe.yaml": "aiframe",
    "values-cn12-001.yaml": "cn12-001",
    "values-gy-001.yaml": "gy-001",
    "values-gy-002.yaml": "gy-002",
    "values-gy-003.yaml": "gy-003",
    "values-gy-004.yaml": "gy-004",
    "values-gy-005.yaml": "gy-005",
    "values-hk-001.yaml": "hk-001",
    "values-mind.yaml": "mind",
    "values-sh-001.yaml": "sh-001",
    "values-sh-002.yaml": "sh-002",
    "values-wlcb-001.yaml": "wlcb-001",
    "values-wlcb-002.yaml": "wlcb-002",
    "ascend-infra-ci-guiyang-cluster-003.yaml": "ci-guiyang-003",
    "ascend-infra-wlcb-cluster-002.yaml": "wlcb-002",
    "suzhou-lab-shanghai1-cluster.yaml": "suzhou-lab-shanghai1",
}
# Files whose exact bytes are recorded as provenance (comment-only edits also
# refresh provenance; semantic facts stay identical and --semantic-diff is empty).
SOURCE_FILES = [
    "manifests/squid-rpardini/chart/Chart.yaml",
    "manifests/squid-rpardini/chart/values.yaml",
    "manifests/squid-rpardini/chart/templates/fallback-proxy-nginx-conf.yaml",
    "manifests/squid-rpardini/chart/templates/fallback-proxy-nginx-conf-hk.yaml",
    "manifests/squid-rpardini/chart/templates/configmap.yaml",
    "manifests/squid-rpardini/chart/templates/statefulset.yaml",
    "manifests/squid-rpardini/AGENTS.md",
    "docs/adr/0090-squid镜像源回退代理.md",
]

HELM_SAFE = {"helm", "template", "squid"}


def canonical(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def sem_hash(obj):
    return "sha256:" + hashlib.sha256(canonical(obj).encode("utf-8")).hexdigest()


def deep_merge(base, override):
    out = copy.deepcopy(base)
    if not isinstance(override, dict):
        return override
    for k, v in override.items():
        if k in out and isinstance(out[k], dict) and isinstance(v, dict):
            out[k] = deep_merge(out[k], v)
        else:
            out[k] = copy.deepcopy(v)
    return out


def _require():
    try:
        import yaml  # noqa: F401
    except ImportError as exc:
        raise SystemExit("extract.py needs PyYAML locally: python3 -m pip install pyyaml")
    if not shutil.which("helm"):
        raise SystemExit("extract.py needs helm v3 locally (CI check.py does not)")
    if not shutil.which("sh"):
        raise SystemExit("extract.py needs /bin/sh locally to execute rewrite-helper.sh")


def _helm_version():
    return subprocess.run(["helm", "version", "--short"], capture_output=True, text=True,
                          check=True).stdout.strip()


def _render(chart_dir, switches):
    cmd = ["helm", "template", "squid", str(chart_dir)]
    vals = [
        ("squid.fallbackProxy.enabled", switches["fallback"]),
        ("squid.fallbackProxy.profile", switches["profile"]),
        ("squid.fallbackProxy.mirrorsHuaweicloudPypi.enabled", switches["hw"]),
        ("squid.urlRewrite.mirror.enabled", switches["mirror"]),
        ("squid.urlRewrite.gitCdn.enabled", switches["gitCdn"]),
        ("squid.urlRewrite.pytorchIndex.enabled", switches["pytorchIndex"]),
        ("squid.urlRewrite.pytorchWheel.enabled", switches["pytorchWheel"]),
    ]
    for k, v in vals:
        cmd += ["--set", f"{k}={str(v).lower() if isinstance(v, bool) else v}"]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        raise RuntimeError(f"helm template failed for {switches}: {proc.stderr[:500]}")
    import yaml
    docs = [d for d in yaml.safe_load_all(proc.stdout) if d]
    data = {}
    for d in docs:
        if d.get("kind") == "ConfigMap" and d.get("metadata", {}).get("name") == "squid-config":
            data["squid_conf"] = d["data"]["squid.conf"]
            data["helper"] = d["data"]["rewrite-helper.sh"]
        if d.get("kind") == "ConfigMap" and d.get("metadata", {}).get("name") == "fallback-proxy-nginx-conf":
            data["nginx"] = d["data"]["nginx.conf"]
    if "squid_conf" not in data:
        raise RuntimeError("rendered chart has no squid-config ConfigMap")
    if switches["fallback"] and "nginx" not in data:
        raise RuntimeError("fallback enabled but fallback-proxy-nginx-conf missing")
    if not switches["fallback"] and "nginx" in data:
        raise RuntimeError("fallback disabled but fallback-proxy-nginx-conf rendered")
    return data


def _sanitize_target(target):
    if not target:
        return {"host": "", "path": ""}
    if "git-cdn-service" in target:
        return {"host": "<git-cdn>", "path": "<redirect>"}
    if "gh-proxy.test.osinfra.cn" in target:
        return {"host": "<gh-proxy>", "path": "<original-url>"}
    parts = urlsplit(target)
    host = parts.hostname or ""
    path = parts.path + (("?" + parts.query) if parts.query else "")
    return {"host": host, "path": path}


def _helper_decisions(helper_text):
    urls = corpus.HELPER_URLS
    with tempfile.TemporaryDirectory() as td:
        path = os.path.join(td, "rewrite-helper.sh")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(helper_text)
        proc = subprocess.run(["sh", path], input="\n".join(u + " __extras__" for u in urls) + "\n",
                              capture_output=True, text=True)
        if proc.returncode != 0:
            raise RuntimeError(f"rewrite-helper.sh failed: {proc.stderr[:300]}")
        outs = proc.stdout.splitlines()
    if len(outs) != len(urls):
        raise RuntimeError(f"helper output count {len(outs)} != corpus {len(urls)}")
    decisions = []
    for url, line in zip(urls, outs):
        if line == "OK":
            decisions.append({"a": "OK"})
            continue
        m = re.fullmatch(r'OK rewrite-url="(.*)"', line)
        if m:
            dec = _sanitize_target(m.group(1))
            dec["a"] = "rewrite"
            decisions.append(dec)
            continue
        m = re.fullmatch(r'OK status=302 url="(.*)"', line)
        if m:
            dec = _sanitize_target(m.group(1))
            dec["a"] = "302"
            decisions.append(dec)
            continue
        raise RuntimeError(f"unexpected rewrite-helper output for {url}: {line!r}")
    return decisions


def _normalize_nginx(ast):
    def _norm_ep(ep):
        cs = set(ep["codes"])
        for name, val in (("mirror", corpus.MIRROR_TRIGGER_SET), ("pytorch", corpus.PYTORCH_TRIGGER_SET),
                          ("follow", corpus.FOLLOW_CODE_SET)):
            if cs == val:
                return {"code_set": name, "target": ep["target"]}
        return {"codes": ep["codes"], "target": ep["target"]}

    out = {
        "add_x_fallback": ast.get("add_x_fallback"),
        "proxy_intercept_errors": ast.get("proxy_intercept_errors"),
        "recursive_error_pages": ast.get("recursive_error_pages"),
        "default_sub_filter_types": ast.get("default_sub_filter_types"),
        "default_sub_filter_once": ast.get("default_sub_filter_once"),
        "servers": [],
    }
    for s in ast["servers"]:
        locs = []
        for loc in s["locations"]:
            locs.append({
                "kind": loc["kind"],
                "pattern": loc["pattern"],
                "name": loc["name"],
                "sets": loc["sets"],
                "proxy_pass": loc["proxy_pass"],
                "return": loc.get("return"),
                "proxy_ssl_name": loc["proxy_ssl_name"],
                "if_return": loc["if_return"],
                "internal": loc.get("internal", False),
                "error_pages": sorted((_norm_ep(e) for e in loc["error_pages"]),
                                      key=lambda x: (x["target"], x.get("code_set", "zz"))),
                "headers": loc["headers"],
                "host_header": loc["host_header"],
                "accept_encoding_empty": loc["accept_encoding_empty"],
                "sub_filters": loc["sub_filters"],
                "sub_filter_types": loc["sub_filter_types"],
                "sub_filter_once": loc["sub_filter_once"],
            })
        out["servers"].append({
            "name": s["name"],
            "sub_filters": s["sub_filters"],
            "sub_filter_types": s["sub_filter_types"],
            "sub_filter_once": s["sub_filter_once"],
            "locations": locs,
        })
    return out


def _normalize_squid(ast):
    refs = set()
    for r in ast["cache_peer_access"]:
        refs.update(a["name"] for a in r["acls"])
    for r in ast["never_direct"]:
        refs.update(a["name"] for a in r["acls"])
    for rule in ast["cache"]["cache_deny"]:
        refs.update(a["name"] for a in rule)
    refs.update({"immutable_file", "pip_metadata"})
    acl_defs = {k: v for k, v in ast["acl_defs"].items() if k in refs}
    return {
        "acl_defs": {k: acl_defs[k] for k in sorted(acl_defs)},
        "cache_peer": ast["cache_peer"],
        "cache_peer_access": ast["cache_peer_access"],
        "never_direct": ast["never_direct"],
        "helper_loaded": ast["helper_loaded"],
        "cache": {
            "refresh_patterns": ast["cache"]["refresh_patterns"],
            "cache_deny": ast["cache"]["cache_deny"],
            "immutable_file": ast["cache"]["immutable_file"],
            "pip_metadata": ast["cache"]["pip_metadata"],
        },
    }


def switch_key(sw):
    return canonical({
        "fallback": sw["fallback"], "profile": sw["profile"], "hw": sw["hw"],
        "mirror": sw["mirror"], "gitCdn": sw["gitCdn"],
        "pytorchIndex": sw["pytorchIndex"], "pytorchWheel": sw["pytorchWheel"],
    })


def grid_switches():
    out = []
    for mirror, idx, wheel, git in _product4():
        out.append({"fallback": False, "profile": "domestic", "hw": False,
                    "mirror": mirror, "gitCdn": git,
                    "pytorchIndex": idx, "pytorchWheel": wheel})
    for profile, hw, wheel, mirror, idx, git in _product_fb():
        out.append({"fallback": True, "profile": profile, "hw": hw,
                    "mirror": mirror, "gitCdn": git,
                    "pytorchIndex": idx, "pytorchWheel": wheel})
    return out


def _product4():
    for a in (False, True):
        for b in (False, True):
            for c in (False, True):
                for d in (False, True):
                    yield a, b, c, d


def _product_fb():
    for p in ("domestic", "hk"):
        for h in (False, True):
            for w in (False, True):
                for m in (False, True):
                    for i in (False, True):
                        for g in (False, True):
                            yield p, h, w, m, i, g


def _switch_from_values(merged):
    sq = merged.get("squid", {}) or {}
    fb = sq.get("fallbackProxy", {}) or {}
    ur = sq.get("urlRewrite", {}) or {}
    fallback = bool(fb.get("enabled", False))
    return {
        "fallback": fallback,
        "profile": (fb.get("profile") or "domestic") if fallback else "domestic",
        "hw": bool((fb.get("mirrorsHuaweicloudPypi") or {}).get("enabled", False)) if fallback else False,
        "mirror": bool((ur.get("mirror") or {}).get("enabled", False)),
        "gitCdn": bool((ur.get("gitCdn") or {}).get("enabled", False)),
        "pytorchIndex": bool((ur.get("pytorchIndex") or {}).get("enabled", False)),
        "pytorchWheel": bool((ur.get("pytorchWheel") or {}).get("enabled", False)),
    }


def _load_yaml(path):
    import yaml
    with open(path, encoding="utf-8") as fh:
        return yaml.safe_load(fh) or {}


def _find_values_refs(obj, acc):
    if isinstance(obj, dict):
        for v in obj.values():
            _find_values_refs(v, acc)
    elif isinstance(obj, list):
        for v in obj:
            _find_values_refs(v, acc)
    elif isinstance(obj, str) and obj.startswith("$values/"):
        acc.add(obj[len("$values/"):])


def discover_clusters(root: Path):
    """Return (clusters, fixtures) from ArgoCD refs + gy-006 helm-cli special case."""
    chart_values = _load_yaml(root / "manifests/squid-rpardini/chart/values.yaml")
    found = {}
    fixtures = {}

    def add_values(rel, deployment, source_file):
        _base = Path(rel).name
        if _base not in CLUSTER_LABELS and not _base.startswith("values-"):
            return
        label = CLUSTER_LABELS.get(_base, _base.rsplit(".", 1)[0].replace("values-", "", 1))
        data = _load_yaml(root / "argocd/clusters/squid-rpardini" / _base)
        merged = deep_merge(chart_values, data)
        sw = _switch_from_values(merged)
        found[label] = {
            "name": label, "deployment": deployment, "values_source": rel,
            "source_file": source_file, "switches": sw,
        }

    # 1) appset cluster-values: inline values or valueFiles refs
    for cf in sorted((root / "argocd/cluster-values").glob("*.yaml")):
        doc = _load_yaml(cf)
        svc = ((doc.get("services") or {}).get("squid-rpardini") or {}) if isinstance(doc, dict) else {}
        if not svc:
            continue
        inline = svc.get("values") or {}
        if inline:
            label = CLUSTER_LABELS.get(cf.name, cf.name[:-5])
            merged = deep_merge(chart_values, inline)
            found[label] = {
                "name": label, "deployment": "argocd-inline",
                "values_source": "argocd/cluster-values/" + cf.name,
                "source_file": "argocd/cluster-values/" + cf.name,
                "switches": _switch_from_values(merged),
            }
        for vf in (svc.get("valueFiles") or []):
            vf = vf[len("$values/"):] if vf.startswith("$values/") else vf
            if "empty-placeholder" in vf:
                continue
            add_values(vf, "argocd-appset-values", "argocd/cluster-values/" + cf.name)

    # 2) leaf Applications
    for app in sorted((root / "argocd/clusters").glob("*/squid-rpardini.yaml")):
        doc = _load_yaml(app)
        refs = set()
        _find_values_refs(doc, refs)
        for ref in sorted(refs):
            if "empty-placeholder" in ref:
                continue
            add_values(ref, "argocd-leaf", str(app.relative_to(root)))

    # 3) gy-006 is helm CLI only (appset disables it with empty-placeholder)
    if "gy-006" not in found and (root / "argocd/clusters/squid-rpardini/values-006.yaml").exists():
        add_values("argocd/clusters/squid-rpardini/values-006.yaml", "helm-cli",
                   "argocd/clusters/squid-rpardini/values-006.yaml")

    # 4) unreferenced fixture values-wlcb-002.yaml: assert alignment with inline
    fixture_path = root / "argocd/clusters/squid-rpardini/values-wlcb-002.yaml"
    if fixture_path.exists():
        merged = deep_merge(chart_values, _load_yaml(fixture_path))
        fixtures["values-wlcb-002.yaml"] = {
            "switches": _switch_from_values(merged),
            "referenced": False,
            "note": "test fixture; compare with inline wlcb-002",
        }
        if "wlcb-002" in found and found["wlcb-002"]["switches"] != fixtures["values-wlcb-002.yaml"]["switches"]:
            raise RuntimeError(
                "values-wlcb-002.yaml fixture switches differ from inline wlcb-002; update fixture or extractor"
            )
    # 5) values files that exist but are not referenced are recorded only as fixtures
    for vf in sorted((root / "argocd/clusters/squid-rpardini").glob("values-*.yaml")):
        if vf.name == "values-wlcb-002.yaml":
            continue
        if not any(c["values_source"].endswith(vf.name) for c in found.values()):
            raise RuntimeError(
                f"values file {vf.name} is not referenced by any ArgoCD Application or gy-006 special case; "
                "extend discover_clusters()/CLUSTER_LABELS in extract.py. "
                "Do not silently ignore a cluster."
            )
    clusters = [found[k] for k in sorted(found)]
    if len(clusters) != EXPECTED_DISCOVERED:
        raise RuntimeError(
            f"discovered {len(clusters)} squid clusters, expected {EXPECTED_DISCOVERED}: "
            f"{[c['name'] for c in clusters]}. Update EXPECTED_DISCOVERED + CLUSTER_LABELS if topology changed."
        )
    return clusters, fixtures


def build_snapshot(root: Path, source_ref="feat/remove-rust-fallback", source_commit=None,
                   disabled_ref="main", disabled_commit="2e7d90b86"):
    _require()
    root = root.resolve()
    chart_dir = root / "manifests/squid-rpardini/chart"
    chart_meta = _load_yaml(chart_dir / "Chart.yaml")
    clusters, fixtures = discover_clusters(root)

    artifacts = {"squid": {}, "nginx": {}, "helper": {}}
    variants = []
    for sw in grid_switches():
        raw = _render(chart_dir, sw)
        squid = _normalize_squid(parse_squid(raw["squid_conf"]))
        squid_id = sem_hash(squid)
        artifacts["squid"].setdefault(squid_id, squid)
        nginx_id = None
        if sw["fallback"]:
            nginx = _normalize_nginx(parse_nginx(raw["nginx"]))
            nginx_id = sem_hash(nginx)
            artifacts["nginx"].setdefault(nginx_id, nginx)
        helper_id = None
        if squid["helper_loaded"]:
            hd = _helper_decisions(raw["helper"])
            helper_obj = {"values": hd}
            helper_id = sem_hash(helper_obj)
            artifacts["helper"].setdefault(helper_id, helper_obj)
        variants.append({
            "switches": sw, "key": switch_key(sw),
            "squid": squid_id, "nginx": nginx_id, "helper": helper_id,
        })

    by_key = {v["key"]: v for v in variants}
    for c in clusters:
        k = switch_key(c["switches"])
        if k not in by_key:
            raise RuntimeError(f"cluster {c['name']} switches {c['switches']} not in 80-combo grid")
        c["variant"] = k

    semantic = {
        "clusters": clusters,
        "variants": variants,
        "artifacts": artifacts,
        "fixtures": fixtures,
    }
    semantic_hash = sem_hash(semantic)

    source_files = {}
    for rel in SOURCE_FILES:
        p = root / rel
        if p.exists():
            source_files[rel] = hashlib.sha256(p.read_bytes()).hexdigest()
    for c in clusters:
        for rel in {c["source_file"], c["values_source"]}:
            p = root / rel
            if p.exists() and rel not in source_files:
                source_files[rel] = hashlib.sha256(p.read_bytes()).hexdigest()
    for cf in sorted((root / "argocd/cluster-values").glob("*.yaml")):
        rel = "argocd/cluster-values/" + cf.name
        if rel not in source_files and str(cf) and any(
            c["source_file"] == rel for c in clusters
        ):
            source_files[rel] = hashlib.sha256(cf.read_bytes()).hexdigest()

    if not source_commit:
        try:
            source_commit = subprocess.check_output(
                ["git", "-C", str(root), "rev-parse", "HEAD"], text=True, stderr=subprocess.DEVNULL
            ).strip()
        except Exception:
            source_commit = "unknown (provide --source-commit; archive rendering has no .git)"
    helm_version = _helm_version()
    provenance = {
        "source_repo": "opensourceways/ascend-ci-deployment",
        "source_ref": source_ref,
        "source_commit": source_commit,
        "baseline": "PR #3654 enabled baseline (fallback on; rust/crates removed; 2+1 inputs)",
        "disabled_baseline": {
            "ref": disabled_ref, "commit": disabled_commit,
            "note": "origin/main after #3656 (17 cluster configs fallback disabled); covered by fallback=false variants",
        },
        "refresh_policy": "PR #3654 merge -> re-extract from main and update source_ref/source_commit",
        "chart_version": str(chart_meta.get("version", "unknown")),
        "helm_version": helm_version,
        "generated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "render_command": "python3 test-squid/fallback-model/extract.py --deployment-root <ascend-ci-deployment-root>",
        "source_files": {k: source_files[k] for k in sorted(source_files)},
        "sanitization": "derived facts only; raw configs/comments omitted; internal git-cdn/gh-proxy targets replaced by placeholders",
    }
    snap = {
        "schema": 1,
        "semantic_hash": semantic_hash,
        "provenance": provenance,
        **semantic,
    }
    return snap


def semantic_diff(old, new):
    a = {k: old.get(k) for k in ("clusters", "variants", "artifacts", "fixtures")}
    b = {k: new.get(k) for k in ("clusters", "variants", "artifacts", "fixtures")}
    if canonical(a) == canonical(b):
        return ["semantic diff: none (only provenance may have changed)"]
    la = json.dumps(a, sort_keys=True, indent=2, ensure_ascii=False).splitlines()
    lb = json.dumps(b, sort_keys=True, indent=2, ensure_ascii=False).splitlines()
    diff = list(difflib.unified_diff(la, lb, fromfile="existing", tofile="new", lineterm=""))
    return ["semantic diff: %d changed lines" % len(diff)] + diff[:200]


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--deployment-root", required=True,
                   help="path to an ascend-ci-deployment checkout or git-archive tree")
    p.add_argument("--out", default=str(Path(__file__).resolve().parent / "facts" / "snapshot.json"))
    p.add_argument("--source-ref", default="feat/remove-rust-fallback")
    p.add_argument("--source-commit", default=None)
    p.add_argument("--disabled-ref", default="main")
    p.add_argument("--disabled-commit", default="2e7d90b86")
    p.add_argument("--semantic-diff", action="store_true",
                   help="print a unified diff of semantic facts against existing --out")
    p.add_argument("--dry-run", action="store_true")
    args = p.parse_args(argv)

    snap = build_snapshot(Path(args.deployment_root), args.source_ref, args.source_commit,
                          args.disabled_ref, args.disabled_commit)
    old = None
    out_path = Path(args.out)
    if out_path.exists():
        try:
            old = json.loads(out_path.read_text(encoding="utf-8"))
        except Exception:
            old = None
    if args.semantic_diff:
        if old is None:
            print("semantic diff: no existing snapshot")
        else:
            for line in semantic_diff(old, snap):
                print(line)
    if not args.dry_run:
        out_path.parent.mkdir(parents=True, exist_ok=True)
        # Compact canonical JSON: semantic changes are reviewed via --semantic-diff; this
        # avoids line-level churn from provenance/timestamps in the committed snapshot.
        out_path.write_text(json.dumps(snap, sort_keys=True, ensure_ascii=False,
                                       separators=(",", ":")) + "\n",
                            encoding="utf-8")
    counts = {k: len(v) for k, v in snap["artifacts"].items()}
    print(f"source={snap['provenance']['source_ref']}@{snap['provenance']['source_commit']} "
          f"chart={snap['provenance']['chart_version']} clusters={len(snap['clusters'])} "
          f"variants={len(snap['variants'])} artifacts={counts} semantic_hash={snap['semantic_hash']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
