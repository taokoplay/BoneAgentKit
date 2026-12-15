# SDK 状态与路线图

本文是 BoneAgentKit 当前交付状态的单一总览，面向接入方、Demo 维护者和发布审核者。状态按四个层级描述，避免把源码存在误读为生产能力已经验收。

- **已实现**：SDK 源码已经具备公开能力。
- **已测试**：有稳定的定向回归或契约测试，并且当前结果通过。
- **Demo 已接入**：至少有一个仓库内 Demo 使用了该能力完成可重复验证。
- **生产待验收**：目标场景还缺少真实 Provider、宿主业务、设备或性能证据。需要持久化的场景还要验证真实存储和恢复。

## 当前结论

截至 2026-12-15，优先降低 Swift App 接入成本、提高用户真实任务完成率。短期只读任务从 [BoneAgent.run](GettingStarted.md) 开始，无需建库；SDK 负责执行与恢复契约，宿主负责业务规则、权限策略和存储实现。详见[职责审计与八项任务验收](SDKResponsibilityAudit.md)。

当前适合开发、离线验证、宿主集成和受控预发布测试。真实模型选工具、业务交付、成本和设备表现仍须独立验证。普通 `BoneAgent.run` 的默认行为保持兼容，有界观察流按需启用。

本页描述 `0.3.0-alpha.1` 的预发布能力。版本解析以实际 Git 标签为准，集成测试不代表生产准入。生成目录、媒体导出物和嵌套工程不属于本次交付。

### Demo 证据口径

“Demo 已接入”在本页按以下证据理解：SDK 公开契约已由 Demo 调用，且有离线 Engine、Fixture 或自动测试覆盖。它不代表 Demo 已连接真实 Provider，也不代表真机、网络、生产数据库或线上性能已经验收。真实 Provider 路径统一标记为生产待验收。

## 能力矩阵

| 能力 | SDK 状态 | 测试状态 | Demo / Fixture 状态 | 生产边界 |
| --- | --- | --- | --- | --- |
| Agent 普通运行与 Tool Loop | 已实现 | 已测试 | Demo 已接入 | 业务 Tool 的授权、幂等和副作用对账由 Host 负责 |
| 模型主动整理与预算提示 | 通过 `modelRequestedCompactionToolIDs` 启用 | 版本化资源回读和请求预算回归 | ResourceReadingDemo 与 Agent Lab 已接入同源离线对照 | Host 声明可回读的本地工具并提供上下文容量，在线费用和延迟收益待真实任务验收 |
| 普通对话的输出截断恢复 | 可选策略，同轮确认后重新生成一次 | 请求、预算、流式文件回读回归 | Agent Lab 已接入确认面板 | 以真实模型和当前窗口计算恢复上限，已完成工具结果随同一历史复用 |
| Prompt Profile 与角色预设 | 已实现 | 已测试 | Demo 已接入 | 角色内容、业务事实和敏感信息仍由 Host 管理 |
| Provider 目录与模型列表 | 已实现 | 已测试 | Demo 已接入 | 远端目录成功不等于模型能力已验证 |
| OpenAI-compatible 模型发现 | 已实现 | 已测试 | SDK 接入，Fixture / 离线验证 | 真实网关路径、鉴权和限流需要线上 Smoke |
| Anthropic-compatible 模型发现 | 已实现 | 已测试 | SDK 接入，Fixture / 离线验证 | 真实服务端字段和匿名列表行为需要线上 Smoke |
| OpenAI、Anthropic、Gemini 增量流 | 已实现 | 已测试 | SDK 接入，离线 Engine 验证 | 真实网络取消、长时吞吐和设备资源需要验收 |
| `runObservedEvents` 有界观察流 | 已实现 | 已测试 | Demo `--bounded-stream`，合成 Engine 验证 | 逻辑队列有界不等于整个进程 RSS 有界 |
| 本地 Llama Agent 级实时 Token 流 | 未实现 | 未测试 | 未接入 | 当前 runtime 只有整段生成接口 |
| UTF-8、UTF-16、GBK、GB18030 文本读取 | 已实现 | 已测试 | Demo 已接入，离线验证 | 自动探测不会猜测 GBK 或 GB18030，Host 应根据格式结果决定编码 |
| 二进制有界读取 | 已实现 | 已测试 | Demo 已接入，离线验证 | 单页和累计读取预算由 Host 配置 |
| PDF 结构化解析 | 已实现 | 已测试 | Demo 已接入，离线验证 | 解析结果保留结构事实，不保证任意 PDF 完整视觉复刻 |
| PDF 布局读取 | 已实现 | 已测试 | Demo 已接入，离线验证 | 坐标和页面数据预算会影响 CPU、内存和结果体积 |
| PDF OCR | 已实现 | 已测试 | Demo 已接入，离线验证 | 依赖 Apple Vision 与页面渲染，真实设备性能仍需验收 |
| DOCX、XLSX、PPTX 解析 | 已实现 | 已测试 | Demo 已接入，离线验证 | 首期覆盖 OOXML，不覆盖旧式 `.doc`、`.xls`、`.ppt` 完整解析 |
| ZIP、GZIP 安全读取 | 已实现 | 已测试 | Demo 已接入，离线验证 | 解压预算、路径校验和 CRC 校验不会替代业务内容安全审查 |
| 加密 PDF 读取 | 已实现 | 已测试 | Demo 已接入，离线验证 | 密码只由 Host 在单次授权调用中提供，不进入 Tool Schema 或资源引用 |
| ZIP 和旧式 Office 密码解密 | 未实现 | 未测试 | 未接入 | 需要单独的格式、密钥和安全策略设计 |
| Workflow、CAS、lease 与 Effect 边界 | 已实现 | 已测试 | Demo 已接入，内存 Store 验证 | 外部副作用的未知回执仍需 Host 对账 |
| 可恢复 Agent Session 控制面 | 已实现，历史回执调和按需启用 | 旧提交保护、审核后重启用与回执丢失 | Demo 内存 Store 和独立 SQLite 进程恢复 | SDK 核对发布边界，完整业务审核、事务及重投策略由 Host 实现；中断轮次不自动解锁 |
| SQLite 持久化测试宿主 | 独立示例，不随 SDK 分发 | 通用表升级与坏行拒绝、会话认证加密和换钥、调和竞争、七个进程退出点、逻辑时钟过期与跨代 Effect 对账 | [SQLiteWorkflowHost](../Examples/SQLiteWorkflowHost/README.md) | 未覆盖生产密钥托管、明文迁移、防回退、真实时钟与续租、掉电及远端系统对账 |
| 文件快照与文本视图容量管理 | 已实现 | 本地离线回归 | Demo 使用默认无总配额 Store | 支持用量、可选配额和显式孤儿回收；业务保留策略、多格式缓存和真机验收仍待完成 |
| iOS 新鲜构建与真机权限验收 | 部分实现 | 历史证据 | Demo 已接入 | 本轮没有新的 iOS 构建和真机验收证据 |

## 模型发现与流式能力

以下为功能说明，发布状态以签发记录为准。

### Provider 和模型目录

- 兼容 OpenAI 与 Anthropic 模型列表格式。
- 支持 `id`、`slug`、`name`、`display_name` 等常见字段归一化。
- 支持兼容网关的模型路径 fallback。
- 仅返回本次上游发现结果，按发现顺序去重，名称与能力以上游为准；未请求或失败时返回空列表并保留 `discoveryOutcome`，不合并或回退本地目录、缓存。
- 本地目录仅提供 Provider 配置及已选 ID 的容量、协议元数据，不作为候选来源，也不据模型名称猜测能力和 Token 限制。
- 将相关默认目录、测试和 Provider 文档同步更新。

模型发现服务不缓存结果，也不写入 Host 数据库。Host 应根据 `discoveryOutcome` 区分未请求、成功和失败，不以空列表代替状态判断；未声明发现端点的渠道不猜测地址。兼容网关仍允许同站路径 fallback。取消场景在 Host 发布 UI 结果前还需要再次检查任务取消状态。

兼容网关的匿名访问只适用于模型列表 GET。聊天请求仍需对应凭据。模型列表成功只证明模型 ID 可见，不证明套餐权限、Tool Calling、视觉、Structured Output、Reasoning 或上下文限制。

Demo 所有渠道在新建连接或切换渠道时均不预选模型；打开具备有效地址、发现端点及所需凭据的列表会自动请求，失败清空候选。仍可手动填写或保留已保存的模型 ID；本次未发现不删除旧 ID、预算和协议配置，也不把旧 ID 补入候选。火山方舟 Coding Plan 未配置支持当前聊天凭据的模型发现端点，按同一原则处理。

### 流式事件和有界观察

- 新增 `BoneBoundedEventStream` 与 `BoneEventBufferLimits`。
- Provider 转换、URLSession SSE 回调和 Agent 观察层都使用显式预算。
- 队列满、单事件超限、非法载荷和消费者取消均有明确结果。
- `BoneAgent.runObservedEvents` 为事件附加 `runID` 和本流 `sequence`。
- 完成结果拥有独立收口槽位，不因正文队列暂满而丢失执行结果。
- OpenAI、Anthropic、Gemini 已接入统一流控协议。
- `WorkflowRunnerDemo --bounded-stream` 覆盖事件序号、状态关联、完成结果和队列峰值。

`runObservedEvents` 只接受文本响应，并要求 Engine 实现 `BoneInferenceFlowControlledEventStreaming`、Transport 实现有界流控路径。仅提供整段 `StreamLoader` 的自定义 Transport 不满足端到端背压条件。队列和网络响应有预算，但 Provider 为终态校验保留的事件聚合数组、SSE 解析器对象、调用方历史、系统缓存和自定义中间队列仍会占用内存，RSS 结论必须使用真实设备和长时运行基线确认。

## 已实现但仍需接入方完成的工作

### 持久化和恢复

SDK 提供 Session、Snapshot、版本比较与提交（CAS）、接管代次、Effect Receipt 和恢复决策。以下是宿主选用相应能力后的上线责任，不是每个 App 的初始化步骤。

- 加密并认证 Session、Conversation、Snapshot 和敏感 Provider continuation。
- 需要持久恢复时，用已有存储实现联合提交，保证 Session、Step checkpoint 和 Snapshot 的版本绑定一致；验收迁移、备份、密钥轮换和损坏恢复。
- 需要多进程协作时，验收独立连接、接管权限、真实时钟下的过期判断与续租。
- 对提交结果未知的情况先读取并对账，不自动重放模型或外部副作用。
- 保存文件资源、PDF、Office、OCR、压缩包和二进制内容的引用、版本和游标，不把大正文复制进 Session JSON。

`BoneInMemoryAgentExecutionSessionStore` 和 Demo 内存 Store 只用于合同测试和调用顺序演示，不能作为生产数据库证据。

### 文件资源

文件资源采用原始 Artifact、解析 Derived View 和独立 Tool 三层边界。当前 SDK 已覆盖大文件窗口读取、格式识别、非 UTF-8 转码、Office OOXML、PDF、OCR、压缩包和二进制范围读取。生产 Host 仍应补齐以下能力。

- 持久派生视图缓存和版本清理。
- 接入[持久文件容量管理](BuiltInTools.md#持久文件容量管理)，统一同目录写入方的配额，按业务引用决定撤销、回收与损坏恢复时机。
- 长文件增量快照与跨重启恢复基线。
- [100 MiB 文本与长会话离线基线](Testing.md#离线资源基线)已可复现，仍需多格式并发解析与真机资源验收。
- 旧式 Office、ZIP 密码解密和更多加密格式的明确能力边界。

### Streaming

逻辑队列、单事件载荷和网络总响应都有预算，但这些预算不包含解析器、调用方历史、系统缓存和第三方自定义中间队列。生产 Host 还需要验证。

- 真实 Provider 的首事件、空闲、总超时和取消行为。
- 慢消费者、长响应和多并发 Agent 的峰值 RSS。
- 最低支持系统和真实 iOS 设备上的 URLSession 行为。
- Provider 限流、断网、半帧、连接重建和服务端提前结束。

## 后续开发计划

### P0 让第一个业务任务可执行、可核验

1. 在空白 Swift App 只链接 `BoneAgentKit`，记录首次完成任务的配置步骤、依赖和耗时。替换一个业务服务，核对不改 SDK、无需建库也能得到变化后的结果。
2. 先在 Demo 验证数据流，再用获准的真实模型和宿主验证[前三章人物与出处](SDKResponsibilityAudit.md#下一项业务验收)。改变上一工具的返回值，检查下一步参数和交付物；不能用预排的脚本调用证明自主选工具。
3. 省略关键输入、拒绝权限、返回明确失败、丢失写入回执。分别核对追问、零越权、有限调整和停止重发；由业务记录独立确认写入次数。
4. 复核独立 UI 验收失败项，原用例、诊断、授权和快速回归分别记录，不相互抵消。

### P1 改善长任务连续性和使用成本

1. 压缩和恢复前后核对早期约束、已完成步骤、原文引用和重新授权；大正文留在资源层，Session 只保存资源引用。
2. 对同一任务记录进度、取消后的实际调用、耗时、Token、实际费用和设备资源消耗；估算与实测分列。覆盖长响应、慢消费者和多格式并发读取。
3. 根据首个 App 的接入记录精简配置与示例。对真实 Provider 补齐模型发现、鉴权、匿名列表、取消和超时验证；不合并本地候选，不记录凭据或响应正文。

### P2 按业务需要验证高级恢复与模块边界

1. 在需要跨重启执行的宿主上验证恢复协议，覆盖所有权变化、回执丢失、存储损坏与撤权。SDK 验证恢复动作，宿主核实业务结果，不能把未知提交当作失败重试。
2. 评估渠道展示资源的包体与兼容成本，验证旧调用方后再决定是否拆分。保留默认模型接入及安全策略。

**退出核心计划**：不开发通用 JSONL Store 或生产 SQLite 引擎，不为宿主建设业务库迁移、密钥托管、备份和远端对账系统。独立 SQLite 示例保留为回归工具。历史计划中的同类事项不作为当前 SDK 欠交功能。

### 发布验收（不随优先级后移）

1. 完成 iOS 新鲜构建、UI 测试和真机权限验收。
2. 完成真实 Provider 的文本、Tool、Structured Output、Streaming 和错误路径 Smoke。
3. 固定版本、变更记录、迁移说明和回滚方案。
4. 按 [发布检查清单](../RELEASE_CHECKLIST.md) 判断是否可以发布 tag。

## 发布前门禁

发布前至少需要满足以下条件。

- SwiftPM Debug 和 Release 构建通过。
- 完整 SDK 测试零失败，或每一项例外都有明确的已批准记录。
- 公开文档检查、`git diff --check` 和 API baseline 检查通过。
- Demo 的核心流程、资源读取、Session 恢复和有界流回归通过。
- 真实 Provider Smoke 覆盖目标 Provider、模型列表、鉴权、超时和取消。
- SDK 的授权、CAS、恢复与未知回执决策回归通过，独立测试宿主覆盖连接竞争、进程退出和重开；生产恢复声明还须有目标宿主的真实存储及业务对账证据。
- 敏感数据没有进入普通日志、Tool Schema、Session JSON 或测试产物。
- iOS 最低系统、模拟器和真机证据齐全。

## 验证记录

### 2026-12-15 职责审计定向复核

- macOS、Apple Swift 6.4。核心库定向 XCTest 112 项通过，WorkflowRunnerDemo 定向 Swift Testing 33 项通过，分组命令见[审计记录](SDKResponsibilityAudit.md#离线复核)。
- `bash Scripts/check-resource-demo.sh` 六种预期行为均符合：完整交付 2、正确拒绝 1、正确阻止 3。独立预览变体 `3,4,-2` 实际合计为 5。模型为脚本替身。
- 这些结果不是全部 SDK、真机、真实 Provider 或生产 Host 验收。2026-12-05 独立 QA 原九项为 1 通过、8 失败，仍为 **NO-GO**，本轮未重跑该组。

### 2026-11-25 历史快照

截至 2026-11-25，当前工作区已有以下验证结果。

- `swift build` 通过，使用临时 Swift ModuleCache。
- Provider、兼容模型发现、Observed Event、有界事件流和流控推理定向测试共 58 项通过。
- 文件资源平台定向回归 25 项通过，包含 PDF、Office、ZIP/GZIP、二进制读取和编码转换。
- WorkflowRunnerDemo 全量测试已有 243 项通过的记录。
- 完整 SwiftPM 测试共 838 项通过，0 失败。该结果使用受控提升权限和临时 Swift ModuleCache 获得。
- `bash Scripts/check-public-documentation.sh` 通过，`git diff --check` 通过。
- `swift run --package-path Examples/WorkflowRunnerDemo WorkflowRunnerDemo --bounded-stream` 通过，交付 128 个增量事件，事件与状态/Token 身份匹配，队列峰值为 4 个事件。
- 定向测试命令为 `swift test --filter 'BoundedEventStreamTests|CompatibleModelDiscoveryTests|AgentObservedEventTests|FlowControlledInferenceTests'`，完整测试命令为 `swift test`。
- 本轮没有新的 iOS 构建或真机验收证据。
- `omx setup` 在当前机器写入用户目录配置时遇到 `EPERM`，这属于开发环境限制，不代表 SDK 构建失败。

## 文档维护规则

每次新增公开能力时，同时更新本页的能力矩阵、测试证据、Demo 接入状态和生产边界。只有源码、测试、Demo 和所需外部验收都具备证据时，才将状态从“生产待验收”改为可发布结论。
