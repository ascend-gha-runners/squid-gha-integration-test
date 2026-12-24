#!/usr/bin/env bash
# =============================================================================
# repro-gitcdn-upstream-matrix.sh —— 上游矩阵：同一组断言 × 每个已部署上游
#
# 背景（git-cache-http-server#58 / CAP-07）：集群里同时存在 github（gh-proxy 或直连）、
# gitcode、atomgit、gitee、codehub 五类上游实例。它们的行为不一样，不能用一个仓库
# 代表全部；而 mock 只覆盖 HTTP 契约，真实 pack 传输与缓存命中必须在集群内测。
#
# 每个上游跑三个断言（全部经集群内 git-cdn 基址，不经过 squid）：
#   ① info_refs：GET <base><repo>.git/info/refs?service=git-upload-pack 期望 200
#   ② clone    ：git clone --depth 1 成功，且 HEAD 可解出 commit
#   ③ warm     ：再 clone 一次（同一目录删除后重来），记录冷/热耗时
#
# 输出 TSV：id	upstream	case	status	seconds	note
#   status: PASS / FAIL / SKIP（基址未配置、实例不可达时不判红，只留档）
#
# 退出码：0 = 无 FAIL；1 = 有 FAIL；2 = 全部 SKIP
#
# 可覆盖环境变量：
#   UPSTREAMS="github gitcode"            要跑的上游（空格分隔）
#   GIT_CDN_BASE / GIT_CDN_GITCODE_BASE / GIT_CDN_ATOMGIT_BASE /
#   GIT_CDN_GITEE_BASE / GIT_CDN_CODEHUB_BASE
#   REPO_GITHUB / REPO_GITCODE / REPO_ATOMGIT / REPO_GITEE / REPO_CODEHUB
#   CLONE_TIMEOUT（默认 180s）/ RESULTS_DIR
#
# 注意：atomgit/gitee/codehub 的实例在 gy-001/gy-002/wlcb-001 的 git-cache 命名空间，
#       默认基址为空 → 记 SKIP，需要在对应集群 dispatch 时显式传基址。
# =============================================================================
set -uo pipefail

UPSTREAMS="${UPSTREAMS:-github gitcode}"

# 覆盖语法：REPOS_OVERRIDE="gitcode=owner/repo,atomgit=owner/repo"
#           BASES_OVERRIDE="atomgit=http://...,gitee=http://..."
for kv in $(echo "${REPOS_OVERRIDE:-}" | tr ',' ' '); do
  case "$kv" in
    *=*) up=${kv%%=*}; export "REPO_$(echo "$up" | tr '[:lower:]' '[:upper:]')=${kv#*=}" ;;
  esac
done
for kv in $(echo "${BASES_OVERRIDE:-}" | tr ',' ' '); do
  case "$kv" in
    *=*) up=${kv%%=*}; export "GIT_CDN_$(echo "$up" | tr '[:lower:]' '[:upper:]')_BASE=${kv#*=}" ;;
  esac
done
GIT_CDN_BASE="${GIT_CDN_BASE:-http://git-cdn-service.git-cdn.svc.cluster.local:8000/}"
GIT_CDN_GITCODE_BASE="${GIT_CDN_GITCODE_BASE:-http://git-cdn-service.git-cdn-gitcode.svc.cluster.local:8000/}"
GIT_CDN_ATOMGIT_BASE="${GIT_CDN_ATOMGIT_BASE:-}"
GIT_CDN_GITEE_BASE="${GIT_CDN_GITEE_BASE:-}"
GIT_CDN_CODEHUB_BASE="${GIT_CDN_CODEHUB_BASE:-}"

REPO_GITHUB="${REPO_GITHUB:-octocat/Hello-World}"
REPO_GITCODE="${REPO_GITCODE:-cann/catlass}"
REPO_ATOMGIT="${REPO_ATOMGIT:-}"
REPO_GITEE="${REPO_GITEE:-}"
REPO_CODEHUB="${REPO_CODEHUB:-}"

CLONE_TIMEOUT="${CLONE_TIMEOUT:-300}"
RESULTS_DIR="${RESULTS_DIR:-/tmp/test-gitcdn-upstreams}"
WORK="${WORK:-/tmp/gitcdn-upstream-matrix}"
mkdir -p "$RESULTS_DIR" "$WORK"
TSV="${RESULTS_DIR}/upstreams.tsv"
: > "$TSV"

row() { # id upstream case status seconds note
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" | tee -a "$TSV"
}

base_of() {
  case "$1" in
    github)  echo "$GIT_CDN_BASE" ;;
    gitcode) echo "$GIT_CDN_GITCODE_BASE" ;;
    atomgit) echo "$GIT_CDN_ATOMGIT_BASE" ;;
    gitee)   echo "$GIT_CDN_GITEE_BASE" ;;
    codehub) echo "$GIT_CDN_CODEHUB_BASE" ;;
    *)       echo "" ;;
  esac
}

repo_of() {
  local var="REPO_$(echo "$1" | tr '[:lower:]' '[:upper:]')"
  echo "${!var:-}"
}

run_upstream() {
  local up="$1" base repo id
  base="$(base_of "$up")"
  repo="$(repo_of "$up")"
  id="up-${up}"

  if [ -z "$base" ] || [ -z "$repo" ]; then
    row "$id" "$up" info_refs SKIP 0 "基址或仓库未配置（该实例可能在其他集群）"
    return
  fi

  # ① info/refs
  local code
  # 必须带 git UA：git-cdn 会把非 git 的浏览器请求 308 回上游（redirect_browsers）
  code=$(curl -sS -A 'git/2.43.0' -o /dev/null -w '%{http_code}' --max-time 20 \
    "${base}${repo}.git/info/refs?service=git-upload-pack" 2>/dev/null) || code="000"
  if [ "$code" = "200" ]; then
    row "$id" "$up" info_refs PASS 0 "GET=${code}"
  else
    row "$id" "$up" info_refs FAIL 0 "GET=${code}"
    return
  fi

  # ② clone（冷）
  local dir="${WORK}/${up}-cold"
  rm -rf "$dir"
  local start end secs
  start=$(date +%s)
  if timeout "$CLONE_TIMEOUT" git clone --depth 1 "${base}${repo}.git" "$dir" \
      >"${RESULTS_DIR}/${up}-cold.log" 2>&1; then
    end=$(date +%s); secs=$((end - start))
    if git -C "$dir" rev-parse HEAD >/dev/null 2>&1; then
      row "$id" "$up" clone PASS "$secs" "depth=1"
    else
      row "$id" "$up" clone FAIL "$secs" "clone 成功但 HEAD 不可解析"
    fi
  else
    end=$(date +%s); secs=$((end - start))
    row "$id" "$up" clone FAIL "$secs" "见 ${up}-cold.log"
    return
  fi

  # ④ PR ref 命名空间取证（GitHub/Gitee=refs/pull/*，GitLab 系=refs/merge-requests/*）
  #    只留档、不判红：仓库没有 PR ref 时两者都是 0，说明不了命名空间。
  local ls pull nmerge
  if ls=$(timeout "$CLONE_TIMEOUT" git ls-remote --refs "${base}${repo}.git" \
      2>"${RESULTS_DIR}/${up}-lsremote.log"); then
    pull=$(printf '%s\n' "$ls" | grep -c 'refs/pull/' || true)
    nmerge=$(printf '%s\n' "$ls" | grep -c 'refs/merge-requests/' || true)
    if [ "$pull" -gt 0 ] || [ "$nmerge" -gt 0 ]; then
      row "$id" "$up" ref_namespaces PASS 0 "pull=${pull} merge_requests=${nmerge}"
    else
      row "$id" "$up" ref_namespaces SKIP 0 "无 PR ref，命名空间未取证"
    fi
  else
    row "$id" "$up" ref_namespaces SKIP 0 "ls-remote 失败（见 ${up}-lsremote.log）"
  fi

  # ③ 再来一次（热路径；服务端应命中缓存）
  rm -rf "$dir"
  start=$(date +%s)
  if timeout "$CLONE_TIMEOUT" git clone --depth 1 "${base}${repo}.git" "$dir" \
      >"${RESULTS_DIR}/${up}-warm.log" 2>&1; then
    end=$(date +%s); secs=$((end - start))
    row "$id" "$up" clone_warm PASS "$secs" "第二次 clone"
  else
    end=$(date +%s); secs=$((end - start))
    row "$id" "$up" clone_warm FAIL "$secs" "见 ${up}-warm.log"
  fi
}

for up in $UPSTREAMS; do
  echo ">>> upstream: $up"
  run_upstream "$up"
done

echo
echo "===== 矩阵结果（$TSV）====="
column -t -s $'\t' "$TSV" 2>/dev/null || cat "$TSV"

fails=$(awk -F'\t' '$4=="FAIL"' "$TSV" | wc -l | tr -d ' ')
passes=$(awk -F'\t' '$4=="PASS"' "$TSV" | wc -l | tr -d ' ')
echo "PASS=${passes} FAIL=${fails}"

if [ "$fails" -gt 0 ]; then
  exit 1
fi
[ "$passes" -eq 0 ] && exit 2
exit 0
