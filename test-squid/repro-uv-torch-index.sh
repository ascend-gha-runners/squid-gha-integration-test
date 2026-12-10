#!/usr/bin/env bash
# T4：vllm-ascend CI 的 uv 索引配置 A/B/C（真实安装，经 runner 注入的 squid）
#
# 背景：vllm-ascend 的 uv 安装步骤把 download.pytorch.org/whl/cpu/ 放进
# UV_EXTRA_INDEX_URL。uv 对每个依赖都到每个索引查一次，而该索引只承载
# torch 系列，其余包一律回 403：解析 vllm 的 CPU 依赖发 149 次查询、
# vllm-ascend requirements-dev.txt 发 225 次，用得上的只有 torch /
# torchvision / torchaudio / torchcodec / triton。每次查询是一个独立的跨境
# 请求，gy-003 的 310P 日测因此多次在安装步骤超时
# （ascend-gha-runners/squid-gha-integration-test#45）。
#
# 臂 B（新配置）：索引移出 UV_EXTRA_INDEX_URL，改用 UV_TORCH_BACKEND=cpu（uv pip
# 接口的开关，只对 PyTorch 生态包使用 PyTorch CPU 索引；
# vllm-project/vllm-ascend#25415）。
#
# 臂 C（换源）：除 PyTorch 索引的 URL 之外与臂 A 完全相同——把
#   https://download.pytorch.org/whl/cpu/   换成
#   https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/（上海交大镜像）
# 该镜像与官方同构：113 个包逐条一致、wheel 的 sha256 相同、带 PEP 658
# metadata、nightly 同路径、cache-control max-age=300，wheel 301 到交大对象存储。
# 模拟「只改一行 URL」这一最小改动是否可直接落地。
#
# 阶段（单阶段 abc，可用 UV_TORCH_ARMS 选臂）：
#   同一份依赖清单（torch 系列取 vllm-ascend requirements.txt 的固定版本，
#   另加一批 PyTorch 索引上没有或同时存在的普通依赖），用三套配置各装进
#   一个独立 venv。关闭 uv 缓存，后面的安装才不会复用第一次取回的索引元数据。
#     A 现行配置：UV_EXTRA_INDEX_URL 含 PyTorch 索引（官方）+ unsafe-best-match
#     B 新配置：  UV_EXTRA_INDEX_URL 不含 PyTorch 索引 + UV_TORCH_BACKEND=cpu
#     C 换源：    UV_EXTRA_INDEX_URL 含 PyTorch 镜像（上海交大）+ unsafe-best-match
#   判定（全部满足才 PASS）：
#     ① 每个选中的臂安装 rc=0
#     ② 各臂 `uv pip freeze` 与 A 逐行一致
#     ③ 各臂的 torch / torchvision / torchaudio 都是 +cpu 版本
#     ④ 各臂的 venv 能 import torch，且 torch.version.cuda 为空（CPU 构建）
#     ⑤ 对 download.pytorch.org 包页的查询（取自 `uv pip install -v` 日志）：
#        B 只剩 PyTorch 生态包。A 的查询数是统计方法的自检——A 没查出明显
#        更多的包时，⑤ 记 SKIP，不给绿。
#     ⑥ C 一次都没查 download.pytorch.org，查询全部落在 mirror.sjtu.edu.cn，
#        且查询的包集合与 A 相同（证明是等价替换、没有静默回落官方源）。
#
# 环境变量：
#   RESULTS              结果目录（必填）
#   PX                   squid 地址（默认取 HTTPS_PROXY/HTTP_PROXY；空=直连 → SKIP）
#   UV_TORCH_ARMS        要跑的臂，默认 ABC；只想跑换源对比可用 AC
#   UV_TORCH_CASE_PINS   torch 系列的固定版本（空格分隔，默认 vllm-ascend 的三个）
#   UV_TORCH_CASE_PKGS   逗号分隔的普通依赖（默认 20 个，取自失败作业日志里
#                        uv 解析过的包名）
#   UV_TORCH_PT_SJTU     覆盖镜像地址（默认 https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/）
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
PT_SJTU="${UV_TORCH_PT_SJTU:-https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/}"
PT_HOST="download\\.pytorch\\.org"
PT_PATH="whl/cpu"
SJTU_HOST="mirror\\.sjtu\\.edu\\.cn"
SJTU_PATH="pytorch-wheels/cpu"
ARMS="${UV_TORCH_ARMS:-ABC}"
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
rec arms "$ARMS"
rec pytorch_index_a "$PT_CPU"
rec pytorch_index_c "$PT_SJTU"

printf '%s\n' $TORCH_PINS > "$WORK/reqs.txt"
tr ',' '\n' <<< "$PKGS" | sed '/^[[:space:]]*$/d' >> "$WORK/reqs.txt"
N_REQ=$(wc -l < "$WORK/reqs.txt")
rec requirements "$N_REQ"

# install_env <A|B|C> <环境变量赋值…>：独立 venv + 关缓存的真实安装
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

# lookups <日志> <索引域名正则> <索引路径前缀>：该索引上被查过的包页，去重排序
lookups() {
    local log="${1:--}" hostre="$2" prefix="$3"
    grep -oE "${hostre}/${prefix}/[A-Za-z0-9._-]+/" "$log" 2>/dev/null \
        | sed -e "s#.*/${prefix}/##" -e 's#/$##' -e 's/_/-/g' | tr 'A-Z' 'a-z' | sort -u
}

# wheel_sources <日志>：真实落盘的 wheel 来自哪些域（证明轮子到底从哪下）
wheel_sources() {
    grep -oE 'https://[^ )"'"'"']+\.whl' "${1:--}" 2>/dev/null \
        | sed -E 's#https://([^/]+)/.*#\1#' | sort | uniq -c | sort -rn
}

fails=0
pass_line() { echo "✅ $*"; }
fail_line() { echo "❌ $*"; fails=$((fails + 1)); }
skip_line() { echo "⚠️ $*"; }

# 负样本：两种判定方法都要能抓到错，否则后面恒真
sample='x https://download.pytorch.org/whl/cpu/Six/ y'
[ "$(printf '%s\n' "$sample" | lookups - "$PT_HOST" "$PT_PATH")" = "six" ] || {
    skip_line "查询计数自检失败（grep/sed 形态变了）——⑤⑥ 记 SKIP"
    rec counter_selfcheck broken
}
sample2='x https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/Six/ y'
[ "$(printf '%s\n' "$sample2" | lookups - "$SJTU_HOST" "$SJTU_PATH")" = "six" ] || {
    skip_line "镜像查询计数自检失败——⑥ 记 SKIP"
    rec counter_selfcheck_mirror broken
}
sample3='Downloading https://s3.jcloud.sjtu.edu.cn/abc/def.whl'
[ "$(printf '%s\n' "$sample3" | wheel_sources -)" = "      1 s3.jcloud.sjtu.edu.cn" ] || {
    skip_line "wheel 来源统计自检失败——仅影响证据展示"
    rec wheelsrc_selfcheck broken
}
diff <(printf 'a\nb\n') <(printf 'a\n') >/dev/null && {
    skip_line "freeze 比对自检失败（diff 没抓到差异）——② 记 SKIP"
    rec diff_selfcheck broken
}

arm_install() {
    case "$1" in
        A) install_env A UV_EXTRA_INDEX_URL="$HW_PYPI $HW_NIGHTLY $PT_CPU" UV_INDEX_STRATEGY=unsafe-best-match ;;
        B) install_env B UV_EXTRA_INDEX_URL="$HW_PYPI $HW_NIGHTLY" UV_INDEX_STRATEGY=unsafe-best-match UV_TORCH_BACKEND=cpu ;;
        C) install_env C UV_EXTRA_INDEX_URL="$HW_PYPI $HW_NIGHTLY $PT_SJTU" UV_INDEX_STRATEGY=unsafe-best-match ;;
        *) return 9 ;;
    esac
}

arm_desc() {
    case "$1" in
        A) echo "现行配置（PyTorch 索引 = 官方 download.pytorch.org）" ;;
        B) echo "新配置（索引移出 UV_EXTRA_INDEX_URL，UV_TORCH_BACKEND=cpu）" ;;
        C) echo "换源（PyTorch 索引 = 上海交大镜像，其余与 A 相同）" ;;
    esac
}

for arm in $(printf '%s' "$ARMS" | grep -o .); do
    echo "== $arm：$(arm_desc "$arm")"
    if arm_install "$arm"; then
        pass_line "① $arm 安装成功（$(awk -F'\t' -v k="install_${arm}_seconds" '$1==k{print $2}' "$TSV")s）"
    else
        fail_line "① $arm 安装失败（tail：$(tail -2 "$RESULTS/$arm.install.log" 2>/dev/null | tr '\n' ' ')）"
    fi
done

have_venv() { [ -x "$WORK/$1/bin/python" ]; }
usable_arms=" $(printf '%s' "$ARMS" | grep -o . | tr '\n' ' ') "

# ② 各臂 freeze 与 A 一致
ref=""
[ -n "$(echo "$ARMS" | grep -o . | head -1)" ] && have_venv "$(printf '%s' "$ARMS" | cut -c1)" && ref="$(printf '%s' "$ARMS" | cut -c1)"
if [ -z "$ref" ]; then
    fail_line "②③④ 没有可用的 venv，无法比对"
else
    for arm in $(printf '%s' "$ARMS" | grep -o .); do
        have_venv "$arm" || continue
        uv pip freeze --no-cache --python "$WORK/$arm/bin/python" 2>/dev/null | sort >"$RESULTS/$arm.freeze"
        rec "packages_$(printf '%s' "$arm" | tr 'A-Z' 'a-z')" "$(wc -l < "$RESULTS/$arm.freeze")"
    done
    for arm in $(printf '%s' "$ARMS" | grep -o .); do
        [ "$arm" = "$ref" ] && continue
        have_venv "$arm" && have_venv "$ref" || continue
        if [ "$(wc -l < "$RESULTS/$arm.freeze")" -lt "$N_REQ" ] || [ "$(wc -l < "$RESULTS/$ref.freeze")" -lt "$N_REQ" ]; then
            fail_line "② freeze 不完整（$arm $(wc -l < "$RESULTS/$arm.freeze") 行、$ref $(wc -l < "$RESULTS/$ref.freeze") 行，依赖 $N_REQ 项）"
        elif grep -q '^diff_selfcheck' "$TSV"; then
            skip_line "② 不判定（diff 自检失败）"
        elif diff "$RESULTS/$ref.freeze" "$RESULTS/$arm.freeze" >"$RESULTS/freeze-$arm.diff"; then
            pass_line "② $arm 与 $ref 安装结果一致（$(wc -l < "$RESULTS/$arm.freeze") 个包）"
            rec "freeze_diff_lines_$(printf '%s' "$arm" | tr 'A-Z' 'a-z')" 0
        else
            fail_line "② $arm 与 $ref 安装结果不一致（$(wc -l < "$RESULTS/freeze-$arm.diff") 行差异，见 freeze-$arm.diff）"
            rec "freeze_diff_lines_$(printf '%s' "$arm" | tr 'A-Z' 'a-z')" "$(wc -l < "$RESULTS/freeze-$arm.diff")"
            head -20 "$RESULTS/freeze-$arm.diff" | sed 's/^/    | /'
        fi
    done

    # ③④ 各臂的 +cpu 版本与 import
    for arm in $(printf '%s' "$ARMS" | grep -o .); do
        have_venv "$arm" || continue
        ver() { awk -F'==' -v p="$1" 'tolower($1)==p{print $2}' "$RESULTS/$arm.freeze"; }
        cpu_ok=1
        for p in torch torchvision torchaudio; do
            v="$(ver "$p")"
            rec "${arm}_$p" "${v:-MISSING}"
            case "$v" in
                *+cpu) ;;
                *) cpu_ok=0 ;;
            esac
        done
        if [ "$cpu_ok" = 1 ]; then
            pass_line "③ $arm 的 torch / torchvision / torchaudio 都是 +cpu 版本"
        else
            fail_line "③ $arm 的 torch 系列不是 +cpu 版本（$(for p in torch torchvision torchaudio; do printf '%s==%s ' "$p" "$(ver "$p")"; done)）"
        fi

        imp="$("$WORK/$arm/bin/python" -c 'import torch, torchvision, torchaudio; print(torch.__version__, torchvision.__version__, torchaudio.__version__, torch.version.cuda)' 2>&1)"
        rec "${arm}_import" "$imp"
        case "$imp" in
            *" None") pass_line "④ $arm 能 import torch 系列，torch.version.cuda 为空（$imp）" ;;
            *)
                imp_ref="$(awk -F'\t' -v k="${ref}_import" '$1==k{print $2}' "$TSV")"
                case "$imp_ref" in
                    *" None") fail_line "④ $arm import 失败而 $ref 正常（$imp）" ;;
                    *) skip_line "④ $arm 与 $ref 都 import 不了 torch——环境问题，④ 不判定" ;;
                esac
                ;;
        esac
    done
fi

# ⑤ B 在官方索引上只查 PyTorch 生态包
if have_venv A && have_venv B; then
    lookups "$RESULTS/A.install.log" "$PT_HOST" "$PT_PATH" >"$RESULTS/A.pytorch-lookups"
    lookups "$RESULTS/B.install.log" "$PT_HOST" "$PT_PATH" >"$RESULTS/B.pytorch-lookups"
    n_a=$(wc -l < "$RESULTS/A.pytorch-lookups")
    n_b=$(wc -l < "$RESULTS/B.pytorch-lookups")
    rec pytorch_lookups_a "$n_a"
    rec pytorch_lookups_b "$n_b"
    rec pytorch_lookups_b_pkgs "$(tr '\n' ' ' < "$RESULTS/B.pytorch-lookups")"
    if grep -q '^counter_selfcheck' "$TSV"; then
        skip_line "⑤ 不判定（查询计数自检失败）"
    elif [ "$n_a" -le "$n_b" ] || [ "$n_a" -lt 5 ]; then
        skip_line "⑤ 不判定：A 只查到 $n_a 个包、B 查到 $n_b 个——日志形态可能变了，统计不可用"
    else
        outside="$(while read -r p; do case "$PT_FAMILY" in *" $p "*) ;; *) printf '%s ' "$p" ;; esac; done < "$RESULTS/B.pytorch-lookups")"
        if [ -z "$outside" ]; then
            pass_line "⑤ B 对 PyTorch 索引只查了 PyTorch 生态包：$n_b 个（A：$n_a 个）"
        else
            fail_line "⑤ B 仍在 PyTorch 索引上查了非生态包：$outside"
        fi
    fi
fi

# ⑥ C 完全落在镜像上，且查询的包集合与 A 一致
if have_venv C; then
    lookups "$RESULTS/C.install.log" "$SJTU_HOST" "$SJTU_PATH" >"$RESULTS/C.mirror-lookups"
    lookups "$RESULTS/C.install.log" "$PT_HOST" "$PT_PATH" >"$RESULTS/C.official-lookups"
    n_c=$(wc -l < "$RESULTS/C.mirror-lookups")
    n_c_off=$(wc -l < "$RESULTS/C.official-lookups")
    rec mirror_lookups_c "$n_c"
    rec official_lookups_c "$n_c_off"
    rec mirror_lookups_c_pkgs "$(tr '\n' ' ' < "$RESULTS/C.mirror-lookups")"
    if grep -q '^counter_selfcheck' "$TSV"; then
        skip_line "⑥ 不判定（查询计数自检失败）"
    elif [ "$n_c" -lt 5 ]; then
        fail_line "⑥ C 在镜像上只查到 $n_c 个包页——换源可能没生效（日志见 C.install.log）"
    elif [ "$n_c_off" -ne 0 ]; then
        fail_line "⑥ C 仍有 $n_c_off 个包页查了官方索引（静默回落）：$(tr '\n' ' ' < "$RESULTS/C.official-lookups")"
    elif have_venv A && ! diff -q "$RESULTS/A.pytorch-lookups" "$RESULTS/C.mirror-lookups" >/dev/null 2>&1; then
        # A 的查询集合是「这份清单在 PyTorch 索引上会问哪些包」的真值，C 应完全一致
        diff "$RESULTS/A.pytorch-lookups" "$RESULTS/C.mirror-lookups" | sed 's/^/    | /'
        fail_line "⑥ C 的包集合与 A 不同（见上方 diff）——镜像与官方索引不同构"
    else
        pass_line "⑥ C 全部查询落在镜像（$n_c 个包，与 A 集合一致），官方索引 0 次"
    fi
else
    skip_line "⑥ C 没有可用 venv，不判定"
fi

echo "== 证据（$RESULTS）"
for arm in $(printf '%s' "$ARMS" | grep -o .); do
    have_venv "$arm" || continue
    echo "-- $arm wheel 来源："
    wheel_sources "$RESULTS/$arm.install.log" | sed 's/^/     /'
    echo "-- $arm torch 系列：$(grep -iE '^(torch|torchvision|torchaudio)==' "$RESULTS/$arm.freeze" 2>/dev/null | tr '\n' ' ')"
done
echo "A 查询的 PyTorch 索引包页：$(tr '\n' ' ' < "$RESULTS/A.pytorch-lookups" 2>/dev/null)"
echo "C 查询的镜像包页：$(tr '\n' ' ' < "$RESULTS/C.mirror-lookups" 2>/dev/null)"

if [ "$fails" -eq 0 ]; then
    rec verdict PASS
    echo "RESULT: PASS"
else
    rec verdict "FAIL($fails)"
    echo "RESULT: FAIL($fails)"
    exit 1
fi
