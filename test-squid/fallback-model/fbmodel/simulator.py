"""Finite-state request simulator for the fallback model (stdlib only)."""
from __future__ import annotations

import re
from urllib.parse import urlsplit

from . import corpus
from .nginx import UnknownElement
from .squid import cache_decision, never_direct, select_peer

MAX_INTERNAL_REDIRECTS = 10  # nginx NGX_HTTP_MAX_URI_CHANGES bound


def _err(msg):
    raise UnknownElement(
        msg + " Extend the model (fbmodel/simulator.py or corpus) and declared/expectations.json, "
        "then refresh facts with extract.py."
    )


def default_body(kind, host=None):
    if kind == "html":
        return corpus.html_body_for_host(host or "")
    if kind == "metadata":
        return corpus.METADATA_BODY
    if kind == "companion":
        return corpus.SHA256_BODY
    return "OBJECT-BYTES-0123456789"


def default_content_type(kind):
    return {
        "html": "text/html; charset=utf-8",
        "metadata": "binary/octet-stream",
        "companion": "text/plain",
    }.get(kind, "application/octet-stream")


def helper_decision(facts, variant, url):
    """Helper decisions are stored as a list aligned to corpus.HELPER_URLS."""
    if not variant.get("helper"):
        return {"a": "OK"}
    art = facts["artifacts"]["helper"][variant["helper"]]
    values = art.get("values")
    if values is None:
        _err("helper artifact lacks compact values list; rerun extract.py")
    if url not in corpus.HELPER_INDEX:
        _err("helper decision for " + url + " missing; add URL to fbmodel/corpus.py and rerun extract.py")
    idx = corpus.HELPER_INDEX[url]
    if idx >= len(values):
        _err("helper artifact shorter than corpus; rerun extract.py")
    return values[idx]


def error_page_codes(ep):
    if "code_set" in ep:
        return corpus.CODE_SET_MAP.get(ep["code_set"], set())
    return set(ep.get("codes", []))


class Outcome:
    def __init__(self, status="200", location=None, body=None, content_type=None,
                 compressed=False, host=None):
        self.status = str(status)
        self.location = location
        self.body = body
        self.content_type = content_type
        self.compressed = compressed
        self.host = host

    def __repr__(self):
        return f"Outcome(status={self.status}, location={self.location})"


class Scenario:
    """Outcome provider: per-host overrides + default."""

    def __init__(self, per_host=None, default=None):
        self.per_host = dict(per_host or {})
        self.default = default

    def get(self, host, path, query, kind):
        if host in self.per_host:
            o = self.per_host[host]
            if callable(o):
                o = o(host, path, query, kind)
            return o
        if self.default is not None:
            o = self.default
            if callable(o):
                o = o(host, path, query, kind)
            return o
        return Outcome(status="200", body=default_body(kind, host),
                       content_type=default_content_type(kind))


def _eval(expr, env):
    if expr is None:
        return ""
    if expr == "":
        return ""

    def repl(m):
        name = m.group(1) or m.group(2)
        if name not in env:
            _err("unknown nginx variable $" + name + " in expression " + repr(expr))
        return str(env[name])

    return re.sub(r"\$(?:([0-9]+)|([A-Za-z_][A-Za-z0-9_]*))", repl, expr)


def _match_location(nginx, host, path, allow_internal=False):
    servers = nginx.get("servers", [])
    if not servers:
        _err("nginx artifact has no servers")
    chosen = None
    for s in servers:
        for n in s["name"]:
            if n.lower() == host.lower():
                chosen = s
                break
        if chosen:
            break
    if chosen is None:
        chosen = servers[0]
        server_default = True
    else:
        server_default = False
    exact = None
    prefix = None
    regex = None
    for loc in chosen["locations"]:
        if loc["kind"] == "named":
            continue
        if loc.get("internal") and not allow_internal:
            continue
        if loc["kind"] == "exact" and loc["pattern"] == path:
            exact = loc
            break
        if loc["kind"] == "prefix" and path.startswith(loc["pattern"]):
            if prefix is None or len(loc["pattern"]) > len(prefix["pattern"]):
                prefix = loc
        elif loc["kind"] in ("regex", "regex_ci"):
            if regex is None:
                flags = re.IGNORECASE if loc["kind"] == "regex_ci" else 0
                if re.search(loc["pattern"], path, flags):
                    regex = loc
    loc = exact or regex or prefix
    if loc is None:
        _err(f"no nginx location matched {host}{path}")
    return chosen, loc, server_default


def _named(nginx, name):
    for s in nginx["servers"]:
        for loc in s["locations"]:
            if loc["kind"] == "named" and loc["name"] == name:
                return loc
    _err(f"error_page references undefined named location {name}")


def _apply_sub_filters(body, loc, content_type, compressed):
    if body is None or compressed:
        return body
    types = [t.lower() for t in (loc.get("sub_filter_types") or ["text/html"])]
    base = (content_type or "").split(";")[0].strip().lower()
    if base not in types:
        return body
    out = body
    once = loc.get("sub_filter_once", "on") != "off"
    for src, dst in loc.get("sub_filters", []):
        if once:
            out = out.replace(src, dst, 1)
        else:
            out = out.replace(src, dst)
    return out


def _extract_links(body):
    if not body:
        return []
    return re.findall(r'href="(https?://[^"#]+)', body)


def _parse_target(target):
    if not target or not (target.startswith("http://") or target.startswith("https://")):
        _err(f"invalid proxy target {target!r}")
    parts = urlsplit(target)
    return parts.hostname or "", parts.path or "/", parts.query


def simulate(facts, variant, url_or_id, scenario=None, method="GET", cache_state="cold"):
    """Simulate one request through helper -> squid ACL/cache -> nginx sidecar."""
    if url_or_id in corpus.CLASS_BY_ID:
        url = corpus.CLASS_BY_ID[url_or_id][0]
        kind = corpus.CLASS_BY_ID[url_or_id][1]
    else:
        url = url_or_id
        kind = "other"
    parts = urlsplit(url)
    host, path, query = parts.hostname or "", parts.path or "/", parts.query
    switches = variant["switches"]
    squid = facts["artifacts"]["squid"][variant["squid"]]
    hdec = helper_decision(facts, variant, url)

    route = "fallback"
    result = {
        "url": url, "kind": kind, "variant": switches,
        "helper": hdec, "cache_state": cache_state, "method": method,
        "attempts": [], "flags": [], "fallback_header": False,
    }
    if hdec["a"] == "302":
        result.update({
            "route": "helper_302", "peer_selected": False,
            "final_status": "302", "client_location": hdec.get("host", "<redirect>"),
            "cache_key": url, "cache_class": None, "body": None,
            "links": [], "effective_url": url,
        })
        return result
    if hdec["a"] == "rewrite":
        eff_host = hdec.get("host", "")
        eff_path = hdec.get("path", "/")
        eff = "https://" + eff_host + eff_path
        ehost, epath, equery = eff_host, eff_path.split("?", 1)[0], (eff_path.split("?", 1)[1] if "?" in eff_path else "")
    else:
        ehost, epath, equery = host, path, query
        eff_host, eff_path = host, path
        eff = url
    result["effective_url"] = eff

    cdesc = cache_decision(squid, eff_host, epath, equery, method)
    result["cache_key"] = eff
    result["cache_class"] = cdesc["class"]
    result["cache_detail"] = cdesc

    selected, why = select_peer(squid, eff_host, epath, equery, method)
    result["peer_selected"] = selected
    result["peer_reason"] = why
    result["never_direct_forced"] = never_direct(squid, eff_host, epath, equery, method)
    if not selected:
        result.update({
            "route": "helper" if hdec["a"] == "rewrite" else "direct",
            "final_status": "DIRECT",
            "client_location": None,
            "body": None,
            "links": [],
        })
        return result

    if not variant.get("nginx") or not facts["artifacts"].get("nginx"):
        _err(f"fallback peer selected but no nginx artifact for variant {switches}")
    nginx = facts["artifacts"]["nginx"][variant["nginx"]]
    result["fallback_header"] = bool(nginx.get("add_x_fallback"))
    if cache_state == "hit":
        result.update({
            "route": "fallback_cache_hit", "final_status": "200",
            "client_location": None, "body": None, "links": [],
            "flags": ["cache_hit_skips_sidecar"],
        })
        return result

    if scenario is None:
        scenario = Scenario()
    server, loc, server_default = _match_location(nginx, host, path)
    result["server"] = server["name"][0]
    result["server_default"] = server_default
    result["location"] = loc["name"] or loc["pattern"]
    env = {
        "request_uri": path + (("?" + query) if query else ""),
        "args": query,
        "is_args": "?" if query else "",
        "uri": path,
        "saved_uri": path,
        "saved_redirect_location": "",
        "upstream_http_location": "",
    }
    if loc["kind"] in ("regex", "regex_ci"):
        flags = re.IGNORECASE if loc["kind"] == "regex_ci" else 0
        m = re.search(loc["pattern"], path, flags)
        if m:
            for i, g in enumerate(m.groups(), start=1):
                env[str(i)] = g or ""
    res = _run_location(facts, nginx, loc, env, scenario, kind, host, path, query, 0)
    res.setdefault("route", "fallback")
    result.update(res)
    result["body"] = res.get("body")
    result["links"] = _extract_links(res.get("body"))
    return result


def _run_location(facts, nginx, loc, env, scenario, kind, client_host, client_path,
                  client_query, depth):
    attempts = []
    flags = []
    for var, expr in loc.get("sets", []):
        env[var[1:]] = _eval(expr, env)
    if loc.get("if_return"):
        ir = loc["if_return"]
        cond = ir["cond"]
        val = env.get(cond["var"].lstrip("$"), "")
        op = cond["op"]
        if op in ("!~*", "!~", "~*", "~"):
            flags_re = re.IGNORECASE if op in ("!~*", "~*") else 0
            matched = bool(re.search(cond["regex"], val, flags_re))
            reject = (not matched) if op.startswith("!") else matched
        elif op in ("=", "!="):
            eq = (val == cond.get("value", ""))
            reject = eq if op == "=" else (not eq)
        else:
            _err(f"unsupported if operator {op!r}")
        if reject:
            if ir.get("action") == "rewrite":
                if depth + 1 > MAX_INTERNAL_REDIRECTS:
                    return {
                        "attempts": [], "final_status": "500", "client_location": None,
                        "body": None, "location": loc["name"] or loc["pattern"],
                        "flags": ["loop_bounded_500"], "loop_bounded": True,
                    }
                _, nxt, _ = _match_location(nginx, client_host, ir["target"], allow_internal=True)
                sub = _run_location(facts, nginx, nxt, env, scenario, kind, client_host,
                                    ir["target"], "", depth + 1)
                return {
                    "attempts": sub["attempts"],
                    "final_status": sub["final_status"],
                    "client_location": sub["client_location"],
                    "body": sub.get("body"),
                    "content_type": sub.get("content_type"),
                    "location": sub.get("location"),
                    "flags": ["internal_passthrough_redirect"] + flags + sub["flags"],
                    "loop_bounded": sub.get("loop_bounded", False),
                }
            rexpr = ir.get("return_expr")
            loc_target = _eval(rexpr, env) if rexpr is not None else None
            return {
                "attempts": attempts,
                "final_status": ir["return_code"],
                "client_location": loc_target,
                "body": None,
                "location": loc["name"] or loc["pattern"],
                "flags": (["client_redirect_from_follow"] if loc_target else
                          ["internal_guard_" + ir["return_code"]]) + flags,
                "loop_bounded": False,
            }
    if loc.get("return"):
        ret = loc["return"]
        loc_target = _eval(ret["expr"], env) if ret.get("expr") is not None else None
        return {
            "attempts": [],
            "final_status": ret["code"],
            "client_location": loc_target,
            "body": None,
            "location": loc["name"] or loc["pattern"],
            "flags": (["client_redirect_from_return"] if loc_target else
                      ["internal_guard_" + ret["code"]]) + flags,
            "loop_bounded": False,
        }
    target = _eval(loc["proxy_pass"], env)
    thost, tpath, tquery = _parse_target(target)
    attempts.append({"host": thost, "target": target, "loc": loc["name"] or loc["pattern"]})
    outcome = scenario.get(thost, tpath, tquery, kind)
    env["upstream_http_location"] = outcome.location or ""
    status = str(outcome.status)

    mapped = None
    for ep in loc.get("error_pages", []):
        if status in error_page_codes(ep):
            mapped = ep["target"]
            break
    if mapped is None:
        body = outcome.body
        if body is None and (status.startswith("2") or status.startswith("3")):
            body = default_body(kind, thost)
        content_type = outcome.content_type or default_content_type(kind)
        body = _apply_sub_filters(body, loc, content_type, outcome.compressed)
        if status.startswith("3") and outcome.location:
            flags.append("terminal_3xx_passthrough")
        return {
            "attempts": attempts,
            "final_status": status,
            "client_location": outcome.location if status.startswith("3") else None,
            "body": body,
            "content_type": content_type,
            "location": loc["name"] or loc["pattern"],
            "flags": flags,
            "loop_bounded": False,
            "sub_filter_applied": body != outcome.body,
        }
    if depth + 1 > MAX_INTERNAL_REDIRECTS:
        flags.append("loop_bounded_500")
        return {
            "attempts": attempts,
            "final_status": "500",
            "client_location": None,
            "body": None,
            "location": loc["name"] or loc["pattern"],
            "flags": flags,
            "loop_bounded": True,
        }
    nxt = _named(nginx, mapped)
    sub = _run_location(facts, nginx, nxt, env, scenario, kind, client_host,
                        client_path, client_query, depth + 1)
    return {
        "attempts": attempts + sub["attempts"],
        "final_status": sub["final_status"],
        "client_location": sub["client_location"],
        "body": sub.get("body"),
        "content_type": sub.get("content_type"),
        "location": sub.get("location"),
        "flags": flags + sub["flags"],
        "loop_bounded": sub.get("loop_bounded", False),
    }
