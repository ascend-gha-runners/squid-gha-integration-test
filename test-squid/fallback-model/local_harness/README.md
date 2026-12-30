# local_harness（可选，未随本 PR 完整交付）

目标（手动/agent 本地，非 CI 门禁）：用真实 nginx（渲染后的 fallback-proxy-nginx-conf，仅替换 __RESOLVER__/证书/日志路径）+ mock TLS upstream 跑故障注入，以 X-Mock-Tier 与 sidecar JSON access log 的 upstream_status 对账模型预测；并用真实 pip/uv 安装小对象验证“第一级成功 / 第一级失败→第二级成功”。

当前 PR 交付：M1（facts/tests/check/mutations）+ skill + W12（运行时 hash/消费者 oracle 脚本与手动 job）。本目录仅保留设计说明，避免在 PR CI 引入 nginx/docker 依赖。

建议的最小 harness（后续实现）：
1. 本地 extract.py 可选输出 rendered nginx.conf（后续 --dump-rendered）；不把 raw 配置提交进 facts。
2. 生成自签证书（同 fallback-proxy-init）；本地 DNS/--resolve 使 upstream hosts 指向 mock；mock TLS 按 Host 路由 OK/FAIL(状态码)/REDIRECT(Location)/超时。
3. 对每条链跑 2^n 掩码子集（全量在 M1 已覆盖），断言客户端 status/Location、X-Fallback-Proxy: 1、log upstream_status（如 502 : 200）、X-Mock-Tier 与模型 attempts 一致。
4. 3xx：白名单内跟随、白名单外 302、自循环 10 次→500；sub_filter：R2/ftp/mirror 归一化 + #sha256 保留 + metadata 字节不变；真实 pip/uv 安装 filelock。

不在本 PR 承诺：容器层/CI 自动化故障注入（由 W12 与现有 chart 单测/本地注入分层替代）。
