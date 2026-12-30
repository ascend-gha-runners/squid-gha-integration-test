"""Mutation suite: deliberately corrupt facts and assert the checker catches it."""
from __future__ import annotations

import copy

from . import corpus
from .invariants import run_checks


def _first_variant(facts, **pred):
    for v in facts["variants"]:
        sw = v["switches"]
        if all(sw.get(k) == val for k, val in pred.items()):
            return v
    raise RuntimeError(f"no variant matching {pred}")


def _nginx(facts, v):
    return facts["artifacts"]["nginx"][v["nginx"]]


def _squid(facts, v):
    return facts["artifacts"]["squid"][v["squid"]]


def _helper(facts, v):
    return facts["artifacts"]["helper"][v["helper"]]["values"]


def _find_loc(server, pattern_prefix):
    for loc in server["locations"]:
        if loc.get("kind") in ("regex", "prefix", "exact") and (loc.get("pattern") or "").startswith(pattern_prefix):
            return loc
    raise RuntimeError(f"location {pattern_prefix} not found")


def m_delete_tier(facts):
    v = _first_variant(facts, fallback=True, profile="domestic", hw=False, mirror=True, gitCdn=True)
    nginx = _nginx(facts, v)
    server = next(s for s in nginx["servers"] if s["name"] == ["download.pytorch.org"])
    loc = _find_loc(server, "^/whl/cpu/(.*/)?$")
    loc["error_pages"] = [e for e in loc["error_pages"] if "fallback" not in e["target"]]
    return facts


def m_delete_code(facts):
    v = _first_variant(facts, fallback=True, profile="domestic", hw=False)
    nginx = _nginx(facts, v)
    for s in nginx["servers"]:
        for loc in s["locations"]:
            for ep in loc["error_pages"]:
                if ep.get("code_set") == "pytorch":
                    ep.pop("code_set", None)
                    ep["codes"] = ["502", "504"]
                    return facts
    raise RuntimeError("no error_page with pytorch code_set")


def m_swap_tier_target(facts):
    v = _first_variant(facts, fallback=True, profile="domestic", hw=False)
    nginx = _nginx(facts, v)
    server = next(s for s in nginx["servers"] if s["name"] == ["download.pytorch.org"])
    loc = _find_loc(server, "^/whl/cpu/(.*/)?$")
    for pair in loc["sets"]:
        if pair[0] == "$target" and "mirror.sjtu.edu.cn" in pair[1]:
            pair[1] = pair[1].replace("mirror.sjtu.edu.cn/pytorch-wheels/", "download-r2.pytorch.org/whl/")
            return facts
    raise RuntimeError("no mirror target in sets")


def m_delete_whitelist_host(facts):
    v = _first_variant(facts, fallback=True, profile="domestic", hw=False)
    nginx = _nginx(facts, v)
    changed = False
    for s in nginx["servers"]:
        for loc in s["locations"]:
            ir = loc.get("if_return")
            if ir and "regex" in ir["cond"] and "ftp\\.sjtu\\.edu\\.cn|" in ir["cond"]["regex"]:
                ir["cond"]["regex"] = ir["cond"]["regex"].replace("ftp\\.sjtu\\.edu\\.cn|", "")
                changed = True
    if not changed:
        raise RuntimeError("whitelist host not found")
    return facts


def m_delete_accept_encoding(facts):
    v = _first_variant(facts, fallback=True, profile="domestic", hw=False)
    nginx = _nginx(facts, v)
    changed = False
    for s in nginx["servers"]:
        for loc in s["locations"]:
            if loc.get("sub_filters"):
                loc["accept_encoding_empty"] = False
                changed = True
    if not changed:
        raise RuntimeError("no location with sub_filter")
    return facts


def m_reorder_refresh(facts):
    v = _first_variant(facts, fallback=True, profile="domestic", hw=False)
    squid = _squid(facts, v)
    pats = squid["cache"]["refresh_patterns"]
    idx = next(i for i, p in enumerate(pats) if p["regex"] == ".")
    pats.insert(0, pats.pop(idx))
    return facts


def m_delete_acl_path(facts):
    v = _first_variant(facts, fallback=True, profile="domestic", hw=False)
    squid = _squid(facts, v)
    before = len(squid["cache_peer_access"])
    squid["cache_peer_access"] = [
        r for r in squid["cache_peer_access"]
        if not any(a["name"] == "fallback_pytorch_sjtu_paths" for a in r["acls"])
    ]
    if len(squid["cache_peer_access"]) == before:
        raise RuntimeError("no rule with fallback_pytorch_sjtu_paths")
    return facts


def m_corrupt_companion(facts):
    v = _first_variant(facts, fallback=True, profile="domestic", hw=False)
    nginx = _nginx(facts, v)
    changed = False
    for s in nginx["servers"]:
        if s["name"] == ["download.pytorch.org"]:
            s["sub_filter_types"] = list(s.get("sub_filter_types") or ["text/html"]) + ["binary/octet-stream"]
            s["sub_filters"].append(["Metadata-Version", "X-Corrupt"])
            for loc in s["locations"]:
                if not loc.get("sub_filters"):
                    loc["sub_filters"] = list(s["sub_filters"])
                else:
                    loc["sub_filters"].append(["Metadata-Version", "X-Corrupt"])
                if not loc.get("sub_filter_types"):
                    loc["sub_filter_types"] = list(s["sub_filter_types"])
                else:
                    loc["sub_filter_types"] = list(loc["sub_filter_types"]) + ["binary/octet-stream"]
            changed = True
    if not changed:
        raise RuntimeError("DPO server not found")
    return facts


def m_helper_pytorch_suppression(facts):
    v = _first_variant(facts, fallback=True, profile="domestic", hw=False, mirror=True)
    values = _helper(facts, v)
    url = corpus.CLASS_BY_ID["dpo_index"][0]
    values[corpus.HELPER_INDEX[url]] = {"a": "rewrite", "host": "mirror.sjtu.edu.cn",
                                        "path": "/pytorch-wheels/cpu/"}
    return facts


def m_delete_third_input(facts):
    v = _first_variant(facts, fallback=True, profile="hk", hw=True)
    nginx = _nginx(facts, v)
    before = len(nginx["servers"])
    nginx["servers"] = [s for s in nginx["servers"] if s["name"] != ["mirrors.huaweicloud.com"]]
    if len(nginx["servers"]) == before:
        raise RuntimeError("third input server not found")
    return facts


def m_delete_cluster(facts):
    facts["clusters"] = [c for c in facts["clusters"] if c["name"] != "gy-006"]
    return facts


def m_unknown_server(facts):
    v = _first_variant(facts, fallback=True, profile="domestic", hw=False)
    nginx = _nginx(facts, v)
    nginx["servers"][0]["name"].append("evil.example")
    return facts


def m_delete_pip_metadata(facts):
    v = _first_variant(facts, fallback=True, profile="domestic", hw=False)
    squid = _squid(facts, v)
    before = len(squid["cache"]["cache_deny"])
    squid["cache"]["cache_deny"] = [
        rule for rule in squid["cache"]["cache_deny"]
        if not any(a["name"] == "pip_metadata" for a in rule)
    ]
    if len(squid["cache"]["cache_deny"]) == before:
        raise RuntimeError("no pip_metadata deny rule")
    return facts


MUTATIONS = [
    ("delete_tier", m_delete_tier, ["I-F1", "I-F2"]),
    ("delete_code", m_delete_code, ["I-F3", "I-F4"]),
    ("swap_tier_order", m_swap_tier_target, ["I-F1"]),
    ("delete_whitelist_host", m_delete_whitelist_host, ["I-T1"]),
    ("delete_accept_encoding", m_delete_accept_encoding, ["I-C1"]),
    ("reorder_refresh", m_reorder_refresh, ["I-K1"]),
    ("delete_acl_path", m_delete_acl_path, ["I-R1", "I-R2"]),
    ("corrupt_companion", m_corrupt_companion, ["I-C2", "I-C1"]),
    ("helper_pytorch_suppression", m_helper_pytorch_suppression, ["I-H1", "I-R1"]),
    ("delete_third_input", m_delete_third_input, ["I-S1"]),
    ("delete_cluster", m_delete_cluster, ["I-S1"]),
    ("unknown_server", m_unknown_server, ["I-N1"]),
    ("delete_pip_metadata", m_delete_pip_metadata, ["I-K1"]),
]


def run_mutations(facts, declared):
    results = []
    for name, fn, expected in MUTATIONS:
        mutated = fn(copy.deepcopy(facts))
        res = run_checks(mutated, declared)
        ids = sorted({f["id"] for f in res["failures"]})
        detected = any(e in ids for e in expected)
        results.append({"name": name, "expected": expected, "observed": ids, "detected": detected})
    return results
