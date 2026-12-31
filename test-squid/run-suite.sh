#!/usr/bin/env bash
# =============================================================================
# test-squid run-suite.sh —— squid 功能 + 并发测试主脚本
#
# 说明：
#   - Squid 代理已由 runner / 工作负载 pod 注入（HTTP(S)_PROXY + MITM CA），
#     本脚本【不配置任何代理】，只复用 pod 注入的环境。
#   - 场景阶段化：每个阶段独立计时、失败不影响其它阶段（run_timed 全量记录）。
#   - 通过 --mode 选择阶段组，与 .github/workflows/test-squid.yaml 的各 job 对应：
#       function    —— squid 功能：代理/隧道/MITM、缓存 MISS→HIT、完整性、失败面
#       concurrency —— 并发：同对象阶梯、异对象阶梯、混合工具并行
#       cabundle    —— no_proxy 直连 × CA 注入矩阵（独立脚本 no-proxy-ca-test.sh）
#       pkg         —— dnf/yum 包管理链路（openEuler 基底容器；RHEL 系 CA 注入路径）
#       stale-index —— 索引页陈旧复现（源站 15 天 max-age → squid 长期供旧页，
#                      2026-10-29 triton-ascend post2 构建失败回归守卫）
#       pip-metadata —— PEP 658 metadata 不缓存（编码变体毒化守卫，
#                      2026-10-31 pip hash 校验事故，META R22）
#       gitcdn-unsynced —— git-cdn 无法为未同步 SHA 回源（insteadOf→git-cdn 集群，
#                      2026-11-04 gy-006 checkout 事故；独立脚本 repro-gitcdn-unsynced-sha.sh）
#       apt-byhash  —— apt by-hash 索引长缓存（内容寻址不可变对象，deny 内用
#                      !by_hash 排除例外；chart 0.1.31 / PR #2746，META R24）
#       fallback    —— squid.fallbackProxy 回退代理（W8：fallback 输入 = PyTorch
#                      download.pytorch.org/whl/cpu 与 mirror.sjtu 的 /pytorch-wheels/、
#                      /pypi-packages/，hk-001 等 4-input 集群另有 mirrors.huaweicloud
#                      pypi；rust/crates 已于 2026-12-29 移出 fallback；客户端路径
#                      200/206 + X-Fallback-Proxy: 1 + 内容归一化 + 上游 tier 可达性；
#                      A4 按探测自适应；非 fallback 策略整阶段 SKIP）
#       git-smart   —— squid.fallbackProxy.gitSmart（W9：github / gitcode / atomgit
#                      的 git smart clone/fetch（upload-pack）经 fallback peer → 同 Pod
#                      nginx → git-cdn/git-cdn-gitcode；200 + X-Fallback-Proxy: 1、无
#                      gitCdn 302、客户端 Authorization 透传；push（receive-pack）与
#                      LFS 直连 origin；git-smart-write 用 CQ_GITCODE_TOKEN 实测 GitCode
#                      带凭据 push/LFS 上传/回读/清理；运行时从真实 runner gitconfig 移除
#                      三 host → git-cdn 的 insteadOf（先备份到 artifact）；非 gitSmart
#                      集群整阶段 SKIP）
#
# 用法：
#   bash test-squid/run-suite.sh --mode function
#   bash test-squid/run-suite.sh --mode concurrency
#
# 环境变量（均可覆盖）：
#   RESULTS_DIR   结果目录，默认 /tmp/test-squid-results
#   LADDER        并发度阶梯，默认 "1 4 8 16"
#   HEAVY         1=启用大载荷（~146MB torch wheel，默认 0）
#   URL_SMALL/URL_MED/URL_HEAVY   三档载荷 URL（真实 URL、mock 大小）
#   CATLASS_COMMIT/IB_GIT_PROXY/IB_VLLM_REF   imagebuild 组参数（见下文定义处）
#   OBS_CANN_URL/OBS_CANN_REFERER/OBS_COV_JSON/OBS_COV_TGZ/OBS_ELF_URL/OBS_NEG_URL
#                                             OBS 静态资产通道（见下文定义处）
#   TORCH_INDEX_URL/HF_MIRROR_ENDPOINT/MS_DATASET  tools 组特殊通道参数（见定义处）
#
# 输出（RESULTS_DIR 下）：
#   timings.tsv   阶段<TAB>秒<TAB>状态(0/1/SKIP)<TAB>组
#   probes.tsv    域名探测明细
#   env.txt       注入环境快照
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

MODE="function"
LAYER="runner"   # runner = job 直接跑在 runner pod；container = job 跑进 container: 镜像
while [ $# -gt 0 ]; do
    case "$1" in
        --mode)      MODE="${2:-function}"; shift 2 ;;
        --container) LAYER="container"; shift ;;
        *) echo "未知参数: $1（用法: run-suite.sh --mode function|concurrency [--container]）" >&2; exit 2 ;;
    esac
done

RESULTS_DIR="${RESULTS_DIR:-/tmp/test-squid-results}"
LADDER="${LADDER:-1 4 8 16}"
HEAVY="${HEAVY:-0}"

# 宿主机架构：go/git-lfs/shfmt 的工具链 bootstrap 二进制按此选择
# （a3 等 aarch64 runner 上下载 amd64 会 Exec format error，run 38359549887 实证）
case "$(uname -m)" in
    x86_64)        PKG_ARCH="amd64" ;;
    aarch64|arm64) PKG_ARCH="arm64" ;;
    *)             PKG_ARCH="amd64" ;;
esac

# 载荷 URL：真实路径 + 稳定对象（小 ~200KB / 中 ~1-2MB / 大 ~146MB）
URL_SMALL="${URL_SMALL:-https://repo.huaweicloud.com/ubuntu-ports/dists/noble/Release}"
URL_MED="${URL_MED:-https://repo.huaweicloud.com/ubuntu-ports/dists/noble/main/binary-arm64/Packages.gz}"
URL_HEAVY="${URL_HEAVY:-https://files.pythonhosted.org/packages/78/89/f5554b13ebd71e05c0b002f95148033e730d3f7067f67423026cc9c69410/torch-2.10.0-cp311-cp311-manylinux_2_28_aarch64.whl}"

# imagebuild 组：vllm-ascend Dockerfile.310p 外网流量面复刻参数
#   CATLASS_COMMIT  catlass 子模块 .gitmodules 固定 commit（checkout submodules:recursive 形态）
#   IB_VLLM_REF     vllm tag（Dockerfile VLLM_TAG）；不存在时自动改用最新 tag，避免上游发版打失效 mock
CATLASS_COMMIT="${CATLASS_COMMIT:-41bf90da655bba3c66d0acd7e00abe33960ecfd6}"
IB_VLLM_REF="${IB_VLLM_REF:-v0.11.0}"

# 上游仓库真实 CI 面（2026-10-20，按 sgl-project / vllm-project / volcengine /
# fla-org / hiyouga / alibaba 等仓库 workflow 实测增补）：
#   TORCH_INDEX_URL     torch 官方索引（规则11：pytorch 官方源不重写，经 squid 直通）
#   HF_MIRROR_ENDPOINT  sglang NPU CI 显式 HF_ENDPOINT（真实 CI 现状复刻，见 META R12 注记）
#   MS_DATASET          vllm-ascend / sglang 数据集通道样例（modelscope --dataset）
TORCH_INDEX_URL="${TORCH_INDEX_URL:-https://download.pytorch.org/whl/cpu}"
HF_MIRROR_ENDPOINT="${HF_MIRROR_ENDPOINT:-https://hf-mirror.com}"
MS_DATASET="${MS_DATASET:-vllm-ascend/gsm8k-lite}"

mkdir -p "$RESULTS_DIR"
TSV="$RESULTS_DIR/timings.tsv"
PROBES="$RESULTS_DIR/probes.tsv"
printf 'phase\tseconds\tstatus\tgroup\n' > "$TSV"
printf 'url\thttp_code\tseconds\n' > "$PROBES"

log() { echo "[$(date '+%H:%M:%S')] $*"; }

# 阶段计时封装：任何失败都记录为数据，不中断后续阶段
run_timed() {
    local phase="$1" group="$2"
    shift 2
    local start end status sec
    # 阶段自身的 stdout 落 <phase>.phase.log：多个 tool-* 阶段内部也往
    # $RESULTS_DIR/<同名>.log 写命令输出，若此处复用同名文件，内层重定向会
    # 截断外层的 fd、真实报错被 NUL 覆盖（wlcb-001 run 41178106355 实证）。
    local plog="$RESULTS_DIR/$phase.phase.log"
    start=$(date +%s)
    "$@" > "$plog" 2>&1
    status=$?
    end=$(date +%s)
    sec=$((end - start))
    # exit 2 = SKIP 语义（场景不适用/无缓存头等数据记录，非失败）
    local tsv_status="$status"
    if [ "$status" -eq 2 ]; then tsv_status="SKIP"; fi
    printf '%s\t%s\t%s\t%s\n' "$phase" "$sec" "$tsv_status" "$group" >> "$TSV"
    if [[ $status -eq 0 ]]; then
        log "### [$phase] OK   ${sec}s"
    elif [[ $status -eq 2 ]]; then
        log "### [$phase] SKIP ${sec}s  (数据记录，非失败；tail 见下)"
        tail -n 5 "$plog" | sed 's/^/    | /'
    else
        log "### [$phase] FAIL(exit=$status)  ${sec}s  (tail 见下)"
        tail -n 5 "$plog" | sed 's/^/    | /'
    fi
    return 0
}

sha256_of() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }

# 下载并输出 http_code/耗时（供子阶段内部使用）
curl_get() {  # curl_get <url> <输出文件> [超时秒]
    curl -sS -L --max-time "${3:-120}" -o "$2" -w 'http_code=%{http_code} time=%{time_total}s size=%{size_download}B\n' "$1"
}

# =============================================================================
# function 组阶段
# =============================================================================

# 环境快照：确认 runner pod 注入的 squid 代理环境（只读，不做任何配置）
env-snapshot() {
    {
        echo "---- proxy 相关 env ----"
        env | grep -iE 'proxy|ca_|_ca|ssl_cert|pip_cert' | sort || echo "(无 proxy env)"
        echo "---- 工具版本 ----"
        curl --version | head -1
        git --version
        python3 --version 2>/dev/null || echo "(no python3)"
    } | tee "$RESULTS_DIR/env.txt"
}

# 元自检：响应头必须带 squid 专属证据——Cache-Status: <id>(squid 7.x, RFC 9211) /
# X-Cache-Lookup（老式）/ Via 含 squid 标识，否则整套测试无效。
# 注意不能用任意 Via/X-Cache 判定——ISP/CDN 缓存也会带这些头
# （本地实测电信缓存 via: CHN-...-CACHE 即假阳性）
meta-trace() {
    local headers
    headers=$(curl -sS -L --max-time 30 -o /dev/null -D - "$URL_SMALL")
    echo "$headers" | head -20
    if echo "$headers" | grep -qiE '^cache-status:.*squid|^x-cache-lookup:|^x-squid-error:|via:.*squid'; then
        echo "✅ squid 专属痕迹存在（Cache-Status(squid) / X-Cache-Lookup / Via(squid)）——流量确实经过 squid"
    else
        echo "❌ 响应头无 squid 专属痕迹——流量未经过 squid，整套测试无效"
        echo "   （若 Via/X-Cache 来自其他缓存层，属假阳性，同样判无效）"
        return 1
    fi
}

# 基本代理：http 明文 GET / https CONNECT+MITM CA（curl 不加 -k）
basic-proxy() {
    local http_url="${URL_SMALL/https:\/\//http://}"
    echo "--- http 明文 GET ---"
    curl_get "$http_url" "$RESULTS_DIR/basic-http.out" 60
    echo "--- https CONNECT 隧道 + MITM CA ---"
    # 不加 -k：证书错误会直接非零退出（MITM CA 注入生效的证据）
    curl_get "$URL_SMALL" "$RESULTS_DIR/basic-https.out" 60
    [ -s "$RESULTS_DIR/basic-https.out" ] || { echo "❌ https 响应体为空"; return 1; }
    echo "✅ http/https 全通，MITM CA 链有效（无证书告警）"
}

# 缓存 MISS→HIT：同 URL 二连发，抓 X-Cache-Lookup 头 + 耗时对照
# 均 MISS / 无缓存头 → 记 SKIP（对象不可缓存 ≠ 失败）
cache-hitmiss() {
    local s1 s2 h1 h2 t0 ms1 ms2
    t0=$(date +%s)
    h1=$(curl -sS -L --max-time 120 -o "$RESULTS_DIR/cache-r1.bin" -D "$RESULTS_DIR/cache-r1.headers" "$URL_MED")
    ms1=$(( $(date +%s) - t0 ))
    t0=$(date +%s)
    h2=$(curl -sS -L --max-time 120 -o "$RESULTS_DIR/cache-r2.bin" -D "$RESULTS_DIR/cache-r2.headers" "$URL_MED")
    ms2=$(( $(date +%s) - t0 ))
    # squid 7.x 发 Cache-Status（RFC 9211, detail=miss/hit/mismatch…），
    # 老式 squid 发 X-Cache-Lookup：两种都抓
    s1=$(grep -iE '^(x-cache-lookup|cache-status):' "$RESULTS_DIR/cache-r1.headers" | tail -1 | tr -d '\r' || true)
    s2=$(grep -iE '^(x-cache-lookup|cache-status):' "$RESULTS_DIR/cache-r2.headers" | tail -1 | tr -d '\r' || true)
    echo "第一发(${ms1}s): ${s1:-无缓存头}"
    echo "第二发(${ms2}s): ${s2:-无缓存头}"
    echo "耗时对照: MISS=${ms1}s HIT=${ms2}s"
    if echo "$s2" | grep -qiE 'detail=hit|x-cache-lookup:.*hit'; then
        echo "✅ MISS→HIT 闭环成立"
    elif [ -z "$s1$s2" ]; then
        echo "⚠️ 响应无 Cache-Status/X-Cache 头（可能 TUNNEL 未 bump 或缓存头被抑制）——记录数据，不判失败"
        return 2   # run_timed 记为 SKIP 语义（exit 非 0/1 之外的标记，见汇总口径）
    else
        echo "⚠️ 未呈现 MISS→HIT（$s1 → $s2）——记录数据，不判失败"
        return 2
    fi
}

# 容器层专属：验证用户镜像内 squid CA 信任生效（postStart 灌库三条路径之一）
ca-trust() {
    echo "--- 系统信任库盘点 ---"
    for f in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem; do
        [ -f "$f" ] && echo "$f: $(grep -c 'BEGIN CERTIFICATE' "$f" 2>/dev/null) 个证书"
    done
    echo "--- MITM 链验证（curl 无 -k，失败即 CA 未灌入容器信任库）---"
    if curl -sS --max-time 30 -o /dev/null "$URL_SMALL"; then
        echo "✅ 容器内信任库已含 squid CA（curl 无 -k 验证通过）"
    else
        echo "❌ 容器内 MITM CA 未被信任（postStart 灌库未生效或镜像无 ca-certificates）"
        return 1
    fi
}

# 传输完整性：同载荷独立下载两次 sha256 互比
integrity() {
    local url="$URL_MED" tag="med"
    curl_get "$url" "$RESULTS_DIR/int-$tag-r1.bin" 300 >/dev/null
    curl_get "$url" "$RESULTS_DIR/int-$tag-r2.bin" 300 >/dev/null
    local h1 h2
    h1=$(sha256_of "$RESULTS_DIR/int-$tag-r1.bin")
    h2=$(sha256_of "$RESULTS_DIR/int-$tag-r2.bin")
    echo "h1=${h1:0:16}… h2=${h2:0:16}…"
    if [ -n "$h1" ] && [ "$h1" = "$h2" ]; then
        echo "✅ 两次下载 sha256 一致（MITM 链路无截断/损坏/混源）"
    else
        echo "❌ sha256 不一致"; return 1
    fi
    if [ "${HEAVY:-0}" = "1" ]; then
        echo "--- 大载荷完整性（HEAVY=1）---"
        curl_get "$URL_HEAVY" "$RESULTS_DIR/int-heavy.bin" 900 > "$RESULTS_DIR/int-heavy.stat" 2>&1
        tail -1 "$RESULTS_DIR/int-heavy.stat"
        [ -s "$RESULTS_DIR/int-heavy.bin" ] || return 1
    fi
}

# 失败面：坏域名/拒绝端口应快速干净失败，且 squid 之后仍健康
failure-face() {
    local t0 d1
    echo "--- 不可解析域名（预期 ≤30s 快速失败）---"
    t0=$(date +%s)
    # -f 必须：squid 对坏域回 502 错误页，无 -f 时 curl rc=0（HTTP 事务"成功"）属误判
    curl -sS -f -o /dev/null --max-time 30 "https://no-such-domain-squid-it.invalid/" 2>&1
    d1=$?
    echo "rc=$d1 用时=$(( $(date +%s) - t0 ))s"
    [ "$d1" -ne 0 ] || { echo "❌ 坏域名竟然成功？"; return 1; }
    [ $(( $(date +%s) - t0 )) -le 30 ] || { echo "❌ 坏域名失败耗时 >30s（挂死形态）"; return 1; }
    echo "--- 拒绝端口（127.0.0.1:1，预期快速失败）---"
    t0=$(date +%s)
    curl -sS -o /dev/null --max-time 15 "http://127.0.0.1:1/" 2>&1
    echo "rc=$? 用时=$(( $(date +%s) - t0 ))s"
    echo "--- squid 存活检查：坏请求之后正常请求仍成功 ---"
    curl_get "$URL_SMALL" "$RESULTS_DIR/failure-after.out" 30 >/dev/null || { echo "❌ squid 坏请求后不服务"; return 1; }
    echo "✅ 失败面行为正常，squid 存活"
}

# =============================================================================
# concurrency 组阶段
# =============================================================================

# 并发-同对象：N worker 并发拉同一 URL，全部 sha256 一致 + 0 错误（一票否决）
# 正确后记录聚合吞吐
worker-same() {  # worker <序号> <workdir>
    local i="$1" wd="$2"
    local t0 out rc code
    out="$wd/worker.$i.bin"
    t0=$(date +%s)
    code=$(curl -sS -L --max-time 300 -o "$out" -w '%{http_code}' "$URL_MED" 2>"$wd/worker.$i.err")
    rc=$?
    printf '%s\t%s\t%s\t%s\t%s\n' "$rc" "$code" "$(( $(date +%s) - t0 ))" \
        "$(sha256_of "$out")" "$(wc -c < "$out" 2>/dev/null || echo 0)" > "$wd/worker.$i.out"
}

conc-same-object() {
    local N wd wall t0 hashes n_hash n_fail total_bytes thr p50
    for N in $LADDER; do
        wd="$RESULTS_DIR/same-N$N"; rm -rf "$wd"; mkdir -p "$wd"
        t0=$(date +%s)
        local pids=() i
        for i in $(seq 1 "$N"); do worker-same "$i" "$wd" & pids+=($!); done
        local wrc=0
        for i in "${!pids[@]}"; do wait "${pids[$i]}" || wrc=1; done
        wall=$(( $(date +%s) - t0 ))
        hashes=$(awk -F'\t' '{print $4}' "$wd"/worker.*.out 2>/dev/null | sort -u)
        n_hash=$(echo "$hashes" | grep -c . || true)
        n_fail=$(awk -F'\t' '$1!=0' "$wd"/worker.*.out 2>/dev/null | wc -l)
        if [ "$wrc" -eq 0 ] && [ "$n_hash" -eq 1 ]; then
            total_bytes=$(awk -F'\t' '{s+=$5} END{print s+0}' "$wd"/worker.*.out)
            thr=$(( total_bytes / (wall > 0 ? wall : 1) / 1024 ))
            p50=$(awk -F'\t' '{print $3}' "$wd"/worker.*.out | sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}')
            echo "✅ N=$N 全部签名一致 聚合吞吐≈${thr}KB/s p50=${p50}s 墙钟=${wall}s"
        else
            echo "❌ N=$N 正确性失败（rc=$wrc 签名数=$n_hash 失败数=$n_fail）"; return 1
        fi
    done
}

# 并发-异对象：N worker 拉 URL 池不同变体（query 绕缓存键），聚合吞吐
conc-distinct() {
    local wd="$RESULTS_DIR/distinct"; rm -rf "$wd"; mkdir -p "$wd"
    local pool=("$URL_MED" "$URL_SMALL" "${URL_MED}.index" )  # 3 类对象
    local N t0 wall total_bytes thr
    local maxn
    maxn=$(echo $LADDER | awk '{print $NF}')
    t0=$(date +%s)
    local pids=() i url
    for i in $(seq 1 "$maxn"); do
        url="${pool[$(( (i - 1) % ${#pool[@]} ))]}?w=$i"   # query 变体 → 异缓存键
        ( curl -sS -L --max-time 300 -o "$wd/w$i.bin" -w "w$i rc ok http=%{http_code} %{time_total}s %{size_download}B\n" "$url" \
            > "$wd/w$i.out" 2>&1 || echo "w$i FAIL" >> "$wd/w$i.out" ) &
        pids+=($!)
    done
    local wrc=0
    for i in "${!pids[@]}"; do wait "${pids[$i]}" || wrc=1; done
    wall=$(( $(date +%s) - t0 ))
    total_bytes=$(wc -c "$wd"/w*.bin 2>/dev/null | tail -1 | awk '{print $1}')
    thr=$(( ${total_bytes:-0} / (wall > 0 ? wall : 1) / 1024 ))
    cat "$wd"/w*.out
    if [ "$wrc" -eq 0 ] && ! grep -q FAIL "$wd"/w*.out 2>/dev/null; then
        echo "✅ 异对象并发 N=$maxn 全部成功 聚合吞吐≈${thr}KB/s"
    else
        echo "❌ 异对象并发有失败"; return 1
    fi
}

# 并发-混合工具：pip / git / wget / curl 四类并行（真实 CI 形态）
# 容器内工具可能缺失：缺失记 ⚪ SKIP，不算失败
have() { command -v "$1" >/dev/null 2>&1; }

# git 硬超时兜底（2026-10-30 事故）：容器层 github.com 被 insteadOf 重写到集群内
# git-cdn，而 git-cdn 自身回源 github 经常连不上（TCP 握手即丢），它按
# `aiohttp.ClientTimeout(total=None)` + 10 次退避重试一直挂着，git 客户端本身
# 又没有超时 —— 一条静默上游连接就能让整个 job 挂到小时级（40995187145 的
# tool-git 卡 4h、41016156204 的 checkout 卡 6min 都是这条链）。
# 这里统一包 timeout，超时按失败计：宁可判红也不挂死。
#   GIT_LS_TIMEOUT（默认 60s）  —— ls-remote / fetch 这类元数据操作
#   GIT_OP_TIMEOUT（默认 180s）  —— clone
#   GIT_BIG_TIMEOUT（默认 300s） —— git lfs pull 这类大对象下载
git_to() {  # git_to <秒> <git 命令...>
    local sec="$1"; shift
    if have timeout; then timeout -k 10 "$sec" "$@"; else "$@"; fi
}
GIT_LS_TIMEOUT="${GIT_LS_TIMEOUT:-60}"
GIT_OP_TIMEOUT="${GIT_OP_TIMEOUT:-180}"
GIT_BIG_TIMEOUT="${GIT_BIG_TIMEOUT:-300}"

# busybox wget 经 HTTP 代理访问 https 不发 CONNECT（把 https URL 当绝对 URI 直接
# 丢给代理，squid 侧 abort），上游长期未修 → 任何用它下 https 的用例都必失败，
# 且与 squid/CA/no_proxy 无关，统一记 ⚪ SKIP 而不是红。
# 判定：可执行文件解析后落在 busybox，或 --version 输出含 BusyBox
# （Alpine 默认镜像 /usr/bin/wget -> /bin/busybox）。
wget_is_busybox() {
    have wget || return 1
    local p
    p=$(readlink -f "$(command -v wget)" 2>/dev/null || command -v wget)
    case "$p" in *busybox*) return 0;; esac
    wget --version 2>&1 | head -3 | grep -qi 'busybox'
}

conc-mixed() {
    local wd="$RESULTS_DIR/mixed"; rm -rf "$wd"; mkdir -p "$wd"
    local pids=() rc=0
    # 1 pip：下载小轮子（走真实 index）
    if have python3 && python3 -m pip --version >/dev/null 2>&1; then
        ( python3 -m pip download --no-deps --no-cache-dir -d "$wd/pip" zstandard >"$wd/pip.log" 2>&1 \
            && echo "✅ pip" >>"$wd/verdict" || echo "❌ pip" >>"$wd/verdict" ) & pids+=($!)
    else
        echo "⚪ pip SKIP（镜像无 pip）" >>"$wd/verdict"
    fi
    # 2 git：ls-remote + 浅克隆（容器内 insteadOf 重写 gh-proxy 需认证时，
    #   属环境路由问题非 squid 层问题 → 降级 SKIP）
    if have git; then
        ( git_to "$GIT_LS_TIMEOUT" git ls-remote https://github.com/octocat/Hello-World.git HEAD >"$wd/git-ls.log" 2>&1 \
            && git_to "$GIT_OP_TIMEOUT" git clone --depth 1 --filter=blob:none https://github.com/octocat/Hello-World.git "$wd/clone" >"$wd/git-clone.log" 2>&1 \
            && echo "✅ git" >>"$wd/verdict" \
            || { grep -q "could not read Username" "$wd/git-ls.log" "$wd/git-clone.log" 2>/dev/null \
                && echo "⚪ git SKIP（insteadOf 重写 gh-proxy 需认证，环境路由问题非 squid 层）" >>"$wd/verdict" \
                || echo "❌ git" >>"$wd/verdict"; } ) & pids+=($!)
    else
        echo "⚪ git SKIP（镜像无 git）" >>"$wd/verdict"
    fi
    # 3 wget：直链下载（busybox wget 经代理访 https 必失败且与 squid 无关 → SKIP）
    if ! have wget; then
        echo "⚪ wget SKIP（镜像无 wget）" >>"$wd/verdict"
    elif wget_is_busybox; then
        echo "⚪ wget SKIP（busybox wget 不发 CONNECT，经代理访 https 必失败；上游未修）" >>"$wd/verdict"
    else
        ( wget -q -O "$wd/wget.out" "$URL_SMALL" >"$wd/wget.log" 2>&1 \
            && echo "✅ wget" >>"$wd/verdict" || echo "❌ wget" >>"$wd/verdict" ) & pids+=($!)
    fi
    # 4 curl：与 wget 并发拉同一对象 URL_SMALL（~200KB，稳定小载荷）。
    #   不用 pypi JSON API：pypi host 上 /simple、/packages 是重写域而
    #   /pypi/*/json 不是，语义易混淆，且 1.17MB 在慢出口上 flaky、覆盖与
    #   pip worker 冗余。同对象并发（curl+wget）额外覆盖 R8 工具间同键并发，
    #   结束后 sha256 互校（下方统一做）。
    ( curl -sS --max-time 120 "$URL_SMALL" -o "$wd/curl.out" >"$wd/curl.log" 2>&1 \
        && [ -s "$wd/curl.out" ] \
        && echo "✅ curl" >>"$wd/verdict" || echo "❌ curl" >>"$wd/verdict" ) & pids+=($!)
    local i
    for i in "${!pids[@]}"; do wait "${pids[$i]}" || rc=1; done
    # curl/wget 同对象 sha256 互校（两工具都成功才有意义）
    if [ -s "$wd/curl.out" ] && [ -s "$wd/wget.out" ] \
        && [ "$(sha256_of "$wd/curl.out")" != "$(sha256_of "$wd/wget.out")" ]; then
        echo "❌ curl/wget 同对象 sha256 不一致" >>"$wd/verdict"
        rc=1
    fi
    cat "$wd/verdict"
    grep -q '❌' "$wd/verdict" && return 1
    [ $rc -eq 0 ] || return 1
    echo "✅ 可用工具并行全绿（互不干扰；⚪ 为镜像缺工具，不计失败）"
}

# =============================================================================
# vllm 组阶段（mock vLLM 通信：HF hub 模型下载形态 + OpenAI 兼容 API 形态）
# 自带 mock origin（mock-vllm-origin.py），流量强制经 squid（显式 -x）
# =============================================================================

# 显式代理地址：注入 env 里的 squid（-x 不受 NO_PROXY 影响，127.0.0.1 也走 squid）
PX=""
case "${HTTP_PROXY:-}${http_proxy:-}" in
    "") ;;
    *)  PX="${HTTP_PROXY:-${http_proxy:-}}" ;;
esac

origin_host() {
    # 多级回退取本机 IP：hostname 命令在部分镜像/沙箱中不存在
    local ip
    ip=$(hostname -i 2>/dev/null | awk '{print $1}')
    if [ -z "$ip" ]; then
        # UDP connect 不发包，仅查路由源地址
        ip=$(python3 -c "import socket;s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.connect(('8.8.8.8',53));print(s.getsockname()[0])" 2>/dev/null)
    fi
    if [ -z "$ip" ]; then
        ip=$(ip -4 addr show scope global 2>/dev/null | awk '/inet /{print $2; exit}' | cut -d/ -f1)
    fi
    echo "${ip:-127.0.0.1}"
}

start_origin() {  # <port> <dir> <tag> → 打印 PID
    python3 "$SCRIPT_DIR/mock-vllm-origin.py" --port "$1" --dir "$2" --tag "$3" \
        > "$RESULTS_DIR/origin-$1.log" 2>&1 &
    echo $!
}

px_curl() {  # px_curl <curl 参数…>（无代理 env 时去掉 -x，本地冒烟直连）
    if [ -n "$PX" ]; then
        curl -sS --max-time 60 -x "$PX" "$@"
    else
        curl -sS --max-time 60 "$@"
    fi
}

obs_curl() {  # OBS 静态对象：Range 可快，HEAVY 全量 16MB 级给足 600s
    if [ -n "$PX" ]; then
        curl -sS --max-time 600 -x "$PX" "$@"
    else
        curl -sS --max-time 600 "$@"
    fi
}

wait_origin() {  # <port> 本机直连探活 /health —— 对齐 vllm-ascend e2e/conftest.py:337
                 # （requests.get http://127.0.0.1:8000/health 轮询到 200）。
                 # 探活是脚手架不是被测流量：直连才不会被 squid 的陈旧缓存条目
                 # 假阳性（gy-005/gy003 事故形态），10s 不通视为失败
    local url="http://127.0.0.1:$1/health" i
    for i in $(seq 1 10); do
        curl -sS --max-time 5 "$url" 2>/dev/null | grep -q '"ok"' && return 0
        sleep 1
    done
    return 1
}

# vLLM 模型拉取模拟：ModelScope（首选）/ HF（回退）双通道 —— 元数据小文件 +
# 多 worker 大文件（全量 + Range 断点续传混跑），二轮复拉验证缓存命中
vllm-model-pull() {
    local port=18081
    local mock_dir="/tmp/test-squid-mock/model"
    rm -rf "$mock_dir"
    local run_tag="m-${GITHUB_RUN_ID:-local}-$(date +%s)"
    local pid
    pid=$(start_origin "$port" "$mock_dir" "$run_tag")
    if ! wait_origin "$port"; then
        kill "$pid" 2>/dev/null
        echo "❌ mock origin 起不来（$(cat "$RESULTS_DIR/origin-$port.log" 2>/dev/null | tail -3)）"; return 1
    fi
    local base="http://$(origin_host):$port"
    local manifest="$mock_dir/manifest.json"

    if [ -z "$PX" ]; then
        echo "⚠️ 无代理 env（本地冒烟）：直连 origin 仅验证 mock 逻辑，缓存/代理行为不判"
    fi

    echo "--- 冷启动拉取（vllm-ascend 双通道：ModelScope API + HF resolve，权重并行）---"
    local t0 wall_a
    t0=$(date +%s)
    # 元数据（顺序，ModelScope 通道——vllm-ascend CI 首选 modelscope download）
    local f rc=0 ms_base hf_base
    # Revision / resolve rev 带 run 唯一段（真实 ModelScope repo?Revision=… /
    # HF resolve/{rev}/ 本就是内容寻址）→ 缓存键跨 run 不撞，且同 tag 内容可复现
    ms_base="$base/api/v1/models/qwen/mock-vllm/repo?Revision=$run_tag&FilePath="
    hf_base="$base/qwen/mock-vllm/resolve/$run_tag/"
    for f in config.json tokenizer.json; do
        px_curl -L -o "$RESULTS_DIR/vllm-$f" "$ms_base$f" || rc=1
    done
    # 权重：w1/w2 全量（ModelScope 通道）+ w3/w4 Range 半拉（HF 通道，断点续传形态）
    local pids=() i half seg
    for i in 1 2; do
        f="model-0000$i-of-00002.safetensors"
        ( px_curl -L -o "$RESULTS_DIR/vllm-w$i.bin" "$ms_base$f" || echo FAIL > "$RESULTS_DIR/vllm-w$i.rc" ) & pids+=($!)
    done
    for i in 3 4; do
        f="model-00001-of-00002.safetensors"
        half=$(( $(stat -c%s "$mock_dir/$f") / 2 ))
        seg=$([ "$i" -eq 3 ] && echo "0-$((half - 1))" || echo "$half-")
        ( px_curl -L -r "$seg" -o "$RESULTS_DIR/vllm-w$i.bin" "$hf_base$f" || echo FAIL > "$RESULTS_DIR/vllm-w$i.rc" ) & pids+=($!)
    done
    for i in "${!pids[@]}"; do wait "${pids[$i]}" || rc=1; done
    wall_a=$(( $(date +%s) - t0 ))

    # 完整性：全量 worker sha256 对 manifest；Range worker 校验 206 长度
    local n_bad=0 w h expect
    for i in 1 2; do
        f="model-0000$i-of-00002.safetensors"
        expect=$(python3 -c "import json;print(json.load(open('$manifest'))['$f'])")
        [ -f "$RESULTS_DIR/vllm-w$i.rc" ] && { echo "❌ w$i 下载失败"; n_bad=$((n_bad+1)); continue; }
        h=$(sha256_of "$RESULTS_DIR/vllm-w$i.bin")
        [ "$h" = "$expect" ] || { echo "❌ w$i sha256 不匹配"; n_bad=$((n_bad+1)); }
    done
    for i in 3 4; do
        [ -f "$RESULTS_DIR/vllm-w$i.rc" ] && { echo "❌ w$i Range 拉取失败"; n_bad=$((n_bad+1)); }
    done
    [ "$rc" -eq 0 ] || { echo "❌ 存在 worker 非零退出"; kill "$pid" 2>/dev/null; return 1; }
    [ "$n_bad" -eq 0 ] || { kill "$pid" 2>/dev/null; return 1; }
    echo "✅ 冷拉取 4 worker 全部正确 墙钟=${wall_a}s"

    echo "--- 热复拉（同对象重下，验证 squid 缓存命中）---"
    local hdr wall_b
    t0=$(date +%s)
    # 复拉冷拉阶段的同一个 URL（同 cache key 才可能 HIT）。旧实现用冷拉从未
    # 拉过的 /models/… 路径——同 run 内必 MISS，观测到的"命中"全是跨 run 污染
    hdr=$(px_curl -L -D - -o "$RESULTS_DIR/vllm-hot.bin" \
        "$ms_base/model-00001-of-00002.safetensors" | tr -d '\r')
    wall_b=$(( $(date +%s) - t0 ))
    expect=$(python3 -c "import json;print(json.load(open('$manifest'))['model-00001-of-00002.safetensors'])")
    h=$(sha256_of "$RESULTS_DIR/vllm-hot.bin")
    [ "$h" = "$expect" ] || { echo "❌ 热复拉 sha256 不匹配"; kill "$pid" 2>/dev/null; return 1; }
    local cs
    cs=$(echo "$hdr" | grep -i '^cache-status:' | tail -1)
    echo "热复拉: ${cs:-无缓存头} 用时=${wall_b}s（冷=$wall_a s）"
    if echo "$cs" | grep -q 'hit'; then
        echo "✅ 二轮命中 squid 缓存"
    else
        echo "⚠️ 二轮未呈现命中（记录数据，不判失败）"
    fi
    kill "$pid" 2>/dev/null
    echo "✅ vLLM 模型拉取模拟通过（mock origin 已停）"
}

# vLLM API 通信模拟：OpenAI 兼容端点，同 pod 127.0.0.1 直连 —— 形态对齐真实
# vllm-ascend CI（e2e/conftest.py RemoteOpenAIServer + engine_func_test_robot 各
# test_*：server/client 同 pod，API 流量全部 localhost 直连、从不过代理）。
# 早期版本强行走 squid（pod IP + -x）测的是真实 CI 不存在的拓扑，且是无缓存头
# POST/GET 撞 squid 陈旧缓存事故的根源——已按对照表纠正（见 CASES.md vllm 组）
vllm-api-stream() {
    local port=18082
    local mock_dir="/tmp/test-squid-mock/api"
    rm -rf "$mock_dir"
    local pid
    pid=$(start_origin "$port" "$mock_dir" "a-$(date +%s)")
    if ! wait_origin "$port"; then
        kill "$pid" 2>/dev/null
        echo "❌ mock origin 起不来"; return 1
    fi
    # 同 pod 直连（对齐 conftest.py:337 http://127.0.0.1:8000/health 的 localhost 形态）
    local base="http://127.0.0.1:$port"

    echo "--- GET /v1/models（localhost 直连，原生 requests 形态）---"
    curl -sS --max-time 60 "$base/v1/models" | grep -q '"mock-vllm-model"' || { echo "❌ /v1/models 异常"; kill "$pid" 2>/dev/null; return 1; }

    echo "--- 8 并发流式 POST /v1/chat/completions（SSE 完整性：8 chunk + [DONE]；规模对齐 structured_output 32req/8worker）---"
    local wd="$RESULTS_DIR/vllm-api"; rm -rf "$wd"; mkdir -p "$wd"
    local pids=() i
    for i in $(seq 1 8); do
        ( curl -sS --max-time 60 -N -X POST -H 'Content-Type: application/json' \
            -d '{"model":"mock-vllm-model","stream":true,"max_tokens":8,"messages":[{"role":"user","content":"hi"}]}' \
            "$base/v1/chat/completions" > "$wd/s$i.out" 2>&1 \
          && [ "$(grep -c '^data: {' "$wd/s$i.out")" -eq 8 ] \
          && grep -q 'data: \[DONE\]' "$wd/s$i.out" \
          && echo "✅ s$i" >> "$wd/verdict" || echo "❌ s$i" >> "$wd/verdict" ) & pids+=($!)
    done
    local rc=0 j
    for j in "${!pids[@]}"; do wait "${pids[$j]}" || rc=1; done
    cat "$wd/verdict"

    # X-Request-ID 语义三断言（对齐 engine_func_test_robot/test_request_id.py 的
    # 2×2×2 矩阵：透传回显 endswith + 重复 ID → 400）
    echo "--- 非流式 POST 带 X-Request-Id（响应 id = chatcmpl-{ID} 回显）---"
    curl -sS --max-time 60 -X POST -H 'Content-Type: application/json' \
        -H 'X-Request-Id: squid-it-req-42' \
        -d '{"model":"mock-vllm-model","stream":false,"temperature":0.7,"max_tokens":8,"messages":[{"role":"user","content":"hi"}]}' \
        "$base/v1/chat/completions" > "$wd/nostream.json"
    grep -Eq '"id": *"chatcmpl-squid-it-req-42"' "$wd/nostream.json" \
        || { echo "❌ 非流式响应 id 未回显 X-Request-Id"; kill "$pid" 2>/dev/null; return 1; }
    grep -q '"finish_reason"' "$wd/nostream.json" || { echo "❌ 非流式异常"; kill "$pid" 2>/dev/null; return 1; }
    echo "✅ 非流式 id 回显"

    echo "--- 流式 POST 带 X-Request-Id（chunk id 透传 + [DONE]）---"
    curl -sS --max-time 60 -N -X POST -H 'Content-Type: application/json' \
        -H 'X-Request-Id: stream-rid-7' \
        -d '{"model":"mock-vllm-model","stream":true,"max_tokens":4,"messages":[{"role":"user","content":"hi"}]}' \
        "$base/v1/chat/completions" > "$wd/rid-stream.out"
    grep -Eq '"id": *"chatcmpl-stream-rid-7"' "$wd/rid-stream.out" \
        && grep -q 'data: \[DONE\]' "$wd/rid-stream.out" \
        || { echo "❌ 流式 chunk id 未透传或流不完整"; kill "$pid" 2>/dev/null; return 1; }
    echo "✅ 流式 id 透传"

    echo "--- 重复 X-Request-Id 三连发（重复提交 → 400，vLLM DuplicateRequestError；allow_400：200/400 均合法）---"
    local dup_pids=() k code
    for k in 1 2 3; do
        ( curl -sS --max-time 60 -o "$wd/dup$k.json" -w '%{http_code}' -X POST \
            -H 'Content-Type: application/json' -H 'X-Request-Id: dup-rid-9' \
            -d '{"model":"mock-vllm-model","stream":false,"max_tokens":4,"messages":[{"role":"user","content":"hi"}]}' \
            "$base/v1/chat/completions" > "$wd/dup$k.code" ) & dup_pids+=($!)
    done
    for k in "${!dup_pids[@]}"; do wait "${dup_pids[$k]}" || rc=1; done
    for k in 1 2 3; do
        code=$(cat "$wd/dup$k.code" 2>/dev/null)
        case "$code" in
            200|400) echo "✅ dup$k → $code（合法）" ;;
            *) echo "❌ dup$k → ${code:-无}（期望 200 或 400）"; rc=1 ;;
        esac
    done

    if grep -q '❌' "$wd/verdict"; then kill "$pid" 2>/dev/null; return 1; fi
    [ "$rc" -eq 0 ] || { kill "$pid" 2>/dev/null; return 1; }
    kill "$pid" 2>/dev/null
    echo "✅ vLLM API 通信模拟通过（8 并发流式直连无断流 + X-Request-ID 语义全量）"
}

# =============================================================================
# parity 组（tool-17 全量移植：13 条重写规则内容签名 + 负样本 + 回归守卫）
# runner 不挂 squid-config CM → helper 断言层（tool-17 [A] 层）不可用，
# 只做内容签名层（[B] 层）——R13 环境边界，留档。
# 唯一显式镜像 URL 是负样本（R14：证明判定方法有效，tool-17 NEG-demo 传承）。
# =============================================================================

P_PASS=0; P_FAIL=0

ck_get() {  # name url want_code [magic_hex] [grep_pat] —— GET+range，状态码/魔数/签名三重判
    local name=$1 url=$2 want=${3:-200} magic=${4:-} pat=${5:-}
    local body="$RESULTS_DIR/parity-body" code
    code=$(curl -sS -L --max-time 90 -r 0-65535 -o "$body" -w '%{http_code}' "$url" 2>>"$RESULTS_DIR/parity.log")
    case "$code" in
        "$want"|206) : ;;
        *) echo "✗ $name [$url] GET=$code 期望=$want ← 镜像路径不同构或失效"; P_FAIL=$((P_FAIL+1)); return 1 ;;
    esac
    if [ -n "$magic" ]; then
        local got; got=$(od -An -tx1 -N4 "$body" | tr -d ' \n'); got=${got:0:${#magic}}
        [ "$got" = "$magic" ] || { echo "✗ $name 魔数=$got 期望=$magic（内容形态不对）"; P_FAIL=$((P_FAIL+1)); return 1; }
    fi
    if [ -n "$pat" ] && ! grep -qE "$pat" "$body"; then
        echo "✗ $name 缺签名 /$pat/（同构性破坏）"; P_FAIL=$((P_FAIL+1)); return 1
    fi
    echo "✓ $name GET=$code 签名OK"; P_PASS=$((P_PASS+1))
}

ck_head() {  # 大文件只 HEAD（conda repodata 等百 MB 级）
    local name=$1 url=$2 want=${3:-200} code
    code=$(curl -sSI -L --max-time 60 -o /dev/null -w '%{http_code}' "$url" 2>>"$RESULTS_DIR/parity.log")
    if [ "$code" = "$want" ]; then
        echo "✓ $name HEAD=$code"; P_PASS=$((P_PASS+1))
    else
        echo "✗ $name HEAD=$code 期望=$want ← 不同构或失效"; P_FAIL=$((P_FAIL+1))
    fi
}

ck_conda_zst() {  # name url —— repodata.json.zst 真实下载 64KB + zstd 魔数 + 落点断言
    # 2026-11-13 verl PR #8007 事故（job 131758907076）：conda 26.x 在
    # repodata_use_zst=True 下实际请求 .../repodata.json.zst（60MB 级），经 squid
    # 卡 8 分 19 秒后 urllib3 ReadTimeoutError → conda create 失败。
    # 只 HEAD 普通 repodata.json 拦不住这类「连上了但传不动」，故这里按真实客户端
    # 形态下 Range 64KB：① 120s 内必须完成（000 = 客户端读超时，直接复现事故）；
    # ② zstd 魔数 28b52ffd；③ 落点：rewrite 策略必须是 nju（server: nginx），
    # direct 策略不得是 nginx（origin 走 cloudflare）。
    local name=$1 url=$2
    local hdr="$RESULTS_DIR/parity-$name.hdr" body="$RESULTS_DIR/parity-$name.bin" code t0 t1 sig
    t0=$(date +%s)
    code=$(curl -sS -L --max-time 120 -D"$hdr" -r 0-65535 -o "$body" -w '%{http_code}' \
        "$url" 2>>"$RESULTS_DIR/parity.log")
    t1=$(date +%s)
    case "$code" in
        200|206) : ;;
        000) echo "✗ $name 120s 内未完成（客户端读超时，verl 2026-11-13 事故形态）"; P_FAIL=$((P_FAIL+1)); return 1 ;;
        *) echo "✗ $name GET=$code 期望=206 ← repodata.json.zst 通道异常"; P_FAIL=$((P_FAIL+1)); return 1 ;;
    esac
    local got; got=$(od -An -tx1 -N4 "$body" | tr -d ' \n')
    [ "$got" = "28b52ffd" ] || { echo "✗ $name 魔数=$got 期望=28b52ffd（不是 zstd，落点被改写成目录页？）"; P_FAIL=$((P_FAIL+1)); return 1; }
    sig=$(grep -iE '^(server|content-type):' "$hdr" 2>/dev/null | tr -d '\r' | tr '\n' ' ')
    if [ "$REWRITE_POLICY" = direct ]; then
        if grep -qiE '^server: *nginx' "$hdr" 2>/dev/null; then
            echo "✗ $name 落到 nju（$sig）← direct 策略下被误重写"; P_FAIL=$((P_FAIL+1)); return 1
        fi
        echo "✓ $name GET=$code zstdOK 源站直连（$sig）$((t1-t0))s"; P_PASS=$((P_PASS+1))
    else
        if ! grep -qiE '^server: *nginx' "$hdr" 2>/dev/null; then
            echo "✗ $name 未落到 nju（$sig）← 规则9 未生效或 .json.zst 未覆盖"; P_FAIL=$((P_FAIL+1)); return 1
        fi
        echo "✓ $name GET=$code zstdOK → nju（$sig）$((t1-t0))s"; P_PASS=$((P_PASS+1))
    fi
}

ck_json() {  # name url [must_key] —— 200/206 + 真 JSON 可解析
    # 事故形态（2026-09-20 gy-002）：?mode=json 被重写到镜像目录页 → 拿到 HTML
    # → pre-commit _infer_go_version 抛 JSONDecodeError。只 grep 引号关键字会漏，
    # 这里做 json.load 真解析；不带 range（include=all 响应可达数百 KB，截断会崩）。
    local name=$1 url=$2 key=${3:-}
    local body="$RESULTS_DIR/parity-body" code
    code=$(curl -sS -L --max-time 90 -o "$body" -w '%{http_code}' "$url" 2>>"$RESULTS_DIR/parity.log")
    case "$code" in
        200|206) : ;;
        *) echo "✗ $name [$url] GET=$code（JSON 通道异常）"; P_FAIL=$((P_FAIL+1)); return 1 ;;
    esac
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json,sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if (not sys.argv[2]) or (sys.argv[2] in json.dumps(d)) else 1)' "$body" "$key" 2>/dev/null \
            || { echo "✗ $name JSON 解析失败或缺少 /$key/（重写落点拿到 HTML 目录页？）"; P_FAIL=$((P_FAIL+1)); return 1; }
    else
        grep -q '"version"' "$body" \
            || { echo "✗ $name 缺 /\"version\"/ 签名（python3 缺失，降级 grep 判定）"; P_FAIL=$((P_FAIL+1)); return 1; }
    fi
    echo "✓ $name GET=$code JSON 可解析"; P_PASS=$((P_PASS+1))
}

ck_page() {  # name url —— 下载页守卫：必须 200 + HTML（防 /dl/ 被误改写成 /dl/go*）
    local name=$1 url=$2 body="$RESULTS_DIR/parity-body" code magic
    code=$(curl -sS -L --max-time 60 -o "$body" -w '%{http_code}' "$url" 2>>"$RESULTS_DIR/parity.log")
    magic=$(od -An -tx1 -N4 "$body" 2>/dev/null | tr -d ' \n')
    if [ "$code" != "200" ]; then
        echo "✗ $name [$url] GET=$code 期望=200 ← 下载页被误改写（规则3 应只匹配 /dl/go*）"; P_FAIL=$((P_FAIL+1)); return 1
    fi
    case "$magic" in
        1f8b08*) echo "✗ $name 返回 gzip 二进制而非 HTML ← /dl/ 被误改写"; P_FAIL=$((P_FAIL+1)); return 1 ;;
    esac
    grep -qi '<html' "$body" || { echo "✗ $name 非 HTML 形态（magic=$magic）← /dl/ 被误改写"; P_FAIL=$((P_FAIL+1)); return 1; }
    echo "✓ $name GET=$code HTML 形态（下载页未被误改写）"; P_PASS=$((P_PASS+1))
}

neg_expect_404() {  # 负样本：故意错误映射，期望 404/403
    local name=$1 url=$2 code
    code=$(curl -sS -L --max-time 60 -o /dev/null -w '%{http_code}' "$url" 2>>"$RESULTS_DIR/parity.log")
    case "$code" in
        404|403) echo "✓ NEG-$name → $code（不同构必失效，判定方法有效）"; P_PASS=$((P_PASS+1)) ;;
        *) echo "! NEG-$name → $code（期望 404/403，镜像路径策略可能变化，降级警告不判失败）" ;;
    esac
}

ck_get_inv() {  # name url want_code grep_pat —— direct 策略位：镜像特征必须【缺席】
    local name=$1 url=$2 want=${3:-200} pat=${4:-}
    local body="$RESULTS_DIR/parity-body" code
    code=$(curl -sS -L --max-time 90 -r 0-65535 -o "$body" -w '%{http_code}' "$url" 2>>"$RESULTS_DIR/parity.log")
    case "$code" in
        "$want"|206) : ;;
        *) echo "✗ $name [$url] GET=$code（直连链路异常）"; P_FAIL=$((P_FAIL+1)); return 1 ;;
    esac
    if [ -n "$pat" ] && grep -qE "$pat" "$body"; then
        echo "✗ $name 命中镜像签名 /$pat/（direct 策略下不应重写却重写了，策略漂移）"; P_FAIL=$((P_FAIL+1)); return 1
    fi
    echo "✓ $name GET=$code 无镜像签名（direct 直连策略符合预期）"; P_PASS=$((P_PASS+1))
}

# 规则13 git smart-HTTP：github.com → gh-proxy 前缀式重写（info/refs + git-upload-pack 双端点）
# 2026-11-03 补：此前只有 tool-git 的「clone 能过」功能验证，规则被删也能通过
# （runner 层直连 github 可达、容器层由镜像 insteadOf 兜底），回归无守卫。
# 这里用 GIT_CONFIG_GLOBAL/SYSTEM=/dev/null 剥掉 insteadOf，让 URL 原样交给 squid，
# 再断言落点确实是 gh-proxy（响应头 Server: elb / X-Using-Nginx-Controller）；
# 真 clone 负责覆盖 POST /git-upload-pack 分支（① 的 GET 探头覆盖不到）。
# 2026-12-30 gitSmart 适配：github upload-pack 走 fallback peer → nginx → git-cdn 时，
# 响应是 200 + X-Fallback-Proxy: 1（不再 302）；git-cdn 的 redirect_browsers() 对非 git UA
# 返回 308，故探针统一带 User-Agent: git/2.43.0（与真实 git 客户端一致）。合法落点：
#   ① 旧 gitCdn 302，Location 命中集群 git-cdn（任意 policy）；
#   ② gitSmart fallback 200 + X-Fallback-Proxy: 1 + 响应体是 git-upload-pack 广告；
#   ③ 非 gitSmart 的 200：direct 直连源站 / rewrite-fallback 落 gh-proxy（原规则不变）。
# 308、302 非 git-cdn、200 无 fallback 头且不满足③、fallback 200 但不是 git 广告均判红。
GH_GIT_REWRITE_REPO="${GH_GIT_REWRITE_REPO:-https://github.com/minghuaslab/flash-attention-npu.git}"
ck_git_rewrite() {
    local repo="$GH_GIT_REWRITE_REPO" wd="$RESULTS_DIR/git-rewrite" hdr="$RESULTS_DIR/parity-hdr"
    local body="$RESULTS_DIR/parity-git-info-refs.body"
    local code sig url="${repo%/}/info/refs?service=git-upload-pack" loc
    rm -rf "$wd"; mkdir -p "$wd"; rm -f "$hdr" "$body"

    # ① 落点断言（GET 分支）：gh-proxy 响应带 Server: elb / X-Using-Nginx-Controller，
    #    origin 直连是 Server: GitHub-Babel
    code=$(curl -sS -D"$hdr" -o "$body" -w '%{http_code}' --max-time 90 \
        -A 'git/2.43.0' \
        -H 'Accept: application/x-git-upload-pack-advertisement' "$url" 2>>"$RESULTS_DIR/parity.log")
    sig=$(grep -iE '^(server|x-using-nginx-controller):' "$hdr" 2>/dev/null | tr -d '\r' | tr '\n' ' ')
    # 新策略（PR #2470，gy-006）：client-first bump 下 rewrite 到 http 会被 Squid 强制
    # TLS 打挂，改为 helper 对初始 GET 返回 302，把 clone 就近甩到集群内 git-cdn。
    # 判定：302 + Location 命中 git-cdn base = 重写生效（对任何 policy 都合法；
    # direct 集群启用 gitCdn 302 同理，非 git-cdn 的 Location 仍判红）。
    if [ "$code" = "302" ]; then
        loc=$(grep -i '^location:' "$hdr" 2>/dev/null | tr -d '\r' | sed 's/^[Ll]ocation: *//')
        case "$loc" in
            *git-cdn-service*.svc.cluster.local:8000*)
                echo "✓ git-info-refs 302 → git-cdn（policy=$REWRITE_POLICY；Location: $loc）"; P_PASS=$((P_PASS+1)); return 0 ;;
            *)
                echo "✗ git-info-refs 302 但 Location 未命中 git-cdn（policy=$REWRITE_POLICY；Location: $loc）"; P_FAIL=$((P_FAIL+1)); return 1 ;;
        esac
    fi
    if [ "$code" != "200" ]; then
        loc=$(grep -i '^location:' "$hdr" 2>/dev/null | tr -d '\r' | sed 's/^[Ll]ocation: *//')
        echo "✗ git-info-refs GET=$code 期望=200（policy=$REWRITE_POLICY；$sig${loc:+；Location: $loc}）"; P_FAIL=$((P_FAIL+1)); return 1
    fi
    # ② gitSmart：github upload-pack 经 fallback peer → nginx → git-cdn，200 且带
    #    X-Fallback-Proxy: 1；必须是 git-upload-pack 广告，避免任意 200 被误接受。
    if grep -qi '^x-fallback-proxy: *1' "$hdr" 2>/dev/null; then
        if grep -aq '# service=git-upload-pack' "$body" 2>/dev/null; then
            echo "✓ git-info-refs → fallback git-cdn（gitSmart：200 + X-Fallback-Proxy: 1 + git-upload-pack 广告；$sig）"
            P_PASS=$((P_PASS+1))
        else
            echo "✗ git-info-refs 200 + X-Fallback-Proxy: 1 但响应体不是 git-upload-pack 广告（$sig）← gitSmart 链路异常"
            P_FAIL=$((P_FAIL+1)); return 1
        fi
    elif [ "$REWRITE_POLICY" = direct ]; then
        if grep -qiE 'x-using-nginx-controller: true|^server: elb' "$hdr"; then
            echo "✗ git-info-refs 落到 gh-proxy（$sig）← direct 策略下被误重写"; P_FAIL=$((P_FAIL+1)); return 1
        fi
        echo "✓ git-info-refs → 源站直连（direct 策略：$sig）"; P_PASS=$((P_PASS+1))
    else
        if grep -qiE 'x-using-nginx-controller: true|^server: elb' "$hdr"; then
            echo "✓ git-info-refs → gh-proxy（$sig）"; P_PASS=$((P_PASS+1))
        else
            echo "✗ git-info-refs 未落到 gh-proxy（$sig）← 规则13 未生效（clone 靠直连兜底）"; P_FAIL=$((P_FAIL+1)); return 1
        fi
    fi

    # ③ 真 clone（POST /git-upload-pack 分支）：浅克隆 + blob 过滤（约 140K，不拉大文件）
    if git_to "$GIT_OP_TIMEOUT" env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
        GIT_TERMINAL_PROMPT=0 git clone --depth 1 --filter=blob:none --no-checkout \
        "$repo" "$wd/clone" >"$wd/clone.log" 2>&1 \
        && git -C "$wd/clone" rev-parse --verify -q HEAD >/dev/null 2>&1; then
        local origin
        origin=$(git -C "$wd/clone" config --get remote.origin.url 2>/dev/null)
        if [ "$origin" = "$repo" ]; then
            echo "✓ git-clone 成功（HEAD $(git -C "$wd/clone" rev-parse --short HEAD)，origin 未被 gitconfig 重写）"; P_PASS=$((P_PASS+1))
        else
            echo "✗ git-clone origin=$origin ← insteadOf 未剥离，测到的不是 squid 层"; P_FAIL=$((P_FAIL+1)); return 1
        fi
    else
        echo "✗ git-clone 失败（insteadOf 已剥离，链路为 squid 重写）"; tail -5 "$wd/clone.log" 2>/dev/null | sed 's/^/    /'; P_FAIL=$((P_FAIL+1)); return 1
    fi
}

rewrite-parity() {
    # 策略自探测（R12 范围注记）：CN 出口集群配置镜像重写；HK 等海外出口
    # 集群策略为 origin 直连（不重写）；fallbackProxy 集群保留原始 URL 但经
    # sidecar 走镜像，由响应头 X-Fallback-Proxy 识别。无该头时用 crates
    # config.json 的 api/v1/crates（镜像特征，origin 上不存在）区分 rewrite/direct。
    # 策略探测顺序：fallbackProxy 的显式响应头（X-Fallback-Proxy）→ crates config.json 镜像特征
    # → direct。fallback 模式保留原始 URL 但经 sidecar 走镜像，行为按 rewrite 策略断言。
    local policy_code REWRITE_POLICY=rewrite policy_hdr="$RESULTS_DIR/parity-policy.hdr"
    policy_code=$(curl -sS -L --max-time 60 -D "$policy_hdr" -o "$RESULTS_DIR/parity-policy.json" -w '%{http_code}' \
        "https://index.crates.io/config.json" 2>>"$RESULTS_DIR/parity.log")
    if grep -qi '^x-fallback-proxy: *1' "$policy_hdr" 2>/dev/null; then
        REWRITE_POLICY=fallback
    elif ! grep -q 'api/v1/crates' "$RESULTS_DIR/parity-policy.json" 2>/dev/null; then
        REWRITE_POLICY=direct
    fi
    echo "--- 重写策略探测：$REWRITE_POLICY（config.json GET=$policy_code）---"

    echo "--- 规则1/12 pypi → repo.huaweicloud.com/repository/pypi（索引+对象域）---"
    ck_get pypi-simple https://pypi.org/simple/flask/ 200 '' '\.\./\.\./packages/|files\.pythonhosted\.org'
    # 动态取真实 wheel 路径（经 squid 的 simple 页 = 镜像页）
    local simple_html whl_href
    simple_html=$(curl -sS -L --max-time 60 https://pypi.org/simple/flask/ 2>>"$RESULTS_DIR/parity.log")
    # href 两种形态：镜像页相对路径（../../packages/…）或官方页绝对 URL（files.pythonhosted…）
    whl_href=$(printf '%s' "$simple_html" | grep -o 'href="[^"]*\.whl' | head -1 | sed 's/^href="//')
    case "$whl_href" in
        http*)
            ck_get pypi-packages "$whl_href" 200 ;;                       # 规则12：官方对象域
        ../*)
            ck_get pypi-packages "https://pypi.org/${whl_href#\.\./\.\./}" 200 ;;  # 镜像相对路径 → 源站 URL
        *)
            echo "✗ pypi-packages 未知 href 形态: $whl_href"; P_FAIL=$((P_FAIL+1)) ;;
    esac

    echo "--- 规则3/13 github → gh-proxy 前缀式（archive/releases/raw）---"
    ck_get gh-archive https://github.com/mvdan/sh/archive/refs/tags/v3.10.0.tar.gz 200 1f8b08
    ck_get gh-release https://github.com/mvdan/sh/releases/download/v3.10.0/shfmt_v3.10.0_linux_amd64 200 7f454c46
    ck_get gh-raw https://raw.githubusercontent.com/mvdan/sh/master/README.md 200

    echo "--- 规则13 git smart-HTTP：剥掉 insteadOf 后真 clone（info/refs + git-upload-pack 双端点）---"
    ck_git_rewrite

    echo "--- 规则5 go：goproxy.cn 同构 / tarball→dl.google.com / ?mode=json→golang.google.cn（R15 守卫）---"
    ck_get goproxy-list https://proxy.golang.org/github.com/google/uuid/@v/list 200 '' '^v'
    ck_get go-tarball https://go.dev/dl/go1.26.1.linux-amd64.tar.gz 200 1f8b08
    ck_get go-json "https://go.dev/dl/?mode=json" 200 '' '"version"'   # tool-18 事故回归位

    echo "--- 规则5b go 下载通道细分（2026-10-20 redirect 更新后新增守卫）---"
    # 规则1：?mode=json → golang.google.cn（保留完整 query）；判定升级为真 JSON 解析
    ck_json go-json-query "https://go.dev/dl/?mode=json&include=all" '"version"'
    # 规则2：golang.google.cn 入口原样放行（防自我改写循环）
    ck_json go-json-cn "https://golang.google.cn/dl/?mode=json" '"version"'
    # 规则3：go* 二进制 → dl.google.com；第二入口（golang.google.cn/dl/go*）零覆盖补齐
    ck_get go-tarball-cn https://golang.google.cn/dl/go1.26.1.linux-amd64.tar.gz 200 1f8b08
    # 规则3 边界守卫：/dl/ 下载页不得命中 /dl/go*（${url##*/} 为空会拼出 dl.google.com/go/）
    ck_page go-dl-page https://go.dev/dl/

    echo "--- 规则6 apt → repo.huaweicloud.com（host 交换，路径同构）---"
    ck_get ubuntu-release http://archive.ubuntu.com/ubuntu/dists/noble/Release 200 '' 'Origin: Ubuntu'
    ck_get ports-release http://ports.ubuntu.com/ubuntu-ports/dists/noble/Release 200 '' 'Origin: Ubuntu'

    echo "--- 规则7 npm → registry.npmmirror.com（host 交换）---"
    ck_get npm-doc https://registry.npmjs.org/left-pad 200 '' '"versions"'
    ck_get npm-tgz https://registry.npmjs.org/left-pad/-/left-pad-1.3.0.tgz 200 1f8b08

    echo "--- 规则8 cargo → rsproxy（sparse index + api/v1/crates 守卫 + 对象兜底）---"
    ck_get crates-index https://index.crates.io/se/rd/serde 200 '' '"vers"'
    # R15 守卫位：rewrite 策略下镜像特征必须在，direct 策略下镜像特征必须不在
    if [ "$REWRITE_POLICY" = direct ]; then
        ck_get_inv crates-config-guard https://index.crates.io/config.json 200 'api/v1/crates'
    elif [ "$REWRITE_POLICY" = fallback ]; then
        ck_get crates-config-guard https://index.crates.io/config.json 200 '' 'static\.crates\.io/crates'
    else
        ck_get crates-config-guard https://index.crates.io/config.json 200 '' 'api/v1/crates'
    fi
    ck_get crates-static https://static.crates.io/crates/serde/serde-1.0.210.crate 200 1f8b08
    # 规则8 补充：sparse index 官方 dl 模板形态 /crates/<crate>/<version>/download
    # （2026-12-04 gy-002 torchft-ascend 事故：helper 把末段 download 误当 crate 名，
    #  解析成 crate=download/version=download → 上游 404 NoSuchKey）
    ck_get crates-static-dl https://static.crates.io/crates/serde/1.0.210/download 200 1f8b08

    echo "--- 规则9 conda → nju（/cloud/ 前缀重映射 + pkgs|miniconda）---"
    ck_head conda-cloud https://conda.anaconda.org/conda-forge/linux-64/repodata.json 200
    ck_head conda-pkgs https://repo.anaconda.com/pkgs/main/linux-64/repodata.json 200
    ck_head miniconda https://repo.anaconda.com/miniconda/Miniconda3-latest-Linux-x86_64.sh 200
    # 规则9 落地断言（2026-11-13 verl #8007 事故）：conda 26.x 实际拉 zstd 版索引，
    # HEAD 普通 repodata.json 拦不住中途 stall；按本机 arch 取真实子目录真下 64KB。
    local conda_subdir=linux-64
    [ "$PKG_ARCH" = arm64 ] && conda_subdir=linux-aarch64
    ck_conda_zst conda-zst "https://conda.anaconda.org/conda-forge/$conda_subdir/repodata.json.zst"

    echo "--- 规则10 openEuler yum host 交换 ---"
    ck_get openeuler-repomd https://repo.openeuler.org/openEuler-24.03-LTS/OS/x86_64/repodata/repomd.xml 200 '' '<repomd'

    echo "--- 规则10a rustup → huaweicloud（manifest 签名 + bootstrap 固定映射）---"
    ck_get rustup-manifest https://static.rust-lang.org/dist/channel-rust-stable.toml 200 '' 'manifest-version'
    ck_head rustup-init https://sh.rustup.rs 200

    echo "--- 负样本对照（R14）：故意去掉 nju 的 /cloud/ 前缀 → 期望 404/403 ---"
    neg_expect_404 conda-nocloud https://mirror.nju.edu.cn/anaconda/conda-forge/linux-64/repodata.json

    echo "RESULT: pass=$P_PASS fail=$P_FAIL policy=$REWRITE_POLICY"
    [ "$P_FAIL" -eq 0 ] && echo "✅ 重写同构校验通过（$P_PASS 条，策略=$REWRITE_POLICY）"
}

# =============================================================================
# fallback 组（squid.fallbackProxy 回退代理，W8）
#
# 被验证系统：ascend-ci-deployment PR #3499（chart 0.1.46；gy-006 revision 171）。
# fallback 输入（进同 Pod nginx sidecar，X-Fallback-Proxy: 1）：
#   1) download.pytorch.org/whl/cpu（索引、canonical wheel、/pytorch-wheels/、/pypi-packages/）；
#   2) mirror.sjtu.edu.cn 的 /pytorch-wheels/ 与 /pypi-packages/；
#   3) （可选）mirrors.huaweicloud.com 的 /repository/pypi/{simple,packages}/，由
#      squid.fallbackProxy.mirrorsHuaweicloudPypi.enabled 单独控制（默认 false，仅 hk-001
#      等 4-input 集群开启）。
# rust/crates 已于 2026-12-29 移出 fallback（static.rust-lang.org / sh.rustup.rs /
#   index.crates.io / static.crates.io 不再由 sidecar 接管）：国内镜像集群回 urlRewrite
#   helper 旧行为（rustup → 华为云 /rustup/、crates → rsproxy.cn），hk-001 直连官方源；
#   原因：rustup manifest .toml 与 .toml.sha256 必须同源且逐字节一致，fallback 归一化
#   改写 URL 会触发校验和不一致事故。故 A 段删除原 A3 rust/crates 客户端断言（保留 A3
#   编号空缺，便于对照历史日志/文档）；当前旧 chart（rust 仍走 fallback）与新 chart
#   （rust 回 helper/直连）下本用例均通过：不校验该路径的 fallback header。
# 其余源仍走 urlRewrite helper（无 fallback）。
# 判定分两层：
#   A. 客户端路径（经 squid → fallback sidecar）：200/206 + X-Fallback-Proxy: 1 +
#      内容/链接归一化；负向（helper 边界/非路径）无 fallback 头。A4 用 cache-buster
#      探测第 4 input：4-input 走正向（header + simple 页 + 真实包），3-input 走负向
#      （200 + 内容 OK + 无 fallback 头，不做 packages 解析）。
#   B. 上游 tier 可达性：绕 squid 直连（--noproxy '*'）验证 fallback 链每级 URL
#      真实可用；连接不可达/已知现状 403/404 记 WARN，异常业务码/内容判红。
#      rust/crates 已不在 fallback 输入，B2/B3 的 rust/crates tier 保留为上游直连可达性参考。
#      注：runner 侧无故障注入机制（不改集群配置），tier 强杀由 chart 单测 +
#      本地强制失败注入覆盖；集成层覆盖全部客户端路径 + 全部 tier 可达性。
# 策略自适应：非 fallback 集群（rewrite/direct）整阶段 exit 2 SKIP，避免误红；
#   fallback 集群内 A4 再按第 4 input 是否启用（3-input / 4-input）自适应。
# =============================================================================

F_PASS=0; F_FAIL=0; F_WARN=0

fb_hdr_fallback() {  # 响应头 X-Fallback-Proxy 的值（无则「无」）
    local v
    v=$(sed -n 's/^[Xx]-[Ff]allback-[Pp]roxy: *//p' "$1" 2>/dev/null | tr -d '\r' | head -1)
    echo "${v:-无}"
}

fb_hdr_has_fallback() {
    grep -qi '^x-fallback-proxy: *1' "$1" 2>/dev/null
}

fb_hdr_cache_status() {  # squid 7.x RFC 9211 Cache-Status（仅留档）
    sed -n 's/^[Cc]ache-[Ss]tatus: *//p' "$1" 2>/dev/null | tr -d '\r' | head -1
}

fb_fetch() {  # fb_fetch <hdr> <body> <url> <range:0|1> <no_cache:0|1> —— 不跟随 3xx
    local hdr=$1 body=$2 url=$3 userange=$4 nocache=$5 attempt code
    local -a args=(-sS --max-time 120 -D "$hdr" -o "$body" -w '%{http_code}')
    [ "$userange" = 1 ] && args+=(-r 0-10)
    [ "$nocache" = 1 ] && args+=(-H 'Cache-Control: no-cache')
    rm -f "$hdr" "$body"
    for attempt in 1 2 3; do
        code=$(curl "${args[@]}" "$url" 2>>"$RESULTS_DIR/fallback.log")
        [ -n "$code" ] || code=000
        case "$code" in
            000|502|503|504) [ "$attempt" -lt 3 ] && { sleep 2; continue; } ;;
        esac
        break
    done
    printf '%s' "$code"
}

fb_get() {  # fb_get <name> <url> <want_code> [grep_pat] [forbid_pat] [want_fb=1]
    local name=$1 url=$2 want=${3:-200} pat=${4:-} forbid=${5:-} wantfb=${6:-1}
    local hdr="$FB_DIR/$name.hdr" body="$FB_DIR/$name.body" code fbh cs detail
    code=$(fb_fetch "$hdr" "$body" "$url" 0 1)
    fbh=$(fb_hdr_fallback "$hdr"); cs=$(fb_hdr_cache_status "$hdr")
    if [ "$code" != "$want" ]; then
        echo "✗ $name GET=$code 期望=$want fb=$fbh cache=${cs:-无} url=$url"
        F_FAIL=$((F_FAIL+1)); return 1
    fi
    if [ "$wantfb" = 1 ]; then
        if ! fb_hdr_has_fallback "$hdr"; then
            echo "✗ $name GET=$code 缺 X-Fallback-Proxy: 1（fb=$fbh；未走 fallback 或旧缓存）url=$url"
            F_FAIL=$((F_FAIL+1)); return 1
        fi
    elif fb_hdr_has_fallback "$hdr"; then
        echo "✗ $name GET=$code 不应有 X-Fallback-Proxy（fb=$fbh）url=$url"
        F_FAIL=$((F_FAIL+1)); return 1
    fi
    if [ -n "$pat" ] && ! grep -qE "$pat" "$body" 2>/dev/null; then
        echo "✗ $name GET=$code 缺内容签名 /$pat/ fb=$fbh url=$url"
        F_FAIL=$((F_FAIL+1)); return 1
    fi
    if [ -n "$forbid" ] && grep -qE "$forbid" "$body" 2>/dev/null; then
        echo "✗ $name GET=$code 命中禁止内容 /$forbid/ fb=$fbh url=$url"
        F_FAIL=$((F_FAIL+1)); return 1
    fi
    detail="内容OK"
    [ -z "$pat" ] && [ -z "$forbid" ] && detail=""
    echo "✓ $name GET=$code fb=$fbh cache=${cs:-无} $detail url=$url"
    F_PASS=$((F_PASS+1)); return 0
}

fb_range() {  # fb_range <name> <url> [want_code=206] [magic_hex] —— Range 0-10，不跟随 3xx
    local name=$1 url=$2 want=${3:-206} magic=${4:-}
    local hdr="$FB_DIR/$name.hdr" body="$FB_DIR/$name.body" code fbh cs got sz mlen
    code=$(fb_fetch "$hdr" "$body" "$url" 1 0)
    fbh=$(fb_hdr_fallback "$hdr"); cs=$(fb_hdr_cache_status "$hdr")
    if [ "$code" != "$want" ]; then
        echo "✗ $name RANGE=$code 期望=$want（禁止 3xx 逃逸）fb=$fbh cache=${cs:-无} url=$url"
        F_FAIL=$((F_FAIL+1)); return 1
    fi
    if ! fb_hdr_has_fallback "$hdr"; then
        echo "✗ $name RANGE=$code 缺 X-Fallback-Proxy: 1（fb=$fbh）url=$url"
        F_FAIL=$((F_FAIL+1)); return 1
    fi
    if [ -n "$magic" ]; then
        mlen=${#magic}
        got=$(od -An -tx1 -N4 "$body" 2>/dev/null | tr -d ' \n'); got=${got:0:$mlen}
        if [ "$got" != "$magic" ]; then
            echo "✗ $name RANGE=$code 魔数=$got 期望=$magic fb=$fbh url=$url"
            F_FAIL=$((F_FAIL+1)); return 1
        fi
    fi
    sz=$(wc -c < "$body" 2>/dev/null | tr -d ' ')
    [ -n "$sz" ] || sz=0
    echo "✓ $name RANGE=$code fb=$fbh cache=${cs:-无} size=${sz}B${magic:+ magic=$magic} url=$url"
    F_PASS=$((F_PASS+1)); return 0
}

fb_tier() {  # fb_tier <name> <url> <range:0|1> <pass_codes> <warn_codes> <pat_or_magic> <loc_pat> <proxy_ok:0|1> <note>
    local name=$1 url=$2 userange=$3 pass_codes=$4 warn_codes=$5 check=$6 locpat=$7 proxy_ok=$8 note=${9:-}
    local hdr="$FB_DIR/tier-$name.hdr" body="$FB_DIR/tier-$name.body" code mode=direct rc fbh cs attempt suffix
    local -a args=(-sS --max-time 45 -D "$hdr" -o "$body" -w '%{http_code}')
    [ "$userange" = 1 ] && args+=(-r 0-10)
    rm -f "$hdr" "$body"
    for attempt in 1 2; do
        code=$(curl "${args[@]}" --noproxy '*' "$url" 2>>"$RESULTS_DIR/fallback.log"); rc=$?
        [ -n "$code" ] || code=000
        [ "$code" = "000" ] || [ "$rc" -ne 0 ] || break
        [ "$attempt" -lt 2 ] && sleep 1
    done
    if [ "$code" = "000" ] || [ "$rc" -ne 0 ]; then
        if [ "$proxy_ok" = 1 ]; then
            mode="via-proxy"
            code=$(curl "${args[@]}" "$url" 2>>"$RESULTS_DIR/fallback.log"); rc=$?
            [ -n "$code" ] || code=000
        fi
    fi
    fbh=$(fb_hdr_fallback "$hdr"); cs=$(fb_hdr_cache_status "$hdr")
    suffix=""
    [ -n "$note" ] && suffix="（$note）"
    if [ "$code" = "000" ] || [ "$rc" -ne 0 ]; then
        F_WARN=$((F_WARN+1))
        echo "⚠️ tier $name 不可达 [$mode] rc=$rc code=$code fb=$fbh url=$url$suffix"
        return 0
    fi
    if printf ',%s,' "$pass_codes" | grep -q ",$code,"; then
        if [ -n "$locpat" ]; then
            local loc
            loc=$(sed -n 's/^[Ll]ocation: *//p' "$hdr" 2>/dev/null | tr -d '\r' | head -1)
            if ! printf '%s' "$loc" | grep -qE "$locpat"; then
                F_FAIL=$((F_FAIL+1))
                echo "✗ tier $name [$mode] HTTP=$code Location=$loc 不匹配 /$locpat/ fb=$fbh url=$url$suffix"
                return 0
            fi
        fi
        if [ -n "$check" ]; then
            if [ "$userange" = 1 ]; then
                local got mlen
                mlen=${#check}
                got=$(od -An -tx1 -N4 "$body" 2>/dev/null | tr -d ' \n'); got=${got:0:$mlen}
                if [ "$got" != "$check" ]; then
                    F_FAIL=$((F_FAIL+1))
                    echo "✗ tier $name [$mode] HTTP=$code 魔数=$got 期望=$check fb=$fbh url=$url$suffix"
                    return 0
                fi
            else
                if ! grep -qE "$check" "$body" 2>/dev/null; then
                    F_FAIL=$((F_FAIL+1))
                    echo "✗ tier $name [$mode] HTTP=$code 缺内容签名 /$check/ fb=$fbh url=$url$suffix"
                    return 0
                fi
            fi
        fi
        F_PASS=$((F_PASS+1))
        echo "✓ tier $name [$mode] HTTP=$code fb=$fbh cache=${cs:-无} 内容OK url=$url$suffix"
        return 0
    fi
    if printf ',%s,' "$warn_codes" | grep -q ",$code,"; then
        F_WARN=$((F_WARN+1))
        echo "⚠️ tier $name [$mode] HTTP=$code（已知现状/可接受）fb=$fbh url=$url$suffix"
        return 0
    fi
    F_FAIL=$((F_FAIL+1))
    echo "✗ tier $name [$mode] HTTP=$code 期望=$pass_codes（异常业务码）fb=$fbh url=$url$suffix"
}

fb_parse_wheel() {  # 从 PyTorch 包索引页解析最新 torch-2.x cpu x86_64 wheel 文件名
    python3 - "$1" <<'PY'
import re
import sys
try:
    html = open(sys.argv[1], encoding="utf-8", errors="ignore").read()
except OSError:
    sys.exit(0)
hrefs = [h.split("#", 1)[0] for h in re.findall(r'href="([^"]+[.]whl[^"]*)"', html)]
cands = [h for h in hrefs if "torch-2." in h and "cpu" in h and "x86_64" in h]
if not cands:
    cands = [h for h in hrefs if "torch-" in h]
print(cands[-1].rsplit("/", 1)[-1] if cands else "")
PY
}

fb_parse_serde_version() {  # 从 sparse index 取最新非 yank 版本
    python3 - "$1" <<'PY'
import json
import sys
vers = []
try:
    with open(sys.argv[1], encoding="utf-8", errors="ignore") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                d = json.loads(line)
            except Exception:
                continue
            if not d.get("yanked"):
                vers.append(d.get("vers", ""))
except OSError:
    pass
print(vers[-1] if vers else "")
PY
}

fb_parse_hw_pkg_path() {  # 从 simple 页解析第一个 href="../../packages/..."（去 #sha256、去 ../../）
    local body=$1 link
    link=$(grep -oE 'href="[.][.]/[.][.]/packages/[^"]+"' "$body" 2>/dev/null | head -1 | sed 's/^href="//;s/"$//')
    printf '%s' "$link" | sed 's/#.*//; s|^[.][.]/[.][.]/||'
}

fb_parse_pypi_packages_link() {  # 从 PyTorch 依赖页解析 root-relative /pypi-packages/... 链接
    local body=$1 link
    link=$(grep -oE 'href="/pypi-packages/[^"]+"' "$body" 2>/dev/null | head -1 | sed 's/^href="//;s/"$//')
    printf '%s' "$link" | sed 's/#.*//'
}

fb_parse_rust_dist_path() {  # 从 rust manifest 取第一个 dist tarball 路径（兼容官方/华为云/USTC 镜像 URL）
    local body=$1
    grep -oE '^url = "https?://[^"]*/dist/[^"]+"' "$body" 2>/dev/null | head -1 \
        | sed -E 's|^url = "https?://[^"]*(/dist/[^"]+)"$|\1|'
}

fb_magic_for() {
    case "$1" in
        *.zip|*.whl) echo 504b0304 ;;
        *.tar.gz|*.crate|*.tgz) echo 1f8b08 ;;
        *) echo "" ;;
    esac
}

fb_policy_probe() {  # 0=fallback；探测结果写 FB_POLICY_URL / FB_POLICY_CODE / FB_POLICY_FBH
    local stamp u code fbh hdr="$FB_DIR/policy.hdr" body="$FB_DIR/policy.body"
    stamp=$(date +%s)
    # 只用稳定的 fallback input 探测（PyTorch / mirror.sjtu）；rust/crates 已移出
    # fallback（2026-12-29），不能再用 index.crates.io 判策略（新 chart 下回 helper/直连）。
    local -a urls=(
        "https://download.pytorch.org/whl/cpu/?fb_policy_probe=$stamp"
        "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/?fb_policy_probe=$stamp"
    )
    for u in "${urls[@]}"; do
        rm -f "$hdr" "$body"
        code=$(curl -sS --max-time 60 -H 'Cache-Control: no-cache' -D "$hdr" -o "$body" -w '%{http_code}' "$u" 2>>"$RESULTS_DIR/fallback.log")
        [ -n "$code" ] || code=000
        fbh=$(fb_hdr_fallback "$hdr")
        FB_POLICY_URL="$u"; FB_POLICY_CODE="$code"; FB_POLICY_FBH="$fbh"
        if fb_hdr_has_fallback "$hdr"; then
            return 0
        fi
    done
    return 1
}

fb_require_fallback() {
    if fb_policy_probe; then
        echo "--- 策略探测：fallback（$FB_POLICY_URL GET=$FB_POLICY_CODE，X-Fallback-Proxy: $FB_POLICY_FBH）---"
        return 0
    fi
    echo "⏭️ 当前集群不是 fallback 策略（最近探测 $FB_POLICY_URL GET=$FB_POLICY_CODE，无 X-Fallback-Proxy: 1）"
    echo "   本用例只在启用 squid.fallbackProxy 的集群执行（gy-006 等 3-input / hk-001 4-input，chart 0.1.46）；rewrite/direct 集群整阶段 SKIP（exit 2）"
    return 2
}

fallback-paths() {
    F_PASS=0; F_FAIL=0; F_WARN=0
    FB_DIR="$RESULTS_DIR/fallback"; mkdir -p "$FB_DIR"
    : > "$RESULTS_DIR/fallback.log"
    FB_TORCH_WHEEL=""; FB_SJTU_WHEEL=""; FB_HW_PKG_PATH=""
    FB_DPO_PKG_LINK=""; FB_SJTU_PKG_LINK=""
    fb_require_fallback || return $?
    local forbid_pytorch="download-r2[.]pytorch[.]org|ftp[.]sjtu[.]edu[.]cn|mirror[.]sjtu[.]edu[.]cn/pytorch-wheels"

    echo "--- A1. download.pytorch.org 输入：/whl/cpu、canonical wheel、/pytorch-wheels/、/pypi-packages/ ---"
    fb_get dpo-whl-cpu-index "https://download.pytorch.org/whl/cpu/" 200 'href="filelock/"' "$forbid_pytorch" || true
    if fb_get dpo-torch-index "https://download.pytorch.org/whl/cpu/torch/" 200 '[.]whl' "$forbid_pytorch"; then
        FB_TORCH_WHEEL=$(fb_parse_wheel "$FB_DIR/dpo-torch-index.body")
        if [ -n "$FB_TORCH_WHEEL" ]; then
            echo "  → 从 /whl/cpu/torch/ 页面解析 wheel: $FB_TORCH_WHEEL"
        else
            echo "✗ dpo-torch-index 未解析出 .whl 文件名"; F_FAIL=$((F_FAIL+1))
        fi
    fi
    if [ -n "$FB_TORCH_WHEEL" ]; then
        fb_range dpo-canonical-wheel "https://download.pytorch.org/whl/cpu/$FB_TORCH_WHEEL" 206 504b0304 || true
    else
        echo "✗ dpo-canonical-wheel 跳过（未解析出 wheel 名）"; F_FAIL=$((F_FAIL+1))
    fi
    fb_get dpo-pytorch-wheels-index "https://download.pytorch.org/pytorch-wheels/cpu/" 200 'href="filelock/"' "$forbid_pytorch" || true
    fb_get dpo-pytorch-wheels-torch "https://download.pytorch.org/pytorch-wheels/cpu/torch/" 200 '[.]whl' "$forbid_pytorch" || true
    if fb_get dpo-filelock-page "https://download.pytorch.org/whl/cpu/filelock/" 200 '/pypi-packages/' "$forbid_pytorch"; then
        FB_DPO_PKG_LINK=$(fb_parse_pypi_packages_link "$FB_DIR/dpo-filelock-page.body")
        if [ -n "$FB_DPO_PKG_LINK" ]; then
            echo "  → 从依赖页解析 /pypi-packages 链接: $FB_DPO_PKG_LINK"
            fb_range dpo-pypi-packages "https://download.pytorch.org$FB_DPO_PKG_LINK" 206 504b0304 || true
        else
            echo "✗ dpo-filelock-page 未解析出 /pypi-packages/ 链接"; F_FAIL=$((F_FAIL+1))
        fi
    fi

    echo "--- A2. mirror.sjtu.edu.cn 输入：/pytorch-wheels、/pypi-packages ---"
    fb_get sjtu-pytorch-wheels-index "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/" 200 'href="filelock/"' "$forbid_pytorch" || true
    if fb_get sjtu-torch-index "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/torch/" 200 '[.]whl' "$forbid_pytorch"; then
        FB_SJTU_WHEEL=$(fb_parse_wheel "$FB_DIR/sjtu-torch-index.body")
        if [ -n "$FB_SJTU_WHEEL" ]; then
            echo "  → 从 mirror.sjtu /pytorch-wheels/cpu/torch/ 解析 wheel: $FB_SJTU_WHEEL"
            fb_range sjtu-wheel "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/$FB_SJTU_WHEEL" 206 504b0304 || true
        else
            echo "✗ sjtu-torch-index 未解析出 .whl 文件名"; F_FAIL=$((F_FAIL+1))
        fi
    fi
    if fb_get sjtu-filelock-page "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/filelock/" 200 '/pypi-packages/' "$forbid_pytorch"; then
        FB_SJTU_PKG_LINK=$(fb_parse_pypi_packages_link "$FB_DIR/sjtu-filelock-page.body")
        if [ -n "$FB_SJTU_PKG_LINK" ]; then
            echo "  → 从 mirror 依赖页解析 /pypi-packages 链接: $FB_SJTU_PKG_LINK"
            fb_range sjtu-pypi-packages "https://mirror.sjtu.edu.cn$FB_SJTU_PKG_LINK" 206 504b0304 || true
        else
            echo "✗ sjtu-filelock-page 未解析出 /pypi-packages/ 链接"; F_FAIL=$((F_FAIL+1))
        fi
    fi
    fb_get neg-mirror-sjtu-root "https://mirror.sjtu.edu.cn/" 200 '' '' 0 || true

    # A3（已移除）：rust/crates 输入不再由 fallback 接管
    # （static.rust-lang.org / sh.rustup.rs / index.crates.io / static.crates.io；
    #  2026-12-29 移出：rustup manifest .toml 与 .toml.sha256 校验和不一致事故；
    #  国内集群回 helper 旧行为、hk 直连）。保留 A3 编号空缺，A4/A5 编号不变。

    echo "--- A4. mirrors.huaweicloud.com 输入：/repository/pypi/simple/requests/ 与真实包 ---"
    # 第 4 input 自适探测：默认关闭（3-input 国内集群：gy-006 等），仅 hk-001 等启用
    # mirrorsHuaweicloudPypi 的 4-input 集群接管。用时间戳 query（cache-buster）+
    # Cache-Control: no-cache 强制 MISS，避免 3-input 时期缓存的直连响应（无 fallback 头）
    # 误判 4-input。
    local hw_probe_stamp hw_probe_url hw_probe_code hw_probe_fbh hw_check_url
    hw_probe_stamp=$(date +%s)
    hw_probe_url="https://mirrors.huaweicloud.com/repository/pypi/simple/requests/?fb_input_probe=$hw_probe_stamp"
    hw_probe_code=$(fb_fetch "$FB_DIR/hw-input-probe.hdr" "$FB_DIR/hw-input-probe.body" "$hw_probe_url" 0 1)
    hw_probe_fbh=$(fb_hdr_fallback "$FB_DIR/hw-input-probe.hdr")
    if [ "$hw_probe_code" != "200" ]; then
        echo "✗ hw-input-probe GET=$hw_probe_code 期望=200 fb=$hw_probe_fbh（无法判定第 4 input 是否启用）url=$hw_probe_url"
        F_FAIL=$((F_FAIL+1))
    elif fb_hdr_has_fallback "$FB_DIR/hw-input-probe.hdr"; then
        echo "  → 第 4 input 探测：已启用（4-input 集群，cache-buster GET=200，X-Fallback-Proxy: $hw_probe_fbh）"
        hw_check_url="https://mirrors.huaweicloud.com/repository/pypi/simple/requests/?fb_input_check=$hw_probe_stamp"
        if fb_get hw-simple-requests "$hw_check_url" 200 'href="[.][.]/[.][.]/packages/' ''; then
            FB_HW_PKG_PATH=$(fb_parse_hw_pkg_path "$FB_DIR/hw-simple-requests.body")
            if [ -n "$FB_HW_PKG_PATH" ]; then
                echo "  → 从 simple 页解析真实包路径: $FB_HW_PKG_PATH"
                local hw_magic
                hw_magic=$(fb_magic_for "$FB_HW_PKG_PATH")
                fb_range hw-simple-package "https://mirrors.huaweicloud.com/repository/pypi/$FB_HW_PKG_PATH" 206 "$hw_magic" || true
            else
                echo "✗ hw-simple-requests 未解析出 ../../packages/ 链接"; F_FAIL=$((F_FAIL+1))
            fi
        fi
    else
        echo "⏭️ A4 第 4 input 未启用（3-input 集群）：hw-simple 直连 200 且无 X-Fallback-Proxy"
        hw_check_url="https://mirrors.huaweicloud.com/repository/pypi/simple/requests/?fb_input_direct=$hw_probe_stamp"
        fb_get hw-simple-requests "$hw_check_url" 200 'href="[.][.]/[.][.]/packages/' '' 0 || true
        echo "  → 跳过 ../../packages/ 与真实包断言（仅 4-input 集群验证；B4 pypi tier 仍直连 repo.huaweicloud 覆盖）"
    fi

    echo "--- A5. helper 边界负向（无 X-Fallback-Proxy）---"
    fb_get neg-pypi-simple "https://pypi.org/simple/requests/" 200 'href="[.][.]/[.][.]/packages/' 'files[.]pythonhosted[.]org' 0 || true
    fb_get neg-npm-lodash "https://registry.npmjs.org/lodash" 200 '"versions"' '' 0 || true
    fb_get neg-openeuler-repo "https://repo.openeuler.org/openEuler-24.03-LTS/OS/x86_64/repodata/repomd.xml" 200 '<repomd' '' 0 || true
    fb_get neg-hw-openeuler "https://mirrors.huaweicloud.com/openeuler/openEuler-24.03-LTS/OS/x86_64/repodata/repomd.xml" 200 '<repomd' '' 0 || true

    echo "RESULT: pass=$F_PASS fail=$F_FAIL warn=$F_WARN (A 客户端路径)"
    if [ "$F_FAIL" -eq 0 ]; then
        echo "✅ fallback 客户端路径验证通过（$F_PASS 条）"
        return 0
    fi
    echo "❌ fallback 客户端路径失败 $F_FAIL 条"
    return 1
}

fallback-tiers() {
    F_PASS=0; F_FAIL=0; F_WARN=0
    FB_DIR="$RESULTS_DIR/fallback"; mkdir -p "$FB_DIR"
    : >> "$RESULTS_DIR/fallback.log"
    fb_require_fallback || return $?
    local pkg_magic="" tier_torch_whl="" s3_wheel="" s3_pkg="" s3_magic="" mirror_pkg_link=""
    local FB_SERDE_VER="" FB_RUST_DIST_PATH=""

    # A 阶段解析的动态值（PyTorch wheel / pypi 包 / /pypi-packages 链接）直接复用；
    # rust/crates 已不在 fallback 输入（2026-12-29 移出），其 tier 仅作上游直连可达性
    # 参考，serde 版本与 rust dist 路径在 B 段自行直连获取（不依赖 A 段 fallback 产物）。
    curl -sS --noproxy '*' --max-time 45 -o "$FB_DIR/derive-ustc-serde.body" "https://mirrors.ustc.edu.cn/crates.io-index/se/rd/serde" 2>>"$RESULTS_DIR/fallback.log" || true
    FB_SERDE_VER=$(fb_parse_serde_version "$FB_DIR/derive-ustc-serde.body")
    if [ -z "$FB_HW_PKG_PATH" ] && [ -s "$FB_DIR/hw-simple-requests.body" ]; then
        FB_HW_PKG_PATH=$(fb_parse_hw_pkg_path "$FB_DIR/hw-simple-requests.body")
    fi
    if [ -z "$FB_HW_PKG_PATH" ]; then
        curl -sS --noproxy '*' --max-time 45 -o "$FB_DIR/derive-repo-simple.body" "https://repo.huaweicloud.com/repository/pypi/simple/requests/" 2>>"$RESULTS_DIR/fallback.log" || true
        FB_HW_PKG_PATH=$(fb_parse_hw_pkg_path "$FB_DIR/derive-repo-simple.body")
    fi
    # 华为云 manifest 的 url 指向 repo.huaweicloud.com/rustup（fb_parse_rust_dist_path 会
    # 归一化到 /dist/...）；解析不到时再用官方 manifest 兜底。
    curl -sS --noproxy '*' --max-time 45 -o "$FB_DIR/derive-hw-rust-manifest.body" "https://mirrors.huaweicloud.com/rustup/dist/channel-rust-stable.toml" 2>>"$RESULTS_DIR/fallback.log" || true
    FB_RUST_DIST_PATH=$(fb_parse_rust_dist_path "$FB_DIR/derive-hw-rust-manifest.body")
    if [ -z "$FB_RUST_DIST_PATH" ]; then
        curl -sS --noproxy '*' --max-time 45 -o "$FB_DIR/derive-official-rust-manifest.body" "https://static.rust-lang.org/dist/channel-rust-stable.toml" 2>>"$RESULTS_DIR/fallback.log" || true
        FB_RUST_DIST_PATH=$(fb_parse_rust_dist_path "$FB_DIR/derive-official-rust-manifest.body")
    fi
    if [ -n "$FB_HW_PKG_PATH" ]; then
        pkg_magic=$(fb_magic_for "$FB_HW_PKG_PATH")
    fi
    echo "  → tier 动态值：serde=${FB_SERDE_VER:-<未解析>} pkg=${FB_HW_PKG_PATH:-<未解析>} dist=${FB_RUST_DIST_PATH:-<未解析>}"

    echo "--- B1. PyTorch tier：mirror.sjtu → ftp.sjtu → s3.jcloud / DPO / files.pythonhosted ---"
    fb_tier pytorch-mirror-index "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/" 0 "302" "" "" '^https://ftp[.]sjtu[.]edu[.]cn/pytorch-wheels/cpu/' 0 "mirror index→ftp"
    fb_tier pytorch-ftp-index "https://ftp.sjtu.edu.cn/pytorch-wheels/cpu/" 0 "200" "" 'href="filelock/"' "" 1 "ftp index"
    fb_tier pytorch-ftp-torch "https://ftp.sjtu.edu.cn/pytorch-wheels/cpu/torch/" 0 "200" "" '[.]whl' "" 1 "ftp torch 页"
    fb_tier pytorch-dpo-index "https://download.pytorch.org/whl/cpu/" 0 "200" "" 'href="filelock/"' "" 0 "DPO fallback index"
    fb_tier pytorch-dpo-torch "https://download.pytorch.org/whl/cpu/torch/" 0 "200" "" '[.]whl' "" 0 "DPO fallback 包页"
    tier_torch_whl=$(fb_parse_wheel "$FB_DIR/tier-pytorch-ftp-torch.body")
    [ -n "$tier_torch_whl" ] || tier_torch_whl="$FB_TORCH_WHEEL"
    if [ -n "$tier_torch_whl" ]; then
        echo "  → tier PyTorch wheel: $tier_torch_whl"
        fb_tier pytorch-mirror-wheel "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/$tier_torch_whl" 0 "302" "" "" '^https://ftp[.]sjtu[.]edu[.]cn/pytorch-wheels/cpu/' 0 "mirror wheel→ftp"
        fb_tier pytorch-ftp-wheel "https://ftp.sjtu.edu.cn/pytorch-wheels/cpu/$tier_torch_whl" 0 "301" "" "" '^https://s3[.]jcloud[.]sjtu[.]edu[.]cn/' 1 "ftp wheel→s3"
        s3_wheel=$(sed -n 's/^[Ll]ocation: *//p' "$FB_DIR/tier-pytorch-ftp-wheel.hdr" 2>/dev/null | tr -d '\r' | head -1)
        if [ -n "$s3_wheel" ]; then
            fb_tier pytorch-s3-wheel "$s3_wheel" 1 "200,206" "" 504b0304 "" 1 "s3 wheel Range"
        else
            echo "✗ tier pytorch-s3-wheel 未能从 ftp wheel 301 解析 Location"; F_FAIL=$((F_FAIL+1))
        fi
        fb_tier pytorch-dpo-wheel "https://download.pytorch.org/whl/cpu/$tier_torch_whl" 1 "200,206" "" 504b0304 "" 0 "DPO fallback wheel Range"
    else
        echo "⚠️ tier PyTorch wheel 未从 ftp 页解析出文件名，跳过 wheel 链 tier 检查"; F_WARN=$((F_WARN+1))
    fi
    if [ -n "$FB_HW_PKG_PATH" ]; then
        fb_tier pypi-files-hosted "https://files.pythonhosted.org/$FB_HW_PKG_PATH" 1 "200,206" "" "$pkg_magic" "" 0 "files.pythonhosted 真实包"
    else
        echo "⚠️ tier files.pythonhosted 跳过（未解析出真实包路径）"; F_WARN=$((F_WARN+1))
    fi

    # rust/crates 已不在 fallback 输入（2026-12-29 移出），B2/B3 仅作上游直连可达性参考，
    # 不要求 X-Fallback-Proxy，也不参与 fallback 回退链断言。
    echo "--- B2. rust tier（仅直连可达性参考）：华为云 → USTC → 官方（含 rustup-init 三 tier）---"
    fb_tier rust-hw-manifest "https://mirrors.huaweicloud.com/rustup/dist/channel-rust-stable.toml" 0 "200" "" 'manifest-version' "" 1 "华为云 manifest"
    fb_tier rust-ustc-manifest "https://mirrors.ustc.edu.cn/rust-static/dist/channel-rust-stable.toml" 0 "200" "" 'manifest-version' "" 1 "USTC manifest"
    fb_tier rust-official-manifest "https://static.rust-lang.org/dist/channel-rust-stable.toml" 0 "200" "" 'manifest-version' "" 0 "官方 manifest"
    if [ -n "$FB_RUST_DIST_PATH" ]; then
        echo "  → tier rust dist 对象: $FB_RUST_DIST_PATH"
        fb_tier rust-hw-object "https://mirrors.huaweicloud.com/rustup$FB_RUST_DIST_PATH" 1 "200,206" "" 1f8b08 "" 1 "华为云 dist 对象"
        fb_tier rust-ustc-object "https://mirrors.ustc.edu.cn/rust-static$FB_RUST_DIST_PATH" 1 "200,206" "403" 1f8b08 "" 1 "USTC dist tarball 已知 403"
        fb_tier rust-official-object "https://static.rust-lang.org$FB_RUST_DIST_PATH" 1 "200,206" "" 1f8b08 "" 0 "官方 dist 对象"
    else
        echo "⚠️ tier rust dist 对象跳过（未解析出 tarball 路径）"; F_WARN=$((F_WARN+1))
    fi
    fb_tier rust-hw-rustup-init "https://mirrors.huaweicloud.com/rustup/rustup/dist/x86_64-unknown-linux-gnu/rustup-init" 1 "200,206" "" 7f454c46 "" 1 "华为云 rustup-init（旧版）"
    fb_tier rust-ustc-rustup-init "https://mirrors.ustc.edu.cn/rust-static/rustup/dist/x86_64-unknown-linux-gnu/rustup-init" 1 "200,206" "" 7f454c46 "" 1 "USTC rustup-init"
    fb_tier rust-official-rustup-init "https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init" 1 "200,206" "" 7f454c46 "" 0 "官方 rustup-init"
    fb_tier rust-hw-init-sh "https://mirrors.huaweicloud.com/rustup/rustup/rustup-init.sh" 0 "200" "" 'rustup-init' "" 1 "华为云 rustup-init.sh"
    fb_tier rust-ustc-init-sh "https://mirrors.ustc.edu.cn/rust-static/rustup/rustup-init.sh" 0 "200" "" 'rustup-init' "" 1 "USTC rustup-init.sh"
    fb_tier rust-official-init-sh "https://sh.rustup.rs" 0 "200" "" 'rustup-init' "" 0 "官方 sh.rustup.rs"

    echo "--- B3. crates tier（仅直连可达性参考）：index（rsproxy/USTC/官方）与 download/canonical（USTC→阿里云→NJU→官方）---"
    fb_tier crates-rsproxy-config "https://rsproxy.cn/index/config.json" 0 "200" "" '"dl"' "" 1 "rsproxy config"
    fb_tier crates-ustc-config "https://mirrors.ustc.edu.cn/crates.io-index/config.json" 0 "200" "" '"dl"' "" 1 "USTC config"
    fb_tier crates-official-config "https://index.crates.io/config.json" 0 "200" "" '"dl"' "" 0 "官方 config"
    fb_tier crates-rsproxy-index "https://rsproxy.cn/index/se/rd/serde" 0 "200" "" '"vers"' "" 1 "rsproxy sparse index"
    fb_tier crates-ustc-index "https://mirrors.ustc.edu.cn/crates.io-index/se/rd/serde" 0 "200" "" '"vers"' "" 1 "USTC sparse index"
    fb_tier crates-official-index "https://index.crates.io/se/rd/serde" 0 "200" "" '"vers"' "" 0 "官方 sparse index"
    if [ -n "$FB_SERDE_VER" ]; then
        echo "  → tier serde 版本: $FB_SERDE_VER"
        fb_tier crates-ustc-download "https://mirrors.ustc.edu.cn/crates.io/api/v1/crates/serde/$FB_SERDE_VER/download" 1 "200,206" "" 1f8b08 "" 1 "USTC download"
        fb_tier crates-aliyun-download "https://mirrors.aliyun.com/crates/api/v1/crates/serde/$FB_SERDE_VER/download" 1 "200,206" "" 1f8b08 "" 1 "阿里云 download"
        fb_tier crates-nju-canonical "https://mirror.nju.edu.cn/crates.io/crates/serde/serde-$FB_SERDE_VER.crate" 1 "200,206" "" 1f8b08 "" 1 "NJU canonical"
        fb_tier crates-static-download "https://static.crates.io/crates/serde/$FB_SERDE_VER/download" 1 "200,206" "" 1f8b08 "" 0 "官方 download"
        fb_tier crates-static-canonical "https://static.crates.io/crates/serde/serde-$FB_SERDE_VER.crate" 1 "200,206" "" 1f8b08 "" 0 "官方 canonical"
    else
        echo "⚠️ tier crates download/canonical 跳过（未解析出 serde 版本）"; F_WARN=$((F_WARN+1))
    fi

    # 注：B4 的 pypi simple/packages tier 直连 repo.huaweicloud 等上游，验证回退链与官方源
    # 可达性，与第 4 input 是否启用无关（3-input 集群下 hw-simple-requests.body 仍由 A4 直连取得）。
    echo "--- B4. pypi tier：simple（repo/USTC/NJU/官方）与 packages（repo/NJU/files.pythonhosted/USTC 已知 403）---"
    fb_tier pypi-repo-simple "https://repo.huaweicloud.com/repository/pypi/simple/requests/" 0 "200" "" 'href="[.][.]/[.][.]/packages/' "" 1 "repo.huaweicloud simple"
    fb_tier pypi-ustc-simple "https://mirrors.ustc.edu.cn/pypi/simple/requests/" 0 "200" "" 'href="[.][.]/[.][.]/packages/' "" 1 "USTC simple"
    fb_tier pypi-nju-simple "https://mirror.nju.edu.cn/pypi/web/simple/requests/" 0 "200" "" 'href="[.][.]/[.][.]/packages/' "" 1 "NJU simple"
    fb_tier pypi-official-simple "https://pypi.org/simple/requests/" 0 "200" "" 'files[.]pythonhosted[.]org' "" 0 "官方 simple"
    if [ -n "$FB_HW_PKG_PATH" ]; then
        fb_tier pypi-repo-package "https://repo.huaweicloud.com/repository/pypi/$FB_HW_PKG_PATH" 1 "200,206" "" "$pkg_magic" "" 1 "repo packages"
        fb_tier pypi-nju-package "https://mirror.nju.edu.cn/pypi/web/$FB_HW_PKG_PATH" 1 "200,206" "" "$pkg_magic" "" 1 "NJU packages"
        fb_tier pypi-files-package "https://files.pythonhosted.org/$FB_HW_PKG_PATH" 1 "200,206" "" "$pkg_magic" "" 0 "files.pythonhosted packages"
        fb_tier pypi-ustc-package "https://mirrors.ustc.edu.cn/pypi/$FB_HW_PKG_PATH" 1 "200,206" "403" "$pkg_magic" "" 1 "USTC packages 已知 403"
    else
        echo "⚠️ tier pypi packages 跳过（未解析出真实包路径）"; F_WARN=$((F_WARN+1))
    fi

    echo "--- B5. mirror.sjtu 输入 tier：mirror→ftp→s3 与 DPO /pypi-packages/ 现状 ---"
    mirror_pkg_link="$FB_SJTU_PKG_LINK"
    [ -n "$mirror_pkg_link" ] || mirror_pkg_link="$FB_DPO_PKG_LINK"
    if [ -n "$mirror_pkg_link" ]; then
        echo "  → tier pypi-packages 真实包: $mirror_pkg_link"
        s3_magic=$(fb_magic_for "$mirror_pkg_link")
        fb_tier mirror-sjtu-pypi-packages "https://mirror.sjtu.edu.cn$mirror_pkg_link" 0 "302" "" "" '^https://ftp[.]sjtu[.]edu[.]cn/pypi-packages/' 0 "mirror→ftp"
        fb_tier ftp-sjtu-pypi-packages "https://ftp.sjtu.edu.cn$mirror_pkg_link" 0 "301" "" "" '^https://s3[.]jcloud[.]sjtu[.]edu[.]cn/' 1 "ftp→s3"
        s3_pkg=$(sed -n 's/^[Ll]ocation: *//p' "$FB_DIR/tier-ftp-sjtu-pypi-packages.hdr" 2>/dev/null | tr -d '\r' | head -1)
        if [ -n "$s3_pkg" ]; then
            fb_tier s3-sjtu-pypi-packages "$s3_pkg" 1 "200,206" "" "$s3_magic" "" 1 "s3 pypi-packages Range"
        else
            echo "✗ tier s3-sjtu-pypi-packages 未能从 ftp 301 解析 Location"; F_FAIL=$((F_FAIL+1))
        fi
        fb_tier dpo-pypi-packages "https://download.pytorch.org$mirror_pkg_link" 0 "200,206" "403,404" "" "" 0 "DPO 无等价托管（已知 403/404，记录现状）"
    else
        echo "⚠️ tier mirror.sjtu /pypi-packages 跳过（未解析出 /pypi-packages 链接）"; F_WARN=$((F_WARN+1))
    fi

    echo "RESULT: pass=$F_PASS fail=$F_FAIL warn=$F_WARN (B 上游 tier 可达性)"
    if [ "$F_FAIL" -eq 0 ]; then
        echo "✅ fallback 上游 tier 可达性检查完成（pass=$F_PASS warn=$F_WARN）"
        return 0
    fi
    echo "❌ fallback 上游 tier 可达性失败 $F_FAIL 条"
    return 1
}

# =============================================================================
# git smart fallback 组（squid.fallbackProxy.gitSmart，W9）
#
# 被验证系统：https://github.com/opensourceways/ascend-ci-deployment/pull/3638（chart 0.1.48；
# gitSmart 拆成 github / gitcode 两个开关；当前 gy-006 等 6 集群仅开 gitcode 开关（github 关闭、
# urlRewrite.gitCdn=true）：github upload-pack 走 gitCdn 302→git-cdn（无 fallback），
# gitcode/atomgit upload-pack 走 fallback peer→nginx→git-cdn-gitcode（200+X-Fallback-Proxy）；
# 旧 both-on（github/gitcode 都开、gitCdn 关闭）仍兼容）。
# 行为契约（按 host 自适应，2026-12-31）：
#   正向：
#     - gitcode/atomgit：upload-pack 必须 fallback 200 + X-Fallback-Proxy: 1 + 无 Location；
#     - github：允许 fallback 200+X-Fallback-Proxy（旧 both-on/未来 gitSmart.github 开）或
#       gitCdn 301/302/303/307/308 + Location 命中 git-cdn/git-cdn-gitcode（无 fallback 头）；
#       github 裸直连（既非 fallback 也非 git-cdn 302）判红。
#     真实 git clone/fetch 经代理：gitcode/atomgit trace 命中 fallback+POST；github gitCdn 302
#     模式 trace 要求 git-cdn Location/重定向与 POST（不要求 fallback 头）；origin 不得被 runner
#     gitconfig 改写；partial clone lazy fetch 同 host 模式断言。
#   负向：push（info/refs?service=git-receive-pack / git-receive-pack）与 LFS
#     （info/lfs/objects/batch）不匹配 fallback ACL，直连 origin（无 X-Fallback-Proxy，
#     也不得被 302 到 git-cdn）；dumb/archive/raw/API 同样不进 sidecar；gitcode release 直连 origin；
#     github upload-pack 的 gitCdn 302 属合法路径，不在负向断言（仅非 upload-pack 端点判 302 残留）。
#    gitcode release 下载（/<owner>/<repo>/releases/download/<tag>/<asset>）也不匹配
#    upload-pack ACL：经代理直连 origin（无 X-Fallback-Proxy、无 git-cdn Location），
#    通常 302 → file-cdn.gitcode.com；bounds 增加守护。
# 策略自适应：探测三 host upload-pack，按 host 分类 mode（fallback / gitcdn302 / other）；
#   gitcode/atomgit 必须 fallback，github 允许 fallback 或 gitcdn302；全部 host 无 fallback
#   （非 gitSmart/仅旧 gitCdn 302）→ 三 phase exit 2 SKIP；有 fallback 但 host 模式不符 → FAIL。
# runner gitconfig：gy-006 runner PodTemplate 的 insteadOf 清理随 PR #3638 尚未同步
#   （ConfigMap 由 ArgoCD 管理），paths/write 阶段开头在真实 runner gitconfig 上只移除
#   三条「github/gitcode/atomgit → git-cdn」insteadOf（先备份 runner-gitconfig.before/after
#   到 artifact，保留其它配置），随后用真实配置 + squid 执行所有 git 操作，不再用
#   GIT_CONFIG_GLOBAL/SYSTEM=/dev/null 绕过。
# 证据：phase 日志写 git-smart-paths.phase.log / git-smart-bounds.phase.log /
#   git-smart-write.phase.log；curl stderr 与重试在 $RESULTS_DIR/git-smart.log；响应头/
#   正文/git trace/gitconfig 备份在 $RESULTS_DIR/git-smart/ 下，随 artifact
#   test-squid-git-smart 上传（token 不落盘/不输出）。
# =============================================================================

GS_GITHUB_REPO="${GIT_SMART_GITHUB_REPO:-https://github.com/ascend-gha-runners/squid-gha-integration-test.git}"
GS_GITCODE_REPO="${GIT_SMART_GITCODE_REPO:-https://gitcode.com/cann/catlass.git}"
GS_ATOMGIT_REPO="${GIT_SMART_ATOMGIT_REPO:-https://atomgit.com/cann/catlass.git}"
GS_HOSTS="${GIT_SMART_HOSTS:-github gitcode atomgit}"
GS_RAW_URL="${GIT_SMART_RAW_URL:-https://raw.githubusercontent.com/ascend-gha-runners/squid-gha-integration-test/main/README.md}"
GS_ARCHIVE_URL="${GIT_SMART_ARCHIVE_URL:-https://github.com/ascend-gha-runners/squid-gha-integration-test/archive/refs/heads/main.tar.gz}"
GS_RELEASE_URL="${GIT_SMART_RELEASE_URL:-https://gitcode.com/zhoucungen/gitcode-oauth/releases/download/v0.0.1/install.sh}"
GS_HTTP_TIMEOUT="${GIT_SMART_HTTP_TIMEOUT:-120}"
GS_NEG_TIMEOUT="${GIT_SMART_NEG_TIMEOUT:-45}"
GS_LS_TIMEOUT="${GIT_SMART_LS_TIMEOUT:-120}"
GS_CLONE_TIMEOUT="${GIT_SMART_CLONE_TIMEOUT:-240}"
GS_WRITE="${GIT_SMART_WRITE:-0}"
GS_GC_API="${GIT_SMART_GC_API:-https://gitcode.com/api/v5}"
GS_GC_TOKEN="${GIT_SMART_GITCODE_TOKEN:-}"
GS_GC_BASE="${GIT_SMART_GC_BASE:-https://gitcode.com}"
GS_ATOMGIT_BASE="${GIT_SMART_ATOMGIT_BASE:-https://atomgit.com}"
GS_GIT_ENV=()

GS_PASS=0; GS_FAIL=0; GS_WARN=0
GS_MODE_GITHUB=""; GS_MODE_GITCODE=""; GS_MODE_ATOMGIT=""

gs_host_mode() {
    case "$1" in
        github)  printf '%s' "${GS_MODE_GITHUB:-fallback}" ;;
        gitcode) printf '%s' "${GS_MODE_GITCODE:-fallback}" ;;
        atomgit) printf '%s' "${GS_MODE_ATOMGIT:-fallback}" ;;
        *)       printf '%s' "fallback" ;;
    esac
}

gs_set_host_mode() {
    case "$1" in
        github)  GS_MODE_GITHUB="$2" ;;
        gitcode) GS_MODE_GITCODE="$2" ;;
        atomgit) GS_MODE_ATOMGIT="$2" ;;
    esac
}

gs_repo_for_host() {
    case "$1" in
        github)  printf '%s' "$GS_GITHUB_REPO" ;;
        gitcode) printf '%s' "$GS_GITCODE_REPO" ;;
        atomgit) printf '%s' "$GS_ATOMGIT_REPO" ;;
        *) return 1 ;;
    esac
}

gs_hdr_fallback() {  # 响应头 X-Fallback-Proxy 的值（无则「无」）
    local v
    v=$(sed -n 's/^[Xx]-[Ff]allback-[Pp]roxy: *//p' "$1" 2>/dev/null | tr -d '\r' | head -1)
    echo "${v:-无}"
}

gs_hdr_has_fallback() {
    grep -qi '^x-fallback-proxy: *1' "$1" 2>/dev/null
}

gs_hdr_location() {
    sed -n 's/^[Ll]ocation: *//p' "$1" 2>/dev/null | tr -d '\r' | head -1
}

gs_hdr_cache_status() {
    sed -n 's/^[Cc]ache-[Ss]tatus: *//p' "$1" 2>/dev/null | tr -d '\r' | head -1
}

gs_b64() {
    printf '%s' "$1" | base64 -w0 2>/dev/null || printf '%s' "$1" | base64 | tr -d '\n'
}

gs_http() {  # gs_http <timeout> <attempts> <hdr> <body> <url> [curl args...] —— 不跟随 3xx，stdout 输出 http_code
    # 统一带 git 客户端 UA：git-cdn 的 redirect_browsers() 对不含 "git" 的 UA 返回 308 跳回
    # 上游（gy-006 实测 curl 默认 UA 下三 host 均 308 + X-Fallback-Proxy: 1，Location 指上游），
    # 只有 UA 含 git 才进入 git-cdn 的缓存/回源逻辑；不跟随 3xx，避免把跳转页当响应正文。
    local tmo="$1" attempts="$2" hdr="$3" body="$4" url="$5"
    shift 5
    local attempt code
    rm -f "$hdr" "$body"
    for attempt in $(seq 1 "$attempts"); do
        code=$(curl -sS --max-time "$tmo" -A 'git/2.43.0' -H 'Cache-Control: no-cache' \
            -D "$hdr" -o "$body" -w '%{http_code}' "$@" "$url" 2>>"$RESULTS_DIR/git-smart.log")
        [ -n "$code" ] || code=000
        case "$code" in
            000|502|503|504) [ "$attempt" -lt "$attempts" ] && { sleep 2; continue; } ;;
        esac
        break
    done
    printf '%s' "$code"
}

gs_policy_check() {  # 0=gitSmart 生效；2=非 gitSmart（SKIP）；1=策略/模式异常（FAIL）
    # 注意：GitHub 的 info/refs 不接受额外 query（?service=git-upload-pack&x=1 → 404），
    # 因此策略探测用原样 URL，只靠请求头 Cache-Control: no-cache（gs_http 自带）规避旧缓存；
    # git 端点在 fallback 配置里已显式 cache deny，不落盘。
    # 按 host 自适应（2026-12-31 gy-006 hybrid：gitSmart.gitcode=true + gitSmart.github=false +
    # urlRewrite.gitCdn=true）：gitcode/atomgit 必须 fallback（200 + X-Fallback-Proxy: 1 + 无 Location）；
    # github 允许 fallback（200 + X-Fallback-Proxy: 1）或 gitCdn 302（301/302/303/307/308 +
    # Location 命中 git-cdn/git-cdn-gitcode，且无 fallback 头）。github 裸直连（既无 fallback 也非
    # git-cdn 302）在 gitSmart 生效集群判红；全部 host 无 fallback 时按非 gitSmart/旧 gitCdn 302
    # 处理为 SKIP（exit 2），保持旧行为。
    local host repo url hdr body code fbh loc mode any_2xx=0 saw_gitcdn_302=0 any_fallback=0 detail="" bad=0
    GS_MODE_GITHUB=""; GS_MODE_GITCODE=""; GS_MODE_ATOMGIT=""
    for host in $GS_HOSTS; do
        repo=$(gs_repo_for_host "$host") || { echo "✗ 未知 GIT_SMART_HOSTS 项: $host"; return 1; }
        url="${repo%/}/info/refs?service=git-upload-pack"
        hdr="$GS_DIR/policy-$host.hdr"; body="$GS_DIR/policy-$host.body"
        code=$(gs_http "$GS_HTTP_TIMEOUT" 3 "$hdr" "$body" "$url" -H 'Accept: application/x-git-upload-pack-advertisement')
        fbh=$(gs_hdr_fallback "$hdr")
        loc=$(gs_hdr_location "$hdr")
        mode="other"
        if [ "$code" = "200" ] && gs_hdr_has_fallback "$hdr"; then
            mode="fallback"; any_fallback=1
        elif { [ "$code" = "301" ] || [ "$code" = "302" ] || [ "$code" = "303" ] || [ "$code" = "307" ] || [ "$code" = "308" ]; } \
            && printf '%s' "$loc" | grep -qiE 'git-cdn|git_cdn' && ! gs_hdr_has_fallback "$hdr"; then
            mode="gitcdn302"; saw_gitcdn_302=1
        fi
        gs_set_host_mode "$host" "$mode"
        detail="${detail}    - $host mode=$mode GET=$code fb=$fbh location=${loc:-无} url=$url
"
        case "$code" in 2??) any_2xx=1 ;; esac
    done
    if [ "$any_fallback" -eq 0 ]; then
        echo "策略探测明细："
        printf '%s' "$detail"
        if [ "$saw_gitcdn_302" = 1 ]; then
            echo "⏭️ 当前集群未启用 gitSmart fallback（仅 gitCdn 302 / 非 gitSmart）：整阶段 SKIP（exit 2）"
            return 2
        fi
        if [ "$any_2xx" = 1 ]; then
            echo "⏭️ 三 host upload-pack 均无 X-Fallback-Proxy: 1（非 gitSmart 集群）：整阶段 SKIP（exit 2）"
            return 2
        fi
        echo "✗ gitSmart 策略探测失败：三 host 均非 2xx 且无 fallback 头（fallback peer / nginx sidecar / git-cdn 链路异常？）"
        return 1
    fi
    for host in $GS_HOSTS; do
        mode=$(gs_host_mode "$host")
        case "$host" in
            gitcode|atomgit)
                if [ "$mode" != "fallback" ]; then
                    echo "✗ $host upload-pack 必须走 fallback（200 + X-Fallback-Proxy: 1 + 无 Location），实际 mode=$mode"
                    bad=1
                fi ;;
            github)
                if [ "$mode" != "fallback" ] && [ "$mode" != "gitcdn302" ]; then
                    echo "✗ github upload-pack 既非 fallback（200+X-Fallback-Proxy: 1）也非 gitCdn 302（Location 命中 git-cdn）：mode=$mode"
                    bad=1
                fi ;;
        esac
    done
    echo "策略探测明细："
    printf '%s' "$detail"
    if [ "$bad" -ne 0 ]; then
        echo "✗ gitSmart 策略探测失败：host 模式不符合预期（gitcode/atomgit 必须 fallback；github 允许 fallback 或 gitCdn 302）"
        return 1
    fi
    echo "--- gitSmart 策略探测：github=${GS_MODE_GITHUB:-n/a} gitcode=${GS_MODE_GITCODE:-n/a} atomgit=${GS_MODE_ATOMGIT:-n/a}（fallback=200+X-Fallback-Proxy；gitcdn302=3xx→git-cdn）---"
    GS_POLICY_HOST=""
    for host in $GS_HOSTS; do
        if [ "$(gs_host_mode "$host")" = "fallback" ]; then GS_POLICY_HOST="$host"; break; fi
    done
    return 0
}

gs_check_upload_pack() {  # <host> <repo>；返回 0=PASS 1=FAIL 2=WARN（host 不可达）
    local host="$1" repo="$2" url hdr body code fbh loc cs ctype mode
    url="${repo%/}/info/refs?service=git-upload-pack"
    hdr="$GS_DIR/upload-pack-$host.hdr"; body="$GS_DIR/upload-pack-$host.body"
    code=$(gs_http "$GS_HTTP_TIMEOUT" 3 "$hdr" "$body" "$url" -H 'Accept: application/x-git-upload-pack-advertisement')
    fbh=$(gs_hdr_fallback "$hdr"); loc=$(gs_hdr_location "$hdr")
    cs=$(gs_hdr_cache_status "$hdr")
    ctype=$(sed -n 's/^[Cc]ontent-[Tt]ype: *//p' "$hdr" 2>/dev/null | tr -d '\r' | head -1)
    mode=$(gs_host_mode "$host")
    # github 的 gitCdn 302 合法模式（gy-006 hybrid：gitSmart.github=false + urlRewrite.gitCdn=true）：
    # 初始 GET 301/302/303/307/308，Location 必须命中集群 git-cdn/git-cdn-gitcode，且无 fallback 头；
    # 不要求响应体为 git 广告（客户端会跟随 Location）。
    if [ "$host" = "github" ] && [ "$mode" = "gitcdn302" ]; then
        case "$code" in
            301|302|303|307|308)
                if gs_hdr_has_fallback "$hdr"; then
                    GS_FAIL=$((GS_FAIL+1))
                    echo "✗ github upload-pack GET=$code gitCdn 302 不应带 X-Fallback-Proxy: $fbh（fallback 与 302 互斥）location=${loc:-无} url=$url"
                    return 1
                fi
                case "$loc" in
                    *git-cdn*|*git_cdn*)
                        GS_PASS=$((GS_PASS+1))
                        echo "✓ github upload-pack GET=$code → git-cdn（gitCdn 302 模式；Location=$loc；无 fallback 头）url=$url"
                        return 0 ;;
                    *)
                        GS_FAIL=$((GS_FAIL+1))
                        echo "✗ github upload-pack GET=$code 但 Location 未命中 git-cdn（Location=${loc:-无}）url=$url"
                        return 1 ;;
                esac ;;
            000|502|503|504)
                GS_WARN=$((GS_WARN+1))
                echo "⚠️ github upload-pack GET=$code（gitCdn/上游不可达，WARN）fb=$fbh location=${loc:-无} url=$url"
                return 2 ;;
            *)
                GS_FAIL=$((GS_FAIL+1))
                echo "✗ github upload-pack GET=$code 期望=302→git-cdn（gitCdn 302 模式；禁止裸直连）fb=$fbh location=${loc:-无} url=$url"
                return 1 ;;
        esac
    fi
    # fallback 模式（gitcode/atomgit 必须；github 在 gitSmart.github=true 时）
    case "$code" in
        200) ;;
        000|502|503|504)
            GS_WARN=$((GS_WARN+1))
            echo "⚠️ $host upload-pack GET=$code（fallback/cdn 上游不可达，WARN）fb=$fbh location=${loc:-无} url=$url"
            return 2 ;;
        *)
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ $host upload-pack GET=$code 期望=200（fallback 应直接 200，禁止 3xx；mode=$mode）fb=$fbh location=${loc:-无} url=$url"
            return 1 ;;
    esac
    if ! gs_hdr_has_fallback "$hdr"; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host upload-pack GET=200 缺 X-Fallback-Proxy: 1（fb=$fbh；未走 fallback）url=$url"
        return 1
    fi
    if [ -n "$loc" ]; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host upload-pack GET=200 不应有 Location（fallback 模式不应有 302）: $loc url=$url"
        return 1
    fi
    if ! grep -aq '# service=git-upload-pack' "$body" 2>/dev/null; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host upload-pack GET=200 响应体不是 git-upload-pack 广告（content-type=${ctype:-无}）url=$url"
        return 1
    fi
    if ! grep -aq 'refs/' "$body" 2>/dev/null; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host upload-pack GET=200 广告无 refs/（content-type=${ctype:-无}）url=$url"
        return 1
    fi
    GS_PASS=$((GS_PASS+1))
    echo "✓ $host upload-pack GET=200 fb=$fbh location=无 cache=${cs:-无} content-type=${ctype:-无} body=$(wc -c < "$body" | tr -d ' ')B url=$url"
    return 0
}

gs_prepare_runner_gitconfig() {  # 运行时从 runner 真实全局 gitconfig 移除三 host → git-cdn 的 insteadOf；先备份到 $RESULTS_DIR
    local cfg before after global_out all_out rc=0 key val removed=0 matched=0 h u got bad=0
    GS_DIR="${GS_DIR:-$RESULTS_DIR/git-smart}"; mkdir -p "$GS_DIR"
    echo "--- runner gitconfig 准备：移除 github/gitcode/atomgit → git-cdn 的 insteadOf（保留其它配置；先备份到 artifact）---"
    cfg=$(git config --global --show-origin --list 2>/dev/null | head -1 | cut -f1)
    case "$cfg" in
        file:*) cfg="${cfg#file:}" ;;
        *) cfg="${HOME:-/root}/.gitconfig" ;;
    esac
    echo "  git 全局配置: $cfg（HOME=${HOME:-无}）"
    if [ -f "$cfg" ]; then
        if [ ! -f "$GS_DIR/runner-gitconfig.before" ]; then
            cp "$cfg" "$GS_DIR/runner-gitconfig.before" 2>/dev/null && chmod 600 "$GS_DIR/runner-gitconfig.before" || true
        fi
    fi
    if [ -f /root/.gitconfig ] && [ "$cfg" != "/root/.gitconfig" ] && [ ! -f "$GS_DIR/runner-root-gitconfig.before" ]; then
        cp /root/.gitconfig "$GS_DIR/runner-root-gitconfig.before" 2>/dev/null && chmod 600 "$GS_DIR/runner-root-gitconfig.before" || true
    fi
    rc=0
    all_out=$(git config --show-origin --get-regexp '^url\..*\.insteadof$' 2>&1) || rc=$?
    if [ "$rc" -gt 1 ] || printf '%s' "$all_out" | grep -q '^fatal:'; then
        echo "✗ 读取 runner gitconfig 失败（rc=$rc）：$all_out"
        GS_FAIL=$((GS_FAIL+1)); return 1
    fi
    if [ -n "$all_out" ]; then
        echo "  移除前 url.*.insteadOf（含 origin）："
        printf '%s\n' "$all_out" | sed 's/^/    /'
    else
        echo "  （移除前无 url.*.insteadOf 配置）"
    fi
    rc=0
    global_out=$(git config --global --get-regexp '^url\..*\.insteadof$' 2>/dev/null) || rc=$?
    if [ -n "$global_out" ]; then
        while IFS=$' \t' read -r key val; do
            [ -n "$key" ] || continue
            case "$key" in
                *git-cdn*|*git_cdn*) ;;
                *) continue ;;
            esac
            case "$val" in
                https://github.com/|https://github.com|https://gitcode.com/|https://gitcode.com|https://atomgit.com/|https://atomgit.com) ;;
                *) continue ;;
            esac
            matched=$((matched+1))
            if git config --global --unset-all "$key" 2>/dev/null; then
                removed=$((removed+1))
                echo "  - 已移除 insteadOf: $key = $val"
            fi
        done <<< "$global_out"
    fi
    rc=0
    all_out=$(git config --show-origin --get-regexp '^url\..*\.insteadof$' 2>&1) || rc=$?
    if [ "$rc" -gt 1 ] || printf '%s' "$all_out" | grep -q '^fatal:'; then
        echo "✗ 移除后读取 runner gitconfig 失败（rc=$rc）：$all_out"
        GS_FAIL=$((GS_FAIL+1)); return 1
    fi
    if printf '%s\n' "$all_out" | grep -qiE 'git-cdn|git_cdn' && printf '%s\n' "$all_out" | grep -qiE 'github\.com|gitcode\.com|atomgit\.com'; then
        echo "✗ 移除后仍存在三 host → git-cdn 的 insteadOf（可能来自 system/include 配置）："
        printf '%s\n' "$all_out" | sed 's/^/    /'
        GS_FAIL=$((GS_FAIL+1)); return 1
    fi
    for h in github.com gitcode.com atomgit.com; do
        u="https://$h/owner/repo.git"
        got=$(git ls-remote --get-url "$u" 2>/dev/null || true)
        if [ "$got" != "$u" ]; then
            echo "✗ git URL 解析仍被改写：$u → ${got:-<空>}"
            bad=1
        fi
    done
    if [ "$bad" -ne 0 ]; then
        GS_FAIL=$((GS_FAIL+1)); return 1
    fi
    if [ -f "$cfg" ]; then
        cp "$cfg" "$GS_DIR/runner-gitconfig.after" 2>/dev/null && chmod 600 "$GS_DIR/runner-gitconfig.after" || true
    fi
    echo "  （匹配 $matched 条 git-cdn insteadOf，unset $removed 次；其余 insteadOf 保持不动）"
    GS_PASS=$((GS_PASS+1))
    echo "✓ runner gitconfig 已就绪：三 host 无 git-cdn insteadOf（git ls-remote --get-url 均返回原 URL）；后续 git 流量经 squid"
    return 0
}

gs_check_git_client() {  # <host> <repo>：真实 runner gitconfig（已移除 git-cdn insteadOf）；按 host 模式断言 ls-remote/浅克隆/lazy（github 允许 gitCdn 302；gitcode/atomgit 要求 fallback）
    local host="$1" repo="$2" trace out rc head_sha origin n_fb cdir clog lazy_file lazy_trace lazy_blob lazy_rc lazy_size mode
    mode=$(gs_host_mode "$host")
    trace="$GS_DIR/ls-remote-$host.trace"; out="$GS_DIR/ls-remote-$host.out"
    rc=0
    git_to "$GS_LS_TIMEOUT" env GIT_TERMINAL_PROMPT=0 GIT_TRACE_CURL=1 GIT_TRACE_CURL_NO_DATA=1 GIT_TRACE_REDACT=1 \
        git ls-remote --heads "$repo" > "$out" 2> "$trace" || rc=$?
    if [ "$rc" -ne 0 ] || ! grep -q 'refs/heads/' "$out" 2>/dev/null; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host git ls-remote 失败（rc=$rc；真实 runner gitconfig（已移除 git-cdn insteadOf），流量经代理）"
        tail -n 4 "$trace" 2>/dev/null | sed 's/^/    /'
        return 1
    fi
    n_fb=$(grep -aic 'x-fallback-proxy: *1' "$trace" 2>/dev/null || true); [ -n "$n_fb" ] || n_fb=0
    if [ "$host" = "github" ] && [ "$mode" = "gitcdn302" ]; then
        if ! grep -aiq 'location: .*git-cdn' "$trace" 2>/dev/null && ! grep -aiq 'redirecting to .*git-cdn' "$trace" 2>/dev/null; then
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ github git ls-remote 成功但 trace 未见 git-cdn 302/Location（gitCdn 302 模式；X-Fallback-Proxy 命中 ${n_fb} 次）"
            return 1
        fi
        GS_PASS=$((GS_PASS+1))
        echo "✓ github git ls-remote 成功（refs=$(wc -l < "$out" | tr -d ' ') 条；gitCdn 302→git-cdn，trace Location 命中；X-Fallback-Proxy 命中 ${n_fb} 次）"
    else
        if ! grep -aiq 'x-fallback-proxy: *1' "$trace" 2>/dev/null; then
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ $host git ls-remote 成功但 trace 未见 X-Fallback-Proxy: 1（未走 fallback？）"
            return 1
        fi
        if grep -aiq 'location: .*git-cdn' "$trace" 2>/dev/null; then
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ $host git ls-remote trace 出现 git-cdn Location（fallback 模式不应有 302）"
            return 1
        fi
        GS_PASS=$((GS_PASS+1))
        echo "✓ $host git ls-remote 成功（refs=$(wc -l < "$out" | tr -d ' ') 条；trace X-Fallback-Proxy 命中 ${n_fb} 次）"
    fi

    cdir="$GS_DIR/clone-$host"; trace="$GS_DIR/clone-$host.trace"; clog="$GS_DIR/clone-$host.log"
    rm -rf "$cdir"
    rc=0
    git_to "$GS_CLONE_TIMEOUT" env GIT_TERMINAL_PROMPT=0 GIT_TRACE_CURL=1 GIT_TRACE_CURL_NO_DATA=1 GIT_TRACE_REDACT=1 \
        git clone -q --depth 1 --filter=blob:none --no-checkout "$repo" "$cdir" > "$clog" 2> "$trace" || rc=$?
    if [ "$rc" -ne 0 ]; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host 浅克隆失败（rc=$rc；POST git-upload-pack 未通过）"
        tail -n 5 "$trace" 2>/dev/null | sed 's/^/    /'
        return 1
    fi
    head_sha=$(git -C "$cdir" rev-parse --verify -q HEAD 2>/dev/null || true)
    origin=$(git -C "$cdir" config --get remote.origin.url 2>/dev/null || true)
    if [ -z "$head_sha" ]; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host 浅克隆后 HEAD 不可解析（origin=$origin）"
        return 1
    fi
    if [ "$origin" != "$repo" ]; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host 浅克隆 origin=$origin ≠ $repo（runner gitconfig 改写了 URL，测到的不是 squid fallback 层）"
        return 1
    fi
    if ! grep -aq 'POST /.*git-upload-pack' "$trace" 2>/dev/null; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host 浅克隆 trace 未见 POST /<repo>/git-upload-pack（POST 端点未覆盖）"
        return 1
    fi
    n_fb=$(grep -aic 'x-fallback-proxy: *1' "$trace" 2>/dev/null || true); [ -n "$n_fb" ] || n_fb=0
    if [ "$host" = "github" ] && [ "$mode" = "gitcdn302" ]; then
        if ! grep -aiq 'location: .*git-cdn' "$trace" 2>/dev/null && ! grep -aiq 'redirecting to .*git-cdn' "$trace" 2>/dev/null; then
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ github 浅克隆 trace 未见 git-cdn 302/Location（gitCdn 302 模式；POST 已见）"
            return 1
        fi
        GS_PASS=$((GS_PASS+1))
        echo "✓ github 浅克隆成功（HEAD=${head_sha:0:12} origin=$origin；gitCdn 302→git-cdn，trace Location 命中且含 POST git-upload-pack；X-Fallback-Proxy 命中 ${n_fb} 次）"
    else
        if [ "$n_fb" -lt 2 ]; then
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ $host 浅克隆 trace X-Fallback-Proxy 命中 ${n_fb} 次（期望 ≥2：GET info/refs + POST git-upload-pack）"
            return 1
        fi
        if grep -aiq 'location: .*git-cdn' "$trace" 2>/dev/null; then
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ $host 浅克隆 trace 出现 git-cdn Location（fallback 模式不应有 302）"
            return 1
        fi
        GS_PASS=$((GS_PASS+1))
        echo "✓ $host 浅克隆成功（HEAD=${head_sha:0:12} origin=$origin；POST git-upload-pack 经 fallback，X-Fallback-Proxy 命中 ${n_fb} 次）"
    fi
    # B1. partial clone lazy 对象获取（2026-12-30 增补）：blob:none clone 后选 README（或首个文件）
    # 单文件 show，触发 promisor lazy fetch；断言 rc=0、trace 命中 X-Fallback-Proxy 且含 POST
    # git-upload-pack（不拉全库大 blob；lazy 请求未走 fallback / 直连 origin 均判红）。
    lazy_file=$(git -C "$cdir" ls-tree -r --name-only HEAD 2>/dev/null | grep -m1 -E '(^|/)README(\.md|\.rst|\.txt)?$' || true)
    [ -n "$lazy_file" ] || lazy_file=$(git -C "$cdir" ls-tree -r --name-only HEAD 2>/dev/null | head -1)
    if [ -z "$lazy_file" ]; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host blob:none clone 后未找到可测文件（无法触发 lazy 对象获取）"
        return 1
    fi
    lazy_trace="$GS_DIR/lazy-$host.trace"; lazy_blob="$GS_DIR/lazy-$host.blob"
    lazy_rc=0
    git_to "$GS_LS_TIMEOUT" env GIT_TERMINAL_PROMPT=0 GIT_TRACE_CURL=1 GIT_TRACE_CURL_NO_DATA=1 GIT_TRACE_REDACT=1 \
        git -C "$cdir" show "HEAD:$lazy_file" > "$lazy_blob" 2> "$lazy_trace" || lazy_rc=$?
    if [ "$lazy_rc" -ne 0 ] || [ ! -s "$lazy_blob" ]; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host blob:none lazy 获取失败（git show HEAD:$lazy_file rc=$lazy_rc；promisor lazy fetch 未成功）"
        tail -n 4 "$lazy_trace" 2>/dev/null | sed 's/^/    /'
        return 1
    fi
    if ! grep -aq 'POST /.*git-upload-pack' "$lazy_trace" 2>/dev/null; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $host blob:none lazy 获取 trace 未见 POST /.*git-upload-pack（lazy 对象未命中 POST 端点）"
        return 1
    fi
    n_fb=$(grep -aic 'x-fallback-proxy: *1' "$lazy_trace" 2>/dev/null || true); [ -n "$n_fb" ] || n_fb=0
    lazy_size=$(wc -c < "$lazy_blob" | tr -d ' ')
    if [ "$host" = "github" ] && [ "$mode" = "gitcdn302" ]; then
        if ! grep -aiq 'location: .*git-cdn' "$lazy_trace" 2>/dev/null && ! grep -aiq 'redirecting to .*git-cdn' "$lazy_trace" 2>/dev/null; then
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ github blob:none lazy 获取 trace 未见 git-cdn 302/Location（gitCdn 302 模式；X-Fallback-Proxy 命中 ${n_fb} 次）"
            return 1
        fi
        GS_PASS=$((GS_PASS+1))
        echo "✓ github lazy 对象获取成功（blob:none show HEAD:$lazy_file，${lazy_size}B；gitCdn 302→git-cdn，trace Location 命中且含 POST git-upload-pack；X-Fallback-Proxy 命中 ${n_fb} 次）"
    else
        if ! grep -aiq 'x-fallback-proxy: *1' "$lazy_trace" 2>/dev/null; then
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ $host blob:none lazy 获取 trace 未见 X-Fallback-Proxy: 1（lazy 请求未走 fallback）"
            return 1
        fi
        if grep -aiq 'location: .*git-cdn' "$lazy_trace" 2>/dev/null; then
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ $host blob:none lazy 获取 trace 出现 git-cdn Location（fallback 模式不应有 302）"
            return 1
        fi
        GS_PASS=$((GS_PASS+1))
        echo "✓ $host lazy 对象获取成功（blob:none show HEAD:$lazy_file，${lazy_size}B；trace X-Fallback-Proxy 命中 ${n_fb} 次，含 POST git-upload-pack）"
    fi
    return 0
}

gs_check_tree_zero() {  # 可选：github --filter=tree:0 clone → 单文件 show（lazy 树+blob）；按 github 模式断言（gitCdn 302 或 fallback）；失败/超时记 WARN，成功计 PASS
    local repo="$GS_GITHUB_REPO" cdir="$GS_DIR/clone-tree0" trace="$GS_DIR/clone-tree0.trace"
    local clog="$GS_DIR/clone-tree0.log" blob="$GS_DIR/clone-tree0.blob" rc=0 n_fb mode
    mode=$(gs_host_mode github)
    echo "--- B2. 可选：github --filter=tree:0 clone → 单文件 lazy show（gitCdn 302 或 fallback；失败/超时记 WARN）---"
    rm -rf "$cdir"
    git_to "$GS_CLONE_TIMEOUT" env GIT_TERMINAL_PROMPT=0 GIT_TRACE_CURL=1 GIT_TRACE_CURL_NO_DATA=1 GIT_TRACE_REDACT=1 \
        git clone -q --depth 1 --filter=tree:0 --no-checkout "$repo" "$cdir" > "$clog" 2> "$trace" || rc=$?
    if [ "$rc" -ne 0 ]; then
        GS_WARN=$((GS_WARN+1))
        echo "⚠️ github tree:0 clone 失败（rc=$rc；可选检查 WARN）"
        tail -n 3 "$trace" 2>/dev/null | sed 's/^/    /'
        return 0
    fi
    rc=0
    git_to "$GS_LS_TIMEOUT" env GIT_TERMINAL_PROMPT=0 GIT_TRACE_CURL=1 GIT_TRACE_CURL_NO_DATA=1 GIT_TRACE_REDACT=1 \
        git -C "$cdir" show "HEAD:README.md" > "$blob" 2> "$trace" || rc=$?
    if [ "$rc" -ne 0 ] || [ ! -s "$blob" ]; then
        GS_WARN=$((GS_WARN+1))
        echo "⚠️ github tree:0 clone 后 show HEAD:README.md 失败（rc=$rc；可选检查 WARN）"
        tail -n 3 "$trace" 2>/dev/null | sed 's/^/    /'
        return 0
    fi
    n_fb=$(grep -aic 'x-fallback-proxy: *1' "$trace" 2>/dev/null || true); [ -n "$n_fb" ] || n_fb=0
    if [ "$mode" = "gitcdn302" ]; then
        if ! grep -aq 'POST /.*git-upload-pack' "$trace" 2>/dev/null \
            || { ! grep -aiq 'location: .*git-cdn' "$trace" 2>/dev/null && ! grep -aiq 'redirecting to .*git-cdn' "$trace" 2>/dev/null; }; then
            GS_WARN=$((GS_WARN+1))
            echo "⚠️ github tree:0 lazy show trace 未满足 gitCdn 302+POST（可选检查 WARN）"
            tail -n 3 "$trace" 2>/dev/null | sed 's/^/    /'
            return 0
        fi
        GS_PASS=$((GS_PASS+1))
        echo "✓ github tree:0 clone → show HEAD:README.md 成功（$(wc -c < "$blob" | tr -d ' ')B；gitCdn 302→git-cdn，trace Location 命中且含 POST git-upload-pack；X-Fallback-Proxy 命中 ${n_fb} 次）"
        return 0
    fi
    if ! grep -aq 'POST /.*git-upload-pack' "$trace" 2>/dev/null || ! grep -aiq 'x-fallback-proxy: *1' "$trace" 2>/dev/null \
        || grep -aiq 'location: .*git-cdn' "$trace" 2>/dev/null; then
        GS_WARN=$((GS_WARN+1))
        echo "⚠️ github tree:0 lazy show trace 未满足 fallback+POST（可选检查 WARN）"
        tail -n 3 "$trace" 2>/dev/null | sed 's/^/    /'
        return 0
    fi
    GS_PASS=$((GS_PASS+1))
    echo "✓ github tree:0 clone → show HEAD:README.md 成功（$(wc -c < "$blob" | tr -d ' ')B；trace X-Fallback-Proxy 命中 ${n_fb} 次且含 POST git-upload-pack）"
    return 0
}

gs_check_authorization() {  # 按 github 模式：gitCdn 302 时测 gitcode/atomgit fallback+无效凭据；fallback 时保留 github.token 有效/无效对照（不输出 token）
    local mode url hdr body code fbh loc auth host repo path tok_out rc
    mode=$(gs_host_mode github)
    if [ "$mode" = "gitcdn302" ] || ! printf ' %s ' "$GS_HOSTS" | grep -q ' github '; then
        echo "--- C. Authorization/fallback 探测：github=gitCdn 302（跨域 302 丢失 Authorization，旧行为；跳过 github fallback 对照）；gitcode/atomgit 用无效凭据对照 fallback 头（匿名 200+fallback 已在 A 覆盖）---"
        for host in gitcode atomgit; do
            case " $GS_HOSTS " in *" $host "*) ;; *) continue ;; esac
            repo=$(gs_repo_for_host "$host") || continue
            url="${repo%/}/info/refs?service=git-upload-pack"
            hdr="$GS_DIR/auth-$host-invalid.hdr"; body="$GS_DIR/auth-$host-invalid.body"
            auth=$(gs_b64 "x-access-token:invalid-token-$(date +%s)-${RANDOM:-0}")
            code=$(gs_http "$GS_HTTP_TIMEOUT" 3 "$hdr" "$body" "$url" \
                -H 'Accept: application/x-git-upload-pack-advertisement' \
                -H "Authorization: Basic $auth")
            fbh=$(gs_hdr_fallback "$hdr"); loc=$(gs_hdr_location "$hdr")
            if gs_hdr_has_fallback "$hdr" && [ -z "$loc" ]; then
                case "$code" in
                    401)
                        GS_PASS=$((GS_PASS+1))
                        echo "✓ $host Authorization(invalid) GET=401 fb=$fbh location=无（无效凭据被上游拒绝，仍经 fallback）" ;;
                    502)
                        GS_PASS=$((GS_PASS+1))
                        echo "✓ $host Authorization(invalid) GET=502 fb=$fbh location=无（Authorization 已透传至 git-cdn-gitcode/上游；上游 401 响应同时带 Content-Length 与 Transfer-Encoding: chunked，nginx 判非法回 502；非 200 公开广告，证明 Authorization 未丢弃；已知 bug：https://github.com/opensourceways/git-cache-http-server/issues/83 ，修复后改严格 401）" ;;
                    200)
                        GS_FAIL=$((GS_FAIL+1))
                        echo "✗ $host Authorization(invalid) GET=200（公开仓广告；Authorization 被丢弃/未透传）fb=$fbh location=无" ;;
                    000|503|504)
                        GS_WARN=$((GS_WARN+1))
                        echo "⚠️ $host Authorization(invalid) GET=$code（fallback/cdn 上游不可达，WARN）fb=$fbh" ;;
                    *)
                        GS_FAIL=$((GS_FAIL+1))
                        echo "✗ $host Authorization(invalid) GET=$code 期望 401 或 502 + fallback 头 fb=$fbh location=${loc:-无}" ;;
                esac
            else
                GS_FAIL=$((GS_FAIL+1))
                echo "✗ $host Authorization(invalid) GET=$code 未满足 fallback 头+无 Location（fb=$fbh location=${loc:-无}）← gitcode/atomgit 必须走 fallback"
            fi
        done
        return 0
    fi
    url="${GS_GITHUB_REPO%/}/info/refs?service=git-upload-pack"
    hdr="$GS_DIR/auth-valid.hdr"; body="$GS_DIR/auth-valid.body"
    if [ -z "${TEST_GITHUB_TOKEN:-}" ]; then
        GS_WARN=$((GS_WARN+1))
        echo "⚠️ TEST_GITHUB_TOKEN 未注入（workflow 未传 github.token），跳过 Authorization 实测（WARN）"
        return 0
    fi
    echo "--- C. Authorization 透传：github.token 有效（200）/ 无效（401）对照；token 不输出 ---"
    auth=$(gs_b64 "x-access-token:${TEST_GITHUB_TOKEN}")
    code=$(gs_http "$GS_HTTP_TIMEOUT" 3 "$hdr" "$body" "$url" \
        -H 'Accept: application/x-git-upload-pack-advertisement' \
        -H "Authorization: Basic $auth")
    fbh=$(gs_hdr_fallback "$hdr"); loc=$(gs_hdr_location "$hdr")
    if [ "$code" = "200" ] && gs_hdr_has_fallback "$hdr" && [ -z "$loc" ] \
        && grep -aq '# service=git-upload-pack' "$body" 2>/dev/null; then
        GS_PASS=$((GS_PASS+1))
        echo "✓ github Authorization(valid, github.token) GET=200 fb=$fbh location=无（token 经 fallback→nginx→git-cdn 透传上游）"
    else
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ github Authorization(valid) GET=$code fb=$fbh location=${loc:-无}（期望 200 + X-Fallback-Proxy: 1 + 无 Location + git 广告）"
    fi
    hdr="$GS_DIR/auth-invalid.hdr"; body="$GS_DIR/auth-invalid.body"
    auth=$(gs_b64 "x-access-token:invalid-token-$(date +%s)-${RANDOM:-0}")
    code=$(gs_http "$GS_HTTP_TIMEOUT" 3 "$hdr" "$body" "$url" \
        -H 'Accept: application/x-git-upload-pack-advertisement' \
        -H "Authorization: Basic $auth")
    fbh=$(gs_hdr_fallback "$hdr"); loc=$(gs_hdr_location "$hdr")
    if [ "$code" = "401" ] && gs_hdr_has_fallback "$hdr" && [ -z "$loc" ]; then
        GS_PASS=$((GS_PASS+1))
        echo "✓ github Authorization(invalid) GET=401 fb=$fbh location=无（无效 token 被上游拒绝；若 Authorization 被丢弃，公开仓会回 200）"
    elif [ "$code" = "200" ]; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ github Authorization(invalid) GET=200（公开仓匿名可读 → Authorization 未透传到上游 / 被丢弃）"
    elif [ "$code" = "000" ] || [ "$code" = "502" ] || [ "$code" = "503" ] || [ "$code" = "504" ]; then
        GS_WARN=$((GS_WARN+1))
        echo "⚠️ github Authorization(invalid) GET=$code（fallback/cdn 上游不可达，WARN）fb=$fbh"
    else
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ github Authorization(invalid) GET=$code 期望=401 fb=$fbh location=${loc:-无}"
    fi
    case "$GS_GITHUB_REPO" in
        https://github.com/*) path="${GS_GITHUB_REPO#https://github.com/}" ;;
        *) echo "⚠️ GIT_SMART_GITHUB_REPO 不是 github.com，跳过 token URL 客户端检查"; GS_WARN=$((GS_WARN+1)); return 0 ;;
    esac
    tok_out="$GS_DIR/token-ls.out"
    rc=0
    git_to "$GS_LS_TIMEOUT" env GIT_TERMINAL_PROMPT=0 git ls-remote --heads \
        "https://x-access-token:${TEST_GITHUB_TOKEN}@github.com/${path}" \
        > "$tok_out" 2>/dev/null || rc=$?
    if [ "$rc" -eq 0 ] && grep -q 'refs/heads/' "$tok_out" 2>/dev/null; then
        GS_PASS=$((GS_PASS+1))
        echo "✓ github git ls-remote（x-access-token URL，github.token）rc=0（token 不落日志；Authorization 透传由上方 200/401 对照断言覆盖）"
    else
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ github git ls-remote（x-access-token URL，github.token）失败 rc=$rc（仅记录 rc，不输出 token/URL）"
    fi
    return 0
}

gs_check_no_fallback() {  # <name> <url> [curl args...]；返回 0=PASS 1=FAIL 2=WARN
    local name="$1" url="$2"
    shift 2
    local hdr="$GS_DIR/neg-$name.hdr" body="$GS_DIR/neg-$name.body"
    local code fbh loc cs
    code=$(gs_http "$GS_NEG_TIMEOUT" 2 "$hdr" "$body" "$url" "$@")
    fbh=$(gs_hdr_fallback "$hdr"); loc=$(gs_hdr_location "$hdr"); cs=$(gs_hdr_cache_status "$hdr")
    if gs_hdr_has_fallback "$hdr"; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $name HTTP=$code 出现 X-Fallback-Proxy: $fbh ← 不应走 fallback（push/LFS 必须直连 origin）url=$url"
        return 1
    fi
    case "$loc" in
        *git-cdn*|*git_cdn*|*svc.cluster.local*)
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ $name HTTP=$code Location=$loc ← 旧 gitCdn 302 仍在 / 被 302 到内部服务 url=$url"
            return 1 ;;
    esac
    case "$code" in
        2??|4??)
            GS_PASS=$((GS_PASS+1))
            echo "✓ $name HTTP=$code fb=无 location=${loc:-无} cache=${cs:-无}（直连 origin，未走 fallback）url=$url"
            return 0 ;;
        3??)
            GS_WARN=$((GS_WARN+1))
            echo "⚠️ $name HTTP=$code Location=${loc:-无}（非 git-cdn 3xx，记录现状 WARN）url=$url"
            return 2 ;;
        *)
            GS_WARN=$((GS_WARN+1))
            echo "⚠️ $name HTTP=$code（直连 origin 不可达/错误，WARN；无 fallback 头）fb=无 location=${loc:-无} url=$url"
            return 2 ;;
    esac
}

gs_check_nonfallback() {  # <name> <url> [curl args...]：非 fallback 源不回归（raw/archive 仍走 helper gh-proxy）
    local name="$1" url="$2"
    shift 2
    local hdr="$GS_DIR/nonfb-$name.hdr" body="$GS_DIR/nonfb-$name.body"
    local code fbh loc cs
    code=$(gs_http "$GS_HTTP_TIMEOUT" 2 "$hdr" "$body" "$url" "$@")
    fbh=$(gs_hdr_fallback "$hdr"); loc=$(gs_hdr_location "$hdr"); cs=$(gs_hdr_cache_status "$hdr")
    if gs_hdr_has_fallback "$hdr"; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $name HTTP=$code 出现 X-Fallback-Proxy: $fbh ← 非 fallback 源被误接入 sidecar url=$url"
        return 1
    fi
    case "$loc" in
        *git-cdn*|*git_cdn*|*svc.cluster.local*)
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ $name HTTP=$code Location=$loc ← 被 302 到内部服务 url=$url"
            return 1 ;;
    esac
    case "$code" in
        200|206)
            GS_PASS=$((GS_PASS+1))
            echo "✓ $name HTTP=$code fb=无 location=${loc:-无} cache=${cs:-无}（非 fallback 源行为未回归）url=$url"
            return 0 ;;
        *)
            GS_WARN=$((GS_WARN+1))
            echo "⚠️ $name HTTP=$code（可选回归检查，记录现状 WARN）fb=无 location=${loc:-无} url=$url"
            return 2 ;;
    esac
}

gs_check_release_direct() {  # <name> <url>：gitcode release 下载应直连 origin（不进 gitSmart fallback；允许 301/302/200/206；302 验 Location）
    local name="$1" url="$2"
    local hdr="$GS_DIR/release-$name.hdr" body="$GS_DIR/release-$name.body"
    local code fbh loc cs
    code=$(gs_http "$GS_HTTP_TIMEOUT" 2 "$hdr" "$body" "$url")
    fbh=$(gs_hdr_fallback "$hdr"); loc=$(gs_hdr_location "$hdr"); cs=$(gs_hdr_cache_status "$hdr")
    if gs_hdr_has_fallback "$hdr"; then
        GS_FAIL=$((GS_FAIL+1))
        echo "✗ $name HTTP=$code 出现 X-Fallback-Proxy: $fbh ← gitcode release 被误接入 fallback sidecar url=$url"
        return 1
    fi
    case "$loc" in
        *git-cdn*|*git_cdn*|*svc.cluster.local*)
            GS_FAIL=$((GS_FAIL+1))
            echo "✗ $name HTTP=$code Location=$loc ← gitcode release 被 302 到内部 git-cdn url=$url"
            return 1 ;;
    esac
    case "$code" in
        200|206)
            GS_PASS=$((GS_PASS+1))
            echo "✓ $name HTTP=$code fb=无 location=${loc:-无} cache=${cs:-无}（gitcode release 直连 origin，未走 fallback）url=$url"
            return 0 ;;
        301|302)
            case "$loc" in
                *file-cdn*|*file_cdn*)
                    GS_PASS=$((GS_PASS+1))
                    echo "✓ $name HTTP=$code fb=无 Location=$loc（file-cdn；gitcode release 直连 origin，未走 fallback）url=$url"
                    return 0 ;;
                "")
                    GS_WARN=$((GS_WARN+1))
                    echo "⚠️ $name HTTP=$code 但无 Location（直连 3xx 无跳转目标；证据留档）fb=无 url=$url"
                    return 2 ;;
                *)
                    GS_WARN=$((GS_WARN+1))
                    echo "⚠️ $name HTTP=$code Location=$loc（非 file-cdn 但未命中 git-cdn；记录现状 WARN）fb=无 url=$url"
                    return 2 ;;
            esac ;;
        *)
            GS_WARN=$((GS_WARN+1))
            echo "⚠️ $name HTTP=$code（直连 origin 不可达/5xx，WARN；无 fallback 头）fb=无 location=${loc:-无} url=$url"
            return 2 ;;
    esac
}

git-smart-paths() {
    GS_DIR="$RESULTS_DIR/git-smart"; mkdir -p "$GS_DIR"
    : > "$RESULTS_DIR/git-smart.log"
    GS_PASS=0; GS_FAIL=0; GS_WARN=0; GS_WARN_HOSTS=" "
    gs_policy_check || return $?
    gs_prepare_runner_gitconfig || return $?

    echo "--- A. 三 host upload-pack GET：gitcode/atomgit=fallback 200+X-Fallback-Proxy+无 Location；github=fallback 200 或 gitCdn 302→git-cdn（按策略探测）---"
    local host repo rc
    for host in $GS_HOSTS; do
        repo=$(gs_repo_for_host "$host") || { echo "✗ 未知 host $host"; GS_FAIL=$((GS_FAIL+1)); continue; }
        rc=0
        gs_check_upload_pack "$host" "$repo" || rc=$?
        [ "$rc" -eq 2 ] && GS_WARN_HOSTS="${GS_WARN_HOSTS}${host} "
    done

    echo "--- B. 真实 git 客户端经代理：ls-remote + 浅克隆 + partial clone lazy（github 允许 gitCdn 302 重定向；gitcode/atomgit 要求 fallback 头+POST；剥掉 insteadOf）---"
    for host in $GS_HOSTS; do
        case "$GS_WARN_HOSTS" in
            *" $host "*) echo "⚠️ $host 正向 GET 不可达（WARN），跳过该 host 的 git 客户端检查"; continue ;;
        esac
        repo=$(gs_repo_for_host "$host") || continue
        gs_check_git_client "$host" "$repo" || true
    done

    gs_check_tree_zero || true

    gs_check_authorization || true

    echo "RESULT: pass=$GS_PASS fail=$GS_FAIL warn=$GS_WARN (git smart paths)"
    if [ "$GS_FAIL" -eq 0 ]; then
        echo "✅ git smart fallback 正向路径验证通过（pass=$GS_PASS warn=$GS_WARN）"
        return 0
    fi
    echo "❌ git smart fallback 正向路径失败 $GS_FAIL 条"
    return 1
}

git-smart-bounds() {
    GS_DIR="$RESULTS_DIR/git-smart"; mkdir -p "$GS_DIR"
    : >> "$RESULTS_DIR/git-smart.log"
    GS_PASS=0; GS_FAIL=0; GS_WARN=0
    gs_policy_check || return $?

    echo "--- D. 负向：push（receive-pack）/ LFS 不得走 fallback、不得 302 到 git-cdn（直连异常记 WARN；github upload-pack 302 属合法 gitCdn 路径，不在本段）---"
    local host repo lfs_body
    lfs_body='{"operation":"download","transfers":["basic"],"objects":[{"oid":"0000000000000000000000000000000000000000","size":1}]}'
    for host in $GS_HOSTS; do
        repo=$(gs_repo_for_host "$host") || { echo "✗ 未知 host $host"; GS_FAIL=$((GS_FAIL+1)); continue; }
        gs_check_no_fallback "receive-pack-info-$host" "${repo%/}/info/refs?service=git-receive-pack" \
            -H 'Accept: application/x-git-receive-pack-advertisement' || true
        gs_check_no_fallback "receive-pack-post-$host" "${repo%/}/git-receive-pack" \
            -X POST -H 'Content-Type: application/x-git-receive-pack-request' --data-binary '' || true
        gs_check_no_fallback "lfs-batch-$host" "${repo%/}/info/lfs/objects/batch" \
            -X POST -H 'Accept: application/vnd.git-lfs+json' -H 'Content-Type: application/vnd.git-lfs+json' \
            --data "$lfs_body" || true
    done

    echo "--- E. 非 fallback 源不回归：raw / archive 仍走 helper gh-proxy；gitcode release 下载直连 origin，无 X-Fallback-Proxy ---"
    gs_check_nonfallback raw-readme "$GS_RAW_URL" -r 0-65535 || true
    gs_check_nonfallback github-archive "$GS_ARCHIVE_URL" -r 0-65535 || true
    gs_check_release_direct gitcode-release "$GS_RELEASE_URL" || true

    echo "RESULT: pass=$GS_PASS fail=$GS_FAIL warn=$GS_WARN (git smart bounds)"
    if [ "$GS_FAIL" -eq 0 ]; then
        echo "✅ git smart fallback 负向/边界验证通过（pass=$GS_PASS warn=$GS_WARN）"
        return 0
    fi
    echo "❌ git smart fallback 负向/边界失败 $GS_FAIL 条"
    return 1
}


# =============================================================================
# W9c：GitCode 带凭据写操作（push / LFS upload，直连 origin；真实 runner gitconfig）
#
# 背景：W9 的 git-smart-bounds 只验证 push/LFS「不匹配 fallback ACL、无 X-Fallback-Proxy」
# 的负向契约。本阶段用 repository secret CQ_GITCODE_TOKEN 真实执行 GitCode 写链路：
#   F. GitCode API v5 认证（token/bearer/query 三形态探测）→ GET /user 取 login；
#      POST /user/repos 建临时仓库（public、auto_init；slug=<login>/squid-gitsmart-write-<run>-<attempt>-<ts>）；
#   G. 真实 runner gitconfig（gs_prepare_runner_gitconfig 已运行时移除三 host → git-cdn insteadOf）
#      + 环境层临时配置（credential.helper/user/filter.lfs；token 仅经 env）探测 git 写权限；
#   H. git init/commit → 带凭据 push 临时分支（直连 gitcode.com；GIT_TRACE_CURL 脱敏 trace
#      断言无 X-Fallback-Proxy / 无 git-cdn Location / 命中 POST git-receive-pack）→ ls-remote/API 确认分支；
#   J/K. git-lfs（runner 有/临时 bootstrap）建 .gitattributes + 1KB 随机文件 → commit →
#      git push（指针）+ git lfs push → 干净 clone 回读 sha256 对比；curl 认证 LFS batch 直连
#      origin 且无 fallback 头；
#   L. atomgit.com 同仓（同平台）带凭据 receive-pack/ls-remote/push/LFS 探测（平台/token 限制记 WARN，
#      不影响 gitcode 判定）；
#   M. 远端临时分支 push --delete 并确认，最后清理临时仓库（trap 兜底，失败仅告警不掩盖主结果）。
#
# 安全：token 只在 env（GIT_SMART_GITCODE_TOKEN / 临时 GITCODE_TOKEN）与内存变量；不写日志、
# 不写 artifact、不放 URL；临时目录 mktemp + 700/600，trap 删除；trace 只留脱敏后的请求行/响应头
# （过滤 Authorization/token/password/cookie）。
# 前置：GIT_SMART_WRITE=1 且 secret 非空，且集群 gitSmart 生效；否则 SKIP（exit 2）。
# =============================================================================

gs_gc_field() {  # <key>：从 $GS_WRITE_WORK/gc.json 取字段（兼容 data/user/owner 包装）
    python3 - "$GS_WRITE_WORK/gc.json" "$1" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8", errors="ignore"))
except Exception:
    sys.exit(0)
key = sys.argv[2]
v = None
if isinstance(d, dict):
    v = d.get(key)
    if v is None:
        for wrap in ("data", "user", "owner"):
            x = d.get(wrap)
            if isinstance(x, dict) and x.get(key) is not None:
                v = x[key]
                break
print("" if v is None else v)
PY
}

gs_gc_call() {  # <method> <path> [json]：响应写 $GS_WRITE_WORK/gc.json，stdout 仅 HTTP 码（不输出 URL/token）
    local m="$1" p="$2" body="${3:-}"
    local url="$GS_GC_API$p" auth=()
    local out="$GS_WRITE_WORK/gc.json" err="$GS_WRITE_WORK/gc.err"
    case "${GS_GC_MODE:-}" in
        token)  auth=(-H "Authorization: token $GS_GC_TOKEN") ;;
        private-token) auth=(-H "PRIVATE-TOKEN: $GS_GC_TOKEN") ;;
        bearer) auth=(-H "Authorization: Bearer $GS_GC_TOKEN") ;;
        query)  case "$url" in *\?*) url="$url&access_token=$GS_GC_TOKEN" ;; *) url="$url?access_token=$GS_GC_TOKEN" ;; esac ;;
        private-query) case "$url" in *\?*) url="$url&private_token=$GS_GC_TOKEN" ;; *) url="$url?private_token=$GS_GC_TOKEN" ;; esac ;;
    esac
    if [ -n "$body" ]; then
        curl -sS --max-time 60 -X "$m" "${auth[@]}" -H 'Content-Type: application/json' -d "$body" \
            -o "$out" -w '%{http_code}' "$url" 2>"$err"
    else
        curl -sS --max-time 60 -X "$m" "${auth[@]}" -o "$out" -w '%{http_code}' "$url" 2>"$err"
    fi
}

gs_gc_errmsg() {  # 从当前 gc.json 取 error_message/message（脱敏 token；用于诊断 401/403）
    python3 - "$GS_WRITE_WORK/gc.json" "${GITCODE_TOKEN:-}" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8", errors="ignore"))
except Exception:
    sys.exit(0)
if not isinstance(d, dict):
    sys.exit(0)
msg = d.get("error_message") or d.get("message") or ""
tok = sys.argv[2] if len(sys.argv) > 2 else ""
if tok and tok in str(msg):
    msg = str(msg).replace(tok, "<redacted>")
print(str(msg)[:200])
PY
}

gs_write_cleanup() {
    [ "${GS_WRITE_CLEANED:-0}" = "1" ] && return 0
    GS_WRITE_CLEANED=1
    if [ -n "${GS_WRITE_WORK:-}" ] && [ -d "${GS_WRITE_WORK:-}" ]; then
        if [ -n "${GS_WRITE_SLUG:-}" ] && [ -n "${GS_WRITE_HELPER:-}" ] && [ -f "${GS_WRITE_HELPER:-}" ]; then
            if [ "${GS_WRITE_PUSHED:-0}" = "1" ] && [ "${GS_WRITE_BRANCH_DELETED:-0}" != "1" ] && [ -n "${GS_WRITE_BRANCH:-}" ]; then
                git_to 60 env "${GS_GIT_ENV[@]}" git push -q "${GS_GC_BASE:-https://gitcode.com}/${GS_WRITE_SLUG}.git" --delete "$GS_WRITE_BRANCH" >>"$GS_WRITE_WORK/cleanup.log" 2>&1 || true
            fi
            if [ "${GS_LFS_PUSHED:-0}" = "1" ] && [ "${GS_LFS_BRANCH_DELETED:-0}" != "1" ] && [ -n "${GS_LFS_BRANCH:-}" ]; then
                git_to 60 env "${GS_GIT_ENV[@]}" git push -q "${GS_GC_BASE:-https://gitcode.com}/${GS_WRITE_SLUG}.git" --delete "$GS_LFS_BRANCH" >>"$GS_WRITE_WORK/cleanup.log" 2>&1 || true
            fi
            if [ "${GS_ATOMGIT_PUSHED:-0}" = "1" ] && [ "${GS_ATOMGIT_BRANCH_DELETED:-0}" != "1" ] && [ -n "${GS_ATOMGIT_BRANCH:-}" ]; then
                git_to 60 env "${GS_GIT_ENV[@]}" git push -q "${GS_ATOMGIT_BASE:-https://atomgit.com}/${GS_WRITE_SLUG}.git" --delete "$GS_ATOMGIT_BRANCH" >>"$GS_WRITE_WORK/cleanup.log" 2>&1 || true
            fi
        fi
        if [ "${GS_WRITE_CREATED:-0}" = "1" ] && [ -n "${GS_WRITE_SLUG:-}" ] && [ -n "${GS_GC_MODE:-}" ]; then
            local code
            code=$(gs_gc_call DELETE "/repos/$GS_WRITE_SLUG" 2>/dev/null || true)
            [ -n "$code" ] || code=000
            if [ "$code" = "200" ] || [ "$code" = "204" ] || [ "$code" = "404" ]; then
                echo "清理：删除临时仓库 $GS_WRITE_SLUG HTTP $code"
            else
                local emsg
                emsg=$(gs_gc_errmsg 2>/dev/null || true)
                echo "⚠️ 清理：删除临时仓库 $GS_WRITE_SLUG 失败 HTTP $code${emsg:+（$emsg）}（未掩盖主结果，请手工核对；需 delete_projects scope）"
            fi
        fi
        rm -rf "$GS_WRITE_WORK"
    fi
    unset GITCODE_TOKEN GS_CRED_USER GS_CRED_USER_ATOMGIT 2>/dev/null || true
    GS_WRITE_WORK=""
    return 0
}

gs_write_make_helper() {  # <helper_path>：仅创建 helper 脚本（token 不在文件内；从 env 读 GS_CRED_USER / GITCODE_TOKEN）
    local helper="$1"
    cat > "$helper" <<'EOF'
#!/bin/sh
cmd="$1"
host=""
while IFS= read -r line; do
    case "$line" in host=*) host="${line#host=}" ;; esac
done
[ "$cmd" = "get" ] || exit 0
user="${GS_CRED_USER:-oauth2}"
case "$host" in
    atomgit.com) user="${GS_CRED_USER_ATOMGIT:-$user}" ;;
esac
printf 'username=%s\n' "$user"
printf 'password=%s\n' "${GITCODE_TOKEN:-}"
EOF
    chmod 700 "$helper"
}

gs_probe_git_receive_auth() {  # <base> <slug>：探测 Basic 用户名形态（oauth2/login/x-access-token/token）；结果写 GS_PROBE_USER
    local base="$1" slug="$2" url user code auth
    url="${base%/}/${slug}.git/info/refs?service=git-receive-pack"
    GS_PROBE_USER=""
    for user in oauth2 "${GS_GC_LOGIN:-}" x-access-token token; do
        [ -n "$user" ] || continue
        auth=$(gs_b64 "$user:${GS_GC_TOKEN}")
        code=$(curl -sS --max-time 45 -A 'git/2.43.0' -H 'Cache-Control: no-cache' \
            -H "Authorization: Basic $auth" -o "$GS_WRITE_WORK/auth-probe.body" \
            -D "$GS_WRITE_WORK/auth-probe.hdr" -w '%{http_code}' "$url" \
            2>"$GS_WRITE_WORK/auth-probe.err")
        [ -n "$code" ] || code=000
        echo "    - ${base} info/refs?service=git-receive-pack 认证探测 user=$user → HTTP $code"
        if [ "$code" = "200" ]; then
            GS_PROBE_USER="$user"
            return 0
        fi
    done
    return 1
}

gs_write_ensure_gitlfs() {  # runner 有 git-lfs 直接用；否则经代理下载官方 release 到临时目录并加 PATH
    if command -v git-lfs >/dev/null 2>&1; then
        echo "ℹ️ git-lfs 现成可用：$(git lfs version 2>&1 | head -1)"
        return 0
    fi
    local ver="v3.7.0" vernum="3.7.0" arch="${PKG_ARCH:-amd64}" d="$GS_WRITE_WORK/bin"
    echo "ℹ️ runner 无 git-lfs，经代理 bootstrap 官方 release ${ver}（临时目录，不落 artifact）"
    mkdir -p "$d"
    if ! curl -sSL --max-time 300 -o "$GS_WRITE_WORK/lfs.tar.gz" \
        "https://github.com/git-lfs/git-lfs/releases/download/${ver}/git-lfs-linux-${arch}-${ver}.tar.gz" \
        2>"$GS_WRITE_WORK/lfs-dl.err"; then
        echo "⚠️ git-lfs 下载失败：$(tail -n 2 "$GS_WRITE_WORK/lfs-dl.err" 2>/dev/null | tr '\n' ' ')"
        return 1
    fi
    if ! tar -C "$GS_WRITE_WORK" -xzf "$GS_WRITE_WORK/lfs.tar.gz" 2>>"$GS_WRITE_WORK/lfs-dl.err"; then
        echo "⚠️ git-lfs 解包失败：$(tail -n 2 "$GS_WRITE_WORK/lfs-dl.err" 2>/dev/null | tr '\n' ' ')"
        return 1
    fi
    local bin="$GS_WRITE_WORK/git-lfs-${vernum}/git-lfs"
    if [ ! -x "$bin" ]; then
        echo "⚠️ git-lfs 二进制未找到（$bin）"
        return 1
    fi
    cp "$bin" "$d/git-lfs" && chmod 755 "$d/git-lfs"
    export PATH="$d:$PATH"
    if command -v git-lfs >/dev/null 2>&1 && git lfs version >/dev/null 2>&1; then
        echo "✅ git-lfs bootstrap 成功：$(git lfs version 2>&1 | head -1)"
        return 0
    fi
    echo "⚠️ git-lfs bootstrap 后仍不可用"
    return 1
}

gs_sanitize_git_trace() {  # <raw> <out>：只保留脱敏后的请求行/响应头（过滤 authorization/token/password/cookie）
    local raw="$1" out="$2"
    if [ -f "$raw" ]; then
        grep -aiE 'Send header: (GET|POST|Host)|Recv header: (HTTP|X-Fallback-Proxy|Location|Server|Cache-Status|Content-Type|WWW-Authenticate)' "$raw" 2>/dev/null \
            | grep -aviE 'authorization|password|token|cookie|proxy-authorization' > "$out" || true
    fi
    [ -f "$out" ] || : > "$out"
}

gs_save_hdr_sanitized() {  # <src hdr> <dst>：只保留状态行/关键响应头（不含凭据）
    local src="$1" dst="$2"
    { grep -aiE '^HTTP/|^x-fallback-proxy:|^location:|^cache-status:|^content-type:|^server:' "$src" 2>/dev/null || true; } | tr -d '\r' > "$dst" || true
}

gs_write_build_env() {  # 在真实 runner gitconfig 之上叠加临时配置（GIT_CONFIG_COUNT 环境层，不替换 global/system）
    local n=7
    GS_GIT_ENV=(GIT_TERMINAL_PROMPT=0)
    if [ -n "${GIT_SSL_CAINFO:-}" ] && [ -f "${GIT_SSL_CAINFO:-}" ]; then n=8; fi
    GS_GIT_ENV+=(
        "GIT_CONFIG_COUNT=$n"
        "GIT_CONFIG_KEY_0=credential.helper" "GIT_CONFIG_VALUE_0=$GS_WRITE_HELPER"
        "GIT_CONFIG_KEY_1=user.name" "GIT_CONFIG_VALUE_1=squid-it"
        "GIT_CONFIG_KEY_2=user.email" "GIT_CONFIG_VALUE_2=squid-it@example.com"
        "GIT_CONFIG_KEY_3=filter.lfs.clean" "GIT_CONFIG_VALUE_3=git-lfs clean -- %f"
        "GIT_CONFIG_KEY_4=filter.lfs.smudge" "GIT_CONFIG_VALUE_4=git-lfs smudge -- %f"
        "GIT_CONFIG_KEY_5=filter.lfs.process" "GIT_CONFIG_VALUE_5=git-lfs filter-process"
        "GIT_CONFIG_KEY_6=filter.lfs.required" "GIT_CONFIG_VALUE_6=true"
    )
    if [ "$n" = "8" ]; then
        GS_GIT_ENV+=("GIT_CONFIG_KEY_7=http.sslCAInfo" "GIT_CONFIG_VALUE_7=$GIT_SSL_CAINFO")
    fi
}

gs_write_fail() {
    GS_FAIL=$((GS_FAIL+1))
    echo "✗ $*"
}

gs_write_finish() {  # <want_rc>
    local want="$1"
    gs_write_cleanup
    echo "RESULT: pass=$GS_PASS fail=$GS_FAIL warn=$GS_WARN (git smart write)"
    if [ "$want" = "0" ] && [ "$GS_FAIL" -eq 0 ]; then
        echo "✅ git smart fallback 写操作验证通过（pass=$GS_PASS warn=$GS_WARN）"
        return 0
    fi
    echo "❌ git smart fallback 写操作失败或未完成（fail=$GS_FAIL）"
    return 1
}

git-smart-write() {
    GS_DIR="$RESULTS_DIR/git-smart"; mkdir -p "$GS_DIR"
    : >> "$RESULTS_DIR/git-smart.log"
    GS_PASS=0; GS_FAIL=0; GS_WARN=0
    gs_policy_check || return $?

    if [ "${GS_WRITE:-0}" != "1" ]; then
        echo "⏭️ GIT_SMART_WRITE!=1（PR 事件/未开启写操作实测）：跳过 git-smart-write（SKIP）"
        return 2
    fi
    if [ -z "${GS_GC_TOKEN:-}" ]; then
        echo "⏭️ 未注入 GIT_SMART_GITCODE_TOKEN（repository secret CQ_GITCODE_TOKEN）：跳过 git-smart-write（SKIP）"
        return 2
    fi
    GS_GC_TOKEN=$(printf '%s' "$GS_GC_TOKEN" | tr -d ' \t\r\n')
    if [ -z "$GS_GC_TOKEN" ]; then
        echo "⏭️ GIT_SMART_GITCODE_TOKEN 为空：跳过 git-smart-write（SKIP）"
        return 2
    fi
    gs_prepare_runner_gitconfig || { echo "❌ runner gitconfig 准备失败；跳过 git-smart-write"; return 1; }

    local mode code login base slug url repo rc lsrc lsout raw plog san lfs_sha lfs_size lfs_ready vdir vrc got_sha got_size bhdr bbody bcode auth user batch_body atom_url atom_auth alrc als avdir avrc
    local auth_ok=0 i lfs_seen=0 arcd=0
    GS_WRITE_CLEANED=0; GS_WRITE_CREATED=0; GS_WRITE_SLUG=""; GS_WRITE_HELPER=""; GS_CRED_USER=""; GS_CRED_USER_ATOMGIT=""; GS_GC_MODE=""; GS_GC_LOGIN=""; GS_PROBE_USER=""
    GS_WRITE_PUSHED=0; GS_LFS_PUSHED=0; GS_ATOMGIT_PUSHED=0; GS_WRITE_BRANCH_DELETED=0; GS_LFS_BRANCH_DELETED=0; GS_ATOMGIT_BRANCH_DELETED=0
    GS_GIT_ENV=(); GS_WRITE_WORK=""
    GS_WRITE_WORK=$(mktemp -d "${TMPDIR:-/tmp}/gs-write.XXXXXX") || { echo "✗ mktemp 失败"; GS_FAIL=$((GS_FAIL+1)); return 1; }
    chmod 700 "$GS_WRITE_WORK"
    GS_WRITE_REPO="squid-gitsmart-write-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-0}-$(date +%s)"
    GS_WRITE_BRANCH="w9-write-${GITHUB_RUN_ID:-local}"
    GS_LFS_BRANCH="w9-lfs-${GITHUB_RUN_ID:-local}"
    GS_ATOMGIT_BRANCH="w9-atomgit-${GITHUB_RUN_ID:-local}"
    export GITCODE_TOKEN="$GS_GC_TOKEN"
    trap gs_write_cleanup EXIT
    trap 'gs_write_cleanup; exit 130' INT TERM

    echo "--- F. GitCode API 认证与临时仓库准备 ---"
    for mode in private-token bearer query private-query token; do
        GS_GC_MODE="$mode"
        code=$(gs_gc_call GET /user); [ -n "$code" ] || code=000
        login=$(gs_gc_field login)
        if [ "$code" = "200" ] && [ -n "$login" ]; then
            GS_GC_LOGIN="$login"
            echo "ℹ️ GitCode API 凭据可用：mode=$mode user=$login"
            break
        fi
        emsg=$(gs_gc_errmsg)
        echo "  - API 凭据探测 mode=$mode → HTTP $code${emsg:+（$emsg）}"
        login=""
    done
    if [ -z "${GS_GC_LOGIN:-}" ]; then
        echo "⚠️ CQ_GITCODE_TOKEN 不被 GitCode API 接受（token/PRIVATE-TOKEN/bearer/query/private_token 均失败）——SKIP（未执行写操作）"
        GS_WARN=$((GS_WARN+1)); gs_write_cleanup; return 2
    fi

    GS_WRITE_SLUG="${GS_GC_LOGIN}/${GS_WRITE_REPO}"
    code=$(gs_gc_call GET "/repos/$GS_WRITE_SLUG"); [ -n "$code" ] || code=000
    echo "仓库 $GS_WRITE_SLUG 预检查 HTTP $code"
    if [ "$code" = "404" ]; then
        code=$(gs_gc_call POST /user/repos "{\"name\":\"$GS_WRITE_REPO\",\"private\":false,\"auto_init\":true,\"description\":\"W9 gitSmart write probe (auto-created by squid-gha test, deleted at end)\"}")
        [ -n "$code" ] || code=000
        echo "创建临时仓库 HTTP $code（private=false auto_init=true）"
        if [ "$code" = "200" ] || [ "$code" = "201" ]; then GS_WRITE_CREATED=1; fi
    elif [ "$code" = "200" ]; then
        echo "ℹ️ 仓库已存在（同名残留/重试）：复用并将在结束时删除"
        GS_WRITE_CREATED=1
    fi
    if [ "${GS_WRITE_CREATED:-0}" != "1" ]; then
        echo "⚠️ 无法访问/创建临时仓库（HTTP $code）——SKIP（token 需 /user/repos 写权限）"
        GS_WARN=$((GS_WARN+1)); gs_write_cleanup; return 2
    fi

    base="$GS_GC_BASE"; slug="$GS_WRITE_SLUG"; url="${base%/}/${slug}.git"
    echo "--- G. GitCode git 写权限认证探测（直接 origin receive-pack，不经 fallback）---"
    for i in 1 2 3; do
        if gs_probe_git_receive_auth "$base" "$slug"; then auth_ok=1; break; fi
        [ "$i" -lt 3 ] && sleep 3
    done
    if [ "$auth_ok" != "1" ]; then
        echo "⚠️ GitCode git 写权限认证探测失败（oauth2/login/x-access-token/token 对 receive-pack 均非 200）——SKIP（token 无 git 写权限或平台差异）"
        GS_WARN=$((GS_WARN+1)); gs_write_cleanup; return 2
    fi
    GS_CRED_USER="$GS_PROBE_USER"
    GS_PASS=$((GS_PASS+1))
    echo "✓ git 写权限认证可用：user=$GS_CRED_USER（GitCode API login=$GS_GC_LOGIN）"
    gs_save_hdr_sanitized "$GS_WRITE_WORK/auth-probe.hdr" "$GS_DIR/write-auth-probe.hdr"
    if gs_hdr_has_fallback "$GS_WRITE_WORK/auth-probe.hdr"; then
        gs_write_fail "receive-pack 认证探测响应出现 X-Fallback-Proxy（push 端点误入 sidecar，应直连 origin）"
    else
        GS_PASS=$((GS_PASS+1)); echo "✓ receive-pack 认证探测响应无 X-Fallback-Proxy（直连 origin）"
    fi

    GS_WRITE_HELPER="$GS_WRITE_WORK/cred-helper.sh"
    gs_write_make_helper "$GS_WRITE_HELPER"
    export GS_CRED_USER
    gs_write_build_env
    echo "ℹ️ 使用真实 runner gitconfig + 环境层临时配置（credential.helper/user/filter.lfs；token 仅经 env 传给 helper）"

    repo="$GS_WRITE_WORK/repo"
    echo "--- H. GitCode 带凭据 push 实测（临时仓 $slug，分支 $GS_WRITE_BRANCH）---"
    local clone_ok=0 crc=0
    for i in 1 2 3; do
        rm -rf "$repo"
        crc=0; git_to 180 env "${GS_GIT_ENV[@]}" git clone -q "$url" "$repo" >"$GS_WRITE_WORK/clone.log" 2>&1 || crc=$?
        [ "$crc" -eq 0 ] && { clone_ok=1; break; }
        sleep 2
    done
    if [ "$clone_ok" = "1" ]; then
        GS_PASS=$((GS_PASS+1))
        echo "✓ 经代理 clone 临时仓库成功（fallback→git-cdn；HEAD=$(git -C "$repo" rev-parse --short HEAD 2>/dev/null || echo empty)）"
        rc=0; git_to 60 env "${GS_GIT_ENV[@]}" git -C "$repo" checkout -q -b "$GS_WRITE_BRANCH" >"$GS_WRITE_WORK/checkout.log" 2>&1 || rc=$?
        [ "$rc" -eq 0 ] || { gs_write_fail "git checkout -b 失败 rc=$rc"; gs_write_finish 1; return 1; }
    else
        echo "⚠️ 临时仓 clone 失败 rc=$crc（git-cdn 新仓可见性/时序）；降级为 git init 继续 push 实测（记 WARN）"
        grep -aviE 'authorization|token|password|cookie' "$GS_WRITE_WORK/clone.log" 2>/dev/null | tail -n 3 | sed 's/^/    /'
        GS_WARN=$((GS_WARN+1))
        rc=0; git_to 60 env "${GS_GIT_ENV[@]}" git init -q "$repo" >"$GS_WRITE_WORK/init.log" 2>&1 || rc=$?
        [ "$rc" -eq 0 ] || { gs_write_fail "git init 失败 rc=$rc"; gs_write_finish 1; return 1; }
        rc=0; git_to 60 env "${GS_GIT_ENV[@]}" git -C "$repo" checkout -q -b "$GS_WRITE_BRANCH" >"$GS_WRITE_WORK/checkout.log" 2>&1 || rc=$?
        [ "$rc" -eq 0 ] || { gs_write_fail "git checkout -b 失败 rc=$rc"; gs_write_finish 1; return 1; }
        rc=0; git_to 60 env "${GS_GIT_ENV[@]}" git -C "$repo" remote add origin "$url" >"$GS_WRITE_WORK/remote.log" 2>&1 || rc=$?
        [ "$rc" -eq 0 ] || { gs_write_fail "git remote add origin 失败 rc=$rc"; gs_write_finish 1; return 1; }
    fi
    printf 'W9 gitSmart write probe\nrun=%s\nbranch=%s\n' "${GITHUB_RUN_ID:-local}" "$GS_WRITE_BRANCH" > "$repo/w9-probe.txt"
    rc=0; git_to 60 env "${GS_GIT_ENV[@]}" git -C "$repo" add w9-probe.txt >"$GS_WRITE_WORK/add.log" 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || { gs_write_fail "git add 失败 rc=$rc"; gs_write_finish 1; return 1; }
    rc=0; git_to 60 env "${GS_GIT_ENV[@]}" git -C "$repo" commit -q -m "W9 gitSmart write probe ${GITHUB_RUN_ID:-local}" >"$GS_WRITE_WORK/commit.log" 2>&1 || rc=$?
    [ "$rc" -eq 0 ] || { gs_write_fail "git commit 失败 rc=$rc（真实 runner gitconfig + 环境层 user.*）"; gs_write_finish 1; return 1; }
    raw="$GS_WRITE_WORK/push.trace"; plog="$GS_WRITE_WORK/push.log"; san="$GS_DIR/push-gitcode.trace"
    rc=0; git_to 180 env "${GS_GIT_ENV[@]}" GIT_TRACE_CURL=1 GIT_TRACE_CURL_NO_DATA=1 GIT_TRACE_REDACT=1 \
        git -C "$repo" push -q origin "HEAD:refs/heads/$GS_WRITE_BRANCH" > "$plog" 2> "$raw" || rc=$?
    gs_sanitize_git_trace "$raw" "$san"
    if [ "$rc" -ne 0 ]; then
        gs_write_fail "git push 失败 rc=$rc（带凭据直连 ${base} origin）"
        tail -n 10 "$san" 2>/dev/null | sed 's/^/    /'
        gs_write_finish 1; return 1
    fi
    GS_WRITE_PUSHED=1
    GS_PASS=$((GS_PASS+1)); echo "✓ git push 成功 rc=0（branch=$GS_WRITE_BRANCH，origin=${base}）"
    if grep -aiq 'x-fallback-proxy' "$raw" 2>/dev/null; then
        gs_write_fail "push trace 出现 X-Fallback-Proxy（push 误走 fallback）"
    else
        GS_PASS=$((GS_PASS+1)); echo "✓ push trace 无 X-Fallback-Proxy（push 直连 origin，不经 fallback）"
    fi
    if grep -aiq 'location: .*git-cdn' "$raw" 2>/dev/null; then
        gs_write_fail "push trace 出现 git-cdn Location（旧 302/重定向）"
    else
        GS_PASS=$((GS_PASS+1)); echo "✓ push trace 无 git-cdn Location"
    fi
    if grep -aEq "POST /${slug}([.]git)?/git-receive-pack" "$raw" 2>/dev/null; then
        GS_PASS=$((GS_PASS+1)); echo "✓ push trace 命中 POST /${slug}.git/git-receive-pack"
    else
        gs_write_fail "push trace 未见 POST /${slug}.git/git-receive-pack"
    fi
    lsrc=0; lsout="$GS_WRITE_WORK/ls-remote-write.out"
    git_to 90 env "${GS_GIT_ENV[@]}" git ls-remote --heads origin "refs/heads/$GS_WRITE_BRANCH" > "$lsout" 2>"$GS_WRITE_WORK/ls-remote-write.err" || lsrc=$?
    if [ "$lsrc" -eq 0 ] && grep -q "refs/heads/$GS_WRITE_BRANCH" "$lsout" 2>/dev/null; then
        GS_PASS=$((GS_PASS+1)); echo "✓ git ls-remote 确认远端分支 $GS_WRITE_BRANCH 存在（带凭据，经 fallback 读取）"
    else
        code=$(gs_gc_call GET "/repos/$slug/branches/$GS_WRITE_BRANCH"); [ -n "$code" ] || code=000
        if [ "$code" = "200" ]; then
            GS_PASS=$((GS_PASS+1)); GS_WARN=$((GS_WARN+1))
            echo "✓ GitCode API 确认远端分支存在 HTTP=200；⚠️ git ls-remote 未确认（rc=$lsrc，记 WARN）"
        else
            gs_write_fail "远端分支 $GS_WRITE_BRANCH 未确认存在（git ls-remote rc=$lsrc，API HTTP $code）"
        fi
    fi

    echo "--- J. GitCode LFS 上传/回读实测 ---"
    lfs_sha=""; lfs_size=""; lfs_ready=0
    if gs_write_ensure_gitlfs; then
        lfs_ready=1
        rc=0; git_to 60 env "${GS_GIT_ENV[@]}" git -C "$repo" checkout -q -b "$GS_LFS_BRANCH" >"$GS_WRITE_WORK/lfs-checkout.log" 2>&1 || rc=$?
        if [ "$rc" -ne 0 ]; then gs_write_fail "LFS 分支 checkout 失败 rc=$rc"; lfs_ready=0; fi
        if [ "$lfs_ready" = "1" ]; then
            printf '*.bin filter=lfs diff=lfs merge=lfs -text\n' > "$repo/.gitattributes"
            head -c 1024 /dev/urandom > "$repo/lfs-probe.bin"
            lfs_sha=$(sha256sum "$repo/lfs-probe.bin" | awk '{print $1}')
            lfs_size=$(wc -c < "$repo/lfs-probe.bin" | tr -d ' ')
            echo "ℹ️ LFS 对象 lfs-probe.bin size=${lfs_size}B sha256=${lfs_sha:0:16}…"
            rc=0; git_to 60 env "${GS_GIT_ENV[@]}" git -C "$repo" add .gitattributes lfs-probe.bin >"$GS_WRITE_WORK/lfs-add.log" 2>&1 || rc=$?
            if [ "$rc" -ne 0 ]; then gs_write_fail "LFS git add 失败 rc=$rc（filter.lfs 未生效？）"; lfs_ready=0; fi
        fi
        if [ "$lfs_ready" = "1" ]; then
            rc=0; git_to 60 env "${GS_GIT_ENV[@]}" git -C "$repo" commit -q -m "W9 LFS write probe $lfs_sha" >"$GS_WRITE_WORK/lfs-commit.log" 2>&1 || rc=$?
            if [ "$rc" -ne 0 ]; then gs_write_fail "LFS git commit 失败 rc=$rc"; lfs_ready=0; fi
        fi
        if [ "$lfs_ready" = "1" ]; then
            rc=0; git_to 180 env "${GS_GIT_ENV[@]}" git -C "$repo" push -q origin "$GS_LFS_BRANCH" >"$GS_WRITE_WORK/lfs-git-push.log" 2>&1 || rc=$?
            if [ "$rc" -ne 0 ]; then
                gs_write_fail "LFS 分支指针 push 失败 rc=$rc"
                grep -aviE 'authorization|token|password|cookie|basic' "$GS_WRITE_WORK/lfs-git-push.log" 2>/dev/null | tail -n 6 | sed 's/^/    /'
                lfs_ready=0
            else
                GS_LFS_PUSHED=1; GS_PASS=$((GS_PASS+1)); echo "✓ LFS 分支指针 push 成功（branch=$GS_LFS_BRANCH）"
            fi
        fi
        if [ "$lfs_ready" = "1" ]; then
            rc=0; git_to 180 env "${GS_GIT_ENV[@]}" git -C "$repo" lfs push origin "$GS_LFS_BRANCH" >"$GS_WRITE_WORK/lfs-push.log" 2>&1 || rc=$?
            if [ "$rc" -ne 0 ]; then
                gs_write_fail "git lfs push origin $GS_LFS_BRANCH 失败 rc=$rc"
                grep -aviE 'authorization|token|password|cookie|basic' "$GS_WRITE_WORK/lfs-push.log" 2>/dev/null | tail -n 8 | sed 's/^/    /'
                lfs_ready=0
            else
                GS_PASS=$((GS_PASS+1)); echo "✓ git lfs push 成功 rc=0（对象已上传，sha256=${lfs_sha:0:16}…）"
            fi
        fi
        if [ "$lfs_ready" = "1" ]; then
            vdir="$GS_WRITE_WORK/verify-lfs"; vrc=0
            git_to 240 env "${GS_GIT_ENV[@]}" git clone -q --branch "$GS_LFS_BRANCH" --depth 1 "$url" "$vdir" >"$GS_WRITE_WORK/lfs-clone.log" 2>&1 || vrc=$?
            if [ "$vrc" -ne 0 ]; then
                gs_write_fail "LFS 分支干净克隆失败 rc=$vrc"
                grep -aviE 'authorization|token|password|cookie|basic' "$GS_WRITE_WORK/lfs-clone.log" 2>/dev/null | tail -n 5 | sed 's/^/    /'
            else
                got_sha=$(sha256sum "$vdir/lfs-probe.bin" 2>/dev/null | awk '{print $1}')
                got_size=$(wc -c < "$vdir/lfs-probe.bin" 2>/dev/null | tr -d ' ')
                if [ "$got_sha" = "$lfs_sha" ] && [ "$got_size" = "$lfs_size" ]; then
                    GS_PASS=$((GS_PASS+1)); echo "✓ 干净克隆回读 LFS 对象成功（size=${got_size}B sha256=${got_sha:0:16}…，与上传源一致）"
                else
                    gs_write_fail "LFS 回读对象不一致（got size=${got_size:-?} sha=${got_sha:-?}；期望 size=$lfs_size sha=$lfs_sha）"
                fi
            fi
            echo "--- K. LFS batch 直连 origin（带凭据 curl；无 fallback 头）---"
            batch_body="{\"operation\":\"download\",\"transfers\":[\"basic\"],\"objects\":[{\"oid\":\"$lfs_sha\",\"size\":$lfs_size}]}"
            bhdr="$GS_WRITE_WORK/lfs-batch.hdr"; bbody="$GS_WRITE_WORK/lfs-batch.body"; bcode=""
            for user in "$GS_CRED_USER" oauth2 "${GS_GC_LOGIN:-}"; do
                [ -n "$user" ] || continue
                auth=$(gs_b64 "$user:$GS_GC_TOKEN")
                bcode=$(curl -sS --max-time 60 -A 'git-lfs/3.7.0' -H 'Cache-Control: no-cache' \
                    -H "Authorization: Basic $auth" -H 'Accept: application/vnd.git-lfs+json' \
                    -H 'Content-Type: application/vnd.git-lfs+json' --data "$batch_body" \
                    -D "$bhdr" -o "$bbody" -w '%{http_code}' \
                    "$url/info/lfs/objects/batch" 2>"$GS_WRITE_WORK/lfs-batch.err")
                [ -n "$bcode" ] || bcode=000
                [ "$bcode" = "200" ] && break
            done
            gs_save_hdr_sanitized "$bhdr" "$GS_DIR/lfs-batch-gitcode.hdr"
            if gs_hdr_has_fallback "$bhdr"; then
                gs_write_fail "LFS batch 响应出现 X-Fallback-Proxy（LFS 误走 fallback；应直连 origin）"
            elif gs_hdr_location "$bhdr" | grep -qiE 'git-cdn|git_cdn|svc\.cluster\.local'; then
                gs_write_fail "LFS batch 被重定向到内部服务（Location=$(gs_hdr_location "$bhdr")）"
            else
                case "$bcode" in
                    200)
                        if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); o=d.get("objects") or []; sys.exit(0 if o and o[0].get("actions") else 1)' "$bbody" 2>/dev/null; then
                            GS_PASS=$((GS_PASS+1)); echo "✓ LFS batch HTTP=200 fb=无（直连 origin；响应 objects[0].actions 存在）"
                        else
                            GS_WARN=$((GS_WARN+1)); echo "⚠️ LFS batch HTTP=200 但响应未见 objects[0].actions（结构差异，记录 WARN）"
                        fi ;;
                    000|502|503|504) GS_WARN=$((GS_WARN+1)); echo "⚠️ LFS batch HTTP=$bcode（直连 origin 不可达/超时，WARN；无 fallback 头）" ;;
                    *) GS_WARN=$((GS_WARN+1)); echo "⚠️ LFS batch HTTP=$bcode（curl 认证形态可能与 git-lfs 不同；上传/回读已由 git lfs 覆盖，记录 WARN）" ;;
                esac
            fi
        fi
    else
        echo "⚠️ git-lfs 不可用（runner 无且 bootstrap 失败）：跳过 LFS 上传/回读（记 WARN；工具限制证据见上）"
        GS_WARN=$((GS_WARN+1))
    fi

    echo "--- L. atomgit.com 同仓带凭据探测（可选；平台/token 限制记 WARN，不影响 gitcode 判定）---"
    atom_url="${GS_ATOMGIT_BASE%/}/${slug}.git"; atom_auth=0
    if gs_probe_git_receive_auth "$GS_ATOMGIT_BASE" "$slug"; then
        atom_auth=1; GS_CRED_USER_ATOMGIT="$GS_PROBE_USER"; export GS_CRED_USER_ATOMGIT
        GS_PASS=$((GS_PASS+1)); echo "✓ atomgit 带凭据 receive-pack 认证可用：user=$GS_CRED_USER_ATOMGIT"
    else
        echo "⚠️ atomgit 带凭据 receive-pack 认证未通过（GitCode token 可能仅 gitcode.com 有效 / 平台限制）"; GS_WARN=$((GS_WARN+1))
    fi
    alrc=0; als="$GS_WRITE_WORK/atom-ls.out"
    git_to 90 env "${GS_GIT_ENV[@]}" git ls-remote --heads "$atom_url" > "$als" 2>"$GS_WRITE_WORK/atom-ls.err" || alrc=$?
    if [ "$alrc" -eq 0 ]; then
        lfs_seen=0; [ "${GS_LFS_PUSHED:-0}" = "1" ] && grep -q "refs/heads/$GS_LFS_BRANCH" "$als" 2>/dev/null && lfs_seen=1
        GS_PASS=$((GS_PASS+1)); echo "✓ atomgit ls-remote 成功（refs=$(wc -l < "$als" | tr -d ' ') 条；LFS 分支可见=$lfs_seen）"
    else
        echo "⚠️ atomgit ls-remote 失败 rc=$alrc（平台限制/仓库不可达）"; GS_WARN=$((GS_WARN+1))
    fi
    if [ "$atom_auth" = "1" ]; then
        rc=0; git_to 60 env "${GS_GIT_ENV[@]}" git -C "$repo" checkout -q -b "$GS_ATOMGIT_BRANCH" >/dev/null 2>&1 || rc=$?
        printf 'W9 atomgit write probe\nrun=%s\n' "${GITHUB_RUN_ID:-local}" > "$repo/atomgit-probe.txt"
        git_to 60 env "${GS_GIT_ENV[@]}" git -C "$repo" add atomgit-probe.txt >/dev/null 2>&1 || true
        git_to 60 env "${GS_GIT_ENV[@]}" git -C "$repo" commit -q -m "W9 atomgit write probe" >"$GS_WRITE_WORK/atom-commit.log" 2>&1 || true
        arcd=0; git_to 120 env "${GS_GIT_ENV[@]}" git -C "$repo" push -q "$atom_url" "HEAD:refs/heads/$GS_ATOMGIT_BRANCH" >"$GS_WRITE_WORK/atom-push.log" 2>&1 || arcd=$?
        if [ "$arcd" -eq 0 ]; then
            GS_ATOMGIT_PUSHED=1; GS_PASS=$((GS_PASS+1)); echo "✓ atomgit push 成功 rc=0（branch=$GS_ATOMGIT_BRANCH）"
        else
            echo "⚠️ atomgit push 失败 rc=$arcd（平台/token 限制；不影响 gitcode 判定）"; GS_WARN=$((GS_WARN+1))
            grep -aviE 'authorization|token|password|cookie|basic' "$GS_WRITE_WORK/atom-push.log" 2>/dev/null | tail -n 4 | sed 's/^/    /'
        fi
    fi
    if [ "${GS_LFS_PUSHED:-0}" = "1" ] && [ "$alrc" -eq 0 ] && [ -n "$lfs_sha" ]; then
        avdir="$GS_WRITE_WORK/atom-verify-lfs"; avrc=0
        git_to 240 env "${GS_GIT_ENV[@]}" git clone -q --branch "$GS_LFS_BRANCH" --depth 1 "$atom_url" "$avdir" >"$GS_WRITE_WORK/atom-lfs-clone.log" 2>&1 || avrc=$?
        if [ "$avrc" -eq 0 ] && [ "$(sha256sum "$avdir/lfs-probe.bin" 2>/dev/null | awk '{print $1}')" = "$lfs_sha" ]; then
            GS_PASS=$((GS_PASS+1)); echo "✓ atomgit 克隆 + LFS 回读成功且 sha256 一致"
        else
            echo "⚠️ atomgit LFS 克隆/回读未通过（rc=$avrc；平台限制/未覆盖）"; GS_WARN=$((GS_WARN+1))
        fi
    fi

    echo "--- M. 远端分支删除实测（push --delete，直连 origin）---"
    if [ "${GS_WRITE_PUSHED:-0}" = "1" ]; then
        rc=0; git_to 120 env "${GS_GIT_ENV[@]}" git -C "$repo" push -q origin --delete "$GS_WRITE_BRANCH" >"$GS_WRITE_WORK/delete-write.log" 2>&1 || rc=$?
        if [ "$rc" -ne 0 ]; then
            gs_write_fail "git push --delete $GS_WRITE_BRANCH 失败 rc=$rc"
            grep -aviE 'authorization|token|password|cookie|basic' "$GS_WRITE_WORK/delete-write.log" 2>/dev/null | tail -n 5 | sed 's/^/    /'
        else
            GS_WRITE_BRANCH_DELETED=1; GS_PASS=$((GS_PASS+1)); echo "✓ git push --delete 成功（branch=$GS_WRITE_BRANCH，直连 origin）"
            lsrc=0; git_to 90 env "${GS_GIT_ENV[@]}" git ls-remote --heads origin "refs/heads/$GS_WRITE_BRANCH" > "$lsout" 2>/dev/null || lsrc=$?
            if [ "$lsrc" -eq 0 ] && ! grep -q "refs/heads/$GS_WRITE_BRANCH" "$lsout" 2>/dev/null; then
                GS_PASS=$((GS_PASS+1)); echo "✓ git ls-remote 确认 $GS_WRITE_BRANCH 已删除"
            else
                code=$(gs_gc_call GET "/repos/$slug/branches/$GS_WRITE_BRANCH"); [ -n "$code" ] || code=000
                if [ "$code" = "404" ]; then
                    GS_PASS=$((GS_PASS+1)); echo "✓ GitCode API 确认 $GS_WRITE_BRANCH 已删除 HTTP=404（ls-remote rc=$lsrc）"
                else
                    gs_write_fail "分支 $GS_WRITE_BRANCH 删除后仍可见/无法确认（ls-remote rc=$lsrc，API HTTP $code）"
                fi
            fi
        fi
    fi
    if [ "${GS_LFS_PUSHED:-0}" = "1" ]; then
        rc=0; git_to 120 env "${GS_GIT_ENV[@]}" git -C "$repo" push -q origin --delete "$GS_LFS_BRANCH" >"$GS_WRITE_WORK/delete-lfs.log" 2>&1 || rc=$?
        if [ "$rc" -eq 0 ]; then
            GS_LFS_BRANCH_DELETED=1; GS_PASS=$((GS_PASS+1)); echo "✓ git push --delete 成功（branch=$GS_LFS_BRANCH）"
        else
            gs_write_fail "git push --delete $GS_LFS_BRANCH 失败 rc=$rc"
        fi
    fi
    if [ "${GS_ATOMGIT_PUSHED:-0}" = "1" ]; then
        rc=0; git_to 120 env "${GS_GIT_ENV[@]}" git -C "$repo" push -q "$atom_url" --delete "$GS_ATOMGIT_BRANCH" >"$GS_WRITE_WORK/delete-atom.log" 2>&1 || rc=$?
        if [ "$rc" -eq 0 ]; then
            GS_ATOMGIT_BRANCH_DELETED=1; GS_PASS=$((GS_PASS+1)); echo "✓ atomgit push --delete 成功（branch=$GS_ATOMGIT_BRANCH）"
        else
            echo "⚠️ atomgit 分支删除失败 rc=$rc（清理 trap 仍会删仓）"; GS_WARN=$((GS_WARN+1))
        fi
    fi

    gs_write_finish 0; return $?
}

# pip 真实下载 + 安装 + import 验证（pypi 经 squid）
tool-pip() {
    ensure_pip || { echo "❌ pip 不可用且 bootstrap 失败"; return 1; }
    local dl="$RESULTS_DIR/pip-dl"; rm -rf "$dl"; mkdir -p "$dl"
    python3 -m pip download --no-deps --timeout 60 -d "$dl" 'requests==2.32.3' \
        > "$RESULTS_DIR/tool-pip.log" 2>&1 || { echo "❌ pip download 失败（tail: $(tail -2 "$RESULTS_DIR/tool-pip.log" | tr '\n' ' ')）"; return 1; }
    local whl
    whl=$(ls "$dl"/requests-*.whl 2>/dev/null | head -1)
    [ -n "$whl" ] || { echo "❌ 未产出 wheel"; return 1; }
    echo "wheel: $(basename "$whl") $(sha256_of "$whl" | cut -c1-12)…"
    # 不用 --no-deps：极简镜像缺 requests 依赖（urllib3 等），import 必挂；
    # 依赖解析本身也是真实 pip→squid 流量（run 36655296843 实测）
    pip_install --force-reinstall "$whl" >> "$RESULTS_DIR/tool-pip.log" 2>&1 \
        || { echo "❌ pip install 失败"; return 1; }
    python3 -c "import requests; print('requests', requests.__version__)" \
        || { echo "❌ import 验证失败"; return 1; }
    echo "✅ pip 真实下载→安装→import 全链路经 squid 通过"
}

# huggingface 整体排除（R12/R16 留档）：helper 无 hf 重写规则，前版 tool-hf 写死
# HF_ENDPOINT=hf-mirror.com 属显式镜像违例，已删除。3xx 跟随能力由 vllm 组覆盖。

# 工具链缺失守卫（R16）：无该工具 → SKIP 记数据；工具在而失败 → FAIL
need() {
    command -v "$1" >/dev/null 2>&1 || {
        echo "⚠️ 无 $1（runner 工具链缺失），SKIP（R16：数据记录）"; return 1; }
}

# pip 安装带 PEP 668 回退（ubuntu-24.04/CANN py3.12 的 externally-managed 环境）
pip_install() {
    python3 -m pip install --quiet --timeout 60 "$@" 2>/dev/null \
        || python3 -m pip install --quiet --timeout 60 --break-system-packages "$@"
}

# 极简 runner 镜像可能无 pip：ensurepip 优先，失败则 apt 装 python3-pip（本身是真实 apt 重写链路）。
# 注意：极简镜像包列表可能为空，必须先 apt-get update（run 36571660908 实测：跳过 update
# 导致 install "Unable to locate package" 失败）；runner 非 root，sudo 可选。
ensure_pip() {
    python3 -m pip --version >/dev/null 2>&1 && return 0
    python3 -m ensurepip --default-pip >/dev/null 2>&1 && return 0
    local SUDO=""; command -v sudo >/dev/null 2>&1 && SUDO=sudo
    $SUDO apt-get update -qq >/dev/null 2>&1
    $SUDO apt-get install -y -qq python3-pip >/dev/null 2>&1
    python3 -m pip --version >/dev/null 2>&1
}

# 清理含只读文件（go modcache 等设置 444）的目录
rmrf() { chmod -R u+w "$1" 2>/dev/null; rm -rf "$1"; }

# tool-02 apt：官方源零换源 update+install（重写规则6）；容器层 root 无 sudo → sudo 可选
tool-apt() {
    need apt-get || return 2
    local SUDO=""; command -v sudo >/dev/null 2>&1 && SUDO=sudo
    $SUDO apt-get update -qq > "$RESULTS_DIR/tool-apt.log" 2>&1 \
        && $SUDO apt-get install -y -qq jq >> "$RESULTS_DIR/tool-apt.log" 2>&1 \
        || { echo "❌ apt update/install 失败（tail: $(tail -2 "$RESULTS_DIR/tool-apt.log" | tr '\n' ' ')）"; return 1; }
    jq --version || { echo "❌ jq 不可用"; return 1; }
    echo "✅ apt 官方源零换源经 squid 通过"
}

# tool-16 dnf/yum：openEuler 24.03 基底的包管理真实链路（规则10 host 交换域）。
# GHA/CANN 均 ubuntu 无 dnf → need 守卫记 SKIP（R16 数据记录），
# 容器层由 openEuler 镜像 job 真实执行（RHEL 系 CA 注入路径的唯一覆盖）。
# 只启用 OS/everything/EPOL/update 四个 repo：镜像默认还开了 debuginfo/source/
# update-source（元数据 100MB+ 且与安装无关，全量 makecache 单次 ~5min），
# 截断只是缩小同步面，URL/源配置保持镜像默认（零换源）。
PKG_REPOS="${PKG_REPOS:-OS,everything,EPOL,update}"

pkg-dnf() {
    need dnf || return 2
    local log="$RESULTS_DIR/pkg-dnf.log"
    echo "dnf: $(dnf --version 2>/dev/null | head -1)（repo=$PKG_REPOS）"
    dnf -y --disablerepo='*' --enablerepo="$PKG_REPOS" makecache >> "$log" 2>&1 \
        || { echo "❌ dnf makecache 失败（tail: $(tail -2 "$log" | tr '\n' ' ')）"; return 1; }
    dnf -y --disablerepo='*' --enablerepo="$PKG_REPOS" install tree >> "$log" 2>&1 \
        || { echo "❌ dnf install tree 失败（tail: $(tail -2 "$log" | tr '\n' ' ')）"; return 1; }
    tree --version >/dev/null 2>&1 || { echo "❌ tree 未落盘/不可执行"; return 1; }
    echo "✅ dnf 元数据同步 + install 经 squid 通过（$(tree --version | head -1)）"
}

pkg-yum() {
    need yum || return 2
    local log="$RESULTS_DIR/pkg-yum.log"
    echo "yum: $(yum --version 2>/dev/null | head -1)（repo=$PKG_REPOS）"
    yum -y --disablerepo='*' --enablerepo="$PKG_REPOS" install jq >> "$log" 2>&1 \
        || { echo "❌ yum install jq 失败（tail: $(tail -2 "$log" | tr '\n' ' ')）"; return 1; }
    jq --version >/dev/null 2>&1 || { echo "❌ jq 未落盘/不可执行"; return 1; }
    echo "✅ yum 安装经 squid 通过（$(jq --version)）"
}

# tool-09 npm：默认 registry 安装（规则7 host 交换）
tool-npm() {
    need npm || return 2
    local d="$RESULTS_DIR/npm-proj"; rm -rf "$d"; mkdir -p "$d"
    (cd "$d" && npm install express --no-audit --no-fund --loglevel=warn > "$RESULTS_DIR/tool-npm.log" 2>&1 \
        && node -e "require('express'); console.log('express ok')") \
        || { echo "❌ npm install/require 失败（tail: $(tail -2 "$RESULTS_DIR/tool-npm.log" | tr '\n' ' ')）"; return 1; }
    echo "✅ npm 默认 registry 经 squid 通过"
}

# tool-15 pnpm：npm bootstrap pnpm 后安装（规则7）
tool-pnpm() {
    need npm || return 2
    local d="$RESULTS_DIR/pnpm-proj"; rm -rf "$d"; mkdir -p "$d"
    npm install -g pnpm --loglevel=warn > "$RESULTS_DIR/tool-pnpm.log" 2>&1 \
        && (cd "$d" && pnpm add left-pad@1.3.0 --loglevel=warn >> "$RESULTS_DIR/tool-pnpm.log" 2>&1 \
            && node -e "require('./node_modules/left-pad'); console.log('pnpm ok')") \
        || { echo "❌ pnpm 链路失败（tail: $(tail -2 "$RESULTS_DIR/tool-pnpm.log" | tr '\n' ' ')）"; return 1; }
    echo "✅ pnpm 安装链经 squid 通过"
}

# tool-12 uv：pip bootstrap + uv venv 安装（默认官方 index）。
# 不用 --system：runner 层非 root 写 /usr/local/lib 被拒（run 36655296843 实测）；
# uv venv 是标准用法，两层通用且天然绕开 PEP 668。
tool-uv() {
    ensure_pip || { echo "❌ pip 不可用且 bootstrap 失败"; return 1; }
    pip_install uv > "$RESULTS_DIR/tool-uv.log" 2>&1
    local d="$RESULTS_DIR/uv-venv"; rmrf "$d"
    uv venv "$d" >> "$RESULTS_DIR/tool-uv.log" 2>&1 \
        && uv pip install --python "$d/bin/python" --quiet pyyaml >> "$RESULTS_DIR/tool-uv.log" 2>&1 \
        && "$d/bin/python" -c "import yaml; print('yaml ok')" \
        || { echo "❌ uv venv/pip install/import 失败（tail: $(tail -2 "$RESULTS_DIR/tool-uv.log" | tr '\n' ' ')）"; return 1; }
    echo "✅ uv 官方 index 经 squid 通过（uv venv）"
}

# tool-04 goproxy：go 缺失则官方 tarball bootstrap（规则5 tarball），go mod download（规则5 goproxy）
tool-goproxy() {
    if ! command -v go >/dev/null 2>&1; then
        echo "runner 无 go → 官方 tarball bootstrap（同时验证规则5 tarball 重写 + squid 大文件下载）"
        # squid 大文件冷下载实测 ~96KB/s（66.8MB 需 ~720s），600s 会超时（run 36571660908），
        # 放宽到 1200s；若 squid 已缓存则秒回
        curl -sSL --max-time 1200 -o /tmp/go.tgz "https://go.dev/dl/go1.26.1.linux-${PKG_ARCH}.tar.gz" \
            || { echo "❌ go tarball 下载失败（exit=$?，>20min 未完成）"; return 1; }
        mkdir -p "$RESULTS_DIR/goroot" && tar -C "$RESULTS_DIR/goroot" -xzf /tmp/go.tgz
        export PATH="$RESULTS_DIR/goroot/go/bin:$PATH"
    fi
    local d="$RESULTS_DIR/go-proj"; rmrf "$d"; mkdir -p "$d"
    export GOMODCACHE="$d/gomodcache" GOPATH="$d/gopath"
    (cd "$d" && go mod init t >/dev/null 2>&1 && go mod download github.com/google/uuid@v1.6.0) \
        > "$RESULTS_DIR/tool-goproxy.log" 2>&1 \
        || { echo "❌ go mod download 失败（tail: $(tail -2 "$RESULTS_DIR/tool-goproxy.log" | tr '\n' ' ')）"; return 1; }
    [ -d "$d/gomodcache/github.com/google/uuid@v1.6.0" ] || { echo "❌ 模块未落缓存"; return 1; }
    echo "✅ goproxy 默认 GOPROXY 经 squid 通过（go $(go version | awk '{print $3}')）"
}

# tool-06 wget：官方 github release 下载（规则3），ELF 魔数校验
tool-wget() {
    need wget || return 2
    # busybox wget 不发 CONNECT，https 必失败（上游未修）→ 记 SKIP，不判红
    wget_is_busybox && { echo "⚠️ busybox wget 经代理访 https 必失败（上游未修），SKIP"; return 2; }
    wget -q --timeout=90 -O "$RESULTS_DIR/shfmt" \
        https://github.com/mvdan/sh/releases/download/v3.10.0/shfmt_v3.10.0_linux_${PKG_ARCH} \
        || { echo "❌ wget release 失败"; return 1; }
    [ "$(od -An -tx1 -N4 "$RESULTS_DIR/shfmt" | tr -d ' \n')" = "7f454c46" ] \
        || { echo "❌ 下载内容非 ELF（重写路径不同构?）"; return 1; }
    echo "✅ wget 官方 release 经 squid 通过（ELF 完整）"
}

# tool-14 git-lfs：官方 release bootstrap（规则3）+ lfs 可用性
tool-gitlfs() {
    if command -v git-lfs >/dev/null 2>&1; then
        git lfs version && { echo "✅ git-lfs 现成可用（$(git lfs version)）"; return 0; }
    fi
    echo "runner 无 git-lfs → 官方 release bootstrap（验证规则3 工具链自举；极简镜像无 wget 用 curl）"
    local d="$RESULTS_DIR/gitlfs"; rm -rf "$d"; mkdir -p "$d"
    curl -sSL --max-time 300 -o "$d/lfs.tar.gz" \
        https://github.com/git-lfs/git-lfs/releases/download/v3.7.0/git-lfs-linux-${PKG_ARCH}-v3.7.0.tar.gz \
        || { echo "❌ git-lfs release 下载失败"; return 1; }
    tar -C "$d" -xzf "$d/lfs.tar.gz"
    "$d"/git-lfs-3.7.0/git-lfs version || { echo "❌ git-lfs 二进制不可用"; return 1; }
    echo "✅ git-lfs 官方 bootstrap 经 squid 通过"
}

# ---- HEAVY=1 才跑（编译/工具链级耗时）----

# tool-19 rustup：官方 bootstrap（规则10a）+ cargo serde 构建（规则8）
tool-rustup() {
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
        | sh -s -- -y --profile minimal --default-toolchain stable > "$RESULTS_DIR/tool-rustup.log" 2>&1 \
        || { echo "❌ rustup bootstrap 失败（tail: $(tail -2 "$RESULTS_DIR/tool-rustup.log" | tr '\n' ' ')）"; return 1; }
    export PATH="$HOME/.cargo/bin:$PATH"
    local d="$RESULTS_DIR/rust-proj"; rm -rf "$d"; mkdir -p "$d"
    (cd "$d" && cargo new t --bin >/dev/null 2>&1 && cd t \
        && cargo add serde --features derive >/dev/null 2>&1 && cargo build --quiet) \
        >> "$RESULTS_DIR/tool-rustup.log" 2>&1 \
        || { echo "❌ cargo add/build 失败（tail: $(tail -2 "$RESULTS_DIR/tool-rustup.log" | tr '\n' ' ')）"; return 1; }
    [ -x "$d/t/target/debug/t" ] || { echo "❌ 产物缺失"; return 1; }
    echo "✅ rustup+cargo 官方链经 squid 通过"
}

# tool-11 conda：官方 miniconda installer + conda-forge create（规则9）
tool-conda() {
    # busybox wget 无法经代理下 https → 环境不可用，记 SKIP（非 squid 层问题）
    wget_is_busybox && { echo "⚠️ busybox wget 经代理访 https 必失败（上游未修），SKIP"; return 2; }
    local d="$RESULTS_DIR/conda"; rm -rf "$d"; mkdir -p "$d"
    wget -q --timeout=300 -O "$d/miniconda.sh" \
        https://repo.anaconda.com/miniconda/Miniconda3-latest-Linux-x86_64.sh \
        || { echo "❌ miniconda 下载失败"; return 1; }
    bash "$d/miniconda.sh" -b -p "$d/root" >> "$RESULTS_DIR/tool-conda.log" 2>&1 \
        || { echo "❌ miniconda 安装失败"; return 1; }
    "$d/root/bin/conda" create -y -q -n t -c conda-forge 'numpy<2' >> "$RESULTS_DIR/tool-conda.log" 2>&1 \
        || { echo "❌ conda create 失败（tail: $(tail -2 "$RESULTS_DIR/tool-conda.log" | tr '\n' ' ')）"; return 1; }
    "$d/root/envs/t/bin/python" -c "import numpy; print('numpy', numpy.__version__)" \
        || { echo "❌ numpy import 失败"; return 1; }
    echo "✅ conda 官方链经 squid 通过"
}

# tool-11b verl 文档安装步骤原样复刻（verl#8007 / run 43362363531 job 131758907076）：
#   文档块 installation-vllm 的第一条可执行命令即
#     conda create -n verl-vllm-npu python=3.12 -y
#   CI 用 setup-miniconda 装 miniforge 26.9.4-1 提供 conda。事故形态：
#   Collecting package metadata 阶段拉 linux-aarch64/repodata.json.zst 卡死 499s
#   后客户端 ReadTimeout，access.log 侧只留 CLIENT_ABORT（owner=client）。
tool-conda-verl() {
    wget_is_busybox && { echo "⚠️ busybox wget 经代理访 https 必失败（上游未修），SKIP"; return 2; }
    local d="$RESULTS_DIR/conda-verl" s e rc
    rm -rf "$d"; mkdir -p "$d"
    local url="https://github.com/conda-forge/miniforge/releases/download/26.9.4-1/Miniforge3-$(uname)-$(uname -m).sh"
    wget -q --timeout=600 -O "$d/miniforge.sh" "$url" \
        || { echo "❌ miniforge 26.9.4-1 下载失败"; return 1; }
    bash "$d/miniforge.sh" -b -p "$d/root" >> "$RESULTS_DIR/tool-conda-verl.log" 2>&1 \
        || { echo "❌ miniforge 安装失败"; return 1; }
    s=$(date +%s)
    timeout 900 "$d/root/bin/conda" create -y -n verl-vllm-npu python=3.12 \
        >> "$RESULTS_DIR/tool-conda-verl.log" 2>&1
    rc=$?
    e=$(( $(date +%s) - s ))
    if [ "$rc" -eq 124 ]; then
        echo "❌ conda create 900s 未完成（复现 repodata 停顿/超时，耗时=${e}s）"
        return 1
    elif [ "$rc" -ne 0 ]; then
        echo "❌ conda create 失败 rc=$rc 耗时=${e}s（tail: $(tail -2 "$RESULTS_DIR/tool-conda-verl.log" | tr '\n' ' ')）"
        return 1
    fi
    "$d/root/envs/verl-vllm-npu/bin/python" -c "import sys; print('python', sys.version.split()[0])" \
        || { echo "❌ 文档环境 python 不可用"; return 1; }
    echo "✅ verl 文档命令 conda create 经 squid 通过（${e}s）"
    # 事故对象是 linux-aarch64 的 repodata.json.zst；amd64 runner 上用 --platform 再取一次
    # （dry-run 只做 solve，仍会下载该平台的 repodata），复现同一条 URL 的拉取行为
    s=$(date +%s)
    timeout 900 "$d/root/bin/conda" create --dry-run --platform linux-aarch64 -y -n probe-aarch64 python=3.12 \
        >> "$RESULTS_DIR/tool-conda-verl.log" 2>&1
    rc=$?
    e=$(( $(date +%s) - s ))
    [ "$rc" -eq 0 ] || { echo "❌ aarch64 repodata 拉取失败 rc=$rc 耗时=${e}s（tail: $(tail -2 "$RESULTS_DIR/tool-conda-verl.log" | tr '\n' ' ')）"; return 1; }
    echo "✅ linux-aarch64 repodata 经 squid 通过（${e}s）"
}

# tool-07 cmake FetchContent：git clone 官方 googletest（不经重写直连）+ cmake 构建
tool-cmake() {
    need cmake || return 2
    local d="$RESULTS_DIR/cmake-proj"; rm -rf "$d"; mkdir -p "$d"
    git_to "$GIT_OP_TIMEOUT" git clone --depth 1 --quiet https://github.com/google/googletest.git "$d/googletest" \
        > "$RESULTS_DIR/tool-cmake.log" 2>&1 || { echo "❌ googletest clone 失败"; return 1; }
    cat > "$d/CMakeLists.txt" <<'EOF'
cmake_minimum_required(VERSION 3.16)
project(t CXX)
add_subdirectory(googletest EXCLUDE_FROM_ALL)
add_executable(t main.cc)
target_link_libraries(t gtest)
EOF
    echo '#include <gtest/gtest.h>
int main(){testing::InitGoogleTest(nullptr,nullptr);return 0;}' > "$d/main.cc"
    (cd "$d" && cmake -S . -B build -DCMAKE_BUILD_TYPE=Release >/dev/null \
        && cmake --build build -j2 --quiet) >> "$RESULTS_DIR/tool-cmake.log" 2>&1 \
        || { echo "❌ cmake 构建失败（tail: $(tail -2 "$RESULTS_DIR/tool-cmake.log" | tr '\n' ' ')）"; return 1; }
    echo "✅ cmake+googletest 官方 git 直连经 squid 通过"
}

# tool-08 bazel：bazelisk（官方 github release，规则3）+ http_archive 构建
tool-bazel() {
    # busybox wget 无法经代理下 https → 环境不可用，记 SKIP（非 squid 层问题）
    wget_is_busybox && { echo "⚠️ busybox wget 经代理访 https 必失败（上游未修），SKIP"; return 2; }
    local d="$RESULTS_DIR/bazel-proj"; rm -rf "$d"; mkdir -p "$d"
    wget -q --timeout=120 -O "$d/bazelisk" \
        https://github.com/bazelbuild/bazelisk/releases/download/v1.25.0/bazelisk-linux-amd64 \
        || { echo "❌ bazelisk 下载失败"; return 1; }
    chmod +x "$d/bazelisk"
    cat > "$d/MODULE.bazel" <<'EOF'
module(name = "t")
bazel_dep(name = "rules_cc", version = "0.0.17")
EOF
    printf 'cc_binary(name = "t", srcs = ["t.cc"])\n' > "$d/BUILD"
    echo 'int main(){return 0;}' > "$d/t.cc"
    (cd "$d" && "$d/bazelisk" build //:t --nosystem_rc --nohome_rc) \
        > "$RESULTS_DIR/tool-bazel.log" 2>&1 \
        || { echo "❌ bazel build 失败（tail: $(tail -2 "$RESULTS_DIR/tool-bazel.log" | tr '\n' ' ')）"; return 1; }
    echo "✅ bazelisk+bazel_dep 官方链经 squid 通过"
}

# tool-18 pre-commit：pip bootstrap + gitleaks hook 官方 repo（自举编译，最重）
tool-precommit() {
    ensure_pip || { echo "❌ pip 不可用且 bootstrap 失败"; return 1; }
    pip_install pre-commit > "$RESULTS_DIR/tool-precommit.log" 2>&1
    local d="$RESULTS_DIR/precommit-proj"; rm -rf "$d"; mkdir -p "$d"
    cat > "$d/.pre-commit-config.yaml" <<'EOF'
repos:
  - repo: https://github.com/gitleaks/gitleaks
    rev: v8.27.2
    hooks:
      - id: gitleaks
EOF
    (cd "$d" && git init -q && git add -A \
        && pre-commit run gitleaks --all-files) >> "$RESULTS_DIR/tool-precommit.log" 2>&1 \
        || { echo "❌ pre-commit run 失败（tail: $(tail -2 "$RESULTS_DIR/tool-precommit.log" | tr '\n' ' ')）"; return 1; }
    echo "✅ pre-commit+gitleaks 官方 hook 链经 squid 通过"
}

# modelscope 真实 CLI 下载（vllm-ascend / sglang CI 首选通道，天然 302→CDN）
# 模型 + 数据集双通道：sglang/vllm-ascend workflow 里两者是不同 API 面
# （--model 走 models/...，--dataset 走 datasets/...），都要经 squid。
tool-modelscope() {
    ensure_pip || { echo "❌ pip 不可用且 bootstrap 失败"; return 1; }
    pip_install 'modelscope<1.38' > "$RESULTS_DIR/tool-modelscope.log" 2>&1
    local dir="$RESULTS_DIR/ms-model"; rm -rf "$dir"
    modelscope download --model Qwen/Qwen2.5-0.5B config.json generation_config.json \
        --local_dir "$dir" >> "$RESULTS_DIR/tool-modelscope.log" 2>&1 \
        || { echo "❌ modelscope download（model）失败（tail: $(tail -2 "$RESULTS_DIR/tool-modelscope.log" | tr '\n' ' ')）"; return 1; }
    [ -s "$dir/config.json" ] || { echo "❌ config.json 缺失/为空"; return 1; }
    grep -q 'qwen' "$dir/config.json" || { echo "❌ config.json 内容异常"; return 1; }
    local ds="$RESULTS_DIR/ms-dataset"; rm -rf "$ds"
    modelscope download --dataset "$MS_DATASET" --local_dir "$ds" >> "$RESULTS_DIR/tool-modelscope.log" 2>&1 \
        || { echo "❌ modelscope download（dataset $MS_DATASET）失败（tail: $(tail -2 "$RESULTS_DIR/tool-modelscope.log" | tr '\n' ' ')）"; return 1; }
    local jsonl
    jsonl=$(find "$ds" -type f -name '*.jsonl' -size +0 2>/dev/null | head -1)
    [ -n "$jsonl" ] || { echo "❌ dataset $MS_DATASET 未产出非空 jsonl"; return 1; }
    head -1 "$jsonl" | python3 -c 'import json,sys; json.loads(sys.stdin.read())' 2>/dev/null \
        || { echo "❌ dataset jsonl 首行非法：$(basename "$jsonl")"; return 1; }
    echo "✅ modelscope CLI 真实下载经 squid 通过（model + dataset $MS_DATASET）"
}

# torch 官方索引（download.pytorch.org）——sglang / ROLL / LLaMA-Factory / fla /
# sgl-kernel-npu 的真实装法：pip/uv --index-url https://download.pytorch.org/whl/{cpu,xpu}。
# 规则11 明确 pytorch 官方源不重写 → 该流量经 squid 直通（不依赖 helper），
# 日常只做索引可达 + 版本解析；HEAVY=1 才真下 wheel（~200MB，冷拉可能很慢）。
tool-torch() {
    ensure_pip || { echo "❌ pip 不可用且 bootstrap 失败"; return 1; }
    local log="$RESULTS_DIR/tool-torch.log"
    if python3 -m pip index versions torch --index-url "$TORCH_INDEX_URL" > "$log" 2>&1 \
        && grep -q 'Available versions' "$log"; then
        echo "torch 索引可达（$TORCH_INDEX_URL）：$(sed -n 's/^Available versions: *//p' "$log" | head -1 | cut -d, -f1)"
    else
        # 老 pip 无 index 子命令：直接读索引页（HTML 列表）
        local body="$RESULTS_DIR/torch-index.html" code
        code=$(curl -sS -L --max-time 60 -o "$body" -w '%{http_code}' "$TORCH_INDEX_URL/torch/" 2>>"$log")
        [ "$code" = "200" ] && grep -q 'torch-' "$body" \
            || { echo "❌ torch 索引不可用（pip index 与索引页均失败，HTTP $code）"; return 1; }
        echo "torch 索引页可达（HTTP $code；pip index 不可用已回退）"
    fi
    if [ "$HEAVY" = "1" ]; then
        local d="$RESULTS_DIR/torch-wheel"; rm -rf "$d"; mkdir -p "$d"
        echo "HEAVY=1 → 真实下载 torch CPU wheel（官方索引，冷拉 ~200MB 可能较慢）"
        timeout 3600 python3 -m pip download --no-deps --timeout 300 -d "$d" torch \
            --index-url "$TORCH_INDEX_URL" >> "$log" 2>&1 \
            || { echo "❌ torch wheel 下载失败/超时（tail: $(tail -2 "$log" | tr '\n' ' ')）"; return 1; }
        local whl
        whl=$(ls "$d"/torch-*.whl 2>/dev/null | head -1)
        [ -n "$whl" ] || { echo "❌ 未产出 torch wheel"; return 1; }
        [ "$(od -An -tx1 -N4 "$whl" | tr -d ' \n')" = "504b0304" ] \
            || { echo "❌ 下载内容非 ZIP/wheel（魔数不符）"; return 1; }
        echo "✅ torch wheel 完整（$(basename "$whl") $(du -h "$whl" | cut -f1)）"
    fi
    echo "✅ torch 官方索引经 squid 通过"
}

# hf CLI（huggingface_hub）——sglang / Ascend-sglang / sglang-omni 的 NPU CI 显式
# 设置 HF_ENDPOINT=https://hf-mirror.com 后 `hf download` / snapshot_download。
# 该维度是「真实 CI 现状复刻」，不参与 no-mirror（R12）判定；镜像 URL 原样保留。
# HF_HUB_DISABLE_XET=1：hf-mirror 不支持 Xet 传输，真实 CI 同样走 HTTP 回落。
# 判定：所有失败分支统一按 SKIP（return 2）——HF 限流/quota（10000 api requests /
# 5min）属外部原因，不能反复把 CI 判红；pip/hf 缺失、下载失败、落盘/内容异常同理只
# 记录留档，不判红。
tool-hf() {
    local log="$RESULTS_DIR/tool-hf.log"
    ensure_pip || { echo "⚠️ tool-hf SKIP pip 不可用且 bootstrap 失败（外部环境依赖；不判红）"; return 2; }
    pip_install -U 'huggingface_hub[cli]' > "$log" 2>&1 \
        || { echo "⚠️ tool-hf SKIP huggingface_hub[cli] 安装失败（不判红；tail: $(tail -3 "$log" | tr '\n' ' ')）"; return 2; }
    local cmd=""
    command -v hf >/dev/null 2>&1 && cmd=hf
    [ -z "$cmd" ] && command -v huggingface-cli >/dev/null 2>&1 && cmd=huggingface-cli
    [ -n "$cmd" ] || { echo "⚠️ tool-hf SKIP hf / huggingface-cli 均不在 PATH（不判红）"; return 2; }
    local dir="$RESULTS_DIR/hf-model"; rm -rf "$dir"
    HF_ENDPOINT="$HF_MIRROR_ENDPOINT" HF_HUB_DISABLE_XET=1 \
        "$cmd" download Qwen/Qwen2.5-0.5B config.json generation_config.json \
        --local-dir "$dir" >> "$log" 2>&1
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        local reason="hf download 失败（rc=$rc）"
        if grep -qiE 'quota|rate.?limit|too many requests|429' "$log" 2>/dev/null; then
            reason="HF 限流/quota（外部原因）"
        fi
        echo "⚠️ tool-hf SKIP $reason（不判红；tail: $(tail -3 "$log" | tr '\n' ' ')）"
        return 2
    fi
    [ -s "$dir/config.json" ] || { echo "⚠️ tool-hf SKIP hf 未落盘 config.json（不判红；tail: $(tail -3 "$log" | tr '\n' ' ')）"; return 2; }
    grep -qi 'qwen' "$dir/config.json" || { echo "⚠️ tool-hf SKIP hf 下载内容异常（config.json 无 qwen 特征；不判红）"; return 2; }
    echo "✅ hf CLI + $HF_MIRROR_ENDPOINT（真实 CI 复刻）经 squid 通过"
}

# git 真实 clone —— no-mirror 直连 github.com（runner 层）/ insteadOf 重写 gh-proxy（容器层）
tool-git() {
    local dir="$RESULTS_DIR/git-clone"; rm -rf "$dir"
    git_to "$GIT_LS_TIMEOUT" git ls-remote https://github.com/octocat/Hello-World.git HEAD > "$RESULTS_DIR/tool-git.log" 2>&1 \
        || { echo "❌ ls-remote 失败（超时阈值 ${GIT_LS_TIMEOUT}s）"; return 1; }
    git_to "$GIT_OP_TIMEOUT" git clone --depth 1 --quiet https://github.com/octocat/Hello-World.git "$dir" >> "$RESULTS_DIR/tool-git.log" 2>&1 \
        || { echo "❌ clone 失败（超时阈值 ${GIT_OP_TIMEOUT}s）"; return 1; }
    local nrewritten
    nrewritten=$(git config --global --get-regexp '^url\..*\.insteadof' 2>/dev/null | wc -l)
    if [ "$nrewritten" -gt 0 ]; then
        echo "环境含 $nrewritten 条 insteadOf 重写 → 实际走 gh-proxy（环境正道形态）"
    else
        echo "无 insteadOf → github.com 直连（no-mirror 形态）"
    fi
    [ -f "$dir/README" ] || { echo "❌ 仓库内容缺失"; return 1; }
    echo "✅ git 真实 clone 经 squid 通过（$(ls "$dir" | wc -l) 个文件）"
}

# =============================================================================
# upstream 组 —— 上游通道健康（R17，源自 cn12-001 runbook 诊断）
#   背景：cn12-001 单 pod 6h 内 17 次 TIMEDOUT，53% 集中在 GitHub Actions
#   构件通道（出口固有抖动），gh-proxy test 实例 4 次且 p50 3.2s（可修）。
#   判定原则（A/B 对照）：同通道走 squid 与直连各 5 次，squid 成功率 ≥ 直连
#   且延迟不劣 → PASS；squid 比直连差 → FAIL（代理必须证明自己没让链路变差）。
#   可达=2xx–4xx，5xx（squid 错误页）不算应答。
#   范围收窄（2026-10-13）：Actions 构件通道两域（blob/results-receiver）已入
#   NO_PROXY（PR 1926/1930）——生产流量直连不过 squid；A/B 的"squid 腿"靠 env
#   代理，NO_PROXY 命中后同样是直连，相对判定退化为两条直连腿的抖动互搏
#   （gy-001/gy-004 同 commit 一红一绿实证）。按"不测不过 squid 的流量"原则
#   移出套件（actions-channels 已删），本组只测真走 squid 的通道。
# =============================================================================

# A/B 探测：同 URL 走 squid（默认 env）与直连（剥代理 env + --noproxy）各 N 次。
# 成功判据：2xx–4xx（未认证 4xx 属预期，说明出口+TLS+上游全通）；
# 5xx 不算——经代理时 5xx 主要是 squid 生成的错误页（上游不可达），与超时同属失败。
# probe_ab <域名> <URL> <每路探测次数>  →  stdout: "squid_ok squid_p50 direct_ok direct_p50"
# （TSV 头由调用方初始化，本函数只追加；squid 路响应体落 ab-body 供内容抽查）
probe_ab() {
    local host="$1" url="$2" n="${3:-5}"
    local mid=$(( (n + 1) / 2 ))
    local path ok times=() i out code t
    for path in squid direct; do
        ok=0; times=()
        for i in $(seq 1 "$n"); do
            if [ "$path" = squid ]; then
                out=$(curl -sS -o "$RESULTS_DIR/ab-body" -m 15 -w '%{http_code} %{time_total}' "$url" 2>>"$RESULTS_DIR/upstream-channels.log")
            else
                # 直连：剥代理 env + --noproxy '*' 双保险（绕开 squid，同出口对比）
                out=$(env -u HTTP_PROXY -u HTTPS_PROXY -u http_proxy -u https_proxy \
                      curl -sS --noproxy '*' -o /dev/null -m 15 -w '%{http_code} %{time_total}' "$url" \
                      2>>"$RESULTS_DIR/upstream-channels.log")
            fi
            if [ -n "$out" ]; then code=${out%% *} t=${out##* }; else code=ERR; t=15; fi
            printf '%s\t%s\t%s\t%s\t%s\n' "$host" "$path" "$code" "$t" "$(date '+%H:%M:%S')" >> "$RESULTS_DIR/upstream-probes.tsv"
            case "$code" in 2*|3*|4*) ok=$((ok+1)); times+=("$t") ;; esac
        done
        if [ ${#times[@]} -gt 0 ]; then
            eval "p50_$path=\$(printf '%s\n' \"\${times[@]}\" | sort -n | sed -n ${mid}p)"
        else
            eval "p50_$path=15"
        fi
        eval "ok_$path=$ok"
    done
    echo "$ok_squid ${p50_squid:-15} $ok_direct ${p50_direct:-15}"
}

# A/B 判定：squid 成功率 ≥ 直连 且 p50 不劣于直连（×1.5 噪声容差）→ PASS，否则 FAIL
ab_verdict() {   # ab_verdict <host> <s_ok> <s_p50> <d_ok> <d_p50>
    local host="$1" s_ok="$2" s_p50="$3" d_ok="$4" d_p50="$5"
    if [ "$s_ok" -lt "$d_ok" ]; then
        echo "❌ $host：squid 成功 $s_ok/5 < 直连 $d_ok/5 —— 代理引入失败（R17 A/B）"; return 1
    fi
    awk -v s="$s_p50" -v d="$d_p50" 'BEGIN{exit !(s <= d*1.5 + 0.1)}' || {
        echo "❌ $host：squid p50=${s_p50}s 显著劣于直连 p50=${d_p50}s（>1.5×，R17 A/B）"; return 1
    }
    if [ "$d_ok" -eq 0 ]; then
        echo "✅ $host：squid $s_ok/5 p50=${s_p50}s；直连 0/5（出口策略封直连，squid 是唯一通路）"
    else
        echo "✅ $host：squid $s_ok/5 p50=${s_p50}s 不劣于直连 $d_ok/5 p50=${d_p50}s（R17 A/B）"
    fi
    return 0
}

# gh-proxy 健康度：A/B 对照（诊断实测 test 实例 p50 3.2s 已不健康；
# 同时保留 5s 绝对预算——直连也慢说明是 host 本身的问题，不是 squid 的）
GHPROXY_URL="${GHPROXY_URL:-https://gh-proxy.test.osinfra.cn}"
ghproxy-health() {
    # URL 形态对齐 CANN gitconfig insteadOf：<host>/https://github.com/...
    local url="$GHPROXY_URL/https://raw.githubusercontent.com/octocat/Hello-World/master/README"
    : > "$RESULTS_DIR/ghproxy.log"
    # probe_ab / slow-upstream 的落盘文件（TSV 头在此初始化，调用方只追加）
    : > "$RESULTS_DIR/upstream-channels.log"
    printf 'host\tpath\tcode\tseconds\tat\n' > "$RESULTS_DIR/upstream-probes.tsv"
    local r fail=0
    r=$(probe_ab "gh-proxy" "$url" 5)
    # 内容抽查：squid 路最后一次拉取物必须非空
    [ -s "$RESULTS_DIR/ab-body" ] || { echo "❌ gh-proxy 拉取内容为空——host: $GHPROXY_URL"; return 1; }
    ab_verdict "gh-proxy" $r || fail=1
    # 绝对预算兜底：A/B 相对判定可能双双都慢（同走坏 host），绝对线防漏
    local s_p50=$(echo "$r" | awk '{print $2}')
    awk -v t="$s_p50" 'BEGIN{exit !(t<=5.0)}' || {
        echo "❌ gh-proxy p50=${s_p50}s 超绝对预算 5s——host 本身不健康: $GHPROXY_URL（R17：test 实例形态）"; fail=1
    }
    return $fail
}

# 静默上游：TCP 可建立但永不响应 → 留档 squid read_timeout 实际形态（R17：数据不判结论）
slow-upstream() {
    local port=$((18080 + RANDOM % 2000))
    python3 -c "
import socket,time,sys
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('127.0.0.1',$port)); s.listen(1)
c,_=s.accept(); time.sleep(90)
" > "$RESULTS_DIR/slow-upstream.log" 2>&1 &
    local pid=$!
    sleep 1
    # 显式 -x + 清空 noproxy：127.0.0.1 必须走 squid 才能测到 squid 的 read_timeout
    local out rc=0
    out=$(curl -sS --noproxy '' -x "$PX" -m 60 -o /dev/null -w '%{http_code} %{time_total}' "http://127.0.0.1:$port/" 2>&1) || rc=$?
    kill $pid 2>/dev/null; wait $pid 2>/dev/null
    printf 'silent-upstream\t%s\t%s\n' "$out" "rc=$rc" >> "$RESULTS_DIR/upstream-probes.tsv"
    case "$out" in
        *4*)  echo "⚠️ squid ${out##* }s 内返回 $out（read_timeout 已调短，fail-fast 生效）" ;;
        *)    echo "⚠️ 60s 内 squid 未裁决（客户端中止 rc=$rc）→ read_timeout 仍为长超时（cn12-001 30min 未调形态），仅留档" ;;
    esac
    return 0   # R17：CI 时限内无法观测完整 read_timeout，只做数据留档
}

# =============================================================================
# imagebuild 组 —— 镜像构建外网流量面复刻（vllm-ascend Image Build and Push）
#   背景：Dockerfile.310p 构建的出网面 = ① checkout@v7 submodules:recursive 按
#   .gitmodules 拉 gitcode.com/cann/catlass；② COMPILE_CUSTOM_KERNELS=1 时
#   csrc cmake 拉 gitcode.com/cann-src-third-party 5 个 release 压缩包（REQ_URL，
#   protobuf 在 protobuf.cmake / ascend_protobuf.cmake 重复出现已去重）；
#   ③ Dockerfile L92 经 GIT_PROXY insteadOf clone github.com/vllm-project/vllm。
#   集群内 cache-service（pypi/yum/rustup/crates）已入 NO_PROXY 直连不过 squid，
#   按"不测不过 squid 的流量"原则不在本组（与 upstream 组同口径）。
# =============================================================================

IB_TARBALLS=(
    "abseil-cpp|https://gitcode.com/cann-src-third-party/abseil-cpp/releases/download/20230802.1/abseil-cpp-20230802.1.tar.gz"
    "protobuf|https://gitcode.com/cann-src-third-party/protobuf/releases/download/v25.1/protobuf-25.1.tar.gz"
    "googletest|https://gitcode.com/cann-src-third-party/googletest/releases/download/v1.14.0/googletest-1.14.0.tar.gz"
    "json|https://gitcode.com/cann-src-third-party/json/releases/download/v3.11.3/include.zip"
    "makeself|https://gitcode.com/cann-src-third-party/makeself/releases/download/release-2.5.0-patch1.0/makeself-release-2.5.0-patch1.tar.gz"
)

# ① catlass 子模块：actions/checkout@v7 submodules:recursive 形态 = git fetch
#    固定 commit → 内容落盘（对应构建机 COPY 进镜像的动作）
ib-catlass() {
    local dir="$RESULTS_DIR/catlass" mode="pinned"
    rm -rf "$dir"; mkdir -p "$dir"
    echo "--- gitcode.com/cann/catlass @ $CATLASS_COMMIT（checkout submodules:recursive 形态）---"
    (
        cd "$dir" && git init -q . && git remote add origin https://gitcode.com/cann/catlass.git &&
        git_to "$GIT_OP_TIMEOUT" git fetch -q --depth 1 origin "$CATLASS_COMMIT" && git checkout -q FETCH_HEAD
    ) 2>"$RESULTS_DIR/catlass.err" || mode="default"
    if [ "$mode" = "default" ]; then
        # 部分托管端不放开任意 commit fetch（allowAnySHA1InWant）→ 回退默认分支
        # depth1：仅数据点（mock 形态降级），不判失败——代理链路是否通由内容落盘判
        echo "⚠️ pinned commit fetch 被拒（$(head -c 160 "$RESULTS_DIR/catlass.err" | tr '\n' ' ')），回退默认分支 depth1"
        (
            cd "$dir" && git_to "$GIT_OP_TIMEOUT" git fetch -q --depth 1 origin && git checkout -q FETCH_HEAD
        ) 2>>"$RESULTS_DIR/catlass.err" || { echo "❌ catlass fetch 失败（含默认分支回退）"; return 1; }
    fi
    local n
    n=$(find "$dir" -type f -not -path '*/.git/*' | wc -l)
    [ "$n" -gt 10 ] || { echo "❌ catlass 工作区仅 $n 个文件，子模块内容未落盘"; return 1; }
    echo "✅ catlass 内容落盘（$mode）：$n 个文件，HEAD $(git -C "$dir" rev-parse --short HEAD)"
}

# ② cmake 第三方压缩包：csrc/cmake/third_party 各 .cmake 的 REQ_URL。
#    两遍拉取（同对象复拉）：sha256 一致性判缓存内容完整性；Cache-Status 留档
#    （静态 release 资产可缓存性取决于 squid refresh_pattern，HIT/MISS 不判结论）
ib-tarballs() {
    local item name url f1 f2 h1 h2 out c1 c2 t1 t2 xc bad=0
    echo "--- gitcode.com/cann-src-third-party release 压缩包（cmake REQ_URL 两遍拉取）---"
    for item in "${IB_TARBALLS[@]}"; do
        name="${item%%|*}"; url="${item#*|}"
        f1="$RESULTS_DIR/tb-$name.r1"; f2="$RESULTS_DIR/tb-$name.r2"
        rm -f "$f1" "$f2" "$RESULTS_DIR/tb-$name.hdr"
        # 第一遍：冷拉（cmake 首次构建形态），-D 收响应头看 Cache-Status
        out=$(px_curl -D "$RESULTS_DIR/tb-$name.hdr" -L -o "$f1" -w '%{http_code} %{time_total}' "$url")
        c1=${out%% *}; t1=${out##* }
        printf '%s\t%s\t%s\n' "$url" "$c1" "$t1" >> "$PROBES"
        # 第二遍：同对象复拉（缓存命中形态 + 完整性比对）
        out=$(px_curl -L -o "$f2" -w '%{http_code} %{time_total}' "$url")
        c2=${out%% *}; t2=${out##* }
        printf '%s\t%s\t%s\n' "$url" "$c2" "$t2" >> "$PROBES"
        h1=$(sha256_of "$f1"); h2=$(sha256_of "$f2")
        xc=$(grep -ai '^x-cache:' "$RESULTS_DIR/tb-$name.hdr" 2>/dev/null | head -1 | tr -d '\r' | cut -d' ' -f2-)
        if [[ "$c1" != 2* || "$c2" != 2* ]]; then
            echo "❌ $name：拉取失败（r1=$c1 r2=$c2）$url"; bad=$((bad+1)); continue
        fi
        if [ -s "$f1" ] && [ "$h1" = "$h2" ]; then
            printf 'tb-tarball\t%s\t%s\tr1=%ss r2=%ss\n' "$name" "${xc:-N/A}" "$t1" "$t2" >> "$RESULTS_DIR/imagebuild-cache.tsv"
            echo "✅ $name：${t1}s/${t2}s，sha256 两遍一致，X-Cache: ${xc:-N/A}"
        else
            echo "❌ $name：两遍 sha256 不一致或内容为空（r1=$h1 r2=$h2）——缓存内容完整性存疑"
            bad=$((bad+1))
        fi
    done
    [ "$bad" -eq 0 ] || return 1
    echo "⚠️ Cache-Status 仅留档（imagebuild-cache.tsv / probes.tsv），HIT/MISS 不判结论"
    return 0
}

# ③ vllm clone：大 pack 吞吐通道。两条合法链路：
#    - 旧策略：squid 对 github.com 初始 GET 返回 302 → 客户端就近落到集群内 git-cdn（PR #2470）；
#    - gitSmart（PR #3638）：gitCdn 302 关闭，github upload-pack 经 fallback peer → nginx →
#      git-cdn，返回 200 + X-Fallback-Proxy: 1（clone 不再出现 redirecting to git-cdn）。
#    先用带 git UA 的 upload-pack 探针判定当前集群链路，再按链路分别断言 clone 确实走
#    git-cdn；两者都不匹配即判红（不允许 clone 默默直连 origin 通过）。
ib-vllm-clone() {
    local dir="$RESULTS_DIR/vllm-clone" ref="$IB_VLLM_REF" err="$RESULTS_DIR/vllm-clone.err"
    local probe_url="https://github.com/vllm-project/vllm.git/info/refs?service=git-upload-pack"
    local probe_hdr="$RESULTS_DIR/ib-vllm-probe.hdr" probe_body="$RESULTS_DIR/ib-vllm-probe.body"
    local probe_err="$RESULTS_DIR/ib-vllm-probe.err" probe_code probe_loc probe_sig path="" n redirect fb_hits
    rm -rf "$dir"
    echo "--- github.com/vllm-project/vllm --depth 1 -b $ref（探针判定 302→git-cdn 或 gitSmart fallback 200）---"
    # tag 预检：Dockerfile 用固定 VLLM_TAG；上游发版后旧 tag 不存在则改用最新 tag
    if ! git ls-remote --exit-code --tags https://github.com/vllm-project/vllm "refs/tags/$ref" >/dev/null 2>&1; then
        ref=$(git ls-remote --tags https://github.com/vllm-project/vllm \
              | awk -F'/' '{print $NF}' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)
        [ -n "$ref" ] || { echo "❌ vllm tag 预检失败（$IB_VLLM_REF 不存在且取不到最新 tag）"; return 1; }
        echo "⚠️ 指定 tag $IB_VLLM_REF 不存在，改用最新 tag $ref"
    fi
    # 带 git UA（git-cdn redirect_browsers() 对非 git UA 返 308），经现有代理（px_curl）判定链路。
    rm -f "$probe_hdr" "$probe_body" "$probe_err"
    probe_code=$(px_curl -A 'git/2.43.0' -D "$probe_hdr" -o "$probe_body" -w '%{http_code}' \
        -H 'Accept: application/x-git-upload-pack-advertisement' "$probe_url" 2>"$probe_err")
    probe_code=${probe_code:-000}
    probe_loc=$(grep -i '^location:' "$probe_hdr" 2>/dev/null | tr -d '\r' | sed 's/^[Ll]ocation: *//')
    probe_sig=$(grep -iE '^(server|x-fallback-proxy|location):' "$probe_hdr" 2>/dev/null | tr -d '\r' | tr '\n' ' ')
    if [ "$probe_code" = "302" ]; then
        case "$probe_loc" in
            *git-cdn*)
                path="gitcdn302"
                echo "  - 链路探针：302 → git-cdn（$probe_loc）" ;;
            *)
                echo "❌ vllm clone 前置探针：302 但 Location 未命中 git-cdn（Location: ${probe_loc:-无}；$probe_sig）"
                return 1 ;;
        esac
    elif [ "$probe_code" = "200" ] && grep -qi '^x-fallback-proxy: *1' "$probe_hdr" 2>/dev/null; then
        if grep -aq '# service=git-upload-pack' "$probe_body" 2>/dev/null; then
            path="gitsmart"
            echo "  - 链路探针：gitSmart fallback 200 + X-Fallback-Proxy: 1（$probe_sig）"
        else
            echo "❌ vllm clone 前置探针：200 + X-Fallback-Proxy: 1 但响应体不是 git-upload-pack 广告（$probe_url）"
            return 1
        fi
    else
        echo "❌ vllm clone 前置探针：github upload-pack 既非旧 302→git-cdn 也非 gitSmart fallback 200（HTTP=$probe_code；$probe_sig）"
        head -3 "$probe_err" 2>/dev/null | sed 's/^/    /'
        return 1
    fi
    # clone 带 GIT_TRACE_CURL（仅请求行/响应头，不落数据）：旧 302 链路看 stderr 的
    # redirecting→git-cdn；gitSmart 链路看 trace 里的 X-Fallback-Proxy 命中。
    # 剥掉客户端 insteadOf：容器层 CANN 镜像会把 github.com 重写到集群 git-cdn，
    # 直连会绕过 squid/fallback（trace 无 X-Fallback-Proxy）；与 parity clone 同法。
    if ! timeout 600 env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
        GIT_TRACE_CURL=1 GIT_TRACE_CURL_NO_DATA=1 GIT_TRACE_REDACT=1 \
        git clone --depth 1 -b "$ref" \
        https://github.com/vllm-project/vllm "$dir" 2>"$err"; then
        echo "❌ vllm clone 失败：$(head -c 200 "$err" | tr '\n' ' ')"
        return 1
    fi
    if [ "$path" = "gitcdn302" ]; then
        if ! grep -qi 'redirecting to .*git-cdn' "$err"; then
            echo "❌ vllm clone 未出现 302 → git-cdn 跳转（探针=302→git-cdn；clone 走了直连兜底或链路变化）"
            head -3 "$err" | sed 's/^/    /'
            return 1
        fi
        redirect=$(grep -i 'redirecting to' "$err" | head -1 | sed 's/.*redirecting to //')
    else
        fb_hits=$(grep -aic 'x-fallback-proxy: *1' "$err" 2>/dev/null || true)
        if [ "${fb_hits:-0}" -lt 1 ]; then
            echo "❌ vllm clone trace 未命中 X-Fallback-Proxy: 1（探针=gitSmart fallback 200；clone 可能直连 origin 或链路异常）"
            head -3 "$err" | sed 's/^/    /'
            return 1
        fi
        if grep -qi 'redirecting to .*git-cdn' "$err"; then
            echo "❌ vllm clone 出现 302 → git-cdn 跳转，与前置探针（gitSmart fallback 200）不一致"
            head -3 "$err" | sed 's/^/    /'
            return 1
        fi
        redirect="gitSmart fallback（trace X-Fallback-Proxy 命中 $fb_hits 次）"
    fi
    n=$(find "$dir" -type f -not -path '*/.git/*' | wc -l)
    [ "$n" -gt 100 ] || { echo "❌ vllm 工作区仅 $n 个文件，clone 不完整"; return 1; }
    echo "✅ vllm@$ref clone 完成：$n 个文件（$redirect）"
}

# ④ OBS 静态资产：CANN 安装包 + CI 覆盖率工件 + 代码扫描二进制（R18 镜像构建外网面）
#    OBS 域名不在重写规则内（META 规则11 官方源直通），流量经 squid MITM 打到 origin：
#    验 ① Range/HEAD 语义不被 MITM 破坏 ② 静态对象内容形态正确 ③ 负样本确实失败
OBS_CANN_URL="${OBS_CANN_URL:-https://ascend-repo.obs.cn-east-2.myhuaweicloud.com/CANN/CANN%209.1.0/Ascend-cann-toolkit_9.1.0_linux-ARCH.run}"
OBS_CANN_REFERER="${OBS_CANN_REFERER:-https://www.hiascend.com/}"
OBS_COV_JSON="${OBS_COV_JSON:-https://sglang-npu.obs.cn-southwest-2.myhuaweicloud.com/coverage/test_case_map.json}"
OBS_COV_TGZ="${OBS_COV_TGZ:-https://sglang-npu.obs.cn-southwest-2.myhuaweicloud.com/coverage/outputs.tar.gz}"
OBS_ELF_URL="${OBS_ELF_URL:-https://pytorch-package.obs.cn-north-4.myhuaweicloud.com/pta-codecheck/gitleaks}"
OBS_NEG_URL="${OBS_NEG_URL:-https://sglang-npu.obs.cn-southwest-2.myhuaweicloud.com/coverage/__squid_negative_sample__.json}"

ib-ascend-obs() {
    local bad=0 arch url out code t hdr magic b0 cl rc bin
    case "$PKG_ARCH" in amd64) arch="x86_64" ;; arm64) arch="aarch64" ;; *) arch="x86_64" ;; esac
    echo "--- myhuaweicloud OBS 静态资产（CANN .run / 覆盖率工件 / 代码扫描二进制）---"

    # ① CANN toolkit .run：vllm-ascend / CANN 镜像构建必装，脚本带 Referer 防盗链。
    #    Range 前 32 字节取 bash 魔数；HEAD 的 Content-Length 证明大对象元数据完整
    url="${OBS_CANN_URL/ARCH/$arch}"
    hdr="$RESULTS_DIR/obs-cann.hdr"; rm -f "$hdr" "$RESULTS_DIR/obs-cann.head"
    out=$(obs_curl -D "$hdr" --max-filesize 1048576 -H "Referer: $OBS_CANN_REFERER" \
          -r 0-31 -o "$RESULTS_DIR/obs-cann.head" -w '%{http_code} %{time_total}' "$url")
    code=${out%% *}; t=${out##* }
    printf '%s\t%s\t%s\n' "$url" "$code" "$t" >> "$PROBES"
    if [ "$code" = "404" ] && [ "$arch" != "x86_64" ]; then
        echo "⚠️ CANN $arch 安装包 URL 未命中（404，命名可能变更），跳过该架构子项"
    elif [ "$code" != "206" ]; then
        echo "❌ CANN .run Range 异常：http=$code（期望 206——MITM 下 Range 语义被破坏或防盗链拒绝）$url"
        bad=$((bad+1))
    elif [ "$(head -c 2 "$RESULTS_DIR/obs-cann.head" 2>/dev/null)" != "#!" ]; then
        echo "❌ CANN .run 前 32 字节不是 #!（内容错乱/错误页）：$(head -c 40 "$RESULTS_DIR/obs-cann.head" | tr -d '\0' | tr '\n' ' ')"
        bad=$((bad+1))
    else
        cl=$(obs_curl -sSI --max-time 60 -H "Referer: $OBS_CANN_REFERER" "$url" \
             | grep -ai '^content-length:' | tail -1 | tr -dc '0-9')
        printf 'obs-cann\t%s\t%s\tRange32=206 len=%s\n' "$url" "$t" "${cl:-N/A}" >> "$RESULTS_DIR/imagebuild-cache.tsv"
        if [ -n "$cl" ] && [ "$cl" -gt 100000000 ]; then
            echo "✅ CANN .run：Range 32B 魔数 #!，Content-Length $cl 字节（${t}s，经 ${PX:-直连}）"
        else
            echo "❌ CANN .run Content-Length 异常（${cl:-取不到}，期望 >100MB——大对象元数据被截断）"
            bad=$((bad+1))
        fi
    fi

    # ② CI 覆盖率索引 JSON（sglang-npu / vllm-ascend 工件通道，~20–25MB）：
    #    Range 首字节判 JSON 形态；X-Cache-Lookup/X-Cache/Via 只留档不判 HIT
    hdr="$RESULTS_DIR/obs-json.hdr"; rm -f "$hdr" "$RESULTS_DIR/obs-json.b0"
    out=$(obs_curl -D "$hdr" --max-filesize 1048576 -r 0-0 -o "$RESULTS_DIR/obs-json.b0" \
          -w '%{http_code} %{time_total}' "$OBS_COV_JSON")
    code=${out%% *}; t=${out##* }
    printf '%s\t%s\t%s\n' "$OBS_COV_JSON" "$code" "$t" >> "$PROBES"
    b0=$(cat "$RESULTS_DIR/obs-json.b0" 2>/dev/null)
    local xc
    xc=$(grep -aiE '^(x-cache-lookup|x-cache|via):' "$hdr" 2>/dev/null | tr -d '\r' | tr '\n' ' ' | cut -c1-200)
    if [[ "$code" = 2* ]] && { [ "$b0" = "{" ] || [ "$b0" = "[" ]; }; then
        printf 'obs-json\t%s\t%s\tfirst_byte=%s %s\n' "$OBS_COV_JSON" "$t" "$b0" "${xc:-无缓存头}" >> "$RESULTS_DIR/imagebuild-cache.tsv"
        echo "✅ 覆盖率 JSON 首字节 $b0（${t}s；缓存头留档：${xc:-无}）"
    else
        echo "❌ 覆盖率 JSON 形态异常：http=$code 首字节=[$b0]"
        bad=$((bad+1))
    fi

    # ③ 覆盖率打包工件 tar.gz：gzip 魔数；HEAVY=1 两遍全量 sha256（~16MB，
    #    同对象复拉 → 缓存内容完整性，判定口径对齐 ib-tarballs）
    out=$(obs_curl --max-filesize 1048576 -r 0-2 -o "$RESULTS_DIR/obs-tgz.b0" \
          -w '%{http_code} %{time_total}' "$OBS_COV_TGZ")
    code=${out%% *}; t=${out##* }
    printf '%s\t%s\t%s\n' "$OBS_COV_TGZ" "$code" "$t" >> "$PROBES"
    magic=$(od -An -tx1 -N3 "$RESULTS_DIR/obs-tgz.b0" 2>/dev/null | tr -d ' \n')
    if [[ "$code" = 2* ]] && [ "$magic" = "1f8b08" ]; then
        echo "✅ 覆盖率 tar.gz gzip 魔数 1f8b08（${t}s）"
    else
        echo "❌ 覆盖率 tar.gz 魔数异常：http=$code magic=${magic:-空}"
        bad=$((bad+1))
    fi
    if [ "$HEAVY" = "1" ]; then
        local f1="$RESULTS_DIR/obs-tgz.r1" f2="$RESULTS_DIR/obs-tgz.r2" c1 c2 h1 h2
        rm -f "$f1" "$f2"
        c1=$(obs_curl -o "$f1" -w '%{http_code}' "$OBS_COV_TGZ")
        c2=$(obs_curl -o "$f2" -w '%{http_code}' "$OBS_COV_TGZ")
        h1=$(sha256_of "$f1"); h2=$(sha256_of "$f2")
        if [[ "$c1" = 2* && "$c2" = 2* ]] && [ -s "$f1" ] && [ "$h1" = "$h2" ]; then
            printf 'obs-tgz\t%s\t%s\tr1/r2 sha256 一致\n' "$OBS_COV_TGZ" "$h1" >> "$RESULTS_DIR/imagebuild-cache.tsv"
            echo "✅ 覆盖率 tar.gz 两遍全量 sha256 一致（$h1）"
        else
            echo "❌ 覆盖率 tar.gz 两遍全量不一致（r1=$c1 r2=$c2 $h1 vs $h2）——缓存内容完整性存疑"
            bad=$((bad+1))
        fi
    else
        echo "⚠️ 覆盖率 tar.gz 全量 sha256 未做（HEAVY=0，仅验魔数）"
    fi

    # ④ gitleaks 单文件二进制：真实 CI 形态是 wget --no-check-certificate 拉取后直接执行
    if [ "$arch" != "x86_64" ]; then
        echo "⚠️ gitleaks 仅发布 x86_64 产物，$arch 跳过"
    else
        bin="$RESULTS_DIR/gitleaks"; rm -f "$bin"
        if have wget && ! wget_is_busybox; then
            wget -q --no-check-certificate --timeout=120 -O "$bin" "$OBS_ELF_URL" 2>"$RESULTS_DIR/obs-elf.err"
            rc=$?
        else
            obs_curl -o "$bin" "$OBS_ELF_URL" 2>"$RESULTS_DIR/obs-elf.err"
            rc=$?
        fi
        magic=$(od -An -tx1 -N4 "$bin" 2>/dev/null | tr -d ' \n')
        if [ "$rc" -ne 0 ]; then
            echo "❌ gitleaks 下载失败（rc=$rc）：$(head -c 160 "$RESULTS_DIR/obs-elf.err" | tr '\n' ' ')"
            bad=$((bad+1))
        elif [ "$magic" != "7f454c46" ]; then
            echo "❌ gitleaks 不是 ELF（magic=${magic:-空}，可能是 OBS 错误页）"
            bad=$((bad+1))
        else
            chmod +x "$bin"
            out=$("$bin" version 2>&1 | head -1)
            if [ -n "$out" ]; then
                echo "✅ gitleaks ELF 可执行：$out（$(wc -c < "$bin") 字节）"
            else
                echo "❌ gitleaks ELF 完整但无法执行（架构/依赖不匹配）"
                bad=$((bad+1))
            fi
        fi
    fi

    # ⑤ 负样本（R3/F6）：不存在的 key 必须 403/404，证明上面的 2xx 判定不是恒真
    out=$(obs_curl --max-filesize 1048576 -o /dev/null -w '%{http_code} %{time_total}' "$OBS_NEG_URL")
    code=${out%% *}; t=${out##* }
    printf '%s\t%s\t%s\n' "$OBS_NEG_URL" "$code" "$t" >> "$PROBES"
    if [ "$code" = "403" ] || [ "$code" = "404" ]; then
        echo "✅ 负样本：不存在 key 返回 $code（判定方法有效）"
    else
        echo "❌ 负样本：不存在 key 返回 $code（期望 403/404——2xx 判定可能恒真）"
        bad=$((bad+1))
    fi

    [ "$bad" -eq 0 ] || return 1
    echo "⚠️ X-Cache-Lookup/X-Cache/Via 仅留档（imagebuild-cache.tsv），OBS 静态对象 HIT/MISS 不判结论"
    return 0
}

# =============================================================================
# gitcode 组阶段（smart git proxy 缓存验证，R21）
#   前提：pod postStart 往 /root/.gitconfig 追加
#     [url "http://smart-git-proxy-service.smart-git-proxy.svc.cluster.local:8080/gitcode.com/"]
#         insteadOf = https://gitcode.com/
#   该 service 属 .svc.cluster.local（在 NO_PROXY 内）→ 直连绕开 squid，
#   缓存由 smart git proxy 自己负责。本组只回答三个问题：
#     ① 重写是否生效（git ls-remote --get-url 展开后是否指向 proxy）
#     ② 拉取是否真的走 proxy（GIT_TRACE_CURL 里的 Host/请求行）
#     ③ 重复拉取是否命中缓存（二遍耗时 / 缓存响应头）
#   注意：本组流量【不应】经过 squid，故不跑 meta-trace。
# =============================================================================
GITCODE_REPO="${GITCODE_REPO:-https://gitcode.com/cann/catlass.git}"
# 缓存后端基址。两种注入形态：
#   gy-005  smart-git-proxy：http://smart-git-proxy-service.smart-git-proxy.svc.cluster.local:8080/gitcode.com/
#   gy-006  等生产集群 git-cdn-gitcode：http://git-cdn-service.git-cdn-gitcode.svc.cluster.local:8000/
# 重写后 URL 只差"是否带 /gitcode.com 前缀段"，故本组统一从展开结果反推基址，
# 不硬编码前缀段（GITCODE_PROXY 只作为期望值断言）。
GITCODE_PROXY="${GITCODE_PROXY:-http://smart-git-proxy-service.smart-git-proxy.svc.cluster.local:8080}"
GITCODE_STRICT="${GITCODE_STRICT:-0}"   # 1=重写缺失/无缓存收益时判红（定向验证用）
GITCODE_DIRECT="${GITCODE_DIRECT:-0}"   # 1=跳过 insteadOf 断言，直接打 GITCODE_PROXY（验后端服务本身）
# clone 形态，决定能否进后端 pack 缓存：
#   full    = --single-branch（不带 depth）→ git-cdn/smart-git-proxy 的 can_be_cached() 才放行
#   shallow = --depth 1 → git-cdn 默认 PACK_CACHE_DEPTH=false，带 depth 的请求直接不缓存，
#             只能验"能拉下来"，不能验"二次命中"，故该形态下缓存断言记 SKIP 而非红。
GITCODE_CLONE_MODE="${GITCODE_CLONE_MODE:-full}"
# LFS 验证目标仓库。空=沿用 GITCODE_REPO，克隆后按 .gitattributes 是否含 filter=lfs 自动判定；
# 目标仓库不含 LFS 时记 SKIP，可指向真实 LFS 仓库（如模型/权重仓库）再验。
GITCODE_LFS_REPO="${GITCODE_LFS_REPO:-}"

_gitcode_repo_path() { printf '%s' "${GITCODE_REPO#*gitcode.com}"; }   # /cann/catlass.git
_gitcode_proxied_url() { git ls-remote --get-url "$GITCODE_REPO" 2>/dev/null; }
_gitcode_norm() { printf '%s' "${1%/}"; }
# 本次实际访问的起点：direct 用 GITCODE_PROXY；否则从 insteadOf 展开结果剥掉仓库路径
_gitcode_base() {
    local u path origin
    if [ "$GITCODE_DIRECT" = "1" ]; then _gitcode_norm "$GITCODE_PROXY"; return 0; fi
    u=$(_gitcode_proxied_url); path=$(_gitcode_repo_path)
    case "$u" in
        *"$path")
            u=$(_gitcode_norm "${u%"$path"}")
            # 展开后仍指向 gitcode.com 本体 = 未重写，不能拿它当缓存后端去探测
            origin=$(_gitcode_norm "${GITCODE_REPO%"$path"}")
            [ "$u" = "$origin" ] && return 1
            printf '%s' "$u"
            ;;
        *) return 1 ;;
    esac
}

gitcode-config() {
    echo "--- 全局 insteadOf 重写 ---"
    git config --global --get-regexp '^url\..*\.insteadof$' || echo "(无 insteadOf 配置)"
    local u base
    u=$(_gitcode_proxied_url)
    echo "URL 展开: $GITCODE_REPO → ${u:-<空>}"
    if [ "$GITCODE_DIRECT" = "1" ]; then
        echo "ℹ️ GITCODE_DIRECT=1：跳过 insteadOf 断言，直连 $(_gitcode_base)（验缓存后端服务本身）"
        return 0
    fi
    base=$(_gitcode_base) || base=""
    echo "重写起点: ${base:-<未解析>}（期望 $(_gitcode_norm "$GITCODE_PROXY")）"
    if [ "$base" = "$(_gitcode_norm "$GITCODE_PROXY")" ]; then
        echo "✅ gitcode.com 已重写到缓存后端 $base"
        return 0
    fi
    echo "⚠️ 未重写到 $(_gitcode_norm "$GITCODE_PROXY")（postStart 未生效 / 该 runner 未注入）"
    echo "   已知后端基址: smart-git-proxy(gitcode.com/) | git-cdn-gitcode"
    [ -n "$base" ] && echo "   本次实际: $base —— 若不是所选后端，用 -f gitcode_backend=<后端> 重跑"
    if [ "$GITCODE_STRICT" = "1" ]; then echo "❌ GITCODE_STRICT=1，判失败"; return 1; fi
    return 2
}

gitcode-refs-probe() {
    local base path url i hdrs out code t
    path=$(_gitcode_repo_path)                 # /cann/catlass.git
    base=$(_gitcode_base) || { echo "⚠️ 无法解析缓存后端基址（见 gitcode-config）"; return 2; }
    url="${base}${path}/info/refs?service=git-upload-pack"
    echo "探测端点: $url"
    for i in 1 2; do
        hdrs="$RESULTS_DIR/gitcode-refs-$i.headers"
        # UA 必须是 git：git-cdn 的 redirect_browsers() 把不含 "git" 的客户端
        # （curl/wget 等）308 跳回上游，只有 UA 含 git 才走缓存逻辑。
        if ! out=$(curl -sS -A 'git/2.43.0' -o "$RESULTS_DIR/gitcode-refs-$i.bin" -D "$hdrs" \
                       -w '%{http_code} %{time_total}' --max-time 30 "$url" 2>/dev/null); then
            echo "⚠️ smart git proxy 不可达（$url）"
            [ "$GITCODE_STRICT" = "1" ] && return 1
            return 2
        fi
        code=${out%% *}; t=${out##* }
        printf '%s\t%s\t%s\n' "$url" "$code" "$t" >> "$PROBES"
        echo "第 ${i} 次: http=$code time=${t}s"
        grep -iE '^(cache-status|x-cache|x-cache-status|age|via|server):' "$hdrs" 2>/dev/null \
            | tr -d '\r' | sed 's/^/    | /' || true
    done
    [ "$code" = "200" ] || { echo "❌ info/refs 非 200（$code）"; return 1; }
    if grep -q 'git-upload-pack' "$RESULTS_DIR/gitcode-refs-2.bin"; then
        echo "✅ refs 广告正常（smart HTTP，含 git-upload-pack）"
    elif [ -s "$RESULTS_DIR/gitcode-refs-2.bin" ]; then
        echo "✅ refs 响应非空（dumb HTTP 形态，无 service 广告）"
    else
        echo "❌ refs 响应为空，端点不是 git 服务"
        return 1
    fi
}

gitcode-clone-hitmiss() {
    local base url d1 d2 s e t1 t2 host hit="" args
    base=$(_gitcode_base) || { echo "⚠️ 无法解析缓存后端基址，跳过 clone（见 gitcode-config）"; return 2; }
    url="${base}$(_gitcode_repo_path)"
    host="${base#*://}"; host="${host%%/*}"
    case "$GITCODE_CLONE_MODE" in
        full)    args=("--single-branch") ;;              # 不带 depth → 可进 pack 缓存
        shallow) args=("--depth" "1" "--single-branch") ;; # 带 depth → 后端默认不缓存
        *) echo "❌ 未知 GITCODE_CLONE_MODE=$GITCODE_CLONE_MODE（可选 full|shallow）"; return 1 ;;
    esac
    echo "clone 目标: $url（对端 $host，形态 $GITCODE_CLONE_MODE）"
    d1="$RESULTS_DIR/gitcode-clone-1"; d2="$RESULTS_DIR/gitcode-clone-2"
    rm -rf "$d1" "$d2"

    s=$(date +%s%3N)
    if ! GIT_TERMINAL_PROMPT=0 GIT_TRACE_CURL=1 \
            git clone "${args[@]}" -q "$url" "$d1" \
            2>"$RESULTS_DIR/gitcode-clone-1.trace"; then
        echo "❌ 第 1 次 clone 失败（重写后不可拉取）"
        tail -n 8 "$RESULTS_DIR/gitcode-clone-1.trace" | sed 's/^/    | /'
        return 1
    fi
    e=$(date +%s%3N); t1=$((e-s))

    s=$(date +%s%3N)
    if ! GIT_TERMINAL_PROMPT=0 GIT_TRACE_CURL=1 \
            git clone "${args[@]}" -q "$url" "$d2" \
            2>"$RESULTS_DIR/gitcode-clone-2.trace"; then
        echo "❌ 第 2 次 clone 失败"
        tail -n 8 "$RESULTS_DIR/gitcode-clone-2.trace" | sed 's/^/    | /'
        return 1
    fi
    e=$(date +%s%3N); t2=$((e-s))

    echo "耗时: 第1次 ${t1}ms / 第2次 ${t2}ms"
    if grep -q "$host" "$RESULTS_DIR/gitcode-clone-1.trace"; then
        echo "✅ clone 实际经过缓存后端（trace 含 $host）"
    else
        echo "❌ clone 未经过缓存后端（trace 无 $host）——insteadOf 未生效"
        return 1
    fi

    # 带 depth 的请求在 git-cdn 后端不进 pack 缓存（can_be_cached() 要求 no-depth），
    # 此时"二次无收益"是设计行为而非故障，记 SKIP，避免假红。
    if [ "$GITCODE_CLONE_MODE" = "shallow" ]; then
        rm -rf "$d1" "$d2"
        echo "⚠️ shallow 形态（--depth 1）：后端默认 PACK_CACHE_DEPTH=false，pack 缓存不适用，缓存断言记 SKIP"
        echo "ℹ️ 要验缓存收益请用 GITCODE_CLONE_MODE=full（默认）或后端开启 PACK_CACHE_DEPTH"
        return 2
    fi

    grep -qiE '^< (cache-status:.*hit|x-cache: *hit|x-cache-status: *hit|age: *[1-9])' \
        "$RESULTS_DIR/gitcode-clone-2.trace" && hit="header"

    # trace 只留请求行/主机/缓存头证据：原始 GIT_TRACE_CURL 单文件 40MB+，
    # 上传 artifact 又慢又没价值（证据行已足够定位是否走后端/是否命中）。
    for f in "$RESULTS_DIR/gitcode-clone-1.trace" "$RESULTS_DIR/gitcode-clone-2.trace"; do
        [ -f "$f" ] && grep -aE '^< (cache-status|x-cache|age|HTTP)|^> (Host|GET|POST)' "$f" > "$f.small" && mv "$f.small" "$f"
    done

    rm -rf "$d1" "$d2"
    if [ -n "$hit" ]; then
        echo "✅ 第 2 次响应头带缓存命中标记 → 后端已缓存该仓库"
        return 0
    fi
    if [ "$t1" -gt 0 ] && [ "$t2" -le $((t1 * 70 / 100)) ]; then
        echo "✅ 第 2 次耗时下降 $((100 - t2 * 100 / t1))% → 命中后端 pack 缓存"
        return 0
    fi
    if [ "$t1" -le 5000 ] && [ "$t2" -le 5000 ]; then
        echo "✅ 两遍均 ≤5s（缓存已预热，无冷缓存对照）"
        return 0
    fi
    # 口径：本组硬判据是「insteadOf 生效、clone 真的走后端」（上方 trace 断言）。
    # 耗时不建硬判据——冷集群首跑必然无收益（第一遍才写缓存），且 git-cdn 的
    # pack 缓存对 --single-branch/协议差异有边界，判红只会制造假红。
    echo "⚠️ 第 2 次未见缓存收益（t1=${t1}ms t2=${t2}ms）——冷缓存首跑或后端未缓存，仅留档"
    return 2
}

# LFS 验证：git-cdn 会拦 info/lfs/objects/batch 并把 objects href 改写指向自己
# （git_cdn.py:260/322 + lfs_cache_manager.py），故这里验三件事：
#   ① git lfs 可用、HEAD 确有 LFS 跟踪文件（否则 SKIP，不判红）
#   ② 两次独立 clone 各拉同一个 LFS 对象，均成功且字节数一致（有界，不拉全仓）
#   ③ LFS batch endpoint 指向缓存后端主机（batch 被拦截）
#   ④ 【决定性】对象实际下载域必须也是缓存后端——gitcode 的 download href 常指向
#      lfs-cdn.gitcode.com，二者不是同一地址；只验 ③ 会把"绕过缓存"误判成命中
gitcode-lfs() {
    local base repo path url host d1 d2 ep t1 t2 s e n obj sz1 sz2 oid obj_url ohost obj_via_cache
    base=$(_gitcode_base) || { echo "⚠️ 无法解析缓存后端基址，跳过 LFS（见 gitcode-config）"; return 2; }
    repo="${GITCODE_LFS_REPO:-$GITCODE_REPO}"
    path="${repo#*gitcode.com}"
    url="${base}${path}"
    host="${base#*://}"; host="${host%%/*}"
    echo "LFS 目标: $url（对端 $host）"

    if ! command -v git-lfs >/dev/null 2>&1; then
        echo "⚠️ 容器内无 git-lfs，尝试安装"
        if ! (apt-get install -y -q git-lfs >/dev/null 2>&1 || apt-get update -q >/dev/null 2>&1 && apt-get install -y -q git-lfs >/dev/null 2>&1); then
            echo "⚠️ git-lfs 安装失败，LFS 用例记 SKIP"
            return 2
        fi
    fi
    git lfs version 2>/dev/null | sed 's/^/    | /' || true

    d1="$RESULTS_DIR/gitcode-lfs-1"; d2="$RESULTS_DIR/gitcode-lfs-2"
    rm -rf "$d1" "$d2"
    export GIT_LFS_SKIP_SMUDGE=1
    # LFS 仓库（如 Ascend/pytorch，LFS 体量 GB 级）历史与对象都大：clone 用
    # --depth 1 只取 HEAD 的指针，真正的对象下载由下面的 git lfs pull 有界执行。
    if ! GIT_TERMINAL_PROMPT=0 git_to "$GIT_OP_TIMEOUT" git clone --depth 1 --single-branch -q "$url" "$d1" 2>"$RESULTS_DIR/gitcode-lfs-1.trace"; then
        echo "❌ LFS 用例 clone 失败"
        tail -n 8 "$RESULTS_DIR/gitcode-lfs-1.trace" | sed 's/^/    | /'
        return 1
    fi
    # 用 ls-files 判定"HEAD 是否真有 LFS 跟踪文件"（.gitattributes 可能散在
    # 子目录、也可能只存在于历史），比只 grep 根 .gitattributes 准确。
    n=$(cd "$d1" && git lfs ls-files 2>/dev/null | wc -l)
    obj=$(cd "$d1" && git lfs ls-files -n 2>/dev/null | head -1)
    if [ -z "$obj" ]; then
        echo "⚠️ $repo 在 HEAD 没有 LFS 跟踪文件（git lfs ls-files 为空）→ SKIP"
        rm -rf "$d1"
        return 2
    fi
    echo "✅ HEAD 含 LFS 文件 $n 个；取首个对象做有界验证: $obj"

    ep=$(cd "$d1" && git lfs env 2>/dev/null | sed -n 's/^Endpoint=\(.*\) (.*/\1/p' | head -1)
    echo "LFS endpoint: ${ep:-<未解析>}"
    if [ -n "$ep" ] && [ "${ep#*://}" != "${ep}" ]; then
        case "${ep#*://}" in
            "$host"*) echo "✅ LFS endpoint 指向缓存后端 $host（batch 已被拦截改写）" ;;
            *) echo "❌ LFS endpoint 未指向缓存后端（${ep}）——batch 未改写，LFS 流量绕去上游"
               [ "$GITCODE_STRICT" = "1" ] && return 1 ;;
        esac
    else
        echo "⚠️ 无法解析 LFS endpoint，仅留档"
    fi

    # 只拉这一个对象（不拉全仓 GB 级 LFS），两次独立 clone 各拉一次；
    # GIT_CURL_VERBOSE 是为了取对象实际下载域（见下方断言）。
    s=$(date +%s%3N)
    if ! (cd "$d1" && GIT_TERMINAL_PROMPT=0 GIT_CURL_VERBOSE=1 git_to "$GIT_BIG_TIMEOUT" git lfs pull --include="$obj" >"$RESULTS_DIR/gitcode-lfs-pull-1.log" 2>&1); then
        echo "❌ 第 1 次 git lfs pull 失败"
        tail -n 8 "$RESULTS_DIR/gitcode-lfs-pull-1.log" | sed 's/^/    | /'
        return 1
    fi
    e=$(date +%s%3N); t1=$((e-s))
    if head -c 64 "$d1/$obj" 2>/dev/null | grep -q 'version https://git-lfs'; then
        echo "❌ $obj 仍是 LFS pointer，对象未真正下载"
        return 1
    fi
    sz1=$(stat -c%s "$d1/$obj" 2>/dev/null || echo 0)

    # 关键取证：batch 的 endpoint 与对象下载用的是两个地址（actions.download.href），
    # gitcode 的 href 若指向 lfs-cdn.gitcode.com（独立存储域），git-cdn 的
    # hook_lfs_batch（href.replace(upstream, base_url)）就匹配不到 → 对象直连
    # 上游存储，绕开缓存后端，此时"耗时下降"与缓存无关。
    oid=$(cd "$d1" && git show HEAD:"$obj" 2>/dev/null | sed -n 's/^oid sha256://p' | head -1)
    # 对象 URL 的 oid 是分段路径（objects/ae/6b/2603...），不是连续串，
    # 所以按 "objects/<2>/<2>/<hex>" 形态匹配，不能拿整串 oid 去 grep。
    obj_url=$(grep -aoE 'https?://[^ ]*/(lfs-objects|info/lfs/objects)/[0-9a-f]{2}/[0-9a-f]{2}/[0-9a-f]+' \
                  "$RESULTS_DIR/gitcode-lfs-pull-1.log" 2>/dev/null | head -1)
    if [ -n "$obj_url" ]; then
        ohost="${obj_url#*://}"; ohost="${ohost%%/*}"
        echo "对象下载 URL: $obj_url"
        if [ "$ohost" = "$host" ]; then
            echo "✅ LFS 对象下载经过缓存后端 $host"
            obj_via_cache=1
        else
            # 已知缺口（2026-10-23 取证）：gitcode 的 batch href 指向
            # lfs-cdn.gitcode.com，git-cdn 的 hook_lfs_batch 只改写 upstream
            # 前缀匹配的 href，改不到这个独立存储域 → 对象直连上游存储。
            # 记 ⚠️ 不阻断（rollout 验证关注重写本身），缺口单独修。
            echo "⚠️ LFS 对象下载绕过缓存后端（实际下载域 $ohost，期望 $host）——batch 已改写但 href 未改写，git-cdn LFS 缓存不生效（已知缺口）"
            obj_via_cache=0
        fi
    else
        echo "⚠️ 未能从 pull 日志解析对象下载 URL（oid=${oid:-<未取到>}），仅留档"
    fi

    if ! GIT_TERMINAL_PROMPT=0 git_to "$GIT_OP_TIMEOUT" git clone --depth 1 --single-branch -q "$url" "$d2" 2>"$RESULTS_DIR/gitcode-lfs-2.trace"; then
        echo "❌ 第 2 次 LFS clone 失败"
        return 1
    fi
    s=$(date +%s%3N)
    if ! (cd "$d2" && GIT_TERMINAL_PROMPT=0 git_to "$GIT_BIG_TIMEOUT" git lfs pull --include="$obj" >"$RESULTS_DIR/gitcode-lfs-pull-2.log" 2>&1); then
        echo "❌ 第 2 次 git lfs pull 失败"
        tail -n 8 "$RESULTS_DIR/gitcode-lfs-pull-2.log" | sed 's/^/    | /'
        return 1
    fi
    e=$(date +%s%3N); t2=$((e-s))
    sz2=$(stat -c%s "$d2/$obj" 2>/dev/null || echo 0)

    rm -rf "$d1" "$d2"
    echo "LFS 对象 $obj 大小: ${sz1}B / ${sz2}B；pull 耗时: 第1次 ${t1}ms / 第2次 ${t2}ms"
    [ "$sz1" -gt 0 ] && [ "$sz1" = "$sz2" ] || { echo "❌ 两次下载的对象大小不一致（${sz1} vs ${sz2}）"; return 1; }
    echo "✅ 两次独立 clone 的 LFS 对象下载均成功且大小一致（${sz1}B）"
    if [ "${obj_via_cache:-0}" != 1 ]; then
        echo "⚠️ 对象未经缓存后端，耗时差（${t1}ms → ${t2}ms）只反映上游/网络，不作为缓存命中证据"
    elif [ "$t1" -gt 0 ] && [ "$t2" -le $((t1 * 70 / 100)) ]; then
        echo "✅ 第 2 次 LFS pull 耗时下降 $((100 - t2 * 100 / t1))% → LFS 对象命中缓存"
    else
        echo "⚠️ 第 2 次 LFS pull 未见明显耗时下降（${t1}ms → ${t2}ms），仅留档"
    fi
    return 0
}

# =============================================================================
# 主流程
# =============================================================================
log "== test-squid run-suite mode=$MODE =="

if [ "$MODE" = "function" ]; then
    run_timed env-snapshot   "$LAYER" env-snapshot
    run_timed meta-trace     "$LAYER" meta-trace
    run_timed basic-proxy    "$LAYER" basic-proxy
    [ "$LAYER" = "container" ] && run_timed ca-trust "$LAYER" ca-trust
    run_timed cache-hitmiss  "$LAYER" cache-hitmiss
    run_timed integrity      "$LAYER" integrity
    run_timed failure-face   "$LAYER" failure-face
elif [ "$MODE" = "concurrency" ]; then
    run_timed env-snapshot     "$LAYER" env-snapshot
    run_timed conc-same-object "$LAYER" conc-same-object
    run_timed conc-distinct    "$LAYER" conc-distinct
    run_timed conc-mixed       "$LAYER" conc-mixed
elif [ "$MODE" = "vllm" ]; then
    run_timed env-snapshot       "$LAYER" env-snapshot
    run_timed meta-trace         "$LAYER" meta-trace
    run_timed vllm-model-pull    "$LAYER" vllm-model-pull
    run_timed vllm-api-stream    "$LAYER" vllm-api-stream
elif [ "$MODE" = "parity" ]; then
    run_timed env-snapshot   "$LAYER" env-snapshot
    run_timed meta-trace     "$LAYER" meta-trace
    run_timed rewrite-parity "$LAYER" rewrite-parity
elif [ "$MODE" = "fallback" ]; then
    # W8：squid.fallbackProxy（ascend-ci-deployment PR #3499，chart 0.1.46）
    # fallback 输入进同 Pod nginx sidecar（X-Fallback-Proxy: 1）：
    #   1) download.pytorch.org/whl/cpu；2) mirror.sjtu.edu.cn 的 /pytorch-wheels/
    #      与 /pypi-packages/；3) mirrors.huaweicloud.com 的 /repository/pypi/{simple,packages}/
    #      仅 4-input 集群（hk-001 等，fallbackProxy.mirrorsHuaweicloudPypi.enabled=true）
    #      启用（沿用旧 3-input / 4-input 口径，见 A4）。
    # rust/crates 已于 2026-12-29 移出 fallback（国内回 helper、hk 直连），A 阶段删除
    # 原 A3 断言、保留编号空缺；A4 按第 4 input 自适（3-input 负向 / 4-input 正向）不变。
    # A 客户端路径（200/206 + fallback 头 + 内容归一化）在 fallback-paths；B 每条上游
    # tier 可达性（rust/crates 仅作直连可达性参考）在 fallback-tiers。非 fallback 策略两
    # phase 均 exit 2 → run_timed 记 SKIP（不判红），避免 rewrite/direct 集群误红。
    run_timed env-snapshot      "$LAYER" env-snapshot
    run_timed meta-trace        "$LAYER" meta-trace
    run_timed fallback-paths    "$LAYER" fallback-paths
    run_timed fallback-tiers    "$LAYER" fallback-tiers
elif [ "$MODE" = "git-smart" ]; then
    # W9：squid.fallbackProxy.gitSmart（ascend-ci-deployment PR #3638，chart 0.1.48）
    # 仅 gy-006 / hk-001 启用（gitSmart github/gitcode 双开关，两集群都开）；
    # github/gitcode/atomgit 的 clone/fetch（upload-pack）经
    # fallback peer → 同 Pod nginx → git-cdn，响应带 X-Fallback-Proxy: 1、不再 302、
    # Authorization 透传；push（receive-pack）与 LFS 直连 origin。
    # 正向在 git-smart-paths（三 host GET + 真实 git ls-remote/浅克隆 + Authorization），
    # 负向/边界在 git-smart-bounds（receive-pack/LFS 无 fallback 头/无 git-cdn 302 +
    # raw/archive 非回归）；写操作在 git-smart-write（GitCode 临时仓带凭据 push/LFS，
    # 需 secret CQ_GITCODE_TOKEN + GIT_SMART_WRITE=1，否则 SKIP）。
    # 注意：gy-006 runner 模板清理随 PR #3638 尚未同步（ArgoCD 管理），paths/write 阶段
    # 会先在真实 runner gitconfig 上移除三 host → git-cdn 的 insteadOf（备份到 artifact）
    # 以模拟模板清理后的真实客户端配置，之后所有 git 操作均走真实配置 + squid。
    # 非 gitSmart 集群三 phase 均 exit 2 → SKIP，避免误红。
    run_timed env-snapshot      "$LAYER" env-snapshot
    run_timed meta-trace        "$LAYER" meta-trace
    run_timed git-smart-paths   "$LAYER" git-smart-paths
    run_timed git-smart-bounds  "$LAYER" git-smart-bounds
    run_timed git-smart-write   "$LAYER" git-smart-write
elif [ "$MODE" = "upstream" ]; then
    # R17：上游通道健康（runner 层 only——gh-proxy 是 runner 环境关心的事；
    # Actions 构件通道已入 NO_PROXY 直连，不测不过 squid 的流量）
    run_timed env-snapshot      "$LAYER" env-snapshot
    run_timed meta-trace        "$LAYER" meta-trace
    run_timed ghproxy-health    "$LAYER" ghproxy-health
    run_timed slow-upstream     "$LAYER" slow-upstream
elif [ "$MODE" = "imagebuild" ]; then
    # 镜像构建外网流量面复刻（runner/容器两层；vllm-ascend Image Build and Push 的
    # gitcode.com + GIT_PROXY github 通道——cache-service 集群内直连不测）
    run_timed env-snapshot      "$LAYER" env-snapshot
    run_timed meta-trace        "$LAYER" meta-trace
    run_timed ib-catlass        "$LAYER" ib-catlass
    run_timed ib-tarballs       "$LAYER" ib-tarballs
    run_timed ib-vllm-clone     "$LAYER" ib-vllm-clone
    run_timed ib-ascend-obs     "$LAYER" ib-ascend-obs
elif [ "$MODE" = "cabundle" ]; then
    # no_proxy 直连 × CA 注入变量组矩阵（runner/容器两层）：
    # CA 形态取证 + no_proxy 生效性 + 排他/union/追加三语义工具的直连/MITM 双路径
    run_timed env-snapshot      "$LAYER" env-snapshot
    run_timed meta-trace        "$LAYER" meta-trace
    run_timed cabundle-matrix   "$LAYER" bash "$SCRIPT_DIR/no-proxy-ca-test.sh"
elif [ "$MODE" = "tools" ]; then
    # pip --user 装的 CLI（uv/modelscope 等）落 ~/.local/bin，极简镜像 PATH 默认不含
    export PATH="$HOME/.local/bin:$PATH"
    run_timed env-snapshot      "$LAYER" env-snapshot
    run_timed meta-trace        "$LAYER" meta-trace
    run_timed tool-pip          "$LAYER" tool-pip
    run_timed tool-apt          "$LAYER" tool-apt
    run_timed tool-npm          "$LAYER" tool-npm
    run_timed tool-pnpm         "$LAYER" tool-pnpm
    run_timed tool-uv           "$LAYER" tool-uv
    run_timed tool-torch        "$LAYER" tool-torch
    run_timed tool-goproxy      "$LAYER" tool-goproxy
    run_timed tool-wget         "$LAYER" tool-wget
    run_timed tool-gitlfs       "$LAYER" tool-gitlfs
    run_timed tool-modelscope   "$LAYER" tool-modelscope
    run_timed tool-hf           "$LAYER" tool-hf
    run_timed tool-git          "$LAYER" tool-git
    if [ "${HEAVY:-0}" = "1" ]; then
        run_timed tool-rustup    "$LAYER" tool-rustup
        run_timed tool-conda     "$LAYER" tool-conda
        run_timed tool-conda-verl "$LAYER" tool-conda-verl
        run_timed tool-cmake     "$LAYER" tool-cmake
        run_timed tool-bazel     "$LAYER" tool-bazel
        run_timed tool-precommit "$LAYER" tool-precommit
    fi
elif [ "$MODE" = "pkg" ]; then
    # dnf/yum 包管理链路（openEuler 24.03 容器层；RHEL 系 CA 信任路径：
    # 注入脚本走 /etc/pki/ca-trust/source/anchors + update-ca-trust）
    run_timed env-snapshot      "$LAYER" env-snapshot
    run_timed meta-trace        "$LAYER" meta-trace
    [ "$LAYER" = "container" ] && run_timed ca-trust "$LAYER" ca-trust
    run_timed pkg-dnf           "$LAYER" pkg-dnf
    run_timed pkg-yum           "$LAYER" pkg-yum
elif [ "$MODE" = "gitcode" ]; then
    # R21：gitcode.com → smart git proxy 的 insteadOf 重写 + 缓存命中验证
    # （流量走 .svc.cluster.local 直连，不经过 squid，故不跑 meta-trace）
    run_timed env-snapshot          "$LAYER" env-snapshot
    run_timed gitcode-config        "$LAYER" gitcode-config
    run_timed gitcode-refs-probe    "$LAYER" gitcode-refs-probe
    run_timed gitcode-clone-hitmiss "$LAYER" gitcode-clone-hitmiss
    run_timed gitcode-lfs           "$LAYER" gitcode-lfs
elif [ "$MODE" = "stale-index" ]; then
    # R15 回归守卫（2026-10-29 取证）：源站索引页带 Cache-Control: max-age=1296000
    # （15 天），squid 兜底 refresh_pattern 无 override-expire → 镜像重新生成索引
    # 后仍长期供旧页，pip 报 No matching distribution（18:32:58 事故形态）。
    # 阶段：mock 机制证据（不判红）+ 真实域索引页是否被缓存（主判定）
    # + 真实索引页 squid×源站直连清单对照（test-squid/repro-stale-index.sh；runner 层 only）
    run_timed env-snapshot            "$LAYER" env-snapshot
    run_timed meta-trace              "$LAYER" meta-trace
    run_timed stale-index-mechanism   "$LAYER" env RESULTS="$RESULTS_DIR/stale-index" bash "$SCRIPT_DIR/repro-stale-index.sh" mock
    run_timed stale-index-cacheability "$LAYER" env RESULTS="$RESULTS_DIR/stale-index" bash "$SCRIPT_DIR/repro-stale-index.sh" cacheability
    run_timed stale-index-origin-parity "$LAYER" env RESULTS="$RESULTS_DIR/stale-index" bash "$SCRIPT_DIR/repro-stale-index.sh" parity
elif [ "$MODE" = "pip-metadata" ]; then
    # R22 回归守卫（2026-10-31 取证）：CDN 按 Accept-Encoding 压缩但不发 Vary，
    # squid 存储副本无 Vary 键 → 首个请求者编码定型共享（reply_header_replace 只改
    # 客户端响应头，不影响存储副本与缓存键）；pip metadata 只收 identity 且不解码，
    # 拿到 gzip 变体后 sha256 必挂。修复为 cache deny (whl|tar.gz|zip).metadata。
    # 阶段：mock 机制+判定（deny 生效 / identity 不被毒化 / .whl 仍可 HIT）
    # + 真实域 metadata 不缓存与内容完整 + 真实 pip 解析（runner 层 only）
    run_timed env-snapshot        "$LAYER" env-snapshot
    run_timed meta-trace          "$LAYER" meta-trace
    run_timed pip-metadata-mock   "$LAYER" env RESULTS="$RESULTS_DIR/pip-metadata" bash "$SCRIPT_DIR/repro-pip-metadata.sh" mock
    run_timed pip-metadata-real   "$LAYER" env RESULTS="$RESULTS_DIR/pip-metadata" bash "$SCRIPT_DIR/repro-pip-metadata.sh" real
    run_timed pip-metadata-client "$LAYER" env RESULTS="$RESULTS_DIR/pip-metadata" bash "$SCRIPT_DIR/repro-pip-metadata.sh" pip
elif [ "$MODE" = "apt-byhash" ]; then
    # R24 回归守卫（PR #2746，chart 0.1.31）：by-hash 是内容寻址的不可变索引，
    # 却被 mutable_meta_with_by_hash 的 cache deny 一并拒缓存 → apt-get update
    # 每次全量回源（cn12-001 单副本 81min / 592 请求 / 560 MISS / 1.8 GiB）。
    # 阶段：① by-hash 不可变性（内容寻址契约：源站两遍 + 304 条件请求 +
    # 跨镜像一致 + 索引本体绑定，任一 sha256 不符即红）② by-hash 对象必须可缓存
    # （HIT）③ 同 dists 下非 by-hash 可变索引仍不得缓存（负样本，repro-apt-byhash.sh）
    run_timed env-snapshot        "$LAYER" env-snapshot
    run_timed meta-trace          "$LAYER" meta-trace
    run_timed apt-byhash-immut    "$LAYER" env RESULTS="$RESULTS_DIR/apt-byhash" bash "$SCRIPT_DIR/repro-apt-byhash.sh" immutable
    run_timed apt-byhash-hit      "$LAYER" env RESULTS="$RESULTS_DIR/apt-byhash" bash "$SCRIPT_DIR/repro-apt-byhash.sh" byhash
    run_timed apt-byhash-mutable  "$LAYER" env RESULTS="$RESULTS_DIR/apt-byhash" bash "$SCRIPT_DIR/repro-apt-byhash.sh" mutable
elif [ "$MODE" = "gitcdn-unsynced" ]; then
    # gy-006 专属：runner gitconfig 的 insteadOf 把 github.com 改写到集群内 git-cdn
    # （.svc.cluster.local 在 NO_PROXY 内，流量不经 squid）。缺陷：客户端带 Basic
    # 凭据时，git-cdn 回源 URL 被 generate_url 双拼 token → gh-proxy 403，未同步
    # 的 SHA 无法响应该 → checkout 报 not our ref（2026-11-04 run 41762789640）。
    # 本阶段正向断言「git-cdn 能回源未同步 SHA」，缺陷未修时红属预期。
    run_timed env-snapshot        "$LAYER" env-snapshot
    # 显式传 RESULTS：脚本的证据文件（gitcfg.txt / control.log / target.log）要落在
    # 套件结果目录里才会被 artifact 上传（RESULTS_DIR 未 export 到子进程）
    run_timed gitcdn-unsynced-sha "$LAYER" env RESULTS="$RESULTS_DIR/gitcdn-unsynced" bash "$SCRIPT_DIR/repro-gitcdn-unsynced-sha.sh"
else
    echo "未知 mode: $MODE（可选 function | concurrency | vllm | parity | fallback | git-smart | upstream | imagebuild | cabundle | tools | pkg | gitcode | stale-index | pip-metadata | gitcdn-unsynced | apt-byhash）" >&2
exit 2
fi

log "== 汇总（$MODE/$LAYER）=="
cat "$TSV"

# 退出码 gate：存在 status=1 的阶段 → 套件非零退出（job 结论必须反映失败，
# 禁止"阶段红 job 绿"；SKIP/数据记录不阻断）
if awk -F'\t' 'NR>1 && $3=="1"{found=1} END{exit found?1:0}' "$TSV"; then
    log "完成。结果目录: $RESULTS_DIR"
else
    log "❌ 存在失败阶段，套件判 FAIL（明细见上 / $RESULTS_DIR）"
    exit 1
fi
