"""Invariant checks, exhaustive matrices and residual accounting (stdlib only)."""
from __future__ import annotations

import json
import re
from collections import defaultdict
from urllib.parse import urlsplit

from . import corpus
from .simulator import MAX_INTERNAL_REDIRECTS, Outcome, Scenario, simulate
from .squid import cache_decision, never_direct, select_peer

HW_CLASSES = {"hw_simple", "hw_uppercase_simple", "hw_packages_object", "hw_packages_metadata"}
BASE_CHAIN_CLASSES = [
    c for c in [
        "dpo_index", "dpo_pkg_index", "dpo_index_query", "dpo_pytorch_wheels_index",
        "dpo_pytorch_wheels_torch", "dpo_canonical_wheel", "dpo_pytorch_wheels_wheel",
        "mirror_pytorch_index", "mirror_pytorch_torch", "mirror_pytorch_wheel",
        "mirror_index_query", "dpo_whl_cu128_wheel", "dpo_wheel_metadata",
        "dpo_pypi_packages_object", "dpo_pypi_packages_metadata",
        "mirror_pypi_packages", "mirror_pypi_packages_metadata",
    ]
]
ALL_CHAIN_CLASSES = BASE_CHAIN_CLASSES + sorted(HW_CLASSES)
CONTROL_CLASSES = [
    c for c in corpus.CLASS_BY_ID
    if c not in ALL_CHAIN_CLASSES and c not in {
        "dpo_whl_cpu_no_slash", "dpo_uppercase", "dpo_other", "mirror_no_slash",
        "mirror_uppercase", "mirror_root", "hw_other_openeuler", "hw_other_rustup",
        "dpo_passthrough_endpoint",
    }
]
NON_FOLLOW_STATUSES = [
    "200", "206", "400", "401", "403", "404", "418", "429", "499",
    "500", "501", "502", "503", "504", "599",
]


def _split_url(url):
    p = urlsplit(url)
    return p.hostname or "", p.path or "/", p.query


def _helper_decisions(facts, v):
    if not v.get("helper"):
        return None
    values = facts["artifacts"]["helper"][v["helper"]].get("values")
    if values is None or len(values) != len(corpus.HELPER_URLS):
        raise SystemExit("helper facts are not aligned to corpus.HELPER_URLS; rerun extract.py")
    return {url: values[i] for i, url in enumerate(corpus.HELPER_URLS)}


def _route_info(facts, v, cid, method="GET"):
    url = corpus.CLASS_BY_ID[cid][0]
    host, path, query = _split_url(url)
    hd = _helper_decisions(facts, v)
    dec = hd[url] if hd is not None else {"a": "OK"}
    if dec["a"] == "rewrite":
        ehost = dec["host"]
        epath = dec["path"]
        equery = epath.split("?", 1)[1] if "?" in epath else ""
        epath = epath.split("?", 1)[0]
    else:
        ehost, epath, equery = host, path, query
    squid = facts["artifacts"]["squid"][v["squid"]]
    selected, why = select_peer(squid, ehost, epath, equery, method)
    nd = never_direct(squid, ehost, epath, equery, method)
    return {"dec": dec, "eff_host": ehost, "eff_path": epath, "eff_query": equery,
            "peer": selected, "why": why, "never_direct": nd}


def _chain_of(facts, v, cid):
    """All-fail scenario: returns host sequence attempted (fallback tiers)."""
    sc = Scenario(default=Outcome(status="503"))
    r = simulate(facts, v, cid, scenario=sc)
    return [a["host"] for a in r.get("attempts", [])], r


def _chain_key_for(declared, v, cid):
    spec = declared["class_to_chain"].get(cid)
    if spec is None:
        return None
    if isinstance(spec, dict):
        return spec["wheel_on" if v["switches"]["pytorchWheel"] else "wheel_off"]
    return spec


def _expected_chain(declared, v, cid):
    key = _chain_key_for(declared, v, cid)
    if key is None:
        return None, None
    return key, declared["chains"][key][v["switches"]["profile"]]


def _expected_peer(declared, v, cid):
    if cid in declared["inputs"].get("special_endpoint_classes", []):
        return bool(v["switches"]["fallback"])
    if cid in HW_CLASSES:
        return bool(v["switches"]["fallback"] and v["switches"]["hw"])
    if not v["switches"]["fallback"]:
        return False
    return cid in BASE_CHAIN_CLASSES or cid in declared["inputs"]["pass_through_classes"]


def _bad_links(body, canonical_hosts):
    links = re.findall(r'href="https?://([^/"#]+)', body or "")
    out = []
    for h in links:
        if h not in canonical_hosts and h not in corpus.EXTERNAL_LINK_HOSTS:
            out.append(h)
    return sorted(set(out))


def run_checks(facts, declared, strict_residuals=False):
    F = []

    def fail(fid, detail):
        F.append({"id": fid, "detail": detail})

    residuals = defaultdict(list)

    def resid(rid, detail):
        residuals[rid].append(detail)

    counts = defaultdict(int)
    variants = facts["variants"]
    # sanity: switches must be present
    for v in variants:
        if "switches" not in v:
            raise SystemExit("facts snapshot lacks variant.switches; rerun extract.py")
    fallback_on = [v for v in variants if v["switches"]["fallback"]]
    fallback_off = [v for v in variants if not v["switches"]["fallback"]]
    canonical_hosts = declared["sub_filter"]["canonical_hosts"]
    sub_rules_declared = [tuple(x) for x in declared["sub_filter"]["rules"]]

    # ---------------- I-S1 switch grid + clusters ----------------
    counts["variants"] = len(variants)
    counts["fallback_on"] = len(fallback_on)
    counts["fallback_off"] = len(fallback_off)
    if len(variants) != declared["switch_grid"]["variants"]:
        fail("I-S1", f"variant count {len(variants)} != {declared['switch_grid']['variants']}")
    if len(fallback_on) != declared["switch_grid"]["fallback_on"]:
        fail("I-S1", f"fallback_on {len(fallback_on)} != {declared['switch_grid']['fallback_on']}")
    if len(fallback_off) != declared["switch_grid"]["fallback_off"]:
        fail("I-S1", f"fallback_off {len(fallback_off)} != {declared['switch_grid']['fallback_off']}")
    keys = [v["key"] for v in variants]
    if len(set(keys)) != len(keys):
        fail("I-S1", "duplicate switch keys in variants")
    clusters = {c["name"]: c for c in facts["clusters"]}
    exp_clusters = declared["clusters"]["expected"]
    counts["clusters"] = len(clusters)
    if len(clusters) != declared["clusters"]["expected_count"]:
        fail("I-S1", f"cluster count {len(clusters)} != declared {declared['clusters']['expected_count']}")
    if set(clusters) != set(exp_clusters):
        fail("I-S1", f"cluster names differ: missing={sorted(set(exp_clusters)-set(clusters))} extra={sorted(set(clusters)-set(exp_clusters))}")
    for name, exp in exp_clusters.items():
        got = clusters.get(name, {}).get("switches")
        if got != exp:
            fail("I-S1", f"cluster {name} switches {got} != declared {exp}")
    fixture = (facts.get("fixtures") or {}).get("values-wlcb-002.yaml")
    if fixture and fixture.get("switches") != clusters.get("wlcb-002", {}).get("switches"):
        fail("I-S1", "values-wlcb-002.yaml fixture switches differ from inline wlcb-002")

    # ---------------- I-R2 ACL minimality + I-R1 routing ----------------
    for v in variants:
        sw = v["switches"]
        squid = facts["artifacts"]["squid"][v["squid"]]
        nginx = facts["artifacts"]["nginx"][v["nginx"]] if v.get("nginx") else None
        if sw["fallback"]:
            if not nginx:
                fail("I-S1", f"fallback enabled variant without nginx: {sw}")
            if not squid.get("cache_peer"):
                fail("I-R2", f"fallback enabled but no fallback cache_peer: {sw}")
            allow_rules = [r for r in squid["cache_peer_access"] if r["action"] == "allow"]
            if not allow_rules:
                fail("I-R2", f"no cache_peer_access allow rules: {sw}")
            if not any(r["action"] == "deny" and [a["name"] for a in r["acls"]] == ["all"] for r in squid["cache_peer_access"]):
                fail("I-R2", f"missing final deny all: {sw}")
            if not any(r["action"] == "deny" and any(a["name"] == "CONNECT" for a in r["acls"]) for r in squid["cache_peer_access"]):
                fail("I-R2", f"missing CONNECT deny: {sw}")
            # allowed domains/paths from allow rules
            allow_acls = []
            for r in allow_rules:
                allow_acls.extend(a["name"] for a in r["acls"])
            domains = set()
            regexes = set()
            for aname in allow_acls:
                d = squid["acl_defs"].get(aname)
                if d is None:
                    fail("I-R2", f"allow rule references unknown ACL {aname}: {sw}")
                elif d["type"] == "dstdomain":
                    domains.update(x.lower() for x in d["domains"])
                elif d["type"] == "urlpath_regex":
                    regexes.update(d["regexes"])
                elif d["type"] == "method":
                    if aname != "fallback_methods" or d["methods"] != ["GET", "HEAD"]:
                        fail("I-R2", f"unexpected method ACL {aname}: {d} in {sw}")
            exp_domains = {"download.pytorch.org", "mirror.sjtu.edu.cn"}
            if sw["hw"]:
                exp_domains.add("mirrors.huaweicloud.com")
            if domains != exp_domains:
                fail("I-R2", f"fallback ACL domains {sorted(domains)} != {sorted(exp_domains)} in {sw}")
            for h in declared["inputs"]["forbidden_acl_hosts"]:
                for dname in domains:
                    if h == dname or dname.endswith("." + h):
                        fail("I-R2", f"forbidden host {h} in fallback ACL domain {dname} in {sw}")
            exp_regexes = set(declared["inputs"]["path_acl_patterns"])
            if not sw["hw"]:
                exp_regexes = {r for r in exp_regexes if "repository/pypi" not in r}
            if regexes != exp_regexes:
                fail("I-R2", f"fallback path ACL regexes {sorted(regexes)} != {sorted(exp_regexes)} in {sw}")
            # r1: expected peer + methods
            for cid in corpus.CLASS_BY_ID:
                exp_get = _expected_peer(declared, v, cid)
                ri = _route_info(facts, v, cid, "GET")
                if ri["peer"] != exp_get:
                    fail("I-R1", f"{cid} GET peer={ri['peer']} expected={exp_get} switches={sw}")
                counts["routing_checks"] += 1
                if exp_get and ri["dec"]["a"] != "OK":
                    fail("I-R1", f"fallback input {cid} rewritten by helper: {ri['dec']} switches={sw}")
                if exp_get:
                    for m in ("HEAD",):
                        rm = _route_info(facts, v, cid, m)
                        if not rm["peer"]:
                            fail("I-R1", f"{cid} {m} not routed to fallback peer switches={sw}")
                    for m in ("POST", "CONNECT"):
                        rm = _route_info(facts, v, cid, m)
                        if rm["peer"]:
                            fail("I-R1", f"{cid} {m} incorrectly routed to fallback peer switches={sw}")
                    if not ri["never_direct"]:
                        fail("I-R1", f"{cid} fallback input not never_direct switches={sw}")
                # helper rewrites must never land in fallback ACL
                if ri["dec"]["a"] == "rewrite":
                    th, tp = ri["dec"]["host"], ri["dec"]["path"]
                    if th.startswith("<"):
                        continue
                    sel, _ = select_peer(squid, th, tp.split("?", 1)[0], tp.split("?", 1)[1] if "?" in tp else "", "GET")
                    if sel:
                        fail("I-R1", f"helper rewrite target {th}{tp} enters fallback peer ({cid}, {sw})")
        else:
            if nginx is not None:
                fail("I-S1", f"fallback disabled but nginx variant present: {sw}")
            if squid.get("cache_peer") or squid.get("cache_peer_access"):
                fail("I-R2", f"fallback disabled but peer/ACL present: {sw}")
            for cid in corpus.CLASS_BY_ID:
                ri = _route_info(facts, v, cid, "GET")
                if ri["peer"]:
                    fail("I-R1", f"fallback disabled but {cid} routed to peer: {sw}")
                counts["routing_checks"] += 1

    # ---------------- I-N1 dispatch / edge pass-through / servers ----------------
    allowed_servers = set(canonical_hosts)
    for v in fallback_on:
        sw = v["switches"]
        nginx = facts["artifacts"]["nginx"][v["nginx"]]
        names = {n for s in nginx["servers"] for n in s["name"]}
        if not names <= allowed_servers:
            fail("I-N1", f"unexpected nginx server_name {sorted(names - allowed_servers)} in {sw}")
        if sw["hw"] and "mirrors.huaweicloud.com" not in names:
            fail("I-S1", f"third input enabled but mirrors.huaweicloud.com server missing in {sw}")
        if not sw["hw"] and "mirrors.huaweicloud.com" in names:
            fail("I-S1", f"third input disabled but mirrors.huaweicloud.com server present in {sw}")
        peer_pass = []
        endpoint_seen = False
        for cid in corpus.CLASS_BY_ID:
            if not _expected_peer(declared, v, cid):
                continue
            r = simulate(facts, v, cid)
            if r.get("server_default"):
                fail("I-N1", f"peer-routed {cid} fell to default server in {sw}")
            if r.get("location") == "/" and cid not in declared["inputs"]["pass_through_classes"] and _chain_key_for(declared, v, cid) is not None:
                # e.g. dpo_wheel_metadata is intentionally location /; tracked via residual, not pass-through failure
                resid("R-N1-ACL-NGINX-CASE-BOUNDARY", f"{cid} -> location / ({sw['profile']}, hw={sw['hw']}, wheel={sw['pytorchWheel']})")
            if cid in declared["inputs"]["pass_through_classes"]:
                if r.get("location") != "/":
                    fail("I-N1", f"pass-through class {cid} unexpectedly matched location {r.get('location')} in {sw}")
                peer_pass.append(cid)
            if cid in declared["inputs"].get("special_endpoint_classes", []):
                endpoint_seen = True
                if r.get("location") != "/__passthrough":
                    fail("I-N1", f"internal passthrough endpoint matched location {r.get('location')} in {sw}")
                if r.get("final_status") != "302":
                    fail("I-N1", f"internal passthrough endpoint status={r.get('final_status')} expected=302 in {sw}")
                resid("R-N1-INTERNAL-PASSTHROUGH-ENDPOINT", f"client can request /__passthrough on fallback ACL; exact location returns 302 with empty Location ({sw['profile']})")
        if declared["inputs"].get("special_endpoint_classes") and not endpoint_seen:
            fail("I-N1", f"internal passthrough endpoint not peer-routed in {sw}")
        if sorted(peer_pass) != sorted(declared["inputs"]["pass_through_classes"]):
            fail("I-N1", f"peer pass-through set {sorted(peer_pass)} != declared {sorted(declared['inputs']['pass_through_classes'])} in {sw}")
    # R-N1 residual is expected for mirror case/no-slash classes (ACL -i vs nginx ~)

    # ---------------- I-F1 chains, I-F2 2^n failures, I-F3/F4 status matrix ----------------
    for v in fallback_on:
        sw = v["switches"]
        profile = sw["profile"]
        for cid in ALL_CHAIN_CLASSES:
            if cid in HW_CLASSES and not sw["hw"]:
                continue
            key, exp_chain = _expected_chain(declared, v, cid)
            if key is None:
                fail("I-F1", f"class {cid} missing class_to_chain in declared")
                continue
            got_chain, _ = _chain_of(facts, v, cid)
            if got_chain != exp_chain:
                fail("I-F1", f"{cid} chain {got_chain} != declared {exp_chain} (profile={profile}, hw={sw['hw']}, wheel={sw['pytorchWheel']})")
            counts["chain_checks"] += 1
            n = len(exp_chain)
            # F2: all 2^n failure/success masks
            for mask in range(1 << n):
                per = {}
                for i, h in enumerate(exp_chain):
                    per[h] = Outcome(status="503" if (mask >> i) & 1 else "200")
                r = simulate(facts, v, cid, scenario=Scenario(per_host=per))
                attempts = [a["host"] for a in r.get("attempts", [])]
                if mask == (1 << n) - 1:
                    exp_attempts = list(exp_chain)
                    exp_status = "503"
                else:
                    first_ok = next(i for i in range(n) if not (mask >> i) & 1)
                    exp_attempts = list(exp_chain[:first_ok + 1])
                    exp_status = "200"
                if attempts != exp_attempts:
                    fail("I-F2", f"{cid} mask={mask:0{n}b} attempts={attempts} expected={exp_attempts} ({profile},hw={sw['hw']},wheel={sw['pytorchWheel']})")
                if r.get("final_status") != exp_status:
                    fail("I-F2", f"{cid} mask={mask:0{n}b} final={r.get('final_status')} expected={exp_status}")
                counts["failure_masks"] += 1
                counts[f"mask_chain_{len(exp_chain)}_{key}"] += 1
            # F3/F4 status matrix on primary edge (non-follow statuses)
            codeset_name = declared["chain_codeset"][key]
            trigger = set(declared["code_sets"][codeset_name])
            primary = exp_chain[0]
            for st in NON_FOLLOW_STATUSES:
                per = {h: Outcome(status="200") for h in exp_chain}
                per[primary] = Outcome(status=st)
                r = simulate(facts, v, cid, scenario=Scenario(per_host=per))
                attempts = [a["host"] for a in r.get("attempts", [])]
                should_fallback = (st in trigger) and n > 1 and st not in declared["code_sets"]["follow"]
                if should_fallback:
                    exp_attempts = list(exp_chain[:2])
                    exp_final = "200"
                else:
                    exp_attempts = [primary]
                    exp_final = st if st not in ("200", "206") else st
                # success 200/206 from primary is terminal
                if attempts != exp_attempts:
                    fail("I-F3" if st not in ("404", "403") else "I-F4",
                         f"{cid} primary status={st} attempts={attempts} expected={exp_attempts} (codeset={codeset_name}, {profile})")
                if r.get("final_status") != exp_final:
                    fail("I-F3" if st not in ("404", "403") else "I-F4",
                         f"{cid} primary status={st} final={r.get('final_status')} expected={exp_final} (codeset={codeset_name}, {profile})")
                counts["status_matrix"] += 1
                if st in ("404", "403") and codeset_name == "pytorch" and len(attempts) != 1:
                    fail("I-F4", f"PyTorch {cid} status={st} must pass through, got attempts={attempts}")
                if st in ("418", "499") and len(attempts) != 1:
                    fail("I-F4", f"{cid} status={st} must not fallback, got attempts={attempts}")

    # ---------------- code sets static validation ----------------
    seen_codesets = set()
    allowed_codesets = {
        "mirror": set(declared["code_sets"]["mirror"]),
        "pytorch": set(declared["code_sets"]["pytorch"]),
        "follow": set(declared["code_sets"]["follow"]),
    }
    for cname, cval in allowed_codesets.items():
        if cval != corpus.CODE_SET_MAP[cname]:
            fail("I-F3", f"declared code_set {cname} differs from model constants")
    for v in fallback_on:
        nginx = facts["artifacts"]["nginx"][v["nginx"]]
        for s in nginx["servers"]:
            locs = s["locations"]
            for loc in locs:
                for ep in loc["error_pages"]:
                    if "code_set" not in ep:
                        fail("I-F3", f"error_page is not normalized to a declared code_set (unexpected codes {ep.get('codes')!r}, target={ep['target']}) in {v['switches']}")
                        continue
                    cname = ep["code_set"]
                    if cname not in allowed_codesets:
                        fail("I-F3", f"error_page uses unknown code_set {cname!r} target={ep['target']} in {v['switches']}")
                    else:
                        seen_codesets.add(cname)
                # every error_page target must exist
                for ep in loc["error_pages"]:
                    if not any(x["kind"] == "named" and x["name"] == ep["target"] for l2 in locs for x in [l2]):
                        fail("I-N1", f"error_page target {ep['target']} missing in {s['name']} in {v['switches']}")
    if seen_codesets != {"mirror", "pytorch", "follow"}:
        fail("I-F3", f"code set coverage incomplete: {sorted(seen_codesets)}")
    counts["code_sets_seen"] = sorted(seen_codesets)

    # ---------------- I-T1 follow whitelist, I-T2 loops ----------------
    req_hosts = declared["follow"]["required_hosts"]
    req_groups = declared["follow"]["required_groups"]
    outside = declared["follow"]["outside_targets"]
    follow_seen = 0
    for v in fallback_on:
        sw = v["switches"]
        profile = sw["profile"]
        for gname, classes in req_groups.items():
            for cid in classes:
                if cid in HW_CLASSES and not sw["hw"]:
                    continue
                # primary host from chain
                chain, _ = _chain_of(facts, v, cid)
                if not chain:
                    continue
                primary = chain[0]
                # required whitelisted targets must be followed
                for target in req_hosts[gname][profile]:
                    th = urlsplit(target).hostname
                    per = {primary: Outcome(status="302", location=target),
                           (th or ""): Outcome(status="200")}
                    r = simulate(facts, v, cid, scenario=Scenario(per_host=per))
                    attempts = [a["host"] for a in r.get("attempts", [])]
                    if not (r.get("final_status") == "200" and not r.get("client_location") and th in attempts):
                        fail("I-T1", f"{cid} required follow {target} not followed: status={r.get('final_status')} loc={r.get('client_location')} attempts={attempts} ({profile})")
                    counts["follow_required"] += 1
                # outside targets must not be followed internally
                for target in outside:
                    per = {primary: Outcome(status="302", location=target)}
                    r = simulate(facts, v, cid, scenario=Scenario(per_host=per))
                    attempts = [a["host"] for a in r.get("attempts", [])]
                    if len(attempts) != 1 or r.get("final_status") != "302" or r.get("client_location") != target:
                        fail("I-T1", f"{cid} outside redirect {target!r} was followed/rewritten: status={r.get('final_status')} loc={r.get('client_location')} attempts={attempts}")
                    resid("R-T1-OUTSIDE-3XX-PASSTHROUGH", f"{cid} outside={target}")
                    counts["follow_outside"] += 1
        # terminal 3xx for non-follow chain classes (primary location has no 3xx mapping)
        for cid in ALL_CHAIN_CLASSES:
            if cid in HW_CLASSES and not sw["hw"]:
                continue
            if cid in [c for cls in req_groups.values() for c in cls]:
                continue
            chain, _ = _chain_of(facts, v, cid)
            if not chain:
                continue
            target = corpus.WHITELIST_TARGETS[profile][0]
            r = simulate(facts, v, cid, scenario=Scenario(per_host={chain[0]: Outcome(status="302", location=target)}))
            if r.get("final_status") == "302":
                resid("R-T1-TERMINAL-3XX-PASSTHROUGH", f"{cid} 302 passthrough ({profile}, wheel={sw['pytorchWheel']})")
                counts["terminal_3xx"] += 1
            elif r.get("final_status") != "200":
                fail("I-T1", f"terminal {cid} unexpected 3xx result {r.get('final_status')}")

    # loops: for each representative follow class/profile, self-loop must hit nginx 10-hop 500
    loop_classes = ["dpo_index", "mirror_pytorch_index", "dpo_pypi_packages_object"]
    for v in fallback_on:
        if v["switches"]["hw"]:
            continue  # run loop check once per profile on non-hw variant; hk third input follows same helper
        profile = v["switches"]["profile"]
        if profile == "hk" and not v["switches"]["hw"]:
            pass
        for cid in loop_classes:
            if cid == "dpo_pypi_packages_object":
                # hw not required; works both profiles
                pass
            chain, _ = _chain_of(facts, v, cid)
            if not chain:
                continue
            loop_target = "https://ftp.sjtu.edu.cn/pytorch-wheels/cpu/x.whl"
            per = {
                chain[0]: Outcome(status="302", location=loop_target),
                "ftp.sjtu.edu.cn": Outcome(status="302", location=loop_target),
            }
            r = simulate(facts, v, cid, scenario=Scenario(per_host=per))
            if r.get("final_status") != "500" or "loop_bounded_500" not in r.get("flags", []):
                fail("I-T2", f"self-loop {cid} profile={profile} expected bounded 500, got status={r.get('final_status')} flags={r.get('flags')}")
            resid("R-T2-FOLLOW-NO-HOP-LIMIT", f"{cid} loop->500 after <= {MAX_INTERNAL_REDIRECTS} internal redirects ({profile})")
            counts["loop_checks"] += 1
        break  # one variant per profile is representative; chains identical across mirror/idx/git switches

    # ---------------- I-T3 cache key stability ----------------
    for v in fallback_on:
        sw = v["switches"]
        for cid in corpus.CLASS_BY_ID:
            url = corpus.CLASS_BY_ID[cid][0]
            if _expected_peer(declared, v, cid):
                r = simulate(facts, v, cid)
                if r.get("cache_key") != url:
                    fail("I-T3", f"fallback {cid} cache_key={r.get('cache_key')} != original {url} switches={sw}")
                counts["cache_key_checks"] += 1
            else:
                hd = _helper_decisions(facts, v)
                dec = hd[url] if hd is not None else {"a": "OK"}
                if dec.get("a") == "rewrite":
                    exp = "https://" + dec["host"] + dec["path"]
                    r = simulate(facts, v, cid)
                    if r.get("cache_key") != exp:
                        fail("I-T3", f"helper key {cid} cache_key={r.get('cache_key')} != rewritten {exp} switches={sw}")
                elif dec.get("a") == "302":
                    counts["helper_302"] += 1
        # cache hit must skip sidecar and keep original key
        r = simulate(facts, v, "dpo_index", cache_state="hit")
        if r.get("route") != "fallback_cache_hit" or r.get("cache_key") != corpus.CLASS_BY_ID["dpo_index"][0]:
            fail("I-T3", f"cache hit path wrong: {r.get('route')} key={r.get('cache_key')}")
        counts["cache_hit_checks"] += 1
        break

    # ---------------- I-H1 helper / fallback partition ----------------
    for v in variants:
        sw = v["switches"]
        hd = _helper_decisions(facts, v)
        def hof(cid):
            url = corpus.CLASS_BY_ID[cid][0]
            return (hd.get(url) if hd is not None else {"a": "OK"}) or {"a": "OK"}
        py_ok_classes = ["dpo_index", "dpo_canonical_wheel", "mirror_pytorch_index", "mirror_pypi_packages"]
        rust_crates = ["rust_manifest", "rust_manifest_sha256", "rust_dist_tarball", "rust_sh",
                       "crates_index_config", "crates_index_download" if False else "crates_download", "crates_canonical"]
        if sw["fallback"]:
            for cid in py_ok_classes:
                if hof(cid)["a"] != "OK":
                    fail("I-H1", f"fallback enabled but helper rewrites {cid}: {hof(cid)} ({sw['profile']},mirror={sw['mirror']})")
            if sw["mirror"]:
                for cid in rust_crates:
                    if hof(cid)["a"] != "rewrite":
                        fail("I-H1", f"fallback+mirror=true: rust/crates {cid} should be helper rewrite, got {hof(cid)}")
            else:
                for cid in rust_crates + ["pypi_simple", "registry_npm", "apt_ubuntu", "openeuler"]:
                    if hof(cid)["a"] != "OK":
                        fail("I-H1", f"fallback-only mirror=false: {cid} should pass direct, got {hof(cid)}")
            c302 = hof("github_clone_info")["a"] == "302"
            if sw["gitCdn"] and not c302:
                fail("I-H1", f"gitCdn=true but clone info not 302: {hof('github_clone_info')}")
            if not sw["gitCdn"] and c302:
                fail("I-H1", f"gitCdn=false but clone info 302: {hof('github_clone_info')}")
        else:
            # PyTorch helper restored only when pytorchIndex/Wheel enabled
            dpo_idx = hof("dpo_index")["a"]
            dpo_whl = hof("dpo_canonical_wheel")["a"]
            exp_idx = "rewrite" if sw["pytorchIndex"] else "OK"
            exp_whl = "rewrite" if sw["pytorchWheel"] else "OK"
            if dpo_idx != exp_idx:
                fail("I-H1", f"fallback disabled: dpo_index helper={dpo_idx} expected={exp_idx} (idx={sw['pytorchIndex']}, mirror={sw['mirror']})")
            if dpo_whl != exp_whl:
                fail("I-H1", f"fallback disabled: canonical wheel helper={dpo_whl} expected={exp_whl} (wheel={sw['pytorchWheel']}, mirror={sw['mirror']})")
            if sw["mirror"]:
                if hof("pypi_simple")["a"] != "rewrite":
                    fail("I-H1", f"fallback disabled mirror=true: pypi_simple not rewritten: {hof('pypi_simple')}")
            else:
                if hof("pypi_simple")["a"] != "OK":
                    fail("I-H1", f"fallback disabled mirror=false: pypi_simple rewritten: {hof('pypi_simple')}")

    # ---------------- I-C1 sub_filter / hash / link closure, I-C2 companion ----------------
    # static rules
    for v in fallback_on:
        nginx = facts["artifacts"]["nginx"][v["nginx"]]
        sw = v["switches"]
        servers_with_rules = [s["name"][0] for s in nginx["servers"] if s["sub_filters"]]
        if sorted(set(servers_with_rules)) != sorted(declared["sub_filter"]["servers_with_rules"]):
            fail("I-C1", f"servers with sub_filter {sorted(set(servers_with_rules))} != declared {declared['sub_filter']['servers_with_rules']} in {sw}")
        seen_rules = set()
        for s in nginx["servers"]:
            for rf in s["sub_filters"]:
                seen_rules.add(tuple(rf))
            if s["sub_filter_types"] and any(t not in declared["sub_filter"]["types"] for t in s["sub_filter_types"]):
                fail("I-C1", f"unexpected sub_filter_types {s['sub_filter_types']} in {s['name']} ({sw})")
            if s["sub_filters"] and s["sub_filter_once"] != "off":
                fail("I-C1", f"sub_filter_once should be off in {s['name']} ({sw})")
        if seen_rules != set(sub_rules_declared):
            fail("I-C1", f"sub_filter rules {sorted(seen_rules)} != declared {sorted(set(sub_rules_declared))}")
        for src, dst in seen_rules:
            if urlsplit(dst).hostname not in canonical_hosts:
                fail("I-C1", f"sub_filter target {dst} not canonical")
        # hash / query / root-relative preservation + AE on HTML locations
        html_classes = [c for c in ALL_CHAIN_CLASSES if corpus.CLASS_BY_ID[c][1] == "html" and _expected_peer(declared, v, c)]
        for cid in html_classes:
            r = simulate(facts, v, cid)
            body = r.get("body") or ""
            if r.get("final_status") != "200":
                continue
            hashes_in = set(re.findall(r"[0-9a-f]{64}", corpus.html_body_for_host(r["attempts"][-1]["host"])))
            hashes_out = set(re.findall(r"[0-9a-f]{64}", body))
            if hashes_in != hashes_out:
                fail("I-C1", f"hash fragments changed for {cid} in {sw}: {hashes_in ^ hashes_out}")
            if cid in ("dpo_index", "mirror_pytorch_index") and r["attempts"][-1]["host"] == "mirror.sjtu.edu.cn":
                expected = corpus.HTML_BODY
                for src, dst in sub_rules_declared:
                    expected = expected.replace(src, dst)
                if body != expected:
                    fail("I-C1", f"primary sub_filter output mismatch for {cid}: {body[:120]!r} != {expected[:120]!r}")
            # AE: selected location must clear Accept-Encoding when a sub_filter rule applies
            locname = r.get("location")
            locobj = None
            for s in nginx["servers"]:
                for l in s["locations"]:
                    if (l["name"] or l["pattern"]) == locname:
                        locobj = l
                        break
            if locobj and locobj["sub_filters"] and locobj.get("accept_encoding_empty") is not True:
                fail("I-C1", f"location {locname} with sub_filter lacks Accept-Encoding \"\" in {sw}")
            counts["html_subfilter_checks"] += 1
        # content-type / compressed gating
        prim = _chain_of(facts, v, "dpo_index")[0][0]
        sc = Scenario(per_host={prim: Outcome(status="200", body=corpus.HTML_BODY,
                                                               content_type="text/html; charset=utf-8")})
        r = simulate(facts, v, "dpo_index", scenario=sc)
        if r["body"] == corpus.HTML_BODY:
            fail("I-C1", f"text/html body not rewritten in {sw}")
        for ct in ("application/octet-stream", "text/plain"):
            sc = Scenario(per_host={prim: Outcome(status="200", body=corpus.HTML_BODY, content_type=ct)})
            if simulate(facts, v, "dpo_index", scenario=sc)["body"] != corpus.HTML_BODY:
                fail("I-C1", f"sub_filter applied to non-HTML content-type {ct} in {sw}")
        sc = Scenario(per_host={prim: Outcome(status="200", body=corpus.HTML_BODY,
                                                               content_type="text/html", compressed=True)})
        if simulate(facts, v, "dpo_index", scenario=sc)["body"] != corpus.HTML_BODY:
            fail("I-C1", f"compressed response was rewritten (should require identity) in {sw}")
        counts["content_type_checks"] += 1

    # link closure across every winning tier (also I-V1)
    for v in fallback_on:
        sw = v["switches"]
        for cid in ALL_CHAIN_CLASSES:
            if cid in HW_CLASSES and not sw["hw"]:
                continue
            key, exp_chain = _expected_chain(declared, v, cid)
            if key is None or not exp_chain:
                continue
            n = len(exp_chain)
            for i in range(n):
                per = {}
                for j, h in enumerate(exp_chain):
                    per[h] = Outcome(status="503") if j < i else Outcome(status="200")
                r = simulate(facts, v, cid, scenario=Scenario(per_host=per))
                if r.get("final_status") != "200":
                    fail("I-V1", f"tier {i} as first success for {cid} did not succeed: {r.get('final_status')} ({sw['profile']})")
                    continue
                attempts = [a["host"] for a in r.get("attempts", [])]
                if attempts != exp_chain[:i + 1]:
                    fail("I-V1", f"tier {i} first-success attempts {attempts} != {exp_chain[:i + 1]} for {cid}")
                kind = corpus.CLASS_BY_ID[cid][1]
                if kind == "html":
                    body = r.get("body") or ""
                    bad = _bad_links(body, canonical_hosts)
                    if bad:
                        fail("I-C1", f"external link hosts {bad} in {cid} tier={exp_chain[i]} ({sw['profile']})")
                    ext = [h for h in re.findall(r'href="https?://([^/"#]+)', body) if h in corpus.EXTERNAL_LINK_HOSTS]
                    if ext:
                        resid("R-C1-FILES-PYTHONHOSTED-EXTERNAL", f"{cid} tier={exp_chain[i]} ({sw['profile']})")
                    if cid.startswith("mirror_") and "download.pytorch.org" in body:
                        resid("R-C1-MIRROR-INPUT-CANONICAL-DRIFT", f"{cid} tier={exp_chain[i]} ({sw['profile']})")
                elif kind == "metadata":
                    if r.get("body") != corpus.METADATA_BODY:
                        fail("I-C2", f"metadata bytes changed for {cid} ({sw['profile']})")
                elif kind == "object":
                    if r.get("body") != "OBJECT-BYTES-0123456789":
                        fail("I-V1", f"object response changed for {cid} ({sw['profile']})")
                counts["install_tier_checks"] += 1

    # companion chain pairs and rust companions
    for v in fallback_on:
        sw = v["switches"]
        for meta, primary in declared["companions"]["pairs"].items():
            if meta in HW_CLASSES and not sw["hw"]:
                continue
            mchain, _ = _chain_of(facts, v, meta)
            pchain, _ = _chain_of(facts, v, primary)
            if mchain != pchain:
                resid("R-C2-METADATA-DPO-ONLY", f"{meta} chain={mchain} vs primary {primary} chain={pchain} ({sw['profile']},hw={sw['hw']})")
                counts["companion_chain_diff"] += 1
        # rust/crates companions must not be peer selected and no sub_filter can apply
        for cid in ("rust_manifest", "rust_manifest_sha256", "rust_sh", "crates_download", "crates_canonical"):
            if _expected_peer(declared, v, cid):
                fail("I-C2", f"rust/crates companion/input {cid} is peer-selected in fallback ({sw['profile']})")
            counts["rust_companion_checks"] += 1

    # ---------------- I-K1 cache classification ----------------
    for v in variants:
        sw = v["switches"]
        squid = facts["artifacts"]["squid"][v["squid"]]
        for cid, exp in declared["cache"]["classes"].items():
            if cid in HW_CLASSES and not sw["hw"]:
                # without third input the URL is helper/direct; its cache class is not part of contract
                continue
            url = corpus.CLASS_BY_ID[cid][0]
            host, path, query = _split_url(url)
            hd = _helper_decisions(facts, v)
            dec = hd[url] if hd is not None else {"a": "OK"}
            if dec["a"] == "rewrite":
                ehost, epath, equery = dec["host"], dec["path"].split("?", 1)[0], (dec["path"].split("?", 1)[1] if "?" in dec["path"] else "")
            else:
                ehost, epath, equery = host, path, query
            cd = cache_decision(squid, ehost, epath, equery, "GET")
            if cd["class"] != exp:
                fail("I-K1", f"cache class {cid}={cd['class']} expected={exp} (rule={cd.get('rule')}, flags={cd.get('flags')}) in {sw}")
            counts["cache_class_checks"] += 1
            if cid == "dpo_canonical_wheel":
                if not {"override-expire", "ignore-reload", "ignore-no-store"} <= set(cd.get("flags", [])):
                    fail("I-K1", f"immutable wheel classification lacks flags: {cd}")
            if cid == "dpo_index" and "refresh-ims" not in cd.get("flags", []):
                fail("I-K1", f"catch-all lacks refresh-ims: {cd}")
            if cid == "hw_simple" and "ignore-reload" not in cd.get("flags", []):
                fail("I-K1", f"pypi simple lacks ignore-reload: {cd}")
        # rust manifest effective class depends on rewrite/direct
        url = corpus.CLASS_BY_ID["rust_manifest"][0]
        host, path, query = _split_url(url)
        hd = _helper_decisions(facts, v)
        dec = hd[url] if hd is not None else {"a": "OK"}
        if dec["a"] == "rewrite" and dec.get("host", "").endswith("huaweicloud.com"):
            cd = cache_decision(squid, dec["host"], dec["path"].split("?", 1)[0], "", "GET")
            if cd["class"] != "MANIFEST_SHORT":
                fail("I-K1", f"rust manifest mirror key class={cd['class']} expected=MANIFEST_SHORT in {sw}")
            counts["rust_cache_checks"] += 1
        elif dec["a"] == "OK":
            cd = cache_decision(squid, host, path, query, "GET")
            if cd["class"] != "CATCHALL_REVALIDATE":
                fail("I-K1", f"rust manifest direct class={cd['class']} expected=CATCHALL_REVALIDATE in {sw}")
            counts["rust_cache_checks"] += 1

    # immutable_file / pip_metadata regex coverage
    for v in fallback_on:
        squid = facts["artifacts"]["squid"][v["squid"]]
        imm = squid["cache"].get("immutable_file") or []
        pim = squid["cache"].get("pip_metadata") or []
        if not imm or not pim:
            fail("I-K1", "immutable_file or pip_metadata ACL missing")
            continue
        for cid in declared["cache"]["immutable_file_url_classes"]:
            path = _split_url(corpus.CLASS_BY_ID[cid][0])[1]
            if not any(re.search(rx, path, re.I) for rx in imm):
                fail("I-K1", f"immutable_file regex does not cover {cid} path {path}")
        for cid in declared["cache"]["pip_metadata_url_classes"]:
            path = _split_url(corpus.CLASS_BY_ID[cid][0])[1]
            if not any(re.search(rx, path, re.I) for rx in pim):
                fail("I-K1", f"pip_metadata regex does not cover {cid} path {path}")
            cd = cache_decision(squid, _split_url(corpus.CLASS_BY_ID[cid][0])[0], path, "", "GET")
            if cd["class"] != "DENY":
                fail("I-K1", f"pip_metadata {cid} not DENY: {cd}")
        counts["cache_regex_checks"] += len(declared["cache"]["immutable_file_url_classes"]) + len(declared["cache"]["pip_metadata_url_classes"])

    # ---------------- residual accounting ----------------
    allow = {r["id"]: r for r in declared["residual_allowlist"]}
    observed_ids = sorted(residuals)
    for rid in observed_ids:
        if rid not in allow:
            fail("RESIDUAL-UNDECLARED", f"residual {rid} not in declared.residual_allowlist ({len(residuals[rid])} hits)")
    unused = [rid for rid in allow if rid not in residuals]
    if strict_residuals and observed_ids:
        fail("STRICT-RESIDUAL", f"strict mode: residuals present: {observed_ids}")

    # coverage/report info
    counts["residuals"] = len(observed_ids)
    counts["refresh_patterns"] = len(facts["artifacts"]["squid"][variants[0]["squid"]]["cache"]["refresh_patterns"])
    # refresh rule coverage by corpus URLs (all variants share or differ; compute union)
    matched_rules = set()
    for v in variants:
        squid = facts["artifacts"]["squid"][v["squid"]]
        for rp in squid["cache"]["refresh_patterns"]:
            rx = rp["regex"]
            fl = re.I if rp["case_insensitive"] else 0
            for cid, (u, _) in corpus.CLASS_BY_ID.items():
                host, path, query = _split_url(u)
                hd = _helper_decisions(facts, v)
                dec = hd[u] if hd is not None else {"a": "OK"}
                if dec["a"] == "rewrite":
                    h2, p2 = dec["host"], dec["path"].split("?", 1)[0]
                    q2 = dec["path"].split("?", 1)[1] if "?" in dec["path"] else ""
                else:
                    h2, p2, q2 = host, path, query
                full = "https://" + h2 + p2 + (("?" + q2) if q2 else "")
                if re.search(rx, full, fl):
                    matched_rules.add(rx)
    total_rules = len({rp["regex"] for v in variants for rp in facts["artifacts"]["squid"][v["squid"]]["cache"]["refresh_patterns"]})
    counts["refresh_rules_matched"] = len(matched_rules)
    counts["refresh_rules_total"] = total_rules
    all_rule_regexes = {rp["regex"] for v in variants for rp in facts["artifacts"]["squid"][v["squid"]]["cache"]["refresh_patterns"]}
    counts["refresh_rules_unmatched"] = sorted(all_rule_regexes - matched_rules)

    return {
        "failures": F,
        "residuals": {k: v for k, v in sorted(residuals.items())},
        "residual_allowlist_unused": unused,
        "counts": dict(counts),
        "observed_residual_ids": observed_ids,
        "strict_residuals": strict_residuals,
    }
