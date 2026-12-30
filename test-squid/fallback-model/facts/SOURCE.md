# SOURCE / Provenance（fallback-model）

- Facts 单一来源：extract.py（仅本地；需 helm、PyYAML、/bin/sh）。CI check.py 只读 facts/snapshot.json（无 helm/网络/第三方依赖）。
- enabled 基线：opensourceways/ascend-ci-deployment 分支 feat/remove-rust-fallback（PR #3654），提取时 head = 9892d9de104a96e313291199ff34e3aad6e8db01（含 2026-12-30 #3657 follow-up：非白名单 3xx 经 /__passthrough 透传、$saved_uri 无条件初始化、/__passthrough internal+空 Location 502 兜底；前序 1387fce60、0d495e8e8 = 移除 rust/crates 并重新启用）。范围：PyTorch download.pytorch.org + mirror.sjtu.edu.cn 默认 input；hk-001 追加 mirrors.huaweicloud.com pypi（第三 input 开关）；rust/crates 已移出 fallback。
- disabled/回滚基线：origin/main = 2e7d90b86（PR #3656 将 17 份集群配置 enabled 置 false）。由 80 组合中的 fallback=false 16 个变体覆盖，不单独跑 render。
- **PR #3654 已合并入 main**（`9892d9de1`；当前 origin/main `b4f26f60`，与 9892d9de1 在 fallback 相关文件及 source_files diff 为空；check_drift 对 main archive 通过）。facts 保留 baseline 9892d9de1；若后续 main 的 fallback 语义变化，再从 main 重新运行 extract.py 并更新本文件/README/declared。
- 提取方式（不触碰任何既有 worktree）：

    tmp=$(mktemp -d)
    git -C ascend-ci-deployment archive 9892d9de104a96e313291199ff34e3aad6e8db01 | tar -x -C "$tmp"
    python3 test-squid/fallback-model/extract.py --deployment-root "$tmp" \
      --source-commit 9892d9de104a96e313291199ff34e3aad6e8db01 \
      --out test-squid/fallback-model/facts/snapshot.json --semantic-diff
    rm -rf "$tmp"

- 渲染范围：chart 默认值 + 80 开关组合（fallback on/off × profile × 第三 input × pytorchWheel × mirror × pytorchIndex × gitCdn），去重后 6 个 squid artifacts / 8 个 nginx artifacts / 15 个 helper artifacts（sanitized decisions）；16 集群矩阵由 ArgoCD leaf/appset valueFiles/inline + gy-006 helm-CLI 特例解析；values-wlcb-002.yaml 作为未引用 fixture 与 inline wlcb-002 对齐。
- 脱敏：不提交 raw squid.conf/nginx.conf、注释、镜像 tag、无关 values、Secret/凭据；只保留 ACL/链/码集/白名单/sub_filter/缓存/helper 决策/集群矩阵等派生事实；helper rewrite 的 git-cdn/gh-proxy 目标替换为 <git-cdn> / <gh-proxy> 占位；render 命令与源文件 sha256 存于 facts/snapshot.json provenance。
- 生成环境：本地 helm v4.3.0+gbec5b06（helm version --short）；chart version 0.1.46；helm 版本只影响 provenance/归一化前渲染，不影响语义 facts（extract 只取 ConfigMap 数据并严格解析）。
- Source hashes：见 facts/snapshot.json provenance.source_files（chart 模板/values/AGENTS/ADR + 实际引用 cluster-values/values 文件）。
- 本次刷新时 PR #3654 head 为 9892d9de1；现已并入 main（b4f26f60 与 9892d9de1 在 fallback 语义/源文件上一致）。后续 main 若改 fallback 配置，重新 fetch main 并按上法刷新。
