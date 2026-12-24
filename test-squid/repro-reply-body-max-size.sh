#!/usr/bin/env bash
# 验证 reply_body_max_size（P9）：超限冷请求返回 403，且源站停止回传。
#
# 前提：runner 已注入 squid 代理（HTTP(S)_PROXY）。脚本在本 pod 启动 mock origin，
# 通过 pod IP 访问，使其经 squid 回源；不使用外部域，避免白名单/缓存干扰。
# 判定：
#   1. 小对象 /small 经 squid 返回 200；
#   2. >400MiB 对象 /over 返回 403，且源站记录显示提前 BrokenPipe/ConnectionReset、
#      sent < 1MiB（quick_abort_min/max=0 生效；若仍为 -1 会继续发送）。
# 退出码 0=通过，1=失败，2=SKIP（无 python3 / 无代理）。
set -euo pipefail

PORT="${PORT:-18092}"
LIMIT_MB="${LIMIT_MB:-400}"
# Squid 的 MB 按 2^20 解析；声明体 = limit + 1 字节。
DECLARED=$(( LIMIT_MB * 1024 * 1024 + 1 ))
# 源站最多发送 2MiB；即使 Squid 未中止，脚本也能在有限时间结束并判失败。
CAP_BYTES="${CAP_BYTES:-2097152}"
RESULTS="${RESULTS:-/tmp/repro-reply-body-max-size}"
PX="${PX:-${HTTP_PROXY:-${http_proxy:-${HTTPS_PROXY:-${https_proxy:-}}}}}"

if ! command -v python3 >/dev/null 2>&1; then
    echo "⚠️ 无 python3，SKIP"
    exit 2
fi
if [ -z "$PX" ]; then
    echo "❌ 未找到 HTTP(S)_PROXY（runner 未注入 squid），用例无效"
    exit 1
fi

mkdir -p "$RESULTS"
rm -f "$RESULTS/origin.jsonl" "$RESULTS/over.headers" "$RESULTS/over.body" "$RESULTS/origin.log"
export PORT DECLARED CAP_BYTES ORIGIN_LOG="$RESULTS/origin.jsonl"

cat > "$RESULTS/origin.py" <<'PY'
import http.server
import json
import os
import time

PORT = int(os.environ["PORT"])
DECLARED = int(os.environ["DECLARED"])
CAP_BYTES = int(os.environ["CAP_BYTES"])
LOG = os.environ["ORIGIN_LOG"]


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/small":
            body = b"small-body"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
            return
        if path != "/over":
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        t0 = time.time()
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(DECLARED))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        sent = 0
        err = None
        try:
            chunk = b"B" * 16384
            while sent < CAP_BYTES:
                self.wfile.write(chunk)
                self.wfile.flush()
                sent += len(chunk)
                time.sleep(0.05)
        except Exception as exc:
            err = repr(exc)
        with open(LOG, "a") as f:
            f.write(json.dumps({
                "path": path,
                "declared": DECLARED,
                "sent": sent,
                "cap": CAP_BYTES,
                "err": err,
                "elapsed": round(time.time() - t0, 3),
            }) + "\n")


class Server(http.server.ThreadingHTTPServer):
    allow_reuse_address = True


Server(("0.0.0.0", PORT), Handler).serve_forever()
PY

python3 "$RESULTS/origin.py" > "$RESULTS/origin.log" 2>&1 &
OPID=$!
cleanup() {
    kill "$OPID" 2>/dev/null || true
    wait "$OPID" 2>/dev/null || true
}
trap cleanup EXIT

# 等 mock origin 就绪（直连本机，不经过代理）
for _ in $(seq 1 20); do
    if curl --noproxy '*' -sS --max-time 1 "http://127.0.0.1:$PORT/small" >/dev/null 2>&1; then
        break
    fi
    sleep 0.2
done
if ! curl --noproxy '*' -sS --max-time 1 "http://127.0.0.1:$PORT/small" >/dev/null 2>&1; then
    echo "❌ mock origin 未就绪"
    cat "$RESULTS/origin.log"
    exit 1
fi

IP="${POD_IP:-}"
if [ -z "$IP" ]; then
    IP=$( (hostname -i 2>/dev/null || true) | tr ' ' '\n' | grep -v '^127\.' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)
fi
if [ -z "$IP" ]; then
    IP=$( (hostname -I 2>/dev/null || true) | tr ' ' '\n' | grep -v '^127\.' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)
fi
if [ -z "$IP" ]; then
    IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)
fi
if [ -z "$IP" ]; then
    echo "❌ 无法获取 runner pod IP（squid 需要回源到本 pod）"
    exit 1
fi
RUN_ID="$(date +%s)-$$"
BASE="http://${IP}:${PORT}"
echo "== mock origin=${BASE} proxy=${PX} =="

small_code=$(env -u NO_PROXY -u no_proxy curl -x "$PX" -sS --max-time 10 -o /dev/null -w '%{http_code}' "$BASE/small?run=$RUN_ID")
echo "small: http_code=$small_code"
if [ "$small_code" != "200" ]; then
    echo "❌ 小对象未经 squid 正常返回 200（got $small_code）"
    exit 1
fi

set +e
over_code=$(env -u NO_PROXY -u no_proxy curl -x "$PX" -sS --max-time 15 \
    -D "$RESULTS/over.headers" -o "$RESULTS/over.body" \
    -w '%{http_code}' "$BASE/over?run=$RUN_ID")
over_rc=$?
set -e
echo "over: http_code=$over_code curl_rc=$over_rc"
if [ "$over_code" != "403" ]; then
    echo "❌ 超限请求未返回 403（got ${over_code}）"
    exit 1
fi

# 等源站记录出现（源站在断开/写失败时写日志）
for _ in $(seq 1 30); do
    [ -s "$RESULTS/origin.jsonl" ] && break
    sleep 0.25
done
if [ ! -s "$RESULTS/origin.jsonl" ]; then
    echo "❌ 源站未在 7.5s 内结束连接（可能仍在后台发送）"
    exit 1
fi

python3 - "$RESULTS/origin.jsonl" <<'PY'
import json
import sys

path = sys.argv[1]
lines = [ln for ln in open(path) if ln.strip()]
rec = json.loads(lines[-1])
print("origin:", json.dumps(rec, ensure_ascii=False))
if rec.get("path") != "/over":
    raise SystemExit("❌ 源站记录不是 /over")
if rec.get("sent", 1 << 60) >= 1024 * 1024:
    raise SystemExit("❌ 源站发送 %s 字节，未在 1MiB 内停止" % rec.get("sent"))
if rec.get("err") is None:
    raise SystemExit("❌ 源站没有观察到连接中断错误（可能仍在发送/达到上限）")
print("✅ 超限请求返回 403，且源站已提前停止（sent=%d err=%s）" % (rec["sent"], rec["err"]))
PY

if grep -qi 'ERR_TOO_BIG' "$RESULTS/over.body"; then
    echo "✅ 403 响应体包含 ERR_TOO_BIG"
else
    echo "⚠️ 403 响应体未包含 ERR_TOO_BIG（仅记录）"
fi
