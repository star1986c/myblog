# Hermes Agent v1.0.0 Olympus：亮点与 Cloudflare Chat 兼容性

检查日期：2026-12-09（Asia/Taipei）。目标官方 v1.0.0；用户最近明确的线上基线为 v0.23.5。本次未连接或升级 NAS。

> 后续实施：下文保留更新前的评估结果。Android 2.26 (37)、iOS 0.1.9 (10) 已修复指令缺口，
> 并补充 `/background` → `/bg`；当前验证和构建结果见 [同步更新记录](hermes-v1.0.0-client-update.md)。

## 结论

**Cloudflare Chat 0.3.12 的核心功能通过 v1.0.0 本机隔离验证，现有 App 命令菜单仍有兼容缺口。建议先适配菜单，再安排升级。**

- 消息收发、FIFO 排队、流式最终确认、附件契约、审批请求绑定、重连、多 profile 和原生准入通过。
- 插件六个发布文件、版本号和现有 ZIP 均未变；继续保留 `plugins.isolation: in_process`。未发现必须调整 Worker 协议的事项。
- Android/macOS 当前仓库命令目录各有 9 个旧名称被停用；上游只回复更名提示，不执行对应功能。问题与上次 v0.23.6 检查一致，没有因 1.0 发布而消失。
- 不更新客户端仍能普通聊天，也可手动输入新命令；若要求现有菜单继续正常使用，需要适配客户端。

1.0 对长期运行、自动化和维护能力更有吸引力，但不意味着所有新功能可直接进入自有 App，也不表示本次已验证 NAS 安装或所有上游功能。

## 发布亮点及适用范围

官方 2026-12-08 发布说明是从 v0.23.0 起的累计整理，明确包含 v0.23.1～v0.23.6。以下是 Olympus 亮点，不应全部算作相对 v0.23.5 的新增收益。

| 亮点 | 对当前使用方式的意义 |
|---|---|
| Gateway 可动态启用通道，更新时等任务空闲再重启 | 更适合 NAS 常驻；本次未验证生产服务管理与动态重载全过程 |
| prompt cache 生命周期与空闲压缩 | 有助于管理长对话成本；效果取决于模型提供方，不能承诺固定节省比例 |
| 子代理可继续执行，自动恢复可选 | 长任务中断后更容易接续；自动恢复需显式开启 `delegation.auto_resume` |
| MCP 统一管理与重连 | 核心增加管理能力；当前注册表中 `/mcp` 是 CLI/终端命令，不等于 Cloudflare Chat 获得交互式 MCP 管理面板 |
| 官方 Desktop/Web 重做，Cloud 机器发现、群聊及任务 Inbox | 主要属于官方客户端；自有 App 不会自动拥有这些页面或群聊协议 |
| 远端 Agent 操作本地电脑 | 依赖官方 Desktop 的本机授权功能，默认关闭，不由 Cloudflare Chat 0.3.12 自动提供 |
| 无人值守任务的发布/推送限制 | 可能改变定时任务和后台任务执行 GitHub 写入或发布的行为；普通聊天审批已回归，所有无人值守命令组合未覆盖 |

对比固定 v0.23.6 源码，本次确实仍有 Gateway、审批、插件管理、凭据和存储变化；命令注册表新增了 CLI-only 的 `/mcp`。因此既不应把 1.0 当作单纯换版本号，也不应把累计发布说明中的每一项都计为本次新增。

## 当前命令菜单问题

对当前仓库两份 45 项命令目录，调用真实 1.0 注册表和 Gateway 命令解析方法，确认下面 9 项只返回更名提示：

| 旧入口 | 新入口 |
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

这些是入口映射，不保证所有参数可机械替换；`/subgoal remove` 等动作和 heartbeat 预设需按新语义调整。省略号是上游提示的占位符，不是可直接发送的完整命令。实际手机/电脑安装包是否与仓库一致未核验。

## 固定环境与验证结果

- 官方 tag commit：`2e0157dd930767521e3f9ed1a7f61a7b59a0576d`，经 annotated tag 解析确认。
- 插件 0.3.12，声明 Hermes `>=0.22.6`。
- macOS arm64、Python 3.14.10、独立 venv，使用官方 `uv.lock` frozen core 安装；cryptography 50.0.2、websockets 15.0.1 满足插件范围。
- 官方归档 30,376 个普通文件与解包源码逐字节一致；未修改上游运行源码，仅由官方脚本生成安装版本 stamp。
- 临时 home、合成密钥和 loopback。主测试进程阻止外部 DNS/TCP；模型、Relay/WSS、HTTP/R2 使用测试替身。插件加载、Gateway、SQLite、审批解析及加解密为真实实现。

| 检查 | 结果 |
|---|---|
| 插件单测 | 93/93 通过 |
| 真实 Hermes 运行集成 | 15/15 通过 |
| 常规审批与 request_id 关联场景 | 38+14 通过 |
| 流式脱敏、长中文/emoji 与结束确认 | 3/3 通过 |
| 直接读取 profile 文件后的隔离及排队 | 2/2 通过 |
| 源码 / ZIP 原生准入 | 各 15/15 通过 |
| Node 协议、流式与直传 | 19/19 通过 |
| v0.23.5 / v0.23.6 合成数据库升级 | 四份通过 |
| 客户端命令检查 | 两端各确认 9 个停用入口 |

本轮无需再调整已有审批或运行验证脚本；工作区里的这两份脚本改动来自此前检查。原生准入仍有私有 helper 引用提示，继续保持 in_process；当前通过不代表未来版本自动兼容。

### 数据升级

复制此前真实旧版创建的合成数据库：v0.23.5 schema 33 与 v0.23.6 schema 34，各 default/personal 两份，分别含 3 个会话、8/9 条消息。使用 SQLite backup 复制，未读取生产数据。

1.0 打开后均升至 schema 35，原消息 ID、正文、工具调用关联和会话路由字段不变；旧历史搜索、完整性检查、关闭重开、追加、再次重开及搜索新消息均通过。既有 handoff 标记及普通 worker 的区别保留。

schema 35 针对子代理继续执行后的父会话标记修复。上述夹具验证历史延续及升级过程，不覆盖该迁移的每一种损坏状态。升级前保留一致性数据库备份；没有验证旧程序直接打开升级后的 DB，回退需使用匹配的数据备份。

### 环境准备问题

最初复用的 uv 缓存中 browser-harness 的 metadata 已被系统清理，导致依赖安装未完成，首轮测试因缺少 ruamel 等依赖中断。改用全新临时缓存，按相同锁文件安装成功后，全部核心检查通过。最初日志保存在 `environment-attempt1/`。没有改变依赖版本、插件或上游逻辑来获得通过。

## 上游发布状态与边界

官方 release 明确列有部分 CI 豁免，并解释为测试夹具和一次性环境问题，不能表述为全部 CI 无条件通过；也不能仅据此认定 Cloudflare Chat 有故障。

截至本次查询，上游 [#166476](https://github.com/NousResearch/hermes-agent/issues/166476) 报告同一 1.0 固定提交在 Windows Desktop 上出现 32 项 admission 队列满后无法恢复的情况。其复现步骤尚未由报告者作为单测执行。本次普通 FIFO 测试通过，但没有复现满队列/跨重启场景，也没有确认该报告在 Cloudflare Chat 上成立。源码同时存在 native-session recovery 路径，不能把 issue 对 Desktop 的推断直接当作所有平台的已证实行为。

本机测试不覆盖 NAS/Linux、生产安装器、实际模型、真实 Cloudflare/R2、媒体解码、Bark/APNs、全部 MCP/定时任务组合，以及官方远程电脑控制、热加载和复杂故障恢复。对这些能力的说明来自官方发布与源码，不是本次端到端验收结果。

## 交付

- 证据：`output/hermes-v1.0.0-audit/`，含 `summary.json`、哈希、环境记录、接口差异、各测试日志、命令清单和迁移脚本。
- 临时源码/venv：`/private/tmp/hermes-100-audit/`；常规复跑 `python3 output/hermes-v1.0.0-audit/run_checks.py`。
- 初次命令检查成功表示检测到兼容缺口；后续 `run_checks.py client-commands` 已切换到新的 6 项兼容测试，验证修正后的目录。迁移重跑必须准备全新合成数据库副本，不应覆盖已追加消息的证据。
- 插件 ZIP SHA-256 不变：`b5bfd58f7a73198ec85805fa9b1368b5c2c3a898c6341a7f30f6b272744684f6`。

本轮未修改插件、App、Worker、NAS，未提交、推送或部署；保留已有工作区改动。

来源：[官方 Olympus 发布说明](https://github.com/NousResearch/hermes-agent/releases/tag/v1.0.0)、[命令注册表](https://github.com/NousResearch/hermes-agent/blob/v1.0.0/hermes_cli/commands.py)、[存储迁移](https://github.com/NousResearch/hermes-agent/blob/v1.0.0/persistence/sqlite/_schema.py)、[native 队列恢复](https://github.com/NousResearch/hermes-agent/blob/v1.0.0/gateway/session_authority.py)。
