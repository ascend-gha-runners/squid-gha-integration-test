# fallback-model（M1 离线模型 / W12 手动 oracle）

> 把 ascend-ci-deployment 的 fallbackProxy 配置派生为可审查的语义 facts，用纯 Python stdlib 穷举验证回退链、3xx、链接归一化、缓存分类、helper 分区与“第一级/第二级可安装”。模型是有限状态模型检查（条件性证明），真实 nginx/squid/上游与字节 hash 仍由 W8/W12/本地 harness 提供。

## 低维护设计

1. `facts/snapshot.json` 只能由 `extract.py` 生成，禁止手改；`check_drift.py` 只比较规范化 semantic hash 与 provenance 源文件 sha256。
2. facts 只含语义：ACL、链、码集、白名单、sub_filter、缓存规则、helper 决策、集群矩阵；不提交 raw squid.conf/nginx.conf、注释、镜像 tag、无关 values；内部 git-cdn/gh-proxy 目标用 `<git-cdn>` / `<gh-proxy>` 占位。
3. `declared/expectations.json` 只写独立语义契约（链顺序/码集/白名单/允许前缀/companion/缓存分类/集群矩阵/residual allowlist），与 extracted facts 互相校验。
4. strict：遇到未知 server/location/error_page/ACL/tier/变量/指令直接报错并提示扩展点，不静默跳过。
5. CI 零依赖：`check.py` 只用 Python 3 stdlib；ubuntu-latest 上直接 `python3 test-squid/fallback-model/check.py`（无 helm/pip/网络/squid/docker）。本地 `extract.py` 才需要 helm + PyYAML + /bin/sh。
6. 残余显式：已知缺口在 `residual_allowlist` 逐条登记 reason/tracking；M1 报告；`--strict-residuals` 可选收紧。

## 基线（详见 facts/SOURCE.md）

- enabled 基线：opensourceways/ascend-ci-deployment PR #3654 分支 feat/remove-rust-fallback 当前 head `9892d9de1`（含 #3657 非白名单 3xx `/__passthrough` 修复与 `internal;`/空 Location 502 兜底；前序 `1387fce60`、`0d495e8e8`）；默认 2 input（download.pytorch.org、mirror.sjtu.edu.cn）+ hk 第 3 input mirrors.huaweicloud.com pypi；rust/crates 已移出 fallback。
- disabled/回滚：origin/main `2e7d90b86`（#3656 全关）由 `fallback=false` 16 个变体覆盖（无 ACL/peer/nginx/sidecar；helper 按 idx/wheel 恢复 PyTorch 规则）。
- **PR #3654 已合并入 main**（2026-12-30，`9892d9de1`；当前 deployment main `b4f26f60` 与 9892d9de1 在 fallback 相关文件 diff 为空，check_drift 对 main 通过）。facts 仍记录 9892d9de1；仅当 main 的 fallback 语义变化时才重新 extract 并更新 SOURCE/declared。

## 文件

    extract.py                  本地：helm 渲染 16 集群 + 80 开关组合 -> facts/snapshot.json（唯一来源，去注释/脱敏）
    check_drift.py              本地：重提取比对 semantic_hash + provenance source sha256（--semantic-diff）
    check.py                    CI M1 入口：stdlib；完整性 + 不变量/矩阵 + 变异 + report/timings/summary
    facts/snapshot.json         派生语义 facts（不手改）
    facts/SOURCE.md             人读 provenance、刷新流程、脱敏说明
    declared/expectations.json  人工语义契约 + residual allowlist
    fbmodel/                    nginx 子集 parser / squid parser / simulator / invariants / corpus / mutations
    tests/                      unittest（parser fixtures、不变量、矩阵、变异）
    repro-fallback-e2e.sh       ../repro-fallback-e2e.sh（W12 手动运行时 hash/消费者 oracle）
    local_harness/README.md     本地 nginx 故障注入设计（可选，不在 CI）

## 刷新与检查

    # 0) 在父工作区用 archive 渲染（不动别人 worktree）；CI 不需要
    tmp=$(mktemp -d)
    git -C ascend-ci-deployment archive <commit> | tar -x -C "$tmp"
    python3 test-squid/fallback-model/extract.py --deployment-root "$tmp" \
      --source-commit <commit> --out test-squid/fallback-model/facts/snapshot.json --semantic-diff
    rm -rf "$tmp"

    # 1) CI 等价（stdlib；checks ~2s，mutations ~25-30s；本地快速迭代可 --no-mutations）
    python3 test-squid/fallback-model/check.py

    # 2) 本地 drift（重提取；需 helm + PyYAML）
    python3 test-squid/fallback-model/check_drift.py --deployment-root <ascend-ci-deployment-root> --semantic-diff

    # 3) unittest（可选；check.py 已含全部不变量+全部变异）
    python3 -m unittest discover -s test-squid/fallback-model/tests -t test-squid/fallback-model

    # 4) W12 手动（需注入 squid 的 runner，默认 gy-006；不新增 input）
    gh workflow run test-squid.yaml --repo ascend-gha-runners/squid-gha-integration-test \
      --ref <branch> -f only=w12 -f 'runner=["linux-amd64-cpu-2", "gy-006"]'

## 什么时候刷新 facts / 什么时候更新 declared

| 改动 | 动作 | 语义是否变化 |
|---|---|---|
| 注释、文档、镜像 tag、资源/存储、与 fallback 无关 values | 只需重跑 extract 刷新 provenance | 否（--semantic-diff none；仅 provenance diff） |
| 集群增删改开关/profile、input host/path、tier 增删、码集/白名单/sub_filter/缓存/helper 规则、companion | extract -> 更新 declared -> 必要时扩 corpus/parser -> check + mutations；review --semantic-diff | 是 |
| #3654 合并 / 配置分支切换 | 从新 commit extract，更新 source_commit/SOURCE.md；语义变化按上一行处理 | 视改动 |

非语义改动不会造成语义 facts churn：只有 provenance 的 source_files sha256/generated_at 变化，semantic_hash 与 clusters/variants/artifacts 不变。

## 不变量（hard；check.py 必须全绿）

| ID | 内容 |
|---|---|
| I-R1 | 路由/互斥：GET/HEAD 进 fallback peer；POST/CONNECT 不进；fallback 输入不被 helper 改写；helper rewrite 目标不进 fallback ACL |
| I-R2 | ACL 最小性：仅声明输入域/路径；无 CDN/镜像域；第三 input 受开关控制；fallback=false 无 ACL/peer/nginx |
| I-N1 | nginx 分派：server/location 全覆盖、不落默认 server；location / 边界显式登记；/__passthrough 为 internal 精确块（外部请求落 location / 透传，不暴露内部块） |
| I-S1 | 80 开关组合（64 on + 16 off）、16 集群矩阵、fixture 对齐、第三 input 与 server 存在性 |
| I-F1 | 链顺序 = declared（domestic 镜像优先、hk official-first、mirror 输入同 domestic、hw 链） |
| I-F2 | 每条链全部 2^n 失败/成功掩码：第一成功 tier、尝试前缀、不越级、全失败 |
| I-F3 | 码集精确：mirror 400-599 排 418/499；PyTorch 502/503/504；3xx 不在回退码集；error_page 只允许三种码集 |
| I-F4 | 终态/不误回退：PyTorch 404/403 透传；418/499 不回退；末级失败原样；不重试成功 tier |
| I-T1 | 3xx：白名单内内部跟随、不透传；白名单外不内部跟随（residual）；terminal 3xx residual；follow 空 Location 经 /__passthrough 守卫返回 502（不再 302 空 Location） |
| I-T2 | 白名单内自循环 10 次内部重定向 -> 500（residual） |
| I-T3 | cache key：fallback=原始 URL（含 query）；helper 改写=目标 URL；HIT 跳过 sidecar |
| I-C1 | sub_filter：仅声明前缀/目标 host；保留 #sha256/query/root-relative；HTML 才生效、compressed 不改写；HTML location 清空 Accept-Encoding；链接 host 闭包（files.pythonhosted residual） |
| I-C2 | companion/byte-exact：metadata 不改写；companion 与主链差异 residual；rust/crates 不进 fallback |
| I-H1 | helper/fallback 分区：fallback 下 PyTorch 抑制；rust/crates 回 helper（mirror=true）/直连（fallback-only）；hk mirror=false 仅 gitCdn 302；fallback=false 恢复 PyTorch helper |
| I-K1 | 缓存分类：refresh_pattern 首匹配/flag、cache deny、immutable_file/pip_metadata、deny 优先级、rust manifest 镜像/直连键 |
| I-V1 | 可安装性模型：每个 tier 作为第一成功时 index 链接闭包 + object/metadata 字节不被改写（真实 hash 由 W12/harness 验证） |

当前 7 条 residual：R-T1-OUTSIDE-3XX-PASSTHROUGH、R-T1-TERMINAL-3XX-PASSTHROUGH、R-T2-FOLLOW-NO-HOP-LIMIT、R-C1-FILES-PYTHONHOSTED-EXTERNAL、R-C1-MIRROR-INPUT-CANONICAL-DRIFT、R-C2-METADATA-DPO-ONLY、R-N1-ACL-NGINX-CASE-BOUNDARY（`R-N1-INTERNAL-PASSTHROUGH-ENDPOINT` 已随 #3657 follow-up 的 `internal;` + 空 Location 502 修复移除）；含义/reason/tracking 见 declared 与 check 报告。

## 变异测试

check.py 内置 13 个变异（改坏 facts 副本）：删 tier、删 503 码、换 tier 目标、删白名单 host、删 Accept-Encoding、把 catch-all 提前、删 ACL path、污染 companion（sub_filter 改写 metadata）、helper 恢复 PyTorch 改写、删第三 input server、删集群、加未知 server、删 pip_metadata deny；断言 checker 报出预期 I-* 失败；漏检即红。当前 13/13 检出。

## CI 与分工

- test-squid.yaml 新增 fallback-model job：PR 必跑，ubuntu-latest，check.py + artifact；summary 映射 M1。fallback-e2e job：仅 workflow_dispatch 且 only=w12/fallback-e2e，fromJSON(inputs.runner)（默认 gy-006，需 squid 代理；ubuntu-latest 不适用）；不新增 input。
- 与 W8/W9/W10/W11 分工：W8 客户端路径+上游可达；W9 gitSmart；W10 hk pypi 安装；W11 rust manifest/.sha256；M1 离线模型/矩阵/变异；W12 手动跨 tier hash/消费者。M1 不重复 W8/W10/W11 的断言。

## strict 扩展指引

1. 新 nginx 指令/变量：扩展 fbmodel/nginx.py + simulator.py 语义，同步 declared，补 tests/test_parser.py。
2. 新 input/tier/path：corpus.py 增加 URL 类/body 形态；declared.chains/class_to_chain/follow/cache 更新；extract 重跑；residual 仅在确认缺口时登记（reason/tracking）。
3. 新 squid ACL/缓存规则：fbmodel/squid.py 解析+引用校验；declared.cache/code_sets 更新。
4. 新 helper 分支：corpus.HELPER_URLS 增加 URL；extract 脱敏 target；I-H1 加断言。
5. 每次：extract --semantic-diff -> check.py ->（可选）check_drift/W12。

## 局限 / Not Promised

- 不是 nginx/squid 实现的形式化证明；模型是有限抽象（URL 类、样例状态、body 模板、80 开关、全部 2^n tier 掩码、白名单/外链目标表）。PCRE vs Python re、header 继承、内部重定向上限、压缩/mid-body 超时需 harness/W12/生产日志佐证。
- 不验证真实上游内容漂移（如 2026-12-30 观测到的 DPO 依赖页 files.pythonhosted 外链）、真实字节 hash、mirror 同步、TLS/CA、squid 缓存 HIT/TTL、sidecar 启动/DEAD、并发、滚动发布。
- facts 来自私有仓本地渲染；CI 无法校验 deployment HEAD，改配置必须按 skill 刷新。#3654 已合并（9892d9de1，main b4f26f60 与之一致）；后续 main 语义变化时再重新提取。
- W12 仅手动触发；网络问题 WARN/SKIP，hash/外链/#sha256 违规判红。local harness 未随本 PR 交付完整实现。
