#!/usr/bin/env bash
# =============================================================================
# repro-pytorch-index-redirect.sh —— PyTorch 索引改道（W6）
#
# 背景：gy-003 的 vllm-ascend 日测在 `uv pip install` 阶段被
#   download.pytorch.org 的 403 探测长尾打挂（squid-gha-integration-test#45）。
#   改道方案有两条实现路径：
#     - 透明 rewrite：索引页 body 换成镜像页，客户端 URL 不变；
#     - 302：客户端跟随重定向，base 换成镜像。
#   两条路径的**共同判据**都在客户端：索引页能拿到、页内 href 解析出的 wheel 与
#   metadata 能取到、未托管包是 404 而不是 403。本脚本只断言这些，不绑定实现。
#
# 覆盖：
#   A1 托管包索引：经代理可取（200 或 302），且最终页面是镜像页（含 /pytorch-wheels/）
#   A2 关键：从索引页取一个 wheel href，**按客户端规则解析成绝对 URL** 后请求，
#      必须 200/206 —— 这条能抓住"透明 rewrite 但没接住 /pytorch-wheels/ 前缀"的
#      403 回归（2026-12-11 gy-006 T5 实测）
#   A3 PEP 658 metadata：<wheel>.metadata 可取；索引声明了 data-dist-info-metadata
#      时校验 sha256 与声明一致
#   A4 负样本：未托管包（anyio/）必须 404 且 < 2s —— 证明探测不再跨境回源
#   A5 缓存：同一索引页第二发出现命中迹象（Cache-Status/X-Cache/Age），否则 WARN
#   A6 基线（opt-in）：PT_EXPECT_403=1 时同一请求必须 403，用于关闭开关后的对照
#
# 前置：runner 已注入 squid（HTTP(S)_PROXY + CA）。本脚本不用 -k：CA 不可用即 FAIL。
#
# 环境变量：
#   PT_INDEX      PyTorch 索引 base（默认 https://download.pytorch.org/whl/cpu/）
#   PT_EXPECT_403 1=基线对照（改道关闭），期望索引探测 403
#   PT_TIMEOUT    curl 超时秒数（默认 30）
# =============================================================================
set -u

RESULT_DIR="${RESULT_DIR:-${RESULTS:-/tmp/test-squid-results}}"
mkdir -p "$RESULT_DIR"
DETAIL="$RESULT_DIR/pytorch-index-redirect.tsv"
PHASE="$RESULT_DIR/pytorch-index-redirect.phase.log"
: >"$DETAIL"; : >"$PHASE"

PASS=0; FAIL=0; WARN=0; SKIP=0
_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
pass() { PASS=$((PASS+1)); echo "### [$1] OK — $2" | tee -a "$PHASE"; printf '%s\tPASS\t%s\n' "$1" "$2" >>"$DETAIL"; }
fail() { FAIL=$((FAIL+1)); echo "### [$1] FAIL — $2" | tee -a "$PHASE"; printf '%s\tFAIL\t%s\n' "$1" "$2" >>"$DETAIL"; }
warn() { WARN=$((WARN+1)); echo "### [$1] WARN — $2" | tee -a "$PHASE"; printf '%s\tWARN\t%s\n' "$1" "$2" >>"$DETAIL"; }
skip() { SKIP=$((SKIP+1)); echo "### [$1] SKIP — $2" | tee -a "$PHASE"; printf '%s\tSKIP\t%s\n' "$1" "$2" >>"$DETAIL"; }

IDX="${PT_INDEX:-https://download.pytorch.org/whl/cpu/}"
case "$IDX" in */) : ;; *) IDX="$IDX/" ;; esac
TIMEOUT="${PT_TIMEOUT:-30}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "== W6 PyTorch 索引改道：index=$IDX ==" | tee -a "$PHASE"

if [ -z "${HTTPS_PROXY:-}${https_proxy:-}${HTTP_PROXY:-}${http_proxy:-}" ]; then
    skip w6 "无 HTTP(S)_PROXY（runner 未注入 squid）"
    echo "RESULT: pass=$PASS fail=$FAIL warn=$WARN skip=$SKIP"
    exit 0
fi

# fetch <url> <outbody> <outheaders> -> "code time_total"
fetch() {
    curl -sS --max-time "$TIMEOUT" -o "$2" -D "$3" -w '%{http_code} %{time_total}' "$1" 2>>"$PHASE" || echo "000 0"
}
# fetch_eff <url> <outbody> <outheaders> -> "code time_total url_effective"
# 跟随重定向并给出最终 URL：SJTU 镜像 2026-12-21 起对 /pytorch-wheels、/pypi-packages
# 返回 302 → ftp.sjtu.edu.cn（新后端），客户端必须跟随（PEP 503 索引/对象都跟）。
fetch_eff() {
    curl -sSL --max-time "$TIMEOUT" -o "$2" -D "$3" \
        -w '%{http_code} %{time_total} %{url_effective}' "$1" 2>>"$PHASE" || echo "000 0 $1"
}
host_of() { printf '%s' "$1" | sed -E 's#^([a-z]+://[^/]+).*#\1#'; }

# --- 基线对照（改道关闭时）--------------------------------------------------
if [ "${PT_EXPECT_403:-0}" = "1" ]; then
    read -r code t < <(fetch "${IDX}anyio/" "$TMP/b0" "$TMP/h0")
    if [ "$code" = "403" ]; then
        pass a0 "基线：未托管包回 403（改道关闭，符合预期）"
    else
        fail a0 "基线：期望 403，实际 $code"
    fi
    echo "RESULT: pass=$PASS fail=$FAIL warn=$WARN skip=$SKIP"
    [ "$FAIL" -gt 0 ] && exit 1
    exit 0
fi

# --- A1 托管包索引 ----------------------------------------------------------
# 跟随重定向链（mirror.sjtu.edu.cn 2026-12-21 起 302 → ftp.sjtu.edu.cn）
read -r code t eff < <(fetch_eff "${IDX}torch/" "$TMP/b1" "$TMP/h1")
if [ "$code" != "200" ]; then
    fail a1 "索引页最终状态 $code（期望 200），eff=$eff"
elif grep -q '/pytorch-wheels/' "$TMP/b1"; then
    pass a1 "索引页来自镜像（${eff}，${t}s）"
else
    fail a1 "索引页 200 但 body 不含 /pytorch-wheels/（未落到镜像），eff=$eff"
fi

# --- A2 wheel：按客户端规则解析 href 后必须可取 ------------------------------
# 优先选带 data-dist-info-metadata 的 anchor（才有 PEP 658 metadata 可验）；
# 页面里还有 torch 0.1 这类远古 wheel，没有 metadata，不能拿来当样本
anchor="$(grep -o '<a [^>]*href="[^"]*"[^>]*>' "$TMP/b1" | grep 'data-dist-info-metadata' | grep -v '\.asc' | head -1)"
[ -n "$anchor" ] || anchor="$(grep -o '<a [^>]*href="[^"]*"[^>]*>' "$TMP/b1" | grep -v '\.asc' | head -1)"
href="$(printf '%s' "$anchor" | sed -n 's/.*href="\([^"]*\)".*/\1/p')"
href="${href%%#*}"
case "$href" in
    http*) whl="$href" ;;
    /*)    whl="$(host_of "$eff")$href" ;;
    "")    whl="" ;;
    *)     base="${eff%/*}/"; whl="$base$href" ;;
esac
if [ -z "$whl" ]; then
    fail a2 "索引页里没有可解析的 wheel href"
else
    read -r wcode wt < <(curl -sSL --max-time "$TIMEOUT" -r 0-1023 -o "$TMP/w" \
        -w '%{http_code} %{time_total}' "$whl" 2>>"$PHASE" || echo "000 0")
    case "$wcode" in
        200|206) pass a2 "wheel 可取（$whl，$wcode，${wt}s）" ;;
        *)       fail a2 "wheel 不可取（$whl → $wcode）" ;;
    esac

    # --- A3 metadata --------------------------------------------------------
    read -r mcode mt < <(curl -sSL --max-time "$TIMEOUT" -o "$TMP/m" \
        -w '%{http_code} %{time_total}' "${whl}.metadata" 2>>"$PHASE" || echo "000 0")
    if [ "$mcode" != "200" ]; then
        fail a3 "metadata 不可取（${whl}.metadata → $mcode）"
    else
        declared="$(printf '%s' "$anchor" | sed -n 's/.*data-dist-info-metadata="sha256=\([0-9a-f]*\)".*/\1/p')"
        if [ -n "$declared" ]; then
            got="$(sha256sum "$TMP/m" | cut -d' ' -f1)"
            if [ "$got" = "$declared" ]; then
                pass a3 "metadata sha256 与索引声明一致（${mt}s）"
            else
                fail a3 "metadata sha256 不一致（声明 $declared，实得 $got）"
            fi
        else
            pass a3 "metadata 可取（索引未声明哈希，${mt}s）"
        fi
    fi
fi

# --- A6/A7 真实客户端端到端（pip 与 uv 是两套链接解析实现）------------------
# pip 用 requests 跟 302、用 urljoin(response.url, href) 解析；uv 自己实现。
# 必须各自验证（issue #45 的 workflow 里 pip 与 uv 都在用）。
ensure_py_pip() {
    command -v python3 >/dev/null 2>&1 || return 1
    python3 -m pip --version >/dev/null 2>&1 && return 0
    python3 -m ensurepip --default-pip >/dev/null 2>&1 && return 0
    local SUDO=""; command -v sudo >/dev/null 2>&1 && SUDO=sudo
    $SUDO apt-get update -qq >/dev/null 2>&1
    $SUDO apt-get install -y -qq python3-pip >/dev/null 2>&1
    python3 -m pip --version >/dev/null 2>&1
}
if ensure_py_pip; then
    rm -rf "$TMP/pipdl"; mkdir -p "$TMP/pipdl"
    if timeout 180 python3 -m pip download --no-deps --no-cache-dir --disable-pip-version-check \
        --index-url "$IDX" jinja2 -d "$TMP/pipdl" >"$RESULT_DIR/w6-pip.log" 2>&1; then
        pass a6 "pip 经改道索引下载成功（$(ls "$TMP/pipdl" | head -1)）"
    else
        fail a6 "pip 下载失败：$(tail -2 "$RESULT_DIR/w6-pip.log" | tr '\n' ' ')"
    fi
    # uv 可能未装：用刚 bootstrap 的 pip 装一个（与 tool-12 uv 同法）。
    # runner 的 PATH 不一定含 ~/.local/bin → 统一用 `python3 -m uv` 调。
    if ! command -v uv >/dev/null 2>&1 && ! python3 -m uv --version >/dev/null 2>&1; then
        # 与 run-suite.sh 的 pip_install 同法：PEP 668 externally-managed 环境要 --break-system-packages
        python3 -m pip install --quiet uv >"$RESULT_DIR/w6-uv-install.log" 2>&1 \
            || python3 -m pip install --quiet --break-system-packages uv >>"$RESULT_DIR/w6-uv-install.log" 2>&1 \
            || true
    fi
    if command -v uv >/dev/null 2>&1 || python3 -m uv --version >/dev/null 2>&1; then
        UVBIN="uv"; python3 -m uv --version >/dev/null 2>&1 && UVBIN="python3 -m uv"
        rm -rf "$TMP/uvv"; python3 -m venv "$TMP/uvv" >/dev/null 2>&1
        if timeout 180 $UVBIN pip install --dry-run --no-cache --python "$TMP/uvv/bin/python" \
            --index-url "$IDX" jinja2 >"$RESULT_DIR/w6-uv.log" 2>&1; then
            pass a7 "uv 经改道索引解析成功（$(grep -E 'Resolved|Would install' "$RESULT_DIR/w6-uv.log" | head -1 | tr -d '\n')）"
        else
            fail a7 "uv 解析失败：$(tail -2 "$RESULT_DIR/w6-uv.log" | tr '\n' ' ')"
        fi
    else
        skip a7 "无 uv（安装失败，见 w6-uv-install.log）"
    fi
else
    skip a6 "无 python3 + pip（bootstrap 失败）"
    skip a7 "无 python3 + pip/uv"
fi

# --- A4 负样本：未托管包必须 404 且快 --------------------------------------
# 跟随重定向链后看最终状态（302 本身不是 404，需要跟到 ftp 的 404）
read -r ncode nt _ < <(fetch_eff "${IDX}anyio/" "$TMP/b4" "$TMP/h4")
if [ "$ncode" = "404" ]; then
    if awk -v t="$nt" 'BEGIN{exit !(t < 2)}'; then
        pass a4 "未托管包 404 且 ${nt}s（不跨境回源）"
    else
        warn a4 "未托管包 404 但耗时 ${nt}s（>2s，需看链路）"
    fi
else
    fail a4 "未托管包返回 $ncode（期望 404；403=仍在回源 DPO，超时=长尾）"
fi

# --- A5 缓存（软判据）-------------------------------------------------------
read -r c2code c2t _ < <(fetch_eff "${IDX}torch/" "$TMP/b5" "$TMP/h5")
if grep -qiE '^(cache-status|x-cache|age):.*(hit|[0-9])' "$TMP/h5"; then
    pass a5 "第二发索引出现缓存迹象（$(grep -iE '^(cache-status|x-cache|age):' "$TMP/h5" | head -1 | tr -d '\r')）"
else
    warn a5 "第二发索引未见缓存头（${c2code}，${c2t}s），留档"
fi

echo "" | tee -a "$PHASE"
echo "RESULT: pass=$PASS fail=$FAIL warn=$WARN skip=$SKIP" | tee -a "$PHASE"
if [ "$FAIL" -gt 0 ]; then
    echo "❌ $FAIL 个用例失败（明细 $DETAIL）" | tee -a "$PHASE"
    exit 1
fi
echo "✅ 必测用例全部通过" | tee -a "$PHASE"
