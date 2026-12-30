---
name: "squid-fallback-model"
description: "验证 squid.fallbackProxy 回退链时调用：从 ascend-ci-deployment 渲染配置提取/刷新 fallback 模型（facts），运行 M1 离线穷举检查（路由/ACL、链顺序、2^n 失败组合、3xx/跟随/循环、sub_filter/#sha256/链接闭包、companion、helper 分区、缓存分类、80 开关组合+16 集群+变异测试），必要时跑 W12 手动运行时 hash/消费者 oracle 与本地 nginx 故障注入；并同步 declared 语义契约与 skill/文档。用户要验证‘第一级能装、第二级回退也能装’、形式化覆盖所有组合、新增 input/tier/path、处理模型漂移/M1/W12 结果或问模型与实际配置一致性时调用。"
---

# Squid fallback 模型：提取、验证与漂移处理

配套：父仓 squid-fallback-onboarding（设计/接入/发布/回滚）、squid-test（套件触发）、ADR 0090（ascend-ci-deployment/docs/adr/0090-squid镜像源回退代理.md）、事故 issue https://github.com/opensourceways/ascend-ci-deployment/issues/3655 、PR #3654 https://github.com/opensourceways/ascend-ci-deployment/pull/3654 （已合并，9892d9de1 进 main；当前基线 head 9892d9de1）、#3657 修复。
本 skill 位于 squid-gha-integration-test 仓库；模型入口 test-squid/fallback-model/（M1=离线模型校验，W12=手动运行时 hash/消费者 oracle）。

## 1. 何时用 / 不适用

用：
- 修改/评审 ascend-ci-deployment 的 fallbackProxy（input/tier/path/3xx/链接归一化/缓存/helper/集群开关/profile）后，验证“第一级/第二级都能装、失败码/跟随/缓存/分区无回归”；
- 新增/删除 input、tier、path、sub_filter、companion（.sha256/.metadata）、follow 白名单、回退码集、集群 values/inline；
- M1（fallback-model）或 W12（fallback-e2e）失败、reviewer 质疑模型与实际配置/行为一致；
- 事故复盘（2026-12-29 rustup manifest/.toml.sha256、2026-10-31 PEP658 metadata）补通用守卫。

不适用/不替代：
- 不能替代 W8（真实客户端路径+上游可达）、W10（hk pypi 安装）、W11（rust manifest/.sha256）、W1 parity、K 系列缓存探针、生产 runner 批量验证；
- 不做集群变更/发布/回滚（见 squid-fallback-onboarding、release-rollback）；M1 无网络/无 helm；W12 只读、不杀主 tier/不改集群。

## 2. 事实来源、provenance、不得手改 facts

- 单一来源：extract.py（本地 helm 渲染 ascend-ci-deployment -> 规范化 semantic facts）。facts/snapshot.json 禁止手改；check_drift.py 只比较 semantic_hash + provenance 源文件 sha256。
- enabled 基线：PR #3654 分支 feat/remove-rust-fallback head 9892d9de1（含 #3657 + follow-up：/__passthrough internal、空 Location 502、$saved_uri 无条件初始化）；disabled/回滚基线 origin/main 2e7d90b86（#3656）由 fallback=false 16 变体覆盖。详见 test-squid/fallback-model/facts/SOURCE.md。
- #3654 已合并入 main（9892d9de1；main b4f26f60 的 fallback 相关文件与之一致，check_drift 通过）：facts 保留 9892d9de1；仅当 main 的 fallback 语义变化时重新 extract 并更新 SOURCE/README，语义有变则按 §4 更新 declared。
- 脱敏：facts 只放派生事实（ACL/链/码集/白名单/sub_filter/缓存/helper 决策/集群矩阵），不含 raw squid.conf/nginx.conf、注释、镜像 tag、无关 values、Secret；git-cdn/gh-proxy 目标为占位符。不要把私有仓 raw 配置或凭据贴进公开 repo/PR。
- declared/expectations.json 是独立人工语义契约（链/码集/白名单/允许前缀/companion/缓存分类/集群矩阵/residual allowlist），不是配置副本；facts 与 declared 互相校验；禁止把 checker 失败自动同步成 declared。

## 3. 前置工具

- 刷新 facts（本地/父工作区）：helm v3+（实测 v4.3.0）、PyYAML、/bin/sh、git（可 archive）；git -C ascend-ci-deployment archive <commit> | tar -x 到临时目录（不触碰既有 worktree）。
- 运行 M1：仅 Python 3 stdlib（ubuntu-latest 自带；无需 pip/pytest/helm/网络/squid/docker）。
- W12：需注入 squid 的 runner（默认 gy-006；PR 分支需 workflow_dispatch）；不新增 workflow_dispatch input（25/25 已满），只复用 only 别名 m1/fallback-model、w12/fallback-e2e。
- 编号：M1=离线模型（PR 必跑 job fallback-model，ubuntu-latest）；W12=手动运行时 oracle（job fallback-e2e，fromJSON(inputs.runner)，仅 workflow_dispatch only=w12/fallback-e2e）。W9/W10/W11 已被 open PR #59/#60/#62 占用，不要抢号。

## 4. 更新模型步骤（extract -> drift -> declared -> check -> mutations -> 文档）

1. 读源：ascend-ci-deployment 目标 ref 的 chart/templates/fallback-proxy-nginx-conf*.yaml、configmap.yaml、values.yaml、cluster values、tests/test_squid_source_fallback.py、ADR 0090/AGENTS、PR #3654 说明；核对 head（git ls-remote origin refs/heads/feat/remove-rust-fallback；当前基线 9892d9de1）。
2. 刷新 facts（一条命令）：
   python3 test-squid/fallback-model/extract.py --deployment-root <archive-dir> --source-commit <sha> --out test-squid/fallback-model/facts/snapshot.json --semantic-diff
   - 只改注释/镜像 tag/无关 values：重跑后 --semantic-diff 输出 none（仅 provenance/source hash 变化）-> 提交 provenance 更新即可，无语义 churn；
   - 语义变化：diff 显示 clusters/variants/artifacts 变化 -> 进入第 3 步。
3. 更新 declared（仅语义变更）：declared/expectations.json 增改 chains / class_to_chain / chain_codeset / code_sets / follow required_groups+required_hosts+outside_targets / sub_filter rules+servers / companions pairs / cache classes+immutable_file/pip_metadata / clusters expected / switch_grid / residual_allowlist（每条带 reason/tracking）。
4. strict 扩展：若 extractor/check 报 unsupported/unknown/Extend，按报错指引扩展 fbmodel/nginx.py、fbmodel/squid.py、fbmodel/simulator.py、fbmodel/corpus.py，并补 tests/test_parser.py 或对应测试；不要放宽/跳过未知项让检查变绿。
5. 跑 M1：python3 test-squid/fallback-model/check.py（hard invariants 全绿；residual 全在 allowlist；mutations 13/13 检出；report 给出 matrices/coverage）。本地快速迭代可 --no-mutations；修复 residual 后可用 --strict-residuals。
6. 核对 drift（本地）：python3 test-squid/fallback-model/check_drift.py --deployment-root <root> --semantic-diff（需 helm+PyYAML；只比较 semantic_hash 与源文件 sha256）。
7. 运行时证据（可选/发布前）：W8（已有）；W12 手动 only=w12（hash/消费者/外链/跨 tier）；gy-006 sidecar access.log 对照（upstream_status/upstream/status）；本地 nginx harness（见 local_harness/README.md，未随本 PR 完整交付）。
8. 文档/收尾：更新 README/SOURCE、CASES（M1/W12）、META（R25/R26）、PR body（residual/未运行项/合并顺序）；不合并（需明确授权，见父仓 merge-approval）。

### 只刷新 facts vs 必须更新 declared/模型

| 改动 | 动作 | facts 语义变化 |
|---|---|---|
| 注释、文档、镜像 tag、资源/存储、fallback 无关 values | extract 刷新 provenance | 否 |
| 集群开关/profile、input host/path、tier、码集、follow 白名单、sub_filter、缓存/helper 规则、companion、第三 input | extract -> declared -> corpus/parser（如新元素）-> check+mutations | 是 |
| 合并/切换基线 commit | 重新 extract + 更新 SOURCE/README 的 ref/commit | 视语义 |

## 5. 新增 input / tier / path / companion 清单

1. 按父 skill（squid-fallback-onboarding）列 situation/parity 矩阵；corpus.py 增加 URL 类（含边界：无斜杠/大写/无尾/.metadata/.sha256/query）。
2. declared：chains + class_to_chain + chain_codeset + follow required_groups/required_hosts；sub_filter rules/servers；companions pairs；cache classes；clusters/switch_grid（若新增集群/开关）。
3. extract 重跑；helper 新分支 URL 加入 corpus.HELPER_URLS（否则 extract 报 helper decision missing，按指引加）。
4. 若新 location/指令/变量：扩展 parser/simulator 并补 parser fixture；strict 失败即指引。
5. 跑 check；新增 residual 必须显式 reason/tracking（尽量不加；能修则修）。
6. W12 用真实 URL 抽样（index -> #sha256 -> 对象 -> metadata -> 跨 tier -> pip/uv）；W8/W10/W11 按原 scope 补；PR body 写清第一/第二级验证分层。
7. 更新 README/SOURCE 的基线/覆盖。

## 6. 故障注入 / hash oracle 操作

- M1 穷举：每条链全部 2^n tier 失败/成功掩码断言“第一成功 tier/尝试前缀/不越级/全失败”；状态矩阵覆盖 200/206、400-599、418/499、502/503/504、timeout->504；对象/metadata 字节不被 sub_filter；每个 tier 作为第一成功时 index 链接闭包 + 对象成功（I-V1）。这是“第一级/第二级都能装”的模型层证据。
- W12（手动、只读）：gh workflow run test-squid.yaml ... -f only=w12；脚本：X-Fallback-Proxy 策略探测（非 fallback exit 2 SKIP）-> filelock index（cache-buster/no-cache）-> 链接 host 闭包（files.pythonhosted 记 WARN residual；未知 host FAIL）-> #sha256 存在性 -> 抽样小对象 hash -> PEP658 metadata 非 HTML/hash -> mirror/ftp 直连跨 tier hash 一致 -> pip download / uv install（hash 违规 FAIL，网络/工具 WARN）。证据 artifact test-squid-fallback-e2e。
- 本地 nginx harness（后续/可选）：真 nginx + mock TLS（X-Mock-Tier、upstream_status 如 502 : 200）+ 真实 pip/uv；抽样对账模型 predicted attempts；不纳入 PR CI。
- 生产日志：gy-006 /var/log/fallback/access.log JSON（host/uri/status/upstream/upstream_status）；#3657 后 uri 用 $saved_uri；access.log 只读，不修改集群；缓存判定需 cache-buster/no-cache（旧 HIT 不算通过）。
- 不得声称：M1 证明了真实 nginx/squid/上游；W12 在线上验证了“主 tier 失败回退”（runner 无权强杀 tier）；真实 hash 全量覆盖（只抽样）。

## 7. 常见坑

- 3xx：白名单外经 /__passthrough 透传 302（#3657 修递归 500，但仍是 residual）；#3657 follow-up 后 /__passthrough 为 internal + 空 Location 502 兜底；白名单内无显式跳数，循环依赖 nginx 10 次->500；终态/R2 分支 3xx 直接透传；sub_filter 只归一化 R2/ftp/mirror，DPO/pypi.org 回退页 files.pythonhosted 是外链 residual；mirror 输入回退页切 download.pytorch.org（host/cache-key 漂移）。
- companion：.whl.metadata 落 location / 仅 DPO（不在 mirror 链）；PEP658 metadata 为 binary/octet-stream，默认 sub_filter_types=text/html 不命中；不要用“看起来像 HTML”的 mock 当成真实内容类型。
- ACL/nginx：mirror ACL 用 -i 但 nginx ~ 大小写敏感；无尾斜杠/大写路径落 location /；download.pytorch.org 是整域 ACL（非仅 /whl/cpu）；/__passthrough 为 internal，外部直接访问落 location /（不再暴露 302 空 Location；旧 residual 已移除）。
- sub_filter：只有 text/html 生效；location 级 proxy_set_header 会覆盖 http 级继承 -> 需显式 Accept-Encoding ""；上游压缩则不改写；hash/query/root-relative 必须保留（不要只 grep 目标前缀）。
- 缓存：refresh_pattern 首匹配；cache deny 优先；.whl 长 TTL 有 ignore-reload/override-expire/ignore-no-store；pip_metadata deny 仅防缓存不保同链；/pypi-packages/.zip 等落 catch-all（受源站 max-age 影响）；不要全局剥 Cache-Control/Expires。
- 私有仓/CI：ascend-ci-deployment 私有，integration 公开 CI 不能直接拉取；facts 快照由本地 generate；ubuntu-latest 上 M1 纯 stdlib、零网络；fallback-e2e 需注入 squid 的 runner（默认 gy-006），ubuntu-latest 不适用。
- 编号/输入：W9-W11 已被 open PR 占用；不新增 25 个以外的 workflow_dispatch input；PR 与 #59/#60/#61/#62 改同文件（CASES/AGENTS/workflow），rebase 后保持增量最小。
- 上游漂移：2026-12-30 实测 DPO filelock 页为 files.pythonhosted 绝对链接（ftp 页为 /pypi-packages/）；W8 A1 的 /pypi-packages/ 断言在 hk official-first/DPO 路径可能失效，需用 observed/W12 核验，不要写死内容。
- 私有信息：不要把 raw nginx/squid 配置、注释、内部 git-cdn/gh-proxy host、凭据放进公开 facts/skill/PR。

## 8. 验收 checklist

- [ ] facts 由 extract.py 生成；SOURCE/README 记录 source_ref/source_commit（#3654 已合并入 main 9892d9de1；main 语义变化时已重提）；
- [ ] --semantic-diff 已 review；无手改 facts/snapshot.json；declared 已同步语义契约；
- [ ] check.py 通过：hard_failures=0；residuals 全在 allowlist（当前 7 条）；mutations 13/13 检出；覆盖率/矩阵计数见 report；
- [ ] strict 扩展：无静默未知项；新增 parser/simulator 有 fixture/test；
- [ ] W8/W10/W11 未被重复/破坏；W12（如运行）hash/外链/#sha256 结果与 observed/WARN 记录；
- [ ] CASES/META/README/SOURCE/PR body 更新；residual/未运行项/冲突与合并顺序写明；
- [ ] 不合并 PR（需明确授权）；不部署/不改集群。

## 9. 局限 / Not Promised

- 有限抽象模型检查，不是 nginx/squid 实现或完整 HTTP 空间的形式化证明；正则 PCRE vs Python re、header 继承、内部重定向 10 次、压缩/mid-body 超时需真实 harness/线上证据。
- 不证明真实上游内容/字节 hash/mirror 同步/TLS/CA/缓存 HIT/TTL/sidecar 启动 DEAD/并发/滚动；W12 仅抽样且手动。
- facts 快照可能滞后于私有部署仓 HEAD（CI 无法校验）；必须按本 skill 刷新；#3654 已合并入 main（9892d9de1，当前 main 语义一致），后续 main 语义变化时重提。
- W12 依赖网络与工具（pip/uv 缺失/限流 WARN/SKIP）；不杀主 tier，不能替代本地故障注入。

## 10. 与父 skill 分工 / 参考

- 设计/接入/host 矩阵/3xx 处理/部署/回滚：父仓 squid-fallback-onboarding；测试套件触发/结果解读：squid-test；结果台账：test-squid/CASES.md M1/W12。
- 参考范式：git-cdn 的 302/冷启动状态机与集成守卫同思路（父仓 git-cdn-test/git-cdn-develop skill）；2026-12-29 事故 issue #3655、ADR 0090；#3657 /__passthrough 修复；2026-10-31 PEP658 metadata 事故（cache deny pip_metadata）。
- 模型实现：test-squid/fallback-model/README.md、facts/SOURCE.md、declared/expectations.json、fbmodel/、tests/。
