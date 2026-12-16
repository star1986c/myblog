# Cloudflare Chat 0.3.12 与 Hermes v0.23.5 兼容性检查

日期：2026-12-01（Asia/Taipei）。用户已升级 Hermes，本次检查当前仓库插件与官方目标版本的兼容性，未连接或更改 NAS。

## 结论

**当前 Cloudflare Chat 0.3.12 通过 Hermes v0.23.5 的本机隔离兼容测试，未发现需要修改插件、Cloudflare Worker 或 App 的兼容问题。**

继续保留 `plugins.isolation: in_process`。本轮未修改插件发布文件、既有 ZIP、Worker、客户端或原有运行/审批测试脚本。v0.23.3 检查时加入的测试存储接口兼容分支直接适用于 v0.23.5。

结论针对仓库中的 0.3.12；没有读取 NAS 的实际插件文件、配置或日志，不能等同于已验证线上安装。

## 固定版本与环境

- Hermes 官方标签：v0.23.5；提交 `a428f5344f777ccafe389c79d5b09384abef1437`，已通过官方 annotated tag 对象解析确认。
- 插件：0.3.12，声明要求 `>=0.22.6`。
- 本机 macOS arm64、Python 3.14.10，临时独立 venv；依官方 `uv.lock` 执行 frozen core 依赖安装。
- cryptography 50.0.2、websockets 15.0.1，符合插件依赖约束；目标版本锁文件哈希与此前 v0.23.3 记录相同。
- 官方源码归档的 27,866 个普通文件与解包后源码逐字节核对；未修改上游运行源码，仅用官方脚本生成 `install-stamp.json`。
- 使用临时 home、合成凭据和 loopback 消息。测试进程阻止外部 DNS/TCP；模型、Relay/WSS、HTTP/R2 为测试替身，插件加载、Gateway 排队、SQLite、审批和加解密为真实实现。

## 测试结果

| 检查 | 结果 |
|---|---|
| 插件单测 | 93/93 通过 |
| 真实 Hermes 运行集成 | 15/15 通过 |
| default / personal 常规审批 | 38/38 通过 |
| 审批请求 ID、乱序、重复点击、超时和缺失 ID | 14/14 通过 |
| 流式脱敏、长中文/emoji 分段及最终确认 | 3/3 通过 |
| 直接从 profile 文件加载凭据后的隔离、真实排队和加密交付 | 2/2 通过 |
| 源码原生插件准入 | 15/15 通过 |
| 既有 ZIP 解包原生准入 | 15/15 通过 |
| Node Relay 协议、流式与附件直传回归 | 19/19 通过 |
| v0.23.3 → v0.23.5 数据延续 | 2 份合成数据库通过 |
| 发布文件/既有 ZIP | 六文件一致，检查前后哈希不变 |

运行测试包含启用/禁用、加载和 scoped registry、基类方法签名、多 profile 凭据/缓存/密钥隔离、普通回复、忙碌时命令、真实 SQLite FIFO 排队、流式结束、媒体及大附件传输契约、澄清/模型选择、断线补收、实例锁及独立 cron sender。

## 版本变化核对

对比此前已验证的 v0.23.3 与此次 v0.23.5 官方源码：

- 插件直接依赖的 BasePlatformAdapter、命令入口、审批解析、澄清、slash confirmation、scoped lock 释放及 persistence assembly 文件保持一致。
- 平台注册表新增对运行后发布依赖的重新探测；当前插件依赖已满足，加载和原生准入均通过。
- PluginManager 增加 profile 所有者路径解析；凭据加载调整了 profile 文件和环境模板处理。本次除既有隔离测试外，增加真实 `.env` 加载场景，确认 default/personal 的头信息、会话键、目录、密钥隔离以及排队交付正常。
- profile 改名、迁移、删除时，上游可能拒绝继续使用失效路径并要求重启。本次未验证运行中改名/移动 profile，也没有改动用户配置；这不影响已测试的固定 profile 使用方式。

上游原生校验仍提示插件使用部分私有 helper；此次接口与实测均通过，但未来版本仍需要重新验证。平台适配器继续要求 `in_process`，不是 `host` 隔离。

## 数据延续

使用官方 v0.23.3 的真实持久化接口创建 default/personal 两份合成数据库，每份 2 个会话、6 条消息，包含中文、emoji、工具调用与子代理关系，再交由 v0.23.5 打开：

- 两版 schema 均为 33。
- 消息 ID、正文、工具调用及关联、会话路由和 profile 字段保持一致。
- 旧历史全文搜索、SQLite 完整性检查均通过。
- 关闭重开、追加消息、再次重开读取及搜索新消息均通过。

未读取生产数据库，不验证已经发生的线上升级是否完整，也不将此作为生产数据恢复或回退测试。

## 现场边界

未检查 NAS/Linux、实际安装方式、真实模型、Cloudflare/R2 网络、真实媒体解码、Bark/APNs 或手机端到端交互。也未覆盖所有 MCP/cron 组合、第三方插件或新版后台压缩的全部模型行为。

如果当前线上聊天、排队、长回复结束、附件、审批和重连均正常，此次检查没有给出必须因 Cloudflare 插件而回退或更换插件包的理由。若线上出现异常，仍应结合发生时刻的 Gateway 错误日志和实际插件版本定位。

## 证据与复跑

- 证据目录：`output/hermes-v0.23.5-audit/`，含 `summary.json`、环境及文件哈希、接口差异、安装日志、各测试日志和本轮专项脚本。
- 临时环境：`/private/tmp/hermes-0235-audit/`；旧版造数源码位于其中 `baseline-0233/`。
- 常规复跑：`python3 output/hermes-v0.23.5-audit/run_checks.py`。
- 数据造数和验证需在全新的合成夹具目录依次运行 `migration-create`、`migration-verify`；不可覆盖本轮证据。
- 既有 ZIP SHA-256：`b5bfd58f7a73198ec85805fa9b1368b5c2c3a898c6341a7f30f6b272744684f6`。

准备过程中修正了两个本地检查问题：uv 默认缓存不可写，改用临时缓存；ZIP 含目录条目，按普通文件集合比较后六文件一致。所有兼容运行测试首轮通过，未为获得通过而修改插件或上游逻辑。

本轮未提交、推送或部署；保留此前 v0.23.2 / v0.23.3 报告和工作区改动。

参考：[官方 v0.23.5 发布说明](https://github.com/NousResearch/hermes-agent/releases/tag/v0.23.5)、[固定提交](https://github.com/NousResearch/hermes-agent/commit/a428f5344f777ccafe389c79d5b09384abef1437)、[PluginManager](https://github.com/NousResearch/hermes-agent/blob/v0.23.5/hermes_cli/plugins.py)。
