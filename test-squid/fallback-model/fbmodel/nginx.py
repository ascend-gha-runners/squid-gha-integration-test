"""Strict parser for the nginx subset used by fallback-proxy-nginx-conf*.yaml.

Only policy-bearing directives are retained.  Unknown directives, malformed
conditions and unsupported error_page forms raise UnknownElement with an
actionable message so a config change cannot be silently ignored.
"""
from __future__ import annotations

import re

FOLLOW_CODES = {"301", "302", "303", "307", "308"}


class UnknownElement(ValueError):
    """Raised when the rendered config uses a construct the model doesn't know."""


# Directives that carry no routing/rewrite policy and are intentionally dropped.
_ROOT_SAFE = {
    "worker_processes", "pid", "error_log", "events", "http",
}
_HTTP_SAFE = {
    "log_format", "access_log", "client_body_temp_path", "proxy_temp_path",
    "fastcgi_temp_path", "uwsgi_temp_path", "scgi_temp_path", "resolver",
    "ssl_certificate", "ssl_certificate_key", "ssl_protocols",
    "proxy_http_version", "proxy_buffering", "proxy_ssl_server_name",
    "proxy_ssl_verify",
}
_SERVER_SAFE = {"listen", "server_name"}
_LOCATION_SUPPORTED = {
    "set", "proxy_pass", "proxy_set_header", "proxy_ssl_name",
    "proxy_read_timeout", "proxy_connect_timeout", "error_page", "if",
    "return", "sub_filter", "sub_filter_types", "internal",
}


def tokenize(text: str):
    toks = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c in " \t\r\n":
            i += 1
        elif c == "#":
            while i < n and text[i] != "\n":
                i += 1
        elif c in "{};":
            toks.append(c)
            i += 1
        elif c in "\"'":
            q = c
            i += 1
            buf = []
            while i < n and text[i] != q:
                if text[i] == "\\" and i + 1 < n:
                    nxt = text[i + 1]
                    # Preserve regex escapes such as \. inside quoted if-conditions;
                    # only quote/backslash escapes are consumed by nginx quoting.
                    if nxt in ('"', "'", "\\"):
                        buf.append(nxt)
                    else:
                        buf.append("\\")
                        buf.append(nxt)
                    i += 2
                else:
                    buf.append(text[i])
                    i += 1
            if i >= n:
                raise UnknownElement("unterminated quoted string in nginx config")
            toks.append("".join(buf))
            i += 1
        else:
            start = i
            while i < n and text[i] not in " \t\r\n{};\"'#":
                i += 1
            toks.append(text[start:i])
    return toks


def _parse(tokens, pos, block):
    out = []
    while pos < len(tokens):
        tok = tokens[pos]
        if tok == "}":
            if not block:
                raise UnknownElement("unexpected } at top level")
            return out, pos + 1
        if tok in (";", "{"):
            raise UnknownElement(f"unexpected token {tok!r} near {tokens[pos:pos+4]}")
        name = tok
        pos += 1
        args = []
        while pos < len(tokens) and tokens[pos] not in (";", "{", "}"):
            args.append(tokens[pos])
            pos += 1
        if pos >= len(tokens):
            raise UnknownElement(f"directive {name!r} not terminated")
        if tokens[pos] == ";":
            out.append((name, args, None))
            pos += 1
        elif tokens[pos] == "{":
            children, pos = _parse(tokens, pos + 1, True)
            out.append((name, args, children))
        else:
            raise UnknownElement(f"directive {name!r} has malformed terminator")
    if block:
        raise UnknownElement("unbalanced { in nginx config")
    return out, pos


def _err_guidance(where, name, allowed):
    return (
        f"{where}: unsupported nginx directive {name!r}. "
        f"Extend fbmodel/nginx.py + extract.py + declared/expectations.json "
        f"(and rerun extract.py); currently supported: {sorted(allowed)}"
    )


def _codes(args):
    codes = []
    seen_eq = False
    target = None
    for a in args:
        if a == "=":
            if seen_eq:
                raise UnknownElement("error_page has duplicate '='")
            seen_eq = True
            continue
        if seen_eq:
            if target is not None:
                raise UnknownElement("error_page has multiple targets")
            target = a
        else:
            if not a.isdigit():
                raise UnknownElement(
                    f"unsupported error_page code {a!r}; only numeric codes + '= @named' "
                    "are supported. Extend fbmodel/nginx.py if a new form is needed."
                )
            codes.append(a)
    if not seen_eq or not target or not target.startswith("@"):
        raise UnknownElement(
            f"unsupported error_page form {args!r}; expected '<codes...> = @named'"
        )
    return codes, target


def _follow_cond(args, where):
    # Expected tokens: ( $var !~* "regex" )  -- parens may be attached to neighbours.
    args = list(args)
    if len(args) == 5 and args[0] == "(" and args[4] == ")":
        args = args[1:4]
    elif len(args) == 4 and args[0].startswith("(") and args[3].endswith(")"):
        args = [args[0][1:], args[1], args[2]]
    else:
        raise UnknownElement(f"{where}: unsupported if condition {args!r}")
    if len(args) != 3:
        raise UnknownElement(f"{where}: unsupported if condition {args!r}")
    var, op, val = args
    if op in ("!~*", "!~", "~*", "~"):
        return {"var": var, "op": op, "regex": val}
    if op in ("=", "!="):
        return {"var": var, "op": op, "value": val}
    raise UnknownElement(f"{where}: unsupported if operator {op!r} in {args!r}")


def parse_nginx(text: str):
    roots, pos = _parse(tokenize(text), 0, False)
    http = None
    for name, args, children in roots:
        if name == "http":
            http = (args, children)
        elif name in _ROOT_SAFE:
            continue
        else:
            raise UnknownElement(_err_guidance("root", name, _ROOT_SAFE | {"http"}))
    if http is None:
        raise UnknownElement("nginx config has no http block")

    http_dir = {}
    servers = []
    http_headers = []
    http_sub_filters = []
    http_sftypes = None
    http_sfonce = None
    raw_servers = []
    for name, args, children in http[1]:
        if name == "server":
            raw_servers.append((args, children))
        elif name in ("add_header",):
            if len(args) >= 2 and args[0] == "X-Fallback-Proxy":
                http_dir["add_x_fallback"] = args[1]
            else:
                # other add_header directives do not affect routing; ignore
                pass
        elif name == "proxy_intercept_errors":
            http_dir["proxy_intercept_errors"] = (args == ["on"])
        elif name == "recursive_error_pages":
            http_dir["recursive_error_pages"] = (args == ["on"])
        elif name == "sub_filter_once":
            http_sfonce = args[0]
        elif name == "sub_filter_types":
            http_sftypes = args
        elif name == "sub_filter":
            http_sub_filters.append([args[0], args[1]])
        elif name == "proxy_set_header":
            http_headers.append([args[0], args[1] if len(args) > 1 else ""])
        elif name in ("proxy_connect_timeout", "proxy_read_timeout"):
            http_dir[name] = args[0]
        elif name in _HTTP_SAFE:
            continue
        else:
            raise UnknownElement(_err_guidance("http", name, _HTTP_SAFE | {
                "server", "add_header", "proxy_intercept_errors", "recursive_error_pages",
                "sub_filter_once", "sub_filter_types", "sub_filter", "proxy_set_header",
                "proxy_connect_timeout", "proxy_read_timeout",
            }))

    http_dir.setdefault("proxy_intercept_errors", False)
    http_dir.setdefault("recursive_error_pages", False)
    http_dir["proxy_intercept_errors"] = http_dir["proxy_intercept_errors"]
    default_sftypes = http_sftypes or ["text/html"]
    default_sfonce = http_sfonce or "on"

    for sargs, schildren in raw_servers:
        names = []
        sub_filters = list(http_sub_filters)
        sftypes = list(default_sftypes)
        sfonce = default_sfonce
        server_headers = []
        raw_locs = []
        for name, args, children in schildren:
            if name == "server_name":
                names.extend(args)
            elif name == "listen":
                continue
            elif name == "sub_filter":
                sub_filters.append([args[0], args[1]])
            elif name == "sub_filter_types":
                sftypes = list(args)
            elif name == "sub_filter_once":
                sfonce = args[0]
            elif name == "proxy_set_header":
                server_headers.append([args[0], args[1] if len(args) > 1 else ""])
            elif name == "if":
                # Logging-only init in #3657: if ($saved_uri = "") { set $saved_uri $uri; }
                flat = " ".join(args)
                if "saved_uri" not in flat or children is None:
                    raise UnknownElement(
                        f"server {names}: only the saved_uri logging if-block is supported, got {args!r}"
                    )
                for n2, a2, c2 in children:
                    if n2 != "set" or c2 is not None or a2[:1] != ["$saved_uri"]:
                        raise UnknownElement(
                            f"server {names}: unsupported directive inside server if: {n2} {a2!r}"
                        )
                continue
            elif name == "set":
                # Logging-only server init (#3657 follow-up): set $saved_uri $uri;
                if args[:1] != ["$saved_uri"] or len(args) != 2:
                    raise UnknownElement(
                        f"server {names}: only set $saved_uri is supported at server level, got {args!r}"
                    )
                continue
            elif name == "location":
                if children is None:
                    raise UnknownElement("location must be a block")
                raw_locs.append((args, children))
            elif name in _SERVER_SAFE:
                continue
            else:
                raise UnknownElement(_err_guidance(f"server {names}", name, _SERVER_SAFE | {
                    "sub_filter", "sub_filter_types", "sub_filter_once",
                    "proxy_set_header", "location", "if", "set",
                }))
        if not names:
            raise UnknownElement("server block without server_name")
        locations = []
        for largs, lchildren in raw_locs:
            locations.append(_parse_location(
                largs, lchildren, sub_filters, sftypes, sfonce,
                http_headers, server_headers,
            ))
        servers.append({
            "name": names,
            "sub_filters": sub_filters,
            "sub_filter_types": sftypes,
            "sub_filter_once": sfonce,
            "locations": locations,
        })

    return {
        "add_x_fallback": http_dir.get("add_x_fallback"),
        "proxy_intercept_errors": bool(http_dir["proxy_intercept_errors"]),
        "recursive_error_pages": bool(http_dir["recursive_error_pages"]),
        "proxy_connect_timeout": http_dir.get("proxy_connect_timeout"),
        "proxy_read_timeout": http_dir.get("proxy_read_timeout"),
        "default_sub_filter_types": default_sftypes,
        "default_sub_filter_once": default_sfonce,
        "servers": servers,
    }


def _parse_location(largs, children, server_sub_filters, server_sftypes, server_sfonce,
                    http_headers, server_headers):
    if not largs:
        raise UnknownElement("location without match expression")
    if largs[0].startswith("@"):
        kind, pattern, name = "named", None, largs[0]
    elif largs[0] == "~":
        kind, pattern, name = "regex", largs[1], None
    elif largs[0] == "~*":
        kind, pattern, name = "regex_ci", largs[1], None
    elif largs[0] == "=":
        kind, pattern, name = "exact", largs[1], None
    else:
        kind, pattern, name = "prefix", largs[0], None
    loc_name = name
    if kind in ("regex", "regex_ci"):
        try:
            re.compile(pattern)
        except re.error as exc:
            raise UnknownElement(
                f"location regex {pattern!r} is not valid Python regex ({exc}); "
                "model uses Python re as a bounded approximation of PCRE"
            ) from exc

    sets = []
    proxy_pass = None
    proxy_ssl_name = None
    proxy_read_timeout = None
    proxy_connect_timeout = None
    error_pages = []
    if_return = None
    top_return = None
    internal_flag = False
    own_headers = []
    own_sub_filters = []
    sftypes = None
    sfonce = None
    for name, args, c in children:
        if name == "set":
            if len(args) != 2:
                raise UnknownElement(f"location {name or pattern}: malformed set {args!r}")
            sets.append([args[0], args[1]])
        elif name == "proxy_pass":
            if len(args) != 1:
                raise UnknownElement(f"location {name or pattern}: malformed proxy_pass {args!r}")
            proxy_pass = args[0]
        elif name == "proxy_ssl_name":
            proxy_ssl_name = args[0]
        elif name in ("proxy_read_timeout", "proxy_connect_timeout"):
            if name == "proxy_read_timeout":
                proxy_read_timeout = args[0]
            else:
                proxy_connect_timeout = args[0]
        elif name == "proxy_set_header":
            own_headers.append([args[0], args[1] if len(args) > 1 else ""])
        elif name == "error_page":
            codes, target = _codes(args)
            error_pages.append({"codes": codes, "target": target})
        elif name == "if":
            if c is None:
                raise UnknownElement("if must be a block")
            cond = _follow_cond(args, f"location {name or pattern}")
            rets = []
            for n2, a2, c2 in c:
                if n2 == "return":
                    if c2 is not None or len(a2) not in (1, 2):
                        raise UnknownElement(f"unsupported return {a2!r}")
                    rets.append(("return", (a2[0], a2[1] if len(a2) == 2 else None)))
                elif n2 == "rewrite":
                    if c2 is not None or len(a2) < 2:
                        raise UnknownElement(f"unsupported rewrite {a2!r}")
                    if len(a2) >= 3 and a2[2] != "last":
                        raise UnknownElement(f"unsupported rewrite flag {a2[2]!r}")
                    rets.append(("rewrite", a2[1]))
                else:
                    raise UnknownElement(
                        f"unsupported directive {n2!r} inside if; only return is supported"
                    )
            if len(rets) != 1:
                raise UnknownElement("if block must contain exactly one return")
            if if_return is not None:
                raise UnknownElement("multiple if blocks in one location are unsupported")
            if rets[0][0] == "return":
                rc, rexpr = rets[0][1]
                if_return = {"cond": cond, "action": "return", "return_code": rc, "return_expr": rexpr}
            else:
                if_return = {"cond": cond, "action": "rewrite", "target": rets[0][1]}
        elif name == "return":
            if c is not None or len(args) != 2:
                raise UnknownElement(f"unsupported top-level return {args!r}")
            if top_return is not None:
                raise UnknownElement("multiple top-level return directives in one location")
            top_return = {"code": args[0], "expr": args[1]}
        elif name == "internal":
            if args:
                raise UnknownElement(f"internal takes no arguments, got {args!r}")
            internal_flag = True
        elif name == "sub_filter":
            if c is not None or len(args) != 2:
                raise UnknownElement(f"malformed sub_filter {args!r}")
            own_sub_filters.append([args[0], args[1]])
        elif name == "sub_filter_types":
            sftypes = list(args)
        else:
            raise UnknownElement(_err_guidance(
                f"location {name or pattern}", name,
                _LOCATION_SUPPORTED | {"proxy_ssl_name", "proxy_connect_timeout"},
            ))
    if proxy_pass is None and top_return is None:
        raise UnknownElement(f"location {name or pattern} has neither proxy_pass nor return")
    if proxy_pass is not None and top_return is not None:
        raise UnknownElement(f"location {name or pattern} has both proxy_pass and return")
    if proxy_pass is not None and not proxy_pass.startswith("$") and not proxy_pass.startswith("http"):
        raise UnknownElement(
            f"location {name or pattern}: unsupported proxy_pass target {proxy_pass!r}; "
            "only literal https:// or variable targets are modeled"
        )
    if sftypes is None:
        sftypes = list(server_sftypes)
    if sfonce is None:
        sfonce = server_sfonce
    if own_sub_filters:
        sub_filters = own_sub_filters
    else:
        sub_filters = list(server_sub_filters)
    if own_headers:
        headers = own_headers
    elif server_headers:
        headers = server_headers
    else:
        headers = http_headers
    accept_encoding_empty = any(n.lower() == "accept-encoding" and v == "" for n, v in headers)
    host_expr = next((v for n, v in headers if n.lower() == "host"), None)
    return {
        "kind": kind,
        "pattern": pattern,
        "name": loc_name,
        "sets": sets,
        "proxy_pass": proxy_pass,
        "return": top_return,
        "proxy_ssl_name": proxy_ssl_name,
        "proxy_read_timeout": proxy_read_timeout or None,
        "proxy_connect_timeout": proxy_connect_timeout or None,
        "if_return": if_return,
        "internal": internal_flag,
        "error_pages": error_pages,
        "headers": headers,
        "host_header": host_expr,
        "accept_encoding_empty": accept_encoding_empty,
        "sub_filters": sub_filters,
        "sub_filter_types": sftypes,
        "sub_filter_once": sfonce,
    }
