# 场景设计（两层测试对象 × 两组场景）

> 按 [META.md](./META.md) 元规则推导的场景矩阵。
> 每个场景：独立阶段、失败不传染（R7）、结果写 TSV（R2/R7）。

## 两层测试对象

squid 注入在两种执行形态下必须**都**生效，测试分两层覆盖：

| 层 | 执行形态 | 注入路径 | 差异点（为什么必须分开测） |
|---|---|---|---|
| **runner 层** | workflow job 直接跑在 runner 的 job pod | pod template 的 env（HTTP(S)_PROXY）+ CA env + secret 卷挂载 + postStart 灌系统信任库 | runner 镜像自带 CA 库，postStart hook 可靠 |
| **container 层** | workflow job 声明 `container:` 跑进用户镜像 | 同一套 pod template 应用于 job 容器（`$job`） | **用户镜像的 CA 库形态不可控**（Alpine/Debian/RHEL 各异、可能缺 `ca-certificates` 包）、libc/工具链不同、`update-ca-*` 可能不存在——正是 postStart 兜底逻辑要覆盖的 |

container 层使用与 CI 真实 workload 相同的镜像：
`swr.cn-north-12.myhuaweicloud.com/base_image/ascend-ci/cann:9.0.0-a3-ubuntu22.04-py3.12`，
验证「用户容器里 squid 注入零配置可用」。镜像缺工具（wget/git 等）时记 SKIP 不判失败。
pkg 组另用 openEuler 24.03 基底镜像（dnf/yum 原生形态，见下文 R20）。

## 通用约定

实现为 **GitHub workflow + 单脚本**（runner = squid 注入的 GHA runner）：

```
.github/workflows/test-squid.yaml   # 入口：workflow_dispatch + pull_request
test-squid/run-suite.sh             # 全部场景逻辑（run_timed 阶段计时 + TSV）
```

test-squid.yaml 用多个 job 调同一脚本（runner 层 × container 层各一遍）；summary
job 拉回 artifacts 输出汇总表。git 专题与运维探针另有独立 workflow 承载（见台账
「载体」列，共 7 个 workflow，不再新增）。所有场景通过 run-suite.sh 的阶段函数实现，
不拆独立 case 脚本（专题用例如 store_id 例外，单独脚本但仍挂在 test-squid 的 job 上）。

| 环境变量 | 默认 | 说明 |
|---|---|---|
| `RESULTS_DIR` | `/tmp/test-squid-results` | 结果目录 |
| `LADDER` | `"1 4 8 16"` | 并发度阶梯（R10），dispatch input 可调 |
| `URL_SMALL` | ubuntu-ports noble `Release`（~200KB，稳定） | 小载荷（R6） |
| `URL_MED` | noble main arm64 `Packages.gz`（~1–2MB） | 中载荷（缓存/完整性/并发主载荷） |
| `URL_HEAVY` | files.pythonhosted torch 2.10.0 aarch64 wheel（~146MB） | 大载荷，仅 `HEAVY=1` 启用（R6） |
| `HEAVY` | `0` | 大载荷压测模式开关（R6） |

判定输出统一 TSV（存量阶段为 `phase,seconds,status,group`；K5 已按新口径
`id,phase,status,seconds,note` 试点，其余阶段逐步迁移），
summary job 汇总进 GITHUB_STEP_SUMMARY，artifact 一并上传。

## 用例台账（编号 ↔ 问题 ↔ 脚本入口 ↔ 载体）

一个 case = 一个问题 + 一个编号 + 一个脚本入口 + 一行 timings。编号 = 面 + 序号：

| 面 | 含义 |
|---|---|
| P | 代理基础（连通性、MITM、完整性、失败面、并发、vllm、上游通道） |
| K | 缓存语义（MISS→HIT、陈旧、编码变体、by-hash、store_id、p99 口径） |
| W | 重写/路由（透明重写、insteadOf、CA 注入、git 302、子模块） |
| T | 真实工具链（pip/apt/npm/uv/go/wget/git-lfs、大载荷、dnf/yum） |
| G | git 服务（git-cdn 最新 commit、gitcode clone、未同步 SHA 回源） |
| B | 构建网络（镜像构建外网面） |
| O | 运维探针（出网矩阵、部分克隆过滤） |

层级用后缀（同编号的变体，不另立 case）：`-r` runner 层（默认）、`-c` CANN 容器层、
`-e` openEuler 24.03。载体只有 7 个 workflow，不新增；单跑用 test-squid 的
`only` 白名单（`-f only=k5`），PR 事件恒全跑。

| 编号 | 问题 | 脚本入口 | 载体（workflow / job） | 开关 | 判定 |
|---|---|---|---|---|---|
| P1 | 流量是否真的过 squid（专属痕迹） | `run-suite.sh --mode function` 的 `meta-trace` | test-squid / function、container-function（P1-c） | 默认 | 有 squid 痕迹=PASS，否则 FAIL |
| P2 | http / CONNECT / MITM 证书是否可用 | 同上 `basic-proxy` | 同上 | 默认 | exit=0 且内容非空 |
| P3 | 下载内容完整性 | 同上 `integrity` | 同上 | 默认 | 两次 sha256 一致 |
| P4 | 坏域/拒绝端口是否快速干净失败 | 同上 `failure-face` | 同上 | 默认 | ≤30s 非零退出且后续正常 |
| P5 | GHA artifact 下载是否经 squid | container-function 步骤 `场景 artifact-download` | test-squid / container-function | 默认 | 下载文件 sha256 与上传一致 |
| P6 | 同/异对象并发是否正确（P6a 阶梯 / P6b 异对象 / P6c 混合工具） | `run-suite.sh --mode concurrency` | test-squid / concurrency、container-concurrency（P6-c） | `ladder` | 全部 sha256 一致、0 错误 |
| P7 | vLLM 通信模拟（模型下载 + SSE 并发） | `run-suite.sh --mode vllm` | test-squid / vllm、container-vllm（P7-c） | 默认 | 双通道下载 + 8 并发 SSE 全绿 |
| P8 | 上游通道健康（gh-proxy 延迟 / read_timeout） | `run-suite.sh --mode upstream` | test-squid / upstream | 默认 | p50≤5s（A/B 对照） |
| K1 | 缓存是否 MISS→HIT | `run-suite.sh --mode function` 的 `cache-hitmiss` | test-squid / function | 默认 | HIT=PASS；无头/全 MISS 仅留档 |
| K2 | 索引页 15 天 max-age 是否供旧页 | `run-suite.sh --mode stale-index` | test-squid / stale-index | `stale_index=1` | 真实索引页 HIT/`fwd=stale`/Vary mismatch 判红 |
| K3 | PEP 658 metadata 编码变体是否被缓存毒化 | `run-suite.sh --mode pip-metadata` | test-squid / pip-metadata | `pip_metadata=1` | metadata 出现缓存命中即红 |
| K4 | apt by-hash 不可变索引是否被 deny 误伤 | `run-suite.sh --mode apt-byhash` | test-squid / apt-byhash | `apt_byhash=1` | by-hash 必须 HIT 且哈希==文件名；可变索引不得缓存 |
| K5 | GitCode LFS/Release CDN 的 store_id 去 query 缓存键 | `repro-lfs-storeid.sh` | test-squid / lfs-storeid | `lfs_store_id=1`（单跑 `only=k5`） | 第二发不同签名命中=PASS；任一 phase FAIL 判红 |
| K6 | MISS p95 假慢（broker 长轮询顶爆口径） | `repro-miss-p95.sh` | test-squid / miss-p95、container-miss-p95（K6-c） | 默认 | 全量 p95 落 hold 区间且排除 poll 后健康 |
| W1 | 13 条透明重写规则是否同构 | `run-suite.sh --mode parity` | test-squid / parity | 默认（`stale_strict`） | 规则签名 + 负样本全绿（规则13 兼容旧 gitCdn 302 / gitSmart fallback 200 / 非 gitSmart direct-gh-proxy 200） |
| W2 | gitcode.com → 缓存后端 insteadOf 是否生效并有缓存收益 | `run-suite.sh --mode gitcode --container` | test-squid / gitcode | `gitcode=1`、`gitcode_backend` | 重写生效 + 第二次 clone 命中缓存 |
| W3 | no_proxy × CA 注入矩阵（排他/union/追加、直连域绕行） | `run-suite.sh --mode cabundle` | test-squid / cabundle、container-cabundle（W3-c） | 默认（`bundle_fix`、`np_strict`） | TLS-FAIL / NO_PROXY-MISS 判红 |
| W4 | 各种 git 远端命令是否都走 squid 302 → git-cdn | `repro-git-302.sh` | test-git302 / git302 | 默认 | 真实 git 命令 rc=0 且 redirecting to git-cdn |
| W5 | 子模块是否不被浅克隆截断（腿 D） | workflow 内联 `git submodule` 步骤 | test-submodule-legd / submodule-legd | `submodules`、`repo` | 子模块提交完整可取 |
| W8 | squid.fallbackProxy 回退 input URL 是否全路径回退成功（fallback 输入 = PyTorch `/whl/cpu`、`/pytorch-wheels/`、`/pypi-packages/` 与 mirror.sjtu；hk-001 等 4-input 集群另含 mirrors.huaweicloud pypi；**rust/crates 不在 fallback**，2026-12-29 移除；客户端路径 + 上游 tier 可达性） | `run-suite.sh --mode fallback`（phase `fallback-paths` / `fallback-tiers`） | test-squid / fallback | 默认（单跑 `only=w8` / `only=fallback`） | A：200/206 + `X-Fallback-Proxy: 1` + 内容/归一化全绿；A4 按第 4 input 探测自适应（4-input 正向 header+真实包，3-input 负向直连 200 无头）；B：tier 异常业务码/内容判红，连接不可达/已知 403/404 记 WARN；rust/crates tier 仅作上游直连可达性参考；非 fallback 策略整阶段 SKIP |
| W9 | squid.fallbackProxy.gitSmart 是否按 host 生效（hybrid：gitcode/atomgit upload-pack 走 fallback peer→nginx→git-cdn-gitcode；github 走 gitCdn 302→git-cdn 或 fallback 200）；push/LFS/gitcode release 直连 origin；并实测 GitCode 带凭据 push/LFS/分支删除写链路 | `run-suite.sh --mode git-smart`（phase `git-smart-paths` / `git-smart-bounds` / `git-smart-write`） | test-squid / git-smart | 默认（单跑 `only=w9` / `only=git-smart`；写操作仅 workflow_dispatch 启用 + secret `CQ_GITCODE_TOKEN`，PR 事件恒 0） | 按 host 自适应：gitcode/atomgit upload-pack 必须 fallback（200 + `X-Fallback-Proxy: 1` + 无 Location + git 广告）；github 允许 fallback（200+X-Fallback-Proxy）或 gitCdn 302（301/302/303/307/308 + Location 命中 git-cdn/git-cdn-gitcode，无 fallback 头），裸直连判红；真实 runner gitconfig（运行时移除三 host→git-cdn insteadOf）下 git ls-remote/浅克隆成功，gitcode/atomgit trace 命中 fallback+POST，github gitCdn 302 模式 trace 要求 git-cdn Location/重定向+POST（不要求 fallback 头），origin 不得被改写；partial clone lazy 对象获取按 host 模式断言（gitcode/atomgit fallback；github gitCdn 302 或 fallback），可选 github `--filter=tree:0`（成功计 pass/失败 WARN）；Authorization：github fallback 模式测 token 有效 200/无效 401，hybrid（github=gitCdn 302）改为 gitcode/atomgit 无效凭据 + fallback 头对照（不输出 token）；负向：receive-pack/LFS 无 fallback 头、无 git-cdn Location（直连异常记 WARN）；gitcode release 下载直连 origin（无 fallback 头/无 git-cdn Location；允许 301/302/200/206，302 验 Location 指 file-cdn 或至少非 git-cdn，超时/5xx 记 WARN）；写操作：临时仓带凭据 push/LFS/分支删除/仓库清理（2026-12-30 workflow token 可用：runs 52725622398/52738247615/52744087409 write pass=21 warn=1；push 后 git ls-remote 未即时可见时 API 200 确认并 WARN；删仓 403 `no scopes:delete_projects` 仅 WARN）；非 gitSmart 集群 SKIP |
| T1 | 真实客户端工具链是否零配置跑通 | `run-suite.sh --mode tools` | test-squid / tools、container-tools（T1-c） | 默认 | 各工具 rc=0（缺工具记 SKIP；`tool-hf` 失败亦记 SKIP，见 tools 组） |
| T2 | 大载荷（~146MB wheel 等）工具链 | 同 T1，`HEAVY=1` | test-squid / tools | `heavy=1` | 大载荷下载成功且哈希一致 |
| T3 | dnf/yum 包管理链路（RHEL 系 CA 路径） | `run-suite.sh --mode pkg --container` | test-squid / container-pkg | 默认 | makecache/install 全绿 |
| G1 | git-cdn 是否跟得上上游最新 commit | `repro-gitcdn-latest.sh` | test-gitcdn / gitcdn-latest | `latest=1` 或定时 | 逐仓库 HEAD 可达且未落后 |
| G2 | gitcode clone 性能（容器层） | `gitcode-clone-bench.sh` | test-gitcode-clone / clone-bench | 默认 | 两次 clone 全绿 + 缓存收益 |
| G3 | git-cdn 能否为未同步 SHA 回源 | `repro-gitcdn-unsynced-sha.sh` | test-gitcdn / gitcdn-unsynced | 非 schedule 轮次 | 正向取到该 SHA；`not our ref` 判红 |
| B1 | 镜像构建外网面（子模块/cmake 包/vllm 大 pack/OBS 资产） | `run-suite.sh --mode imagebuild` | test-squid / imagebuild、container-imagebuild（B1-c） | 默认 | 四路全通；vllm clone 按探针确认确实走 git-cdn（旧 302→git-cdn 或 gitSmart fallback 200；两者都不匹配即判红） |
| O1 | 单 runner 出网矩阵（每域 squid vs 直连对照） | workflow 内联 `probe` 函数 | probe-domain / probe | `runner`、`repeat`、`only_domains` | 只出证据 TSV，不判红 |
| O2 | git-cdn 部分克隆的过滤行为 | workflow 内联探针 | probe-gitcdn-filter / probe | 默认 | 只出证据 TSV，不判红 |

## 场景矩阵（run-suite.sh 阶段 ↔ 元规则）

两组场景在**两层对象上各跑一遍**（runner 层与 container 层的 job 名带层后缀）。

### function 组

| 阶段 | 面 | 场景 | 判定 | 规则 |
|---|---|---|---|---|
| `env-snapshot` | — | 代理注入环境快照（只读）：proxy env、CA env、CA 文件存在性 | 留档 | R1 |
| `meta-trace` | — | **squid 专属痕迹检查**：响应必须带 `Cache-Status: squid-cache`（squid 7.x，RFC 9211）或 `Via` 含 `squid` 标识，否则整套测试无效（流量没走 squid；ISP 缓存的 Via 属假阳性） | squid 专属痕迹存在=PASS | R11、R3 |
| `basic-proxy` | F1 | http 明文 GET；https CONNECT 隧道；MITM 证书有效（curl 不加 `-k`） | exit=0 且内容非空 | R1、R2 |
| `cache-hitmiss` | F3 | 同 URL 二连发，解析 `Cache-Status`（miss/hit/mismatch）+ 耗时对照 | HIT=PASS；无头/均 MISS=数据记录 | R1、R4 |
| `integrity` | F4 | 中载荷两次下载 sha256 互比；`HEAVY=1` 加大载荷 | 哈希一致=PASS | R1、R2 |
| `failure-face` | F6 | 坏域名/拒绝端口快速干净失败（**curl 必须 `-f`**：squid 对坏域回 502 错误页，无 `-f` 时 rc=0 属误判）+ squid 存活检查 | ≤30s 非零退出且后续正常=PASS | R1、R7 |

### concurrency 组

| 阶段 | 面 | 场景 | 判定 | 规则 |
|---|---|---|---|---|
| `conc-same-object` | F5 | 按 `LADDER` 阶梯 N worker 同 URL：全部 sha256 一致 + 0 错误（一票否决）→ 记录聚合吞吐/p50 | 正确性=PASS/FAIL；吞吐仅记录 | R8.1、R9、R10 |
| `conc-distinct` | F5 | URL 池 + query 变体绕缓存键，聚合吞吐 | 全部 exit=0=PASS | R8.2、R10 |
| `conc-mixed` | F5 | pip download / git / wget / curl 四类并行 | 四类全绿=PASS | R8.3、R7 |

### vllm 组（mock vLLM 通信，逐 case 对照 vllm-ascend 真实用例）

case 设计以 `vllm-ascend` 仓库真实测试用例为蓝本（逐条对照见下文
「vllm-ascend 真实 case 对照」），origin 为套件自带 mock（`mock-vllm-origin.py`，
纯标准库，确定性生成模型文件）。**流量路径按真实 CI 形态分流**：

- **模型下载过 squid**（对齐真实 #5：CI 用 `VLLM_USE_MODELSCOPE=True`，`vllm serve`
  继承注入的 HTTP(S)_PROXY，模型下载确实过代理——这是真实 CI 里唯一过 squid 的路径）
- **API 通信 127.0.0.1 直连**（对齐真实 #1/#2/#4：server/client 同 pod，API 流量全部
  localhost，从不过代理——旧版强行塞过 squid 测的是不存在的拓扑，且是无缓存头请求
  撞 squid 陈旧缓存事故的根源）

两层各跑一遍（`--mode vllm [--container]`）。

| 阶段 | 面 | 场景 | 判定 | 规则 |
|---|---|---|---|---|
| `meta-trace` | — | 同功能组元自检（验证 runner 注入环境本身） | FAIL 整套作废 | R11、R3 |
| `vllm-model-pull` | F5/F3 | **模型下载形态（真实 #5）**：ModelScope `repo?Revision=$run_tag&FilePath=…` + HF `resolve/$run_tag/` 双通道（Revision 段 run 唯一——真实 ModelScope/HF 的 URL 本就是 Revision/commit 内容寻址，缓存键跨 run 不撞）；元数据顺序拉 + 4 worker 并行权重（2 全量 sha256 对 manifest + 2 Range 半拉断点续传）；热复拉冷拉同 URL 验缓存命中 | 完整性一票否决=PASS/FAIL；命中仅记录 | R8、R2、R4 |
| `vllm-api-stream` | F5/F1 | **OpenAI 兼容 API 形态（真实 #1/#2/#3/#4，127.0.0.1 直连不过 squid）**：8 并发流式 POST（SSE 8 chunk + [DONE] 完整性）+ /v1/models + X-Request-ID 三断言（非流式响应 id=`chatcmpl-{ID}` 回显 endswith、流式 chunk id 透传 + [DONE]、重复 ID 三连发各 200/400——vLLM DuplicateRequestError 形态，allow_400 语义对齐 test_request_id.py 2×2×2 矩阵） | 全绿=PASS | R8.3、R7 |

mock 说明：模型文件按 tag+块序号哈希确定性生成（16MB+8MB 权重），run tag 同时进
**文件内容**与 **URL Revision 段**（内容寻址）→ 同 run 冷拉 MISS、热复拉同 URL 可
观测 HIT、跨 run 缓存键不撞；origin 服务在阶段内起停（失败不传染，R7）；探活与
API 阶段 127.0.0.1 直连（对齐真实拓扑）。本地无代理 env 时 model-pull 自动直连
（只验 mock 逻辑，缓存/代理行为不判）。

#### vllm-ascend 真实 case 对照（2026-10-09 取证 `../vllm-ascend-forked`）

原则：**每条 mock case 必须指到 vllm-ascend 仓库的真实用例**，形态保真优先。
下表保真度为取证时点状态（#1/#3 的偏离已在下文修正清单落地）。

| # | 真实 case | 它做什么 | 我们对应阶段 | 保真度 |
|---|---|---|---|---|
| 1 | `e2e/conftest.py:337,393-445` | RemoteOpenAIServer `vllm serve` 子进程，循环 `requests.get http://127.0.0.1:8000/health` 直到 200（5s 间隔） | `wait_origin` 探活 | ⚠️ 语义同（GET /health 轮询到 200），旧版路径不同：真实是 localhost 直连，我们曾绕 squid 打 pod IP（已修正为直连） |
| 2 | `weekly/single_node/engine_func_test_robot/tests/test_*.py`（temperature/max_tokens/stop 等十几个） | 原生 requests `POST /v1/chat/completions`，断言 200 + SSE [DONE] + finish_reason，绝大多数 stream=True | `vllm-api-stream` 流式 POST | ✅ 形态一致（断言 8 chunk + [DONE]） |
| 3 | `.../test_request_id.py:9,78` | X-Request-ID 透传 + 重复 ID → 400，3 worker，同步+流式 | 非流式 POST 的 X-Request-Id 回显 | ⚠️ 旧版只做了回显半件事，没做重复 ID→400（已补齐三断言） |
| 4 | `features/structured_output/test_openai_api.py:41-75` | openai SDK，32 请求 / 8 worker，流式+非流式混合 | 8 并发流式 POST | ✅ 并发规模直接对齐 |
| 5 | 模型下载：`VLLM_USE_MODELSCOPE=True`（`_e2e_nightly_single_node_models.yaml:85`）→ `vllm serve` 继承 env 内部下载 | ModelScope/HF 客户端路径下载 | `vllm-model-pull`（ModelScope repo API + HF resolve + Range 续传 + 4 并行） | ✅ 下载形态复刻；**真实 CI 里这是唯一存在代理的路径**（`vllm serve` 继承注入的 HTTP(S)_PROXY，下载确实过 squid） |
| 6 | `ut/proxy/test_load_balance_proxy_server.py:26-30` | 他们自己的 load-balance proxy 起在 127.0.0.1:19080，mock 后端 127.0.0.1:19001/19002，脚本化 SSE + 死后端注入 | （无对应——我们用 squid 替代了他们的 proxy 角色） | ⚠️ 真实 proxy 测试全程 loopback，从不按 pod IP 寻址后端 |
| 7 | `one_card/rlhf/`：/sleep /wake_up /pause /resume /metrics 生命周期 | NPU 特有控制面 | 无 | 按约定 mock NPU case 跳过 |

#### 对照暴露的三个偏离（均为旧版 case 设计问题）

1. **#1 探活 + #2/#4 客户端**：真实 case 全部 **localhost 直连**
   （127.0.0.1/localhost:8000/8770），无代理。旧版把 API 流量强行塞过 squid
   （pod IP + `-x`）——测的是真实 CI 不存在的拓扑，且是无缓存头请求撞 squid
   陈旧缓存事故（gy-005/gy003：`TCP_REFRESH_FAIL_OLD_ABORTED` 假阳性探活 →
   POST 打到未就绪 origin 全灭）的根源。
2. **#5 下载**：这条**真实过代理**（env 继承），mock 过 squid 反而是保真的——
   但旧版 URL 跨 run 不变（固定 18081 + 固定路径）而内容跨 run 变（run_tag 只进
   生成字节不进 URL），无缓存头响应撞 cache key → 跨 run 污染。真实 ModelScope
   URL 带 `Revision=`、HF 带 `resolve/{rev}/` 内容寻址段。
3. **#3 X-Request-ID**：真实 case 还断言重复 ID → 400，旧版没做。

#### 修正清单（已实施）

- **api-stream**：base 改 `http://127.0.0.1:$port`、全部请求裸 curl 去 `-x`
  （对齐 #1/#2/#4 真实形态）→ 撞缓存从机制上消失；新增 X-Request-ID 三断言
  （补齐 #3）：非流式 id endswith `chatcmpl-squid-it-req-42`、流式 chunk id
  endswith `chatcmpl-stream-rid-7` + [DONE]、重复 ID 三连发各响应 200/400 均合法
  （allow_400：并发下取决于重复请求是否赶在首个完成前到达）
- **model-pull**：保持过 squid（对齐 #5 真实代理路径）；mock URL 加 run 唯一
  Revision 路径段（`Revision=$run_tag` / `resolve/$run_tag/`，对齐真实内容寻址
  URL）；热复拉改拉冷拉同 URL（旧版用冷拉从未拉过的 `/models/…` 路径——同 run
  内必 MISS，观测到的"命中"全是跨 run 污染）
- **wait_origin**：127.0.0.1 直连探活（对齐 #1）——探活是脚手架不是被测流量，
  直连才不会被 squid 陈旧缓存条目假阳性

### container 层追加检查

| 阶段 | 面 | 场景 | 判定 |
|---|---|---|---|
| `ca-trust` | F4 | 容器内系统信任库是否含 squid CA（`update-ca-trust`/`update-ca-certificates`/raw bundle 三条路径之一生效） | 校验 openssl 验证链无错=PASS |

### parity 组（透明重写同构校验，源自 no-mirror-test tool-17 全量移植）

gy-006 的 squid 启用 `url_rewrite_program`：客户端零镜像配置，官方 URL 服务端透明
重写到镜像站。该组在 runner 层单独跑（重写是 squid 服务端行为，与客户端环境无关，
无需容器层重复）。**内容签名层**判定（runner 不挂 squid-config CM，helper 断言层
不可用——R13 环境边界）；脚本内唯一显式镜像 URL 是负样本（R14）。

**重写策略自适应**（R12 范围注记）：镜像重写是 CN 出口集群的策略；HK 等海外
出口集群直连 origin 更快，**不配置重写属正常**。parity 优先用 fallback sidecar 的
`X-Fallback-Proxy: 1` 响应头识别 `fallback` 策略；无该头时用 crates `config.json`
的 `api/v1/crates`（镜像特征，origin 上不存在）区分 rewrite / direct：

- `rewrite`（CN）：`crates-config-guard` 正向断言——镜像特征必须在（模板漂移报警位，R15）
- `direct`（HK）：`crates-config-guard` 反向断言——镜像特征必须**缺席**（谁错误地
  给海外集群加了重写照样红）；其余检查点保持正向（验证直连内容完整性，魔数/共享
  签名对 origin 同样成立）
- `fallback`（https://github.com/opensourceways/ascend-ci-deployment/pull/3499 全源回退代理）：`crates-config-guard` 正向断言 dl 已改写为
  `static.crates.io/crates`；其余按 rewrite 策略断言（conda→nju、git-cdn 302 等）

**规则13 的 gitSmart 适配（2026-12-30；2026-12-31 hybrid 兼容）**：gitSmart fallback 开启时 github
upload-pack 走 fallback peer → nginx → git-cdn，返回 200 + `X-Fallback-Proxy: 1`（不再 302）；hybrid
（`gitSmart.github=false` + `urlRewrite.gitCdn=true`）下 github upload-pack 走 helper 302→git-cdn，
由下方「302 且 Location 命中 git-cdn（任意 policy）」分支兼容；git-cdn 的
`redirect_browsers()` 对非 git UA 返回 308，因此 `ck_git_rewrite` 探针带
`User-Agent: git/2.43.0`（对齐真实 git 客户端），响应体存 `parity-git-info-refs.body`。
合法落点三种：① 302 且 Location 命中 `git-cdn-service*.svc.cluster.local:8000`（任意 policy，
Location 非 git-cdn 仍判红）；② 200 + `X-Fallback-Proxy: 1` + 响应体含
`# service=git-upload-pack` 广告（gitSmart 路径，随后仍执行 clone 覆盖 POST）；
③ 非 gitSmart 的 200 保持原规则（direct 直连源站 / rewrite-fallback 落 gh-proxy）。
308、非 git-cdn 的 302、无 fallback 头且不满足③的 200、以及 fallback 200 但非 git 广告均判红，
不放松成“任意 200 都过”。`REWRITE_POLICY` 仍由 crates config 探测：rust/crates 移出 fallback 后
gy-006 会显示 `policy=rewrite`，但规则13 独立识别 gitSmart。**W11（rust manifest 与
`.toml.sha256` 一致性）由 PR #62 另行处理，本分支不包含。**

| 检查点 | 规则 | 判定（状态码 + 魔数/内容签名） |
|---|---|---|
| pypi-simple / pypi-packages（动态取真实 wheel） | 规则1/12：索引页 + files.pythonhosted 对象域 | 200/206 + 相对路径或官方 URL |
| gh-archive / gh-release / gh-raw | 规则3/13：gh-proxy 前缀式 | gzip 魔数 `1f8b08` / ELF 魔数 `7f454c46` / 200 |
| gh-git-info-refs / gh-git-clone（`GH_GIT_REWRITE_REPO`，默认 minghuaslab/flash-attention-npu） | 规则13：git smart-HTTP 双端点（`info/refs` GET + `git-upload-pack` POST） | ① 落点断言（GET 带 `User-Agent: git/2.43.0`，`Accept: application/x-git-upload-pack-advertisement`）：合法路径 = 302 且 Location 命中 `git-cdn-service*.svc.cluster.local:8000`（任意 policy）；或 200 + `X-Fallback-Proxy: 1` + 响应体含 `# service=git-upload-pack` 广告（gitSmart，后续 clone 仍执行）；或非 gitSmart 的 200 按原规则（rewrite/fallback 必须命中 gh-proxy 特征 `Server: elb` / `X-Using-Nginx-Controller`，direct 必须不命中且视为源站直连）；308、302 非 git-cdn、无 fallback 头且不满足上述条件的 200 均判红；② `GIT_CONFIG_GLOBAL/SYSTEM=/dev/null` 剥掉 insteadOf 后真 clone（`--depth 1 --filter=blob:none --no-checkout`）成功、HEAD 可解析、origin 未被 gitconfig 重写（否则测的是客户端重写而非 squid） |
| goproxy-list / go-tarball / go-json | 规则5：goproxy.cn 同构 / tarball→dl.google.com / `?mode=json`→golang.google.cn | `^v` / gzip / `"` version` JSON（tool-18 事故回归位，R15） |
| go-json-query / go-json-cn / go-tarball-cn / go-dl-page | 规则5b：`?mode=json` 保留完整 query / 中国镜像入口自我改写规避 / 第二入口 `golang.google.cn/dl/go*` / `/dl/` 下载页边界守卫 | 真 JSON 可解析（`json.load`，2026-09-20 JSONDecodeError 事故形态）/ 真 JSON / gzip `/dl/` 不得命中 `/dl/go*`（200 + HTML） |
| ubuntu-release / ports-release | 规则6：apt host 交换 | `Origin: Ubuntu` |
| npm-doc / npm-tgz | 规则7：registry.npmmirror host 交换 | `"versions"` / gzip |
| crates-index / crates-config / crates-static / crates-static-dl | 规则8：rsproxy sparse index | `"vers"` / `api/v1/crates` 模板漂移守卫（R15，**策略自适应**：rewrite 正向 / direct 反向）/ gzip / 官方 dl 模板 `/crates/<crate>/<version>/download` gzip（2026-12-04 事故回归位） |
| conda-cloud / conda-pkgs / miniconda | 规则9：nju `/cloud/` 前缀重映射 | HEAD 200（repodata 百 MB 级只探头） |
| conda-zst（`<subdir>/repodata.json.zst`，按本机 arch 取 linux-64 / linux-aarch64） | 规则9 落地断言（2026-11-13 verl PR #8007 / job 131758907076 事故：conda 26.x `repodata_use_zst=True` 真拉 60MB zstd 索引，经 squid 卡 8 分 19 秒后读超时 → create 失败） | Range 64KB 真下载：120s 内必须完成（否则判红，复现事故）+ zstd 魔数 `28b52ffd` + 落点 rewrite 策略必须 `server: nginx`（nju）、direct 策略不得是 nginx |
| openeuler-repomd | 规则10：yum host 交换 | `<repomd` |
| rustup-manifest / rustup-init | 规则10a：huaweicloud 固定映射 | `manifest-version` / HEAD 200 |
| NEG conda-nocloud（故意错映射，直连镜像） | R14 负样本 | 期望 404/403：证明判定方法有效 |

### fallback 组（squid.fallbackProxy 回退代理，W8）

被验证系统：https://github.com/opensourceways/ascend-ci-deployment/pull/3499 （chart 0.1.46，
gy-006 revision 171）。`squid.fallbackProxy` 接管以下 input URL（进同 Pod nginx sidecar，
响应带 `X-Fallback-Proxy: 1`）：

1. `https://download.pytorch.org/whl/cpu`（索引、canonical wheel、`/pytorch-wheels/`、依赖页 `/pypi-packages/`）；
2. `https://mirror.sjtu.edu.cn` 的 `/pytorch-wheels/` 与 `/pypi-packages/`（域名 AND 路径 ACL）；
3. （可选，旧称第 4 input，4-input 集群）`https://mirrors.huaweicloud.com` 的 `/repository/pypi/simple/` 与 `/repository/pypi/packages/`，由 `squid.fallbackProxy.mirrorsHuaweicloudPypi.enabled` 单独控制（默认 false，仅 hk-001 等 4-input 集群开启）。

**rust/crates 不在 fallback**（2026-12-29 移出）：`static.rust-lang.org`、`sh.rustup.rs`、
`index.crates.io`、`static.crates.io` 不再由 sidecar 接管；国内镜像集群回 urlRewrite helper
旧行为（rustup → 华为云 `/rustup/`、crates → rsproxy.cn），hk-001 直连官方源。移除原因：rustup
manifest `.toml` 与 `.toml.sha256` 必须同源且逐字节一致，fallback 归一化改写 URL 会触发校验和
不一致事故。其余源仍走 urlRewrite helper（无 fallback）。原 A3（rust/crates 客户端断言）随之
删除并保留 A3 编号空缺；当前旧 chart（rust 仍走 fallback）与新 chart（rust 回 helper/直连）下
W8 均通过（不再校验 rust/crates 路径的 fallback 头）。

策略自适应：脚本用 `X-Fallback-Proxy: 1` 识别 fallback 策略（cache-buster 探测 PyTorch /
mirror.sjtu 两个稳定 fallback input，不依赖已移出的 rust/crates，避免旧缓存干扰）；
rewrite / direct 集群两个 phase 直接 `exit 2` → run_timed 记 SKIP、job 绿。fallback
集群内 A4 再按第 4 input 是否启用自适应：用时间戳 query（cache-buster）+ `Cache-Control: no-cache`
探测 `mirrors.huaweicloud.com/repository/pypi/simple/requests/`，带 fallback 头即 4-input
（正向断言），否则按 3-input 处理（负向断言，不判红）。

**A. 客户端路径**（`fallback-paths`，经 squid → fallback sidecar；`curl -sS` 不加 `-L`）：

| 检查点 | 判定 |
|---|---|
| DPO 输入：`/whl/cpu/` 索引、`/whl/cpu/torch/` 包页、`/pytorch-wheels/cpu/`、`/pytorch-wheels/cpu/torch/` | GET 200 + `X-Fallback-Proxy: 1`；页面不得含 `download-r2.pytorch.org` / `ftp.sjtu.edu.cn` / `mirror.sjtu.edu.cn/pytorch-wheels` 绝对链接 |
| DPO canonical wheel（版本从 `/whl/cpu/torch/` 页面动态解析，取最新 `torch-2.x+.*x86_64.whl`） | Range `0-10` 必须 206（无 3xx 逃逸）+ fallback 头 + ZIP 魔数 `504b0304` |
| DPO 依赖页 `/whl/cpu/filelock/` + 解析出的 root-relative `/pypi-packages/...`（去 `#sha256`） | 依赖页 200 + fallback 头；包 Range 0-10 → 206 + fallback 头 + ZIP 魔数 |
| mirror.sjtu 输入：`/pytorch-wheels/cpu/`、`/pytorch-wheels/cpu/torch/`、`/pytorch-wheels/cpu/<wheel>`、依赖页 `/pypi-packages/...` | 200/206 + fallback 头 + 页面无禁止绝对链接；跨 mirror→ftp→s3 内部跟随，客户端不见 3xx |
| mirrors.huaweicloud 输入（4-input 集群；cache-buster 探测带 fallback 头）：`/repository/pypi/simple/requests/` + 解析出的 `../../packages/...` 真实包 | 200 + fallback 头；包 Range 0-10 → 206 + fallback 头 + 对应魔数（tar.gz gzip / zip） |
| mirrors.huaweicloud 输入（3-input 集群；探测无 fallback 头）：`/repository/pypi/simple/requests/` | 负向断言：直连 200 + 内容含 `../../packages/` + **无** `X-Fallback-Proxy`；不解析 packages；日志输出 `⏭️ A4 第 4 input 未启用（3-input 集群）…` 并计入 pass |
| 负向（helper 边界）：`pypi.org/simple/requests/`、`registry.npmjs.org/lodash`、`repo.openeuler.org/.../repomd.xml`、`mirrors.huaweicloud.com/openeuler/.../repomd.xml`、`mirror.sjtu.edu.cn/` | 200 且**无** `X-Fallback-Proxy`；pypi 页还须为 helper 镜像形态 `../../packages/` 且无 `files.pythonhosted.org` |

A3（rust/crates 客户端检查）已于 2026-12-29 移除：旧版覆盖 `channel-rust-stable.toml` URL 归一化、
dist tarball/rustup-init 对象、`sh.rustup.rs`、crates config/index/download/canonical；新 chart
下这些 host 不再走 fallback，旧 chart 下也不再做 fallback 头断言。

A 阶段条数：4-input 集群 `pass=19`；3-input 集群 `pass=18`（A4 只记 1 条负向直连断言；
rust/crates 移出前为 29/28，原 A3 贡献 10 条）。

缓存规避：可变索引（simple / PyTorch index 页）带 `Cache-Control: no-cache` 复验；对象用
Range 0-10；canonical wheel 从 `/whl/cpu/torch/` 页面动态取最新（通常 MISS）；每条请求日志
打印 URL、HTTP code、`X-Fallback-Proxy` 有无、Cache-Status 与内容检查结果。B 段 rust tier
所需的 serde 版本与 rust dist 路径由 `fallback-tiers` 直连 USTC sparse index / 华为云
manifest 自行获取（不依赖 A 段产物）。

**B. 上游 tier 可达性**（`fallback-tiers`）：runner 侧无故障注入机制（不改集群配置；fallback
触发逻辑由 chart 单测 + 本地强制失败注入覆盖），因此对每条 tier 实际 URL 用
`curl --noproxy '*' -sS` 直连验证「该 tier URL 本身可用」，不要求 fallback 头；直连连接
不可达时，对未被 fallback/helper 改写的 tier 允许改用经 squid 代理并标注 `via-proxy`。
连接不可达、已知现状（USTC rust dist tarball 403、USTC `/pypi/packages/` 403、
DPO `/pypi-packages/` 403/404）记 WARN；预期 200/206 却返回异常业务码/内容才判红。

注：pypi simple/packages tier 直连 `repo.huaweicloud.com` 等上游，验证回退链与官方源可达性，
与第 4 input 是否启用无关；3-input 集群下 `hw-simple-requests.body` 仍由 A4 直连取得并供
`FB_HW_PKG_PATH` 解析。

**rust/crates 已不在 fallback 输入**（2026-12-29 移出），B2/B3 的 rust/crates tier 保留为
上游直连可达性参考（不要求 fallback 头、不参与回退链断言）。B 阶段现状（gy-006）：
`pass=42 fail=0 warn=3`（3 条 WARN = USTC rust dist tarball 403、USTC `/pypi/packages/` 403、
DPO `/pypi-packages/` 403）。

- PyTorch：mirror index/wheel（302→ftp）、ftp index/torch/wheel（301→s3）、s3 wheel（206）、
  DPO index/包页/wheel（200/206）、`files.pythonhosted.org/packages/...`（206）；
- rust（仅直连可达性参考）：华为云 / USTC / 官方 manifest（200）；华为云 / USTC / 官方 dist
  tarball（华为云/官方 206，USTC 已知 403）；rustup-init 三 tier（200/206）；`rustup-init.sh`
  三 tier（200）；
- crates（仅直连可达性参考）：rsproxy / USTC / 官方 config 与 sparse index（200）；同一 serde
  版本的 USTC / 阿里云 download、NJU canonical、官方 download / canonical（206）；
- pypi：simple 的 repo / USTC / NJU / pypi.org（200）；同一真实包的 repo / NJU /
  `files.pythonhosted.org`（206）、USTC packages（已知 403）；
- mirror.sjtu 输入：`mirror /pypi-packages`（302→ftp）、`ftp /pypi-packages`（301→s3）、
  s3（206）、DPO `/pypi-packages`（已知 403/404，记录现状）。

故障注入边界：本用例不杀主 tier；「主 tier 失败 → 回退下一级」由 chart 侧
`tests/test_squid_source_fallback.py` 与 PR #3499 记录的本地强制失败注入验证；集成层负责
证明全部客户端路径端到端成功 + 全部 tier 上游 URL 真实可达。

### git smart fallback 组（squid.fallbackProxy.gitSmart，W9）

被验证系统：https://github.com/opensourceways/ascend-ci-deployment/pull/3638 （chart 0.1.48；
`squid.fallbackProxy.gitSmart` 拆成 github / gitcode 双开关；当前 gy-006 等 6 集群为 **hybrid**：
`gitSmart.gitcode=true`、`gitSmart.github=false`、`urlRewrite.gitCdn=true`；旧 both-on（github/gitcode
都开、gitCdn 关）仍兼容）。行为契约（按 host 自适应，2026-12-31）：

- **gitcode/atomgit**：git smart HTTP clone/fetch（**仅 upload-pack 端点**：`GET/HEAD
  .../info/refs?service=git-upload-pack` 与 `POST .../git-upload-pack`）经 squid fallback peer →
  同 Pod nginx sidecar → `git-cdn-service.git-cdn-gitcode.svc.cluster.local:8000`；响应带
  `X-Fallback-Proxy: 1`、直接 200（无 Location）；客户端 `Authorization` 原样透传；partial clone
  lazy fetch 同样走 fallback。
- **github**：允许两种合法模式：① fallback（旧 both-on/未来 `gitSmart.github=true`）：200 +
  `X-Fallback-Proxy: 1` + 无 Location；② gitCdn 302（当前 hybrid）：初始 upload-pack GET 301/302/
  303/307/308，Location 命中集群 `git-cdn`/`git-cdn-gitcode`，无 fallback 头；客户端跟随 302 直连
  git-cdn，`git ls-remote`/clone/partial lazy 成功（trace 允许/要求 git-cdn Location/重定向，不要求
  `X-Fallback-Proxy`）。github 裸直连（既非 fallback 也非 git-cdn 302）判红。
- 负向：push（`info/refs?service=git-receive-pack` / `POST git-receive-pack`）与 LFS
  （`POST info/lfs/objects/batch`）不匹配 fallback ACL，直连 origin：响应不得带
  `X-Fallback-Proxy`，也不得被 302 到 git-cdn；gitcode release 直连 origin；github upload-pack 的
  gitCdn 302 属合法路径，不在负向断言（仅非 upload-pack 端点判 302 残留）；dumb/archive/raw/API 同样不进 sidecar。

触发与自适应：`-f only=git-smart`（或 `only=w9`）。脚本先探测三 host 的 upload-pack，按 host 分类
mode（fallback / gitcdn302 / other）：gitcode/atomgit 必须 fallback；github 允许 fallback 或 gitcdn302；
全部 host 无 fallback（非 gitSmart/仅旧 gitCdn 302）→ 三 phase 均 `exit 2` → run_timed 记 SKIP、job 绿；
有 fallback 但 host 模式不符或全部非 2xx 且无 fallback 头 → FAIL。仓库可用 `GIT_SMART_GITHUB_REPO` / `GIT_SMART_GITCODE_REPO` /
`GIT_SMART_ATOMGIT_REPO` / `GIT_SMART_HOSTS` 覆盖（默认：github 用本仓库
`ascend-gha-runners/squid-gha-integration-test`；gitcode 与 atomgit 用 `cann/catlass`）。
写操作 `git-smart-write` 仅在 workflow_dispatch 开启（`GIT_SMART_WRITE=1`；PR 事件恒 0；不新增
dispatch input，workflow_dispatch 输入已达 25 个上限），并需 repository secret `CQ_GITCODE_TOKEN`
（仅经 env 传入，不落日志/artifact）；缺失记 SKIP。

curl 探头统一带 `User-Agent: git/2.43.0`：git-cdn 的 `redirect_browsers()` 对不含 `git` 的 UA
返回 308 跳回上游（fallback 路径；gy-006 实测 curl 默认 UA 下 308 + `X-Fallback-Proxy: 1`）；
hybrid 下 github upload-pack 的 302 来自 helper（gitCdn），与 UA 无关，Location 命中集群 git-cdn；
curl 不跟随 3xx：fallback 断言 200 + fallback 头 + 无 Location，github gitCdn 302 断言 3xx + Location
命中 git-cdn + 无 fallback 头。

**runner insteadOf 处理（运行时、可重复）**：gy-006 runner PodTemplate ConfigMap 的 insteadOf 清理
随 PR #3638 尚未同步（ConfigMap 由 ArgoCD 管理，main 仍带旧模板），W9 不再用
`GIT_CONFIG_GLOBAL=/dev/null` / `GIT_CONFIG_SYSTEM=/dev/null` 绕过，也不 patch 集群资源：需要真实
git 的 phase（`git-smart-paths` / `git-smart-write`）开头调用 `gs_prepare_runner_gitconfig`，先备份
真实全局 gitconfig 到 artifact（`git-smart/runner-gitconfig.before` / `.after`），再只从全局配置移除
三条「`github.com` / `gitcode.com` / `atomgit.com` → git-cdn」的 `insteadOf`（`git config --global
--unset-all`，保留其它 insteadOf 与配置），随后断言 `git config --show-origin --get-regexp
'url\..*\.insteadof'` 无三 host→git-cdn 条目且 `git ls-remote --get-url` 对三 host 返回原 URL；
失败即 FAIL。此后所有 git 操作都走真实 runner gitconfig + squid（不剥配置），该运行时移除模拟
「模板清理后的真实客户端配置」。

**A/B/C 正向（`git-smart-paths`）**：

| 检查点 | 判定 |
|---|---|
| runner 真实 gitconfig（`gs_prepare_runner_gitconfig`） | 备份原配置到 `git-smart/runner-gitconfig.before`；仅移除三 host→git-cdn 的 insteadOf；移除后 `git config --get-regexp 'url\..*\.insteadof'` 无三 host→git-cdn 条目且 `git ls-remote --get-url` 三 host 返回原 URL（1 条 pass） |
| 三 host `GET .../info/refs?service=git-upload-pack` | 按策略探测的 host 模式断言：gitcode/atomgit 必须 fallback = 200 + `X-Fallback-Proxy: 1` + 无 Location + 响应体含 `# service=git-upload-pack` 与 `refs/`；github 允许 fallback（同上）或 gitCdn 302 = 301/302/303/307/308 + Location 命中 `git-cdn`/`git-cdn-gitcode` + 无 fallback 头；000/502/503/504 记 WARN，其余不匹配判红 |
| 真实 git 客户端（真实 runner gitconfig，phase 开头已运行时移除三 host→git-cdn insteadOf；不再用 `GIT_CONFIG_*= /dev/null`） | 每 host `git ls-remote --heads` 成功且 clone 成功、HEAD 可解析、origin 未被改写、trace 含 `POST /.../git-upload-pack`；gitcode/atomgit（fallback）：trace 命中 `x-fallback-proxy: 1`（clone 至少 2 次 GET+POST）且无 git-cdn Location；github gitCdn 302 模式：trace 命中 `Location: ...git-cdn`/重定向 + POST（不要求 fallback 头）；github fallback 模式同 fallback 断言 |
| partial clone lazy 对象获取（三 host，2026-12-30 增补；2026-12-31 按 host 自适应） | `blob:none` clone 后用 `git ls-tree -r --name-only HEAD` 选单文件（优先 README），`git show HEAD:<file>` 触发 promisor lazy fetch（只拉单文件，不拉全库大 blob）；断言 rc=0、输出非空、含 `POST /.*git-upload-pack`；gitcode/atomgit（fallback）要求 `X-Fallback-Proxy: 1` 且无 git-cdn Location；github gitCdn 302 模式要求 git-cdn Location/重定向（不要求 fallback 头）；不满足判红（3 条 pass） |
| 可选：github `--filter=tree:0` clone → 单文件 lazy show | `git clone --depth 1 --filter=tree:0 --no-checkout` 后 `git show HEAD:README.md`；成功且 trace 满足当前 github 模式（fallback：fallback 头+POST；gitCdn 302：Location 命中 git-cdn+POST）计 pass；失败/超时/断言不满足记 WARN（不判红） |
| Authorization / fallback 鉴权探测（token 不落日志） | **github fallback 模式**（旧 both-on）：github upload-pack 带 `Authorization: Basic base64(x-access-token:<github.token>)`：有效 token → 200 + fallback 头 + git 广告；无效 token → **401** + fallback 头；另做 `git ls-remote x-access-token URL` smoke（rc=0）。**hybrid（github=gitCdn 302）**：跨域 302 丢失 Authorization（旧行为），不断言 github fallback Authorization；改为 gitcode/atomgit upload-pack 带无效凭据（随机 Basic）请求：必须有 `X-Fallback-Proxy: 1` + 无 Location，状态 **401 或 502** 计 pass（502 为 git-cdn-gitcode 透传 Authorization 后上游 401 响应同时带 Content-Length 与 Transfer-Encoding: chunked，nginx 判非法回 502；非 200 公开广告证明 Authorization 未丢弃；已知 bug：https://github.com/opensourceways/git-cache-http-server/issues/83 ，修复后改严格 401）；**200 判红**（公开仓广告=Authorization 被丢弃）；000/503/504 记 WARN；token 不输出 |

**D/E 负向/边界（`git-smart-bounds`）**：

| 检查点 | 判定 |
|---|---|
| 每 host `GET .../info/refs?service=git-receive-pack`、`POST .../git-receive-pack`、`POST .../info/lfs/objects/batch` | 响应**无** `X-Fallback-Proxy`、**无** Location 命中 `git-cdn`/`.svc.cluster.local`（旧 302 残留即判红）；2xx/4xx 直连结果（匿名 push 401、LFS batch 200 等）计 pass；000/5xx 或非 git-cdn 的 3xx 记 WARN（直连 origin 不可达，不判红）并打印状态码/头证据；github upload-pack 的合法 gitCdn 302 不在本段（仅负向端点判 302 残留） |
| 非 fallback 源不回归：`raw.githubusercontent.com/.../README.md`、`github.com/.../archive/...tar.gz` | 无 `X-Fallback-Proxy`、无 git-cdn Location；200/206 计 pass，其余记 WARN（helper 仍走 gh-proxy，不因 gitSmart 改动被误接入 sidecar） |
| gitcode release 下载直连：`https://gitcode.com/zhoucungen/gitcode-oauth/releases/download/v0.0.1/install.sh`（可用 `GIT_SMART_RELEASE_URL` 覆盖） | 经代理 GET 不得有 `X-Fallback-Proxy`、不得有 git-cdn/`.svc` Location（出现即判红）；允许 301/302/200/206：200/206 计 pass；301/302 且 Location 命中 `file-cdn` 计 pass；无 Location 或非 file-cdn（但未命中 git-cdn）记 WARN；直连超时/5xx/其他状态记 WARN 并打印证据 |

**F–M GitCode 带凭据写操作（`git-smart-write`，仅 workflow_dispatch：`GIT_SMART_WRITE=1` + secret `CQ_GITCODE_TOKEN`）**：

| 检查点 | 判定 |
|---|---|
| F. GitCode API 认证与临时仓 | `token`/`PRIVATE-TOKEN`/`bearer`/`query`/`private_token` 五形态探测 GET `/user`（`https://gitcode.com/api/v5`），任一 200 取 login；POST `/user/repos` 建 `squid-gitsmart-write-<run>-<attempt>-<ts>`（public、auto_init）；失败/无 token 记 SKIP（不判红）；401 时打印脱敏 error_message 作证据 |
| G. git 写权限认证探测 | 对 `https://gitcode.com/<slug>.git/info/refs?service=git-receive-pack` 直连 origin 探测 Basic 用户名（`oauth2`/login/`x-access-token`/`token`）；200 即选中该形态；响应无 `X-Fallback-Proxy`（直连 origin） |
| H. 带凭据 clone + push | 临时配置通过 env 层 `GIT_CONFIG_COUNT` 叠加在真实 runner gitconfig 上（`credential.helper` 读取 env token、`user.*`、`filter.lfs.*`；不替换 global）；经代理 clone 临时仓（fallback→git-cdn；失败降级 init 记 WARN）；临时 commit 后 `git push origin HEAD:refs/heads/w9-write-<run>` 断言 rc=0；`GIT_TRACE_CURL` 脱敏 trace 断言无 `X-Fallback-Proxy`、无 git-cdn Location、命中 `POST /<slug>(.git)?/git-receive-pack`；push 后 `git ls-remote` 确认远端分支存在（若未即时可见则 GitCode API 200 确认并记 WARN）；`git push origin --delete` 断言 rc=0 并确认分支消失（write 分支 `git ls-remote` 确认；LFS/atomgit delete rc=0）；repo DELETE 403 仅 WARN（不判 FAIL/不阻塞） |
| J/K. LFS 上传与回读 | runner 无 git-lfs 则经代理下载官方 v3.7.0 到临时目录（不落 artifact）；提交 `.gitattributes`（`*.bin filter=lfs...`）+ 1KB 随机 `lfs-probe.bin`（记录 sha256/size）；`git push` 指针 + `git lfs push origin <branch>` 断言 rc=0；干净 clone 回读对象 sha256/size 一致；带凭据 curl `POST .../info/lfs/objects/batch` 断言 200、无 `X-Fallback-Proxy`、无 git-cdn Location、响应 `objects[0].actions` 存在 |
| L. atomgit.com 同仓（可选） | 同一临时仓尝试 `https://atomgit.com/<slug>.git` 带凭据 receive-pack 认证、ls-remote、push（若认证可用）与 LFS 克隆回读；平台/token 限制记 WARN，不影响 gitcode 判定 |
| 清理 | 末尾/trap 删除远端临时分支与 `DELETE /repos/<slug>`（HTTP 200/204/404 打印成功；失败仅告警不掩盖主结果）；临时目录 700/600 删除；trace 仅脱敏请求行/响应头，token 不写日志/artifact |

gy-006 实测（chart 0.1.48 rev 172）：

- run 52537607579（head ef20fb6）：`git-smart-paths` pass=13 fail=0 warn=0（含 runner 真实 gitconfig
  准备 1 条）；`git-smart-bounds` pass=11 fail=0 warn=0；`git-smart-write` SKIP —— 仓库 secret
  `CQ_GITCODE_TOKEN`（updatedAt 2026-11-20）被 GitCode API 拒绝：token 头 401 `token not found`，
  PRIVATE-TOKEN/bearer/query/private_token 均 401 `Bad credentials`；对照本机当前有效 gitcode credential
  用 PRIVATE-TOKEN 可 200（login=ccijunk），说明是 secret token 失效而非认证头问题。
- 早前 run 52530064799（head b5ddf2f）：paths pass=12、bounds pass=10 warn=1（github receive-pack
  info/refs 直连偶发超时）；run 52536982107 起加入 runner gitconfig 准备（paths 13）与写操作阶段。
- 日志在 artifact `test-squid-git-smart` 的 `git-smart-paths.phase.log` / `git-smart-bounds.phase.log` /
  `git-smart-write.phase.log`，curl/git trace 与 gitconfig 备份在 `git-smart/` 与 `git-smart.log`。

**本机经 gy-006 squid 实测（方案 B；因 workflow secret 失效）**：

- 连接：`kubectl --kubeconfig ~/.kube/gy-006.yaml -n squid port-forward pod/squid-cache-0 13128:3129`
  （squid 实际监听 3129，Service 3128→targetPort 3129）；CA bundle = 系统根 + `squid-ca-cert` 的
  `squid-ca.pem`；git 使用临时 600 gitconfig（`http.https://gitcode.com/.extraheader = Authorization: Basic
  oauth2:<token>` + credential helper 读 env + `filter.lfs`），原 `~/.gitconfig` 未改；token 只从本机
  `~/.git-credentials` 读入 env，不输出、不落 artifact；测试后删除临时配置。
- GitCode：API（经代理）GET /user 200 login=ccijunk；POST /user/repos 200 建
  `ccijunk/squid-gitsmart-w9-local-20261229221616`（public、auto_init）；git 认证
  `info/refs?service=git-receive-pack` Basic `oauth2:<token>` → 200（直连 origin）；clone 经代理
  （fallback upload-pack）成功且 trace 命中 `X-Fallback-Proxy` 3 次、origin 未改写；push
  `w9-write-20261229221616` rc=0，trace 无 `X-Fallback-Proxy`/无 git-cdn Location/命中
  `POST /<slug>.git/git-receive-pack`；`git ls-remote` 确认分支存在；`git push --delete` rc=0 且确认分支消失。
- LFS：1KB 随机 `lfs-probe.bin`（sha256 `12827c84517a1f1a3b86eed77a83effed8cc751e6e24cdfe9206364becc8154e`，
  size=1024）→ pointer 提交（`version https://git-lfs.github.com/spec/v1`）→ `git push` 指针 +
  `git lfs push origin <branch>` rc=0 → 干净 clone 回读 size/sha256 一致；带凭据 curl
  `POST .../info/lfs/objects/batch` HTTP 200（无 `X-Fallback-Proxy`、无 git-cdn Location，`objects=1 actions=True`）。
- atomgit：同仓 `https://atomgit.com/ccijunk/<slug>.git` receive-pack 认证 `oauth2` 200、ls-remote 成功、
  LFS 分支可见、push `w9-atomgit-20261229221616` rc=0、LFS clone/回读 sha256 一致、分支删除 rc=0。
- 流量证据：gy-006 `squid-cache-0` squid access log（since test start）中
  `POST https://gitcode.com/<slug>.git/git-receive-pack` 与 `POST .../info/lfs/objects/batch` /
  `.../locks/verify` 均为 `HIER_DIRECT peer_ip=116.205.6.180`；atomgit push/LFS 同样 `HIER_DIRECT`；
  clone 的 upload-pack 走 `FIRSTUP_PARENT peer_ip=127.0.0.1`（fallback peer）；
  `fallback-proxy` access log 中 `git-receive-pack`/`info/lfs` 行数=0、`git-upload-pack` 行数=25。
- 清理：三个临时分支（w9-write / w9-lfs / w9-atomgit）均已删除并确认；临时仓 `DELETE /repos/<slug>` 返回
  HTTP 403 `no scopes:delete_projects`（本机 token 缺删仓 scope），仓库仍存在（仅默认 main 分支），
  遗留仓 `ccijunk/squid-gitsmart-w9-local-20261229221616` 待有 `delete_projects` 权限的凭据或 Web 删除。

rebase 后复测（2026-12-30，chart 0.1.48 rev 176；domestic 2-input fallback，`fallbackProxy.enabled=true`
+ `gitSmart.github/gitcode=true` + `urlRewrite.gitCdn=false`；run 52718869321，head fd35021）：

- `git-smart-paths` pass=13 fail=0 warn=0：策略探测 github GET=200 + `X-Fallback-Proxy: 1`；三 host
  upload-pack 均 200 + fallback 头 + 无 Location；三 host `git ls-remote`/浅克隆成功且 trace 命中 fallback；
  github.token 有效 200 / 无效 401 透传对照通过；runner 全局 gitconfig 无 insteadOf。
- `git-smart-bounds` pass=11 fail=0 warn=0：9 条 receive-pack/LFS 直连无 fallback 头/无 git-cdn Location；
  raw 206 / archive 200 非回归。
- `git-smart-write` SKIP（`CQ_GITCODE_TOKEN` 仍被 401 拒绝，与上一 run 证据一致）。
- 同 head 的 PR 事件 run 52713938274 启动时 gy-006 仍是 chart 0.1.46 rev 175（无 gitSmart），W9 三 phase
  全 SKIP（非 gitSmart 集群正常行为）；升级到新 chart 后 `only=git-smart` 首次实测即全绿。
- `git-smart-write` 于 2026-12-30 晚（runs 52725622398 / 52738247615，head da0e085 / 3a99c5c）实际执行并成功：
  `RESULT: pass=21 fail=0 warn=1`（GitCode API `mode=private-token user=ccijunk`；建临时仓/push/LFS/atomgit/
  分支删除通过；删仓 403 `no scopes:delete_projects` WARN）。
- gitcode release 下载守护（2026-12-30）：`https://gitcode.com/zhoucungen/gitcode-oauth/releases/download/v0.0.1/install.sh`
  经 squid GET 302 → `file-cdn.gitcode.com/...?auth_key=...`，无 `X-Fallback-Proxy`、Server: elb；`curl -L`
  最终 200/2466B 无 fallback 头。原因：gitSmart ACL 仅匹配 upload-pack 端点；helper 仅 github archive/releases→gh-proxy，
  无 gitcode 规则。bounds 新增 `gitcode-release` 守护（允许 301/302/200/206；302 验 Location 文件 CDN/非 git-cdn；超时/5xx WARN）。
- partial clone lazy 对象获取（2026-12-30，lead gy-006 经 squid 手工验证）：github `blob:none` clone→checkout
  lazy fetch rc=0（fallback×2、POST×1）；`tree:0` clone→checkout rc=0（fallback×4、POST×2）；`blob:limit=1k` rc=0；
  gitcode `cann/catlass` blob:none→`show HEAD:README.md` rc=0（fallback×2、POST×1、22034B）；atomgit 同 rc=0（fallback×2）。
  paths 新增三 host lazy show 守护 + 可选 github tree:0（成功计 pass/失败记 WARN）。

gy-006 hybrid 配置（2026-12-31，`gitSmart.gitcode=true` + `gitSmart.github=false` + `urlRewrite.gitCdn=true`；W9 按 host 自适应）：

- 初测（run 52873209465，head 22e0280）：策略探测 `github=gitcdn302 gitcode=fallback atomgit=fallback`；github
  upload-pack GET=302 → `Location: http://git-cdn-service.git-cdn.svc.cluster.local:8000/...`（无 fallback 头）；
  github `git ls-remote`/浅克隆/lazy/tree:0 均通过（trace Location 命中、`X-Fallback-Proxy` 命中 0 次）；
  gitcode/atomgit fallback upload-pack/clone/lazy 通过；bounds pass=12 fail=0 warn=0（gitcode-release 302→file-cdn）；
  auth 无效凭据两 host GET=502 fb=1（22e0280 初测记 WARN；按 401/502 计 pass 后复测：run 52873884584，
  head d183665：paths pass=16 fail=0 warn=0、bounds pass=12 fail=0 warn=0、write pass=21 fail=0 warn=1；
  当前 head 85a35f0 仅补 issue #83 引用；502 已知 bug 见 https://github.com/opensourceways/git-cache-http-server/issues/83 ，
  修复后改严格 401）。

历史记录：预升级（chart 0.1.46 rev 171）run 52529247557 正确识别旧 gitCdn 302 并两 phase SKIP；升级后
首次 run 52529626402 三 host 均 308 + `X-Fallback-Proxy: 1`（git-cdn `redirect_browsers()` 对不带 git 的
curl 默认 UA 返回 308），补 `User-Agent: git/2.43.0` 后 run 52530064799 通过。

已知覆盖边界：

- GitCode push/LFS 写操作用临时仓（`CQ_GITCODE_TOKEN` 创建，结束删除）；不触碰业务仓；token
  需 `/user/repos`、git 写权限与 `delete_projects`（删仓）scope，缺失时记 SKIP/WARN 并保留脱敏证据；
- 2026-12-30 18:00 CST 起 workflow 的 `CQ_GITCODE_TOKEN` 实际可用（runs 52725622398/52738247615/52744087409：
  `mode=private-token user=ccijunk`；write pass=21 warn=1、建仓/push/LFS/atomgit/分支删除通过），但 `gh secret list`/API
  的 updatedAt 仍显示 2026-11-20T11:13:41Z（值未变或仅延长/改权限）；清理删仓仍 403
  `no scopes:delete_projects` 仅 WARN（不判 FAIL/不阻塞）。本机 `~/.git-credentials` token GET /user 200，DELETE 遗留仓同样 403；
  遗留临时仓（分支均已删，仅 auto_init main，待有 `delete_projects` 权限的凭据或 Web 删除）：
  `ccijunk/squid-gitsmart-w9-local-20261229221616`、
  `ccijunk/squid-gitsmart-write-52725622398-1-1798624643`、
  `ccijunk/squid-gitsmart-write-52738247615-1-1798629300`、
  `ccijunk/squid-gitsmart-write-52744087409-1-1798631532`；
- atomgit.com 同仓带凭据写操作若因平台/token 限制失败记 WARN，不影响 gitcode 判定；
- Authorization 透传：github fallback 模式用公开仓「有效 token 200 vs 无效 token 401」对照；hybrid
  github gitCdn 302 模式因跨域 302 丢失 token（旧行为）不断言 github fallback Authorization，改测
  gitcode/atomgit 无效凭据 + fallback 头（401 或 502 计 pass；200 判红）；未用私有仓做 read 权限正反例；
- **git-cdn-gitcode 502 响应头 bug（gy-006 hybrid 实测，非本 PR 引入；issue #83）**：gitcode/atomgit upload-pack
  带无效 Authorization 时，git-cdn-gitcode 日志显示 Authorization 已透传（脱敏 Basic）、上游 gitcode 返回 401，
  但 401 响应同时带 `Content-Length` 与 `Transfer-Encoding: chunked`，nginx 报 `upstream sent "Content-Length"
  and "Transfer-Encoding" headers at the same time` 并回 **502 + X-Fallback-Proxy: 1**；匿名 200 正常。
  根因在 git-cdn `proxify_with_data` 错误路径未清 `Content-Length`/`Transfer-Encoding`；已建 issue
  https://github.com/opensourceways/git-cache-http-server/issues/83 。W9 当前把 401/502 均视为 Authorization
  已透传（关键是不能回 200 公开广告）；待 git-cdn 修复后改为严格断言 401；
- gy-006 runner insteadOf 清理随 PR #3638 尚未同步（ArgoCD 管理），测试在 job 运行时移除三
  host→git-cdn insteadOf（先备份到 artifact）模拟模板清理后的真实配置；未 patch 集群；
- gy-006 的 fallbackProxy 故障注入（主链路失败回退）仍由 chart 单测覆盖，集成层不杀主链路；
- hk-001 同样为 gitcode fallback / github gitCdn 302（或旧 both-on），本次只在 gy-006 验证，hk-001 待其模板同步后再跑。

### tools 组（真实工具链 e2e：no-mirror 移植 + 上游仓库 CI 现状复刻）

两个并存维度，判定口径分开：
1. **no-mirror 形态**（R16 移植）：业务命令零镜像配置，加速只靠 squid 服务端重写；
2. **真实 CI 现状复刻**（2026-10-20 增补）：按 `projects/*` 上游仓库 workflow 的实际写法
   原样执行——含显式 `HF_ENDPOINT=hf-mirror.com`、`download.pytorch.org` 索引等。
   该维度只回答"这些仓库的真实流量经 squid 是否可用"，不参与 R12 no-mirror 判定。

工具链缺失记 SKIP（数据），在而失败记 FAIL。**例外：`tool-hf` 的所有失败分支统一
按 SKIP（`return 2`）处理**——Hugging Face 外部限流/quota（如 run 52466436076 的
容器层 `container-tools`：`hf download` 报 `you hit the quota of 10000 api requests
per 5 minutes period`，其余 11 个 tool 全 0 失败）反复把 CI 判红；pip 安装失败、
`hf`/`huggingface-cli` 不在 PATH、下载失败、未落盘 `config.json`、内容异常同样输出
`⚠️ tool-hf SKIP ...`（附日志 tail/reason）并不判红，其余 tool 保持 FAIL 语义。
`HEAVY=1` 追加编译/工具链级重场景与 torch wheel 全量下载。runner 与 CANN 容器层各跑一遍。

| 阶段 | 对应原用例 | 场景 | 规则 |
|---|---|---|---|
| `tool-pip` | tool-01 | pip 官方 index 下载→安装→import（极简 runner 缺 pip 时 ensurepip/apt 兜底，兜底本身也是真实 apt 链路） | R12、R13 |
| `tool-apt` | tool-02 | 官方源零换源 `apt-get update && install jq` | 规则6 |
| `tool-npm` / `tool-pnpm` | tool-09/15 | 默认 registry 安装 express / bootstrap pnpm 后安装 | 规则7 |
| `tool-uv` | tool-12 | pip bootstrap uv + uv pip install | 规则1 |
| `tool-torch` | —（上游仓库增补） | `download.pytorch.org/whl/cpu` 索引可达 + 版本解析；`HEAVY=1` 全量下载 torch wheel 并校验 ZIP 魔数（规则11：pytorch 官方源不重写，经 squid 直通） | 规则11、R13 |
| `tool-goproxy` | tool-04 | go 缺失时官方 tarball bootstrap（squid 大文件下载）+ `go mod download` | 规则5 |
| `tool-wget` | tool-06 | 官方 github release wget + ELF 魔数 | 规则3 |
| `tool-gitlfs` | tool-14 | git-lfs 官方 release bootstrap（curl，极简镜像无 wget） | 规则3 |
| `tool-modelscope` | —（vllm-ascend/sglang 增补） | modelscope CLI 双通道：model `Qwen/Qwen2.5-0.5B` config + dataset `vllm-ascend/gsm8k-lite`（jsonl 首行 JSON 校验） | R12 |
| `tool-hf` | —（sglang NPU CI 复刻） | `hf download` + `HF_ENDPOINT=hf-mirror.com`（`HF_HUB_DISABLE_XET=1` 对齐镜像 HTTP 回落）；**失败按 SKIP 处理**（HF 限流/quota、pip/CLI 缺失、下载/落盘/内容异常均 `return 2`，不判红） | 真实 CI 复刻（不参与 R12） |
| `tool-git` | tool-03 | github.com 直连 clone（runner 层 no-mirror 形态；容器层 insteadOf 走 gh-proxy，两形态都记录） | R12 |
| `tool-rustup`（heavy） | tool-19 | sh.rustup.rs bootstrap + cargo serde 构建 | 规则10a、8 |
| `tool-conda`（heavy） | tool-11 | miniconda 官方 installer + conda-forge numpy | 规则9 |
| `tool-cmake`（heavy） | tool-07 | googletest 直连 clone + cmake 构建 | R12 |
| `tool-bazel`（heavy） | tool-08 | bazelisk（官方 release）+ bazel_dep 构建 | 规则3 |
| `tool-precommit`（heavy） | tool-18 | pre-commit + gitleaks 官方 hook repo | 规则3 |

排除留档（R16）：tool-16 yum 已由 pkg 组在 openEuler 基底容器补齐（R20）；
tool-17 docker-pull 与 tool-20 buildkit（需 docker/buildkitd 服务端，机制不同归 e2e 平台测试）。
obsutil（triton-ascend OBS CLI）按用户决定暂不纳入（2026-10-20）。

### pkg 组（dnf/yum，R20，容器层 openEuler 24.03 only）

镜像：`swr.cn-southwest-2.myhuaweicloud.com/modelfoundry/openeuler/openeuler:24.03`
（openEuler 24.03 LTS-SP3，amd64/arm64 多 arch）。dnf/yum 的源解析、metalink、
GPG 校验与 RPM 事务无法用 curl 模拟，只能在原生基底真实执行；runner 与 CANN
镜像均 ubuntu，故本组只挂一个容器层 job。镜像不带 git，job 首步用 dnf 装
`git-core` 引导 checkout（这一步本身就是真实 dnf 安装链路）。

| 阶段 | 场景 | 判定 | 规则 |
|---|---|---|---|
| `ca-trust` | 容器内系统信任库是否含 squid CA（此处走 RHEL 路径：anchors + `update-ca-trust extract`） | curl 无 `-k` 验证通过=PASS | F4、R20 |
| `pkg-dnf` | `dnf makecache` + `dnf install tree`（repo 限定 OS/everything/EPOL/update，源 URL 保持镜像默认） | 两条命令均 0 退出 + `tree --version` 可执行 | 规则10、R20 |
| `pkg-yum` | `yum install jq`（openEuler 24.03 的 yum 为 dnf 别名，仍验证入口语义） | 0 退出 + `jq --version` 可执行 | 规则10、R20 |

两层口径注记：`pkg-dnf`/`pkg-yum` 在 runner 层与 CANN 容器层记 SKIP（无 dnf，
R16 数据留档），只有本组为真实执行——即套件里**唯一覆盖 RHEL 系 CA 信任路径**
（不经 CA 环境变量，dnf/librepo 只认系统 trust store）的样本。

### upstream 组（上游通道健康，R17，runner 层 only）

源自 cn12-001 runbook 诊断（2026-10-08）：单 pod 6h 内 17 次 TIMEDOUT，53% 集中在
GitHub Actions 构件通道（出口固有抖动，代理侧不可修）；gh-proxy test 实例 4 次
超时且实测 p50 3.2s（配置选择问题，可修）。本组把诊断判据固化为自动化测试——
**单次失败仅记录，单域集中失败才 FAIL**（对齐告警降噪口径 `sum by (host) > 3`）。

> 范围收窄（2026-10-13）：原 `actions-channels` 阶段（blob/results-receiver
> 两域 A/B）已移除——两域入 NO_PROXY（PR 1926/1930）后生产流量直连不过
> squid，A/B 的"squid 腿"靠 env 代理同样直连，相对判定退化为两条直连腿的
> 抖动互搏（gy-001/gy-004 假红实证）。不测不过 squid 的流量。

| 阶段 | 场景 | 判定 | 规则 |
|---|---|---|---|
| `ghproxy-health` | gh-proxy（`GHPROXY_URL`，默认 gh-proxy.test.osinfra.cn）真实拉取 octocat README，A/B 各 5 次（URL 形态对齐 CANN gitconfig insteadOf） | 同 A/B 判定 + **5s 绝对预算兜底**（A/B 相对判定可能双双都慢——同走坏 host，绝对线防漏）；内容抽查非空 | R17 A/B |
| `slow-upstream` | 静默上游：本机 python 监听 accept 后不响应，`-x` 强制走 squid 测 read_timeout 实际形态 | 仅数据留档不判结论（CI 时限内无法观测 30min 超时；若 squid 短超时内回 504 说明 fail-fast 已生效） | R17 |

runner 层 only 的原因：gh-proxy 是 runner 环境关心的事，与执行层
（容器 CA/工具链）无关。

### imagebuild 组（镜像构建网络模拟，R18，runner + 容器两层）

背景（2026-10-14）：vllm-ascend 的 Image Build and Push（_schedule_image_build.yaml
+ Dockerfile.310p）是 runner 集群上最重的真实外网负载之一，出网面里过 squid 的
有四路——catlass 子模块（gitcode.com）、cmake 第三方压缩包
（gitcode.com/cann-src-third-party，`COMPILE_CUSTOM_KERNELS=1` 即 csrc 缓存
miss 时触发）、clone vllm（github.com：旧策略经 squid 302→git-cdn，gitSmart 策略经 fallback peer→git-cdn 200）、
CANN/OBS 静态资产（`ascend-repo.obs` 安装包 + CI 工件桶，2026-10-20
增补）。本组用真实 commit/tag/REQ_URL/对象键复刻这四路（外网面全量口径）；
集群内 cache-service（pypi/yum/rustup/crates）已入 NO_PROXY 直连，不测不过
squid 的流量。

| 阶段 | 场景 | 判定 | 规则 |
|---|---|---|---|
| `ib-catlass` | `git fetch --depth 1` 固定 commit（`CATLASS_COMMIT`，.gitmodules pinned）拉 gitcode.com/cann/catlass（checkout submodules:recursive 形态） | fetch 成功 + 工作区内容落盘（>10 文件）；pinned commit 被托管端拒绝时回退默认分支 depth1（⚠️ 降级数据点，不判失败） | R18 |
| `ib-tarballs` | cmake REQ_URL 5 个 release 压缩包（abseil-cpp/protobuf/googletest/json/makeself）两遍拉取；明细落 probes.tsv + imagebuild-cache.tsv | 两遍均 2xx + sha256 一致（缓存内容完整性）；Cache-Status 仅留档不判结论（可缓存性取决于 refresh_pattern） | R18 |
| `ib-vllm-clone` | 直连 github URL `clone --depth 1 -b <tag>`（clone 时用 `GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null` 剥掉客户端 insteadOf：容器层 CANN 镜像的 github.com→git-cdn 直连会绕过 squid，剥离后才能测到 squid 链路）；旧策略由 squid 302 → 集群内 git-cdn（2026-11-05 起不再显式 insteadOf 到 gh-proxy），gitSmart 策略由 fallback peer → git-cdn（200 + `X-Fallback-Proxy: 1`）；tag 预检不存在自动取最新 tag | 先经现有代理（`px_curl`）带 `User-Agent: git/2.43.0` 探针 github upload-pack：旧链路 = `302` 且 Location 命中 `git-cdn`，gitSmart 链路 = `200` + `X-Fallback-Proxy: 1` + 响应体含 `# service=git-upload-pack` 广告；其余（含 308、非 git-cdn 302、无 fallback 头 200）明确判红并打印证据。clone（保留 600s 超时）必须成功 + 工作区 >100 文件：302 模式要求 stderr 出现 `redirecting to ...git-cdn`；gitSmart 模式（`GIT_TRACE_CURL=1 GIT_TRACE_CURL_NO_DATA=1`）要求 trace 命中 `X-Fallback-Proxy: 1` 且不得出现 `redirecting to ...git-cdn`（任一不匹配判红，不允许 clone 直连 origin 默默通过） | R18 |
| `ib-ascend-obs` | myhuaweicloud OBS 静态资产四类：CANN toolkit `.run`（带 `Referer` 防盗链，Range 32B + HEAD Content-Length）、CI 覆盖率 JSON（Range 首字节）、覆盖率 `outputs.tar.gz`（gzip 魔数；`HEAVY=1` 两遍全量 sha256）、gitleaks 单文件 ELF（`wget --no-check-certificate` 形态，下载后执行 `version`） | Range 必须 206 且魔数正确（`#!` / `{` / `1f8b08` / `7f454c46`）；CANN 包 Content-Length >100MB；HEAVY 两遍 sha256 一致；负样本不存在 key 必须 403/404（R3）；`X-Cache-Lookup`/`Via` 仅留档不判 HIT | R18、R3、F6 |

两层口径：真实构建里 catlass checkout 发生在 runner workspace（build 之前）、
cmake 拉包、OBS 资产下载与 vllm clone 发生在 build 容器内——runner 层验链路，
容器层验「CA 信任路径 + 302 就近跳转 / gitSmart fallback」下四路全通。参数可覆盖：
`CATLASS_COMMIT` / `IB_VLLM_REF` / `OBS_CANN_URL` /
`OBS_CANN_REFERER` / `OBS_COV_JSON` / `OBS_COV_TGZ` / `OBS_ELF_URL` /
`OBS_NEG_URL`。重写 helper 无
OBS 分支（规则 11 把 OBS 划入不重写范围），实际命中规则 12「白名单外原样放行」；
`acl registry` 仅含 `swr.*` 等镜像仓库域，故 OBS 域名走 `ssl_bump bump all`——
该阶段是**经 squid MITM 解密但不重写**的样本，不是不过 squid 的直连。

**B1 的 gitSmart 适配（2026-12-30）**：gitSmart 关闭 `urlRewrite.gitCdn` 302 后，github
upload-pack 由 fallback peer → git-cdn 承载；`ib-vllm-clone` 用带 git UA 的前置探针区分
`302→git-cdn` 与 `gitSmart fallback 200`，再分别用 clone stderr / `GIT_TRACE_CURL` 断言
确实走 git-cdn（探针与 clone 证据不一致、或两者均不匹配均判红）。clone 需用
`GIT_CONFIG_GLOBAL/SYSTEM=/dev/null` 剥离客户端 insteadOf：容器层 CANN 镜像自带
github.com→git-cdn 直连重写会绕过 squid/fallback，导致 fallback trace 不命中。**W11（rust manifest
与 `.toml.sha256` 一致性）由 PR #62 另行处理，本分支不包含。**

### cabundle 组（no_proxy × CA 注入矩阵，R19，runner + 容器两层）

背景（2026-10-16）：runner pod env 同时注入 no_proxy（构件通道/broker 域名
直连）与 6 个 CA 变量（全指向 /etc/squid-ca/squid-ca.pem）。两类注入各自
正确、组合却可能断裂：排他 CAfile 语义的工具（curl/git/requests/pip）在
直连腿只信 squid-ca.pem 一个文件——它必须同时含 squid CA（MITM 腿）与
公共根（直连腿），即 bundle 形态。

| 阶段 | 场景 | 判定 | 规则 |
|---|---|---|---|
| `cabundle-matrix` | 独立脚本 `no-proxy-ca-test.sh`：① CA 文件数证书张数（1 张=纯 squid CA / ≥2 张=bundle）；② no_proxy 生效性（api.github.com 出网无 CONNECT 行）；③ 直连腿（curl/s_client/requests/node，公共 CA 证书）+ 经 squid 腿（curl/git/requests/pip，MITM 重签）；④ **kubectl（Go 客户端）× 172.16.0.0/12**：mock kubeconfig 指向该网段内伪 API server，本地"记账代理"观测是否发 CONNECT（公网地址作正样本）；⑤ **新增直连域生效性**（PR ascend-ci-deployment#2194 首批）：云元数据端点（100.100.100.200 / 169.254.169.254 / metadata.google.internal）+ 不可缓存 LLM 统计/API 域（stats.vllm.ai / api.siliconflow.cn / api.deepseek.com），用 `curl -v` 是否打印 `Uses proxy env variable` 判定实际绕行代理（不依赖真实出网） | 任一 TLS-FAIL → FAIL（直连红=排他变量挤掉公共根，squid-ca.pem 需换 bundle；代理红=MITM 信任断裂）；NO_PROXY 已声明 172.16.0.0/12 但 kubectl 仍发 CONNECT → FAIL（内网请求会被 squid 接走）；NO_PROXY 已声明新增直连域却仍走代理 → FAIL（不可缓存流量被 squid 接走）；未纳入本批的域 SKIP（`NP_DOMAIN_STRICT=1` 时改判红）；OTHER-ERR（网络/协议层）与 SKIP（工具缺失，如镜像无 node）记录不判红 | R19 |

本地冒烟：`CA=/etc/ssl/certs/ca-certificates.crt bash test-squid/no-proxy-ca-test.sh`
（本机无 squid-ca.pem，用系统 bundle 验脚本逻辑；无代理 env 时 proxy 腿 SKIP）。

工具 bootstrap：极简 runner 镜像缺 requests/pip/node 时矩阵开头 apt 临时补装
（job 级不污染镜像，失败静默 SKIP）。2026-10-16 首轮实证（run 38866669159）：
- runner 层全绿是"SKIP 躲过 requests"的假绿——curl 8.5.0 对 SSL_CERT_FILE 走
  file∪dir union（dir 兜底公共根）所以 curl-direct OK，但 requests/node/pip 全缺
- 容器层（CANN，工具链齐全）**实爆**：`requests-direct` TLS-FAIL（排他
  REQUESTS_CA_BUNDLE + 纯 squid CA + no_proxy 直连），同格 requests-proxy OK
  ——直连红 MITM 绿，坐实"纯 squid CA 挤掉公共根"
- 根修方向：平台侧把 `squid-ca.pem` 换成 bundle（squid CA + 公共根拼接），
  让排他/union/追加三种语义全部自洽；runner 层 bootstrap 装齐后同格预期同红

### gitcode 组（缓存后端，R21，容器层 opt-in）

触发：`gh workflow run test-squid.yaml --ref main -f runner='["<label>"]' -f gitcode=1`
（仅 `workflow_dispatch` 且 `gitcode=1` 时运行，常规 run 不含该 job）。
必须容器层：`insteadOf` 由 job pod 模板的 postStart 写入 `/root/.gitconfig`，
runner 容器没有这条重写。

两种后端（`-f gitcode_backend=`）：

| 后端 | 集群/runner | 重写目标 |
|---|---|---|
| `smart-git-proxy`（默认） | gy-005 `linux-amd64-cpu-8-gy005`（PR #2236） | `http://smart-git-proxy-service.smart-git-proxy.svc.cluster.local:8080/gitcode.com/` |
| `git-cdn-gitcode` | gy-006 `linux-aarch64-cpu-2-gitcdn-test`（仓库 vllm-ascend，PR #2237）及已完成改造的生产集群 | `http://git-cdn-service.git-cdn-gitcode.svc.cluster.local:8000/` |

脚本不硬编码 `/gitcode.com` 前缀段：从 `git ls-remote --get-url` 展开结果剥掉仓库路径反推基址，
因此两种形态共用一套断言。`-f gitcode_direct=1` 跳过重写断言、直接打后端基址，
用于目标 runner 无法派发（如 vllm-ascend 的 Actions 被禁用）时验证**缓存服务本身**。

| 阶段 | 内容 | 判定 | 规则 |
|---|---|---|---|
| `gitcode-config` | 打印全局 `url.*.insteadOf`，用 `git ls-remote --get-url` 展开目标 URL 并反推基址 | 基址 == `GITCODE_PROXY` = PASS；未重写/指向本机 = FAIL（`GITCODE_STRICT=1`，job 固定开启）；`GITCODE_DIRECT=1` 时只留档 | R21 |
| `gitcode-refs-probe` | 对 `<base>/<repo>/info/refs?service=git-upload-pack` 连发两次，抓状态码、耗时与缓存类响应头（`Cache-Status`/`X-Cache`/`Age`） | 200 且响应非空 = PASS；不可达 / 非 git 服务 = FAIL | R21 |
| `gitcode-clone-hitmiss` | 同一 gitcode 仓库 `git clone --depth 1` 两遍，`GIT_TRACE_CURL` 取证实际对端主机 | 两遍成功且 trace 含后端主机 = 路由 PASS；二遍命中缓存头 / 耗时 ≤70% / 两遍均 ≤5s 任一成立 = 缓存 PASS；否则 FAIL | R21 |

说明：该链路属 `.svc.cluster.local`（在 NO_PROXY 内）直连，**不经过 squid**，
故本组不跑 `meta-trace`；结论只代表缓存后端（smart git proxy / git-cdn）的行为。

### stale-index 组（索引页陈旧复现，R15 回归守卫，runner 层 only，opt-in）

背景（2026-10-29 取证）：triton-ascend 3.6.0.post2 构建在 18:32:58 报
`No matching distribution found`。不是包缺失/网络/源站故障——镜像源 10-28 21:50
已重新生成索引页（8012B，含 post2），但源站响应带 `Cache-Control: max-age=1296000`
（15 天），squid 兜底 `refresh_pattern . 0 0% 0 refresh-ims` 没有 `override-expire`，
源站 max-age 直接生效 → 对象全程判新鲜（`elapsed=0` / `HIER_NONE`），镜像重新生成
索引后最长 15 天内不回源验证；两台副本 cache-0/1 先后换页（19:05/19:33）才自愈，
失败窗口约 1 小时（attempt 1/2 红，attempt 4 绿）。

触发：`gh workflow run test-squid.yaml -f stale_index=1`（仅 workflow_dispatch；
`stale_strict=1` 为默认，验证短 TTL 规则是否落地）。

| 阶段 | 场景 | 判定 |
|---|---|---|
| `stale-index-mechanism` | 自带 mock origin：索引页带 15 天 max-age；同 URL（run 唯一 query）经 squid 预热 → 源站翻页（新增 8 条 `3.6.0.post2`）→ 再经 squid 连打 | **仅机制证据，不判红**：翻页后仍供旧页打印 ⚠️（证明"长 max-age 源站缺乏通用保护"的形态），全部新页打印 ℹ️；无代理 env / 无 squid 痕迹 = SKIP |
| `stale-index-cacheability` | 真实域索引页**两种形态**经 squid 连打：① 裸 URL（真实 pip 形态）×4；② 唯一 query `?__idx_query=<run>` ×2 | **主判定**：任一发由缓存对象作答（`hit` / `fwd=stale` / Vary `mismatch`）= **FAIL**（可变索引页被缓存，即事故温床）；全部未落缓存（`miss` / `no-cache`）= PASS；无 squid 痕迹 = SKIP。② 专测 deny 正则是否容忍 query：`^/ascend/repos/.*/$` 在带 query 时 `$` 锚点失配（实测裸 URL 判 `no-cache`、加 `?probe=` 立刻 HIT），正确写法 `^/ascend/repos/[^?]*/(\?.*)?$`（对 `.whl` 不匹配，不伤大对象缓存） |
| `stale-index-origin-parity` | 真实索引页（`STALE_INDEX_URL`，默认 mirrors triton-ascend）经 squid vs 源站直连（cache-buster + no-cache）的 href 清单对照，留档 `Cache-Control`/`Age`/`Cache-Status`/`Last-Modified` | 清单不一致 = **FAIL**（18:32:58 形态，打印源站独有/缓存独有版本）；HIT 且 `Age > STALE_MAX_AGE_S`（默认 900s）=`STALE_STRICT=1` 时 FAIL（短 TTL 未生效）；无 squid 痕迹/源站不可达 = SKIP |

⚠️ `stale-index-mechanism` 用的是 pod IP，**不匹配** `cache deny` 的 `hc_repo dstdomain`（只匹配 `mirrors/repo.huaweicloud.com`），所以它永远看不到域级修复、只作机制证据；真实域是否修复由 `cacheability`（是否被缓存）+ `origin-parity`（清单是否一致）判定。

修复方向留档（配置侧；gy-006 已落地 `cache deny` 版本）：

```conf
# 现行做法（推荐）：可变索引页不落盘，每次回源
acl hc_repo dstdomain repo.huaweicloud.com mirrors.huaweicloud.com
acl mutable_meta urlpath_regex -i ^/(ubuntu|ubuntu-ports)/dists/ ^/openeuler/.*/repodata/ ^/ascend/repos/.*/$
cache deny hc_repo mutable_meta

# 早期建议（refresh_pattern 不能压制源站显式 max-age，已被上面方案取代）
# refresh_pattern -i (mirrors|repo)\.huaweicloud\.com/ascend/repos/pypi/ 0 20% 10 ignore-reload override-expire
```

只约束 Ascend/devcloud 的**索引页**路径，不影响同域 `.whl` 大对象缓存收益。

本地冒烟（无 squid，三阶段均记 SKIP，只验脚本逻辑）：

```bash
RESULTS=/tmp/stale-index bash test-squid/repro-stale-index.sh mock
RESULTS=/tmp/stale-index bash test-squid/repro-stale-index.sh cacheability
RESULTS=/tmp/stale-index bash test-squid/repro-stale-index.sh parity
```

### pip-metadata 组（PEP 658 metadata 不缓存，R22 回归守卫，runner 层 only，opt-in）

背景（2026-10-31 pip hash 校验事故）：`download-r2.pytorch.org` 等 CDN 按
`Accept-Encoding` 实际压缩，但响应**不带 `Vary`**；squid 存储副本无 Vary 键，首个
请求者的编码定型并共享给所有客户端（配置里的 `reply_header_replace Vary
Accept-Encoding` 只改回给客户端的响应头，不影响存储副本与缓存键计算）。pip 的
metadata 请求只收 identity 且不解码（`decode_content=False`），拿到 gzip 变体后对
压缩体算 sha256 必挂。metadata 是 KB 级、内容寻址（文件名含版本+平台）、pip 每次验
hash 的对象，缓存收益趋近零，禁缓存后 MISS 回源代价可忽略。命中面是 wheel 与 sdist
的 metadata 后缀（`.whl.metadata` / `.tar.gz.metadata` / `.zip.metadata`，对所有主机
生效），`.whl/.tar.gz/.zip` 本体不以 `.metadata` 结尾，不受影响。

触发：`gh workflow run test-squid.yaml -f pip_metadata=1`（可选
`-f pip_metadata_url=<真实 metadata URL>`；仅 workflow_dispatch）。

| 阶段 | 场景 | 判定 |
|---|---|---|
| `pip-metadata-mock` | 自带 mock origin：metadata 按 `Accept-Encoding` 压缩但不发 `Vary`；run 唯一路径保留三种后缀（deny 规则 host 无关，pod IP 同样命中）。每种后缀 gzip 预热 ×2 → identity ×2；再取 `.whl`/`.tar.gz`/`.zip` 本体 ×2 作负样本 | **主判定**：三种 metadata 任一发由缓存作答（`hit` / `fwd=stale` / Vary `mismatch`）= **FAIL**（编码变体可被共享）；identity 响应体 sha256 必须等于源站 identity 且非 gzip 魔数 `1f8b`/`Content-Encoding: gzip`，否则 **FAIL**（事故核心形态）；三种本体第二发必须各 HIT（负样本守卫：HIT 检测有效 + deny 未误伤大对象），否则 FAIL；无代理/无 squid 痕迹 = SKIP |
| `pip-metadata-real` | 真实域 `.whl.metadata`（默认 torch wheel URL + `.metadata`，`PIP_METADATA_URL` 可覆盖）经 squid 连打 3 发；源站直连（no-cache）取 identity 真值 | 任一发 HIT/`fwd=stale`/`mismatch` = **FAIL**；identity 体与源站 sha256 不一致或 gzip 魔数 = **FAIL**；404 = SKIP（换 URL）；无 squid 痕迹/不可达/多数失败 = SKIP |
| `pip-metadata-client` | 真实 pip（`--dry-run --no-deps --only-binary=:all: -v`，`PIP_INDEX_URL` 默认事故源 `download.pytorch.org/whl/cpu`，`PIP_PKG` 默认 `torch==2.10.0`）走 PEP 658 metadata 解析 | exit 0 = PASS（日志无 metadata 引用打印 ⚠️ 覆盖度注记）；报 hash/sha256/THashMismatch = **FAIL**（事故签名）；索引/网络/版本等非 hash 失败 = SKIP（R17）；pip <22.2 = SKIP |

修复配置（host 无关，wheel/sdist metadata 后缀全覆盖；注意 squid 7 的
`urlpath_regex` 带 query 时 `$` 锚点会失配，真实 pip 的 metadata URL 不带 query，
故按需求保留后缀写法）：

```conf
acl pip_metadata urlpath_regex -i \.(whl|tar\.gz|zip)\.metadata$
cache deny pip_metadata
collapsed_forwarding_access deny pip_metadata
```

本地冒烟（无 squid，三个阶段均记 SKIP，只验脚本逻辑）：

```bash
RESULTS=/tmp/pip-metadata bash test-squid/repro-pip-metadata.sh mock
RESULTS=/tmp/pip-metadata bash test-squid/repro-pip-metadata.sh real
RESULTS=/tmp/pip-metadata bash test-squid/repro-pip-metadata.sh pip
```


### apt-byhash 组（apt by-hash 长缓存，R24 回归守卫，runner 层 only，opt-in）

背景（#2443 / PR #2746，chart 0.1.31）：`repo.huaweicloud.com` 的
`/ubuntu(-ports)/dists/<suite>/<component>/by-hash/<alg>/<hash>` 落在
`cache deny hc_repo mutable_meta_with_by_hash` 的覆盖范围内，被当作可变索引拒绝
缓存。但 by-hash 是内容寻址的不可变对象：文件名就是内容 sha256，源站回
`Cache-Control: max-age=1296000`（15 天）+ ETag（实测 `Expires` 是过去时间），
可安全长缓存。不放行的代价是每次 `apt-get update` 全量回源（cn12-001 单副本
81 分钟 592 次请求 / 28 个对象 / 560 次 `TCP_MISS` / 1.8 GiB）。

触发：`gh workflow run test-squid.yaml -f apt_byhash=1`（仅 workflow_dispatch；
可用 `-f apt_byhash_release=<Release URL> -f apt_byhash_index=<索引路径>` 换套件/镜像）。

| 阶段 | 场景 | 判定 |
|---|---|---|
| `apt-byhash-immut` | 证明「可长缓存」的前提成立：① 源站真值两遍（不同 cache-buster，绕开边缘缓存）② 条件请求（`If-None-Match` 用首遍 ETag）③ 对端镜像 `mirrors.huaweicloud.com` 同路径 ④ 非 by-hash 的索引本体当前内容。每路取回的字节都算 sha256 与文件名里的哈希比对 | 任一路 sha256 ≠ 文件名哈希 = **FAIL**（内容漂移/变体混入，长缓存不安全）；条件请求回 304 = 实体未变的直接证据；各路都不可达 = SKIP。该阶段不需要 squid，可本地直跑 |
| `apt-byhash-hit` | 源站直连取 `Release`（默认 `ubuntu/dists/jammy/Release`），在 SHA256 段按 `BYHASH_INDEX`（默认 `main/binary-amd64/Packages.gz`）取哈希，拼出 `/by-hash/SHA256/<hash>` URL；经 squid 连打 6 发（固定 `Accept-Encoding: identity`，与 apt 取索引形态一致） | 出现任一严格 `hit`（`Cache-Status: ...;hit;...`）= PASS；`detail=mismatch`（缓存里有条目但 Vary/编码变体不一致）不计 HIT，若 6 发全是 mismatch 判 **FAIL**（缓存键被变体拆散，长缓存收益不成立）；每发 200 的响应体 sha256 必须等于文件名哈希，否则 **FAIL**（内容寻址对象被换掉/变体混入）；6 发全 MISS/no-cache = **FAIL**（chart 未到 0.1.31 或 squid.conf 未生效，deny 例外未落地）；无代理/无 squid 痕迹/上游不可达/Release 无该索引 = SKIP。HIT 时留档 Age（源站 Age 实测已 >3600s，靠 `immutable_file` 豁免不进 `squid_stale_index_hit_total`——该豁免只在 squid 内部日志/Prometheus 可见，runner 侧只作旁证） |
| `apt-byhash-mutable` | 同一 dists 下非 by-hash 的可变索引（`dists/<suite>/InRelease` 与 `dists/<suite>/<BYHASH_INDEX>`）各带 run 唯一 query 连打 3 发（唯一 query 保证缓存键本 run 首现，排除历史条目干扰） | 任一发由缓存作答 = **FAIL**（`!by_hash` 例外放太宽，deny 失效 → 回到 2026-10-29 索引陈旧形态）；全部 MISS/no-cache（≥3 发）= PASS；无 squid 痕迹/全部非 200 = SKIP |

说明：域级 ACL（`hc_repo dstdomain`）决定了**不能用 mock origin 复现**——pod IP
永远不匹配 `mutable_meta_with_by_hash` 的 deny，因此本组只走真实域。`byhash` 用
裸 URL（真实 apt 形态），`mutable` 用唯一 query（确定性判定 deny 覆盖面）。

本地冒烟（无 squid，两阶段均记 SKIP，只验脚本逻辑）：

```bash
RESULTS=/tmp/apt-byhash bash test-squid/repro-apt-byhash.sh byhash
RESULTS=/tmp/apt-byhash bash test-squid/repro-apt-byhash.sh mutable
```

## 结论口径

- **PASS**：判定项全部达标（缓存 MISS→HIT 无缓存头等"数据记录"场景不阻断结论，但计入数据）。
- **FAIL**：任一判定项失败；`meta-trace` FAIL 时整套结果作废（测试本身无效——流量没走 squid）。
- **套件退出码 gate**：run-suite.sh 结束时按 TSV 汇总——存在 status=1 的阶段 → 脚本非零退出，
  workflow job 随之 FAIL（禁止"阶段失败但 job 全绿"）。
- 性能数字（吞吐/时延）只在与基线同 run 对比时有效（R4），跨 run 对比需同配置同 runner。

## 已知实现注记（2026-09-29 首轮 run 实测反馈）

| 发现 | 处置 |
|---|---|
| squid 7.7.2 发 `Cache-Status: squid-cache;detail=…`（RFC 9211），不发老式 `X-Cache-Lookup` | cache-hitmiss 解析改为 Cache-Status 优先 |
| squid 对坏域回 502 错误页，curl 无 `-f` 时 rc=0 | failure-face 一律加 `-f` |
| 阶段 FAIL 后 job 仍 success | run-suite.sh 末尾加 TSV 汇总退出码 |
| **容器层发现**：CANN 镜像自带 `/root/.gitconfig`，全局 `insteadOf` 把 github.com 重写到 `gh-proxy.test.osinfra.cn`；checkout 失败根因是 token extraheader 挂在 `http.https://github.com/` 上，重写后 URL 不匹配 → gh-proxy 收到匿名请求 → 401（run 36538608282 实锤）。**gh-proxy 是环境正道，gitconfig 保留、不需要 gh-proxy 专属凭据** | checkout 前给重写目标挂同一份 token：`HOME=/root git config --global http.https://gh-proxy.test.osinfra.cn/.extraheader "AUTHORIZATION: basic …"`；另加独立场景 `artifact-download`：runner 层上传随机载荷，容器层用 `dawidd6/action-download-artifact@v9` 按 `run_id` 下载并 sha256 校验（GHA artifact 流量经 squid） |
