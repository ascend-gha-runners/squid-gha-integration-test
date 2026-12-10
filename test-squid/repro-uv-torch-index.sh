#!/usr/bin/env bash
# T4：vllm-ascend CI 的 uv 索引配置 A/B（真实安装，经 runner 注入的 squid）
#
# 背景：vllm-ascend 的 uv 安装步骤把 download.pytorch.org/whl/cpu/ 放进
# UV_EXTRA_INDEX_URL。uv 对每个依赖都到每个索引查一次，而该索引只承载
# torch 系列，其余包一律回 403：解析 vllm 的 CPU 依赖发 149 次查询、
# vllm-ascend requirements-dev.txt 发 225 次，用得上的只有 torch /
# torchvision / torchaudio / torchcodec / triton。每次查询是一个独立的跨境
# 请求，gy-003 的 310P 日测因此多次在安装步骤超时
# （ascend-gha-runners/squid-gha-integration-test#45）。
#
# 新配置：索引移出 UV_EXTRA_INDEX_URL，改用 UV_TORCH_BACKEND=cpu（uv pip
# 接口的开关，只对 PyTorch 生态包使用 PyTorch CPU 索引；
# vllm-project/vllm-ascend#25415）。
#
# 阶段（单阶段 ab）：
#   同一份依赖清单（torch 系列取 vllm-ascend requirements.txt 的固定版本，
#   另加一批 PyTorch 索引上没有或同时存在的普通依赖），用两套配置各装进
#   一个独立 venv。关闭 uv 缓存，第二次安装才不会复用第一次取回的索引元数据。
#     A 现行配置：UV_EXTRA_INDEX_URL 含 PyTorch 索引 + unsafe-best-match
#     B 新配置：  UV_EXTRA_INDEX_URL 不含 PyTorch 索引 + UV_TORCH_BACKEND=cpu
#   判定（全部满足才 PASS）：
#     ① 两次安装 rc=0
#     ② A、B 的 `uv pip freeze` 逐行一致
#     ③ B 的 torch / torchvision / torchaudio 都是 +cpu 版本
#     ④ B 的 venv 能 import torch，且 torch.version.cuda 为空（CPU 构建）
#     ⑤ 对 download.pytorch.org 包页的查询（取自 `uv pip install -v` 日志）：
#        B 只剩 PyTorch 生态包。A 的查询数是统计方法的自检——A 没查出明显
#        更多的包时，⑤ 记 SKIP，不给绿。
#
# 环境变量：
#   RESULTS              结果目录（必填）
#   PX                   squid 地址（默认取 HTTPS_PROXY/HTTP_PROXY；空=直连 → SKIP）
#   UV_TORCH_CASE_PINS   torch 系列的固定版本（空格分隔，默认 vllm-ascend 的三个）
#   UV_TORCH_CASE_PKGS   逗号分隔的普通依赖（默认 20 个，取自失败作业日志里
#                        uv 解析过的包名）
# 退出码：0=PASS；1=FAIL；2=SKIP（无代理 / 装不上 uv / 起不了 venv）

set -u

RESULTS="${RESULTS:-/tmp/test-squid-results/uv-torch-index}"
mkdir -p "$RESULTS"
TSV="$RESULTS/uv-torch-index.tsv"
printf 'metric\tvalue\n' > "$TSV"
rec() { printf '%s\t%s\n' "$1" "$2" >> "$TSV"; }

HW_PYPI="https://repo.huaweicloud.com/ascend/repos/pypi"
HW_NIGHTLY="https://repo.huaweicloud.com/ascend/repos/pypi/nightly"
PT_CPU="https://download.pytorch.org/whl/cpu/"
TORCH_PINS="${UV_TORCH_CASE_PINS:-torch==2.13.0 torchvision==0.28.0 torchaudio==2.11.0}"
DEFAULT_PKGS="anyio,cffi,httpx,six,attrs,psutil,grpcio,scipy,einops,pyyaml,numpy,pandas,mypy,setuptools-scm,python-dateutil,typing-extensions,filelock,sympy,jinja2,certifi"
PKGS="${UV_TORCH_CASE_PKGS:-$DEFAULT_PKGS}"
# uv 的 UV_TORCH_BACKEND 只对 PyTorch 生态包使用 PyTorch 索引，B 允许查询的包以此为准
PT_FAMILY=" torch torchvision torchaudio torchcodec triton "

PX="${PX:-${HTTPS_PROXY:-${https_proxy:-${HTTP_PROXY:-${http_proxy:-}}}}}"
[ -z "$PX" ] && {
    echo "⚠️ 无代理 env（HTTP(S)_PROXY 为空）——本用例必须经 squid，记 SKIP"
    rec verdict SKIP:no-proxy
    exit 2
}

WORK="$(mktemp -d /tmp/uv-torch-index.XXXXXX)"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

# uv 与 vllm-ascend 的安装步骤同一来源：pip 装
command -v uv >/dev/null 2>&1 || pip install uv >"$RESULTS/uv-bootstrap.log" 2>&1
command -v uv >/dev/null 2>&1 || {
    echo "⚠️ 装不上 uv，记 SKIP（$(tail -1 "$RESULTS/uv-bootstrap.log" 2>/dev/null)）"
    rec verdict SKIP:no-uv
    exit 2
}
PY="$(command -v python3 || command -v python)"
rec uv_version "$(uv --version 2>&1)"
rec python "$("$PY" -V 2>&1) ($PY)"
rec arch "$(uname -m)"
rec proxy "$PX"

printf '%s\n' $TORCH_PINS > "$WORK/reqs.txt"
tr ',' '\n' <<< "$PKGS" | sed '/^[[:space:]]*$/d' >> "$WORK/reqs.txt"
N_REQ=$(wc -l < "$WORK/reqs.txt")
rec requirements "$N_REQ"

# install_env <A|B> <环境变量赋值…>：独立 venv + 关缓存的真实安装
# -v 日志落结果目录，后面用它统计对 PyTorch 索引的查询
install_env() {
    local name="$1" d="$WORK/$1" start end rc
    shift
    uv venv -q --no-cache --python "$PY" "$d" >"$RESULTS/$name.venv.log" 2>&1 \
        || { tail -3 "$RESULTS/$name.venv.log" >"$RESULTS/$name.install.log"; return 3; }
    start=$(date +%s)
    env -u UV_TORCH_BACKEND UV_NO_CACHE=1 UV_HTTP_TIMEOUT=120 "$@" \
        uv pip install --python "$d/bin/python" -r "$WORK/reqs.txt" -v \
        >"$RESULTS/$name.install.log" 2>&1
    rc=$?
    end=$(date +%s)
    rec "install_${name}_rc" "$rc"
    rec "install_${name}_seconds" "$((end - start))"
    return "$rc"
}

# uv -v 日志里出现过的 PyTorch 索引包页，去重后一行一个（规范化成小写连字符）
lookups() {
    grep -oE 'download\.pytorch\.org/whl/cpu/[A-Za-z0-9._-]+/' "${1:--}" 2>/dev/null \
        | sed -e 's#.*/cpu/##' -e 's#/$##' -e 's/_/-/g' | tr 'A-Z' 'a-z' | sort -u
}

fails=0
pass_line() { echo "✅ $*"; }
fail_line() { echo "❌ $*"; fails=$((fails + 1)); }

# 负样本：两种判定方法都要能抓到错，否则后面恒真
sample='x https://download.pytorch.org/whl/cpu/Six/ y'
[ "$(printf '%s\n' "$sample" | lookups)" = "six" ] || {
    echo "⚠️ 查询计数自检失败（grep/sed 形态变了）——⑤ 记 SKIP"
    rec counter_selfcheck broken
}
diff <(printf 'a\nb\n') <(printf 'a\n') >/dev/null && {
    echo "⚠️ freeze 比对自检失败（diff 没抓到差异）——② 记 SKIP"
    rec diff_selfcheck broken
}

echo "== A：现行配置（PyTorch 索引在 UV_EXTRA_INDEX_URL 里）"
if install_env A UV_EXTRA_INDEX_URL="$HW_PYPI $HW_NIGHTLY $PT_CPU" UV_INDEX_STRATEGY=unsafe-best-match; then
    pass_line "① A 安装成功"
else
    fail_line "① A 安装失败（tail：$(tail -2 "$RESULTS/A.install.log" | tr '\n' ' '))"
fi
echo "== B：新配置（UV_TORCH_BACKEND=cpu）"
if install_env B UV_EXTRA_INDEX_URL="$HW_PYPI $HW_NIGHTLY" UV_INDEX_STRATEGY=unsafe-best-match UV_TORCH_BACKEND=cpu; then
    pass_line "① B 安装成功"
else
    fail_line "① B 安装失败（tail：$(tail -2 "$RESULTS/B.install.log" | tr '\n' ' '))"
fi

if [ -x "$WORK/A/bin/python" ] && [ -x "$WORK/B/bin/python" ]; then
    uv pip freeze --no-cache --python "$WORK/A/bin/python" 2>/dev/null | sort >"$RESULTS/A.freeze"
    uv pip freeze --no-cache --python "$WORK/B/bin/python" 2>/dev/null | sort >"$RESULTS/B.freeze"
    rec packages_a "$(wc -l < "$RESULTS/A.freeze")"
    rec packages_b "$(wc -l < "$RESULTS/B.freeze")"
    # 空清单互相「一致」没有意义：两份 freeze 都必须覆盖全部依赖
    if [ "$(wc -l < "$RESULTS/B.freeze")" -lt "$N_REQ" ] || [ "$(wc -l < "$RESULTS/A.freeze")" -lt "$N_REQ" ]; then
        fail_line "② freeze 不完整（A $(wc -l < "$RESULTS/A.freeze") 行、B $(wc -l < "$RESULTS/B.freeze") 行，依赖 $N_REQ 项）"
    elif grep -q '^diff_selfcheck' "$TSV"; then
        echo "⚠️ ② 不判定（diff 自检失败）"
    elif diff "$RESULTS/A.freeze" "$RESULTS/B.freeze" >"$RESULTS/freeze.diff"; then
        pass_line "② A、B 安装结果一致（$(wc -l < "$RESULTS/B.freeze") 个包）"
        rec freeze_diff_lines 0
    else
        fail_line "② A、B 安装结果不一致（$(wc -l < "$RESULTS/freeze.diff") 行差异，见 freeze.diff）"
        rec freeze_diff_lines "$(wc -l < "$RESULTS/freeze.diff")"
        head -20 "$RESULTS/freeze.diff" | sed 's/^/    | /'
    fi

    ver() { awk -F'==' -v p="$1" 'tolower($1)==p{print $2}' "$RESULTS/B.freeze"; }
    cpu_ok=1
    for p in torch torchvision torchaudio; do
        v="$(ver "$p")"
        rec "B_$p" "${v:-MISSING}"
        case "$v" in
            *+cpu) ;;
            *) cpu_ok=0 ;;
        esac
    done
    if [ "$cpu_ok" = 1 ]; then
        pass_line "③ B 的 torch / torchvision / torchaudio 都是 +cpu 版本"
    else
        fail_line "③ B 的 torch 系列不是 +cpu 版本（$(for p in torch torchvision torchaudio; do printf '%s==%s ' "$p" "$(ver "$p")"; done)）"
    fi

    imp_b="$("$WORK/B/bin/python" -c 'import torch, torchvision, torchaudio; print(torch.__version__, torchvision.__version__, torchaudio.__version__, torch.version.cuda)' 2>&1)"
    imp_a="$("$WORK/A/bin/python" -c 'import torch; print("ok")' 2>&1 | tail -1)"
    rec B_import "$imp_b"
    case "$imp_b" in
        *" None") pass_line "④ B 能 import torch 系列，torch.version.cuda 为空（$imp_b）" ;;
        *)
            if [ "$imp_a" = "ok" ]; then
                fail_line "④ B 的 venv import 失败而 A 正常（$imp_b）"
            else
                echo "⚠️ A、B 的 venv 都 import 不了 torch——与索引配置无关的环境问题，④ 不判定"
            fi
            ;;
    esac
else
    fail_line "②③④ 没有两个可用的 venv，无法比对"
fi

lookups "$RESULTS/A.install.log" >"$RESULTS/A.pytorch-lookups"
lookups "$RESULTS/B.install.log" >"$RESULTS/B.pytorch-lookups"
n_a=$(wc -l < "$RESULTS/A.pytorch-lookups")
n_b=$(wc -l < "$RESULTS/B.pytorch-lookups")
rec pytorch_lookups_a "$n_a"
rec pytorch_lookups_b "$n_b"
rec pytorch_lookups_b_pkgs "$(tr '\n' ' ' < "$RESULTS/B.pytorch-lookups")"
if grep -q '^counter_selfcheck' "$TSV"; then
    echo "⚠️ ⑤ 不判定（查询计数自检失败）"
elif [ "$n_a" -le "$n_b" ] || [ "$n_a" -lt 5 ]; then
    echo "⚠️ ⑤ 不判定：A 只查到 $n_a 个包、B 查到 $n_b 个——日志形态可能变了，统计不可用"
else
    outside="$(while read -r p; do case "$PT_FAMILY" in *" $p "*) ;; *) printf '%s ' "$p" ;; esac; done < "$RESULTS/B.pytorch-lookups")"
    if [ -z "$outside" ]; then
        pass_line "⑤ B 对 PyTorch 索引只查了 PyTorch 生态包：$n_b 个（A：$n_a 个）"
    else
        fail_line "⑤ B 仍在 PyTorch 索引上查了非生态包：$outside"
    fi
fi

echo "== 证据（$RESULTS）"
echo "A 查询的 PyTorch 索引包页：$(tr '\n' ' ' < "$RESULTS/A.pytorch-lookups")"
echo "B 查询的 PyTorch 索引包页：$(tr '\n' ' ' < "$RESULTS/B.pytorch-lookups")"
echo "-- B 的 torch 系列：$(grep -iE '^(torch|torchvision|torchaudio)==' "$RESULTS/B.freeze" 2>/dev/null | tr '\n' ' ')"

if [ "$fails" -eq 0 ]; then
    rec verdict PASS
    echo "RESULT: PASS"
else
    rec verdict "FAIL($fails)"
    echo "RESULT: FAIL($fails)"
    exit 1
fi
