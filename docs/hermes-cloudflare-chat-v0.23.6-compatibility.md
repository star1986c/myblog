# Hermes v0.23.6 升级评估与 Cloudflare Chat 0.3.12 兼容性

检查日期：2026-12-05（Asia/Taipei）。当前基线 v0.23.5；仅本机隔离检查，未升级 NAS、部署 Worker 或更改 App。

## 建议

**如果 v0.23.5 使用稳定，建议暂缓升级，先同步客户端命令菜单，再安排升级。** v0.23.6 有功能收益，但对 NAS + 自有 Cloudflare Chat 的日常聊天，没有从本次检查中发现必须立即升级的理由。

兼容性需要分开看：

- **Cloudflare Chat 0.3.12 核心链路通过**：消息、排队、流式、附件、审批、重连、多 profile 和原生加载通过本机验证，插件六个发布文件及既有 ZIP 无需改动，继续使用 `plugins.isolation: in_process`。
- **现有 Android/macOS App 命令菜单存在实际兼容缺口**：两份 45 项命令目录各有 9 项被 v0.23.6 停用。上游只返回换用新命令的提示，不会执行旧命令，也不会自动改写。
- 不更新客户端仍可以正常聊天，并手动输入新命令；若要求菜单和快捷入口保持原有功能，则需要做命令目录适配。没有发现此次需要改动 Worker 协议的证据。

## 对现有使用方式的升级收益

| 变化 | 对当前使用方式的意义 |
|---|---|
| `/mute` 会话静音开关，支持时长 | 可在聊天端使用文本命令控制回复；是否值得升级取决于是否需要这一功能 |
| `/usage` 与状态栏显示 prompt cache 状态 | 更容易判断缓存是否仍有效；显示改进本身不等于推理更快或必然省 token |
| `/loop --forever`、`--later` | 对周期性任务有用，但原有 `/heartbeat` 入口需要改用新语法 |
| 定时任务 Inbox | 官方 Desktop/Web 的新界面；自有 Android/macOS App 不会仅因核心升级而自动获得该页面 |
| 插件和包管理处理优化 | 可能改善加载/维护过程；本次未测 NAS 启动耗时，不承诺聊天速度提升 |
| 飞书/Lark、QQ、钉钉、微信迁移为插件 | 主要影响这些通道及安装过程，Cloudflare Chat 本来就是插件 |
| ByteRover、RetainDB 移除 | 若其他 profile 使用这两类记忆提供方，升级前需另行迁移；本次未读取线上配置确认是否使用 |

官方发布记录称相对 v0.23.5 累积约 586 个 PR、2,533 个非合并提交、4,998 个文件变化，不能仅凭“补丁版本”判断改动很小。本文没有把所有变动视为性能或稳定性提升。

## 命令菜单兼容缺口

检查当前仓库的 Android `HermesCommandCatalog.java` 与 macOS `HermesCommandCatalog.swift`，并调用目标版本真实命令注册表及 `GatewayInboundMixin._hm_resolve_command`：以下旧名称仅返回 retirement notice，不执行对应功能。

| 现有菜单命令 | v0.23.6 指向的新入口 |
|---|---|
| `/commands` | `/help` |
| `/sessions` | `/resume` |
| `/codex-runtime` | `/model --runtime` |
| `/subgoal` | `/goal add` |
| `/heartbeat` | `/loop … --later --forever` |
| `/egress` | `/status` |
| `/reload-mcp` | `/reload mcp` |
| `/reload-skills` | `/reload skills` |
| `/platform` | `/platforms` |

这是入口对应关系，不是所有参数都能机械替换的保证；如 `/subgoal remove`、`/heartbeat` 的预设动作，需要按新命令语义分别适配。新 `/loop` 中的省略号是提示占位，不能作为实际完整命令发送。

客户端选择命令后将原 invocation/预设参数填入输入框；本次没有发现插件或 Worker 会将这些旧命令转换成新命令。实际已安装客户端是否与仓库一致未核验，因此上述清单以当前仓库版本为准。

## 固定版本与环境

- 目标官方 v0.23.6：`a6d60eda2aa6d0bf59189a79647ca8e35600a141`，已通过 annotated tag 对象确认。
- 对比/造数基线官方 v0.23.5：`a428f5344f777ccafe389c79d5b09384abef1437`。
- 插件 0.3.12，声明 `requires_hermes: >=0.22.6`。
- macOS arm64、Python 3.14.10，独立 venv，按目标官方 `uv.lock` frozen 安装 core 依赖；cryptography 50.0.2、websockets 15.0.1 满足插件声明。
- 官方归档 28,401 个普通文件与解包源码逐字节一致。未修改上游运行源码；仅用官方脚本生成归档安装的版本 stamp。
- 临时 home、合成密钥和 loopback，禁止测试进程外部 DNS/TCP；真实插件加载、Gateway、SQLite、审批与加解密，模型/Relay/WSS/HTTP/R2 边界使用测试替身。

## 验证结果

| 检查 | 结果 |
|---|---|
| 插件单测 | 93/93 通过 |
| 真实 Hermes 运行集成 | 15/15 通过 |
| default/personal 常规审批 | 38/38 通过 |
| 审批请求 ID、乱序、超时、重复点击、缺失 ID | 14/14 通过 |
| 分片秘密脱敏与长中文/emoji 流式 | 3/3 通过 |
| 真实 profile 文件加载后的隔离与排队 | 2/2 通过 |
| 源码 / 既有 ZIP 原生准入 | 各 15/15 通过 |
| Node Relay 协议、流式和直传 | 19/19 通过 |
| v0.23.5 schema 33 → v0.23.6 schema 34 | 两份合成数据库通过 |
| 修改后的审批验证脚本对 v0.23.5 回归 | 38+14 场景通过 |
| 客户端命令兼容检查 | Android/macOS 各发现 9 个停用入口 |

运行测试覆盖启用/禁用、加载与注册表、多 profile 凭据/密钥/目录隔离、基类签名、普通回复、忙碌时命令、真实 SQLite FIFO 排队、加密交付、流式最终确认、媒体及大附件契约、澄清/模型选择、断线补收、进程锁和独立 cron sender。

### 首轮审批测试中断及处理

上游将审批实现迁入 `approval` 包。插件使用的 `tools.approval` 等入口保留官方兼容转发，但测试造队列所用私有 `tools.approval_gateway_wait` 已不存在。

仅在 `tests/verify_real_hermes_approval.py` 增加入口选择：旧版仍用原类，新版用真实 `approval.gateway_wait._ApprovalEntry`。保留真实队列、resolver、加密点击和原有全部断言；没有添加伪造模块或修改插件来获得通过。调整后目标版本及 v0.23.5 都通过，首轮失败日志保留。

### 数据迁移

用真实 v0.23.5 创建 default/personal 两份合成 DB，每份 3 个会话、8 条消息，含中文、emoji、工具调用、子代理。另构造 v34 修复的无标记 handoff 状态，并保留未 handoff 的对照子代理及 v33 备份。

目标版本打开后：

- schema 33 升至 34；历史消息 ID、正文、工具调用关联、会话路由/profile 字段保持一致。
- 已 handoff 的合适子代理补齐 `_chat_adopted`；普通对照子代理没有被误标。
- 旧历史全文搜索、SQLite 完整性、关闭重开追加、再次重开读取及搜索新消息均通过。

因此升级前应保留各 profile 的一致性数据备份；没有验证旧程序直接打开迁移后的 DB，回退应使用配套旧程序与数据备份。

## 限制与交付

未连接 NAS、读取生产密钥/数据库/日志，也未验证 Linux、真实模型、Cloudflare/R2、媒体解码、Bark/APNs、手机端到端体验或所有 MCP/cron 组合。原生准入仍提示部分私有 helper 依赖；本次通过不代表以后版本自动兼容。

公开问题检索没有检出以 `cloudflare_chat` 命名的 issue；这不证明不存在问题。检索还包含 Desktop、Matrix、profile 改名等其他问题，部分报告版本高于固定 tag，未将它们直接归为本插件或稳定 tag 的故障。

本次仅新增报告、隔离验证证据并调整审批测试导入；插件发布文件、版本号、ZIP、Worker、App 均未变。未提交、推送或部署，保留此前工作区改动。

- 证据：`output/hermes-v0.23.6-audit/`，含 `summary.json`、接口差异、环境与哈希、各测试日志、命令清单及迁移脚本。
- 临时源码/venv：`/private/tmp/hermes-0236-audit/`。
- 常规复跑：`python3 output/hermes-v0.23.6-audit/run_checks.py`；其中命令检查成功表示成功复现兼容缺口，并非所有菜单兼容。
- 迁移验证需全新合成夹具，依次执行 `migration-create` 和 `migration-verify`，不要覆盖现有证据。
- 既有 ZIP SHA-256：`b5bfd58f7a73198ec85805fa9b1368b5c2c3a898c6341a7f30f6b272744684f6`。

来源：[v0.23.6 发布说明](https://github.com/NousResearch/hermes-agent/releases/tag/v0.23.6)、[停用命令表与处理](https://github.com/NousResearch/hermes-agent/blob/v0.23.6/hermes_cli/commands.py)、[Gateway 命令解析](https://github.com/NousResearch/hermes-agent/blob/v0.23.6/gateway/run_inbound.py)、[schema 34 迁移](https://github.com/NousResearch/hermes-agent/blob/v0.23.6/persistence/sqlite/_schema.py)。
