"""Parser fixtures: strict nginx/squid subset parsing and unknown-element errors."""
import sys
import unittest
from pathlib import Path

BASE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BASE))

from fbmodel.nginx import UnknownElement, parse_nginx, tokenize  # noqa: E402
from fbmodel.squid import parse_squid  # noqa: E402

NGINX = r"""
worker_processes 2;
http {
    add_header X-Fallback-Proxy "1" always;
    proxy_intercept_errors on;
    recursive_error_pages on;
    sub_filter_once off;
    proxy_set_header Connection "";
    proxy_connect_timeout 10s;
    proxy_read_timeout 30m;
    server {
        listen 127.0.0.1:8443 ssl;
        server_name example.test;
        set $saved_uri $uri;
        location = /__passthrough {
            internal;
            if ($saved_redirect_location = "") { return 502; }
            return 302 $saved_redirect_location;
        }
        sub_filter 'https://a.test/x/' 'https://b.test/x/';
        location ~ ^/html/(.*)$ {
            set $target "https://up.test/$1$is_args$args";
            proxy_pass $target;
            proxy_set_header Host up.test;
            proxy_set_header Accept-Encoding "";
            error_page 502 503 504 = @fb;
            error_page 301 302 303 307 308 = @follow;
        }
        location @follow {
            set $saved_redirect_location $upstream_http_location;
            if ($saved_redirect_location !~* "^https://(ok\.test)/") {
                rewrite ^ /__passthrough last;
            }
            proxy_pass $saved_redirect_location;
            proxy_set_header Host $proxy_host;
            proxy_set_header Accept-Encoding "";
            error_page 502 503 504 = @fb;
            error_page 301 302 303 307 308 = @follow;
        }
        location @fb {
            proxy_pass https://origin.test$request_uri;
            proxy_set_header Host origin.test;
            proxy_set_header Accept-Encoding "";
        }
        location / {
            proxy_pass https://origin.test$request_uri;
            proxy_set_header Host origin.test;
        }
    }
}
"""

SQUID = r"""
acl CONNECT method CONNECT
acl fallback_dom dstdomain example.test
acl fallback_paths urlpath_regex -i ^/ok(/|$)
acl fallback_methods method GET HEAD
acl hc_repo dstdomain .huaweicloud.com
acl mutable urlpath_regex -i ^/dists/ ^/repodata/
acl by_hash urlpath_regex -i /by-hash/
acl pip_metadata urlpath_regex -i \.(whl|zip)\.metadata$
acl immutable_file urlpath_regex -i \.(whl|zip)$|/by-hash/
acl registry dstdomain .docker.io
cache_peer 127.0.0.1 parent 8443 0 no-query no-digest originserver tls name=fallback_proxy
cache_peer_access fallback_proxy deny CONNECT
cache_peer_access fallback_proxy allow fallback_dom fallback_methods
cache_peer_access fallback_proxy allow fallback_dom fallback_paths fallback_methods
cache_peer_access fallback_proxy deny all
never_direct allow fallback_dom fallback_methods !CONNECT
never_direct allow registry
url_rewrite_program /bin/sh /etc/squid/rewrite-helper.sh
refresh_pattern -i \.whl$ 10080 100% 525600 ignore-reload override-expire ignore-no-store
refresh_pattern -i repo\.huaweicloud\.com/.*/simple/ 0 20% 4320 ignore-private ignore-reload
refresh_pattern . 0 0% 0 refresh-ims
cache deny hc_repo mutable !by_hash
cache deny pip_metadata
"""


class NginxParserTest(unittest.TestCase):
    def test_parse_policy_fields(self):
        ast = parse_nginx(NGINX)
        self.assertEqual(ast["add_x_fallback"], "1")
        self.assertTrue(ast["proxy_intercept_errors"])
        self.assertTrue(ast["recursive_error_pages"])
        self.assertEqual(ast["default_sub_filter_once"], "off")
        srv = ast["servers"][0]
        self.assertEqual(srv["name"], ["example.test"])
        self.assertEqual(srv["sub_filters"], [["https://a.test/x/", "https://b.test/x/"]])
        exact = next(l for l in srv["locations"] if l["kind"] == "exact")
        self.assertEqual(exact["pattern"], "/__passthrough")
        self.assertTrue(exact["internal"])
        self.assertEqual(exact["if_return"]["cond"]["op"], "=")
        self.assertEqual(exact["if_return"]["return_code"], "502")
        self.assertIsNone(exact["if_return"]["return_expr"])
        self.assertEqual(exact["return"], {"code": "302", "expr": "$saved_redirect_location"})
        follow = next(l for l in srv["locations"] if l["name"] == "@follow")
        self.assertEqual(follow["if_return"]["action"], "rewrite")
        self.assertEqual(follow["if_return"]["target"], "/__passthrough")
        # regex escapes inside quoted if-conditions must be preserved
        self.assertIn(r"ok\.test", follow["if_return"]["cond"]["regex"])
        # server-level sub_filter inherited by locations; AE only where set
        html = next(l for l in srv["locations"] if l["kind"] == "regex" and l["pattern"].startswith("^/html/"))
        self.assertEqual(html["sub_filters"], srv["sub_filters"])
        self.assertTrue(html["accept_encoding_empty"])
        fb = next(l for l in srv["locations"] if l["name"] == "@fb")
        self.assertTrue(fb["accept_encoding_empty"])
        # http-level proxy_set_header is NOT inherited once a location sets its own headers
        self.assertNotIn(["Connection", ""], html["headers"])

    def test_unknown_location_directive_fails_strict(self):
        bad = NGINX.replace("proxy_pass $target;", "proxy_cache mycache;\n            proxy_pass $target;", 1)
        with self.assertRaises(UnknownElement) as ctx:
            parse_nginx(bad)
        self.assertIn("Extend fbmodel/nginx.py", str(ctx.exception))

    def test_unknown_error_page_form_fails_strict(self):
        bad = NGINX.replace("error_page 502 503 504 = @fb;", "error_page 404 =200 /fallback.html;", 1)
        with self.assertRaises(UnknownElement):
            parse_nginx(bad)

    def test_unknown_if_operator_fails_strict(self):
        bad = NGINX.replace("!~*", "!~~", 1)
        with self.assertRaises(UnknownElement):
            parse_nginx(bad)

    def test_tokenizer_keeps_regex_escapes(self):
        toks = tokenize('if ($x !~* "^https://(a\\.test)/") { return 302 $x; }')
        self.assertIn(r"^https://(a\.test)/", " ".join(toks))


class SquidParserTest(unittest.TestCase):
    def test_parse_routing_and_cache(self):
        ast = parse_squid(SQUID)
        self.assertTrue(ast["helper_loaded"])
        self.assertEqual(ast["cache_peer"]["port"], 8443)
        self.assertEqual(ast["acl_defs"]["fallback_dom"]["domains"], ["example.test"])
        self.assertEqual(ast["acl_defs"]["fallback_methods"]["methods"], ["GET", "HEAD"])
        self.assertEqual(ast["acl_defs"]["fallback_paths"]["regexes"], ["^/ok(/|$)"])
        self.assertEqual(ast["acl_defs"]["mutable"]["regexes"], ["^/dists/", "^/repodata/"])
        self.assertEqual(len(ast["cache"]["cache_deny"]), 2)
        self.assertEqual(ast["cache"]["refresh_patterns"][0]["max"], 525600)
        self.assertEqual(ast["cache"]["refresh_patterns"][-1]["regex"], ".")

    def test_unknown_referenced_acl_fails_strict(self):
        bad = SQUID.replace("never_direct allow registry", "never_direct allow missing_acl")
        with self.assertRaises(UnknownElement) as ctx:
            parse_squid(bad)
        self.assertIn("not defined", str(ctx.exception))

    def test_unrecognized_line_fails_strict(self):
        bad = SQUID + "\nmagic_new_directive on"
        with self.assertRaises(UnknownElement) as ctx:
            parse_squid(bad)
        self.assertIn("unrecognized squid.conf line", str(ctx.exception))


if __name__ == "__main__":
    unittest.main()
