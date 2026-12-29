#!/usr/bin/env bash
# =============================================================================
# repro-gitcdn-upstream-stall.sh —— G6：上游读 stall 时 git-cdn 限时失败（PR #52）
#
# 背景：上游连上后静默不回包（LB 回收连接、中间盒砍流）时，旧版 proxify 协程会
# 永久 park，客户端 git 请求无限挂死（issue #51）。PR #52 改为：无 body 的 GET
# 每次最多等 UPSTREAM_SOCK_READ_TIMEOUT（默认 60s），读超时按 UPSTREAM_RETRY_MAX
# （默认 3）指数退避重试，预算耗尽立即 502。
#
# 为什么是手动用例：stall 只能从上游侧注入。CI runner 没有集群权限；git-cdn
# 镜像里没有 iptables，chart 又 drop ALL capabilities，无法在容器内 DROP 上游。
#
# 做法（全程不碰在线实例）：
#   1) 起临时 pod「静默上游」：accept 连接后既不读也不回包
#   2) 起临时 pod git-cdn：GITSERVER_UPSTREAM 指向静默上游，镜像默认取在线
#      deploy/git-cdn 正在跑的那个（即待测镜像）
#   3) 用 git UA 请求 info/refs（浏览器 UA 会被 308 跳到上游，测不到代理路径）
#   4) 断言：返回 502；总耗时落在「(RETRY_MAX+1)×READ_TIMEOUT + 退避」预算内；
#      日志有 "upstream read timeout, retrying" ×RETRY_MAX 和 "giving up"；
#      静默上游 accept 次数 = RETRY_MAX+1
#   5) trap 清理两个 pod（失败也清）
#
# 用法：
#   KUBECONFIG=~/.kube/gy-006.yaml bash test-squid/repro-gitcdn-upstream-stall.sh
#   IMAGE=<repo>:<tag> KUBECONFIG=... bash test-squid/repro-gitcdn-upstream-stall.sh
#   FAST=1 KUBECONFIG=... bash test-squid/repro-gitcdn-upstream-stall.sh   # 5s/1 次重试冒烟
#
# 环境变量：
#   KUBECONFIG（必需）
#   NAMESPACE   测试 pod 所在命名空间（默认 git-cdn）
#   IMAGE       待测镜像（默认读在线 deploy/git-cdn 的 image）
#   READ_TIMEOUT=60 RETRY_MAX=3 BACKOFF_START=1.0  仅用于计算预算和断言次数；
#               默认不覆盖容器 env，验证的是镜像默认值
#   FAST=1      给临时 pod 设 UPSTREAM_SOCK_READ_TIMEOUT=5、UPSTREAM_RETRY_MAX=1、
#               UPSTREAM_RETRY_BACKOFF_START=0.5，总耗时约 11s（不验证默认预算）
#   REPO_PATH   请求的仓库路径（默认 octocat/Hello-World.git，冷缓存）
#   KEEP=1      保留现场（不删 pod），排查用
#
# 退出码：0=PASS；1=FAIL；2=SKIP（缺 kubectl/KUBECONFIG/无创建 pod 的 RBAC）
# =============================================================================
set -uo pipefail

NS="${NAMESPACE:-git-cdn}"
REPO_PATH="${REPO_PATH:-octocat/Hello-World.git}"
FAST="${FAST:-0}"
KEEP="${KEEP:-0}"
READ_TIMEOUT="${READ_TIMEOUT:-60}"
RETRY_MAX="${RETRY_MAX:-3}"
BACKOFF_START="${BACKOFF_START:-1.0}"

log() { echo "[$(date '+%H:%M:%S')] $*"; }
kc() { kubectl -n "$NS" "$@"; }

skip() { log "SKIP: $*"; exit 2; }
fail() { log "FAIL: $*"; exit 1; }

command -v kubectl >/dev/null 2>&1 || skip "未找到 kubectl"
if [ -z "${KUBECONFIG:-}" ] || [ ! -r "$KUBECONFIG" ]; then
    skip "KUBECONFIG 未设置或不可读"
fi

kc get deploy git-cdn >/dev/null 2>&1 || skip "命名空间 $NS 下没有 deploy/git-cdn"
kc auth can-i create pods >/dev/null 2>&1 || skip "当前 kubeconfig 无创建 pod 权限"
[ "$(kc auth can-i create pods 2>/dev/null)" = "yes" ] || skip "当前 kubeconfig 无创建 pod 权限"

IMAGE="${IMAGE:-$(kc get deploy git-cdn -o jsonpath='{.spec.template.spec.containers[0].image}')}"
[ -n "$IMAGE" ] || fail "无法确定待测镜像，请用 IMAGE 显式指定"

if [ "$FAST" = "1" ]; then
    READ_TIMEOUT=5
    RETRY_MAX=1
    BACKOFF_START=0.5
    EXTRA_ENV="
        - name: UPSTREAM_SOCK_READ_TIMEOUT
          value: \"$READ_TIMEOUT\"
        - name: UPSTREAM_RETRY_MAX
          value: \"$RETRY_MAX\"
        - name: UPSTREAM_RETRY_BACKOFF_START
          value: \"$BACKOFF_START\""
else
    EXTRA_ENV=""
fi

SUFFIX="$(date +%s)-$$"
UPSTREAM_POD="git-cdn-stall-upstream-$SUFFIX"
TEST_POD="git-cdn-stall-test-$SUFFIX"

cleanup() {
    if [ "$KEEP" = "1" ]; then
        log "KEEP=1，保留 pod：$UPSTREAM_POD $TEST_POD"
        return
    fi
    kc delete pod "$UPSTREAM_POD" "$TEST_POD" --ignore-not-found --wait=false >/dev/null 2>&1
}
trap cleanup EXIT

log "镜像=$IMAGE 命名空间=$NS"
log "预期：READ_TIMEOUT=${READ_TIMEOUT}s RETRY_MAX=$RETRY_MAX BACKOFF_START=${BACKOFF_START}s"

# ---------- 1. 静默上游 ----------
kc apply -f - >/dev/null <<EOF || fail "创建静默上游 pod 失败"
apiVersion: v1
kind: Pod
metadata:
  name: $UPSTREAM_POD
  labels:
    app: git-cdn-stall-test
spec:
  restartPolicy: Never
  containers:
    - name: silent
      image: $IMAGE
      command:
        - python3
        - -u
        - -c
        - |
          import socket, threading, time
          s = socket.socket()
          s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
          s.bind(("0.0.0.0", 8080))
          s.listen(64)
          print("silent upstream listening on 8080", flush=True)
          def hold(c, a):
              print("accepted", a, flush=True)
              try:
                  time.sleep(900)
              finally:
                  c.close()
          while True:
              c, a = s.accept()
              threading.Thread(target=hold, args=(c, a), daemon=True).start()
      resources:
        requests:
          cpu: 10m
          memory: 32Mi
        limits:
          cpu: 100m
          memory: 128Mi
EOF

kc wait --for=condition=Ready "pod/$UPSTREAM_POD" --timeout=120s >/dev/null \
    || fail "静默上游 pod 未就绪"
UPSTREAM_IP="$(kc get pod "$UPSTREAM_POD" -o jsonpath='{.status.podIP}')"
[ -n "$UPSTREAM_IP" ] || fail "静默上游 pod 无 IP"
log "静默上游：$UPSTREAM_POD ($UPSTREAM_IP:8080)"

# ---------- 2. 临时 git-cdn ----------
kc apply -f - >/dev/null <<EOF || fail "创建临时 git-cdn pod 失败"
apiVersion: v1
kind: Pod
metadata:
  name: $TEST_POD
  labels:
    app: git-cdn-stall-test
spec:
  restartPolicy: Never
  containers:
    - name: git-cdn
      image: $IMAGE
      args: ["--bind", ":8000"]
      env:
        - name: GITSERVER_UPSTREAM
          value: "http://$UPSTREAM_IP:8080/"
        - name: WORKING_DIRECTORY
          value: "/workdir"
        - name: GUNICORN_WORKER
          value: "1"
        - name: ENFORCE_AUTH
          value: "False"
        - name: PROMETHEUS_ENABLED
          value: "false"
        - name: PROMETHEUS_MULTIPROC_DIR
          value: "/tmp/gitcdn_metrics"
        - name: PACK_CACHE_SIZE_GB
          value: "1"
        - name: WARM_ENABLED
          value: "false"$EXTRA_ENV
      ports:
        - name: http
          containerPort: 8000
      volumeMounts:
        - name: workdir
          mountPath: /workdir
        - name: metrics
          mountPath: /tmp/gitcdn_metrics
  volumes:
    - name: workdir
      emptyDir: {}
    - name: metrics
      emptyDir: {}
EOF

kc wait --for=condition=Ready "pod/$TEST_POD" --timeout=180s >/dev/null \
    || fail "临时 git-cdn pod 未就绪"
live=""
for _ in $(seq 1 20); do
    live="$(kc exec "$TEST_POD" -- curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8000/ 2>/dev/null)"
    [ "$live" = "200" ] && break
    sleep 1
done
[ "$live" = "200" ] || fail "临时 git-cdn 健康检查失败（$live）"
log "临时 git-cdn：$TEST_POD 就绪"

# ---------- 3. 触发并计时 ----------
expected="$(awk -v r="$READ_TIMEOUT" -v n="$RETRY_MAX" -v b="$BACKOFF_START" \
    'BEGIN { e = (n + 1) * r; for (i = 0; i < n; i++) e += b * (2 ^ i); printf "%.1f", e }')"
max_time="$(awk -v e="$expected" 'BEGIN { printf "%d", e * 1.6 + 60 }')"
log "发起请求：repo=$REPO_PATH，预算≈${expected}s，max-time=${max_time}s"

result="$(kc exec "$TEST_POD" -- sh -c \
    "curl -A 'git/2.43.0' -sS -o /tmp/resp -w '%{http_code} %{time_total}' --max-time $max_time 'http://127.0.0.1:8000/$REPO_PATH/info/refs?service=git-upload-pack'" 2>&1)"
code="$(echo "$result" | awk '{print $1}')"
elapsed="$(echo "$result" | awk '{print $2}')"
log "响应：code=$code elapsed=${elapsed}s"

# ---------- 4. 断言 ----------
fails=0
pass() { echo -e "G6\t$1\tPASS\t${elapsed:-0}\t$2"; }
bad()  { echo -e "G6\t$1\tFAIL\t${elapsed:-0}\t$2"; fails=$((fails + 1)); }

[ "$code" = "502" ] && pass "status" "502 Bad Gateway" || bad "status" "期望 502，实际 ${code:-none}"

if awk -v e="$elapsed" -v b="$expected" 'BEGIN { exit !(e >= b * 0.8 && e <= b * 1.6 + 60) }'; then
    pass "budget" "耗时落在预算区间（${expected}s）"
else
    bad "budget" "耗时 ${elapsed}s 不在预算区间（${expected}s）"
fi

logs="$(kc logs "$TEST_POD" 2>/dev/null)"
retries="$(echo "$logs" | grep -c 'upstream read timeout, retrying')"
[ "$retries" -eq "$RETRY_MAX" ] && pass "retry-log" "retrying ×$RETRY_MAX" \
    || bad "retry-log" "retrying 次数 $retries，期望 $RETRY_MAX"
echo "$logs" | grep -q 'upstream read timeout, giving up' && pass "giveup-log" "giving up" \
    || bad "giveup-log" "缺少 giving up 日志"

accepts="$(kc logs "$UPSTREAM_POD" 2>/dev/null | grep -c 'accepted')"
[ "$accepts" -eq "$((RETRY_MAX + 1))" ] && pass "upstream-conns" "上游连接 $accepts 次（首次+$RETRY_MAX 重试）" \
    || bad "upstream-conns" "上游连接 $accepts 次，期望 $((RETRY_MAX + 1))"

if [ "$fails" -ne 0 ]; then
    log "❌ G6 FAIL（$fails 项）"
    log "排查命令：kubectl -n $NS logs $TEST_POD；kubectl -n $NS logs $UPSTREAM_POD"
    [ "$KEEP" = "1" ] && log "已保留 pod，排查后手动删除"
    exit 1
fi

log "✅ G6 PASS"
