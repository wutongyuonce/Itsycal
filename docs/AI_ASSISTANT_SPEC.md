# Itsycal：AI 日程助手规格与设计

本文是 AI 日程助手的现行契约。两端共享 `Itsycal/AIAssistant.swift`；Mac 表单编辑见 [MAC_EDITING_SPEC.md](MAC_EDITING_SPEC.md)，移动端界面与撤销见 [IOS_APP_SPEC.md](IOS_APP_SPEC.md)。

## 1. 范围

- 用自然语言查询日程、生成批量新增或删除日程与提醒事项的草稿，由用户确认后写入 EventKit。
- 支持 OpenAI 兼容接口、Anthropic Messages 与 Google Gemini；不引入第三方模型 SDK、外部脚本进程或向量数据库。
- AI 草稿不代替普通表单：用户仍可手动新建、编辑和删除单个条目。

## 2. 用户可见行为

- **配置**：Mac「设置 › AI」选择协议、Base URL、Model、API Key；切换协议时，仅将上一协议的默认 URL/Model 替换为新协议默认值。URL、Model 与协议存于偏好，API Key 仅存系统 Keychain。
- **打开与查询**：Mac 点击 `✨` 或按 `⌘K`，在主日历左侧外缘打开 AI 小窗。AI 可查询日历/提醒列表及历史或未来区间，再提出新增或删除草稿。
- **预览与调整**：卡片展示操作类型、目标日历颜色、时间、重复规则及时间冲突；支持单项勾选和继续发话调整。每一轮成功结果替换待确认清单。
- **确认执行**：只提交被勾选的条目。成功后追加「✅ 已确认执行：…」摘要、清空草稿并关闭面板；保留会话，重新打开时继续上一次对话。Mac 主窗口支持一次 `⌘Z` 整批撤销、`⇧⌘Z` 重做。
- **放弃**：仅清空待确认草稿，保留对话与窗口，不修改日历。
- **多会话**：顶栏可新建对话或切换历史会话；当前会话为空时不重复创建空会话。保存时必须指定现有会话 ID，切换会话或清理缓存会取消在途请求，旧请求返回不会覆盖新会话。旧单会话文件可自动迁移。AI 可通过 `calendar.listSessions()` 列出会话，通过 `calendar.readSession(id或标题)` 查看保留的历史内容。
- **缓存**：会话存于 `Application Support/<BundleID>/ai-session.json`。设置中的大小仅统计该文件实际字节数，不包含 URLCache 数据库开销。清理操作删除所有会话文件并清空 URLCache；Mac 同时清空当前内存对话。
- **干净卸载（Mac）**：「设置 › 关于 › 干净卸载 Itsycal…」经确认后清理登录启动项（按解析符号链接后的标准路径精确匹配）、Keychain 密钥、偏好、Application Support、Caches 和 App Group 容器，并将 App 移入废纸篓；任一步骤失败均弹窗报错并保持运行，仅全部成功后退出。

## 3. 数据与写入不变量

- **先预览后写入**：CodeMode 只查询和生成草稿，不直接写入 EventKit；只有用户确认执行才提交。
- **批量事务**：所有新增和删除先以 `commit:false` 暂存，最后提交一次；任一保存、删除或提交失败时 `reset()` 回滚未提交内容。撤销以一批为单位登记。
- **时间语义**：无具体时间的提醒不设置小时、分钟；全天日程不设置时区，避免跨时区偏移。已标识的删除目标按标识符和发生时间定位，避免误删同名条目。
- **沙箱接口**：只暴露内存中的 `getContext`、`listCalendars`、`queryEvents`、`getDrafts`、会话查询，以及 `proposeEvent`、`proposeReminder`、`proposeDelete`、`proposeBatch`、`reply`。不暴露文件系统、Shell 或任意网络访问。
- **历史查询**：Mac 事件查询由 `EventCenter.eventsFromDate:toDate:` 按最多 3 年窗口分片，避开 EventKit 单次 4 年截断；提醒由 `allIncompleteReminders` 提供。
- **规则归属**：配置、会话截取和协议编码由共享引擎负责；EventKit 写入和撤销由各端日历存储负责，界面不另行实现事务。

## 4. 失败、取消与资源

| 情况 | 行为 |
|---|---|
| 未配置服务、无效 URL | 显示明确错误；Mac 提供打开 AI 设置的入口 |
| 网络失败或取消 | 保留用户消息与上一轮有效草稿；取消后不接受该请求的新结果 |
| JS 语法或运行时错误 | 捕获异常并携带错误请求最多 1 次修正；再次失败时显示错误摘要 |
| 提醒权限缺失 | 确认提交前请求权限；拒绝时中止提交 |
| 删除目标不存在、没有可写日历/列表、提交失败 | 展示原因并保留待确认状态，不把失败当成功 |

- 单轮最多保留 50 个提议，超出部分不追加。
- 持久化最多 20 个会话；保存当前会话时，模型历史与显示气泡分别保留最后 60 条。
- HTTP 单次请求超时为 45 秒；网络使用异步 `URLSession`。JS 求值为同步调用，Mac EventKit 操作经 `EventCenter` 协调。
- 会话使用原子文件写入；无法读取或解码时回到空会话。缓存不是日历备份，清理不影响已经写入 EventKit 的日程。

## 5. 模块与数据流

```text
配置界面 → AIConfigStore（偏好 + Keychain）
对话界面 → AILLMClient → AICodeModeRunner → 草稿卡片
               ↑              ↑
           对话历史        只读日历与会话上下文
用户确认 → 平台日历存储 → EventKit 批量提交 + 撤销
               ↓
       执行摘要 → AISessionStore
```

| 职责 | 权威位置 |
|---|---|
| 协议配置、密钥、会话归档/上限/缓存统计 | `Itsycal/AIAssistant.swift`：`AIConfigStore`、`AISessionStore` |
| 请求编码、响应解析、JS 提取与一次修正 | 同文件：`AILLMClient` |
| 沙箱桥接、草稿校验、冲突与提议上限 | 同文件：`AICodeModeRunner` |
| Mac 对话、卡片及 Objective-C 桥接 | `Itsycal/AIAssistantViews.swift` |
| Mac 查询、批量提交与撤销 | `EventCenter`；`ViewController` 提供宿主上下文 |
| Mac 设置与卸载入口 | `PrefsAIVC`、`PrefsAboutVC`、`AIAssistantBridge` |
| 移动端对话与日历写入 | `MobileAIAssistantViewModel`、`MobileEventStore`，见移动端规格 |

## 6. 验证

- `Tests/AIAssistantCheck.swift`：多协议配置与请求/响应、真实 JSContext 沙箱、增删提议、冲突与上限、多会话续接与检索、无改动保存判定。
- `Tests/EventCenterCheck.m`：批量提交、编辑与 Undo/Redo；合成数据不读取个人日历。
- `bash Tests/check-week.sh` 运行上述检查及跨端回归；完整构建与安装命令见 [WEEK_WIDGET_SETUP.md](WEEK_WIDGET_SETUP.md)。
- 真机验收：配置与 Keychain、网络取消/错误、卡片调整、确认写入与撤销、多会话切换、清理缓存及卸载确认。
