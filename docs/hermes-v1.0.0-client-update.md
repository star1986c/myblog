# Hermes v1.0.0：Android、iOS 与 Cloudflare Chat 同步更新

日期：2026-12-09（Asia/Taipei）。对应官方 Hermes v1.0.0，固定提交
`2e0157dd930767521e3f9ed1a7f61a7b59a0576d`。

## 交付版本

| 组件 | 本次结果 |
|---|---|
| Android | **2.26 (37)**，Debug APK 已构建并校验签名 |
| iOS | **0.1.9 (10)**，构建和签名验证通过；随后按用户授权通过 Wi-Fi 覆盖安装到 iPhone |
| Mac 应用 | **1.17 (21)**，Release 构建、签名校验通过，已更新 `/Applications/My Notes.app` 并重新启动 |
| Cloudflare Chat | 保持 **0.3.12**；补充兼容检查脚本和交付说明，运行代码、依赖、ZIP 不变 |
| Worker | 不需要修改或部署 |

本次完成源码更新、测试、构建、Mac 应用安装及 iOS 续签固定快照同步；随后按用户另行授权安装 iPhone。没有升级 NAS、提交或推送。
新版菜单以 Hermes v1.0.0 为目标；先升级 NAS 核心，再使用新指令。旧核心的普通消息协议不变，
但不能假设新增指令在旧版本可执行。

## 用户可见变化

Android 和 Swift 目录由 45 个入口合并为 **40 个有效入口**，Android 保留 **90 个引导式操作**。
iOS 继续将选中的指令填入输入框，由用户补参数并发送，不会自动执行。

| 更新前 | 更新后 |
|---|---|
| `/commands` | 合并到 `/help`，支持页码、skills 和关键词 |
| `/sessions` | 合并到 `/resume`，支持搜索、全部来源、未命名会话及按名称/ID/编号恢复 |
| `/codex-runtime` | 合并到 `/model --runtime`；只提供查看、`auto`、`codex_app_server` |
| `/subgoal` | 合并到 `/goal`：`add`、`subgoals`、`remove N`、`remove all` |
| `/heartbeat` | 改为 `/loop`；原周期行为使用 `--later --forever`，清除使用 `stop` |
| `/egress` | 合并到 `/status` 的服务端状态输出 |
| `/reload-mcp`、`/reload-skills` | 合并为 `/reload mcp`、`/reload skills` |
| `/platform` | 改为 `/platforms`，保留 list/pause/resume |
| `/background` | 补充发现其未在 v1.0.0 注册，改为 `/bg` |

另增加 `/mute`：无参数切换暂停/恢复普通消息触发回复，可输入 `30m`、`2h`、`1d` 定时暂停。
静音期间指令仍可使用；这不是手机通知的免打扰设置。
修正 `/debug` 说明：无参数只展示分享说明，上传须显式输入 `/debug upload`。
Android 设置新目标使用 `/goal -- 内容`，避免目标内容以控制词开头时被解释成子命令。

官方 `/mcp` 在此固定版本中属于 CLI-only，未加入消息平台菜单。
官方 Desktop 群聊、Inbox 和远程电脑控制不属于本次自有客户端协议更新。

## Cloudflare 插件

继续使用 `cloudflare_chat 0.3.12` 与 `plugins.isolation: in_process`。
审批卡仍绑定准确的 request ID，缺失 ID 时拒绝执行，不能回退为队列中的另一请求。
未修改会话映射、加密、附件、流式事件、Bark 分类或依赖范围。

新增 `integrations/hermes-cloudflare-chat/tests/verify_real_hermes_commands.py`：

- 编译并运行实际 Java 目录，校验所有入口、别名和 90 个操作的命令名均为消息平台可用指令。
- 对比 Swift 目录顺序与名称；检查重复、停用和 CLI-only 名称。
- 用上游实际 goal 分派函数、loop/mute 参数解析器验证关键操作语义；goal 的存储边界使用合成管理器，避免真实目标执行。
- 此测试与 stub 单测分进程运行，需要 JDK 17+ 和固定 Hermes checkout 的 Python 环境。

## 验证结果

| 验证 | 结果 |
|---|---|
| Android Debug 构建 | 通过；APK 版本 2.26 / code 37，`apksigner verify` 通过 |
| iOS 模拟器构建 | 通过；产物版本 0.1.9 / build 10 |
| iOS 固定快照 Release 真机架构构建 | 通过，无签名构建；未连接或安装手机 |
| 续签脚本离线回归 | 15 项通过 |
| Mac Release 构建与安装 | 通过；1.17 (21)，签名有效、安装目录与构建产物逐文件一致，新进程启动确认 |
| Swift NotesCore / macOS UI 单测 | 90 + 17 项通过 |
| 新增真实 Hermes 指令兼容检查 | 6 项通过 |
| 插件单元测试 | 93 项通过 |
| 真实 Hermes runtime | 15 项通过 |
| 真实审批回归 | 38 + 14 项通过 |
| 流式 / profile hydration | 3 + 2 项通过 |
| 原生准入：源码 / ZIP | 各 15 项通过 |
| Node 原生契约、协议、流式、多路复用、直传、附件 | 30 项通过 |
| Android 指令 UI 静态检查 | 通过 |
| Android UI 完整静态检查 | 22 项通过，3 项既有断言失败，详见下文 |

Android UI 完整检查并非全绿：caption 字符串声明、附件发送调用顺序、工具按钮背景的三个源码正则
仍针对旧实现。这三项均在修改前 `HEAD` 重现，本次未改这些功能；另一个旧的指令按钮文案断言
已随本次目录测试同步修正。基线为 21 通过 / 4 失败，更新后为 22 通过 / 3 失败。

日志位于 `output/hermes-v1.0.0-update/`；真实 Hermes 分项日志位于
`output/hermes-v1.0.0-audit/`。本次不代表 NAS/Linux、真实模型、手机安装、端到端消息或通知验收。

## 构建产物

- Android：`output/hermes-v1.0.0-update/my-notes-2.26-debug.apk`
  - SHA-256：`6e5d467340ef07e26101675cff61df2d662d75d3174e4c8a85efd63b29f19b1b`
  - 使用项目现有 Debug 签名配置；本次未执行覆盖安装。
- iOS 模拟器：`/private/tmp/mynotes-hermes100-ios/Build/Products/Debug-iphonesimulator/MyNotes.app`
  - 此产物不能直接安装到 iPhone；真机安装需原有 Xcode 签名流程。
  - 续签固定副本已更新为 0.1.9 (10)，随后使用该副本完成真机签名和安装；模拟器产物不是手机安装包。
- Mac：`output/My Notes.app`；实际安装为 `/Applications/My Notes.app`，版本 **1.17 (21)**。
- 插件：`output/cloudflare_chat-0.3.12.zip`
  - SHA-256：`b5bfd58f7a73198ec85805fa9b1368b5c2c3a898c6341a7f30f6b272744684f6`
  - 六个白名单文件、CRC、无 macOS 元数据、与源码逐字节一致均已验证。
  - 与原包完全相同，已安装 0.3.12 无需再次替换。

## 续签副本与 Mac 应用安装记录

第一阶段按用户确认，只更新副本和 Mac 应用，不安装 iPhone；以下保留该阶段记录。

- 固定副本：`~/Library/Application Support/MyNotesRenewal/source/local-0.1.9-10-67ea83ff6521bbdc/`。
- 源码清单：81 个文件，清单 SHA-256：`67ea83ff6521bbdc97f93ea2a8b27f620e76cb8d8f2126b3aa79c53f65788d51`。
- 配置、清单、元数据在持有 `run.lock` 的情况下更新，并通过原续签脚本的 `check_source()` 验证。
- 旧配置备份：`~/Library/Application Support/MyNotesRenewal/upgrade-backups/0.1.8-to-0.1.9-20261209T012445Z/`；旧源码目录继续保留。
- `renew.py`、`state.json`、`status.json` 字节不变；未接触手机或描述文件，未更新已安装版本、到期时间或自动任务。
- 手机若仍为旧版，手动续签会触发版本保护；需要先通过正常升级流程安装 0.1.9 (10)，再使用新固定副本续签。
- Mac 旧应用备份：`output/hermes-v1.0.0-update/backups/20261209T012519Z/My Notes-1.16.app`。已正常退出旧进程、替换应用包并确认新进程启动；用户数据目录未改动。
- 详细机器可读结果：`output/hermes-v1.0.0-update/renewal-install.json`、`macos-install.json`；构建日志同目录。

后续用户明确授权安装手机，已于 2026-12-09 09:30（台北）通过 Wi-Fi 将 0.1.8 (9)
覆盖升级为 **0.1.9 (10)**，手机版本和签名均确认通过，续签状态同步更新。
新签名到期为 **2026-12-16 09:29:48（台北）**。固定源码未变，详细记录见
[iPhone 升级记录](ios-manual-renewal.md#2026-12-09升级到-019-10)。

依据：[官方发布说明](https://github.com/NousResearch/hermes-agent/releases/tag/v1.0.0)、
[固定版本命令注册表](https://github.com/NousResearch/hermes-agent/blob/v1.0.0/hermes_cli/commands.py)、
[固定版本消息指令说明](https://github.com/NousResearch/hermes-agent/blob/v1.0.0/website/docs/reference/slash-commands.md)。
