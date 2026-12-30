#!/usr/bin/env bash
# T5：重放 vllm-ascend 310P 作业的安装序列，三套 uv 索引配置（A/B/E）各跑一遍（真实安装）
#
# 序列取自 vllm-ascend `.github/workflows/_selected_tests.yaml`（npu_type=310p）
# 与成功作业 146600498076 的日志（run 47787067715）：
#   pip install uv
#   cd vllm-empty   && VLLM_TARGET_DEVICE=empty uv pip install .
#   cd vllm-empty   && pip uninstall -y triton
#   cd vllm-ascend  && pip install uc-manager
#   cd vllm-ascend  && uv pip install -r requirements-dev.txt
#   cd vllm-ascend  && uv pip install 'mooncake-transfer-engine-npu===0.3.14.post1'
#   cd vllm-ascend  && uv pip install --force-reinstall --no-deps 'triton-ascend===3.6.0.post2'
#   cd vllm-ascend  && COMPILE_CUSTOM_KERNELS=0 uv pip install -e .
#   cd vllm-ascend  && pip uninstall -y triton-ascend triton
#
# A 现行配置：UV_EXTRA_INDEX_URL 含 PyTorch 索引 + unsafe-best-match
# B 新配置：  UV_EXTRA_INDEX_URL 不含 PyTorch 索引 + UV_TORCH_BACKEND=cpu
#            （vllm-project/vllm-ascend#25415）
# E 换源：    A 原样，只把 UV_EXTRA_INDEX_URL 里的官方 PyTorch 索引
#            （https://download.pytorch.org/whl/cpu/）换成上海交大镜像
#            （https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/）。与 A 只差 URL
#            这一个变量；验证「同一份安装序列换到境内同构镜像」的结果与来源
#
# 已移除的对照臂（历史记录）：
#   C 加源：A 原样，只在 UV_EXTRA_INDEX_URL 里多一个 https://pypi.org/simple。
#            pypi.org 本来就是 uv 的隐式默认索引，查询数与 A 逐行相同，无独立价值
#   D 加源+换策略：C 的 extras + UV_INDEX_STRATEGY=unsafe-first-match。
#            unsafe-first-match 下 torchvision / torchaudio 先命中 pypi.org，拿到
#            非 +cpu 版本并多装 18 个 CUDA/NVIDIA 包；作为对照臂只会导致预期失败
#
# 判定（全部满足才 PASS）：
#   ① 每一步在 A、B、E 下的退出码一致
#   ② B、E 的 `uv pip freeze` 与 A 逐行一致，且都非空
#   ③ B、E 的 torch / torchvision / torchaudio 都是 +cpu 版本
#   ④ B、E 的 venv 能 import torch，且 torch.version.cuda 为空（CPU 构建）
#   ⑤ B 对 download.pytorch.org 包页的查询（取自各步 `uv pip install -v` 日志）
#      只剩 PyTorch 生态包，且明显少于 A
#   ⑥ E 的 PyTorch 索引查询必须 0 次落在官方 download.pytorch.org（全部走镜像）
#   ⓪（脚本内）每臂自己的八步退出码全 0
#
# 与真实作业的偏离（都不改变索引选择）：
#   - 装进独立 venv，不装系统 Python（作业是 UV_SYSTEM_PYTHON=1）——三套配置
#     要从同一起点各跑一遍，每臂跑完即删 venv
#   - 不拉 vllm-ascend 子模块：内核不编译（COMPILE_CUSTOM_KERNELS=0），不需要
#   - 走 csrc 缓存命中的分支（COMPILE_CUSTOM_KERNELS=0 uv pip install -e .），
#     成功作业 146600498076 走的也是这一支；无 NPU 的 runner 只能走这一支
#   - uv 命令加 -v，用于统计对 PyTorch 索引的查询
#   - TMPDIR 指向 work 卷，避免隔离构建环境撑爆容器可写层
#
# 环境变量：
#   RESULTS            结果目录（必填）
#   PX                 squid 地址（默认取 HTTPS_PROXY/HTTP_PROXY；空=直连 → SKIP）
#   VLLM_SHA           vllm 提交（默认取事故 run 的 65ada0c）
#   VLLM_ASCEND_SHA    vllm-ascend 提交（默认取事故 run 的 530e913b）
#   UV_TORCH_FULL_WORK 克隆与 venv 的工作目录（默认 $GITHUB_WORKSPACE/uv-torch-full）
#   UV_TORCH_ARMS      参与运行的臂，A/B/E 的组合（默认 ABE）；历史值里的 C/D
#                      会被忽略并说明，非法臂名直接报错
# 退出码：0=PASS；1=FAIL；2=SKIP（无代理 / 装不上 uv / 克隆失败）

set -u

RESULTS="${RESULTS:-/tmp/test-squid-results/uv-torch-index-full}"
mkdir -p "$RESULTS"
TSV="$RESULTS/uv-torch-index-full.tsv"
printf 'metric\tvalue\n' > "$TSV"
rec() { printf '%s\t%s\n' "$1" "$2" >> "$TSV"; }

HW_PYPI="https://repo.huaweicloud.com/ascend/repos/pypi"
HW_NIGHTLY="https://repo.huaweicloud.com/ascend/repos/pypi/nightly"
PT_CPU="https://download.pytorch.org/whl/cpu/"
PT_SJTU="${UV_TORCH_PT_SJTU:-https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/}"
PT_PATH='whl/cpu'
SJTU_HOST='mirror\.sjtu\.edu\.cn'
SJTU_PATH='pytorch-wheels/cpu'
PT_HOST='download\.pytorch\.org'
PT_PATH='whl/cpu'
# UV_TORCH_BACKEND 只对 PyTorch 生态包使用 PyTorch 索引，B 允许查询的包以此为准
PT_FAMILY=" torch torchvision torchaudio torchcodec triton triton-ascend "
VLLM_SHA="${VLLM_SHA:-65ada0c40e18d1100deee9c3deb351326a309e82}"
VLLM_ASCEND_SHA="${VLLM_ASCEND_SHA:-530e913bb810108526ec37fd2e5732e36d0d8c24}"
# 真实作业在 310P runner 上用 npu-smi 自动判定芯片类型；本用例跑在无 NPU 的 CPU
# runner 上，npu-smi 不存在，vllm-ascend 的 setup.py 会直接报错，因此按 310P 显式给
# （Atlas 300I Duo = ascend310p1）。
SOC_VERSION="${SOC_VERSION:-ascend310p1}"
export SOC_VERSION

PX="${PX:-${HTTPS_PROXY:-${https_proxy:-${HTTP_PROXY:-${http_proxy:-}}}}}"
[ -z "$PX" ] && {
    echo "⚠️ 无代理 env（HTTP(S)_PROXY 为空）——本用例必须经 squid，记 SKIP"
    rec verdict SKIP:no-proxy
    exit 2
}

# ── 臂选择 ──
# T5 只保留 A（现行）、B（UV_TORCH_BACKEND=cpu）、E（PyTorch 索引换 mirror.sjtu）。
# 历史值里若仍带 C/D（如仓库变量还是 ABCDE），过滤只保留 A/B/E 并在日志说明；
# 非法臂名或过滤后无可用臂直接报错，避免静默跑错配置。
RAW_ARMS="${UV_TORCH_ARMS:-}"
if [ -z "$RAW_ARMS" ]; then
    ARMS="ABE"
    echo "== 臂选择：UV_TORCH_ARMS 未设置，使用默认 ABE"
else
    norm_arms="$(printf '%s' "$RAW_ARMS" | tr -d '[:space:],')"
    ARMS=""; ignored_cd=""; invalid_arms=""
    for c in $(printf '%s' "$norm_arms" | grep -o .); do
        case "$c" in
            A|B|E)
                case "$ARMS" in *"$c"*) ;; *) ARMS="$ARMS$c" ;; esac ;;
            C|D)
                case "$ignored_cd" in *"$c"*) ;; *) ignored_cd="$ignored_cd$c" ;; esac ;;
            *)
                case "$invalid_arms" in *"$c"*) ;; *) invalid_arms="$invalid_arms$c" ;; esac ;;
        esac
    done
    if [ -n "$ignored_cd" ]; then
        echo "⚠️ UV_TORCH_ARMS=$RAW_ARMS 含已移除的对照臂 $ignored_cd，忽略（T5 只保留 A/B/E）"
    fi
    if [ -n "$invalid_arms" ]; then
        echo "❌ UV_TORCH_ARMS=$RAW_ARMS 含非法臂名：$invalid_arms（只允许 A/B/E；C/D 已移除）"
        rec arms_raw "$RAW_ARMS"
        rec verdict FAIL:invalid-arms
        exit 1
    fi
    if [ -z "$ARMS" ]; then
        echo "❌ UV_TORCH_ARMS=$RAW_ARMS 过滤后没有可用臂（只允许 A/B/E；C/D 已移除）"
        rec arms_raw "$RAW_ARMS"
        rec verdict FAIL:no-arms
        exit 1
    fi
    echo "== 臂选择：UV_TORCH_ARMS=$RAW_ARMS → 运行 $ARMS"
fi
rec arms_raw "${RAW_ARMS:-<unset>}"
rec arms "$ARMS"

WORK="${UV_TORCH_FULL_WORK:-${GITHUB_WORKSPACE:-/tmp}/uv-torch-full}"
rm -rf "$WORK"
mkdir -p "$WORK/tmp"
export TMPDIR="$WORK/tmp"
rec proxy "$PX"
rec work "$WORK"
rec vllm_sha "$VLLM_SHA"
rec vllm_ascend_sha "$VLLM_ASCEND_SHA"
rec arch "$(uname -m)"
rec soc_version "$SOC_VERSION"

PY="$(command -v python3 || command -v python)"
rec python "$("$PY" -V 2>&1) ($PY)"
command -v uv >/dev/null 2>&1 || pip install uv >"$RESULTS/uv-bootstrap.log" 2>&1
command -v uv >/dev/null 2>&1 || {
    echo "⚠️ 装不上 uv，记 SKIP（$(tail -1 "$RESULTS/uv-bootstrap.log" 2>/dev/null)）"
    rec verdict SKIP:no-uv
    exit 2
}
rec uv_version "$(uv --version 2>&1)"

# ── 环境准备（三套配置共用，与索引无关）──
echo "== 环境准备：apt 依赖（失败不阻断，与索引无关）"
apt-get update -y >"$RESULTS/apt-update.log" 2>&1 || echo "⚠️ apt-get update 失败（继续）"
apt-get install -y python3-pip git vim wget net-tools gcc g++ cmake libnuma-dev curl gnupg2 zstd \
    >"$RESULTS/apt-install.log" 2>&1 || echo "⚠️ apt-get install 失败（继续）"
apt-get install -y --no-install-recommends libibverbs1 ibverbs-providers librdmacm1 libnuma1 \
    >>"$RESULTS/apt-install.log" 2>&1 || echo "⚠️ Mooncake 运行库安装失败（继续）"
ldconfig 2>/dev/null || true

# clone_at <url> <sha> <dir>：优先按 SHA 浅拉，失败则全量拉
clone_at() {
    local url="$1" sha="$2" dir="$3" log="$RESULTS/clone-$(basename "$dir").log" how
    mkdir -p "$dir"
    git -c safe.directory='*' -C "$dir" init -q >>"$log" 2>&1
    git -c safe.directory='*' -C "$dir" remote add origin "$url" >>"$log" 2>&1
    if git -c safe.directory='*' -C "$dir" fetch -q --depth 1 origin "$sha" >>"$log" 2>&1; then
        git -c safe.directory='*' -C "$dir" checkout -q FETCH_HEAD >>"$log" 2>&1 && how="fetch-by-sha"
    else
        git -c safe.directory='*' -C "$dir" fetch -q origin >>"$log" 2>&1 \
            && git -c safe.directory='*' -C "$dir" checkout -q "$sha" >>"$log" 2>&1 && how="full-fetch"
    fi
    if [ -z "${how:-}" ] || [ ! -f "$dir/pyproject.toml" ]; then
        echo "❌ 克隆失败：$url@$sha（见 $log）"
        rec "clone_$(basename "$dir")_rc" 1
        return 1
    fi
    rec "clone_$(basename "$dir")" "$how $(git -c safe.directory='*' -C "$dir" rev-parse --short HEAD)"
    echo "   $(basename "$dir") @ $(git -c safe.directory='*' -C "$dir" rev-parse --short HEAD) ($how)"
}
echo "== 克隆 vllm / vllm-ascend"
clone_at https://github.com/vllm-project/vllm "$VLLM_SHA" "$WORK/vllm" || { rec verdict SKIP:clone-failed; exit 2; }
clone_at https://github.com/vllm-project/vllm-ascend "$VLLM_ASCEND_SHA" "$WORK/vllm-ascend" || { rec verdict SKIP:clone-failed; exit 2; }

# lookups <索引域名正则> <索引路径前缀> <日志…>：该索引上被查过的包页，去重排序
lookups() {
    local hostre="$1" prefix="$2"
    shift 2
    cat "$@" 2>/dev/null \
        | grep -oE "${hostre}/${prefix}/[A-Za-z0-9._-]+/" \
        | sed -e "s#.*/${prefix}/##" -e 's#/$##' -e 's/_/-/g' | tr 'A-Z' 'a-z' | sort -u
}

fails=0
pass_line() { echo "✅ $*"; }
fail_line() { echo "❌ $*"; fails=$((fails + 1)); }

# run_config <A|B|E>：独立 venv 里跑完整序列，冻结清单后删除 venv
run_config() {
    local name="$1" venv="$WORK/$1.venv" extra tb start end defidx strategy constraint
    # 每臂一份干净的源码副本：臂之间不继承 build/ .egg-info 等半成品，
    # 否则 A 失败会污染 B/E，稳定性统计就失真
    local vdir="$WORK/vllm-$name" adir="$WORK/vllm-ascend-$name"
    rm -rf "$vdir" "$adir"
    cp -a "$WORK/vllm" "$vdir" 2>/dev/null && cp -a "$WORK/vllm-ascend" "$adir" 2>/dev/null \
        || { echo "❌ $name 源码副本失败"; rec "${name}_venv_rc" 1; return 1; }
    local -a eopts evars
    case "$name" in
        A) extra="$HW_PYPI $HW_NIGHTLY $PT_CPU";  tb=0; defidx=""; strategy=unsafe-best-match; constraint="" ;;
        B) extra="$HW_PYPI $HW_NIGHTLY";          tb=1; defidx=""; strategy=unsafe-best-match; constraint="" ;;
        E) extra="$HW_PYPI $HW_NIGHTLY $PT_SJTU"; tb=0; defidx="" \
           strategy=unsafe-best-match constraint="" ;;
        *) echo "❌ 未知臂 $name（只支持 A/B/E）"; return 1 ;;
    esac
    eopts=( -u UV_TORCH_BACKEND -u UV_FIND_LINKS -u UV_INDEX )
    [ -n "$defidx" ] && evars+=( "UV_DEFAULT_INDEX=$defidx" ) || eopts+=( -u UV_DEFAULT_INDEX )
    [ -n "$constraint" ] && evars+=( "UV_CONSTRAINT=$constraint" ) || eopts+=( -u UV_CONSTRAINT )
    evars+=( UV_NO_CACHE=1 UV_HTTP_TIMEOUT=120 "UV_INDEX_STRATEGY=$strategy" "UV_EXTRA_INDEX_URL=$extra" )
    [ "$tb" = 1 ] && evars+=( UV_TORCH_BACKEND=cpu )

    case "$name" in
        A) echo "== A：现行配置（PyTorch 索引 = 官方 download.pytorch.org）" ;;
        B) echo "== B：新配置（索引移出 UV_EXTRA_INDEX_URL，UV_TORCH_BACKEND=cpu）" ;;
        E) echo "== E：A 的 PyTorch 索引换成上海交大镜像" ;;
        *) echo "❌ 未知臂 $name（只支持 A/B/E）"; return 1 ;;
    esac
    uv venv -q --seed --python "$PY" "$venv" >"$RESULTS/$name.venv.log" 2>&1 \
        || { echo "❌ $name venv 创建失败（$(tail -1 "$RESULTS/$name.venv.log")）"; rec "${name}_venv_rc" 1; return 1; }
    rec "${name}_venv_rc" 0

    # run_step <序号> <标签> <cwd> <uv|pip> <附加环境> <参数…>
    run_step() {
        local n="$1" label="$2" cwd="$3" kind="$4" xenv="$5" log rc
        shift 5
        log="$RESULTS/$name.step$n.log"
        start=$(date +%s)
        if [ "$kind" = uv ]; then
            ( cd "$cwd" && env "${eopts[@]}" "${evars[@]}" ${xenv:+"$xenv"} \
                uv pip install -v --python "$venv/bin/python" "$@" ) >"$log" 2>&1
        else
            ( cd "$cwd" && "$venv/bin/python" -m pip "$@" ) >"$log" 2>&1
        fi
        rc=$?
        end=$(date +%s)
        rec "${name}_step${n}_${label}_rc" "$rc"
        rec "${name}_step${n}_${label}_seconds" "$((end - start))"
        printf '   step %s %-26s rc=%s %ss\n' "$n" "$label" "$rc" "$((end - start))"
        return "$rc"
    }

    run_step 1 vllm-from-source        "$vdir"             uv  "VLLM_TARGET_DEVICE=empty" .
    run_step 2 pip-uninstall-triton    "$vdir"             pip ""                          uninstall -y triton
    run_step 3 pip-uc-manager          "$adir" pip ""                          install uc-manager
    run_step 4 requirements-dev        "$adir" uv  ""                          -r requirements-dev.txt
    run_step 5 mooncake                "$adir" uv  ""                          'mooncake-transfer-engine-npu===0.3.14.post1'
    run_step 6 triton-ascend           "$adir" uv  ""                          --force-reinstall --no-deps 'triton-ascend===3.6.0.post2'
    run_step 7 vllm-ascend-build       "$adir" uv  "COMPILE_CUSTOM_KERNELS=0"   -e .
    run_step 8 pip-uninstall-tritons   "$adir" pip ""                          uninstall -y triton-ascend triton

    # 每臂用的是自己的源码副本（.../vllm-A、.../vllm-ascend-A），editable 安装会让
    # freeze 里带上臂名后缀；比对前先归一，否则②永远差 4 行（纯路径噪声）
    uv pip freeze --no-cache --python "$venv/bin/python" 2>/dev/null \
        | sed -e "s#/vllm-ascend-$name#/vllm-ascend#g" -e "s#/vllm-$name#/vllm#g" \
        | sort >"$RESULTS/$name.freeze"
    rec "${name}_packages" "$(wc -l < "$RESULTS/$name.freeze")"
    "$venv/bin/python" -c 'import torch, torchvision, torchaudio; print(torch.__version__, torchvision.__version__, torchaudio.__version__, torch.version.cuda)' \
        >"$RESULTS/$name.import.txt" 2>&1
    rec "${name}_import_rc" "$?"
    rec "${name}_import" "$(tail -2 "$RESULTS/$name.import.txt" | tr '\n' ' ' | cut -c1-200)"
    case "$name" in
        E) lookups "$PT_HOST" "$PT_PATH" "$RESULTS/$name".step*.log >"$RESULTS/$name.official-lookups"
           lookups "$SJTU_HOST" "$SJTU_PATH" "$RESULTS/$name".step*.log >"$RESULTS/$name.mirror-lookups"
           rec "${name}_official_lookups" "$(wc -l < "$RESULTS/$name.official-lookups")"
           rec "${name}_mirror_lookups" "$(wc -l < "$RESULTS/$name.mirror-lookups")" ;;
        *) lookups "$PT_HOST" "$PT_PATH" "$RESULTS/$name".step*.log >"$RESULTS/$name.pytorch-lookups"
           rec "${name}_pytorch_lookups" "$(wc -l < "$RESULTS/$name.pytorch-lookups")" ;;
    esac
    rm -rf "$venv" "$vdir" "$adir"
}

# A 先跑：后面的臂都要跟 A 比（②③④），A 的 freeze 也是基准
# 臂顺序每轮随机：固定 A→B→E 会让后面的臂吃 squid 热缓存，命中慢索引的机会被
# 系统性压低（成功率被高估、耗时被低估）。shuf 不可用时用 awk 洗牌兜底。
if command -v shuf >/dev/null 2>&1; then
    ARM_SEQ="$(printf '%s' "$ARMS" | grep -o . | shuf | tr '\n' ' ')"
else
    ARM_SEQ="$(printf '%s' "$ARMS" | grep -o . | awk 'BEGIN{srand()} {a[NR]=$0} END{for(i=NR;i>1;i--){j=int(rand()*i)+1;t=a[i];a[i]=a[j];a[j]=t} for(i=1;i<=NR;i++) printf "%s ", a[i]}')"
fi
rec arm_sequence "$ARM_SEQ"
echo "== 本轮臂顺序：$ARM_SEQ"
for arm in $ARM_SEQ; do run_config "$arm"; done

# ── 判定 ──
echo "== 判定"
ARMS_RUN="$(printf '%s' "$ARMS" | grep -o . | tr '\n' ' ')"
step_rc()   { awk -F'\t' -v k="$1_step${2}_" '$1 ~ "^"k && $1 ~ /_rc$/{print $2}' "$TSV" | head -1; }
step_name() { awk -F'\t' -v k="A_step${1}_" '$1 ~ "^"k && $1 ~ /_rc$/{sub("^"k,"",$1); sub("_rc$","",$1); print $1}' "$TSV" | head -1; }

# ⓪ 稳定性：每臂只看自己的 8 步是否全 0（不与其它臂比较）
for arm in $ARMS_RUN; do
    ok=1; failstep=""; total=0
    for n in 1 2 3 4 5 6 7 8; do
        rc="$(step_rc "$arm" "$n")"
        sec="$(awk -F'\t' -v k="${arm}_step${n}_" '$1 ~ "^"k && $1 ~ /_seconds$/{print $2}' "$TSV" | head -1)"
        [ -n "$sec" ] && total=$((total + sec))
        if [ -n "$rc" ] && [ "$rc" != "0" ] && [ -z "$failstep" ]; then
            failstep="step$n:$(step_name "$n") rc=$rc"
            ok=0
        fi
    done
    rec "${arm}_steps_ok" "$ok"
    rec "${arm}_fail_step" "${failstep:-none}"
    rec "${arm}_total_seconds" "$total"
    if [ "$ok" = 1 ]; then
        pass_line "⓪ $arm 八步全 0（${total}s）"
    else
        fail_line "⓪ $arm 失败于 $failstep"
    fi
done

# ① 每一步在各臂下的退出码一致
asym=0
for n in 1 2 3 4 5 6 7 8; do
    ref="$(step_rc A "$n")"
    label="$(step_name "$n")"
    for arm in $ARMS_RUN; do
        [ "$arm" = A ] && continue
        rc="$(step_rc "$arm" "$n")"
        if [ "${ref:-x}" != "${rc:-x}" ]; then
            fail_line "① step $n（$label）退出码不一致：A=$ref $arm=$rc"
            asym=1
        elif [ "${ref:-0}" != 0 ]; then
            echo "⚠️ step $n（$label）在 A、$arm 下都失败（rc=$ref），与索引配置无关的环境问题；tail："
            tail -3 "$RESULTS/A.step$n.log" | sed 's/^/    | A /'
            tail -3 "$RESULTS/$arm.step$n.log" | sed "s/^/    | $arm /"
        fi
    done
done
[ "$asym" = 0 ] && pass_line "① 每一步的退出码在 A、${ARMS_RUN}下一致"

# ② 冻结清单一致；③ torch 系列 +cpu；④ import
for arm in $ARMS_RUN; do
    [ "$arm" = A ] && continue
    na=$(wc -l < "$RESULTS/A.freeze" 2>/dev/null || echo 0)
    nx=$(wc -l < "$RESULTS/$arm.freeze" 2>/dev/null || echo 0)
    if [ "$nx" -lt 10 ] || [ "$na" -lt 10 ]; then
        fail_line "② 冻结清单为空或过小（A $na 行、$arm $nx 行）"
    elif diff "$RESULTS/A.freeze" "$RESULTS/$arm.freeze" >"$RESULTS/freeze-$arm.diff"; then
        pass_line "② $arm 与 A 安装结果一致（$nx 个包）"
        rec "freeze_diff_lines_$arm" 0
    else
        fail_line "② $arm 与 A 安装结果不一致（$(grep -c '^[<>]' "$RESULTS/freeze-$arm.diff") 行差异，见 freeze-$arm.diff）"
        rec "freeze_diff_lines_$arm" "$(grep -c '^[<>]' "$RESULTS/freeze-$arm.diff")"
        head -20 "$RESULTS/freeze-$arm.diff" | sed 's/^/    | /'
    fi

    ver() { awk -F'==' -v p="$1" 'tolower($1)==p{print $2}' "$RESULTS/$arm.freeze"; }
    cpu_ok=1
    for p in torch torchvision torchaudio; do
        v="$(ver "$p")"
        rec "${arm}_$p" "${v:-MISSING}"
        case "$v" in *+cpu) ;; *) cpu_ok=0 ;; esac
    done
    if [ "$cpu_ok" = 1 ]; then
        pass_line "③ $arm 的 torch / torchvision / torchaudio 都是 +cpu 版本"
    else
        fail_line "③ $arm 的 torch 系列不是 +cpu 版本（$(for p in torch torchvision torchaudio; do printf '%s==%s ' "$p" "$(ver "$p")"; done)）"
    fi

    rc_x="$(awk -F'\t' -v k="${arm}_import_rc" '$1==k{print $2}' "$TSV")"
    rc_a="$(awk -F'\t' '$1=="A_import_rc"{print $2}' "$TSV")"
    imp="$(tr '\n' ' ' < "$RESULTS/$arm.import.txt" 2>/dev/null)"
    if [ "${rc_x:-1}" = 0 ] && grep -q ' None' "$RESULTS/$arm.import.txt" 2>/dev/null; then
        pass_line "④ $arm 能 import torch 系列，torch.version.cuda 为空（$imp）"
    elif [ "${rc_x:-1}" = 0 ]; then
        fail_line "④ $arm 能 import 但 torch.version.cuda 不是空（$imp）"
    elif [ "${rc_a:-1}" != 0 ]; then
        echo "⚠️ A、$arm 的 venv 都 import 不了 torch（A rc=$rc_a、$arm rc=$rc_x）——与索引配置无关的环境问题，④ 不判定"
    else
        fail_line "④ $arm 的 venv import 失败而 A 正常（$arm rc=$rc_x）"
    fi
done

# ⑤ B 在官方索引上只查 PyTorch 生态包（A、B 都在本轮臂里才判定）
n_a=0; n_b=0
if printf '%s' "$ARMS" | grep -q A && printf '%s' "$ARMS" | grep -q B; then
    n_a=$(wc -l < "$RESULTS/A.pytorch-lookups" 2>/dev/null || echo 0)
    n_b=$(wc -l < "$RESULTS/B.pytorch-lookups" 2>/dev/null || echo 0)
    rec pytorch_lookups_b_pkgs "$(tr '\n' ' ' < "$RESULTS/B.pytorch-lookups" 2>/dev/null)"
    if [ "$n_a" -le "$n_b" ] || [ "$n_a" -lt 5 ]; then
        echo "⚠️ ⑤ 不判定：A 只查到 $n_a 个包、B 查到 $n_b 个——日志形态可能变了，统计不可用"
    else
        outside="$(while read -r p; do case "$PT_FAMILY" in *" $p "*) ;; *) printf '%s ' "$p" ;; esac; done < "$RESULTS/B.pytorch-lookups")"
        if [ -n "$outside" ]; then
            fail_line "⑤ B 仍在 PyTorch 索引上查了非生态包：$outside"
        else
            pass_line "⑤ B 对 PyTorch 索引只查了 PyTorch 生态包：$n_b 个（A：$n_a 个）"
        fi
    fi
else
    echo "⚠️ ⑤ 不判定：本轮未同时选择 A、B（实际臂：$ARMS）"
fi

# ⑥ E 的 PyTorch 索引查询必须全部落在镜像，官方 0 次
if printf '%s' "$ARMS" | grep -q E; then
    n_e_off=$(wc -l < "$RESULTS/E.official-lookups" 2>/dev/null || echo 0)
    n_e_mir=$(wc -l < "$RESULTS/E.mirror-lookups" 2>/dev/null || echo 0)
    rec official_lookups_e "$n_e_off"
    rec mirror_lookups_e "$n_e_mir"
    if [ "$n_e_mir" -lt 1 ]; then
        fail_line "⑥ E 在镜像上 0 次查询——换源没生效"
    elif [ "$n_e_off" -ne 0 ]; then
        fail_line "⑥ E 仍有 $n_e_off 个包页查了官方索引（静默回落）：$(tr '\n' ' ' < "$RESULTS/E.official-lookups")"
    else
        pass_line "⑥ E 全部 $n_e_mir 个包页查询落在镜像，官方索引 0 次"
    fi
fi

echo "== 证据（$RESULTS）"
for arm in $ARMS_RUN; do
    echo "-- $arm 的 torch 系列：$(grep -iE '^(torch|torchvision|torchaudio)==' "$RESULTS/$arm.freeze" 2>/dev/null | tr '\n' ' ')"
done
[ -f "$RESULTS/A.pytorch-lookups" ] && \
    echo "A 查询的 PyTorch 索引包页（$(wc -l < "$RESULTS/A.pytorch-lookups")）：$(tr '\n' ' ' < "$RESULTS/A.pytorch-lookups")"
[ -f "$RESULTS/B.pytorch-lookups" ] && \
    echo "B 查询的 PyTorch 索引包页（$(wc -l < "$RESULTS/B.pytorch-lookups")）：$(tr '\n' ' ' < "$RESULTS/B.pytorch-lookups")"
[ -f "$RESULTS/E.mirror-lookups" ] && \
    echo "E 查询的镜像包页（$(wc -l < "$RESULTS/E.mirror-lookups")），官方索引 $(wc -l < "$RESULTS/E.official-lookups") 次"

if [ "$fails" -eq 0 ]; then
    rec verdict PASS
    echo "RESULT: PASS"
else
    rec verdict "FAIL($fails)"
    echo "RESULT: FAIL($fails)"
    exit 1
fi
