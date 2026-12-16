# Cloudflare Chat 0.3.12 与 Hermes v0.23.2 兼容性检查

日期：2026-11-18（Asia/Taipei）。本次为本机隔离验证，未连接或升级 NAS，未部署 Worker 或 App。

## 结论

现有 Cloudflare Chat **0.3.12 通过 Hermes v0.23.2 的本机兼容验证，可以安排升级 Hermes**。未发现必须修改插件、Worker 或 App 的兼容问题；插件六个发布文件和原有 ZIP 均未修改。

继续使用 `plugins.isolation: in_process`。原生校验仍提示若干私有接口依赖，这不是本版本的加载失败，也不代表未来版本一定兼容。

## 固定版本与环境

- Hermes 目标：官方 `v0.23.2`，commit `ae2a81ccc00e9b7c06301523e5bb09608397149c`。
- 数据库造数基线：官方 `v0.23.0`，commit `2bd378ed1b8d6bf2192cb26e0a55ff3091e6bd19`。
- 插件：当前仓库 `integrations/hermes-cloudflare-chat/cloudflare_chat`，版本 `0.3.12`，要求 `>=0.22.6`。
- macOS arm64、Python 3.14.10；独立 venv，按 v0.23.2 官方 `uv.lock` 使用 `uv sync --frozen --no-dev --no-install-project` 安装 core 依赖。
- cryptography 50.0.2、websockets 15.0.1，满足插件声明；未另行升级依赖或修改上游运行源码。
- 官方完整归档 26,190 个普通文件与解包源码逐字节核对；为无 `.git` 的源码归档使用官方脚本生成 v0.23.2 `install-stamp.json`，确保加载器检查实际目标版本。
- 测试子进程使用清理后的环境变量、临时 home 和合成密钥；主测试进程禁止外部 DNS/TCP。模型、Relay/WSS、HTTP/R2 使用测试替身，审批解析、SQLite 调度、加密、插件注册及基类逻辑使用真实实现。

## 验证结果

| 检查 | 结果 |
|---|---|
| 插件单测 | 93/93 通过 |
| 真实 Hermes 运行集成 | 15/15 通过 |
| default / personal 常规审批 | 38/38 场景通过 |
| 旧卡片、超时出队、乱序并发、重复点击及缺失 ID | 14/14 场景通过 |
| v0.23.2 流式变化专项 | 3/3 通过 |
| 源码原生插件准入 | 15/15 通过 |
| 既有 ZIP 解包后的原生准入 | 15/15 通过 |
| Relay 协议、流式、直传 Node 回归 | 19/19 通过 |
| v0.23.0 schema 32 → v0.23.2 schema 33 | 2 个 profile 的合成数据库通过 |
| ZIP 内容与源码一致性 | 六个发布文件逐字节一致 |

既有插件单测和真实运行、审批脚本无需调整即通过。业务插件源码、版本号、Worker 和客户端均未修改。

### 运行覆盖

真实运行覆盖启用/禁用与原生加载、多 profile 注册表/凭据/密钥/缓存隔离、重写方法签名、普通回复、忙碌时 `/status` 与 `/stop`、真实 GatewayRunner + SQLite 的 FIFO 排队、加密交付、流式同消息最终确认、图片/文档/语音/视频/归档传输契约、大附件上传票据与确认、澄清及模型选择、断线补收、跨进程实例锁和独立 cron sender。

附件测试使用合成字节与 HTTP/R2 替身，验证接口、加解密和路由，不代表真实媒体解码、真实上传吞吐量或外部网络已验证。独立 cron sender 通过不代表上游 cron 调用 MCP 的所有场景都通过。

### 流式变化专项

使用真实 GatewayStreamConsumer、真实 Cloudflare 适配器和加密消息往返，而非仅测试上游脱敏函数：

1. 测试密钥按 5 字符片段进入流；解密所有中间帧和最终帧，未出现测试密钥主体的连续 8 字符片段，最终回复正常结束，无额外完整回复。
2. Bearer 标签和值分开发送、PEM 私钥分开发送；解密后的输出通过同样的片段检查，结束内容保留。
3. 超过实际平台消息上限的中文/emoji 长回复；所有编号段落恰好出现一次，`program_id`、emoji 和最后一段保留，最终确认正常。

这些确定性样例证明本插件可承接新版流式处理，不构成对任意秘密格式或任意切分方式的无泄露保证。

### 数据库迁移

用真实 v0.23.0 SessionDB 创建 default/personal 两份合成数据库，每份含 4 个会话、10 条消息，包括中文、emoji、工具调用、子代理及压缩延续关系。另构造 v33 针对的旧子代理标记缺失状态。关闭旧连接并保留 v32 副本后，用真实 v0.23.2 打开：

- schema 从 32 升至 33，SQLite 完整性检查为 `ok`。
- 既有消息 ID、正文、工具关联和会话路由字段保持一致，全文搜索仍可用。
- 子代理补齐 `_delegate_from`；压缩延续会话未被误标成新的子代理。
- 关闭后重新打开，继续追加聊天消息成功。

旧版造数复用了新版 core venv；这验证真实 schema 迁移，不是完整重测旧版依赖环境。未读取生产数据库，也未验证旧程序直接打开升级后数据库；回退应恢复旧程序及配套数据备份。

## 非阻断提示与已纠正的测试问题

- 上游原生校验警告插件引用命令、澄清、模型费用提示、锁释放等私有 helper；继续保留，不为本次检查重构。
- Python 3.14 的上游版本比较函数产生 `maxsplit` 参数弃用提示；测试全部通过。
- 初次 uv 查询因默认缓存目录不可写失败，改用临时缓存后完成 frozen 安装。
- 数据库造数首次把父会话标为压缩结束后才追加历史，被 v0.23.0 正常拒绝。仅修正夹具操作顺序为先写历史再关闭，失败日志保留；没有绕过上游保护或修改迁移逻辑。

## 升级建议及边界

1. 核对 NAS 各启用 profile 实际使用的是本次验证的 Cloudflare Chat 0.3.12，保持 `in_process`。
2. 等待任务及审批结束，按原安装方式备份 Hermes 环境、所有 profile 配置/插件和一致性数据库副本，再固定目标版本升级。
3. 升级后逐 profile 检查普通聊天、两条消息排队、长回复结束通知、图片/附件、新审批与重复点击、断线重连及 Bark/APNs。

本轮没有在 NAS/Linux、实际安装器或 Docker 镜像、真实模型、Cloudflare/R2 和手机推送上验收，也不涵盖全部第三方模型插件与 MCP 配置。兼容结论不能替代上述现场检查。

## 证据与复跑

证据目录：`output/hermes-v0.23.2-audit/`，包含 `summary.json`、环境与文件哈希、依赖安装日志、各类测试日志、专项脚本和迁移失败初始日志。源码与 venv 位于临时目录 `/private/tmp/hermes-0232-audit/`，系统清理后需按记录的 commit 和锁文件重建。

临时环境仍在时，可复跑常规检查：

```sh
python3 output/hermes-v0.23.2-audit/run_checks.py
```

迁移步骤必须依次执行 `migration-create`、`migration-verify`，且造数要求全新的 `migration-fixtures` 目录，以免覆盖已有测试证据。

既有发布包：`output/cloudflare_chat-0.3.12.zip`；SHA-256：

```text
b5bfd58f7a73198ec85805fa9b1368b5c2c3a898c6341a7f30f6b272744684f6
```

上游参考：[v0.23.2 release](https://github.com/NousResearch/hermes-agent/releases/tag/v0.23.2)、[流式脱敏](https://github.com/NousResearch/hermes-agent/pull/154211)、[v33 迁移源码](https://github.com/NousResearch/hermes-agent/blob/v0.23.2/hermes_state_schema.py)。
