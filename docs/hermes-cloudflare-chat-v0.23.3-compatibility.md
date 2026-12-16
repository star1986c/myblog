# Cloudflare Chat 0.3.12 与 Hermes v0.23.3 兼容性检查

日期：2026-11-20（Asia/Taipei）。本机隔离验证，未连接或升级 NAS，未部署 Worker 或 App。

## 结论

**当前 Cloudflare Chat 0.3.12 通过 Hermes v0.23.3 的本机兼容验证。就已测插件链路而言，没有阻止升级的兼容问题，也没有必须同步修改插件、Worker 或 App 的项目。**

继续保持 `plugins.isolation: in_process`。插件六个发布文件和既有 0.3.12 ZIP 均未改变。仅调整真实运行验证脚本，使其能读取新版存储接口；同一脚本在 v0.23.2 下也回归通过。

这是插件兼容结论，不是对 v0.23.3 全部功能或 NAS 生产环境的验收。

## 版本与隔离条件

- 官方 Hermes v0.23.3：`caafe5389ae585ef77387a962aee05b1bcf17029`。
- 插件版本：0.3.12，声明要求 Hermes `>=0.22.6`。
- macOS arm64、Python 3.14.10，独立 venv；使用目标版本官方 `uv.lock`，通过 `uv sync --frozen --no-dev --no-install-project` 安装 core 依赖。
- cryptography 50.0.2、websockets 15.0.1，满足插件依赖约束。
- 官方归档 27,139 个普通文件与解包源码逐字节核对。没有修改上游运行源码；仅通过官方脚本生成归档安装所需的版本 `install-stamp.json`。
- 测试使用临时 home、清理后的环境变量与合成密钥；主测试进程阻止外部 DNS/TCP。模型、Relay/WSS、HTTP/R2 使用测试替身；真实执行插件注册、Gateway/SQLite 调度、基类处理、审批解析和加解密。

## 验证结果

| 检查 | 结果 |
|---|---|
| 插件单测 | 93/93 通过 |
| 真实 Hermes 运行集成 | 15/15 通过 |
| default / personal 常规审批 | 38/38 场景通过 |
| 审批请求绑定、过期、乱序、重复点击与缺失 ID | 14/14 场景通过 |
| 流式脱敏及长中文/emoji 回复 | 3/3 通过 |
| 源码原生准入 | 15/15 检查通过 |
| 既有 ZIP 解包后的原生准入 | 15/15 检查通过 |
| Relay 协议、流式、附件直传 Node 回归 | 19/19 通过 |
| v0.23.0 / v0.23.2 存储升级 | 各 2 个 profile，共 4 份合成数据库通过 |
| 修改后的验证脚本对 v0.23.2 的回归 | 15/15 通过 |
| 插件源码与既有 ZIP | 六个发布文件一致，检查前后哈希不变 |

运行集成覆盖启用/禁用与加载、多 profile 隔离、方法签名、忙碌时命令、真实 Gateway + SQLite FIFO 排队、加密交付、流式结束确认、媒体传输契约、大附件票据与确认、澄清/模型选择、断线补收、实例锁及独立 cron sender。

流式专项将分片密钥、Bearer 和 PEM 内容送入真实流消费者，再解密插件产生的中间帧与最终帧检查脱敏；长中文/emoji 样例验证分段内容恰好出现一次并正常结束。这些样例不构成对任意秘密格式或切分方式的保证。

## 存储重构与测试脚本调整

v0.23.3 将存储实现移到 `persistence` / `persistence_assembly`，移除了旧 `hermes_state_runtime`。首轮运行集成有一项因测试脚本导入旧模块而失败，另外 14 项通过。

现有插件发布源码不引用该模块。调整仅发生在 `tests/verify_real_hermes_runtime.py`：

- 旧版继续使用 `list_session_admissions` 观察排队状态。
- 新版从 `authority.persistence.admissions.list()` 读取真实数据库中的状态，用 `close_stores_under` 清理句柄。
- 保留原有真实调度、加密发送和全部断言；没有替换排队实现或修改上游行为。

调整后 v0.23.3 和 v0.23.2 均 15/15 通过，最初失败日志保存在 `runtime-attempt1.log`。

存储验证复用此前真实 v0.23.0 / v0.23.2 创建的合成数据库，通过 SQLite backup 复制到新的临时目录，再用 v0.23.3 的正式 `open_persistence` 接口打开。每个版本包含 default / personal 两份数据库，每份 4 个会话，旧消息分别为 10 / 11 条：

- v0.23.0 schema 32 升至 33；v0.23.2 schema 33 保持 33。
- 历史消息 ID、正文、工具调用及关联、会话路由字段保持一致，SQLite 完整性检查为 `ok`。
- 旧历史全文搜索正常；子代理 `_delegate_from` 标记正确，压缩延续会话没有误标。
- 关闭、重新打开、追加消息、再次打开并搜索新消息全部成功。

未读取生产数据库，也未验证旧程序直接打开升级后的数据库。

## 保留条件与验证边界

原生准入仍提示插件引用部分私有命令、澄清、费用提示和锁释放接口；此次真实集成通过，但不能据此保证以后版本兼容。平台适配器需要在 Hermes 进程内运行，继续保持 `in_process`。

未验证 NAS/Linux、安装器或 Docker 镜像、真实模型、真实 Cloudflare/R2 上传、真实媒体解码、Bark/APNs 和手机端到端交互。独立 cron sender 测试通过也不代表所有 MCP/cron 组合已验证。

若安排升级，先确认线上插件确为本次检查的 0.3.12，并保留程序及各 profile 的一致性数据备份。升级后逐 profile 验收聊天、两条消息排队、长回复结束、附件、审批及重连；需要回退时使用配套程序和数据备份。

## 证据

- 报告对应证据：`output/hermes-v0.23.3-audit/`，包括 `summary.json`、环境/文件哈希、锁定依赖安装日志、各测试日志、首次失败日志和迁移专项脚本。
- 临时官方源码与 venv：`/private/tmp/hermes-0233-audit/`。系统清理后需按固定 commit 和锁文件重建。
- 常规复跑：`python3 output/hermes-v0.23.3-audit/run_checks.py`。迁移专项必须使用未运行过的合成数据库副本，脚本会拒绝重复使用已追加消息的夹具。
- 既有 `output/cloudflare_chat-0.3.12.zip` SHA-256：`b5bfd58f7a73198ec85805fa9b1368b5c2c3a898c6341a7f30f6b272744684f6`。

本次未提交、未推送、未部署。上次 v0.23.2 报告及已有工作区改动保留。

上游参考：[v0.23.3 发布说明](https://github.com/NousResearch/hermes-agent/releases/tag/v0.23.3)、[存储装配接口](https://github.com/NousResearch/hermes-agent/blob/v0.23.3/persistence_assembly.py)、[旧存储兼容层](https://github.com/NousResearch/hermes-agent/blob/v0.23.3/hermes_state.py)。
