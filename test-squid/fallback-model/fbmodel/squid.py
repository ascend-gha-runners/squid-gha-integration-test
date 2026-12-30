"""Strict parser + evaluators for the squid.conf subset used by fallbackProxy."""
from __future__ import annotations

import re

from .nginx import UnknownElement

_SUPPORTED_ACL_TYPES = {"dstdomain", "urlpath_regex", "method", "rep_header"}
_IGNORED_LINE_PREFIXES = (
    "visible_hostname", "sslcrtd_program", "sslcrtd_children", "http_port",
    "ssl_bump", "http_access", "cache_mem", "maximum_object_size_in_memory",
    "cache_dir", "maximum_object_size", "collapsed_forwarding", "reply_header_replace",
    "logfile_rotate", "cache log", "cache_log", "cache_store_log", "pid_filename",
    "read_timeout", "write_timeout", "connect_timeout", "request_timeout",
    "shutdown_lifetime", "quick_abort_min", "quick_abort_max", "quick_abort_pct",
    "cache_peer", "cache_peer_access", "never_direct", "url_rewrite_children",
    "url_rewrite_program", "refresh_pattern", "cache deny", "cache allow",
    "access_log", "logformat", "acl", "collapsed_forwarding_access",
)


def _err(msg):
    raise UnknownElement(
        msg + " Extend fbmodel/squid.py + extract.py + declared/expectations.json "
        "and rerun extract.py (see test-squid/fallback-model/README.md)."
    )


def _caseflag(tokens):
    ci = False
    out = []
    for t in tokens:
        if t == "-i":
            ci = True
        else:
            out.append(t)
    return ci, out


def parse_squid(text: str):
    acl_defs = {}
    refresh_patterns = []
    cache_deny = []
    cache_peer = None
    peer_access = []
    never_direct = []
    helper_loaded = False

    # Join backslash-continued physical lines (e.g. multi-line http_port).
    physical = text.splitlines()
    logical = []
    cont = ""
    for raw in physical:
        if cont:
            raw = cont + " " + raw.strip()
            cont = ""
        stripped = raw.rstrip()
        if stripped.endswith("\\"):
            cont = stripped[:-1].rstrip()
            continue
        logical.append(raw)
    if cont:
        logical.append(cont)
    for raw in logical:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        # collapse multiple spaces but keep regex content intact
        parts = line.split()
        head = parts[0]

        if head == "acl":
            if len(parts) < 4:
                _err(f"malformed acl line: {line!r}")
            name, typ = parts[1], parts[2]
            rest = parts[3:]
            if typ == "dstdomain":
                entry = {"type": typ, "domains": rest, "case_insensitive": True}
            elif typ == "method":
                entry = {"type": typ, "methods": [x.upper() for x in rest]}
            elif typ == "urlpath_regex":
                ci, regexes = _caseflag(rest)
                if not regexes:
                    _err(f"acl {name} has no regex")
                entry = {"type": typ, "regexes": regexes, "case_insensitive": ci}
            else:  # rep_header: retained only to validate references; not evaluated by model
                entry = {"type": typ, "raw": rest}
            if name in acl_defs:
                prev = acl_defs[name]
                if prev["type"] != typ:
                    _err(f"acl {name} defined with conflicting types")
                for k in ("domains", "regexes", "methods", "raw"):
                    if k in entry:
                        prev.setdefault(k, []).extend(entry.get(k, []))
            else:
                acl_defs[name] = entry
            continue

        if head == "refresh_pattern":
            toks = parts[1:]
            ci = False
            while toks and toks[0] == "-i":
                ci = True
                toks = toks[1:]
            if len(toks) < 4:
                _err(f"malformed refresh_pattern: {line!r}")
            regex = toks[0]
            try:
                re.compile(regex, re.IGNORECASE if ci else 0)
            except re.error as exc:
                _err(f"refresh_pattern regex {regex!r} invalid for Python re: {exc}")
            try:
                rmin = int(toks[1])
                pct = int(toks[2].rstrip("%"))
                rmax = int(toks[3])
            except (ValueError, IndexError):
                _err(f"refresh_pattern numeric fields unsupported: {line!r}")
            refresh_patterns.append({
                "regex": regex,
                "case_insensitive": ci,
                "min": rmin,
                "percent": pct,
                "max": rmax,
                "flags": toks[4:],
            })
            continue

        if head == "cache" and len(parts) >= 2 and parts[1] == "deny":
            refs = []
            for t in parts[2:]:
                neg = t.startswith("!")
                refs.append({"name": t[1:] if neg else t, "negate": neg})
            cache_deny.append(refs)
            continue

        if head == "cache_peer":
            if "name=fallback_proxy" in parts:
                if cache_peer is not None:
                    _err("duplicate fallback_proxy cache_peer line")
                # cache_peer 127.0.0.1 parent 8443 0 ...
                try:
                    port = int(parts[3])
                except (ValueError, IndexError):
                    _err(f"cannot parse fallback cache_peer port: {line!r}")
                cache_peer = {"name": "fallback_proxy", "parent": parts[2], "port": port}
            else:
                # other peers (registryproxy/cachePeer) are not modeled by the fallback model
                pass
            continue

        if head == "cache_peer_access":
            peer_name, action = parts[1], parts[2]
            if action not in ("allow", "deny"):
                _err(f"unsupported cache_peer_access action {action!r}")
            if peer_name != "fallback_proxy":
                continue
            refs = []
            for t in parts[3:]:
                neg = t.startswith("!")
                refs.append({"name": t[1:] if neg else t, "negate": neg})
            peer_access.append({"action": action, "acls": refs})
            continue

        if head == "never_direct":
            action = parts[1]
            if action not in ("allow", "deny"):
                _err(f"unsupported never_direct action {action!r}")
            refs = []
            for t in parts[2:]:
                neg = t.startswith("!")
                refs.append({"name": t[1:] if neg else t, "negate": neg})
            never_direct.append({"action": action, "acls": refs})
            continue

        if head == "url_rewrite_program":
            helper_loaded = True
            continue

        # Note: 'cache deny' starts with two tokens; handled above. Other lines are
        # known non-policy lines or helper-related ACL definitions already parsed.
        if line.startswith("cache deny "):
            continue
        if line.startswith("cache allow "):
            _err(f"unsupported cache allow line: {line!r}")
        # Validate that no unexpected policy line is silently dropped.
        skip_ok = False
        for pref in _IGNORED_LINE_PREFIXES:
            if line.startswith(pref):
                skip_ok = True
                break
        if not skip_ok:
            _err(f"unrecognized squid.conf line: {line!r}")

    # validate referenced ACLs
    all_refs = []
    for r in peer_access:
        all_refs.extend(r["acls"])
    for r in never_direct:
        all_refs.extend(r["acls"])
    for rule in cache_deny:
        all_refs.extend(rule)
    for ref in all_refs:
        name = ref["name"]
        if name == "all":
            continue
        if name not in acl_defs:
            _err(f"referenced ACL {name!r} is not defined")
        if acl_defs[name]["type"] == "rep_header":
            _err(f"referenced ACL {name!r} uses rep_header which is not modeled")

    if helper_loaded is False and cache_peer is None and not peer_access:
        # fallback disabled variants are expected to have neither helper nor peer/nginx
        pass
    return {
        "acl_defs": acl_defs,
        "cache_peer": cache_peer,
        "cache_peer_access": peer_access,
        "never_direct": never_direct,
        "helper_loaded": helper_loaded,
        "cache": {
            "refresh_patterns": refresh_patterns,
            "cache_deny": cache_deny,
            "immutable_file": acl_defs.get("immutable_file", {}).get("regexes", []),
            "pip_metadata": acl_defs.get("pip_metadata", {}).get("regexes", []),
        },
    }


def _acl_match(acl_defs, name, ctx):
    if name == "all":
        return True
    d = acl_defs.get(name)
    if d is None:
        _err(f"unknown ACL {name!r} evaluated")
    typ = d["type"]
    if typ == "dstdomain":
        host = ctx["host"].lower()
        for dom in d["domains"]:
            dom = dom.lower()
            if host == dom:
                return True
            if dom.startswith(".") and (host.endswith(dom) or host == dom[1:]):
                return True
        return False
    if typ == "urlpath_regex":
        target = ctx["path"] + (("?" + ctx["query"]) if ctx.get("query") else "")
        flags = re.IGNORECASE if d.get("case_insensitive") else 0
        return any(re.search(rx, target, flags) for rx in d["regexes"])
    if typ == "method":
        return ctx["method"].upper() in d["methods"]
    _err(f"ACL {name} type {typ!r} not supported by evaluator")
    return False


def acl_refs_match(acl_defs, refs, ctx):
    for ref in refs:
        hit = _acl_match(acl_defs, ref["name"], ctx)
        if ref["negate"]:
            hit = not hit
        if not hit:
            return False
    return True


def select_peer(squid, host, path, query, method):
    """Return (peer_selected, reason)."""
    if squid.get("cache_peer") is None:
        return False, "no fallback peer"
    ctx = {"host": host, "path": path, "query": query, "method": method}
    acls = squid["acl_defs"]
    for rule in squid["cache_peer_access"]:
        if acl_refs_match(acls, rule["acls"], ctx):
            return rule["action"] == "allow", f"cache_peer_access {rule['action']}"
    return False, "no cache_peer_access rule matched (default deny)"


def never_direct(squid, host, path, query, method):
    ctx = {"host": host, "path": path, "query": query, "method": method}
    acls = squid["acl_defs"]
    for rule in squid["never_direct"]:
        if rule["action"] == "allow" and acl_refs_match(acls, rule["acls"], ctx):
            return True
    return False


def cache_decision(squid, host, path, query, method="GET"):
    ctx = {"host": host, "path": path, "query": query, "method": method}
    acls = squid["acl_defs"]
    for rule in squid["cache"]["cache_deny"]:
        if acl_refs_match(acls, rule, ctx):
            return {"class": "DENY", "rule": [r["name"] for r in rule if not r["negate"]]}
    url = "https://" + host + path + (("?" + query) if query else "")
    for rp in squid["cache"]["refresh_patterns"]:
        flags = re.IGNORECASE if rp["case_insensitive"] else 0
        if not re.search(rp["regex"], url, flags):
            continue
        fl = set(rp["flags"])
        if {"override-expire", "ignore-reload", "ignore-no-store"} <= fl and rp["min"] >= 10080:
            cls = "IMMUTABLE_LONG"
        elif rp["min"] == 0 and rp["max"] == 0:
            cls = "CATCHALL_REVALIDATE"
        elif rp["min"] == 0 and rp["max"] == 10:
            cls = "MANIFEST_SHORT"
        elif rp["min"] == 0 and rp["percent"] == 20 and rp["max"] == 4320:
            cls = "SHORT_4320"
        else:
            cls = "OTHER"
        return {
            "class": cls,
            "rule": rp["regex"],
            "min": rp["min"], "percent": rp["percent"], "max": rp["max"],
            "flags": sorted(fl),
        }
    return {"class": "CATCHALL_REVALIDATE", "rule": "default"}
